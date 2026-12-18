/// When a hover-triggered popup opens and closes.
///
/// Kept apart from the controller so the rules can be tested without a
/// window or a timer: the controller supplies "is it open", schedules the
/// grace period, and reports where the pointer was when it ended.
///
/// The rules: settling on the item opens the popup and never toggles it;
/// leaving the item or the popup starts a grace period; coming back to either
/// cancels it; when it ends with the pointer on neither, the popup closes.
@_spi(Testing) public struct HoverPopupState: Equatable, Sendable {
    /// The item whose hover popup is open, if any.
    public private(set) var item: String?
    /// The close waiting on a grace period, if any.
    public private(set) var pendingClose: Int?
    private var nextToken = 0

    public init() {}

    /// The pointer settled on `id`. Returns true when the popup should open.
    public mutating func enter(_ id: String, isOpen: Bool) -> Bool {
        pendingClose = nil
        item = id
        return !isOpen
    }

    /// The pointer left `id`'s item or its popup. Returns the token of the
    /// close to check when the grace period ends, or nil when `id` has no
    /// open hover popup.
    public mutating func exit(_ id: String) -> Int? {
        guard item == id else { return nil }
        nextToken &+= 1
        pendingClose = nextToken
        return nextToken
    }

    /// The pointer is back inside the popup or on its item.
    public mutating func cancelPendingClose() {
        pendingClose = nil
    }

    /// A grace period ended. True when the popup should close now.
    ///
    /// A stale token (a later exit, or a cancel) never closes anything, and
    /// the pointer's position is checked again here because an enter can be
    /// missed: the panel under the pointer may already take its events.
    public mutating func graceEnded(_ token: Int, pointerOnItem: Bool, pointerInPopup: Bool) -> Bool {
        guard pendingClose == token, item != nil else { return false }
        pendingClose = nil
        guard !pointerOnItem, !pointerInPopup else { return false }
        item = nil
        return true
    }

    /// The popup closed for some other reason: a click outside, a timeout,
    /// another popup opening.
    public mutating func closed(_ id: String) {
        guard item == id else { return }
        item = nil
        pendingClose = nil
    }
}
