import Darwin
import Foundation
import FunkyBarCore

/// Listening TCP ports and watched processes, read in-process.
///
/// The headline efficiency case. A shell equivalent runs
/// `lsof -nP -iTCP:... -sTCP:LISTEN` plus `pgrep`, `awk` and `sort` on every
/// tick: measured at 94 ms of CPU per invocation, which at a 5s interval is
/// 1.88% of a performance core, sustained.
///
/// `lsof` is slow because it stats every descriptor of every process and then
/// filters. Asking the kernel only for socket descriptors and filtering on
/// `TSI_S_LISTEN` does the same job without a fork, an exec, or a parse.
///
/// Once running, the scan happens on a utility queue and the result comes
/// back through `emit`: a few milliseconds of syscalls every tick is not the
/// main thread's business. Before `start`, or before the first result exists,
/// `refresh()` scans inline so the first paint is already correct.
@MainActor
public final class PortsProvider: Provider {
    public static let kind = "ports"

    public let itemID: String
    public let policy: UpdatePolicy

    private let watchedPorts: Set<UInt16>
    private let watchedProcesses: [String]
    private var lastScan: Scan?
    private var targets: [pid_t: ProcessIdentity] = [:]
    private var emit: (@MainActor (ProviderUpdate) -> Void)?
    /// Buffers reused across scans. Only ever touched on `scanQueue`.
    private let scanner = Scanner()
    private let scanQueue = DispatchQueue(label: "funkybar.ports", qos: .utility)
    private var scanInFlight = false
    /// Bumped by `stop()`, so a scan finishing afterwards is dropped.
    private var scanGeneration: UInt64 = 0

    private struct ProcessIdentity: Equatable, Sendable {
        let seconds: UInt64
        let microseconds: UInt64

        nonisolated static func read(_ pid: pid_t) -> Self? {
            guard pid > 1, pid != getpid() else { return nil }
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info,
                               Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size
            else { return nil }
            return Self(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        }
    }

    private static let okColor = (try? Color.parse("#56d364").get()) ?? .white
    private static let idleColor = (try? Color.parse("#6e7681").get()) ?? .white
    private static let textColor = (try? Color.parse("#f1d9a4").get()) ?? .white

    public init(_ context: ProviderContext) {
        itemID = context.itemID
        policy = .interval(seconds: context.interval ?? 5)
        watchedPorts = Set((context.ints("ports") ?? []).compactMap { UInt16(exactly: $0) })
        watchedProcesses = context.strings("watch") ?? []
    }

    public func start(emit: @escaping @MainActor (ProviderUpdate) -> Void) {
        self.emit = emit
    }

    public func stop() {
        emit = nil
        scanGeneration &+= 1
    }

    private struct Result: Sendable {
        let scan: Scan
        let targets: [pid_t: ProcessIdentity]
    }

    private nonisolated static func run(_ scanner: Scanner, ports: Set<UInt16>, processes: Set<String>) -> Result {
        let scan = scanner.scan(ports: ports, processes: processes)
        var targets: [pid_t: ProcessIdentity] = [:]
        for pid in Set(scan.listening.map(\.pid)).union(scan.processIDs.values.flatMap { $0 }) {
            targets[pid] = ProcessIdentity.read(pid)
        }
        return Result(scan: scan, targets: targets)
    }

