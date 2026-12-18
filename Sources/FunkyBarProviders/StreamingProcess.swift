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

    private let executable: String
    private let arguments: [String]
    private let onLine: @MainActor (String) -> Void
    private let queue = DispatchQueue(label: "funkybar.stream", qos: .utility)

    private let lock = NSLock()
    private var pid: pid_t = 0
    private var stopped = true
    private var restartDelay: Double = 0.5
    private let pendingLines = DispatchSemaphore(value: 128)

    public init(command: String, onLine: @escaping @MainActor (String) -> Void) {
        self.executable = "/bin/sh"
        self.arguments = ["-c", "exec \(command)"]
        self.onLine = onLine
    }

    public init(executable: String, arguments: [String], onLine: @escaping @MainActor (String) -> Void) {
        self.executable = executable
        self.arguments = arguments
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
        lock.unlock()
        spawn()
    }

    public func stop() {
        lock.lock()
        stopped = true
        let child = pid
        lock.unlock()

        // Signal only. The read loop owns the descriptor and closes it once
        // the kill drops the write end and `read` returns EOF. Closing it here
        // as well would be a double close, and fd numbers get reused, so the
        // second close can land on an unrelated live descriptor.
        terminate(child)
        // An uncooperative source must not retain a read thread or survive a
        // reload. The read loop clears pid after reaping, preventing a delayed
        // signal from hitting a reused pid.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.stopped, self.pid == child, child > 0 else { return }
            kill(-child, SIGKILL)
            kill(child, SIGKILL)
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

    private func spawn() {
        guard !executable.isEmpty,
              ([executable] + arguments).allSatisfy({ !$0.utf8.contains(0) }) else { return }
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return scheduleRestart() }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Same session rule as ProcessRunner: a child in session 0 breaks
        // waitpid for anything it spawns (#807).
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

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
            return scheduleRestart()
        }

        lock.lock()
        let shouldStop = stopped
        if !shouldStop { pid = child }
        lock.unlock()

        if shouldStop {
            // Told to stop mid-spawn. Reap here, or it becomes a zombie that
            // is never waited on and the pid is held for the process lifetime.
            terminate(child)
            kill(-child, SIGKILL)
            kill(child, SIGKILL)
            close(fds[0])
            var ignored: Int32 = 0
            waitpid(child, &ignored, 0)
            return
        }

        let readFD = fds[0]
        let childPID = child
        queue.async { [self] in
            self.readLines(from: readFD)

            var exitStatus: Int32 = 0
            while waitpid(childPID, &exitStatus, 0) < 0, errno == EINTR {}

            self.lock.lock()
            if self.pid == childPID { self.pid = 0 }
            self.lock.unlock()

            self.scheduleRestart()
        }
    }

    private func readLines(from fd: Int32) {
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

                // A live stream means the source is healthy; reset backoff.
                lock.lock()
                restartDelay = 0.5
                lock.unlock()

                // Apply backpressure if the main thread cannot consume a
                // noisy source. Queueing unlimited callbacks defeats the line
                // size cap just as effectively as one unlimited line.
                while pendingLines.wait(timeout: .now() + 0.1) != .success {
                    lock.lock()
                    let halted = stopped
                    lock.unlock()
                    if halted { return }
                }
                let gate = pendingLines
                DispatchQueue.main.async { [weak self] in
                    defer { gate.signal() }
                    guard let self else { return }
                    self.lock.lock()
                    let active = !self.stopped
                    self.lock.unlock()
                    guard active else { return }
                    MainActor.assumeIsolated { self.onLine(line) }
                }
            }
            if pending.count > maximumLineBytes {
                pending.removeAll(keepingCapacity: true)
                discardingLongLine = true
            }
        }
    }

    private func scheduleRestart() {
        lock.lock()
        let shouldStop = stopped
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, 30)
        lock.unlock()

        guard !shouldStop else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let halted = self.stopped
            self.lock.unlock()
            guard !halted else { return }
            self.spawn()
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
///
/// The directory watch also wakes for unrelated entries in that directory, so
/// a wake costs one `stat` per watched path and a comparison. Descriptors and
/// dispatch sources are replaced only when what should be watched has moved:
/// a new inode, a path appearing or vanishing, or a symlink retargeted.
public final class FileWatcher: @unchecked Sendable {
    private let path: String
    private let onChange: @MainActor () -> Void
    private let queue = DispatchQueue(label: "funkybar.filewatch", qos: .utility)

    // Confined to queue, including start/stop. Generation checks also suppress
    // deliveries that were already queued on main when the watcher stopped.
    private var sources: [Watch: DispatchSourceFileSystemObject] = [:]
    private var running = false
    private var generation = UUID()
    private var pending: DispatchWorkItem?
    private var stamp: Stamp?
    private var arms = 0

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

