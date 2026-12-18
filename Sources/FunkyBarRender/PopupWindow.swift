import AppKit
import FunkyBarCore
import ImageIO

/// A popup hanging below one bar item.
///
/// Its own panel rather than a layer inside the bar, because it extends past
/// the bar's bounds and needs to receive clicks of its own. Rows come from the
/// provider; the config styles them.
///
/// Upstream builds popups by removing and re-adding sketchybar items on every
/// open, which is why the user's ports script regenerates its rows with a
/// shell loop and needs a separate `rebuild` path to avoid flashing. Here the
/// rows are data and the panel is reused.
@MainActor
@_spi(Testing) public final class PopupWindow {

    /// Row geometry, kept simple: a vertical stack sized to the widest row.
    private struct RowLayout {
        let row: PopupRow
        let shapedIcon: ShapedText?
        let shapedLabel: ShapedText?
        let frame: CGRect
        let icon: CGRect
        let label: CGRect
    }

    private let panel: BarPanel
    private let view: BarView
    private let root: CALayer
    private let content = CALayer()
    private let shapes: ShapedTextCache

    /// Everything `apply` depends on. An open popup is refreshed on every
    /// node change, which under a seconds clock is every second; when none of
    /// this moved, the refresh is a comparison and nothing else.
    private struct Inputs: Equatable {
        let rows: [PopupRow]
        let spec: PopupSpec
        let defaults: DefaultsConfig
        let anchor: CGRect
        let screen: CGRect
        let barConfig: BarConfig
        let contentsScale: CGFloat
        let uiScale: CGFloat
    }
    private var applied: Inputs?

    private var rows: [RowLayout] = []
    private var rowLayers: [String: (background: CALayer, icon: TextLayer, label: TextLayer)] = [:]
    private var backdrop: CALayer?
    private var contentHeight: CGFloat = 0
    private var scrollOffset: CGFloat = 0

    private(set) var itemID: String
    private(set) var isVisible = false

    var onRowClick: ((String, PopupRow) -> Void)?
    /// Reports the mouse leaving the popup, for `mouse_exit` dismissal.
    var onMouseExit: (() -> Void)?
    /// Reports the pointer moving inside the popup, so a hover popup's
    /// pending close can be cancelled when the pointer reaches it.
    var onMouseInside: (() -> Void)?

    public init(itemID: String, config: BarConfig, shapes: ShapedTextCache = ShapedTextCache()) {
        self.itemID = itemID
        self.shapes = shapes

        panel = BarPanel(frame: CGRect(x: 0, y: 0, width: 10, height: 10), config: config)
        view = BarView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        panel.contentView = view
        // Unlike the bar, a popup is small and transient, so it takes events
        // over its whole area rather than only over rows.
        panel.ignoresMouseEvents = false
        root = view.layer!
        root.masksToBounds = true
        root.addSublayer(content)

        view.onMouseDown = { [weak self] point, button, _ in
            guard button == .left, let self else { return }
            let local = CGPoint(x: point.x, y: point.y - self.content.frame.minY)
            guard let hit = self.rows.first(where: { $0.frame.contains(local) })
            else { return }
            guard hit.row.action != nil else { return }
            self.onRowClick?(self.itemID, hit.row)
        }
        view.onMouseMoved = { [weak self] point in
            if point == nil { self?.onMouseExit?() } else { self?.onMouseInside?() }
        }
        view.onScroll = { [weak self] _, delta, precise in
            guard let self else { return }
            self.scrollOffset = min(max(0, self.scrollOffset - delta * (precise ? 1 : 12)),
                                    max(0, self.contentHeight - self.root.bounds.height))
            self.positionContent()
        }
    }

    // MARK: - Content

