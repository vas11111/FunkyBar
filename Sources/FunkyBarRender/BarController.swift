import AppKit
import FunkyBarCore
import ImageIO
import UniformTypeIdentifiers

/// What the bar reports back to the daemon.
public struct BarEvent: Sendable {
    public enum Kind: Sendable {
        case click(MouseButton)
        case scroll(delta: Double, precise: Bool)
        case hoverEnter
        case hoverExit
    }

    public let itemID: String
    public let kind: Kind
    /// Which display the event happened on. Without this a popup anchors to
    /// whichever display a dictionary happens to yield first, which is upstream
    /// issue #742: the popup opens on the wrong screen.
    public let displayID: CGDirectDisplayID

    public init(itemID: String, kind: Kind, displayID: CGDirectDisplayID = 0) {
        self.itemID = itemID
        self.kind = kind
        self.displayID = displayID
    }
}

/// One display's bar.
@MainActor
final class BarDisplay {
    let panel: BarPanel
    let view: BarView
    let tree: BarLayerTree
    private(set) var screen: NSScreen
    private(set) var lastLayout: BarLayout?

    /// `[[bar.display_scale]]` for this display; 1 when no rule matches.
    private(set) var scale: CGFloat

    init(screen: NSScreen, config: BarConfig, shapes: ShapedTextCache, images: ImageCache) {
        self.screen = screen
        scale = BarDisplay.uiScale(for: screen, config: config)
        let frame = BarDisplay.frame(for: screen, config: config, scale: scale)

        panel = BarPanel(frame: frame, config: config)
        view = BarView(frame: CGRect(origin: .zero, size: frame.size))
        panel.contentView = view

        tree = BarLayerTree(root: view.layer!, shapes: shapes, images: images)
        tree.setUIScale(scale)
        tree.setContentsScale(BarDisplay.renderScale(for: screen) * scale)
    }

    /// The configured scale for a screen. "main" is the display with the menu
    /// bar, `NSScreen.screens.first`; `NSScreen.main` follows keyboard focus,
    /// which would resize the bar as focus moved between displays.
    static func uiScale(for screen: NSScreen, config: BarConfig) -> CGFloat {
        guard !config.displayScales.isEmpty else { return 1 }
        let screens = NSScreen.screens
        let index = (screens.firstIndex(of: screen) ?? -1) + 1
        return CGFloat(config.scale(forDisplayNamed: screen.localizedName, index: index,
                                    isMain: screens.first == screen))
    }

    /// sketchybar calls SLSSetWindowResolution(window, 2.0) on every window
    /// regardless of the display it lands on, so its text is supersampled on a
    /// non-retina monitor. Following backingScaleFactor instead renders at 1x
    /// there, which reads as thinner and smaller beside it.
    static func renderScale(for screen: NSScreen) -> CGFloat {
        max(2, screen.backingScaleFactor)
    }

    /// The panel's frame. Height, margin and offset are in layout points, so
    /// they grow with the display's scale; the width still spans the screen.
    static func frame(for screen: NSScreen, config: BarConfig, scale: CGFloat = 1) -> CGRect {
        let visible = screen.frame
        let width = max(1, visible.width - config.margin.horizontal * scale)
        let x = visible.minX + config.margin.leading * scale + config.offset.x * scale
        let height = config.height * scale

        // The offset moves the bar, not its contents. sketchybar's windows sit
        // at screen y=4 with y_offset=4, so a positive offset pushes a top bar
        // down from the screen edge. Applying it to the contents instead left
        // every pill 8pt high: 4pt from moving them the wrong way, 4pt from not
        // moving the bar.
        let y: CGFloat
        switch config.edge {
        case .top:
            y = visible.maxY - height - (config.margin.top + config.offset.y) * scale
        case .bottom:
            y = visible.minY + (config.margin.bottom + config.offset.y) * scale
        }

        return CGRect(x: x, y: y, width: width, height: height)
    }

    func reposition(config: BarConfig) {
        scale = BarDisplay.uiScale(for: screen, config: config)
        tree.setUIScale(scale)
        let frame = BarDisplay.frame(for: screen, config: config, scale: scale)
        if panel.frame != frame {
            panel.setFrame(frame, display: false)
        }
        // Checked separately: AppKit can resize the content view on its own
        // when the frame changes, and a mismatch here misplaces every item.
        let viewFrame = CGRect(origin: .zero, size: frame.size)
        if view.frame != viewFrame { view.frame = viewFrame }
        panel.apply(config)
        tree.setContentsScale(BarDisplay.renderScale(for: screen) * scale)
    }

