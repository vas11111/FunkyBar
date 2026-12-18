import AppKit
import FunkyBarCore
import ImageIO

/// Decoded artwork, shared by every display's tree.
///
/// Each tree used to own its own cache, so N displays decoded and held each
/// image N times. One cache owned by the controller decodes once.
@MainActor
@_spi(Testing) public final class ImageCache {
    private let cache = NSCache<NSString, CGImage>()

    public init() {
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    func image(at path: String) -> CGImage? {
        if let cached = cache.object(forKey: path as NSString) { return cached }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 8192, height <= 8192,
              width * height <= 16 * 1024 * 1024,
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        RenderCounters.countImageDecode()
        cache.setObject(cgImage, forKey: path as NSString, cost: width * height * 4)
        return cgImage
    }

    public func invalidate() { cache.removeAllObjects() }
}

/// Owns the CALayer tree for one bar and applies layouts to it.
///
/// The whole tree lives in a single window. Upstream creates one SkyLight
/// window per item, which is what lets the compositor observe a half-updated
/// bar; here every change lands inside one `CATransaction`, so a partial frame
/// is never presented (#726, #834, #808).
///
/// Updates are diffed: a property is only assigned when its value actually
/// changed, so an unchanged clock string costs a handful of comparisons and no
/// redraw at all.
@MainActor
@_spi(Testing) public final class BarLayerTree {

    private struct ItemLayers {
        var background: CALayer?
        var icon: TextLayer?
        var label: TextLayer?
    }

    /// What was last applied to a background layer, for the properties that
    /// cannot be compared on the layer itself cheaply.
    private struct BackgroundState {
        /// Artwork child, its source path and pixel size. The path is what
        /// lets an unchanged image skip the cache lookup and the `contents`
        /// assignment, which otherwise happened on every update.
        var image: CALayer?
        var imagePath: String?
        var imagePixels: CGSize = .zero
        /// Size and radius the current `shadowPath` was built for.
        var shadowGeometry: ShadowGeometry?
    }

    private struct ShadowGeometry: Equatable {
        let size: CGSize
        let radius: CGFloat
    }

    @_spi(Testing) public let root: CALayer
    private let barBackground = CALayer()
    private let groupBackgrounds = CALayer()
    private let itemBackgrounds = CALayer()
    private let textLayer = CALayer()

    private var items: [String: ItemLayers] = [:]
    private var groups: [String: CALayer] = [:]
    private let images: ImageCache
    /// Per background layer, keyed by the layer's identity.
    private var backgrounds: [ObjectIdentifier: BackgroundState] = [:]

    private let shapes: ShapedTextCache
    private var scale: CGFloat = 2
    var allowsFontSmoothing = false
    static let traceText = ProcessInfo.processInfo.environment["FUNKYBAR_DEBUG_TEXT"] == "1"

    /// `shapes` and `images` are shared across displays by the controller; a
    /// tree made on its own gets private ones.
    public init(root: CALayer, shapes: ShapedTextCache = ShapedTextCache(), images: ImageCache = ImageCache()) {
        self.root = root
        self.shapes = shapes
        self.images = images
        barBackground.anchorPoint = .zero
        barBackground.position = .zero
        root.addSublayer(barBackground)
        // Three flat containers rather than nesting: group backgrounds must sit
        // under every item, and z-order is then a property of the container
        // rather than of insertion order.
        for container in [groupBackgrounds, itemBackgrounds, textLayer] {
            container.anchorPoint = .zero
            container.position = .zero
            container.bounds = CGRect(origin: .zero, size: root.bounds.size)
            container.masksToBounds = false
            container.actions = ["position": NSNull(), "bounds": NSNull(), "sublayers": NSNull()]
            root.addSublayer(container)
        }
    }

    /// How much larger than its layout this display draws the bar.
    ///
    /// Applied as a transform on the four top-level layers rather than by
    /// scaling every length in the config: layout, hit testing and the diffed
    /// apply all stay in layout points, and only the edges convert. Each is
    /// anchored at its origin so the scale grows the bar from its corner.
    /// The caller raises the contents scale by the same factor, so text and
    /// images are rasterised for the size they appear at, not stretched.
    private(set) var uiScale: CGFloat = 1

    @_spi(Testing) public func setUIScale(_ newScale: CGFloat) {
        guard newScale != uiScale else { return }
        uiScale = newScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let transform = CATransform3DMakeScale(newScale, newScale, 1)
        for layer in [barBackground, groupBackgrounds, itemBackgrounds, textLayer] {
            layer.transform = transform
        }
        CATransaction.commit()
    }

    func setContentsScale(_ newScale: CGFloat) {
        guard newScale != scale else { return }
        scale = newScale
        applyScale(to: root)
    }

