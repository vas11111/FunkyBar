import AppKit
import Foundation
import ImageIO
import TestKit
import FunkyBarCore
@_spi(Testing) import FunkyBarRender

// What one update costs on the render path, counted rather than timed: a
// shaping, a text-layer invalidation or an image decode is either there or it
// is not, so these assert exact numbers and cannot flake on a loaded machine.

private let artPath = NSTemporaryDirectory() + "funkybar-render-bench.png"

private func writeArt() {
    let size = 40
    guard let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return }
    ctx.setFillColor(CGColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(
            URL(fileURLWithPath: artPath) as CFURL, "public.png" as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

private let benchTOML: String = {
    var toml = """
    [bar]
    height = 36

    [defaults.icon]
    font = { family = "Menlo", style = "Bold", size = 14 }

    [defaults.label]
    font = { family = "Menlo", style = "Bold", size = 12 }

    [defaults.style]
    color         = "#141414"
    corner_radius = 12
    height        = 24

      [defaults.style.shadow]
      radius  = 3
      opacity = 0.5

    """
    for index in 0 ..< 8 {
        toml += """

        [[item]]
        id       = "static\(index)"
        position = "left"
        icon     = "A"

          [item.label]
          text = "static \(index)"

        """
    }
    toml += """

    [[item]]
    id       = "clock"
    position = "right"

      [item.label]
      text = "{time}"

    [[item]]
    id       = "art"
    position = "right"

      [item.label]
      text = "art"

      [item.style.image]
      path  = "\(artPath)"
      scale = 0.5

    """
    return toml
}()

private func benchConfig() throws -> Config {
    let outcome = ConfigDecoder.decode(try TOMLParser.parse(benchTOML))
    guard outcome.isUsable else { throw outcome.diagnostics }
    return outcome.config
}

/// Two displays' trees fed the way BarController feeds them: one shared
/// shaping cache that is also the layout measurer, one shared image cache.
@MainActor
private final class Bench {
    let config: Config
    var inputs = ConfigResolver.Inputs()
    let shapes = ShapedTextCache()
    let images = ImageCache()
    let trees: [BarLayerTree]

    init(config: Config, displays: Int = 2) {
        self.config = config
        let shapes = shapes, images = images
        trees = (0 ..< displays).map { _ in BarLayerTree(root: CALayer(), shapes: shapes, images: images) }
    }

    func tick(time: String) {
        inputs.values["clock"] = ["time": time]
        let nodes = ConfigResolver.resolve(config, inputs: inputs)
        for tree in trees {
            let layout = LayoutEngine.layout(nodes: nodes, bar: config.bar, width: 1500, measuring: shapes)
            tree.apply(layout: layout, nodes: nodes, config: config.bar)
        }
    }

    /// What BarController.apply(config:nodes:) does to the caches and trees.
    func reload() {
        FontResolver.invalidate()
        shapes.invalidate()
        images.invalidate()
        for tree in trees { tree.forgetAppliedImages() }
    }

    /// Every layer under every tree, by identity.
    func layerIdentities() -> Set<ObjectIdentifier> {
        var out = Set<ObjectIdentifier>()
        func walk(_ layer: CALayer) {
            out.insert(ObjectIdentifier(layer))
            for sub in layer.sublayers ?? [] { walk(sub) }
        }
        for tree in trees { walk(tree.root) }
        return out
    }

    /// Item background layers of one tree: root's third container.
    func itemBackgrounds(_ tree: Int = 0) -> [CALayer] {
        trees[tree].root.sublayers?[2].sublayers ?? []
    }
}

private struct Counts: CustomStringConvertible {
    let shapes, redraws, invalidations, decodes, assigns: Int
    @MainActor static func measure(_ body: () -> Void) -> Counts {
        RenderCounters.reset()
        body()
        return Counts(shapes: RenderCounters.shapes, redraws: RenderCounters.textRedraws,
                      invalidations: RenderCounters.textInvalidations, decodes: RenderCounters.imageDecodes, assigns: RenderCounters.imageAssigns)
    }
    var description: String {
        "shapes=\(shapes) redrawn-layers=\(redraws) setNeedsDisplay=\(invalidations) decodes=\(decodes) assigns=\(assigns)"
    }
}

private func popupRows(_ count: Int, changing index: Int? = nil) -> [PopupRow] {
    (0 ..< count).map {
        PopupRow(id: "row\($0)", icon: "\($0)",
                 label: "process \($0) :\(3000 + $0)\($0 == index ? " (new)" : "")")
    }
}

@MainActor
private final class PopupBench {
    let popup: PopupWindow
    let screen: NSScreen
    let config: Config
    let anchor: CGRect

    init?(config: Config) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return nil }
        self.screen = screen
        self.config = config
        popup = PopupWindow(itemID: "ports", config: config.bar)
        anchor = CGRect(x: 100, y: screen.frame.maxY - 30, width: 80, height: 24)
    }

    @discardableResult
    func apply(_ rows: [PopupRow], anchor: CGRect? = nil, uiScale: CGFloat = 1) -> Bool {
        popup.apply(rows: rows, spec: PopupSpec(), defaults: config.defaults,
                    anchor: anchor ?? self.anchor, screen: screen, barConfig: config.bar,
                    contentsScale: 2, uiScale: uiScale)
    }
}

