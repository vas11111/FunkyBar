import Darwin
import Foundation
import TestKit
import FunkyBarProviders

// Regression tests for how child processes are started, waited on, queued,
// restarted and stopped. Every process a test starts is killed before it ends.

private func spinUntil(timeout: Double = 2, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
}

private func spin(for seconds: Double) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

private func isAlive(_ pid: pid_t) -> Bool {
    pid > 0 && (Darwin.kill(pid, 0) == 0 || errno == EPERM)
}

private func isGone(_ pid: pid_t) -> Bool {
    Darwin.kill(pid, 0) != 0 && errno == ESRCH
}

/// Timer-driven wakeups this process has taken so far.
private func timerWakeups() -> UInt64 {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    return status == 0 ? info.ri_interrupt_wkups : 0
}

/// Lines from a stream, collected on the main thread.
@MainActor
private final class Lines {
    var values: [String] = []
    var pids: [pid_t] { values.compactMap { pid_t($0) } }
}

/// Collects asynchronous results from runner completions.
private final class Outcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Swift.Result<ProcessRunner.Result, ProcessRunner.Failure>] = [:]
    func record(_ key: String, _ value: Swift.Result<ProcessRunner.Result, ProcessRunner.Failure>) {
        lock.lock(); values[key] = value; lock.unlock()
    }
    func get(_ key: String) -> Swift.Result<ProcessRunner.Result, ProcessRunner.Failure>? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }
}

private extension Swift.Result where Success == ProcessRunner.Result, Failure == ProcessRunner.Failure {
    var isBusy: Bool { if case .failure(.busy) = self { return true } else { return false } }
    var output: ProcessRunner.Result? { if case .success(let value) = self { return value } else { return nil } }
}

