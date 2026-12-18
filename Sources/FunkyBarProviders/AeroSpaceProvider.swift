import Foundation
import FunkyBarCore

/// Workspaces from AeroSpace.
///
/// Replaces `aerospace.sh`, which upstream runs **once per workspace item**:
/// seven forks and seven AeroSpace IPC round trips for a single switch, at
/// roughly 147 ms of latency. Worse, each of those seven scripts repaints
/// independently, which is what produces the flicker in issue #726.
///
/// Here one command answers the whole question, and every workspace layer is
/// updated inside a single transaction.
///
/// Driven by `aerospace subscribe`, which holds a socket open and emits one
/// JSON line per event:
///
///     {"_event":"focused-workspace-changed","prevWorkspace":"6","workspace":"3"}
///
/// So a workspace switch is a notification, not a poll, and the bar updates as
/// fast as the line arrives. AeroSpace has no event for a workspace appearing
/// or emptying, so window and focus events schedule a debounced re-query of
/// the list, and a slow interval remains as the safety net.
@MainActor
public final class AeroSpaceProvider: Provider {
    public static let kind = "aerospace"

    /// The events that can change what the bar shows. `subscribe --all` also
    /// delivers `mode-changed` and `binding-triggered`, the latter on every
    /// bound key press, and neither changes a workspace.
    public nonisolated static let subscribedEvents = [
        "focus-changed", "focused-monitor-changed", "focused-workspace-changed", "window-detected",
    ]

    /// Quiet period before an event-driven re-query. A burst of focus events
    /// from one switch costs one subprocess.
    public nonisolated static let requeryDelay = 0.3

    public let itemID: String
    public let policy: UpdatePolicy

    // Polls fail fast: the next tick or event asks again, and a poll queued
    // behind a person's click would only delay the click.
    private let runner = ProcessRunner(timeout: 3, admission: .failFast)
    private let binary: String
    private let emptyPolicy: String
    private var emit: (@MainActor (ProviderUpdate) -> Void)?
    private var lastUpdate: ProviderUpdate?
    private var inFlight = false
    /// Set when a query is requested while one runs, so a change that landed
    /// mid-query is not lost.
    private var queryAgain = false
    private var pendingQuery: DispatchWorkItem?
    /// `false` once AeroSpace has rejected `--json`/`workspace-is-focused`
    /// (before 0.18) while the plain listing worked.
    private var supportsJSON = true
    private var stream: StreamingProcess?
    /// Last focus reported by the event stream, applied without waiting for
    /// the workspace list to come back.
    private var focused: String?
    private var focusRevision: UInt64 = 0
    private var workspaces: [String] = []

    public init(_ context: ProviderContext) {
        itemID = context.itemID
        // Only the workspace list needs polling, and it changes rarely.
        policy = .interval(seconds: context.interval ?? 60)
        binary = context.string("binary") ?? "aerospace"
        // "no" hides empty workspaces, matching `--empty no`; "all" keeps them.
        emptyPolicy = context.string("empty") ?? "all"
    }

    public func start(emit: @escaping @MainActor (ProviderUpdate) -> Void) {
        self.emit = emit

        let stream = StreamingProcess(executable: binary,
                                      arguments: ["subscribe"] + Self.subscribedEvents) { [weak self] line in
            self?.handle(event: line)
        }
        stream.start()
        self.stream = stream
    }

    public func stop() {
        stream?.stop()
        stream = nil
        pendingQuery?.cancel()
        pendingQuery = nil
        emit = nil
    }

    /// Applies one event line from `aerospace subscribe`.
    private func handle(event line: String) {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = object["_event"] as? String
        else { return }

        switch event {
        case "focused-workspace-changed", "focus-changed", "focused-monitor-changed":
            guard let workspace = object["workspace"] as? String else { return }
            // Repaint immediately from the event; do not wait on a subprocess.
            if workspace != focused {
                focused = workspace
                focusRevision &+= 1
                publish()
            }
            if !workspaces.contains(workspace) {
                query()
            } else if event == "focus-changed" {
                // Focus moving inside known workspaces is also what closing or
                // moving a window looks like, which can empty a workspace.
                scheduleQuery()
            }

        case "window-detected":
            // A window landing on an empty workspace makes it appear.
            scheduleQuery()

        default:
            break
        }
    }