// Measured on the code before this change (4f711d5 plus these counters),
// same scenario:
//   first apply, 2 displays:  shapes=47 redrawn-layers=36 setNeedsDisplay=144 decodes=2 assigns=2
//   steady clock tick:        shapes=3  redrawn-layers=2  setNeedsDisplay=4   decodes=0 assigns=2
//   unchanged popup refresh:  shapes=32 redrawn-layers=16 setNeedsDisplay=48
//   one changed popup row:    shapes=32 redrawn-layers=16 setNeedsDisplay=49
//   popup moved, same rows:   shapes=32 redrawn-layers=16 setNeedsDisplay=48
let renderCostTests = Suite("Render cost per update") { s in

    s.test("a clock tick on two displays shapes once and touches no artwork") { t in
        writeArt()
        let config = try benchConfig()
        let (first, steady) = MainActor.assumeIsolated { () -> (Counts, Counts) in
            let bench = Bench(config: config)
            let first = Counts.measure { bench.tick(time: "12:00:00") }
            bench.tick(time: "12:00:01")
            let steady = Counts.measure { bench.tick(time: "12:00:02") }
            return (first, steady)
        }
        print("    first apply: \(first)")
        print("    steady tick: \(steady)")
        // One shaping for the changed string, shared by layout and both
        // displays; was one for layout plus one per display.
        t.expectEqual(steady.shapes, 1, "shapings per tick")
        // One redraw per display is the floor: each has its own layer.
        t.expectEqual(steady.redraws, 2, "text invalidations per tick")
        t.expectEqual(steady.assigns, 0, "an unchanged image must not be reassigned")
        t.expectEqual(steady.decodes, 0, "image decodes per tick")
        t.expectEqual(first.decodes, 1, "two displays share one decoded image")
    }

    s.test("an open popup with nothing new costs nothing") { t in
        let config = try benchConfig()
        let counts = MainActor.assumeIsolated { () -> (Counts, Bool)? in
            guard let bench = PopupBench(config: config) else { return nil }
            bench.apply(popupRows(8))
            var changed = true
            let counts = Counts.measure { changed = bench.apply(popupRows(8)) }
            return (counts, changed)
        }
        guard let (counts, changed) = counts else { print("    no screen; skipped"); return }
        print("    unchanged popup refresh: \(counts)")
        t.expectEqual(changed, false, "identical inputs should be a no-op")
        t.expectEqual(counts.shapes, 0, "shapings")
        t.expectEqual(counts.redraws, 0, "text invalidations")
    }

    s.test("a popup with one changed row shapes and redraws only that row") { t in
        let config = try benchConfig()
        let counts = MainActor.assumeIsolated { () -> Counts? in
            guard let bench = PopupBench(config: config) else { return nil }
            bench.apply(popupRows(8))
            return Counts.measure { bench.apply(popupRows(8, changing: 3)) }
        }
        guard let counts else { print("    no screen; skipped"); return }
        print("    one changed row: \(counts)")
        // The changed label once (measure and draw share it); the icon and
        // the other seven rows come from the cache and keep their bitmaps.
        t.expectEqual(counts.shapes, 1, "shapings")
        t.expectEqual(counts.redraws, 1, "text invalidations")
    }

    s.test("a popup that moves re-places its rows without redrawing them") { t in
        let config = try benchConfig()
        let counts = MainActor.assumeIsolated { () -> (Counts, Bool)? in
            guard let bench = PopupBench(config: config) else { return nil }
            bench.apply(popupRows(8))
            var changed = false
            let moved = bench.anchor.offsetBy(dx: 40, dy: 0)
            let counts = Counts.measure { changed = bench.apply(popupRows(8), anchor: moved) }
            return (counts, changed)
        }
        guard let (counts, changed) = counts else { print("    no screen; skipped"); return }
        t.expectEqual(changed, true, "a new anchor must be applied")
        t.expectEqual(counts.shapes, 0, "shapings")
        t.expectEqual(counts.redraws, 0, "text invalidations")
    }

    s.test("hiding a popup releases its rows, and showing it again rebuilds them") { t in
        let config = try benchConfig()
        let result = MainActor.assumeIsolated { () -> (Int, Int, Int, Bool)? in
            guard let bench = PopupBench(config: config) else { return nil }
            bench.apply(popupRows(8))
            let open = bench.popup.rowLayerCount
            // show() orders the panel front; mark it visible without that by
            // going through the same state hide() checks.
            bench.popup.markVisibleForTesting()
            bench.popup.hide()
            let hidden = bench.popup.rowLayerCount
            let reapplied = bench.apply(popupRows(8))
            return (open, hidden, bench.popup.rowLayerCount, reapplied)
        }
        guard let (open, hidden, again, reapplied) = result else { print("    no screen; skipped"); return }
        t.expectEqual(open, 8)
        t.expectEqual(hidden, 0, "a hidden popup should hold no row layers")
        t.expectEqual(reapplied, true, "after a hide the same inputs must apply again")
        t.expectEqual(again, 8)
    }
}