let processLifetimeSuites: [Suite] = [

    Suite("Process runner lifetime") { s in

        s.test("a backgrounded program does not hold a click to its deadline") { t in
            // `app &` in on_click: the shell exits at once but the program
            // inherits the pipes. The run used to wait out its 10s deadline,
            // report a timeout, then kill the program it had just launched.
            let started = Date()
            let result = ProcessRunner(timeout: 10).runSynchronously("sleep 30 & echo $!; exit 0")
            let elapsed = Date().timeIntervalSince(started)
            guard case .success(let output) = result else { return t.fail("spawn failed") }
            let background = pid_t(output.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            defer { if background > 0 { Darwin.kill(background, SIGKILL) } }
            t.expectEqual(output.status, 0)
            t.expectEqual(output.timedOut, false)
            t.expect(elapsed < 1, "took \(elapsed)s; the run waited on the background child's pipes")
            t.expect(isAlive(background), "the backgrounded program was killed with the run")
        }

        s.test("output written just after the direct child exits is kept") { t in
            let result = ProcessRunner(timeout: 5).runSynchronously("(sleep 0.03; echo late) & echo early")
            guard case .success(let output) = result else { return t.fail("spawn failed") }
            t.expectContains(output.standardOutput, "early")
            t.expectContains(output.standardOutput, "late")
            t.expectEqual(output.status, 0)
        }

        s.test("the deadline still kills the group while the direct child runs") { t in
            let result = ProcessRunner(timeout: 0.3).runSynchronously("sleep 30 & echo $!; wait")
            guard case .success(let output) = result else { return t.fail("spawn failed") }
            let background = pid_t(output.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            defer { if background > 0 { Darwin.kill(background, SIGKILL) } }
            t.expect(output.timedOut)
            t.expect(spinUntil { isGone(background) }, "the group outlived a timed-out run")
        }

        s.test("a timeout still kills a TERM-ignoring member after the shell dies") { t in
            // TERM ends the shell, which used to stop the escalation: SIGKILL
            // was only sent while the direct child was alive.
            let result = ProcessRunner(timeout: 0.3).runSynchronously("(trap '' TERM; exec sleep 30) & echo $!; wait")
            guard case .success(let output) = result else { return t.fail("spawn failed") }
            let member = pid_t(output.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            defer { if member > 0 { Darwin.kill(member, SIGKILL) } }
            t.expect(output.timedOut)
            t.expect(member > 0, "no pid in \(output.standardOutput)")
            t.expect(spinUntil { isGone(member) }, "a member ignoring TERM outlived the deadline")
        }

        s.test("a backgrounded program can keep writing after the run returns") { t in
            // The read ends were closed after the grace, and children run with
            // SIGPIPE at its default, so the program died on its next write.
            let result = ProcessRunner(timeout: 10).runSynchronously("(sleep 0.4; echo late; echo late >&2; exec sleep 30) & echo $!; exit 0")
            guard case .success(let output) = result else { return t.fail("spawn failed") }
            let background = pid_t(output.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            defer { if background > 0 { Darwin.kill(background, SIGKILL) } }
            t.expectEqual(output.status, 0)
            spin(for: 0.8)
            t.expect(isAlive(background), "the backgrounded program died writing to a closed pipe")
        }

        s.test("waiting on a quiet child takes no timer wakeups") { t in
            // The old loop polled every 50ms: 20 wakeups for this one second.
            for command in ["sleep 1", "exec >/dev/null 2>&1; sleep 1"] {
                let before = timerWakeups()
                let result = ProcessRunner(timeout: 10).runSynchronously(command)
                let wakeups = timerWakeups() - before
                t.expectEqual(result.output?.status, 0)
                t.expect(wakeups < 5, "\(command): \(wakeups) timer wakeups")
            }
        }

        s.test("children start with default signal dispositions") { t in
            // The daemon ignores SIGTERM to handle it with a dispatch source,
            // and an ignored signal survives exec unless the spawn resets it.
            let previous = signal(SIGTERM, SIG_IGN)
            defer { signal(SIGTERM, previous) }
            let result = ProcessRunner(timeout: 5).runSynchronously("kill -TERM $$; echo survived")
            t.expectEqual(result.output?.status, 128 + SIGTERM)
            t.expectEqual(result.output?.standardOutput, "")
        }

        s.test("clicks queue behind a full runner while polls fail fast") { t in
            // Four slots, all held by sleepers.
            let outcomes = Outcomes()
            let holder = ProcessRunner(timeout: 5, admission: .failFast)
            for index in 0 ..< 4 {
                holder.run("sleep 0.4") { outcomes.record("hold\(index)", $0) }
            }
            // Admission is decided on the calling thread, so the slots are
            // already taken here.
            t.expect(ProcessRunner().runSynchronously("true").isBusy, "a synchronous run queued")
            ProcessRunner(admission: .failFast).run("true") { outcomes.record("poll", $0) }
            for index in 0 ..< 8 {
                ProcessRunner().run("echo \(index)") { outcomes.record("click\(index)", $0) }
            }
            ProcessRunner().run("true") { outcomes.record("overflow", $0) }

            let finished = spinUntil(timeout: 5) { outcomes.count == 14 }
            t.expect(finished, "only \(outcomes.count) of 14 runs completed")
            t.expect(outcomes.get("poll")?.isBusy == true, "a poll waited for a slot")
            t.expect(outcomes.get("overflow")?.isBusy == true, "the click queue is unbounded")
            for index in 0 ..< 8 {
                let output = outcomes.get("click\(index)")?.output
                t.expectEqual(output?.standardOutput, "\(index)\n", "queued click \(index)")
            }
            // The queue drained, so the runner is free again.
            t.expectEqual(ProcessRunner().runSynchronously("true").output?.status, 0)
        }
    },

    Suite("Streaming process lifetime") { s in

        s.test("a source that prints once and exits backs off") { t in
            // Backoff used to reset on every line, so this restarted at the
            // initial delay forever: ~24 runs in this window, 170k a day at 0.5s.
            let count = MainActor.assumeIsolated {
                let lines = Lines()
                let policy = StreamingProcess.RestartPolicy(initialDelay: 0.05, maximumDelay: 60, healthyUptime: 10)
                let stream = StreamingProcess(executable: "/bin/sh", arguments: ["-c", "echo x"],
                                              restart: policy) { lines.values.append($0) }
                stream.start()
                spin(for: 1.2)
                stream.stop()
                return lines.values.count
            }
            // Spawns at 0, .05, .15, .35, .75; the next would be at 1.55.
            t.expect((3 ... 6).contains(count), "\(count) runs in 1.2s")
        }

        s.test("restartIfWaiting cuts a long backoff short") { t in
            // A cold start (bar before AeroSpace) backs off for minutes; a
            // successful poll uses this to bring the stream back at once.
            let (kicked, count, afterStop) = MainActor.assumeIsolated { () -> (Bool, Int, Bool) in
                let lines = Lines()
                let policy = StreamingProcess.RestartPolicy(initialDelay: 30, maximumDelay: 60, healthyUptime: 10)
                let stream = StreamingProcess(executable: "/bin/sh", arguments: ["-c", "echo x"],
                                              restart: policy) { lines.values.append($0) }
                stream.start()
                _ = spinUntil { lines.values.count == 1 }
                spin(for: 0.2)
                let kicked = stream.restartIfWaiting()
                _ = spinUntil { lines.values.count == 2 }
                stream.stop()
                return (kicked, lines.values.count, stream.restartIfWaiting())
            }
            t.expect(kicked, "no restart was pending")
            t.expectEqual(count, 2)
            t.expect(!afterStop, "a stopped stream restarted")
        }

        s.test("a source that stayed up restarts promptly") { t in
            let count = MainActor.assumeIsolated {
                let lines = Lines()
                let policy = StreamingProcess.RestartPolicy(initialDelay: 0.02, maximumDelay: 60, healthyUptime: 0.1)
                let stream = StreamingProcess(executable: "/bin/sh", arguments: ["-c", "echo x; sleep 0.15"],
                                              restart: policy) { lines.values.append($0) }
                stream.start()
                spin(for: 2)
                stream.stop()
                return lines.values.count
            }
            // About 11 with the reset, 6 if backoff kept doubling.
            t.expect(count >= 9, "\(count) runs in 2s; a healthy run did not reset backoff")
        }

        s.test("a restart from before stop() does not leak into the next start()") { t in
            let (pids, leaked) = MainActor.assumeIsolated { () -> ([pid_t], [pid_t]) in
                let lines = Lines()
                // Each run lasts 0.2s and restarts after 0.3s, then 0.6s.
                let policy = StreamingProcess.RestartPolicy(initialDelay: 0.3, maximumDelay: 60, healthyUptime: 10)
                let stream = StreamingProcess(executable: "/bin/sh", arguments: ["-c", "echo $$; exec sleep 0.2"],
                                              restart: policy) { lines.values.append($0) }
                stream.start()
                _ = spinUntil { lines.pids.count == 1 }
                stream.stop()
                stream.start()
                _ = spinUntil { lines.pids.count == 2 }
                // The stopped child's reader used to schedule its own restart
                // into the new run: a second restart chain per stop/start (a
                // config reload), each one spawning outside the backoff.
                // Expected here: the replacement at 0, one restart at 0.5,
                // the next not before 1.3. The stale chain added one at 0.3.
                spin(for: 1.0)
                let pids = lines.pids
                stream.stop()
                _ = spinUntil { lines.pids.allSatisfy(isGone) }
                let leaked = lines.pids.filter { !isGone($0) }
                for pid in leaked { Darwin.kill(-pid, SIGKILL); Darwin.kill(pid, SIGKILL) }
                return (pids, leaked)
            }
            t.expectEqual(pids.count, 3, "children: \(pids)")
            t.expectEqual(leaked, [], "children that survived stop()")
        }

        s.test("an immediate restart does not spare a child that ignores TERM") { t in
            let (first, gone) = MainActor.assumeIsolated { () -> (pid_t, Bool) in
                let lines = Lines()
                let stream = StreamingProcess(executable: "/bin/sh", arguments: ["-c",
                    "trap '' TERM; echo $$; while :; do sleep 1; done"
                ]) { lines.values.append($0) }
                stream.start()
                _ = spinUntil { !lines.pids.isEmpty }
                let first = lines.pids.first ?? 0
                stream.stop()
                stream.start()
                // The delayed SIGKILL used to check `stopped`, which start()
                // had already cleared.
                let gone = spinUntil { isGone(first) }
                stream.stop()
                _ = spinUntil { lines.pids.allSatisfy(isGone) }
                for pid in lines.pids + [first] where pid > 0 && !isGone(pid) { Darwin.kill(-pid, SIGKILL) }
                return (first, gone)
            }
            t.expect(first > 0, "the stream never reported its pid")
            t.expect(gone, "a TERM-ignoring child survived stop() followed by start()")
        }

        s.test("stream children start with default signal dispositions") { t in
            let lines = MainActor.assumeIsolated { () -> [String] in
                let previous = signal(SIGTERM, SIG_IGN)
                defer { signal(SIGTERM, previous) }
                let lines = Lines()
                let stream = StreamingProcess(executable: "/bin/sh", arguments: ["-c",
                    "kill -TERM $$; echo survived"
                ]) { lines.values.append($0) }
                stream.start()
                spin(for: 0.3)
                stream.stop()
                return lines.values
            }
            t.expectEqual(lines, [])
        }
    },
]
