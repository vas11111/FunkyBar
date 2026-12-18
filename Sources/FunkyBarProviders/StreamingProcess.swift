import Darwin
import Foundation

/// A long-lived child process whose stdout is read line by line.
///
/// Distinct from `ProcessRunner`, which runs a command to completion. Some
/// sources are event streams rather than questions: `aerospace subscribe`
/// holds a socket open and pushes a JSON line per event, which turns workspace
/// tracking from a poll into a notification.
///
/// Restarts with backoff if the child dies, so quitting and relaunching the
/// window manager does not permanently deafen the bar.
public final class StreamingProcess: @unchecked Sendable {

    /// How a dead stream is restarted.
    ///
    /// Backoff resets only after a child has stayed up for `healthyUptime`.
    /// Resetting on output instead let a source that prints one line and
    /// exits restart every half second forever, which is about 170,000 spawns
    /// a day: the exact cost this rewrite exists to remove.
    public struct RestartPolicy: Sendable {
        public var initialDelay: Double
        public var maximumDelay: Double
        public var healthyUptime: Double

        public init(initialDelay: Double = 0.5, maximumDelay: Double = 300, healthyUptime: Double = 10) {
            // A zero delay doubles to zero: a tight respawn loop.
            self.initialDelay = max(0.01, initialDelay)
            self.maximumDelay = max(self.initialDelay, maximumDelay)
            self.healthyUptime = max(0, healthyUptime)
        }
    }

    private let executable: String
    private let arguments: [String]
    private let policy: RestartPolicy
    private let onLine: @MainActor (String) -> Void
    private let queue = DispatchQueue(label: "funkybar.stream", qos: .utility)

    private let lock = NSLock()
    /// The current generation's child, for `isRunning`.
    private var pid: pid_t = 0
    /// Every child spawned and not yet reaped, from any generation. Only these
    /// are ever signalled, always under `lock`, and a reader removes its child
    /// under `lock` before `waitpid` frees the pid. So no signal, however
    /// delayed, can reach a pid the kernel has handed to someone else.
    private var unreaped = Set<pid_t>()
    private var stopped = true
    /// Bumped by `start()` and `stop()`. A reader or a pending restart from an
    /// earlier generation must not spawn into, or deliver lines to, the
    /// current one.
    private var generation: UInt64 = 0
    private var restartDelay: Double
    private let pendingLines = DispatchSemaphore(value: 128)

    public init(command: String, restart: RestartPolicy = RestartPolicy(),
                onLine: @escaping @MainActor (String) -> Void) {
        self.executable = "/bin/sh"
        self.arguments = ["-c", "exec \(command)"]
        self.policy = restart
        self.restartDelay = restart.initialDelay
        self.onLine = onLine
    }

    public init(executable: String, arguments: [String], restart: RestartPolicy = RestartPolicy(),
                onLine: @escaping @MainActor (String) -> Void) {
        self.executable = executable
        self.arguments = arguments
        self.policy = restart
        self.restartDelay = restart.initialDelay
        self.onLine = onLine
    }

    /// Spawns immediately, then reads in the background.
    ///
    /// The spawn is deliberately synchronous. Doing it on a background queue
    /// left a window where `stop()` ran before `pid` was recorded, found
    /// nothing to kill, and returned; if the process then exited, the child
    /// outlived it with ppid 1. Short-lived invocations such as `--dump` hit
    /// that window every time.
    public func start() {
        lock.lock()
        guard stopped else { lock.unlock(); return }
        stopped = false
        generation &+= 1
        let current = generation
        restartDelay = policy.initialDelay
        lock.unlock()
        spawn(current)
    }

