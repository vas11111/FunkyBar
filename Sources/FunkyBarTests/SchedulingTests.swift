import Darwin
import Foundation
import IOKit.ps
import TestKit
import FunkyBarCore
import FunkyBarProviders

// Wakeups, spawns and main-thread work: the efficiency budget's regressions.

@MainActor
private final class Recorder {
    var time: Double
    var fires = 0
    var updates: [ProviderUpdate] = []
    init(_ time: Double = 0) { self.time = time }
}

@MainActor
private func spin(until condition: () -> Bool, timeout: Double = 3) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
}

@MainActor
private func spin(for seconds: Double) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

private func withDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

/// Drives a wheel through `seconds` of fake time by jumping straight to each
/// armed deadline, the way the real one-shot would fire. Returns wakeups.
@MainActor
private func simulate(_ wheel: TimerWheel, _ clock: Recorder, seconds: Double) -> Int {
    let end = clock.time + seconds
    var wakes = 0
    while let deadline = wheel.armedDeadline, deadline <= end {
        clock.time = deadline
        wheel.tickNow()
        wakes += 1
    }
    return wakes
}

/// Wakeups per hour of the old shared repeating tick at the GCD.
private func gcdWakesPerHour(_ intervals: [Double]) -> Int {
    Int(3600 / TimerWheel.tickInterval(for: intervals))
}

private func listen(_ body: (UInt16) -> Void) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
    let bound = withUnsafePointer(to: &address) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, listen(fd, 1) == 0 else { return }
    var actual = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    body(UInt16(bigEndian: actual.sin_port))
}

let schedulingSuites: [Suite] = [
    Suite("Timer wheel one-shot scheduling") { s in
        s.test("intervals with a 1s GCD wake only when something is due") { t in
            let wakes = MainActor.assumeIsolated {
                let clock = Recorder(0)
                let wheel = TimerWheel(now: { clock.time })
                defer { wheel.removeAll() }
                wheel.register(id: "a", interval: 7) { clock.fires += 1 }
                wheel.register(id: "b", interval: 60) { clock.fires += 1 }
                return (simulate(wheel, clock, seconds: 3600), clock.fires)
            }
            // 514 multiples of 7, 60 minutes, 8 shared at multiples of 420.
            t.expectEqual(wakes.0, 514 + 60 - 8)
            t.expectEqual(wakes.1, 514 + 60)
            t.expectEqual(gcdWakesPerHour([7, 60]), 3600)
            print("       [7, 60]: \(gcdWakesPerHour([7, 60])) -> \(wakes.0) wakes/hour")
        }

        s.test("entries sharing a boundary fire in one wake") { t in
            let result = MainActor.assumeIsolated {
                let clock = Recorder(0)
                let wheel = TimerWheel(now: { clock.time })
                defer { wheel.removeAll() }
                wheel.register(id: "ports", interval: 5) { clock.fires += 1 }
                wheel.register(id: "clock", interval: 60) { clock.fires += 1 }
                return (simulate(wheel, clock, seconds: 60), clock.fires)
            }
            t.expectEqual(result.0, 12, "the minute must not cost a wake of its own")
            t.expectEqual(result.1, 13)
        }

        s.test("a representative config wakes no more than the shared tick did") { t in
            // ports, two seeded push items, clock, aerospace, battery.
            let intervals: [Double] = [5, 10, 10, 60, 60, 300]
            let wakes = MainActor.assumeIsolated {
                let clock = Recorder(0)
                let wheel = TimerWheel(now: { clock.time })
                defer { wheel.removeAll() }
                for (index, interval) in intervals.enumerated() {
                    wheel.register(id: "\(index)", interval: interval) {}
                }
                return simulate(wheel, clock, seconds: 3600)
            }
            t.expectEqual(wakes, gcdWakesPerHour(intervals))
            print("       \(intervals.map { Int($0) }): \(gcdWakesPerHour(intervals)) -> \(wakes) wakes/hour")
        }

        s.test("leeway is capped at a second and follows the fastest due entry") { t in
            t.expectEqual(TimerWheel.leeway(for: 60), 1)
            t.expectEqual(TimerWheel.leeway(for: 300), 1)
            t.expectEqual(TimerWheel.leeway(for: 5), 0.5)
            t.expectEqual(TimerWheel.leeway(for: 1), 0.1)
            t.expectEqual(TimerWheel.leeway(for: .infinity), 0.1)
            let leeways = MainActor.assumeIsolated {
                let clock = Recorder(1)
                let wheel = TimerWheel(now: { clock.time })
                defer { wheel.removeAll() }
                wheel.register(id: "clock", interval: 60) {}
                let minuteOnly = wheel.armedLeeway
                wheel.register(id: "ports", interval: 5) {}
                // Next deadline is t=5, where only the 5s entry is due.
                let fiveSecond = wheel.armedLeeway
                return [minuteOnly, fiveSecond, wheel.armedDeadline ?? -1]
            }
            t.expectEqual(leeways, [1, 0.5, 5])
        }

        s.test("a wake a hair early serves the boundary once, not twice") { t in
            let result = MainActor.assumeIsolated {
                let clock = Recorder(61)
                let wheel = TimerWheel(now: { clock.time })
                defer { wheel.removeAll() }
                wheel.register(id: "clock", interval: 60) { clock.fires += 1 }
                clock.time = 119.9995
                wheel.tickNow()
                let deadline = wheel.armedDeadline
                clock.time = 119.9999
                wheel.tickNow()
                return (clock.fires, deadline)
            }
            t.expectEqual(result.0, 1)
            t.expectEqual(result.1, 180)
        }

        s.test("a wake well before the boundary fires nothing and re-arms") { t in
            let result = MainActor.assumeIsolated {
                let clock = Recorder(61)
                let wheel = TimerWheel(now: { clock.time })
                defer { wheel.removeAll() }
                wheel.register(id: "clock", interval: 60) { clock.fires += 1 }
                clock.time = 119.5
                wheel.tickNow()
                return (clock.fires, wheel.armedDeadline)
            }
            t.expectEqual(result.0, 0)
            t.expectEqual(result.1, 120)
        }

        s.test("suspension disarms, resume and removal behave") { t in
            let result = MainActor.assumeIsolated {
                let clock = Recorder(61)
                let wheel = TimerWheel(now: { clock.time })
                wheel.register(id: "clock", interval: 60) {}
                wheel.register(id: "fast", interval: 7) {}
                let armed = wheel.armedDeadline
                let tick = wheel.currentTickInterval
                wheel.suspend()
                let suspended = wheel.armedDeadline
                clock.time = 200
                wheel.resume()
                let resumed = wheel.armedDeadline
                wheel.removeAll()
                return [armed, tick, suspended, resumed, wheel.armedDeadline]
            }
            t.expectEqual(result, [63, 7, nil, 203, nil])
        }

        s.test("setting the clock realigns and refreshes in either direction") { t in
            let result = MainActor.assumeIsolated {
                let clock = Recorder(61)
                let wheel = TimerWheel(now: { clock.time })
                defer { wheel.removeAll() }
                wheel.register(id: "clock", interval: 60) { clock.fires += 1 }
                clock.time = 1000
                NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
                let forward = (clock.fires, wheel.armedDeadline)
                clock.time = 500
                wheel.clockDidChange()
                return [forward.0, Int(forward.1 ?? -1), clock.fires, Int(wheel.armedDeadline ?? -1)]
            }
            t.expectEqual(result, [1, 1020, 2, 540])
        }
    },
]