    private func applyScale(to layer: CALayer) {
        layer.contentsScale = scale
        // Drawn content is rasterised at the scale it was drawn at; without a
        // redraw a text layer keeps its old bitmap at the new scale.
        if layer is TextLayer { layer.setNeedsDisplay() }
        for sublayer in layer.sublayers ?? [] { applyScale(to: sublayer) }
    }

    // MARK: - Apply

    public func apply(layout: BarLayout, nodes: [ResolvedNode], config: BarConfig) {
        CATransaction.begin()
        // Implicit animations on a status bar read as lag, not polish.
        CATransaction.setDisableActions(true)

        // bounds, not frame: frame is undefined under a non-identity transform.
        let barBounds = CGRect(origin: .zero, size: layout.bounds.size)
        if barBackground.bounds != barBounds { barBackground.bounds = barBounds }
        if barBackground.position != layout.bounds.origin { barBackground.position = layout.bounds.origin }
        if barBackground.contentsScale != scale { barBackground.contentsScale = scale }
        let barColor = config.color.cgColor
        if barBackground.backgroundColor != barColor { barBackground.backgroundColor = barColor }
        let barBorder = config.borderColor.cgColor
        if barBackground.borderColor != barBorder { barBackground.borderColor = barBorder }
        let barBorderWidth = CGFloat(config.borderWidth)
        if barBackground.borderWidth != barBorderWidth { barBackground.borderWidth = barBorderWidth }
        let barRadius = CGFloat(config.corner.radius)
        if barBackground.cornerRadius != barRadius { barBackground.cornerRadius = barRadius }
        let barCurve: CALayerCornerCurve = config.corner.style == .squircle ? .continuous : .circular
        if barBackground.cornerCurve != barCurve { barBackground.cornerCurve = barCurve }

        for container in [groupBackgrounds, itemBackgrounds, textLayer] where container.frame != layout.bounds {
            container.frame = layout.bounds
        }

        var liveItems = Set<String>()
        var liveGroups = Set<String>()

        let resolvedItems = flatten(nodes)

        for frame in layout.groups {
            liveGroups.insert(frame.id)
            let style = groupStyle(for: frame.id, in: nodes)
            applyGroup(frame, style: style)
        }

        for frame in layout.items {
            guard let item = resolvedItems[frame.id] else { continue }
            liveItems.insert(frame.id)
            applyItem(frame, item: item)
        }

        // Remove what the new layout no longer contains.
        for (id, layers) in items where !liveItems.contains(id) {
            removeBackground(layers.background)
            layers.icon?.removeFromSuperlayer()
            layers.label?.removeFromSuperlayer()
            items.removeValue(forKey: id)
        }
        for (id, layer) in groups where !liveGroups.contains(id) {
            removeBackground(layer)
            groups.removeValue(forKey: id)
        }

        CATransaction.commit()
    }

    private func flatten(_ nodes: [ResolvedNode]) -> [String: ResolvedItem] {
        var out: [String: ResolvedItem] = [:]
        for node in nodes {
            switch node {
            case .item(let item):
                out[item.id] = item
            case .group(let group):
                for item in group.items { out[item.id] = item }
            }
        }
        return out
    }

    private func groupStyle(for id: String, in nodes: [ResolvedNode]) -> StyleSpec {
        for case .group(let group) in nodes where group.id == id { return group.style }
        return StyleSpec()
    }

    // MARK: - Groups

    private func applyGroup(_ frame: GroupFrame, style: StyleSpec) {
        guard style.isVisible, frame.background != .zero else {
            removeBackground(groups[frame.id])
            groups.removeValue(forKey: frame.id)
            return
        }

        let layer = groups[frame.id] ?? makeBackgroundLayer(in: groupBackgrounds)
        groups[frame.id] = layer
        configure(layer, frame: frame.background, style: style)
    }

    // MARK: - Items