    public func stop() {
        lock.lock()
        stopped = true
        generation &+= 1
        let children = Array(unreaped)
        // Signal only, and under the lock (see `unreaped`). The read loop owns
        // the descriptor and closes it once the kill drops the write end and
        // `read` returns EOF. Closing it here as well would be a double close,
        // and fd numbers get reused, so the second close can land on an
        // unrelated live descriptor.
        for child in children { terminate(child) }
        lock.unlock()

        // An uncooperative source must not retain a read thread or survive a
        // reload. Keyed on `unreaped`, not on `stopped`, so a `start()` that
        // follows at once cannot spare the old child.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            for child in children where self.unreaped.contains(child) {
                kill(-child, SIGKILL)
                kill(child, SIGKILL)
            }
        }
    }

    /// Signals the whole process group.
    ///
    /// `POSIX_SPAWN_SETSID` makes the child a session and process-group
    /// leader, so `-pid` reaches anything it forked as well.
    private func terminate(_ child: pid_t) {
        guard child > 0 else { return }
        kill(-child, SIGTERM)
        kill(child, SIGTERM)
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pid > 0 && !stopped
    }

    /// True while `generation` is the live one. Call with `lock` held.
    private func isCurrent(_ generation: UInt64) -> Bool {
        !stopped && self.generation == generation
    }

    private func spawn(_ generation: UInt64) {
        guard !executable.isEmpty,
              ([executable] + arguments).allSatisfy({ !$0.utf8.contains(0) }) else { return }
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return scheduleRestart(generation, ranFor: 0) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Same session and signal rules as ProcessRunner: a child in session
        // 0 breaks waitpid for anything it spawns (#807).
        configureChildAttributes(&attributes)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)

        var child: pid_t = 0
        let environment = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        // `exec` so the shell replaces itself: one process to signal and reap,
        // with no grandchild that can outlive it.
        let status = withCStringArray([executable] + arguments) { argv in
            withCStringArray(environment) { envp in
                posix_spawnp(&child, executable, &actions, &attributes, argv, envp)
            }
        }
        close(fds[1])

        guard status == 0 else {
            close(fds[0])
            return scheduleRestart(generation, ranFor: 0)
        }
        let started = ProcessInfo.processInfo.systemUptime

        lock.lock()
        let current = isCurrent(generation)
        if current {
            pid = child
            unreaped.insert(child)
        }
        lock.unlock()

        if !current {
            // Told to stop mid-spawn. Nobody else knows this pid, so it is safe
            // to signal outside the lock. Reap here, or it becomes a zombie
            // that is never waited on and the pid is held for the process
            // lifetime.
            kill(-child, SIGKILL)
            kill(child, SIGKILL)
            close(fds[0])
            var ignored: Int32 = 0
            while waitpid(child, &ignored, 0) < 0, errno == EINTR {}
            return
        }

        let readFD = fds[0]
        let childPID = child
        queue.async { [self] in
            self.readLines(from: readFD, generation: generation)

            // Wait without reaping, forget the pid, then reap. Reaping first
            // left a window where stop()'s delayed SIGKILL still saw the pid
            // as ours after the kernel was free to reuse it.
            var info = siginfo_t()
            while waitid(P_PID, id_t(childPID), &info, WEXITED | WNOWAIT) < 0, errno == EINTR {}
            let ranFor = ProcessInfo.processInfo.systemUptime - started

            self.lock.lock()
            self.unreaped.remove(childPID)
            if self.pid == childPID { self.pid = 0 }
            self.lock.unlock()

            var exitStatus: Int32 = 0
            while waitpid(childPID, &exitStatus, 0) < 0, errno == EINTR {}

            self.scheduleRestart(generation, ranFor: ranFor)
        }
    }

    private func readLines(from fd: Int32, generation: UInt64) {
        defer { close(fd) }
        var pending = Data()
        var discardingLongLine = false
        let maximumLineBytes = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: 8192)

        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { break }
            pending.append(contentsOf: buffer[0 ..< count])

            // A stream can deliver partial lines, so only dispatch complete ones.
            while let newline = pending.firstIndex(of: 0x0A) {
                let lineData = pending[pending.startIndex ..< newline]
                let tooLong = discardingLongLine || lineData.count > maximumLineBytes
                pending.removeSubrange(pending.startIndex ... newline)
                discardingLongLine = false
                guard !tooLong else { continue }

                let line = String(decoding: lineData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }

                // Apply backpressure if the main thread cannot consume a
                // noisy source. Queueing unlimited callbacks defeats the line
                // size cap just as effectively as one unlimited line.
                while pendingLines.wait(timeout: .now() + 0.1) != .success {
                    lock.lock()
                    let live = isCurrent(generation)
                    lock.unlock()
                    if !live { return }
                }
                let gate = pendingLines
                DispatchQueue.main.async { [weak self] in
                    defer { gate.signal() }
                    guard let self else { return }
                    self.lock.lock()
                    let live = self.isCurrent(generation)
                    self.lock.unlock()
                    guard live else { return }
                    MainActor.assumeIsolated { self.onLine(line) }
                }
            }
            if pending.count > maximumLineBytes {
                pending.removeAll(keepingCapacity: true)
                discardingLongLine = true
            }
        }
    }

    private func scheduleRestart(_ generation: UInt64, ranFor uptime: Double) {
        lock.lock()
        guard isCurrent(generation) else { lock.unlock(); return }
        if uptime >= policy.healthyUptime { restartDelay = policy.initialDelay }
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, policy.maximumDelay)
        lock.unlock()

        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let live = self.isCurrent(generation)
            self.lock.unlock()
            guard live else { return }
            self.spawn(generation)
        }
    }
}