    func update(screen: NSScreen) {
        self.screen = screen
    }

    func apply(nodes: [ResolvedNode], config: BarConfig, measuring: any TextMeasuring) {
        tree.allowsFontSmoothing = config.fontSmoothing
        let result = LayoutEngine.layout(
            nodes: nodes,
            bar: config,
            width: panel.frame.width / scale,
            measuring: measuring
        )
        lastLayout = result
        tree.apply(layout: result, nodes: nodes, config: config)
    }

    func invalidateImages() { tree.forgetAppliedImages() }

    /// The topmost item under a point in panel coordinates, or nil.
    func hitTest(_ point: CGPoint) -> String? {
        lastLayout?.hitTest(CGPoint(x: point.x / scale, y: point.y / scale))
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func close() {
        panel.orderOut(nil)
        panel.close()
    }
}

/// Owns one bar per display and keeps them in step with the config.
@MainActor
public final class BarController {

    public var onEvent: ((BarEvent) -> Void)?

    private var displays: [CGDirectDisplayID: BarDisplay] = [:]
    private var config: BarConfig
    private var nodes: [ResolvedNode] = []
    /// One shaping cache and one image cache for every display and popup.
    /// The shaping cache is also the layout measurer, so a string shaped to
    /// measure it is the same one drawn on each display.
    private let measuring = ShapedTextCache()
    private let images = ImageCache()
    private var hovered: String?
    private var hoveredDisplay: CGDirectDisplayID?
    private var hoverWork: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?
    private var popups: [String: PopupWindow] = [:]
    private var popupRows: [String: [PopupRow]] = [:]
    private var outsideClickMonitor: Any?
    private var pointerMonitor: Any?
    private var popupTimeout: DispatchWorkItem?
    private var hoverPopup = HoverPopupState()
    private var hoverCloseWork: DispatchWorkItem?
    /// How long a hover popup survives the pointer leaving it or its item, so
    /// crossing the gap between the two does not close it.
    public var hoverCloseGrace: TimeInterval = 0.3
    /// Whether any panel currently takes mouse events, for the early-out.
    private var anyPanelInteractive = false

    /// Fired when a popup row with an action is clicked.
    public var onPopupAction: ((String, String) -> Void)?
    /// Suspended while the screens are asleep, so nothing lays out or draws.
    private(set) var isSuspended = false

    public init(config: BarConfig = BarConfig()) {
        self.config = config
        observeScreenChanges()
        observePointer()
    }

    // MARK: - Pointer

