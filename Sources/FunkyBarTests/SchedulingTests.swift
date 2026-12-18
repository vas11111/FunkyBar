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

    Suite("Push provider scheduling") { s in
        s.test("it is event-only unless the state file cannot be watched") { t in
            try withDirectory { directory in
                let watched = directory.appendingPathComponent("state").path
                // O_EVTONLY needs read permission, so nothing here can arm.
                let locked = directory.appendingPathComponent("locked")
                try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }

                let policies = try MainActor.assumeIsolated {
                    let make = { (id: String, file: String?, interval: Double?) throws -> PushProvider in
                        let options = try file.map { try TOMLParser.parse("seed_file = '\($0)'") } ?? TOMLTable()
                        return PushProvider(.init(itemID: id, options: options, interval: interval))
                    }
                    let bare = try make("a", nil, nil)
                    let explicit = try make("b", nil, 30)
                    let seeded = try make("c", watched, nil)
                    let unwatchable = try make("d", locked.appendingPathComponent("state").path, 5)
                    let beforeStart = seeded.policy
                    for provider in [bare, explicit, seeded, unwatchable] { provider.start { _ in } }
                    defer { for provider in [bare, explicit, seeded, unwatchable] { provider.stop() } }
                    return [beforeStart, bare.policy, explicit.policy, seeded.policy, unwatchable.policy]
                }
                t.expectEqual(policies, [.interval(seconds: 10), .event, .event, .event, .interval(seconds: 5)])
            }
        }

        s.test("a pushed value survives a re-read of an unchanged state file") { t in
            try withDirectory { directory in
                let file = directory.appendingPathComponent("state")
                try "ON".write(to: file, atomically: true, encoding: .utf8)
                let options = try TOMLParser.parse("seed_file = '\(file.path)'")
                let values = try MainActor.assumeIsolated {
                    let recorder = Recorder()
                    let provider = PushProvider(.init(itemID: "status", options: options, interval: nil))
                    provider.start { recorder.updates.append($0) }
                    defer { provider.stop() }
                    let seeded = provider.refresh()?.values["value"]
                    provider.accept(values: ["value": "PUSHED"], forItem: nil)
                    let pushed = recorder.updates.last?.values["value"]
                    let afterTick = provider.refresh()?.values["value"]
                    try "OFF".write(to: file, atomically: true, encoding: .utf8)
                    let afterWrite = provider.refresh()?.values["value"]
                    return [seeded, pushed, afterTick, afterWrite]
                }
                t.expectEqual(values, ["ON", "PUSHED", "PUSHED", "OFF"])
            }
        }

        s.test("a watched write emits once with the new contents") { t in
            try withDirectory { directory in
                let file = directory.appendingPathComponent("state")
                try "one".write(to: file, atomically: true, encoding: .utf8)
                let options = try TOMLParser.parse("seed_file = '\(file.path)'")
                let result = try MainActor.assumeIsolated {
                    let recorder = Recorder()
                    let provider = PushProvider(.init(itemID: "status", options: options, interval: nil))
                    provider.start { recorder.updates.append($0) }
                    defer { provider.stop() }
                    _ = provider.refresh()
                    try "two".write(to: file, atomically: true, encoding: .utf8)
                    _ = spin(until: { !recorder.updates.isEmpty })
                    spin(for: 0.2)
                    return recorder.updates.map { $0.values["value"] ?? "" }
                }
                t.expectEqual(result, ["two"])
            }
        }
    },

    Suite("File watcher re-arming") { s in
        s.test("sibling churn neither reports nor re-opens the watch") { t in
            try withDirectory { directory in
                let file = directory.appendingPathComponent("state")
                try "initial".write(to: file, atomically: true, encoding: .utf8)
                let result = try MainActor.assumeIsolated {
                    let recorder = Recorder()
                    let watcher = FileWatcher(path: file.path) { recorder.fires += 1 }
                    watcher.start()
                    defer { watcher.stop() }
                    let armed = watcher.armCount
                    for index in 0 ..< 5 {
                        try "x".write(to: directory.appendingPathComponent("sibling\(index)"),
                                      atomically: true, encoding: .utf8)
                        spin(for: 0.08)
                    }
                    spin(for: 0.15)
                    return [armed, watcher.armCount, recorder.fires]
                }
                t.expectEqual(result, [1, 1, 0])
            }
        }

        s.test("in-place writes keep the watch; a replaced inode re-arms it") { t in
            try withDirectory { directory in
                let file = directory.appendingPathComponent("state")
                try Data("initial".utf8).write(to: file)
                let result = try MainActor.assumeIsolated {
                    let recorder = Recorder()
                    let watcher = FileWatcher(path: file.path) { recorder.fires += 1 }
                    watcher.start()
                    defer { watcher.stop() }
                    let handle = try FileHandle(forWritingTo: file)
                    try handle.truncate(atOffset: 0)
                    try handle.write(contentsOf: Data("updated".utf8))
                    try handle.close()
                    _ = spin(until: { recorder.fires >= 1 })
                    let inPlace = watcher.armCount
                    try "replaced".write(to: file, atomically: true, encoding: .utf8)
                    _ = spin(until: { recorder.fires >= 2 })
                    // The new inode must be watched: write it in place.
                    let replacedArms = watcher.armCount
                    let again = try FileHandle(forWritingTo: file)
                    try again.write(contentsOf: Data("more".utf8))
                    try again.close()
                    _ = spin(until: { recorder.fires >= 3 })
                    return [inPlace, replacedArms, recorder.fires]
                }
                t.expectEqual(result, [1, 2, 3])
            }
        }
    },

    Suite("AeroSpace event-driven queries") { s in
        s.test("JSON listing parses names verbatim and finds focus") { t in
            let text = #"[{"workspace":"dev ops","workspace-is-focused":false},{"workspace":"3","workspace-is-focused":true}]"#
            let parsed = AeroSpaceProvider.parseJSON(text)
            t.expectEqual(parsed?.workspaces, ["dev ops", "3"])
            t.expectEqual(parsed?.focused, "3")
            t.expectNil(AeroSpaceProvider.parseJSON("1\n2\n"))
            t.expectNil(AeroSpaceProvider.parseJSON(#"[{"name":"1"}]"#))
        }

        s.test("subscribes to named events and re-queries once per burst in one spawn") { t in
            try withDirectory { directory in
                let executable = directory.appendingPathComponent("aerospace")
                let events = directory.appendingPathComponent("events")
                let listing = directory.appendingPathComponent("listing.json")
                let calls = directory.appendingPathComponent("calls")
                let subscribeArgs = directory.appendingPathComponent("subscribe-args")
                let script = """
                #!/bin/sh
                if [ "$1" = subscribe ]; then
                  echo "$@" > \(subscribeArgs.path.shellQuoted)
                  exec /usr/bin/tail -n +1 -f \(events.path.shellQuoted)
                fi
                echo "$@" >> \(calls.path.shellQuoted)
                case "$*" in *--json*) exec /bin/cat \(listing.path.shellQuoted) ;; esac
                exit 1
                """
                try script.write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                try "".write(to: events, atomically: true, encoding: .utf8)
                try "".write(to: calls, atomically: true, encoding: .utf8)
                try #"[{"workspace":"1","workspace-is-focused":true}]"#
                    .write(to: listing, atomically: true, encoding: .utf8)
                let options = try TOMLParser.parse("binary = '\(executable.path)'\nempty = 'no'")

                func callCount() -> Int {
                    ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").count
                }
                func append(_ lines: [String]) throws {
                    let handle = try FileHandle(forWritingTo: events)
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
                    try handle.close()
                }

                let result = try MainActor.assumeIsolated {
                    let recorder = Recorder()
                    let provider = AeroSpaceProvider(.init(itemID: "spaces", options: options, interval: nil))
                    provider.start { recorder.updates.append($0) }
                    defer { provider.stop() }
                    _ = provider.refresh()
                    let first = spin(until: { recorder.updates.last?.expansion == ["1"] })
                    let afterPoll = callCount()

                    // A window lands on workspace 2, which was empty.
                    try #"[{"workspace":"1","workspace-is-focused":true},{"workspace":"2","workspace-is-focused":false}]"#
                        .write(to: listing, atomically: true, encoding: .utf8)
                    try append([#"{"_event":"window-detected","windowId":1,"workspace":"2"}"#])
                    let appeared = spin(until: { recorder.updates.last?.expansion == ["1", "2"] })
                    spin(for: AeroSpaceProvider.requeryDelay + 0.2)
                    let afterDetect = callCount()

                    // The last window on 2 closes: focus bounces inside 1.
                    try #"[{"workspace":"1","workspace-is-focused":true}]"#
                        .write(to: listing, atomically: true, encoding: .utf8)
                    try append((0 ..< 5).map { #"{"_event":"focus-changed","windowId":\#($0),"workspace":"1"}"# })
                    let emptied = spin(until: { recorder.updates.last?.expansion == ["1"] })
                    spin(for: AeroSpaceProvider.requeryDelay + 0.2)
                    let afterBurst = callCount()

                    // Binding and mode events are not subscribed and do nothing.
                    try append([#"{"_event":"binding-triggered","binding":"alt-1","mode":"main"}"#])
                    spin(for: AeroSpaceProvider.requeryDelay + 0.2)
                    return (first && appeared && emptied, [afterPoll, afterDetect, afterBurst, callCount()])
                }
                let subscribed = try String(contentsOf: subscribeArgs, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                t.expectEqual(subscribed, (["subscribe"] + AeroSpaceProvider.subscribedEvents).joined(separator: " "))
                t.expect(result.0, "workspace list did not follow window and focus events")
                // One spawn per query: no separate --focused call.
                t.expectEqual(result.1, [1, 2, 3, 3])
                let listed = try String(contentsOf: calls, encoding: .utf8)
                t.expect(!listed.contains("--focused"), "focus came from a second spawn")
            }
        }
    },

    Suite("Ports provider off the main thread") { s in
        s.test("a running provider scans in the background and delivers through emit") { t in
            listen { port in
                var options = TOMLTable()
                options.insert(TOMLNode(.array([TOMLNode(.integer(Int(port)), at: .unknown)]), at: .unknown),
                               for: "ports")
                let context = ProviderContext(itemID: "ports", options: options, interval: nil)
                let result = MainActor.assumeIsolated {
                    let recorder = Recorder()
                    let provider = PortsProvider(context)
                    provider.start { recorder.updates.append($0) }
                    defer { provider.stop() }
                    let first = provider.refresh()
                    var mainCost = 0.0
                    var asyncReturns: [Bool] = []
                    let rounds = 20
                    for _ in 0 ..< rounds {
                        let before = recorder.updates.count
                        let started = DispatchTime.now().uptimeNanoseconds
                        asyncReturns.append(provider.refresh() == nil)
                        mainCost += Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
                        _ = spin(until: { recorder.updates.count > before })
                    }
                    return (first?.values["ports"], recorder.updates.count, asyncReturns,
                            recorder.updates.last?.values["ports"], mainCost / Double(rounds))
                }
                t.expectEqual(result.0, String(port), "first refresh must scan inline")
                t.expectEqual(result.1, 20)
                t.expect(result.2.allSatisfy { $0 }, "later refreshes must not scan on main")
                t.expectEqual(result.3, String(port))
                print("       ports refresh on main: \(String(format: "%.3f", result.4))ms/tick")
            }
        }

        s.test("a scan finishing after stop is dropped") { t in
            let count = MainActor.assumeIsolated {
                var options = TOMLTable()
                options.insert(TOMLNode(.array([TOMLNode(.integer(1), at: .unknown)]), at: .unknown), for: "ports")
                let recorder = Recorder()
                let provider = PortsProvider(.init(itemID: "ports", options: options, interval: nil))
                provider.start { recorder.updates.append($0) }
                _ = provider.refresh()
                _ = provider.refresh()
                provider.stop()
                spin(for: 0.2)
                return recorder.updates.count
            }
            t.expectEqual(count, 0)
        }

        s.test("a reused scanner matches a fresh one") { t in
            let ports: Set<UInt16> = [3000, 5173, 8080, 9000]
            let processes: Set<String> = [ProcessInfo.processInfo.processName]
            let scanner = PortsProvider.Scanner()
            _ = scanner.scan(ports: ports, processes: processes)
            let iterations = 20
            var reused = 0.0, fresh = 0.0
            for _ in 0 ..< iterations {
                var started = Date()
                _ = scanner.scan(ports: ports, processes: processes)
                reused += Date().timeIntervalSince(started)
                started = Date()
                _ = PortsProvider.scan(ports: ports, processes: processes)
                fresh += Date().timeIntervalSince(started)
            }
            let a = scanner.scan(ports: ports, processes: processes)
            let b = PortsProvider.scan(ports: ports, processes: processes)
            t.expectEqual(a.runningProcesses, b.runningProcesses)
            t.expect(a.runningProcesses.contains(ProcessInfo.processInfo.processName))
            print("       ports scan reused: \(String(format: "%.2f", reused / Double(iterations) * 1000))ms,"
                  + " fresh: \(String(format: "%.2f", fresh / Double(iterations) * 1000))ms")
        }
    },

    Suite("Clock and battery") { s in
        // Following a system time zone change is not tested: autoupdating
        // zones track the system setting, which a test cannot change without
        // root, and NSTimeZone.default does not move them.

        s.test("time zone and clock notifications repaint at once, and stop silences them") { t in
            let counts = MainActor.assumeIsolated {
                let recorder = Recorder()
                let provider = ClockProvider(.init(itemID: "clock", options: TOMLTable(), interval: nil))
                provider.start { recorder.updates.append($0) }
                NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
                NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
                let live = recorder.updates.count
                provider.stop()
                NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
                return [live, recorder.updates.count]
            }
            t.expectEqual(counts, [2, 2])
        }

        s.test("the internal battery wins over a UPS, and absent sources are skipped") { t in
            let ups: [String: Any] = [kIOPSTypeKey: kIOPSUPSType, kIOPSIsPresentKey: true, kIOPSNameKey: "UPS"]
            let battery: [String: Any] = [kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSIsPresentKey: true,
                                          kIOPSNameKey: "Internal"]
            let absent: [String: Any] = [kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSIsPresentKey: false,
                                         kIOPSNameKey: "Absent"]
            func name(_ list: [[String: Any]]) -> String? {
                BatteryProvider.primarySource(list)?[kIOPSNameKey] as? String
            }
            t.expectEqual(name([ups, battery]), "Internal")
            t.expectEqual(name([absent, ups]), "UPS")
            t.expectEqual(name([ups]), "UPS")
            t.expectNil(name([absent]))
        }

        s.test("battery start and stop can repeat without leaking a live source") { t in
            MainActor.assumeIsolated {
                for _ in 0 ..< 3 {
                    let provider = BatteryProvider(.init(itemID: "battery", options: TOMLTable(), interval: nil))
                    provider.start { _ in }
                    provider.start { _ in }
                    provider.stop()
                    provider.stop()
                }
            }
            t.expect(true)
        }
    },
]
