import Foundation

/// One timer for every interval provider on the bar.
///
/// This is the single most important piece of the efficiency budget. Upstream
/// gives each item its own `update_freq` and additionally runs a 1 Hz clock in
/// the bar manager, so a typical config wakes the CPU roughly 25 times a minute
/// at unpredictable moments. On Apple Silicon that defeats timer coalescing and
/// keeps the SoC out of its deep idle states.
///
/// Here every provider registers on one `DispatchSourceTimer` that:
///
/// - is a one-shot armed at the earliest due time and re-armed after each
///   fire, so the CPU wakes only at instants where some entry is actually due.
///   A shared repeating tick at the GCD of the intervals wakes far more often
///   than that: 7s and 60s share a 1s GCD, which is 3600 wakes an hour where
///   566 are needed
/// - aligns every entry to multiples of its interval since the epoch, so
///   entries whose boundaries coincide (5s and 60s at every minute) fire in
///   the same wake rather than in two
/// - aligns to the wall clock, so a clock showing HH:mm updates on the minute
///   rather than drifting across it
/// - carries leeway, letting the kernel slide the wakeup to coincide with work
///   that was going to happen anyway, but never more than a second
/// - suspends entirely when the screens sleep
@MainActor
public final class TimerWheel {

    private struct Entry {
        let id: String
        let interval: Double
        var nextDue: Double
        let fire: @MainActor () -> Void
    }

    /// Fraction of the interval allowed as slack, per Apple's energy guidance
    /// of at least 10% for timers that tolerate it.
    private nonisolated static let leewayFraction = 0.1
    /// Upper bound on slack. A minute-resolution clock may show the previous
    /// minute for at most this long; 20% of a 60s interval would have been
    /// 12s, which is visibly wrong. A second is below what anyone reading a
    /// status bar notices, and still leaves the kernel room to coalesce.
    private nonisolated static let maximumLeeway = 1.0
    /// Never fire an entry more often than this, whatever a config asks for.
    private nonisolated static let minimumInterval: Double = 1.0
    /// Due times within this of "now" count as due. Guards against a wakeup
    /// that lands a hair before the boundary by the `now()` clock.
    private nonisolated static let dueTolerance = 0.001

    private var entries: [Entry] = []
    // Touched from deinit, which is nonisolated; otherwise main-actor only.
    nonisolated(unsafe) private var timer: DispatchSourceTimer?
    private(set) public var isSuspended = false
    /// Wall time the timer is armed for, or `nil` when nothing is armed.
    private(set) public var armedDeadline: Double?
    /// Leeway, in seconds, of the armed timer.
    private(set) public var armedLeeway: Double = 0

    private let now: @MainActor () -> Double
    private var lastTick: Double?
    nonisolated(unsafe) private var clockObserver: NSObjectProtocol?

