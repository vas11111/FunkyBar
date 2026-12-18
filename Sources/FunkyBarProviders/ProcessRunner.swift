import Darwin
import Foundation

/// Runs short-lived commands for the providers that still need a subprocess.
///
/// Two things upstream gets wrong and this fixes:
///
/// - **Session.** Upstream uses `vfork()` + `execvp()` with no `setsid()`, so
///   every plugin runs in session 0 with no controlling terminal. On macOS 26
///   that breaks `waitpid()` in grandchildren, which is why `brew outdated`
///   crashes inside a sketchybar plugin (#807). `POSIX_SPAWN_SETSID` gives the
///   child its own session.
/// - **Runaway children.** Upstream sets an `alarm()` and hopes. Here every run
///   has a hard deadline, output is capped, and a global concurrency limit
///   limits how many commands the bar launches at once.
public struct ProcessRunner: Sendable {

    public struct Result: Sendable {
        public let status: Int32
        public let standardOutput: String
        public let standardError: String
        public let timedOut: Bool

        public var succeeded: Bool { status == 0 && !timedOut }
    }

    public enum Failure: Error, Sendable {
        case spawnFailed(errno: Int32)
        case busy
    }

    /// What an asynchronous run does when every slot is taken.
    public enum Admission: Sendable {
        /// Wait in a short FIFO for a slot. For runs a person asked for, such
        /// as a click or a workspace switch, where a silent drop reads as a
        /// broken bar.
        case queue
        /// Fail at once with `.busy`. For polls, whose next tick asks again.
        case failFast
    }

    /// Caps how many commands can be in flight at once across the whole bar.
    static let slots = Slots(limit: 4, queueLimit: 8, maximumWait: 3)
    private static let queue = DispatchQueue(
        label: "funkybar.process", qos: .utility, attributes: .concurrent
    )

    /// How long output is still read after the direct child exits. A
    /// backgrounded descendant (`app &`) inherits the pipes and may hold them
    /// for its whole life; waiting for its EOF would hold the run to its
    /// deadline and then kill the program the user just launched.
    static let exitGrace: Double = 0.2

    public let timeout: Double
    public let outputLimit: Int
    public let admission: Admission

    /// `admission` defaults to `.queue` because most asynchronous callers are
    /// clicks. Polls should pass `.failFast`.
    public init(timeout: Double = 5, outputLimit: Int = 1 << 20, admission: Admission = .queue) {
        self.timeout = timeout.isFinite ? max(0, timeout) : 5
        self.outputLimit = max(0, outputLimit)
        self.admission = admission
    }

    /// Runs `command` through `/bin/sh -c` off the main thread.
    public func run(
        _ command: String,
        environment: [String: String] = [:],
        completion: @escaping @Sendable (Swift.Result<Result, Failure>) -> Void
    ) {
        schedule(completion) { $0.execute(executable: "/bin/sh", arguments: ["-c", command], environment: environment) }
    }

    /// Built-in actions pass data as arguments, bypassing shell parsing.
    public func run(
        executable: String,
        arguments: [String],
        completion: @escaping @Sendable (Swift.Result<Result, Failure>) -> Void
    ) {
        schedule(completion) { $0.execute(executable: executable, arguments: arguments, environment: [:]) }
    }

    private static let drainQueue = DispatchQueue(label: "funkybar.process.drain", qos: .background)
    /// Guarded by `drainQueue`.
    nonisolated(unsafe) private static var drains: [Int32: DispatchSourceRead] = [:]
    /// Each drain is one descriptor held for as long as the descendant keeps
    /// its end open. Past this many, fall back to closing.
    static let maximumDrains = 32