    private func applyItem(_ frame: ItemFrame, item: ResolvedItem) {
        var layers = items[frame.id] ?? ItemLayers()

        // Background
        if item.style.isVisible, frame.background != .zero {
            let layer = layers.background ?? makeBackgroundLayer(in: itemBackgrounds)
            layers.background = layer
            configure(layer, frame: frame.background, style: item.style)
        } else {
            removeBackground(layers.background)
            layers.background = nil
        }

        // Text comes from the controller's shared cache, which layout already
        // filled while measuring: an unchanged string is a dictionary hit and
        // the same CTLine, so TextLayer sees no change and does not redraw.
        // A changed string was shaped once for layout and is reused by every
        // display rather than shaped again per tree.
        if item.hasIcon {
            let layer = layers.icon ?? makeTextLayer()
            layer.allowsFontSmoothing = allowsFontSmoothing
            layers.icon = layer
            layer.shaped = shapes.shaped(item.icon, font: item.iconFont)
            let cgColor = item.iconColor.cgColor
            if layer.color != cgColor { layer.color = cgColor }
            place(layer, layoutRect: frame.icon)
        } else {
            layers.icon?.removeFromSuperlayer()
            layers.icon = nil
        }

        if item.hasLabel {
            let layer = layers.label ?? makeTextLayer()
            layer.allowsFontSmoothing = allowsFontSmoothing
            layers.label = layer
            layer.shaped = shapes.shaped(item.label, font: item.labelFont)
            let cgColor = item.labelColor.cgColor
            if layer.color != cgColor { layer.color = cgColor }
            place(layer, layoutRect: frame.label)
        } else {
            layers.label?.removeFromSuperlayer()
            layers.label = nil
        }

        items[frame.id] = layers
    }

    /// Positions a text layer so its glyphs are drawn where sketchybar draws
    /// them, in a box large enough to hold them.
    ///
    /// The layout rect and the drawing box are not the same thing. Layout
    /// measures ink width, because that is what sketchybar spaces items by; but
    /// ink is not anchored at the pen, so a layer sized to the ink box clips
    /// glyphs whose ink starts right of the pen or rises above it. `›` lost its
    /// right half and its top to exactly that.
    private func place(_ layer: TextLayer, layoutRect: CGRect) {
        guard let shaped = layer.shaped else { return }

        // sketchybar: bounds.origin.y = (uint32_t)(y - (ascent - descent) / 2).
        // The cast truncates, so the baseline always lands on a whole point.
        // Leaving it fractional rasterises every glyph slightly differently,
        // which showed up as 1-3pt differences in the gaps between digits even
        // though every item rect matched exactly.
        let baselineY = (layoutRect.midY - (shaped.ascent - shaped.descent) / 2).rounded(.down)
        let size = shaped.drawingSize
        let pen = shaped.penPoint

        let frame = CGRect(
            x: layoutRect.minX - pen.x,
            y: baselineY - pen.y,
            width: size.width,
            height: size.height
        )
        if layer.frame != frame { layer.frame = frame }
        if layer.penPoint != pen { layer.penPoint = pen }

        if BarLayerTree.traceText {
            let report = String(
                format: "text: layout.midY=%.2f asc=%.2f desc=%.2f baseline=%.2f frame.y=%.2f h=%.2f pen.y=%.2f flipped=%@\n",
                layoutRect.midY, shaped.ascent, shaped.descent, baselineY,
                frame.minY, frame.height, pen.y,
                layer.contentsAreFlipped() ? "YES" : "no")
            FileHandle.standardError.write(Data(report.utf8))
        }
    }

    // MARK: - Layer construction

    private func makeBackgroundLayer(in container: CALayer) -> CALayer {
        let layer = CALayer()
        layer.contentsScale = scale
        layer.actions = [
            "position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull(),
            "borderColor": NSNull(), "borderWidth": NSNull(), "cornerRadius": NSNull(),
            "contents": NSNull(), "hidden": NSNull(),
        ]
        container.addSublayer(layer)
        return layer
    }

    private func makeTextLayer() -> TextLayer {
        let layer = TextLayer()
        layer.contentsScale = scale
        layer.allowsFontSmoothing = allowsFontSmoothing
        textLayer.addSublayer(layer)
        return layer
    }

    private func configure(_ layer: CALayer, frame: CGRect, style: StyleSpec) {
        let key = ObjectIdentifier(layer)
        var state = backgrounds[key] ?? BackgroundState()
        defer { backgrounds[key] = state }

        if layer.frame != frame { layer.frame = frame }

        let background = style.color.cgColor
        if layer.backgroundColor != background { layer.backgroundColor = background }

        let radius = CGFloat(style.corner.radius)
        if layer.cornerRadius != radius { layer.cornerRadius = radius }
        let curve: CALayerCornerCurve = style.corner.style == .squircle ? .continuous : .circular
        if layer.cornerCurve != curve { layer.cornerCurve = curve }

        let borderWidth = CGFloat(style.borderWidth)
        if layer.borderWidth != borderWidth { layer.borderWidth = borderWidth }
        let borderColor = style.borderColor.cgColor
        if layer.borderColor != borderColor { layer.borderColor = borderColor }

        applyImage(style.image, to: layer, state: &state)
        applyShadow(style, to: layer, frame: frame, radius: radius, state: &state)
    }