let renderReloadTests = Suite("Render reload") { s in

    s.test("a reload that changes nothing keeps every layer") { t in
        writeArt()
        let config = try benchConfig()
        let (before, after, items, counts) = MainActor.assumeIsolated {
            () -> (Set<ObjectIdentifier>, Set<ObjectIdentifier>, Int, Counts) in
            let bench = Bench(config: config)
            bench.tick(time: "12:00:00")
            let before = bench.layerIdentities()
            bench.reload()
            let counts = Counts.measure { bench.tick(time: "12:00:00") }
            return (before, bench.layerIdentities(), bench.trees[0].itemCount, counts)
        }
        t.expectEqual(items, 10)
        t.expect(before == after,
                 "\(before.subtracting(after).count) layers replaced, \(after.subtracting(before).count) added")
        // The reload re-reads the artwork once for both displays.
        t.expectEqual(counts.decodes, 1, "decodes after reload")
        t.expectEqual(counts.assigns, 2, "each display takes the reloaded image once")
    }

    s.test("a reload forgets fallback fonts") { t in
        _ = FontResolver.font(for: FontSpec(family: "Not Installed Yet", size: 12))
        t.expect(FontResolver.cachedCount > 0, "lookup should be cached")
        FontResolver.invalidate()
        t.expectEqual(FontResolver.cachedCount, 0, "a reload must ask for every font again")
    }

    s.test("an opaque pill gets a shadow path, built once") { t in
        writeArt()
        let config = try benchConfig()
        let result = MainActor.assumeIsolated { () -> (Int, Int, Bool) in
            let bench = Bench(config: config)
            bench.tick(time: "12:00:00")
            let layers = bench.itemBackgrounds()
            let paths = layers.map { $0.shadowPath }
            bench.tick(time: "12:00:01")
            let same = zip(layers, paths).allSatisfy { $0.shadowPath === $1 }
            return (layers.count, layers.filter { $0.shadowPath != nil }.count, same)
        }
        t.expectEqual(result.0, 10)
        t.expectEqual(result.1, 10, "every opaque, shadowed pill should carry a path")
        t.expect(result.2, "an unchanged pill must keep its path rather than rebuild it")
    }

    s.test("a translucent pill keeps the derived shadow") { t in
        var toml = benchTOML
        toml = toml.replacingOccurrences(of: "color         = \"#141414\"", with: "color         = \"#14141480\"")
        let outcome = ConfigDecoder.decode(try TOMLParser.parse(toml))
        let config = outcome.config
        let withPath = MainActor.assumeIsolated { () -> Int in
            let bench = Bench(config: config)
            bench.tick(time: "12:00:00")
            return bench.itemBackgrounds().filter { $0.shadowPath != nil }.count
        }
        t.expectEqual(withPath, 0, "a filled path would change how a translucent pill's shadow looks")
    }
}