/// Watches a file and reports every change.
///
/// Watches the file and its containing directory. Apps that write state
/// atomically (temp file, delete, rename) destroy
/// the inode on every write, so a watch bound to the file itself dies after
/// the first change and any recovery races the gap where the file does not
/// exist. A directory watch has no such gap.
public final class FileWatcher: @unchecked Sendable {
    private let path: String
    private let onChange: @MainActor () -> Void
    private let queue = DispatchQueue(label: "funkybar.filewatch", qos: .utility)

    // Confined to queue, including start/stop. Generation checks also suppress
    // deliveries that were already queued on main when the watcher stopped.
    private var sources: [DispatchSourceFileSystemObject] = []
    private var running = false
    private var generation = UUID()
    private var pending: DispatchWorkItem?
    private var stamp: Stamp?

    private struct Stamp: Equatable {
        let resolved: String
        let exists: Bool
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int
    }

    public init(path: String, onChange: @escaping @MainActor () -> Void) {
        self.path = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).path
        self.onChange = onChange
    }

    public func start() {
        queue.sync {
            guard !running else { return }
            running = true
            generation = UUID()
            stamp = currentStamp()
            watchPaths()
            if currentStamp() != stamp { scheduleChange() }
        }
    }

    public func stop() {
        queue.sync {
            running = false
            generation = UUID()
            pending?.cancel()
            pending = nil
            for source in sources { source.cancel() }
            sources.removeAll()
        }
    }

    deinit {
        pending?.cancel()
        for source in sources { source.cancel() }
    }

    private func currentStamp() -> Stamp {
        let resolved = (path as NSString).resolvingSymlinksInPath
        var info = stat()
        let exists = stat(path, &info) == 0
        return Stamp(resolved: resolved, exists: exists, inode: UInt64(info.st_ino),
                     size: info.st_size, modifiedSeconds: info.st_mtimespec.tv_sec,
                     modifiedNanos: info.st_mtimespec.tv_nsec,
                     changedSeconds: info.st_ctimespec.tv_sec,
                     changedNanos: info.st_ctimespec.tv_nsec)
    }

    private func watchPaths() {
        for source in sources { source.cancel() }
        sources.removeAll()
        guard running else { return }

        // Watch both the symlink's directory and its target's directory. If a
        // directory does not exist yet, watch its nearest existing ancestor so
        // creating the missing directories restores the watch automatically.
        var directories = Set<String>()
        for file in [path, (path as NSString).resolvingSymlinksInPath] {
            var directory = (file as NSString).deletingLastPathComponent
            var isDirectory: ObjCBool = false
            while !FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory)
                    || !isDirectory.boolValue {
                let parent = (directory as NSString).deletingLastPathComponent
                guard parent != directory, !parent.isEmpty else { break }
                directory = parent
            }
            directories.insert(directory)
        }

        // Directory events cover replacement, but do not report writes to an
        // existing file's contents. Watch the live file as well for writers
        // such as `echo value > state` and editors that save in place.
        var paths = directories
        for file in [path, (path as NSString).resolvingSymlinksInPath] {
            var info = stat()
            if stat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG { paths.insert(file) }
        }
        for watchedPath in paths {
            let descriptor = open(watchedPath, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .extend, .link, .rename, .delete, .revoke, .attrib],
                queue: queue
            )
            source.setEventHandler { [weak self] in self?.scheduleChange() }
            source.setCancelHandler { close(descriptor) }
            source.activate()
            sources.append(source)
        }
    }

    private func scheduleChange() {
        guard running else { return }
        pending?.cancel()
        let generation = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.generation == generation else { return }
            let newStamp = self.currentStamp()
            let changed = newStamp != self.stamp
            self.stamp = newStamp
            self.watchPaths()
            if self.currentStamp() != newStamp { self.scheduleChange() }
            guard changed else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let active = self.queue.sync { self.running && self.generation == generation }
                guard active else { return }
                MainActor.assumeIsolated { self.onChange() }
            }
        }
        pending = work
        queue.asyncAfter(deadline: .now() + 0.05, execute: work)
    }
}

private func withCStringArray<R>(
    _ strings: [String],
    _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> R
) -> R {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { for pointer in pointers where pointer != nil { free(pointer) } }
    return pointers.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
}