    /// Lays the rows out and sizes the panel to fit. Returns false, having
    /// done nothing, when every input matches the last call.
    @discardableResult
    public func apply(
        rows newRows: [PopupRow],
        spec: PopupSpec,
        defaults: DefaultsConfig,
        anchor: CGRect,
        screen: NSScreen,
        barConfig: BarConfig,
        contentsScale: CGFloat,
        uiScale: CGFloat = 1
    ) -> Bool {
        let inputs = Inputs(rows: newRows, spec: spec, defaults: defaults, anchor: anchor,
                            screen: screen.visibleFrame, barConfig: barConfig,
                            contentsScale: contentsScale, uiScale: uiScale)
        guard inputs != applied else { return false }
        applied = inputs
        // A popup on a scaled display is laid out at the larger size directly,
        // rather than transformed as the bar is: its root clips, rounds its
        // corners and scrolls, and all of that is simpler in real points.
        let defaults = defaults.scaled(by: Double(uiScale))
        let spec = spec.scaled(by: Double(uiScale))

        let newRows = newRows.isEmpty
            ? [PopupRow(id: "empty", label: "No data available")] : newRows
        let iconFont = defaults.icon.font
        let labelFont = defaults.label.font
        let iconPadding = defaults.icon.padding
        let labelPadding = defaults.label.padding
        let rowHeight = max(20 * uiScale, max(iconFont.size, labelFont.size) + 10 * uiScale)
        let insets = spec.style.padding

        // Two columns: icons left-aligned, labels aligned to the widest icon,
        // so ports and process names line up instead of ragging.
        // Shaped once here and handed to the draw pass; the measuring pass
        // and the drawing pass used to shape every row separately.
        var iconWidths: [CGFloat] = []
        var labelWidths: [CGFloat] = []
        var shapedRows: [(icon: ShapedText?, label: ShapedText?)] = []
        for row in newRows {
            let icon = shapes.shaped(row.icon, font: iconFont)
            let label = shapes.shaped(row.label, font: labelFont)
            shapedRows.append((icon, label))
            iconWidths.append(icon?.width ?? 0)
            labelWidths.append(label?.width ?? 0)
        }
        let iconColumn = iconWidths.max() ?? 0
        let labelColumn = labelWidths.max() ?? 0

        // Columns line the labels up, which suits a port list; compact puts
        // each label straight after its icon, as sketchybar's rows do and at a
        // noticeably narrower popup.
        let useColumns = spec.rowAlignment == .columns
        let contentWidth: CGFloat
        if useColumns {
            contentWidth = iconPadding.horizontal + iconColumn
                + labelPadding.horizontal + labelColumn
        } else {
            contentWidth = zip(iconWidths, labelWidths)
                .map { iconPadding.horizontal + $0 + labelPadding.horizontal + $1 }
                .max() ?? 0
        }
        let width = contentWidth + insets.horizontal
        let height = CGFloat(newRows.count) * rowHeight + insets.vertical

        var laid: [RowLayout] = []
        for (index, row) in newRows.enumerated() {
            // Top-down visually; the view's origin is bottom-left.
            let top = height - insets.top - CGFloat(index + 1) * rowHeight
            let frame = CGRect(x: insets.leading, y: top, width: contentWidth, height: rowHeight)

            let iconWidth = iconWidths[index]
            let labelWidth = labelWidths[index]
            let iconX = frame.minX + iconPadding.leading
            let labelX = useColumns
                ? frame.minX + iconPadding.horizontal + iconColumn + labelPadding.leading
                : iconX + iconWidth + iconPadding.trailing + labelPadding.leading

            laid.append(RowLayout(
                row: row,
                shapedIcon: shapedRows[index].icon,
                shapedLabel: shapedRows[index].label,
                frame: frame,
                icon: CGRect(x: iconX, y: frame.midY - iconFont.size / 2,
                             width: iconWidth, height: iconFont.size),
                label: CGRect(x: labelX, y: frame.midY - labelFont.size / 2,
                              width: labelWidth, height: labelFont.size)
            ))
        }
        rows = laid

        let frame = PopupPlacement.frame(size: CGSize(width: width, height: height),
                                         anchor: anchor, screen: screen.visibleFrame,
                                         edge: barConfig.edge, alignment: spec.alignment)
        contentHeight = height
        scrollOffset = min(scrollOffset, max(0, height - frame.height))
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        let viewFrame = CGRect(origin: .zero, size: frame.size)
        if view.frame != viewFrame { view.frame = viewFrame }
        panel.apply(barConfig)

        draw(spec: spec, defaults: defaults, size: frame.size,
             contentsScale: contentsScale)
        return true
    }

