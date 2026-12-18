import CoreGraphics
import Foundation

// MARK: - Bar

public enum TopmostPolicy: String, Equatable, Hashable, Sendable, CaseIterable {
    /// Above ordinary windows.
    case window
    /// Above everything, including other overlays.
    case all
    /// Ordinary window level.
    case off
}

public enum DisplaySelector: Equatable, Hashable, Sendable {
    case all
    case main
    case indices([Int])

    public static func parse(_ text: String) -> DisplaySelector? {
        switch text {
        case "all": return .all
        case "main", "primary": return .main
        default:
            let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let indices = parts.compactMap { Int($0) }
            guard !parts.isEmpty, indices.count == parts.count else { return nil }
            return .indices(indices)
        }
    }
}

/// Picks one display for a per-display setting.
public enum DisplayMatch: Equatable, Hashable, Sendable {
    /// The display with the menu bar (the first in System Settings), not the
    /// focused one: a setting must not move as focus does.
    case main
    /// 1-based, counted as `bar.displays` counts.
    case index(Int)
    /// Case-insensitive substring of the display's name as macOS reports it.
    case name(String)
}

/// Draws the bar, its items and its popups larger or smaller on one display.
public struct DisplayScale: Equatable, Hashable, Sendable {
    public var match: DisplayMatch
    public var scale: Double

    public init(match: DisplayMatch, scale: Double) {
        self.match = match
        self.scale = scale
    }

    /// Accepted range; outside it text is unreadable or the bar fills the screen.
    public static let range: ClosedRange<Double> = 0.5 ... 4
}

public struct BarConfig: Equatable, Sendable {
    public var height: Double = 36
    public var edge: BarEdge = .top
    public var axis: Axis = .horizontal
    public var offset: Offset = .zero
    public var margin: Insets = .zero
    public var padding: Insets = Insets(horizontal: 10)
    public var color: Color = .clear
    public var corner: Corner = .square
    public var borderColor: Color = .clear
    public var borderWidth: Double = 0
    public var blurRadius: Double = 0
    public var displays: DisplaySelector = .all
    public var sticky: Bool = true
    public var topmost: TopmostPolicy = .window
    public var showInFullscreen: Bool = false
    /// Whether glyph rendering may apply font smoothing.
    ///
    /// sketchybar calls `CGContextSetAllowsFontSmoothing(ctx, false)` by
    /// default (src/context.c). Smoothing changes stem weight without changing
    /// any metric, so a bar can match pixel-for-pixel on geometry and still
    /// look wrong if this differs.
    public var fontSmoothing: Bool = false
    /// Upstream issue #774: guard against brushing the screen edge by accident.
    public var hoverActivationDelay: Double = 0
    /// Per-display size, from `[[bar.display_scale]]`. The first rule that
    /// matches a display wins; a display no rule matches is drawn at 1.
    public var displayScales: [DisplayScale] = []

    public init() {}

    /// The scale for a display. `index` is 1-based; `isMain` means the
    /// display with the menu bar.
    public func scale(forDisplayNamed name: String, index: Int, isMain: Bool) -> Double {
        for rule in displayScales {
            switch rule.match {
            case .main where isMain: return rule.scale
            case .index(let wanted) where wanted == index: return rule.scale
            case .name(let part) where name.range(of: part, options: [.caseInsensitive]) != nil:
                return rule.scale
            default: continue
            }
        }
        return 1
    }
}

// MARK: - Visual specs

public struct ShadowSpec: Equatable, Sendable {
    public var color: Color = Color.black.withAlpha(0.5)
    public var radius: Double = 3
    public var offset: Offset = Offset(x: 0, y: -1)
    public var opacity: Double = 1

    public init() {}
}

public struct ImageSpec: Equatable, Sendable {
    /// May reference provider fields, e.g. `icons/{repeat}.png`, so one
    /// declaration can serve every clone of a repeated item.
    public var path: Template
    public var scale: Double = 1
    public var offset: Offset = .zero
    /// Filled in during resolution: `path` with fields substituted and `~`
    /// expanded. The render layer has no access to provider values, so the
    /// substitution has to happen before it gets here.
    public var resolvedPath: String?

    public init(path: Template, scale: Double = 1, offset: Offset = .zero) {
        self.path = path
        self.scale = scale
        self.offset = offset
    }

    /// What the render layer should load.
    public var loadPath: String? { resolvedPath }
}

