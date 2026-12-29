import Foundation

/// One player owns its history. A signed URL can change without changing CDN.
struct LiveLinePolicy {
    static let cooldown: TimeInterval = 30
    static let sampleTimeout: TimeInterval = 3.5
    static let confirmationTimeout: TimeInterval = 7
    private static let historyWindow: TimeInterval = 90
    private var unavailableUntil: [String: TimeInterval] = [:]
    private var failures: [String: Int] = [:]
    private var lastChange: TimeInterval
    private var lastCheck: TimeInterval?
    private var retryAdmissionAt: TimeInterval = 0
    private var measuredAt: TimeInterval?
    private var lastUnderrun: TimeInterval?
    private var lastGap: TimeInterval?
    private var previousGap: TimeInterval?
    private var recentScores: [String: Double] = [:]
    private var deliveryAnchor: (time: TimeInterval, videoMS: UInt32)?
    private var slowUntil: TimeInterval = 0

    init(now: TimeInterval) { lastChange = now }

    mutating func underrun(at now: TimeInterval) {
        if now > lastChange { lastUnderrun = now }
    }

    mutating func observeSilence(since receipt: TimeInterval, now: TimeInterval) {
        guard now - receipt >= 0.6, receipt != lastGap else { return }
        previousGap = lastGap
        lastGap = receipt
    }

    /// Passive admission check. Even a large reserve may be draining steadily
    /// when the network can no longer sustain the current bitrate.
    @discardableResult
    mutating func observeDelivery(videoMS: UInt32, now: TimeInterval) -> Bool {
        if let anchor = deliveryAnchor {
            let elapsed = now - anchor.time
            guard elapsed >= 10 else { return false }
            let delivered = (Double(videoMS) - Double(anchor.videoMS)) / 1000
            if elapsed - delivered > 0.8 { slowUntil = now + Self.pressureCooldown }
        }
        deliveryAnchor = (now, videoMS)
        return now < slowUntil
    }

    static let pressureCooldown: TimeInterval = 12

    /// Rate-limit the entire round, including failed or abandoned attempts.
    mutating func checkDue(now: TimeInterval, expensive: Bool) -> Bool {
        guard now >= retryAdmissionAt, now >= slowUntil else { return false }
        let uneven = previousGap.map { now - $0 < Self.historyWindow } ?? false
        let interval: TimeInterval = expensive ? 120 : (uneven || lastCheck == nil ? Self.cooldown : 90)
        guard now - (lastCheck ?? lastChange) >= interval,
              lastUnderrun.map({ now - $0 >= Self.cooldown }) ?? true else { return false }
        lastCheck = now
        return true
    }

    /// Low reserve or a busy shared slot leaves the round pending. Retry the local admission
    /// check after a short pause, without signing or opening a connection.
    mutating func deferred(at now: TimeInterval) {
        lastCheck = nil
        retryAdmissionAt = now + 3
    }

    func probeTargets(in lines: LiveLineSelection, now: TimeInterval) -> [String] {
        lines.ids.filter { $0 != lines.current && now >= unavailableUntil[$0, default: 0] }
    }

    /// A dead stream cannot wait for a new assessment. Reuse recent results
    /// while respecting failure backoff, even if every CDN has failed recently.
    func recoveryTarget(in lines: LiveLineSelection, now: TimeInterval) -> String? {
        let fresh = measuredAt.map { now - $0 < Self.historyWindow } ?? false
        return lines.ids.filter { $0 != lines.current }.min {
            let a = max(now, unavailableUntil[$0, default: 0])
            let b = max(now, unavailableUntil[$1, default: 0])
            if a != b { return a < b }
            return fresh && recentScores[$0, default: 0] > recentScores[$1, default: 0]
        }
    }

    mutating func assessed(_ scores: [String: Double], now: TimeInterval) {
        recentScores = scores
        measuredAt = now
    }

    mutating func failed(_ id: String, now: TimeInterval) {
        let count = min(4, failures[id, default: 0] + 1)
        failures[id] = count
        unavailableUntil[id] = now + Self.cooldown * Double(1 << (count - 1))
    }

    mutating func switched(from previous: String, now: TimeInterval, recovering: Bool) {
        if recovering {
            if now - lastChange >= Self.historyWindow { failures[previous] = nil }
            failed(previous, now: now)
        }
        lastChange = now
        lastCheck = nil
        lastUnderrun = nil
        previousGap = nil
        lastGap = nil
        deliveryAnchor = nil
        slowUntil = 0
    }
}

/// Compare ingress over the same wall-clock interval. Buffer depth would favor
/// every idle probe because the renderer drains only the playing connection.
struct LiveLineWindow {
    static let duration: TimeInterval = 1.8
    private let start: TimeInterval
    private let first: UInt32
    private var latest: UInt32
    private var lastProgress: TimeInterval
    private var longestGap: TimeInterval = 0
    private var discontinuity = false

    init(now: TimeInterval, videoMS: UInt32) {
        start = now
        lastProgress = now
        first = videoMS
        latest = videoMS
    }

    mutating func observe(now: TimeInterval, videoMS: UInt32) {
        longestGap = max(longestGap, now - lastProgress)
        if videoMS < latest || Double(videoMS - latest) > 1500 { discontinuity = true }
        if videoMS > latest { lastProgress = now }
        latest = videoMS
    }

    /// Excess speed from a cached burst earns no credit. Discount pauses beyond
    /// the normal packet cadence, and reject clock resets and incomplete samples.
    func score(at now: TimeInterval) -> Double? {
        let elapsed = now - start
        guard !discontinuity, elapsed >= Self.duration, latest >= first else { return nil }
        let rate = min(1, Double(latest - first) / (1000 * elapsed))
        let gap = max(longestGap, now - lastProgress)
        return max(0, rate - max(0, gap - 0.25) * 0.6)
    }
}

struct LiveLineRanking {
    private(set) var scores: [String: Double] = [:]
    private var currentBest = 0.0

    mutating func record(_ id: String, candidate: Double, playing: Double) {
        scores[id] = candidate
        // Use the strongest baseline seen in the round so a single trough in
        // the active stream cannot make an otherwise equal CDN win.
        currentBest = max(currentBest, playing)
    }

    static func better(_ candidate: Double, than playing: Double) -> Bool {
        candidate >= 0.90 && candidate - playing >= 0.12
    }

    var winner: String? {
        guard let top = scores.max(by: { $0.value < $1.value }),
              Self.better(top.value, than: currentBest) else { return nil }
        return top.key
    }
}

/// All players share one optional connection. A short-lived pressure signal
/// protects other rooms even when the owner of the probe has a full buffer.
final class LiveLineProbeBudget: @unchecked Sendable {
    static let shared = LiveLineProbeBudget()
    private let lock = NSLock()
    private var busy = false

    private var blockedUntil: TimeInterval = 0

    func reportPressure(at now: TimeInterval) {
        lock.withLock { blockedUntil = max(blockedUntil, now + LiveLinePolicy.pressureCooldown) }
    }

    func underPressure(at now: TimeInterval) -> Bool {
        lock.withLock { now < blockedUntil }
    }

    func acquire(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            guard !busy, now >= blockedUntil else { return false }
            busy = true
            return true
        }
    }
    func release() { lock.withLock { busy = false } }
}

struct LiveProbeReserve {
    static let minimumStart = 2.0
    let initial: Double

    func canContinue(seconds: Double) -> Bool {
        seconds >= 1.5 && initial - seconds < 0.75
    }
}