    private func positionContent() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = CGRect(x: 0, y: root.bounds.height - contentHeight + scrollOffset,
                               width: root.bounds.width, height: contentHeight)
        CATransaction.commit()
    }

    private func draw(spec: PopupSpec, defaults: DefaultsConfig, size: CGSize, contentsScale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        root.frame = CGRect(origin: .zero, size: size)
        root.cornerRadius = CGFloat(spec.style.corner.radius)
        root.cornerCurve = spec.style.corner.style == .squircle ? .continuous : .circular
        positionContent()

        let backdropLayer = backdrop ?? {
            let layer = CALayer()
            root.insertSublayer(layer, at: 0)
            backdrop = layer
            return layer
        }()
        backdropLayer.contentsScale = contentsScale
        backdropLayer.frame = CGRect(origin: .zero, size: size)
        backdropLayer.backgroundColor = spec.style.color.cgColor
        backdropLayer.borderColor = spec.style.borderColor.cgColor
        backdropLayer.borderWidth = CGFloat(spec.style.borderWidth)
        backdropLayer.cornerRadius = CGFloat(spec.style.corner.radius)
        backdropLayer.cornerCurve = root.cornerCurve

        var live = Set<String>()
        for layout in rows {
            live.insert(layout.row.id)
            let layers = rowLayers[layout.row.id] ?? {
                let background = CALayer()
                let icon = TextLayer()
                let label = TextLayer()
                for layer in [background, icon, label] as [CALayer] {
                    layer.contentsScale = contentsScale
                    content.addSublayer(layer)
                }
                rowLayers[layout.row.id] = (background, icon, label)
                return (background, icon, label)
            }()

            for layer in [layers.background, layers.icon, layers.label] as [CALayer]
                where layer.contentsScale != contentsScale {
                // TextLayer's setters skip unchanged values now, so nothing
                // else invalidates a row whose only change is the scale.
                layer.contentsScale = contentsScale
                layer.setNeedsDisplay()
            }

            layers.background.frame = layout.frame
            layers.background.backgroundColor = NSColor.clear.cgColor

            let color = (layout.row.color ?? defaults.label.color).cgColor
            configure(layers.icon, shaped: layout.shapedIcon, color: color, rect: layout.icon)
            configure(layers.label, shaped: layout.shapedLabel, color: color, rect: layout.label)
        }

        for (id, layers) in rowLayers where !live.contains(id) {
            layers.background.removeFromSuperlayer()
            layers.icon.removeFromSuperlayer()
            layers.label.removeFromSuperlayer()
            rowLayers.removeValue(forKey: id)
        }

        CATransaction.commit()
    }

    private func configure(_ layer: TextLayer, shaped: ShapedText?, color: CGColor, rect: CGRect) {
        guard let shaped else {
            if !layer.isHidden { layer.isHidden = true }
            return
        }
        if layer.isHidden { layer.isHidden = false }
        layer.shaped = shaped
        layer.color = color

        let pen = shaped.penPoint
        let baselineY = (rect.midY - (shaped.ascent - shaped.descent) / 2).rounded(.down)
        let frame = CGRect(
            x: rect.minX - pen.x,
            y: baselineY - pen.y,
            width: shaped.drawingSize.width,
            height: shaped.drawingSize.height
        )
        if layer.frame != frame { layer.frame = frame }
        layer.penPoint = pen
    }

    // MARK: - Visibility

    func show() {
        guard !isVisible else { return }
        isVisible = true
        panel.orderFrontRegardless()
    }

    /// Hides the panel and drops the row layers with their bitmaps.
    ///
    /// A hidden popup used to keep every row rasterised until the next
    /// reload; for a ports list that is a bitmap per icon and label per row,
    /// held for something nobody can see. Reopening re-applies from scratch,
    /// which is one shaping pass from a warm cache.
    @_spi(Testing) public func hide() {
        guard isVisible else { return }
        isVisible = false
        panel.orderOut(nil)
        releaseRows()
    }

    private func releaseRows() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layers in rowLayers.values {
            layers.background.removeFromSuperlayer()
            layers.icon.removeFromSuperlayer()
            layers.label.removeFromSuperlayer()
        }
        CATransaction.commit()
        rowLayers.removeAll()
        rows.removeAll()
        applied = nil
    }

    @_spi(Testing) public var rowLayerCount: Int { rowLayers.count }
    @_spi(Testing) public var frame: CGRect { panel.frame }

    /// Puts the popup in the visible state without ordering the panel in, so
    /// a test can exercise `hide` without putting a window on screen.
    @_spi(Testing) public func markVisibleForTesting() { isVisible = true }

    func close() {
        hide()
        releaseRows()
        panel.close()
    }

    /// Renders the popup to a PNG, for the same reason the bar can: property
    /// comparison cannot see a drawing mistake.
    @discardableResult
    func capture(to path: String, scale: CGFloat = 2) -> Bool {
        let bounds = root.bounds
        let pixelWidth = Int((bounds.width * scale).rounded(.up))
        let pixelHeight = Int((bounds.height * scale).rounded(.up))
        guard pixelWidth > 0, pixelHeight > 0,
              let context = CGContext(
                data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                bytesPerRow: pixelWidth * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return false }

        context.setFillColor(CGColor(srgbRed: 0.15, green: 0.32, blue: 0.55, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.scaleBy(x: scale, y: scale)
        root.render(in: context)

        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(
                URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }

    /// True when the point, in screen coordinates, is inside the popup.
    ///
    /// Inclusive on every edge: `NSEvent.mouseLocation` reports the topmost
    /// pixel row of a screen as `maxY`, which a half-open `contains` misses.
    func contains(screenPoint: CGPoint) -> Bool {
        isVisible && panel.frame.containsPointer(screenPoint)
    }
}

// MARK: - Scaling

// Only what a popup reads: its fonts, paddings, corner and border. A popup
// does not draw item backgrounds, images or shadows.

private extension Insets {
    func scaled(by factor: Double) -> Insets {
        Insets(top: top * factor, leading: leading * factor,
               bottom: bottom * factor, trailing: trailing * factor)
    }
}

private extension TextSpec {
    func scaled(by factor: Double) -> TextSpec {
        var copy = self
        copy.font.size *= factor
        copy.padding = padding.scaled(by: factor)
        return copy
    }
}

private extension DefaultsConfig {
    func scaled(by factor: Double) -> DefaultsConfig {
        guard factor != 1 else { return self }
        var copy = self
        copy.icon = icon.scaled(by: factor)
        copy.label = label.scaled(by: factor)
        return copy
    }
}

private extension PopupSpec {
    func scaled(by factor: Double) -> PopupSpec {
        guard factor != 1 else { return self }
        var copy = self
        copy.style.padding = style.padding.scaled(by: factor)
        copy.style.borderWidth = style.borderWidth * factor
        copy.style.corner.radius = style.corner.radius * factor
        return copy
    }
}