/// The background box drawn behind an item or group.
public struct StyleSpec: Equatable, Sendable {
    public var drawing: Bool = true
    public var color: Color = .clear
    public var borderColor: Color = .clear
    public var borderWidth: Double = 0
    public var corner: Corner = .square
    /// `nil` means "size to content".
    ///
    /// Upstream issue #639: a bracket with no `background.height` vanishes.
    /// Here the absence of a height is a meaningful, supported state.
    public var height: Double?
    public var padding: Insets = .zero
    public var image: ImageSpec?
    public var shadow: ShadowSpec?

    public init() {}

    /// Whether this background contributes anything to the screen.
    ///
    /// An image counts on its own: a coin pill wants its icon drawn over a
    /// transparent fill, and requiring a visible fill to get one would be a
    /// trap.
    public var isVisible: Bool {
        drawing && (!color.isTransparent
                    || (borderWidth > 0 && !borderColor.isTransparent)
                    || image != nil)
    }
}

/// Icon or label.
public struct TextSpec: Equatable, Sendable {
    public var drawing: Bool = true
    public var template: Template = Template("")
    public var font: FontSpec = .systemDefault
    public var color: Color = .white
    public var padding: Insets = .zero
    public var offset: Offset = .zero
    /// Grapheme-cluster count, not bytes. Upstream issue #784 truncates CJK
    /// mid-character because it counts bytes.
    public var maxCharacters: Int?

    public init() {}

    public var isEmpty: Bool { !drawing || template.source.isEmpty }
}

// MARK: - Behaviour

public enum MouseButton: String, Equatable, Hashable, Sendable, CaseIterable {
    case left
    case right
    /// Upstream issue #681 has no way to report this.
    case middle
    case other
}

/// What a click does.
public enum Action: Equatable, Sendable {
    /// Run a shell command.
    case shell(String)
    /// Send a message to a provider, e.g. `status:toggle`.
    case provider(name: String, command: String)
    /// Toggle this item's popup.
    case togglePopup
    /// Switch AeroSpace workspace.
    case workspace(Template)
}

/// When a popup closes. Upstream issue #835 has no built-in dismissal, which
/// is why the user's ports item hand-rolls a `mouse.exited.global` handler.
public enum PopupDismissal: Equatable, Hashable, Sendable {
    case mouseExit
    case clickOutside
    case timeout(seconds: Double)
    case manual
}

public struct PopupSpec: Equatable, Sendable {
    public enum Trigger: String, Equatable, Sendable, CaseIterable {
        case click
        case hover
        case never
    }

    /// How a row's label sits relative to its icon.
    public enum RowAlignment: String, Equatable, Sendable, CaseIterable {
        /// Labels share a column, so ports and process names line up. Wider.
        case columns
        /// Label immediately follows its icon, as sketchybar's popup rows do.
        case compact
    }

    public var trigger: Trigger = .click
    public var dismiss: [PopupDismissal] = [.clickOutside]
    public var axis: Axis = .vertical
    public var style: StyleSpec = StyleSpec()
    public var alignment: Position = .left
    public var rowAlignment: RowAlignment = .columns

    public init() {}
}

/// One line inside a popup.
///
/// Rows are produced by a provider rather than declared in the config,
/// because their number and content are runtime facts: which ports are
/// listening, which of the watched processes are up. The config styles them;
/// the provider fills them.
public struct PopupRow: Equatable, Sendable, Identifiable {
    public var id: String
    public var icon: String
    public var label: String
    /// Applied to both icon and label unless overridden.
    public var color: Color?
    /// Provider command to run when the row is clicked, e.g. `kill:port:3000`.
    public var action: String?

    public init(
        id: String,
        icon: String = "",
        label: String = "",
        color: Color? = nil,
        action: String? = nil
    ) {
        self.id = id
        self.icon = icon
        self.label = label
        self.color = color
        self.action = action
    }
}

/// A named visual state, replacing the `case "$STATE" in` blocks in shell plugins.
public struct StateSpec: Equatable, Sendable {
    public var icon: Template?
    public var label: Template?
    public var color: Color?
    public var iconColor: Color?
    public var labelColor: Color?

    public init() {}
}

// MARK: - Provider binding

public struct ProviderBinding: Equatable, Sendable {
    /// Provider kind, e.g. `clock`, `battery`, `aerospace`, `command`, `push`.
    public var kind: String
    /// Poll interval in seconds; `nil` means the provider is event-driven.
    public var interval: Double?
    /// Provider-specific options, validated by the provider itself.
    public var options: TOMLTable

    public init(kind: String, interval: Double? = nil, options: TOMLTable = TOMLTable()) {
        self.kind = kind
        self.interval = interval
        self.options = options
    }
}

// MARK: - Items and groups

public enum WidthSpec: Equatable, Hashable, Sendable {
    case automatic
    case fixed(Double)
}