    public func refresh() -> ProviderUpdate? {
        let ports = watchedPorts
        let processes = Set(watchedProcesses)
        let scanner = scanner

        guard emit != nil, lastScan != nil else {
            return apply(scanQueue.sync { Self.run(scanner, ports: ports, processes: processes) })
        }

        // One scan at a time: a tick landing mid-scan is served by the scan
        // already running.
        guard !scanInFlight else { return nil }
        scanInFlight = true
        let generation = scanGeneration
        scanQueue.async { [weak self] in
            let result = Self.run(scanner, ports: ports, processes: processes)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scanInFlight = false
                    guard self.scanGeneration == generation, let emit = self.emit else { return }
                    emit(self.apply(result))
                }
            }
        }
        return nil
    }

    private func apply(_ result: Result) -> ProviderUpdate {
        let scan = result.scan
        lastScan = scan
        targets = result.targets

        var parts: [String] = []
        for name in watchedProcesses where scan.runningProcesses.contains(name) {
            // Caps only: every other label on the bar is caps or digits, and
            // lowercase descenders make a label sit optically lower.
            parts.append(name.uppercased())
        }
        if !scan.listening.isEmpty { parts.append("\(scan.listening.count)P") }

        let state: String
        if !scan.runningProcesses.isEmpty { state = "chain" }
        else if !scan.listening.isEmpty { state = "ports" }
        else { state = "idle" }

        return ProviderUpdate(
            itemID: itemID,
            values: [
                "label": parts.isEmpty ? "IDLE" : parts.joined(separator: "·"),
                "state": state,
                "count": String(scan.listening.count),
                "ports": scan.listening.map { String($0.port) }.sorted().joined(separator: ","),
            ],
            rows: rows(for: scan)
        )
    }

    /// Popup contents: watched processes first, then every listening port.
    ///
    /// SketchyBar rebuilds popup rows by removing and re-adding items on
    /// every open, and a kill script would shell out to lsof again to find its
    /// target. The scan already knows the pid, so a row carries it.
    private func rows(for scan: Scan) -> [PopupRow] {
        var out: [PopupRow] = []

        for name in watchedProcesses {
            let running = scan.runningProcesses.contains(name)
            out.append(PopupRow(
                id: "proc.\(name)",
                icon: name,
                label: running ? "running ✕" : "stopped",
                color: running ? Self.okColor : Self.idleColor,
                action: running ? "kill:name:\(name)" : nil
            ))
        }

        for listener in scan.listening.sorted(by: { ($0.port, $0.pid) < ($1.port, $1.pid) }) {
            out.append(PopupRow(
                id: "port.\(listener.port).\(listener.pid)",
                icon: String(listener.port),
                label: "\(listener.process) ✕",
                color: Self.textColor,
                action: "kill:pid:\(listener.pid)"
            ))
        }

        if out.isEmpty {
            out.append(PopupRow(id: "none", icon: "—", label: "nothing listening", color: Self.idleColor))
        }
        return out
    }

    /// `kill:name:<proc>` or `kill:pid:<pid>`, sent by a popup row click.
    ///
    /// TERM first, KILL if it survives, without re-deriving the target: the
    /// row already carries it.
    public func handle(command: String) {
        let parts = command.split(separator: ":").map(String.init)
        guard parts.count == 3, parts[0] == "kill" else { return }

        let target = parts[2]
        let pids: Set<pid_t>
        switch parts[1] {
        case "pid":
            guard let pid = Int32(target), pid > 1, targets[pid] != nil else { return }
            pids = [pid]
        case "name":
            guard watchedProcesses.contains(target),
                  let matching = lastScan?.processIDs[target] else { return }
            pids = matching
        default:
            return
        }

        for pid in pids {
            guard let identity = targets[pid], ProcessIdentity.read(pid) == identity else { continue }
            guard Darwin.kill(pid, SIGTERM) == 0 else { continue }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                // A process may exit and its pid may be reused during the
                // grace period. Never escalate against a different process.
                guard ProcessIdentity.read(pid) == identity else { return }
                Darwin.kill(pid, SIGKILL)
            }
        }
    }

    // MARK: - Scanning

    public struct Listener: Hashable, Sendable {
        public let port: UInt16
        public let pid: pid_t
        public let process: String
    }

    public struct Scan: Sendable {
        public var listening: Set<Listener>
        public var runningProcesses: Set<String>
        public var processIDs: [String: Set<pid_t>] = [:]
    }

    /// Walks every process's socket descriptors once.
    ///
    /// Exposed so `funkybar doctor` and the popup builder can reuse one scan
    /// rather than each running its own.
    public nonisolated static func scan(ports: Set<UInt16>, processes: Set<String>) -> Scan {
        Scanner().scan(ports: ports, processes: processes)
    }

    /// Scan state whose buffers survive between scans, so a steady-state scan
    /// allocates nothing for the pid list or descriptor tables.
    ///
    /// Not thread-safe: confine an instance to one queue.
    public final class Scanner: @unchecked Sendable {
        public init() {}

        private var pids: [pid_t] = []
        private var descriptors: [proc_fdinfo] = []
        private var nameBuffer = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)

        /// Slack added to every size query. The kernel answers with the size
        /// at the moment of asking; a process or descriptor created before the
        /// second call would otherwise be cut off the end of the list.
        private static let slack = 32

        public func scan(ports: Set<UInt16>, processes: Set<String>) -> Scan {
            var listening = Set<Listener>()
            var running = Set<String>()
            var processIDs: [String: Set<pid_t>] = [:]
            guard !ports.isEmpty || !processes.isEmpty else {
                return Scan(listening: [], runningProcesses: [])
            }

            let count = listPIDs()
            for index in 0 ..< count {
                let pid = pids[index]
                guard pid > 0 else { continue }

                // The name is needed to match a watched process or to label a
                // listener; skip the syscall when neither applies.
                var name: String?
                if !processes.isEmpty {
                    let resolved = processName(pid)
                    name = resolved
                    if !resolved.isEmpty, processes.contains(resolved) {
                        running.insert(resolved)
                        processIDs[resolved, default: []].insert(pid)
                    }
                }

                // Skip the descriptor walk entirely when no ports are watched.
                guard !ports.isEmpty else { continue }

                for port in listeningPorts(pid, wanted: ports) {
                    if name == nil { name = processName(pid) }
                    listening.insert(Listener(port: port, pid: pid, process: name ?? ""))
                }
            }

            return Scan(listening: listening, runningProcesses: running, processIDs: processIDs)
        }

        /// Fills `pids`, growing it once if the list filled the buffer.
        private func listPIDs() -> Int {
            let size = MemoryLayout<pid_t>.size
            let byteCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
            guard byteCount > 0 else { return 0 }
            let wanted = Int(byteCount) / size + Self.slack
            if pids.count < wanted { pids = [pid_t](repeating: 0, count: wanted) }

            for attempt in 0 ..< 2 {
                let capacity = pids.count
                let written = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(capacity * size))
                guard written > 0 else { return 0 }
                let count = Int(written) / size
                // A full buffer may mean a truncated list.
                guard count >= capacity, attempt == 0 else { return count }
                pids = [pid_t](repeating: 0, count: capacity * 2)
            }
            return 0
        }

        private func processName(_ pid: pid_t) -> String {
            let length = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count))
            guard length > 0 else { return "" }
            return String(decoding: nameBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }

        /// Fills `descriptors`, growing it once if the table filled the buffer.
        private func listDescriptors(_ pid: pid_t) -> Int {
            let size = MemoryLayout<proc_fdinfo>.size
            let byteCount = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard byteCount > 0 else { return 0 }
            let wanted = Int(byteCount) / size + Self.slack
            if descriptors.count < wanted {
                descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: wanted)
            }

            for attempt in 0 ..< 2 {
                let capacity = descriptors.count
                let written = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(capacity * size))
                guard written > 0 else { return 0 }
                let count = Int(written) / size
                guard count >= capacity, attempt == 0 else { return count }
                descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity * 2)
            }
            return 0
        }

        private func listeningPorts(_ pid: pid_t, wanted: Set<UInt16>) -> [UInt16] {
            let count = listDescriptors(pid)
            var found: [UInt16] = []
            for index in 0 ..< count {
                let descriptor = descriptors[index]
                guard descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { continue }

                var info = socket_fdinfo()
                let size = proc_pidfdinfo(
                    pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO,
                    &info, Int32(MemoryLayout<socket_fdinfo>.size)
                )
                guard size == Int32(MemoryLayout<socket_fdinfo>.size) else { continue }
                guard info.psi.soi_kind == SOCKINFO_TCP else { continue }
                guard info.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }

                // Local port is stored in network byte order.
                let raw = info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport
                let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: raw))
                if wanted.contains(port) { found.append(port) }
            }
            return found
        }
    }
}