let hoverPopupTests = Suite("Hover popups") { s in

    s.test("settling on the item opens; coming back never toggles it shut") { t in
        var state = HoverPopupState()
        t.expectEqual(state.enter("ports", isOpen: false), true, "first hover opens")
        let token = try t.require(state.exit("ports"))
        t.expectEqual(state.enter("ports", isOpen: true), false, "re-entering an open popup must not toggle")
        t.expectEqual(state.graceEnded(token, pointerOnItem: true, pointerInPopup: false), false,
                      "the cancelled close must not fire")
        t.expectEqual(state.item, "ports")
    }

    s.test("leaving the item closes after the grace period") { t in
        var state = HoverPopupState()
        _ = state.enter("ports", isOpen: false)
        let token = try t.require(state.exit("ports"))
        t.expectEqual(state.graceEnded(token, pointerOnItem: false, pointerInPopup: false), true)
        t.expectNil(state.item)
    }

    s.test("reaching the popup keeps it open, and leaving the popup closes it") { t in
        var state = HoverPopupState()
        _ = state.enter("ports", isOpen: false)
        let first = try t.require(state.exit("ports"))
        // The pointer is inside the popup when the grace period ends.
        t.expectEqual(state.graceEnded(first, pointerOnItem: false, pointerInPopup: true), false)
        t.expectEqual(state.item, "ports")
        // The popup panel reports the pointer leaving it.
        let second = try t.require(state.exit("ports"))
        t.expectEqual(state.graceEnded(second, pointerOnItem: false, pointerInPopup: false), true)
    }

    s.test("a stale or cancelled close never fires") { t in
        var state = HoverPopupState()
        _ = state.enter("ports", isOpen: false)
        let first = try t.require(state.exit("ports"))
        let second = try t.require(state.exit("ports"))
        t.expectEqual(state.graceEnded(first, pointerOnItem: false, pointerInPopup: false), false,
                      "superseded by a later exit")
        state.cancelPendingClose()
        t.expectEqual(state.graceEnded(second, pointerOnItem: false, pointerInPopup: false), false,
                      "cancelled by the pointer reaching the popup")
    }

    s.test("an exit from another item is ignored") { t in
        var state = HoverPopupState()
        _ = state.enter("ports", isOpen: false)
        t.expectNil(state.exit("clock"))
        state.closed("ports")
        t.expectNil(state.exit("ports"), "a popup closed by a click has nothing to time out")
    }

    s.test("the pointer on a top-edge bar's last pixel row is inside it") { t in
        // NSEvent.mouseLocation reports the top row of a screen as maxY.
        let bar = CGRect(x: 0, y: 1080 - 36, width: 1920, height: 36)
        t.expect(bar.containsPointer(CGPoint(x: 10, y: 1080)), "top row")
        t.expect(!bar.contains(CGPoint(x: 10, y: 1080)), "CGRect.contains misses it, which was the bug")
        t.expect(bar.containsPointer(CGPoint(x: 10, y: 1044)), "bottom row")
        t.expect(!bar.containsPointer(CGPoint(x: 1920, y: 1060)),
                 "x stays half-open so a display to the right does not share the seam")
    }
}