    /// One vnode to hold open, identified so a replaced inode at the same
    /// path counts as different.
    private struct Watch: Hashable {
        let path: String
        let device: Int32
        let inode: UInt64
        let isDirectory: Bool
    }

    public init(path: String, onChange: @escaping @MainActor () -> Void) {
        self.path = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).path
        self.onChange = onChange
    }

    /// How many times the watch set has been opened or replaced. Diagnostics
    /// and tests: an event that changed nothing must not move it.
    public var armCount: Int { queue.sync { arms } }

    public func start() {
        queue.sync {
            guard !running else { return }
            running = true
            generation = UUID()
            let resolved = resolvedPath()
            stamp = currentStamp(resolved: resolved)
            rearm(to: desiredWatches(resolved: resolved))
            if currentStamp(resolved: resolvedPath()) != stamp { scheduleChange() }
        }
    }

    public func stop() {
        queue.sync {
            running = false
            generation = UUID()
            pending?.cancel()
            pending = nil
            for source in sources.values { source.cancel() }
            sources.removeAll()
        }
    }

    deinit {
        pending?.cancel()
        for source in sources.values { source.cancel() }
    }

    private func resolvedPath() -> String {
        (path as NSString).resolvingSymlinksInPath
    }

    private func currentStamp(resolved: String) -> Stamp {
        var info = stat()
        let exists = stat(path, &info) == 0
        return Stamp(resolved: resolved, exists: exists, inode: UInt64(info.st_ino),
                     size: info.st_size, modifiedSeconds: info.st_mtimespec.tv_sec,
                     modifiedNanos: info.st_mtimespec.tv_nsec,
                     changedSeconds: info.st_ctimespec.tv_sec,
                     changedNanos: info.st_ctimespec.tv_nsec)
    }

    /// The vnodes that should be held open right now.
    ///
    /// Both the symlink's directory and its target's directory. If a directory
    /// does not exist yet, its nearest existing ancestor, so creating the
    /// missing directories restores the watch automatically.
    ///
    /// Directory events cover replacement, but do not report writes to an
    /// existing file's contents, so the live file is watched as well for
    /// writers such as `echo value > state` and editors that save in place.
    private func desiredWatches(resolved: String) -> Set<Watch> {
        var watches = Set<Watch>()
        let files = path == resolved ? [path] : [path, resolved]
        for file in files {
            var directory = (file as NSString).deletingLastPathComponent
            while true {
                var info = stat()
                if stat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
                    watches.insert(Watch(path: directory, device: info.st_dev,
                                         inode: UInt64(info.st_ino), isDirectory: true))
                    break
                }
                let parent = (directory as NSString).deletingLastPathComponent
                guard parent != directory, !parent.isEmpty else { break }
                directory = parent
            }
            var info = stat()
            if stat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
                watches.insert(Watch(path: file, device: info.st_dev,
                                     inode: UInt64(info.st_ino), isDirectory: false))
            }
        }
        return watches
    }

    /// Replaces only the watches that differ. Returns whether anything did.
    @discardableResult
    private func rearm(to desired: Set<Watch>) -> Bool {
        guard running else { return false }
        let current = Set(sources.keys)
        guard desired != current else { return false }
        arms += 1
        for stale in current.subtracting(desired) {
            sources.removeValue(forKey: stale)?.cancel()
        }
        for watch in desired.subtracting(current) {
            let descriptor = open(watch.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            // Content-only events on a directory are its entries' business;
            // the file itself is watched for those.
            let mask: DispatchSource.FileSystemEvent = watch.isDirectory
                ? [.write, .link, .rename, .delete, .revoke]
                : [.write, .extend, .link, .rename, .delete, .revoke, .attrib]
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: mask, queue: queue
            )
            source.setEventHandler { [weak self] in self?.scheduleChange() }
            source.setCancelHandler { close(descriptor) }
            source.activate()
            sources[watch] = source
        }
        return true
    }

    private func scheduleChange() {
        guard running else { return }
        pending?.cancel()
        let generation = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.generation == generation else { return }
            let resolved = self.resolvedPath()
            let newStamp = self.currentStamp(resolved: resolved)
            let changed = newStamp != self.stamp
            self.stamp = newStamp
            // Something may move between the stat and the re-arm; look once
            // more, but only when the re-arm opened anything.
            if self.rearm(to: self.desiredWatches(resolved: resolved)),
               self.currentStamp(resolved: self.resolvedPath()) != newStamp {
                self.scheduleChange()
            }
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
