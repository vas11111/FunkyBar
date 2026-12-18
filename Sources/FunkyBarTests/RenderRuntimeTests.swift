import Foundation
import TestKit
import FunkyBarCore
@_spi(Testing) import FunkyBarRender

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

let renderReloadTests = Suite("Render reload") { s in

    s.test("a reload forgets fallback fonts") { t in
        _ = FontResolver.font(for: FontSpec(family: "Not Installed Yet", size: 12))
        t.expect(FontResolver.cachedCount > 0, "lookup should be cached")
        FontResolver.invalidate()
        t.expectEqual(FontResolver.cachedCount, 0, "a reload must ask for every font again")
    }
}

let renderRuntimeSuites: [Suite] = [renderReloadTests, hoverPopupTests]