    private func scheduleQuery() {
        pendingQuery?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.emit != nil else { return }
                self.pendingQuery = nil
                self.query()
            }
        }
        pendingQuery = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.requeryDelay, execute: work)
    }

    /// Emits from cached state, with no subprocess involved.
    private func publish() {
        var update = ProviderUpdate(itemID: itemID)
        update.expansion = workspaces
        update.values = ["focused": focused ?? ""]
        for workspace in workspaces {
            update.perItem["\(itemID).\(workspace)"] = [
                "workspace": workspace,
                "state": workspace == focused ? "active" : "inactive",
            ]
        }

        guard update != lastUpdate else { return }
        lastUpdate = update
        emit?(update)
    }

    public func refresh() -> ProviderUpdate? {
        query()
        // The subprocess is asynchronous, so hand back the previous answer and
        // let the callback deliver the fresh one. The bar never blocks on it.
        return lastUpdate
    }

    private func query() {
        guard !inFlight else {
            queryAgain = true
            return
        }
        pendingQuery?.cancel()
        pendingQuery = nil
        inFlight = true
        queryAgain = false
        let revisionAtStart = focusRevision
        let binary = binary
        let runner = runner
        var arguments = ["list-workspaces", "--monitor", "all"]
        if emptyPolicy == "no" { arguments += ["--empty", "no"] }

        // Query once per provider, passing all inputs as arguments. Do not use
        // a shell or a delimiter that could also be a real workspace name:
        // JSON carries the names verbatim.
        let finish: @Sendable ([String]?, String??) -> Void = { [weak self] all, focus in
            Task { @MainActor [weak self] in self?.finish(all: all, focus: focus, revisionAtStart: revisionAtStart) }
        }

        let disableJSON: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.supportsJSON = false }
        }
        let listArguments = arguments

        guard supportsJSON else {
            Self.legacyQuery(runner: runner, binary: binary, arguments: listArguments, finish: finish)
            return
        }
        let jsonArguments = arguments + ["--json", "--format", "%{workspace} %{workspace-is-focused}"]
        runner.run(executable: binary, arguments: jsonArguments) { result in
            if case .success(let output) = result, output.succeeded,
               let parsed = Self.parseJSON(output.standardOutput) {
                finish(parsed.workspaces, .some(parsed.focused))
                return
            }
            // Older AeroSpace: one listing plus a separate focus query. Only
            // remember that when the JSON call really ran and was refused and
            // the plain listing then works. A busy runner, a timeout or a
            // spawn failure says nothing about the flag, and AeroSpace merely
            // not running must not disable the single-call path for good.
            var refused = false
            if case .success(let output) = result, !output.timedOut { refused = true }
            let jsonRefused = refused
            Self.legacyQuery(runner: runner, binary: binary, arguments: listArguments) { all, focus in
                if all != nil, jsonRefused { disableJSON() }
                finish(all, focus)
            }
        }
    }

    /// `focus` is `nil` when the focus query failed, `.some(nil)` when it
    /// succeeded and nothing is focused.
    private func finish(all: [String]?, focus: String??, revisionAtStart: UInt64) {
        inFlight = false
        guard emit != nil else { return }
        if let all {
            // AeroSpace answers, so a stream waiting out a long backoff from
            // a cold start (bar launched before AeroSpace) can come back now
            // instead of leaving focus to the 60s poll for minutes.
            stream?.restartIfWaiting()
            workspaces = all
            // Polling still corrects focus when no stream is present, but
            // never overwrites an event received during the query.
            if let focus, focusRevision == revisionAtStart { focused = focus }
            publish()
        }
        if queryAgain { query() }
    }

    public nonisolated static func parseJSON(_ text: String) -> (workspaces: [String], focused: String?)? {
        guard let data = text.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return nil }
        var names: [String] = []
        var focused: String?
        for entry in array {
            guard let name = entry["workspace"] as? String else { return nil }
            names.append(name)
            if entry["workspace-is-focused"] as? Bool == true { focused = name }
        }
        return (names, focused)
    }

    private nonisolated static func legacyQuery(
        runner: ProcessRunner, binary: String, arguments: [String],
        finish: @escaping @Sendable ([String]?, String??) -> Void
    ) {
        runner.run(executable: binary, arguments: arguments) { result in
            guard case .success(let output) = result, output.succeeded else {
                finish(nil, nil)
                return
            }
            let all = output.standardOutput.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            runner.run(executable: binary, arguments: ["list-workspaces", "--focused"]) { result in
                if case .success(let output) = result, output.succeeded {
                    finish(all, .some(output.standardOutput.split(separator: "\n")
                        .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }))
                } else {
                    finish(all, nil)
                }
            }
        }
    }
}

/// State written by another application.
///
/// Watches the state file rather than reading it once. An application that
/// already maintains a status file needs no changes: a write lands on the bar
/// immediately. Reading once at startup meant the bar showed whatever was true
/// when it launched and never moved again.
@MainActor
public final class PushProvider: Provider {
    public static let kind = "push"

    public let itemID: String
    public let channel: String

    /// Event-only whenever the state file is watched: a write lands through
    /// the watcher, so a timer would only re-read unchanged bytes while
    /// pinning the shared wheel awake. Polls only when the watch could not be
    /// opened at all (an unreadable directory), so the item still moves.
    ///
    /// Read by the runtime after `start()`, which is when the watch is known
    /// to have armed or not. Before that a provider with a state file reports
    /// the poll, the safe answer.
    public var policy: UpdatePolicy {
        guard seedFile != nil, !watchArmed else { return .event }
        return .interval(seconds: pollInterval)
    }
    private let pollInterval: Double
    private var watchArmed = false