/// Generates several items from one declaration, replacing the shell `for`
/// loops that build workspace and coin pills today.
public enum RepeatSource: Equatable, Sendable {
    /// Fixed values, expanded at config load: `repeat = ["c", "b", "a"]`.
    case values([String])
    /// Provider-driven, expanded at runtime: `repeat = "workspace"`.
    ///
    /// The set is whatever the bound provider reports, so a workspace that
    /// appears or empties is reflected without a reload. Upstream issue #754 is
    /// exactly this staleness.
    case dynamic(String)
}

public struct ItemConfig: Equatable, Sendable {
    public var id: String
    public var position: Position = .left
    public var provider: ProviderBinding?
    public var icon: TextSpec = TextSpec()
    public var label: TextSpec = TextSpec()
    public var style: StyleSpec = StyleSpec()
    /// Outside the background; separates siblings.
    public var margin: Insets = .zero
    /// Inside the background; insets content.
    public var padding: Insets = .zero
    public var offset: Offset = .zero
    public var width: WidthSpec = .automatic
    public var drawing: Bool = true
    public var actions: [MouseButton: Action] = [:]
    public var states: [String: StateSpec] = [:]
    public var popup: PopupSpec?
    /// Set when the item was generated by `repeat`; carries the loop value.
    public var repeatValue: String?
    /// Id of the declaration a `repeat` clone was generated from.
    ///
    /// Stored rather than recomputed as `id.dropLast(repeatValue.count + 1)`:
    /// those counts are grapheme clusters, and a value starting with a
    /// combining mark fuses with the joining '.', so the arithmetic is off by
    /// one and names an item that does not exist. Prefer `templateID`.
    public var repeatTemplateID: String?
    /// Present on an un-expanded template item.
    public var repeatSource: RepeatSource?
    /// Where this item was declared, for diagnostics.
    public var location: SourceLocation = .unknown

    public init(id: String) {
        self.id = id
    }

    /// The id provider values and actions are addressed to: the template's
    /// for a `repeat` clone, otherwise this item's own.
    public var templateID: String {
        if let repeatTemplateID { return repeatTemplateID }
        // A clone built by hand (tests, older callers) without the stored id:
        // strip ".<value>" on scalar boundaries, never by counting Characters.
        if let repeatValue {
            let ids = Array(id.unicodeScalars)
            let suffix = Array(repeatValue.unicodeScalars)
            if ids.count > suffix.count, ids[ids.count - suffix.count - 1] == ".",
               Array(ids[(ids.count - suffix.count)...]) == suffix {
                var view = String.UnicodeScalarView()
                view.append(contentsOf: ids[..<(ids.count - suffix.count - 1)])
                return String(view)
            }
        }
        return id
    }
}

/// A bracket, but a real container node.
///
/// Upstream treats a bracket as a rectangle drawn behind a name list, which is
/// why it needs an explicit `background.height` (#639) and why its members'
/// outer margins get swallowed. A group here owns its children and computes
/// its own frame from them.
public struct GroupConfig: Equatable, Sendable {
    public var id: String
    public var position: Position = .left
    public var style: StyleSpec = StyleSpec()
    public var margin: Insets = .zero
    public var padding: Insets = .zero
    public var spacing: Double = 0
    public var drawing: Bool = true
    public var items: [ItemConfig] = []
    public var location: SourceLocation = .unknown

    public init(id: String) {
        self.id = id
    }
}

/// A top-level entry in the bar: either a bare item or a group of items.
public enum LayoutNode: Equatable, Sendable {
    case item(ItemConfig)
    case group(GroupConfig)

    public var id: String {
        switch self {
        case .item(let item):   item.id
        case .group(let group): group.id
        }
    }

    public var position: Position {
        switch self {
        case .item(let item):   item.position
        case .group(let group): group.position
        }
    }

    public var location: SourceLocation {
        switch self {
        case .item(let item):   item.location
        case .group(let group): group.location
        }
    }
}

// MARK: - Defaults

/// Values inherited by every item unless overridden, replacing
/// `sketchybar --default`.
public struct DefaultsConfig: Equatable, Sendable {
    public var icon: TextSpec = TextSpec()
    public var label: TextSpec = TextSpec()
    public var style: StyleSpec = StyleSpec()
    public var margin: Insets = .zero
    public var padding: Insets = .zero

    public init() {}
}

// MARK: - Root

public struct Config: Equatable, Sendable {
    public var bar: BarConfig = BarConfig()
    public var defaults: DefaultsConfig = DefaultsConfig()
    public var nodes: [LayoutNode] = [] {
        didSet { index = IDIndex(nodes) }
    }

