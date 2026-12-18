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

]