    /// Reads and discards whatever a run's backgrounded descendant still
    /// writes to the inherited pipe, closing at EOF. Costs nothing while the
    /// descendant is quiet: the source wakes only on data or EOF.
    static func keepDraining(_ fd: Int32) {
        drainQueue.async {
            guard drains.count < maximumDrains else { close(fd); return }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: drainQueue)
            source.setEventHandler {
                let count = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4096) {
                    read(fd, $0.baseAddress, $0.count)
                }
                if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) {
                    drains[fd]?.cancel()
                }
            }
            source.setCancelHandler {
                close(fd)
                drains[fd] = nil
            }
            drains[fd] = source
            source.resume()
        }
    }

    static var activeDrains: Int { drainQueue.sync { drains.count } }

    private func schedule(
        _ completion: @escaping @Sendable (Swift.Result<Result, Failure>) -> Void,
        _ body: @escaping @Sendable (ProcessRunner) -> Swift.Result<Result, Failure>
    ) {
        let runner = self
        Self.slots.acquire(queueing: admission == .queue) { admitted, dropped in
            Self.queue.async {
                guard admitted else {
                    // Reported by the caller, which knows what was dropped.
                    _ = dropped
                    completion(.failure(.busy))
                    return
                }
                let result = body(runner)
                Self.slots.release()
                completion(result)
            }
        }
    }

    /// Runs on the calling thread. Never queues: blocking a caller on other
    /// commands' deadlines is worse than reporting `.busy`.
    public func runSynchronously(
        _ command: String,
        environment: [String: String] = [:]
    ) -> Swift.Result<Result, Failure> {
        runSynchronously(executable: "/bin/sh", arguments: ["-c", command], environment: environment)
    }

    public func runSynchronously(
        executable: String,
        arguments: [String],
        environment: [String: String] = [:]
    ) -> Swift.Result<Result, Failure> {
        guard Self.slots.tryAcquire() else { return .failure(.busy) }
        defer { Self.slots.release() }
        return execute(executable: executable, arguments: arguments, environment: environment)
    }

    /// Spawns and supervises one command. The caller holds a slot.
    private func execute(
        executable: String,
        arguments: [String],
        environment: [String: String]
    ) -> Swift.Result<Result, Failure> {
        var merged = ProcessInfo.processInfo.environment
        merged.merge(environment) { _, new in new }
        let envStrings = merged.map { "\($0.key)=\($0.value)" }
        guard !executable.isEmpty,
              ([executable] + arguments + envStrings).allSatisfy({ !$0.utf8.contains(0) }) else {
            return .failure(.spawnFailed(errno: EINVAL))
        }

        var outPipe: [Int32] = [0, 0]
        var errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0 else { return .failure(.spawnFailed(errno: errno)) }
        guard pipe(&errPipe) == 0 else {
            close(outPipe[0]); close(outPipe[1])
            return .failure(.spawnFailed(errno: errno))
        }
        let queue = kqueue()
        guard queue >= 0 else {
            let error = errno
            for fd in outPipe + errPipe { close(fd) }
            return .failure(.spawnFailed(errno: error))
        }
        defer { close(queue) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }

        // POSIX_SPAWN_SETSID is the fix for #807. CLOEXEC_DEFAULT keeps our
        // socket and config descriptors out of the child.
        configureChildAttributes(&attributes)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)

        var pid: pid_t = 0
        let status = withCStrings([executable] + arguments) { argv in
            withCStrings(envStrings) { envp in
                posix_spawnp(&pid, executable, &actions, &attributes, argv, envp)
            }
        }

        close(outPipe[1])
        close(errPipe[1])

        guard status == 0 else {
            close(outPipe[0]); close(errPipe[0])
            return .failure(.spawnFailed(errno: status))
        }

        // Drain both pipes without blocking, and track the child separately.
        // EOF is not process exit: a command can close its output and keep
        // running. Conversely, a backgrounded grandchild can retain output
        // after the shell exits. One kqueue waits on both pipes and on the
        // child's exit, with the next deadline as its timeout, so a quiet run
        // costs no wakeups beyond its own events.
        var descriptors = [outPipe[0], errPipe[0]]
        defer { for fd in descriptors where fd >= 0 { close(fd) } }
        var changes: [kevent] = descriptors.map { fd -> kevent in
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            return kevent(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD),
                          fflags: 0, data: 0, udata: nil)
        }
        let readsRegistered = keventCall(queue, &changes, Int32(changes.count), nil, 0, nil) == 0
        var exitChange = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC),
                                flags: UInt16(EV_ADD | EV_ONESHOT), fflags: NOTE_EXIT, data: 0, udata: nil)
        // ESRCH here means the child has already exited; waitpid sees that.
        let exitRegistered = keventCall(queue, &exitChange, 1, nil, 0, nil) == 0

        var outData = Data()
        var errData = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var timedOut = false
        var sentKill = false
        var exitedAt: Double?
        var exitStatus: Int32 = 0

        func reap(blocking: Bool) {
            guard exitedAt == nil else { return }
            var waited: pid_t
            repeat { waited = waitpid(pid, &exitStatus, blocking ? 0 : WNOHANG) } while waited < 0 && errno == EINTR
            if waited == pid {
                exitedAt = ProcessInfo.processInfo.systemUptime
            } else if waited < 0 {
                exitedAt = ProcessInfo.processInfo.systemUptime
                exitStatus = -1
            }
        }

        func drain(_ index: Int) {
            let fd = descriptors[index]
            guard fd >= 0 else { return }
            // Bound work per turn so continuous output cannot starve the
            // deadline or the other pipe. Excess bytes are still drained, so
            // the output cap never gives a healthy child SIGPIPE.
            for _ in 0 ..< 4 {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 {
                    if index == 0 {
                        outData.append(contentsOf: buffer.prefix(min(count, outputLimit - outData.count)))
                    } else {
                        errData.append(contentsOf: buffer.prefix(min(count, outputLimit - errData.count)))
                    }
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    if count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
                        // Closing also removes the descriptor from the kqueue.
                        close(fd)
                        descriptors[index] = -1
                    }
                    return
                }
            }
        }

        var events = Array(repeating: kevent(), count: 4)
        while true {
            reap(blocking: false)
            let current = ProcessInfo.processInfo.systemUptime

            // Once the direct child exits on its own the run is over: its
            // status is the answer. Output still in flight gets a short grace,
            // then the read ends pass to a background drain rather than being
            // closed. Children run with SIGPIPE at its default, so closing
            // them killed a backgrounded program on its first write.
            if let exitedAt, !timedOut {
                if descriptors.allSatisfy({ $0 < 0 }) { break }
                if current >= exitedAt + Self.exitGrace {
                    for index in descriptors.indices where descriptors[index] >= 0 {
                        Self.keepDraining(descriptors[index])
                        descriptors[index] = -1
                    }
                    break
                }
            }
            // Start signalling only while the direct child is still running;
            // a group whose leader exited first is the user's backgrounded
            // program. Once a timeout has begun, though, it runs to SIGKILL
            // even if TERM already ended the shell: a member that ignores
            // TERM otherwise survives the deadline.
            if exitedAt == nil, !timedOut, current >= deadline {
                timedOut = true
                kill(-pid, SIGTERM)
                kill(pid, SIGTERM)
            }
            if timedOut, !sentKill, current >= deadline + 0.25 {
                sentKill = true
                kill(-pid, SIGKILL)
                if exitedAt == nil { kill(pid, SIGKILL) }
            }
            if timedOut, sentKill, exitedAt != nil, descriptors.allSatisfy({ $0 < 0 }) { break }
            // A detached descendant may keep a pipe open even after the
            // process group is gone. Do not wait indefinitely for its EOF.
            if timedOut, current >= deadline + 0.5 {
                reap(blocking: true)
                break
            }

            var wake: Double
            if let exitedAt, !timedOut { wake = exitedAt + Self.exitGrace }
            else if !timedOut { wake = deadline }
            else if !sentKill { wake = deadline + 0.25 }
            else { wake = deadline + 0.5 }
            if timedOut { wake = min(wake, deadline + 0.5) }
            // Without an exit event, fall back to ticking for waitpid.
            if exitedAt == nil, !exitRegistered { wake = min(wake, current + 0.05) }
            if !readsRegistered { wake = min(wake, current + 0.05) }
            let interval = max(0, wake - current)
            var pause = timespec(tv_sec: Int(interval), tv_nsec: Int((interval - interval.rounded(.down)) * 1e9))

            let count = keventCall(queue, nil, 0, &events, Int32(events.count), &pause)
            if count < 0 {
                if errno != EINTR { usleep(50_000) }
                continue
            }
            if !readsRegistered { drain(0); drain(1) }
            for event in events.prefix(Int(count)) {
                switch Int32(event.filter) {
                case EVFILT_READ:
                    if let index = descriptors.firstIndex(of: Int32(event.ident)) { drain(index) }
                case EVFILT_PROC:
                    // NOTE_EXIT is posted from inside exit, so the child is
                    // already on its way to being a zombie: block for it rather
                    // than race a WNOHANG against the last step of exit.
                    reap(blocking: true)
                default:
                    break
                }
            }
        }

        let signal = exitStatus & 0x7F
        let statusCode = exitStatus == -1 ? -1
            : (signal == 0 ? (exitStatus >> 8) & 0xFF : 128 + signal)

        return .success(
            Result(
                status: timedOut ? -1 : statusCode,
                standardOutput: String(decoding: outData, as: UTF8.self),
                standardError: String(decoding: errData, as: UTF8.self),
                timedOut: timedOut
            )
        )
    }

}