    public init(now: @escaping @MainActor () -> Double = { Date().timeIntervalSince1970 }) {
        self.now = now
        // A wall-clock timer armed before the clock is set back would wait out
        // the difference, freezing the bar for as long as the jump. Re-evaluate
        // whenever the system clock is changed.
        clockObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clockDidChange() }
        }
    }

    deinit {
        timer?.cancel()
        if let clockObserver { NotificationCenter.default.removeObserver(clockObserver) }
    }

    public var registeredCount: Int { entries.count }

    /// The shortest registered interval: the fastest cadence the wheel can
    /// wake at. Zero when nothing is registered.
    public var currentTickInterval: Double { entries.map(\.interval).min() ?? 0 }

    public func register(id: String, interval: Double, fire: @escaping @MainActor () -> Void) {
        let clamped = Self.normalized(interval)
        entries.removeAll { $0.id == id }
        entries.append(Entry(id: id, interval: clamped,
                             nextDue: Self.nextBoundary(after: now(), interval: clamped), fire: fire))
        arm()
    }

    public func unregister(id: String) {
        entries.removeAll { $0.id == id }
        arm()
    }

    public func removeAll() {
        entries.removeAll()
        arm()
    }

    // MARK: - Suspension

    /// Called on display or system sleep. Nothing polls while nothing is visible.
    public func suspend() {
        guard !isSuspended else { return }
        isSuspended = true
        arm()
    }

    /// Called on wake. Everything is due immediately, so the bar is correct
    /// the moment the screen lights up rather than up to one interval later.
    public func resume() {
        guard isSuspended else { return }
        isSuspended = false
        let current = now()
        for index in entries.indices { entries[index].nextDue = current }
        tick()
    }

    /// The system clock was set. Refresh everything and realign to the new
    /// time, in either direction.
    public func clockDidChange() {
        guard !isSuspended else { return }
        tick(force: true)
    }

    // MARK: - Timer

    /// Arms the one-shot for the earliest due entry, or disarms it.
    private func arm() {
        guard !isSuspended, let deadline = entries.map(\.nextDue).min() else {
            timer?.cancel()
            timer = nil
            armedDeadline = nil
            armedLeeway = 0
            return
        }

        // Slack follows the fastest entry firing at this deadline: a 5s poll
        // tolerates less absolute lateness than a 5 minute one.
        let firing = entries.filter { $0.nextDue <= deadline + Self.dueTolerance }.map(\.interval)
        let leeway = Self.leeway(for: firing.min() ?? Self.minimumInterval)

        let source: DispatchSourceTimer
        if let timer {
            source = timer
        } else {
            source = DispatchSource.makeTimerSource(queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.tick() }
            }
            source.resume()
            timer = source
        }
        // Rescheduling an existing source replaces its deadline; no cancel and
        // re-create per fire.
        source.schedule(
            wallDeadline: .now() + max(0, deadline - now()),
            repeating: .never,
            leeway: .milliseconds(Int((leeway * 1000).rounded()))
        )
        armedDeadline = deadline
        armedLeeway = leeway
    }

    /// Slack allowed for an entry of this interval.
    public nonisolated static func leeway(for interval: Double) -> Double {
        min(maximumLeeway, normalized(interval) * leewayFraction)
    }

    /// Greatest common divisor of the intervals, in whole seconds.
    ///
    /// The wheel no longer ticks at this; it is the alignment grain at which
    /// two entries can coincide, kept for diagnostics.
    public nonisolated static func tickInterval(for intervals: [Double]) -> Double {
        guard !intervals.isEmpty else { return minimumInterval }
        let seconds = intervals.map { Int(normalized($0)) }
        let divisor = seconds.reduce(seconds[0]) { gcd($0, $1) }
        return max(minimumInterval, Double(divisor))
    }

    private nonisolated static func normalized(_ interval: Double) -> Double {
        // Keep conversions to Int and Dispatch's nanoseconds representable,
        // including when a provider is constructed directly rather than from
        // a validated config.
        guard interval.isFinite else { return minimumInterval }
        return min(Double(Int32.max), max(minimumInterval, interval.rounded(.up)))
    }

    private nonisolated static func nextBoundary(after time: Double, interval: Double) -> Double {
        (floor(time / interval) + 1) * interval
    }

    private nonisolated static func gcd(_ a: Int, _ b: Int) -> Int {
        var a = abs(a), b = abs(b)
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }

    private func tick(force: Bool = false) {
        let current = now()
        let clockMovedBack = force || (lastTick.map { current < $0 } ?? false)
        lastTick = current
        var callbacks: [@MainActor () -> Void] = []
        for index in entries.indices where clockMovedBack || entries[index].nextDue <= current + Self.dueTolerance {
            // Advance past the boundary just served, not just past `current`:
            // a wakeup a hair early would otherwise land on the same boundary
            // again and fire twice. After a clock change, realign from now.
            let base = clockMovedBack ? current : max(current, entries[index].nextDue)
            entries[index].nextDue = Self.nextBoundary(after: base, interval: entries[index].interval)
            callbacks.append(entries[index].fire)
        }
        // Callbacks may register or remove entries; finish walking the array
        // before invoking any of them.
        for callback in callbacks { callback() }
        arm()
    }

    /// Drives one tick synchronously. Tests only.
    public func tickNow() {
        tick()
    }
}