    /// Lookup by id, rebuilt whenever `nodes` changes.
    ///
    /// `item(withID:)` runs on every mouse event and popup lookup; it used to
    /// rebuild `allItems`, copying every ItemConfig and its option tables,
    /// and then scan it linearly.
    private var index = IDIndex([])

    public init() {}

    public static func == (lhs: Config, rhs: Config) -> Bool {
        // The index is derived from `nodes`, so it is left out.
        lhs.bar == rhs.bar && lhs.defaults == rhs.defaults && lhs.nodes == rhs.nodes
    }

    struct IDIndex: Sendable {
        enum Slot: Sendable {
            case top(Int)
            case child(group: Int, item: Int)
        }

        /// Every declared item, first declaration winning.
        var items: [String: Slot] = [:]
        /// Items whose `repeat` is provider-driven, by template id.
        var dynamic: [String: Slot] = [:]
        var groups: Set<String> = []

        init(_ nodes: [LayoutNode]) {
            func add(_ item: ItemConfig, _ slot: Slot) {
                if items[item.id] == nil { items[item.id] = slot }
                if case .dynamic = item.repeatSource, dynamic[item.id] == nil { dynamic[item.id] = slot }
            }
            for (n, node) in nodes.enumerated() {
                switch node {
                case .item(let item):
                    add(item, .top(n))
                case .group(let group):
                    groups.insert(group.id)
                    for (i, item) in group.items.enumerated() { add(item, .child(group: n, item: i)) }
                }
            }
        }
    }

    private func item(at slot: IDIndex.Slot) -> ItemConfig {
        switch slot {
        case .top(let n):
            guard case .item(let item) = nodes[n] else { preconditionFailure("stale id index") }
            return item
        case .child(let n, let i):
            guard case .group(let group) = nodes[n] else { preconditionFailure("stale id index") }
            return group.items[i]
        }
    }

    /// Whether `id` is taken by a declared item or group. A provider-driven
    /// repeat must not generate one of these: the layer tree keys by id.
    func declares(_ id: String) -> Bool {
        index.items[id] != nil || index.groups.contains(id)
    }

    /// Position of the item behind an on-screen id, without copying it.
    func position(ofItemID id: String) -> Position? {
        if let slot = index.items[id] ?? dynamicTemplate(for: id)?.slot {
            switch slot {
            case .top(let n):
                return nodes[n].position
            case .child(let n, _):
                return nodes[n].position
            }
        }
        return nil
    }

    /// The longest dynamic template id that `id` extends with ".value".
    ///
    /// Longest wins, so with templates `ws` and `ws.extra`, `ws.extra.1` is a
    /// clone of `ws.extra`. Split on scalars: a value that starts with a
    /// combining mark fuses with the '.' into one Character.
    /// The dynamic template that owns a generated id, by the same longest-
    /// prefix rule `item(withID:)` uses.
    func dynamicTemplateID(for id: String) -> String? { dynamicTemplate(for: id)?.templateID }

    private func dynamicTemplate(for id: String) -> (slot: IDIndex.Slot, templateID: String, value: String)? {
        guard !index.dynamic.isEmpty else { return nil }
        let scalars = id.unicodeScalars
        var cursor = scalars.endIndex
        while cursor > scalars.startIndex {
            cursor = scalars.index(before: cursor)
            guard scalars[cursor] == "." else { continue }
            let prefix = String(scalars[..<cursor])
            if let slot = index.dynamic[prefix] {
                return (slot, prefix, String(scalars[scalars.index(after: cursor)...]))
            }
        }
        return nil
    }

    /// Nodes anchored to one end, in declaration order.
    ///
    /// Declaration order is visual order on both sides. Upstream inserts
    /// `right` items rightmost-first, which is why the user's sketchybarrc has
    /// to declare its right side backwards to get the intended order.
    public func nodes(at position: Position) -> [LayoutNode] {
        nodes.filter { $0.position == position }
    }

    /// Every item in the tree, groups flattened.
    public var allItems: [ItemConfig] {
        nodes.flatMap { node -> [ItemConfig] in
            switch node {
            case .item(let item):   [item]
            case .group(let group): group.items
            }
        }
    }

    /// Finds the declaration behind an on-screen id, including a clone of a
    /// provider-driven repeat. Clones inherit actions and popup settings.
    public func item(withID id: String) -> ItemConfig? {
        if let slot = index.items[id] { return item(at: slot) }
        guard let match = dynamicTemplate(for: id) else { return nil }
        var clone = item(at: match.slot)
        clone.id = id
        clone.repeatValue = match.value
        clone.repeatTemplateID = match.templateID
        return clone
    }
}