/// The bar-wide concurrency limit, with a short FIFO for runs that wait.
///
/// A plain semaphore can only fail fast or block a thread. Clicks need a
/// third answer: wait briefly behind the four commands already running, in
/// order, without parking a thread per waiter.
final class Slots: @unchecked Sendable {
    typealias Start = @Sendable (_ admitted: Bool, _ dropped: Bool) -> Void

    private let lock = NSLock()
    private let limit: Int
    private let queueLimit: Int
    /// A queued click older than this is dropped rather than fired late: a
    /// workspace switch that lands seconds after the user moved on is worse
    /// than one that never happens.
    private let maximumWait: Double
    private var running = 0
    private var waiting: [(since: Double, start: Start)] = []

    init(limit: Int, queueLimit: Int, maximumWait: Double) {
        self.limit = limit
        self.queueLimit = queueLimit
        self.maximumWait = maximumWait
    }

    /// Takes a slot if one is free and nobody is queued ahead.
    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running < limit, waiting.isEmpty else { return false }
        running += 1
        return true
    }

    /// Calls `start(true, _)` holding a slot, or `start(false, dropped)` if
    /// none is free and the run cannot or may not wait. `start` must not
    /// block: it can be called from `release()` on another run's thread.
    func acquire(queueing: Bool, _ start: @escaping Start) {
        lock.lock()
        if running < limit, waiting.isEmpty {
            running += 1
            lock.unlock()
            return start(true, false)
        }
        guard queueing, waiting.count < queueLimit else {
            lock.unlock()
            return start(false, queueing)
        }
        waiting.append((ProcessInfo.processInfo.systemUptime, start))
        lock.unlock()
    }

    /// Hands the slot to the oldest live waiter, or frees it.
    func release() {
        var expired: [Start] = []
        var next: Start?
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        while next == nil, !waiting.isEmpty {
            let entry = waiting.removeFirst()
            if now - entry.since > maximumWait { expired.append(entry.start) } else { next = entry.start }
        }
        if next == nil { running -= 1 }
        lock.unlock()
        for start in expired { start(false, true) }
        next?(true, false)
    }
}