    // The image is a child layer rather than the background's `contents`.
    // Setting `contents` would stretch the artwork to the whole pill and leave
    // `scale` and `offset` with nothing to act on; a child layer can be sized
    // to the artwork's natural size and placed independently.
    private func applyImage(_ image: ImageSpec?, to layer: CALayer, state: inout BackgroundState) {
        guard let image, let path = image.loadPath else {
            state.image?.removeFromSuperlayer()
            state.image = nil
            state.imagePath = nil
            return
        }

        // Only a new path, or one that failed to load last time, goes to the
        // cache. A missing file is retried on each update on purpose: artwork
        // written by a provider after startup must still appear.
        if state.imagePath != path || state.image == nil {
            if let cgImage = images.image(at: path) {
                let child = state.image ?? makeImageChild(of: layer)
                state.image = child
                child.contents = cgImage
                RenderCounters.countImageAssign()
                state.imagePath = path
                state.imagePixels = CGSize(width: cgImage.width, height: cgImage.height)
            } else {
                state.image?.removeFromSuperlayer()
                state.image = nil
                state.imagePath = nil
                return
            }
        }
        guard let child = state.image else { return }

        // Artwork pixel dimensions map to points 1:1 before `scale`, which is
        // what sketchybar does: a 40px coin at scale 0.38 is 15.2pt. Dividing
        // by the backing scale here would halve every image on a retina
        // display.
        let factor = CGFloat(image.scale)
        let size = CGSize(width: state.imagePixels.width * factor, height: state.imagePixels.height * factor)

        // Leading edge, vertically centred: the artwork is an icon sitting to
        // the left of the label, which reserves room with its padding.
        let frame = CGRect(
            x: CGFloat(image.offset.x),
            y: (layer.bounds.height - size.height) / 2 + CGFloat(image.offset.y),
            width: size.width,
            height: size.height
        )
        if child.frame != frame { child.frame = frame }
    }

    private func applyShadow(_ style: StyleSpec, to layer: CALayer, frame: CGRect, radius: CGFloat,
                             state: inout BackgroundState) {
        guard let shadow = style.shadow else {
            if layer.shadowOpacity != 0 { layer.shadowOpacity = 0 }
            if layer.shadowPath != nil { layer.shadowPath = nil }
            state.shadowGeometry = nil
            return
        }

        let color = shadow.color.cgColor
        if layer.shadowColor != color { layer.shadowColor = color }
        let blur = CGFloat(shadow.radius)
        if layer.shadowRadius != blur { layer.shadowRadius = blur }
        let opacity = Float(shadow.opacity)
        if layer.shadowOpacity != opacity { layer.shadowOpacity = opacity }
        let offset = CGSize(width: shadow.offset.x, height: shadow.offset.y)
        if layer.shadowOffset != offset { layer.shadowOffset = offset }

        // Without a shadowPath the compositor derives the shadow from the
        // layer's rendered alpha, which is an offscreen pass on every frame
        // the layer is composited. An opaque fill's alpha is exactly the
        // rounded rect, so the path is equivalent there. A translucent or
        // clear fill casts a shadow only where its border or artwork is, and
        // a filled path would change that look, so those keep the derived
        // shadow and its cost.
        guard style.color.alpha >= 1 else {
            if layer.shadowPath != nil { layer.shadowPath = nil }
            state.shadowGeometry = nil
            return
        }
        let geometry = ShadowGeometry(size: frame.size, radius: radius)
        guard state.shadowGeometry != geometry else { return }
        state.shadowGeometry = geometry
        let bounds = CGRect(origin: .zero, size: frame.size)
        // CGPath traps on a corner larger than half a side.
        let corner = max(0, min(radius, bounds.width / 2, bounds.height / 2))
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: corner, cornerHeight: corner, transform: nil)
    }

    private func makeImageChild(of parent: CALayer) -> CALayer {
        let child = CALayer()
        child.contentsScale = scale
        child.contentsGravity = .resizeAspect
        child.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull()]
        parent.addSublayer(child)
        return child
    }

    private func removeBackground(_ layer: CALayer?) {
        guard let layer else { return }
        backgrounds.removeValue(forKey: ObjectIdentifier(layer))?.image?.removeFromSuperlayer()
        layer.removeFromSuperlayer()
    }

    /// Makes the next apply look every image up again, after the shared
    /// cache was cleared by a reload. Child layers keep their contents until
    /// then, so a reload never blanks the artwork for a frame.
    @_spi(Testing) public func forgetAppliedImages() {
        for key in backgrounds.keys { backgrounds[key]?.imagePath = nil }
    }

    /// Diagnostics for tests: how many artwork layers this tree holds.
    @_spi(Testing) public var imageLayerCount: Int {
        backgrounds.values.filter { $0.image != nil }.count
    }

    @_spi(Testing) public var itemCount: Int { items.count }
}