let displayScaleTests = Suite("Per-display scale") { s in
    s.test("rules decode, and the first match wins") { t in
        let outcome = ConfigDecoder.decode(try TOMLParser.parse("""
        [bar]
        height = 30
        [[bar.display_scale]]
        match = "studio display"
        scale = 1.5
        [[bar.display_scale]]
        match = 2
        scale = 1.25
        [[bar.display_scale]]
        match = "main"
        scale = 0.75
        """))
        t.expectEqual(outcome.diagnostics.items.map(\.message), [])
        let bar = outcome.config.bar
        t.expectEqual(bar.displayScales, [
            DisplayScale(match: .name("studio display"), scale: 1.5),
            DisplayScale(match: .index(2), scale: 1.25),
            DisplayScale(match: .main, scale: 0.75),
        ])
        // Name match is a case-insensitive substring.
        t.expectEqual(bar.scale(forDisplayNamed: "Apple Studio Display", index: 2, isMain: true), 1.5)
        t.expectEqual(bar.scale(forDisplayNamed: "Built-in", index: 2, isMain: false), 1.25)
        t.expectEqual(bar.scale(forDisplayNamed: "Built-in", index: 1, isMain: true), 0.75)
        t.expectEqual(bar.scale(forDisplayNamed: "Built-in", index: 3, isMain: false), 1)
        t.expectEqual(BarConfig().scale(forDisplayNamed: "x", index: 1, isMain: true), 1)
        // "2" as a string counts as an index, like bar.displays.
        let quoted = ConfigDecoder.decode(try TOMLParser.parse(
            "[[bar.display_scale]]\nmatch = \"2\"\nscale = 2\n"))
        t.expectEqual(quoted.config.bar.displayScales.first?.match, .index(2))
    }

    s.test("an unusable rule warns and the bar keeps its size") { t in
        let outcome = ConfigDecoder.decode(try TOMLParser.parse("""
        [[bar.display_scale]]
        scale = 2
        [[bar.display_scale]]
        match = "x"
        [[bar.display_scale]]
        match = 0
        scale = 2
        [[bar.display_scale]]
        match = "y"
        scale = 9
        [[bar.display_scale]]
        match = "z"
        scale = 1.2
        sclae = 1
        """))
        t.expectEqual(outcome.diagnostics.errors.map(\.message), [])
        t.expectEqual(outcome.diagnostics.warnings.count, 5, "\(outcome.diagnostics.warnings.map(\.message))")
        // The out-of-range rule is clamped rather than dropped.
        t.expectEqual(outcome.config.bar.displayScales, [
            DisplayScale(match: .name("y"), scale: 4),
            DisplayScale(match: .name("z"), scale: 1.2),
        ])
    }

    s.test("the bar's layers grow from its corner and scale 1 is unchanged") { t in
        let config = try benchConfig()
        let result = MainActor.assumeIsolated { () -> [CGRect] in
            let bench = Bench(config: config, displays: 2)
            bench.tick(time: "12:00")
            bench.trees[1].setUIScale(1.5)
            return bench.trees.map { $0.root.sublayers?.first?.frame ?? .null }
        }
        let layout = LayoutEngine.layout(
            nodes: ConfigResolver.resolve(config, inputs: { var i = ConfigResolver.Inputs(); i.values["clock"] = ["time": "12:00"]; return i }()),
            bar: config.bar, width: 1500, measuring: ShapedTextCache())
        t.expectEqual(result[0], layout.bounds)
        t.expectEqual(result[1], CGRect(x: 0, y: 0, width: layout.bounds.width * 1.5,
                                        height: layout.bounds.height * 1.5))
    }

    s.test("a popup on a scaled display is laid out larger") { t in
        let config = try benchConfig()
        let frames = MainActor.assumeIsolated { () -> [CGRect]? in
            guard let one = PopupBench(config: config), let two = PopupBench(config: config) else { return nil }
            one.apply(popupRows(3))
            two.apply(popupRows(3), uiScale: 2)
            return [one.popup.frame, two.popup.frame]
        }
        guard let frames else { return t.fail("no screen") }
        t.expectEqual(frames[1].height, frames[0].height * 2)
        t.expect(abs(frames[1].width - frames[0].width * 2) <= 4, "\(frames)")
    }
}

let renderRuntimeSuites: [Suite] = [renderCostTests, renderReloadTests, hoverPopupTests, displayScaleTests]