/// Spawn attributes shared by every child the bar starts.
///
/// The daemon ignores SIGTERM, SIGINT and SIGHUP so dispatch sources can
/// handle them, and an ignored signal survives exec. Without resetting them a
/// command would ignore the deadline's SIGTERM, a stream would ignore stop(),
/// and an app launched from a click could not be quit with `kill`.
func configureChildAttributes(_ attributes: inout posix_spawnattr_t?) {
    var defaults = sigset_t()
    sigfillset(&defaults)
    sigdelset(&defaults, SIGKILL)
    sigdelset(&defaults, SIGSTOP)
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    var mask = sigset_t()
    sigemptyset(&mask)
    posix_spawnattr_setsigmask(&attributes, &mask)
    posix_spawnattr_setflags(
        &attributes,
        Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
    )
}

/// `kevent` names both a struct and a function; a free function keeps call
/// sites from resolving to the struct's initializer.
private func keventCall(
    _ queue: Int32, _ changes: UnsafePointer<kevent>?, _ changeCount: Int32,
    _ events: UnsafeMutablePointer<kevent>?, _ eventCount: Int32, _ timeout: UnsafePointer<timespec>?
) -> Int32 {
    kevent(queue, changes, changeCount, events, eventCount, timeout)
}

/// Bridges `[String]` to the NULL-terminated `char *const *` spawn wants.
private func withCStrings<R>(_ strings: [String], _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { for pointer in pointers where pointer != nil { free(pointer) } }
    return pointers.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
}