    private let seedFile: String?
    private let seedSeparator: String?
    private let seedKeys: [String]
    private let seedField: String
    /// Named commands a click can invoke, e.g. `toggle` -> a shell line.
    private let commands: [String: String]
    private let runner = ProcessRunner(timeout: 10)
    private var emit: (@MainActor (ProviderUpdate) -> Void)?
    private var values: [String: String] = [:]
    private var perItem: [String: [String: String]] = [:]
    private var watcher: FileWatcher?
    /// Contents last applied from the state file. Re-applying identical
    /// contents would overwrite a value pushed over IPC since then.
    private var lastSeedText: String?

    public init(_ context: ProviderContext) {
        itemID = context.itemID
        channel = context.string("channel") ?? context.itemID
        seedFile = context.string("seed_file").map { ($0 as NSString).expandingTildeInPath }
        pollInterval = context.interval ?? 10
        seedSeparator = context.string("seed_separator")
        seedKeys = context.strings("seed_keys") ?? []
        seedField = context.string("seed_field") ?? "value"

        var table: [String: String] = [:]
        if case .table(let entries)? = context.options["commands"]?.value {
            for (name, node) in entries.entries {
                if case .string(let line) = node.value { table[name] = line }
            }
        }
        commands = table
    }

    /// Runs the shell line bound to this command name.
    ///
    /// Until the socket layer lands this is how an external app is driven, and
    /// it is what makes `on_click = "status:toggle"` do something rather than
    /// silently resolve to nothing.
    public func handle(command: String) {
        guard let line = commands[command] else {
            if PushProvider.trace {
                let available = commands.keys.sorted().joined(separator: ", ")
                FileHandle.standardError.write(Data(
                    "command: '\(command)' not bound on '\(itemID)' (have: \(available))\n".utf8))
            }
            return
        }

        runner.run(line) { result in
            guard PushProvider.trace else { return }
            let report: String
            switch result {
            case .success(let output):
                report = "command: '\(command)' exit=\(output.status)"
                    + (output.timedOut ? " TIMED OUT" : "")
                    + (output.standardError.isEmpty ? "" : " stderr=\(output.standardError.prefix(200))")
            case .failure(let error):
                report = "command: '\(command)' failed to spawn: \(error)"
            }
            FileHandle.standardError.write(Data((report + "\n").utf8))
        }
    }

    nonisolated static let trace = ProcessInfo.processInfo.environment["FUNKYBAR_DEBUG_EVENTS"] == "1"

    public func start(emit: @escaping @MainActor (ProviderUpdate) -> Void) {
        self.emit = emit
        // No read here: the runtime calls refresh() right after start().

        guard let seedFile else { return }
        let watcher = FileWatcher(path: seedFile) { [weak self] in
            // refresh() reads the file; reading it here as well was a second
            // read of the same bytes on every change.
            guard let self, let update = self.refresh() else { return }
            self.emit?(update)
        }
        watcher.start()
        self.watcher = watcher
        watchArmed = watcher.isArmed
    }

    public func stop() {
        watcher?.stop()
        watcher = nil
        watchArmed = false
        emit = nil
    }

    /// Reads the current contents of the state file.
    ///
    /// Two shapes are supported. A bare scalar (a status file holding `OFF`)
    /// becomes `state`/`value`. A delimited record (a file holding
    /// `1.5 2.5 3.5`) is split and mapped positionally onto
    /// `seed_keys`, so each clone of a repeated item gets its own field.
    private func seed() {
        guard let seedFile,
              let raw = try? ConfigFile.readState(seedFile)
        else { return }

        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != lastSeedText else { return }
        lastSeedText = text

        guard !seedKeys.isEmpty else {
            values["state"] = text
            values["value"] = text
            return
        }

        // A shortened record clears the omitted fields on the next snapshot.
        for key in seedKeys {
            perItem["\(itemID).\(key)"]?.removeValue(forKey: seedField)
            if perItem["\(itemID).\(key)"]?.isEmpty == true {
                perItem.removeValue(forKey: "\(itemID).\(key)")
            }
        }

        // Default to whitespace, which is what `read -r a b c < file` does in
        // the shell plugin this replaces.
        let parts: [String]
        if let seedSeparator {
            parts = text.components(separatedBy: seedSeparator)
                .map { $0.trimmingCharacters(in: .whitespaces) }
        } else {
            parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
        }

        for (index, key) in seedKeys.enumerated() where index < parts.count {
            guard !parts[index].isEmpty else { continue }
            perItem["\(itemID).\(key)", default: [:]][seedField] = parts[index]
        }
    }

    /// Called by the IPC layer when something pushes to this channel.
    public func accept(values newValues: [String: String], forItem itemSuffix: String?) {
        if let itemSuffix {
            perItem["\(itemID).\(itemSuffix)", default: [:]].merge(newValues) { _, new in new }
        } else {
            values.merge(newValues) { _, new in new }
        }
        // Emit the merged state without touching the file. Re-reading here
        // put the file's value straight back over the one just pushed.
        emit?(snapshot())
    }

    public func refresh() -> ProviderUpdate? {
        // Re-read on every tick: this is the safety net for a write whose
        // event never arrived. Unchanged contents are not re-applied.
        seed()
        return snapshot()
    }

    private func snapshot() -> ProviderUpdate {
        ProviderUpdate(itemID: itemID, values: values, expansion: nil, perItem: perItem)
    }
}