    /// Makes each panel interactive only while the pointer is over an item.
    ///
    /// The bar spans the whole width of its display. A panel that accepts mouse
    /// events everywhere therefore owns the entire top edge of the screen,
    /// which stops an auto-hidden menu bar from revealing and makes its items
    /// unclickable. SketchyBar avoids this by having one window per item, so
    /// the space between items belongs to nobody.
    ///
    /// Here the panel stays click-through and is switched on only over an item,
    /// which reproduces that behaviour with one window.
    private func observePointer() {
        // A global monitor sees the pointer while the panel is click-through;
        // once it is interactive the events come to the view instead, which
        // calls the same evaluation.
        pointerMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved(to: NSEvent.mouseLocation) }
        }
    }

    private func pointerMoved(to screenPoint: CGPoint) {
        // The global monitor fires on every pointer move anywhere on the
        // system. Away from every bar, with nothing hovered and every panel
        // already click-through, there is nothing to update.
        if hovered == nil, !anyPanelInteractive,
           !displays.values.contains(where: { $0.panel.frame.containsPointer(screenPoint) }) {
            return
        }

        var hitItem: String?
        var hitDisplay: CGDirectDisplayID?
        var interactive = false

        for (id, display) in displays {
            let frame = display.panel.frame
            var item: String?
            if frame.containsPointer(screenPoint) {
                // The layout's hit test is half-open, and the pointer at the
                // very top of a screen reports y == maxY, so pull it inside.
                let local = CGPoint(
                    x: screenPoint.x - frame.minX,
                    y: min(screenPoint.y - frame.minY, frame.height.nextDown)
                )
                item = display.hitTest(local)
            }
            // Interactive only over an item; everywhere else the pointer falls
            // through to whatever is beneath, including the menu bar. Compared
            // first because the setter reaches the window server, and this
            // ran for every panel on every system-wide mouse move.
            let ignores = item == nil
            if display.panel.ignoresMouseEvents != ignores { display.panel.ignoresMouseEvents = ignores }
            if !ignores { interactive = true }
            if let item {
                hitItem = item
                hitDisplay = id
            }
        }
        anyPanelInteractive = interactive

        guard hitItem != hovered || hitDisplay != hoveredDisplay else { return }
        hoverWork?.cancel()
        hoverWork = nil
        if let previous = hovered {
            onEvent?(BarEvent(itemID: previous, kind: .hoverExit, displayID: hoveredDisplay ?? 0))
        }
        hovered = hitItem
        hoveredDisplay = hitDisplay
        if let hitItem, let hitDisplay {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.hovered == hitItem, self.hoveredDisplay == hitDisplay else { return }
                    self.onEvent?(BarEvent(itemID: hitItem, kind: .hoverEnter, displayID: hitDisplay))
                }
            }
            hoverWork = work
            if config.hoverActivationDelay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + config.hoverActivationDelay, execute: work)
            } else { work.perform() }
        }
    }

    // MARK: - Config

    public func apply(config newConfig: BarConfig) {
        apply(config: newConfig, nodes: nodes)
    }

    /// Applies a reloaded config together with the nodes resolved from it,
    /// in one layout pass and one transaction per display.
    ///
    /// A reload used to clear the nodes, redraw the new config with no items
    /// (removing every item layer), and only then re-resolve and recreate them
    /// all on the next turn. That could present a blank bar for a frame on
    /// every save of the config, and threw away layers that had not changed.
    public func apply(config newConfig: BarConfig, nodes newNodes: [ResolvedNode]) {
        config = newConfig
        nodes = newNodes
        // A reload may have changed fonts or sizes, or installed a font that
        // was missing, and rebuilding these caches costs far less than
        // shipping stale metrics or a stale fallback.
        FontResolver.invalidate()
        measuring.invalidate()
        images.invalidate()
        for display in displays.values { display.invalidateImages() }
        // Repositions every existing display and creates any new one.
        syncDisplays()
        redraw()
        prunePopups()
    }

    public func apply(nodes newNodes: [ResolvedNode]) {
        guard nodes != newNodes else { return }
        nodes = newNodes
        redraw()
        prunePopups()
        guard !isSuspended else { return }
        // A visible popup must follow its provider, not freeze at whatever was
        // true when it opened. The popup compares its inputs, so a tick that
        // changed some other item costs a comparison here, not a redraw.
        for (id, popup) in popups where popup.isVisible { refreshPopup(id) }
    }

    /// Drops popup windows whose item no longer exists.
    ///
    /// A repeated item's clones come and go with its provider, and each
    /// opened clone left a panel behind until the next reload.
    private func prunePopups() {
        guard !popups.isEmpty else { return }
        var live = Set<String>()
        for node in nodes {
            switch node {
            case .item(let item): live.insert(item.id)
            case .group(let group): for item in group.items { live.insert(item.id) }
            }
        }
        for (id, popup) in popups where !live.contains(id) {
            closePopup(id)
            popup.close()
            popups.removeValue(forKey: id)
            popupDisplay.removeValue(forKey: id)
        }
    }

    /// Latest popup contents for an item, supplied by its provider.
    public func setPopupRows(_ rows: [PopupRow], for itemID: String) {
        guard popupRows[itemID] != rows else { return }
        popupRows[itemID] = rows
        if popups[itemID]?.isVisible == true { refreshPopup(itemID) }
    }

    /// A successful config reload starts with fresh provider and popup state.
    public func resetContent() {
        closeAllPopups()
        for popup in popups.values { popup.close() }
        popups.removeAll()
        popupRows.removeAll()
        popupDisplay.removeAll()
        popupConfig = nil
        // The nodes stay: the reload applies its own in one pass, and until
        // then the bar keeps showing what it had rather than nothing.
        hovered = nil
        hoveredDisplay = nil
        hoverWork?.cancel()
        hoverWork = nil
        cancelHoverClose()
        hoverPopup = HoverPopupState()
    }

    // MARK: - Popups

    public func togglePopup(for itemID: String, config: Config, on displayID: CGDirectDisplayID = 0) {
        if popups[itemID]?.isVisible == true {
            closePopup(itemID)
        } else {
            openPopup(itemID, config: config, on: displayID)
        }
    }

    // MARK: Hover popups

    /// The pointer settled on an item whose popup opens on hover.
    ///
    /// Opens, never toggles. Toggling closed the popup when the pointer came
    /// back to the item, and nothing closed it when the pointer simply left,
    /// since the default dismissal is a click outside.
    public func hoverEntered(_ itemID: String, config: Config, on displayID: CGDirectDisplayID = 0) {
        cancelHoverClose()
        let isOpen = popups[itemID]?.isVisible == true
        guard hoverPopup.enter(itemID, isOpen: isOpen) else { return }
        openPopup(itemID, config: config, on: displayID)
        // Opening can fail (no layout yet, suspended); do not remember a
        // popup that is not there.
        if popups[itemID]?.isVisible != true { hoverPopup.closed(itemID) }
    }

    /// The pointer left an item. Closes its hover popup after a grace period
    /// unless the pointer is back on the item or inside the popup by then.
    public func hoverExited(_ itemID: String) {
        guard let token = hoverPopup.exit(itemID) else { return }
        scheduleHoverClose(itemID, token: token)
    }

    private func scheduleHoverClose(_ itemID: String, token: Int) {
        hoverCloseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let pointer = NSEvent.mouseLocation
                let onItem = self.hovered == itemID
                let inPopup = self.popups[itemID]?.contains(screenPoint: pointer) == true
                if self.hoverPopup.graceEnded(token, pointerOnItem: onItem, pointerInPopup: inPopup) {
                    self.closePopup(itemID)
                }
            }
        }
        hoverCloseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hoverCloseGrace, execute: work)
    }

    private func cancelHoverClose() {
        hoverCloseWork?.cancel()
        hoverCloseWork = nil
        hoverPopup.cancelPendingClose()
    }

    /// Opens a popup and renders it, for diagnostics.
    @discardableResult
    public func capturePopup(_ itemID: String, config: Config, to path: String) -> Bool {
        openPopup(itemID, config: config, on: NSScreen.main?.displayID ?? 0)
        guard let popup = popups[itemID] else { return false }
        return popup.capture(to: path)
    }

    public func closeAllPopups() {
        for id in popups.keys { closePopup(id) }
    }

    private func popupSpec(for itemID: String, in config: Config) -> PopupSpec? {
        config.item(withID: itemID)?.popup
    }

    private var popupConfig: Config?

    private var popupDisplay: [String: CGDirectDisplayID] = [:]

    private func openPopup(_ itemID: String, config: Config, on displayID: CGDirectDisplayID = 0) {
        guard !isSuspended else { return }
        guard let spec = popupSpec(for: itemID, in: config) else { return }
        // Only one open at a time; two popups on a status bar is never wanted.
        closeAllPopups()
        popupConfig = config
        popupDisplay[itemID] = displayID

        let popup = popups[itemID] ?? {
            let created = PopupWindow(itemID: itemID, config: self.config, shapes: self.measuring)
            created.onRowClick = { [weak self] item, row in
                guard let action = row.action else { return }
                self?.onPopupAction?(item, action)
            }
            created.onMouseExit = { [weak self] in
                guard let self else { return }
                // Leaving a hover popup starts the same grace period as
                // leaving its item.
                self.hoverExited(itemID)
                guard let config = self.popupConfig,
                      let spec = self.popupSpec(for: itemID, in: config) else { return }
                guard spec.dismiss.contains(.mouseExit) else { return }
                self.closePopup(itemID)
            }
            created.onMouseInside = { [weak self] in
                guard let self, self.hoverPopup.item == itemID, self.hoverPopup.pendingClose != nil else { return }
                self.cancelHoverClose()
            }
            popups[itemID] = created
            return created
        }()

        guard refreshPopup(itemID) else { return }
        popup.show()
        installDismissal(for: itemID, spec: spec)
    }

    @discardableResult
    private func refreshPopup(_ itemID: String) -> Bool {
        guard let popup = popups[itemID],
              let config = popupConfig,
              let spec = popupSpec(for: itemID, in: config),
              let display = popupDisplay[itemID].flatMap({ displays[$0] })
                ?? displays.values.first(where: { $0.lastLayout?.item(itemID) != nil })
                ?? displays.values.first,
              let frame = display.lastLayout?.item(itemID)
        else { closePopup(itemID); return false }

        // The anchor is the item's pill in screen coordinates.
        let box = frame.background == .zero ? frame.frame : frame.background
        let scale = display.scale
        let anchor = CGRect(
            x: display.panel.frame.minX + box.minX * scale,
            y: display.panel.frame.minY + box.minY * scale,
            width: box.width * scale,
            height: box.height * scale
        )

        let templateID = config.item(withID: itemID).flatMap { item in
            item.repeatValue == nil ? nil : item.templateID
        }
        popup.apply(
            rows: popupRows[itemID] ?? templateID.flatMap { popupRows[$0] } ?? [],
            spec: spec,
            defaults: config.defaults,
            anchor: anchor,
            screen: display.screen,
            barConfig: self.config,
            contentsScale: BarDisplay.renderScale(for: display.screen),
            uiScale: scale
        )
        return true
    }

    private func closePopup(_ itemID: String) {
        // Only a popup that is actually open ends hover tracking. Opening one
        // calls closeAllPopups(), which reaches this item's own hidden window;
        // clearing the state there forgot the hover popup it was opening, so
        // from the second hover on it never closed on exit.
        guard popups[itemID]?.isVisible == true else { return }
        hoverPopup.closed(itemID)
        if hoverPopup.item == nil { hoverCloseWork?.cancel(); hoverCloseWork = nil }
        popups[itemID]?.hide()
        removeDismissal()
    }

    private func installDismissal(for itemID: String, spec: PopupSpec) {
        removeDismissal()

        if spec.dismiss.contains(.clickOutside) {
            // A global monitor sees clicks destined for other applications,
            // which is the only way to notice a click that never reaches us.
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let mouse = NSEvent.mouseLocation
                    guard self.popups[itemID]?.contains(screenPoint: mouse) != true else { return }
                    self.closePopup(itemID)
                }
            }
        }

        // Several timeouts can be listed; the earliest is the one that ends
        // the popup. Scheduling each in turn kept only the last one's work
        // item, so a later, longer timeout silently replaced a shorter one.
        var seconds: Double?
        for case .timeout(let value) in spec.dismiss { seconds = min(seconds ?? value, value) }
        if let seconds {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.closePopup(itemID) }
            }
            popupTimeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }

    private func removeDismissal() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        popupTimeout?.cancel()
        popupTimeout = nil
    }

    private func redraw() {
        guard !isSuspended else { return }
        for display in displays.values {
            display.apply(nodes: nodes, config: config, measuring: measuring)
        }
        pointerMoved(to: NSEvent.mouseLocation)
    }

    // MARK: - Displays

    public func start() {
        if pointerMonitor == nil { observePointer() }
        if screenObserver == nil { observeScreenChanges() }
        syncDisplays()
        for display in displays.values { display.show() }
        redraw()
    }

    public func stop() {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        hoverWork?.cancel()
        hoverWork = nil
        hovered = nil
        hoveredDisplay = nil
        cancelHoverClose()
        hoverPopup = HoverPopupState()
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
        pointerMonitor = nil
        removeDismissal()
        for popup in popups.values { popup.close() }
        popups.removeAll()
        popupDisplay.removeAll()
        for display in displays.values { display.close() }
        displays.removeAll()
    }

    private func targetScreens() -> [NSScreen] {
        let all = NSScreen.screens
        switch config.displays {
        case .all:
            return all
        case .main:
            return NSScreen.main.map { [$0] } ?? Array(all.prefix(1))
        case .indices(let indices):
            return indices.compactMap { index in
                let zeroBased = index - 1
                return all.indices.contains(zeroBased) ? all[zeroBased] : nil
            }
        }
    }

    private func syncDisplays() {
        let screens = targetScreens()
        var live = Set<CGDirectDisplayID>()

        for screen in screens {
            guard let id = screen.displayID else { continue }
            live.insert(id)

            if let existing = displays[id] {
                existing.update(screen: screen)
                existing.reposition(config: config)
            } else {
                let display = BarDisplay(screen: screen, config: config,
                                         shapes: measuring, images: images)
                wire(display, id: id)
                displays[id] = display
                display.show()
            }
        }

        for (id, display) in displays where !live.contains(id) {
            display.close()
            displays.removeValue(forKey: id)
        }
        for (itemID, displayID) in popupDisplay where displayID != 0 && !live.contains(displayID) {
            closePopup(itemID)
            popupDisplay.removeValue(forKey: itemID)
        }
        if displays.isEmpty { anyPanelInteractive = false }
    }

    private func wire(_ display: BarDisplay, id displayID: CGDirectDisplayID) {
        display.view.onMouseDown = { [weak self, weak display] point, button, _ in
            guard let self, let display, let id = display.hitTest(point) else { return }
            // Global event monitors do not see clicks in our own bar panels.
            for (popupID, popup) in self.popups where popup.isVisible && popupID != id {
                if let config = self.popupConfig,
                   self.popupSpec(for: popupID, in: config)?.dismiss.contains(.clickOutside) == true {
                    self.closePopup(popupID)
                }
            }
            self.onEvent?(BarEvent(itemID: id, kind: .click(button), displayID: displayID))
        }
        display.view.onScroll = { [weak self, weak display] point, delta, precise in
            guard let self, let display, let id = display.hitTest(point) else { return }
            self.onEvent?(BarEvent(itemID: id, kind: .scroll(delta: delta, precise: precise), displayID: displayID))
        }
        display.view.onMouseMoved = { [weak self, weak display] point in
            guard let self, let display else { return }
            let screenPoint = point.map {
                CGPoint(x: display.panel.frame.minX + $0.x, y: display.panel.frame.minY + $0.y)
            } ?? NSEvent.mouseLocation
            self.pointerMoved(to: screenPoint)
        }
    }

    private func observeScreenChanges() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncDisplays()
                self?.redraw()
            }
        }
    }

    // MARK: - Power

    /// Stops all drawing. Paired with `resume` on wake.
    public func suspend() {
        isSuspended = true
        closeAllPopups()
        cancelHoverClose()
    }

    /// Rebuilds everything from scratch.
    ///
    /// A wake is the one moment where a full, forced pass is correct: display
    /// topology may have changed while asleep. Upstream's failure to do this is
    /// issues #783 and #776.
    public func resume() {
        isSuspended = false
        measuring.invalidate()
        // syncDisplays repositions every display it keeps; repeating that
        // here sent each panel's frame and window settings twice per wake.
        syncDisplays()
        for display in displays.values { display.show() }
        redraw()
    }

    public var displayCount: Int { displays.count }

    /// Renders the main display's bar into a PNG.
    ///
    /// `CALayer.render(in:)` draws the tree into a bitmap we own, so this needs
    /// no Screen Recording grant and shows exactly what we draw, rather than a
    /// proxy for it. Every measurement short of this compares properties;
    /// this compares pixels.
    @discardableResult
    public func capture(to path: String, scale: CGFloat = 2) -> Bool {
        guard let display = (NSScreen.main?.displayID).flatMap({ displays[$0] })
                ?? displays.values.first,
              let layer = display.view.layer
        else { return false }

        let bounds = layer.bounds
        let pixelWidth = Int((bounds.width * scale).rounded(.up))
        let pixelHeight = Int((bounds.height * scale).rounded(.up))
        guard pixelWidth > 0, pixelHeight > 0 else { return false }

        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: pixelWidth * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return false }

        // A dark ground, so antialiased glyph edges read the way they do over
        // the real bar rather than over transparency.
        context.setFillColor(CGColor(srgbRed: 0.15, green: 0.32, blue: 0.55, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.scaleBy(x: scale, y: scale)

        layer.render(in: context)

        guard let image = context.makeImage() else { return false }
        let url = URL(fileURLWithPath: path)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, "public.png" as CFString, 1, nil
        ) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }

    /// The most recent layout for the main display, for diagnostics.
    ///
    /// Explicitly the main display: right-anchored items sit at
    /// `width - padding - content`, so reporting an arbitrary display would
    /// make every right-side coordinate incomparable with anything measured on
    /// another one.
    public var currentLayout: BarLayout? {
        if let mainID = NSScreen.main?.displayID, let display = displays[mainID] {
            return display.lastLayout
        }
        return displays.values.first?.lastLayout
    }
}

extension CGRect {
    /// Whether a pointer location from `NSEvent.mouseLocation` is inside.
    ///
    /// Cocoa flips the window server's y, so the pointer on the topmost pixel
    /// row of a screen reports `y == maxY`. `contains` is half-open and
    /// misses that row, which for a bar flush with the top edge is the row the
    /// pointer rests on when thrown against the edge. x is not flipped and
    /// stays half-open, so side-by-side displays do not both claim the seam.
    @_spi(Testing) public func containsPointer(_ point: CGPoint) -> Bool {
        point.x >= minX && point.x < maxX && point.y >= minY && point.y <= maxY
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
