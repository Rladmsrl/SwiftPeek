import Foundation
import SimpleLiveKit
import CoreMedia

final class FixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let status = request.url?.path == "/403" ? 403 : 200
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                                                            httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        if status == 403 { client?.urlProtocolDidFinishLoading(self) }
        // /waiting intentionally provides no bytes: cancellation must close it.
    }
    override func stopLoading() {}
}

@main
struct BufferedPlaybackCheck {
    static func tag(_ ms: UInt32, key: Bool = false, header: Bool = false, bytes: Int = 5) -> FLVTag {
        var data = Data([key || header ? 0x17 : 0x27, header ? 0 : 1, 0, 0, 0])
        if bytes > data.count { data.append(Data(repeating: 0, count: bytes - data.count)) }
        return FLVTag(type: .video, timestamp: ms, payload: data)
    }
    static func config() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        return config
    }
    static func waitFor(_ condition: () async -> Bool) async throws {
        for _ in 0..<2000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        fatalError("Offline fixture timed out")
    }
    static func checkSmartLines() {
        let ids = ["a", "b", "c"]
        let a = LiveLineSelection(ids: ids, current: "a")
        let b = LiveLineSelection(ids: ids, current: "b")
        let c = LiveLineSelection(ids: ids, current: "c")
        var lines = LiveLinePolicy(now: 0)
        precondition(lines.probeTargets(in: a, now: 30) == ["b", "c"])
        precondition(lines.probeTargets(in: b, now: 30) == ["a", "c"])
        precondition(lines.probeTargets(in: c, now: 30) == ["a", "b"])
        precondition(lines.recoveryTarget(in: a, now: 30) == "b")
        lines.failed("b", now: 31)
        precondition(lines.recoveryTarget(in: a, now: 32) == "c")
        lines.switched(from: "a", now: 34, recovering: true)
        precondition(lines.probeTargets(in: c, now: 35).isEmpty)
        precondition(!lines.checkDue(now: 63, expensive: false))
        precondition(lines.checkDue(now: 64, expensive: false))
        precondition(lines.probeTargets(in: c, now: 64) == ["a", "b"])
        lines.assessed(["a": 0.8, "b": 0.97], now: 65)
        precondition(lines.recoveryTarget(in: c, now: 68) == "b")
        precondition(lines.recoveryTarget(in: c, now: 160) == "a")
        lines.failed("a", now: 66)
        precondition(lines.probeTargets(in: c, now: 94) == ["b"])
        precondition(lines.probeTargets(in: b, now: 126) == ["a", "c"])
        precondition(!lines.checkDue(now: 94, expensive: false))
        lines.observeSilence(since: 90, now: 91)
        lines.observeSilence(since: 90, now: 92)
        precondition(!lines.checkDue(now: 95, expensive: false))
        lines.observeSilence(since: 96, now: 97)
        precondition(lines.checkDue(now: 98, expensive: false))
        lines.switched(from: "b", now: 130, recovering: false)
        precondition(!lines.checkDue(now: 249, expensive: true))
        precondition(lines.checkDue(now: 250, expensive: true))
        lines.underrun(at: 340)
        precondition(!lines.checkDue(now: 341, expensive: false))
        precondition(lines.checkDue(now: 370, expensive: false))
        var weak = LiveLinePolicy(now: 0)
        weak.observeDelivery(videoMS: 1000, now: 20)
        weak.observeDelivery(videoMS: 9700, now: 30)
        precondition(!weak.checkDue(now: 31, expensive: false))
        weak.observeDelivery(videoMS: 19700, now: 40)
        precondition(weak.checkDue(now: 42, expensive: false))
        weak.deferred(at: 42)
        precondition(!weak.checkDue(now: 43, expensive: false))
        precondition(weak.checkDue(now: 45, expensive: false))
        print("PASS: assess every available CDN, use fresh recovery scores, back off on metered and struggling streams")

        var ranking = LiveLineRanking()
        ranking.record("a", candidate: 1, playing: 1)
        precondition(ranking.winner == nil, "Equal preferred CDN displaced smooth playback")
        ranking = LiveLineRanking()
        ranking.record("a", candidate: 0.96, playing: 0.9)
        precondition(ranking.winner == nil, "Marginal gain triggered a switch")
        ranking = LiveLineRanking()
        ranking.record("a", candidate: 0.91, playing: 0.65)
        ranking.record("c", candidate: 0.99, playing: 0.7)
        precondition(ranking.winner == "c", "First playable CDN beat a stronger third CDN")
        ranking.record("d", candidate: 0.94, playing: 0.97)
        precondition(ranking.winner == nil, "One transient dip caused a switch")
        precondition(!LiveLineRanking.better(0.7, than: 0.4))
        print("PASS: no preferred-line bias and no switch on ties, small gains or short-lived dips")

        var smooth = LiveLineWindow(now: 0, videoMS: 90000)
        var choppy = LiveLineWindow(now: 0, videoMS: 10000)
        var slow = LiveLineWindow(now: 0, videoMS: 20000)
        for tick in 1...20 {
            let time = Double(tick) / 10
            smooth.observe(now: time, videoMS: UInt32(90000 + 100 * tick))
            choppy.observe(now: time, videoMS: UInt32(10000 + 1000 * (tick / 10)))
            slow.observe(now: time, videoMS: UInt32(20000 + 65 * tick))
        }
        precondition(smooth.score(at: 2) == 1)
        precondition(LiveLineRanking.better(smooth.score(at: 2)!, than: choppy.score(at: 2)!))
        precondition(LiveLineRanking.better(smooth.score(at: 2)!, than: slow.score(at: 2)!))
        smooth.observe(now: 2.1, videoMS: 0)
        precondition(smooth.score(at: 2.1) == nil)
        print("PASS: compare sustained live video delivery and gaps independently of timestamp bases or playback drain")

        let budget = LiveLineProbeBudget()
        precondition(budget.acquire() && !budget.acquire())
        budget.release()
        precondition(budget.acquire())
        budget.release()
        var waiting = LiveLinePolicy(now: 0)
        waiting.assessed(["b": 0.5, "c": 0.99], now: 10)
        precondition(waiting.checkDue(now: 30, expensive: false))
        waiting.deferred(at: 30)
        precondition(waiting.recoveryTarget(in: a, now: 31) == "c")
        precondition(!waiting.checkDue(now: 32, expensive: false) && waiting.checkDue(now: 33, expensive: false))
        budget.reportPressure(at: 33)
        precondition(!budget.acquire(now: 44) && budget.acquire(now: 45))
        budget.reportPressure(at: 46)
        precondition(budget.underPressure(at: 47))
        budget.release()
        print("PASS: deferred probes preserve last ranking and another room's pressure blocks optional work")
        let reserve = LiveProbeReserve(initial: 3)
        precondition(reserve.canContinue(seconds: 2.6) && !reserve.canContinue(seconds: 2.2))
        precondition(!LiveProbeReserve(initial: 2).canContinue(seconds: 1.49))
        print("PASS: one probe for all rooms, stop on a shrinking or depleted reserve")
    }

    static func main() async throws {
        checkSmartLines()
        let buffer = LiveTagBuffer()
        try await buffer.append(tag(0)) // no keyframe or sequence header
        let empty = await buffer.snapshot()
        precondition(empty.count == 0 && !empty.ready)
        try await buffer.append(tag(0, header: true))
        try await buffer.append(tag(0, key: true))
        for i in 1...3 { try await buffer.append(tag(UInt32(i * 1000))) }
        let short = await buffer.snapshot()
        precondition(!short.ready)
        try await buffer.append(tag(4000))
        let ready = await buffer.snapshot()
        precondition(ready.ready && ready.seconds == 4)
        await buffer.finish(LiveHTTPError(status: 403))
        var delivered = 0
        while await buffer.pop() != nil { delivered += 1 }
        let drained = await buffer.snapshot()
        precondition(drained.seconds == 0 && drained.receivedVideoMS == 4000, "Consumption erased ingress progress")
        precondition(delivered == 6, "A 403/EOF discarded playable buffered media")
        print("PASS: start at a keyframe with 4 seconds; EOF preserves all buffered tags")

        let bounded = LiveTagBuffer()
        try await bounded.append(tag(0, header: true))
        try await bounded.append(tag(0, key: true))
        for i in 1...8 { try await bounded.append(tag(UInt32(i * 1000))) }
        let producer = Task { try await bounded.append(tag(9000)) }
        try await Task.sleep(for: .milliseconds(50))
        let full = await bounded.snapshot()
        precondition(full.seconds == 8 && full.bytes <= LiveTagBuffer.maximumBytes)
        producer.cancel()
        do { try await producer.value; fatalError("Cancelled buffer append completed") }
        catch is CancellationError {}
        print("PASS: buffer duration is bounded and a blocked producer is cancellable")

        let highBitrate = LiveTagBuffer()
        try await highBitrate.append(tag(0, header: true))
        try await highBitrate.append(tag(0, key: true, bytes: 9 * 1024 * 1024))
        let limited = Task { try await highBitrate.append(tag(1000, bytes: 9 * 1024 * 1024)) }
        try await waitFor { await highBitrate.snapshot().ready }
        let limitedSnapshot = await highBitrate.snapshot()
        precondition(limitedSnapshot.bytes <= LiveTagBuffer.maximumBytes && limitedSnapshot.seconds < 4)
        limited.cancel()
        _ = try? await limited.value
        print("PASS: memory cap starts with less buffer instead of deadlocking on 4-second target")

        let expired = BufferedLiveSource(request: URLRequest(url: URL(string: "https://fixture.invalid/403")!),
                                         diagnosticID: "fixture", configuration: config())
        try await waitFor { await expired.buffer.snapshot().ended }
        let denied = await expired.buffer.snapshot()
        precondition((denied.error as? LiveHTTPError)?.requiresFreshURL == true)
        expired.cancel()
        let waiting = BufferedLiveSource(request: URLRequest(url: URL(string: "https://fixture.invalid/waiting")!),
                                         diagnosticID: "fixture", configuration: config())
        let mailbox = LiveReplacementMailbox()
        await mailbox.close()
        let selection = PreparedPlaybackStream(stream: LivePlayURL(urls: ["https://fixture.invalid/waiting"]), lineIndex: 0, qualityName: "fixture")
        await mailbox.put(.ready(ReadyLiveReplacement(source: waiting, selection: selection)))
        try await waitFor { await waiting.buffer.snapshot().ended }
        let late = await mailbox.take()
        precondition(late == nil)
        print("PASS: real HTTP callback classifies 403; cancelled handoff closes late replacement socket")
        let registry = BufferedSourceRegistry()
        let switching = LiveReplacementMailbox(sources: registry)
        let stale = BufferedLiveSource(request: URLRequest(url: URL(string: selection.url)!),
                                       diagnosticID: "stale", configuration: config())
        registry.insert(stale)
        await switching.put(.ready(ReadyLiveReplacement(source: stale, selection: selection)), token: 1)
        await switching.invalidate(nextToken: 2)
        try await waitFor { await stale.buffer.snapshot().ended }
        await switching.put(.failed("recovery"), token: 2)
        await switching.put(.failed("stale probe"), token: 1)
        guard case .failed("recovery") = await switching.take() else { fatalError("Probe overwrote emergency recovery") }
        print("PASS: invalidating a probe closes its socket and rejects late results during recovery")
        let active = BufferedLiveSource(request: URLRequest(url: URL(string: "https://fixture.invalid/waiting")!),
                                        diagnosticID: "active", configuration: config())
        registry.insert(active)
        registry.cancelAll()
        let lateSource = BufferedLiveSource(request: URLRequest(url: URL(string: "https://fixture.invalid/waiting")!),
                                            diagnosticID: "late", configuration: config())
        registry.insert(lateSource)
        try await waitFor { await active.buffer.snapshot().ended }
        try await waitFor { await lateSource.buffer.snapshot().ended }
        print("PASS: stop cancels both registered sockets and sources arriving after cancellation")

        var policy = LiveHandoffPolicy()
        precondition(!policy.begin(now: 239, sourceAge: 239, ended: false, stalled: false))
        precondition(policy.begin(now: 240, sourceAge: 240, ended: false, stalled: false))
        policy.failed(at: 240)
        precondition(!policy.begin(now: 240.5, sourceAge: 240.5, ended: true, stalled: false))
        precondition(policy.begin(now: 241, sourceAge: 241, ended: true, stalled: false))
        policy.failed(at: 241)
        precondition(!policy.begin(now: 242.5, sourceAge: 242.5, ended: true, stalled: false), "Backoff did not grow")
        precondition(policy.begin(now: 243, sourceAge: 243, ended: true, stalled: false))
        policy.failed(at: 243)
        precondition(!policy.exhausted(at: 243), "Three quick failures ended playback")
        // A brief API outage at the 240-second renewal must not disable renewal before the CDN cutoff.
        precondition(policy.begin(now: 248, sourceAge: 248, ended: false, stalled: false), "Renewal stopped after three failures")
        for t in stride(from: 249.0, through: 400, by: 1) { policy.failed(at: t) }
        precondition(!policy.begin(now: 401, sourceAge: 401, ended: true, stalled: false))
        precondition(policy.begin(now: 400 + LiveHandoffPolicy.maximumBackoff, sourceAge: 415, ended: true, stalled: false),
                     "Backoff exceeded its cap")
        precondition(policy.exhausted(at: 400), "Persistent failures never became final")
        policy.committed()
        precondition(!policy.exhausted(at: 401) && policy.attempts == 0, "A successful preparation kept the failure budget")
        precondition(policy.begin(now: 401, sourceAge: 401, ended: true, stalled: false))
        var immediate = LiveHandoffPolicy()
        precondition(immediate.begin(now: 1, sourceAge: 1, ended: true, stalled: false))
        print("PASS: proactive 240-second refresh, immediate EOF/403 recovery, capped backoff without a permanent cutoff")
        for seconds in [1.0, 240.0, 300.0, 3600.0] {
            let end = CMTime(seconds: seconds + 0.8, preferredTimescale: 1000)
            let clock = CMTime(seconds: seconds, preferredTimescale: 1000)
            let offset = LiveHandoffTimeline.continuationOffset(end: end, clock: clock)
            precondition(offset >= end && offset > clock)
            let starved = LiveHandoffTimeline.continuationOffset(end: clock, clock: end)
            precondition(starved > end)
        }
        print("PASS: replacement timestamps follow old queued media without resetting the clock")

        func cut(_ last: UInt32?, base: UInt32? = 3_600_000, start: UInt32?, end: UInt32?) -> UInt32? {
            LiveHandoffTimeline.spliceCut(lastVideo: last, previousBase: base, replacementStart: start, replacementEnd: end)
        }
        precondition(cut(3_660_000, start: 3_657_500, end: 3_662_000) == 3_660_000)
        precondition(cut(3_660_000, start: 3_660_200, end: 3_662_000) == 3_660_000)
        precondition(cut(3_660_000, start: 3_661_000, end: 3_665_000) == nil, "A gap was spliced into a freeze")
        precondition(cut(3_660_000, start: 0, end: 4_000) == nil)
        precondition(cut(3_660_000, start: 3_657_500, end: 3_660_200) == nil, "Splice would wait for the live edge")
        precondition(cut(5_000, base: 0, start: 0, end: 8_000) == nil, "Rebased timestamps were treated as one timeline")
        precondition(cut(nil, start: 0, end: 1) == nil)
        let keyed = LiveTagBuffer()
        try await keyed.append(tag(57_500, header: true))
        try await keyed.append(tag(57_500, key: true))
        try await keyed.append(tag(58_000))
        let keyedSnapshot = await keyed.snapshot()
        precondition(keyedSnapshot.firstTimestamp == 57_500 && keyedSnapshot.lastTimestamp == 58_000)
        print("PASS: same-origin overlap splices on the old timeline; distant timestamps fall back to appending")

        var renewal = LiveHandoffPolicy()
        precondition(!renewal.begin(now: 250, sourceAge: 250, ended: false, stalled: false, healthy: false))
        precondition(renewal.begin(now: 276, sourceAge: 276, ended: false, stalled: false, healthy: false))
        var offline = LiveHandoffPolicy()
        for _ in 0..<10 {
            precondition(offline.begin(now: 1, sourceAge: 1, ended: true, stalled: false))
            offline.forgive()
        }
        precondition(!offline.exhausted(at: 1000) && offline.attempts == 0, "Offline failures consumed the budget")
        for t in 0..<LiveHandoffPolicy.maximumAttempts { offline.failed(at: TimeInterval(t)) }
        precondition(offline.exhausted(at: 100))
        offline.networkChanged()
        precondition(!offline.exhausted(at: 100))
        precondition(offline.begin(now: 100, sourceAge: 1, ended: true, stalled: false))
        for _ in 0..<100 {
            let age = LiveHandoffPolicy.jitteredRenewalAge()
            precondition(abs(age - LiveHandoffPolicy.renewalAge) <= LiveHandoffPolicy.renewalJitter && age < LiveHandoffPolicy.latestRenewalAge)
        }
        print("PASS: low buffer postpones renewal until the deadline; offline failures keep the budget; renewals are staggered")

        precondition(!LiveJitterPolicy.shouldStart(seconds: 1.5, ready: false, count: 10, ended: false, waited: 1))
        precondition(LiveJitterPolicy.shouldStart(seconds: 2, ready: false, count: 10, ended: false, waited: 3))
        precondition(!LiveJitterPolicy.shouldStart(seconds: 0.5, ready: false, count: 10, ended: false, waited: 5))
        precondition(LiveJitterPolicy.shouldStart(seconds: 1, ready: false, count: 10, ended: false, waited: 6))
        precondition(LiveJitterPolicy.shouldStart(seconds: 0, ready: false, count: 1, ended: false, waited: 10))
        precondition(!LiveJitterPolicy.shouldStart(seconds: 0, ready: false, count: 0, ended: true, waited: 30))
        precondition(LiveJitterPolicy.shouldStart(seconds: 4, ready: true, count: 10, ended: false, waited: 0))
        print("PASS: first frame waits for 4 seconds on a fast network but no longer than 3-10 seconds on a slow one")

        var jitter = LiveJitterPolicy()
        precondition(jitter.stalled(at: 0) == 2 && jitter.stalled(at: 5) == 3 && jitter.stalled(at: 10) == 4.5)
        precondition(jitter.stalled(at: 15) == 6 && jitter.stalled(at: 20) == 6)
        precondition(LiveJitterPolicy.resumeLevels.max()! < LiveTagBuffer.maximumSeconds)
        precondition(jitter.stalled(at: 20 + 2 * LiveJitterPolicy.decayInterval) == 3, "Stable playback did not shrink the reserve")
        precondition(!LiveJitterPolicy.shouldResume(seconds: 0.2, target: 2, capacityLimited: false, count: 3, ended: false, waited: 1),
                     "Resumed with no reserve after a stall")
        precondition(LiveJitterPolicy.shouldResume(seconds: 2, target: 2, capacityLimited: false, count: 30, ended: false, waited: 1))
        precondition(LiveJitterPolicy.shouldResume(seconds: 0.2, target: 2, capacityLimited: false, count: 3, ended: true, waited: 1))
        precondition(LiveJitterPolicy.shouldResume(seconds: 0.5, target: 4.5, capacityLimited: false, count: 3, ended: false, waited: 10))
        precondition(!LiveJitterPolicy.shouldResume(seconds: 0, target: 2, capacityLimited: false, count: 0, ended: true, waited: 30))
        precondition(!LiveJitterPolicy.shouldResume(seconds: 4.2, target: 6, capacityLimited: false, count: 300, ended: false, waited: 2),
                     "The 6-second refill level resumed at the 4-second startup target")
        precondition(LiveJitterPolicy.shouldResume(seconds: 3, target: 6, capacityLimited: true, count: 300, ended: false, waited: 2))
        precondition(LiveJitterPolicy.refillStart(afterHandoff: 0, now: 30) == 30 - LiveJitterPolicy.rebufferTimeout + LiveJitterPolicy.handoffRefillGrace)
        precondition(LiveJitterPolicy.refillStart(afterHandoff: 29, now: 30) == 29)
        var underruns = LiveJitterPolicy()
        precondition(!underruns.recordUnderrun(at: 0) && !underruns.recordUnderrun(at: 100) && !underruns.recordUnderrun(at: 150))
        precondition(underruns.recordUnderrun(at: 170), "Three stalls within the window did not ask for a lower quality")
        precondition(!underruns.recordUnderrun(at: 171))
        print("PASS: stalls refill a growing reserve before resuming, decay when stable, and repeated ones ask to downgrade")

        // A refill that runs to its timeout on a slow network keeps tags back on purpose.
        let heldThroughRefill = LiveJitterPolicy.rebufferTimeout + 2.5
        precondition(heldThroughRefill > LiveJitterPolicy.deliveryStallTimeout)
        precondition(!LiveJitterPolicy.deliveryStalled(sinceDelivery: heldThroughRefill, holding: true, buffered: 40),
                     "A refill holding buffered media was treated as a dead stream")
        precondition(!LiveJitterPolicy.deliveryStalled(sinceDelivery: 11, holding: true, buffered: 40))
        precondition(LiveJitterPolicy.deliveryStalled(sinceDelivery: 13, holding: true, buffered: 0),
                     "A starving refill with nothing buffered never counted as stalled")
        precondition(LiveJitterPolicy.deliveryStalled(sinceDelivery: 13, holding: false, buffered: 40))
        precondition(!LiveJitterPolicy.deliveryStalled(sinceDelivery: 11, holding: false, buffered: 0))
        precondition(LiveJitterPolicy.receiveStallTimeout >= 8, "Short radio gaps open a second connection again")
        precondition(LiveJitterPolicy.receiveStallTimeout < LiveJitterPolicy.deliveryStallTimeout)
        print("PASS: a refill holding media is not a stall; only a starving or blocked consumer is; short socket gaps are ridden out")

        var path = NetworkPathState()
        precondition(!path.update(satisfied: true, interfaces: ["en0"]), "Initial path counted as a change")
        precondition(!path.update(satisfied: true, interfaces: ["en0"], expensive: true, constrained: true))
        precondition(path.snapshot.expensive && path.snapshot.constrained && path.snapshot.generation == 0)
        precondition(!path.update(satisfied: true, interfaces: ["en0"]))
        precondition(path.update(satisfied: false, interfaces: []) && !path.snapshot.satisfied)
        precondition(path.update(satisfied: true, interfaces: ["en0"]) && path.snapshot.generation == 2)
        precondition(path.update(satisfied: true, interfaces: ["pdp_ip0"]) && path.snapshot.generation == 3)
        precondition(path.update(satisfied: false, interfaces: []) && !path.update(satisfied: false, interfaces: []))
        print("PASS: path generation advances on loss, recovery and interface change only")

        func audio(_ ms: UInt32) -> FLVTag { FLVTag(type: .audio, timestamp: ms, payload: Data([0xAF, 1, 0x21, 0x10])) }
        let interleaved = LiveTagBuffer()
        try await interleaved.append(tag(1000, header: true))
        try await interleaved.append(tag(1000, key: true))
        try await interleaved.append(audio(990))
        let inverted = await interleaved.snapshot()
        precondition(inverted.seconds >= 0 && inverted.seconds < 1 && !inverted.ready,
                     "An audio/video timestamp inversion wrapped the buffer length")
        try await interleaved.append(tag(1040))
        try await interleaved.append(audio(1013))
        let advanced = await interleaved.snapshot()
        precondition(advanced.seconds == 0.04)
        print("PASS: interleaved audio/video timestamp inversions never wrap the buffered duration")

        let draining = LiveTagBuffer()
        try await draining.append(tag(0, header: true))
        try await draining.append(tag(0, key: true))
        for i in 1...8 { try await draining.append(tag(UInt32(i * 1000))) }
        let blocked = Task { try await draining.append(tag(9000)) }
        try await waitFor { await draining.snapshot().capacityLimited }
        _ = await draining.pop() // sequence header: no media consumed yet
        try await Task.sleep(for: .milliseconds(20))
        let stillFull = await draining.snapshot()
        precondition(stillFull.capacityLimited, "Producer woke before real room was made")
        _ = await draining.pop() // first second of media
        try await blocked.value
        let resumed = await draining.snapshot()
        precondition(!resumed.capacityLimited && resumed.lastTimestamp == 9000)
        print("PASS: a full producer sleeps until consumption makes room, without polling")

        let edge = LiveTagBuffer()
        try await edge.append(tag(0, header: true))
        try await edge.append(tag(0, key: true))
        while await edge.pop() != nil {}
        let started = ContinuousClock.now
        let arrival = Task { try await Task.sleep(for: .milliseconds(30)); try await edge.append(tag(40)) }
        await edge.waitForTag(timeout: .seconds(5))
        let woke = await edge.snapshot()
        precondition(ContinuousClock.now - started < .seconds(2) && woke.count == 1,
                     "The live-edge wait did not wake on the next tag")
        try await arrival.value
        _ = await edge.pop()
        let timedOut = ContinuousClock.now
        await edge.waitForTag(timeout: .milliseconds(30))
        precondition(ContinuousClock.now - timedOut < .seconds(2))
        await edge.finish(nil)
        await edge.waitForTag(timeout: .seconds(5))
        print("PASS: the consumer waits for the next tag or a short timeout instead of polling every 10 ms")

        precondition(FLVVideoTag.Header(payload: Data([0x17, 1]))?.isKeyframe == true)
        precondition(FLVVideoTag.Header(payload: Data([0x1C, 1]))?.isAVC == false)
        precondition(FLVVideoTag.Header(payload: Data([0x17])) == nil)
        let truncated = LiveTagBuffer()
        try await truncated.append(FLVTag(type: .video, timestamp: 0, payload: Data([0x17, 1])))
        do {
            try await truncated.append(FLVTag(type: .video, timestamp: 0, payload: Data([0x1C, 0, 0, 0, 0])))
            fatalError("HEVC was accepted")
        } catch LivePlayerError.unsupportedCodec {}
        print("PASS: per-frame validation reads only header bytes; truncated H.264 is skipped, other codecs rejected")

        let silent = BufferedLiveSource(request: URLRequest(url: URL(string: "https://fixture.invalid/waiting")!),
                                        diagnosticID: "silent", configuration: config())
        try await Task.sleep(for: .milliseconds(50))
        precondition(silent.lastReceivedAt == nil, "A socket without bytes reported receipt")
        silent.cancel()
        print("PASS: a connected socket that delivers no bytes is distinguishable from a receiving one")

        // Timeline restart inside one connection must keep buffered duration monotonic instead of resetting to 0.
        let restarted = LiveTagBuffer()
        try await restarted.append(tag(50_000, header: true))
        try await restarted.append(tag(50_000, key: true))
        try await restarted.append(tag(52_000))
        try await restarted.append(tag(0, key: true))
        try await restarted.append(tag(2_000))
        let restartedSnap = await restarted.snapshot()
        precondition(restartedSnap.seconds >= 3.9 && restartedSnap.ready,
                     "Timeline restart collapsed buffered duration: \(restartedSnap.seconds)")
        let batch = await restarted.popBatch(maxCount: 3)
        precondition(batch.tags.count == 3 && batch.snapshot.count == 2)
        // Non-zero startIndex Data slices must parse safely without crashing.
        let prefixed = Data([0xAA, 0xBB, 0x17, 0x01, 0x00, 0x00, 0x00, 0x01, 0x02])
        let slice = prefixed[2..<prefixed.endIndex]
        let parsedVideo = FLVVideoTag(payload: slice)
        precondition(parsedVideo != nil && parsedVideo!.isKeyframe)
        let prefixedAudio = Data([0xCC, 0xAF, 0x01, 0x21, 0x10])
        let parsedAudio = FLVAudioTag(payload: prefixedAudio[1..<prefixedAudio.endIndex])
        precondition(parsedAudio != nil)
        print("PASS: timeline restart keeps buffered duration monotonic, popBatch works, and non-zero Data slices parse safely")

        // Non-audio AAC raw_data_block metadata packets (ID_FIL / ID_DSE without audio elements)
        // must be classified as .metadata and dropped before buffering or timeline accounting.
        // Exact ISO/IEC 14496-3 ID_FIL + ID_END payload matching Douyu's 128-byte watermark tag:
        // 110 (ID_FIL=6) | 1111 (cnt=15) | 01101111 (esc=111 => 125 bytes) | 125 payload bytes | 111 (ID_END=7) | 000000
        var douyuStyleFIL = Data([0xDE, 0xDE])
        douyuStyleFIL.append(Data(repeating: 0x44, count: 124))
        douyuStyleFIL.append(contentsOf: [0xFB, 0xC0])
        precondition(douyuStyleFIL.count == 128)
        precondition(!AACRawDataBlock.containsAudioElement(douyuStyleFIL))
        // ID_FIL with cnt=15, esc=0 (count = 14 bytes) followed by ID_END at bit 127.
        var filEscZero = Data([0xDE, 0x00])
        filEscZero.append(Data(repeating: 0x00, count: 13))
        filEscZero.append(contentsOf: [0x01, 0xC0])
        precondition(!AACRawDataBlock.containsAudioElement(filEscZero))
        // Empty and ID_END-only packets have no audio elements.
        precondition(!AACRawDataBlock.containsAudioElement(Data()))
        precondition(!AACRawDataBlock.containsAudioElement(Data([0xE0])))
        // Truncated ID_FIL / ID_DSE packets must safely return false without crashing.
        precondition(!AACRawDataBlock.containsAudioElement(Data([0xDE])))
        precondition(!AACRawDataBlock.containsAudioElement(Data([0x80, 0x10])))
        // ID_DSE (4 = 100) | inst=0 (0000) | align=1 (1) | count=2 (00000010) | 2 bytes | ID_END (111)
        let dseAlignedOnly = Data([0x81, 0x02, 0xAA, 0xBB, 0xE0])
        precondition(!AACRawDataBlock.containsAudioElement(dseAlignedOnly))
        // ID_FIL (1 byte -> bitOffset=15) + ID_DSE (align=1 -> skips 1 pad bit at bitOffset=31) + 1 byte + ID_END / ID_CPE.
        precondition(!AACRawDataBlock.containsAudioElement(Data([0xC2, 0x01, 0x02, 0x02, 0xAA, 0xE0])))
        precondition(AACRawDataBlock.containsAudioElement(Data([0xC2, 0x01, 0x02, 0x02, 0xAA, 0x20])))
        // ID_DSE (4 = 100) | inst=0 (0000) | align=0 (0) | count=1 (00000001) | 1 byte | ID_SCE (000)
        let dseFollowedByAudio = Data([0x80, 0x01, 0x55, 0x00])
        precondition(AACRawDataBlock.containsAudioElement(dseFollowedByAudio))
        // ID_FIL (6 = 110) | cnt=1 (0001) | 1 byte (0xAA) | ID_CPE (001)
        // bits: 110 0001 10101010 001 00000 -> 0xC3, 0x54, 0x20
        let filFollowedByAudio = Data([0xC3, 0x54, 0x20])
        precondition(AACRawDataBlock.containsAudioElement(filFollowedByAudio))
        // Normal mono (ID_SCE=0) and stereo (ID_CPE=1) AAC frames.
        precondition(AACRawDataBlock.containsAudioElement(Data([0x01, 0x40, 0x20])))
        precondition(AACRawDataBlock.containsAudioElement(Data([0x21, 0x10, 0x05])))
        // FLVAudioTag must classify metadata packets as .metadata even on non-zero Data slices.
        var douyuTagPayload = Data([0x99, 0xAF, 0x01])
        douyuTagPayload.append(douyuStyleFIL)
        let douyuTag = FLVAudioTag(payload: douyuTagPayload[1..<douyuTagPayload.endIndex])
        if case .metadata? = douyuTag?.packet {} else {
            fatalError("Douyu ID_FIL-only AAC packet was not classified as metadata")
        }
        // LiveTagBuffer must drop non-audio AAC metadata tags even when their timestamp regresses to 0.
        let metadataFilter = LiveTagBuffer()
        try await metadataFilter.append(tag(10_000, header: true))
        try await metadataFilter.append(tag(10_000, key: true))
        try await metadataFilter.append(FLVTag(type: .audio, timestamp: 0, payload: Data(douyuTagPayload[1..<douyuTagPayload.endIndex])))
        try await metadataFilter.append(tag(11_000))
        let filteredSnap = await metadataFilter.snapshot()
        precondition(filteredSnap.count == 3 && filteredSnap.seconds == 1.0 && filteredSnap.lastTimestamp == 11_000,
                     "Non-audio AAC metadata tag polluted LiveTagBuffer: count=\(filteredSnap.count) seconds=\(filteredSnap.seconds)")
        print("PASS: non-audio AAC ID_FIL/ID_DSE metadata packets are filtered without dropping valid audio frames")

        // LiveAudioTimeline: exact frame cadence under 1 ms container rounding, smooth convergence on slow clock
        // (no overlap and no permanent drift lock), forward jump on gaps, and floor protection across append handoffs.
        var timeline = LiveAudioTimeline()
        timeline.sampleRate = 48_000
        var prevEnd: CMTime?
        for i in 0..<200 {
            let ms = Int64((Double(i) * (1024.0 / 48.0)).rounded())
            let step = timeline.next(containerPTS: CMTime(value: ms, timescale: 1000))
            guard case .emit(let pts) = step else { fatalError("Normal 48kHz jitter triggered drift action at frame \(i): \(step)") }
            if let prevEnd {
                precondition(CMTimeCompare(pts, prevEnd) == 0, "Frame \(i) had gap or overlap relative to previous end")
            }
            prevEnd = CMTimeAdd(pts, timeline.frameDuration)
        }
        // Slow container clock (21 ms per 21.333 ms frame => +0.333 ms ahead per frame) must drop a single frame
        // when drift exceeds tolerance, converge back inside tolerance, and never overlap previous output.
        var slowClock = LiveAudioTimeline()
        slowClock.sampleRate = 48_000
        var droppedAhead = 0
        var slowPrevEnd: CMTime?
        for i in 0..<600 {
            let container = CMTime(value: Int64(i * 21), timescale: 1000)
            switch slowClock.next(containerPTS: container) {
            case .emit(let pts):
                if let slowPrevEnd {
                    precondition(CMTimeCompare(pts, slowPrevEnd) >= 0, "Audio PTS moved backward into already queued audio")
                }
                let drift = CMTimeSubtract(pts, container).seconds
                precondition(abs(drift) <= slowClock.driftTolerance + 0.001, "Audio drift locked outside tolerance: \(drift)")
                slowPrevEnd = CMTimeAdd(pts, slowClock.frameDuration)
            case .droppedAhead:
                droppedAhead += 1
            case .reanchoredForward:
                fatalError("Slow container clock should drop ahead frames, not jump forward")
            }
        }
        precondition(droppedAhead >= 5 && droppedAhead <= 15, "Unexpected ahead-drop count for slow clock: \(droppedAhead)")
        // Missing audio packet gap (>80 ms) must re-anchor forward to container time.
        let gapStep = slowClock.next(containerPTS: CMTime(value: 20_000, timescale: 1000))
        if case .reanchoredForward(let pts, let gap) = gapStep {
            precondition(pts.seconds >= 19.99 && gap > 1.0)
        } else {
            fatalError("Large audio gap did not re-anchor forward: \(gapStep)")
        }
        // Append handoff floor protection: slight negative-offset audio clamps to previous end without overlap;
        // stale far-behind audio is dropped; flush reset clears floor.
        var handoffAudio = LiveAudioTimeline()
        handoffAudio.sampleRate = 48_000
        let oldEnd = CMTime(seconds: 240.0, preferredTimescale: 48_000)
        handoffAudio.preserveFloor(from: oldEnd)
        if case .droppedAhead = handoffAudio.next(containerPTS: CMTime(seconds: 239.8, preferredTimescale: 1000)) {} else {
            fatalError("Far-behind audio after append handoff was not dropped")
        }
        if case .emit(let clamped) = handoffAudio.next(containerPTS: CMTime(seconds: 239.96, preferredTimescale: 1000)) {
            precondition(CMTimeCompare(clamped, oldEnd) == 0, "Slight negative-offset audio overlapped previous stream")
        } else {
            fatalError("Slight negative-offset audio after append handoff failed to clamp cleanly")
        }
        handoffAudio.reset(preservingFloor: false)
        if case .emit(let resetPTS) = handoffAudio.next(containerPTS: CMTime(seconds: 10.0, preferredTimescale: 1000)) {
            precondition(abs(resetPTS.seconds - 10.0) < 0.001)
        } else {
            fatalError("Reset without floor did not re-anchor freely")
        }
        print("PASS: LiveAudioTimeline keeps exact cadence, converges slow-clock drift without overlap/lock, and protects append handoffs")

        // LiveAudioDrainDetector: drain target prefers audio end over leading video B-frame PTS,
        // and detects persistent live-edge late audio without false positives during healthy playback.
        let audioEnd = CMTime(seconds: 100.0, preferredTimescale: 48_000)
        let videoEnd = CMTime(seconds: 100.12, preferredTimescale: 1000)
        precondition(CMTimeCompare(LiveAudioDrainDetector.drainTarget(audioEnd: audioEnd, fallbackEnd: videoEnd), audioEnd) == 0)
        precondition(CMTimeCompare(LiveAudioDrainDetector.drainTarget(audioEnd: nil, fallbackEnd: videoEnd), videoEnd) == 0)
        var drain = LiveAudioDrainDetector()
        let latePTS = CMTime(seconds: 99.95, preferredTimescale: 48_000)
        let clockNow = CMTime(seconds: 100.0, preferredTimescale: 1000)
        // Must not trigger inside resume grace or when buffer is still healthy.
        for _ in 0..<10 {
            precondition(!drain.recordAudioFrame(endPTS: latePTS, clock: clockNow, bufferedSeconds: 0.1, pendingAudioCount: 0, sinceClockResume: 0.5))
        }
        drain.reset()
        for _ in 0..<10 {
            precondition(!drain.recordAudioFrame(endPTS: latePTS, clock: clockNow, bufferedSeconds: 1.5, pendingAudioCount: 0, sinceClockResume: 5.0))
        }
        drain.reset()
        var triggered = false
        for i in 1...LiveAudioDrainDetector.lateStreakThreshold {
            let hit = drain.recordAudioFrame(endPTS: latePTS, clock: clockNow, bufferedSeconds: 0.1, pendingAudioCount: 0, sinceClockResume: 5.0)
            if i < LiveAudioDrainDetector.lateStreakThreshold { precondition(!hit) } else { triggered = hit }
        }
        precondition(triggered, "Persistent late audio at empty buffer edge did not trigger refill")
        print("PASS: LiveAudioDrainDetector separates audio drain from video B-frame lead and catches live-edge audio starvation")

        // Proactive splice handoff must wait until enough fresh post-cut media is buffered so overlap does not halve the reserve.
        precondition(!LiveHandoffTimeline.isReplacementPlayableAfterOverlap(
            lastVideo: 3_660_000, previousBase: 3_600_000,
            replacementStart: 3_656_500, replacementEnd: 3_660_600,
            oldBufferSeconds: 3.5, capacityLimited: false
        ), "Proactive splice switched with only 0.6 s of post-cut reserve")
        precondition(LiveHandoffTimeline.isReplacementPlayableAfterOverlap(
            lastVideo: 3_660_000, previousBase: 3_600_000,
            replacementStart: 3_656_500, replacementEnd: 3_662_600,
            oldBufferSeconds: 3.5, capacityLimited: false
        ), "Proactive splice refused replacement with sufficient post-cut reserve")
        precondition(LiveHandoffTimeline.isReplacementPlayableAfterOverlap(
            lastVideo: 3_660_000, previousBase: 3_600_000,
            replacementStart: 3_656_500, replacementEnd: 3_660_600,
            oldBufferSeconds: 3.5, capacityLimited: true
        ), "Capacity-limited replacement deadlocked waiting for more post-cut media")
        precondition(LiveHandoffTimeline.isReplacementPlayableAfterOverlap(
            lastVideo: 3_660_000, previousBase: 3_600_000,
            replacementStart: 0, replacementEnd: 4_000,
            oldBufferSeconds: 3.5, capacityLimited: false
        ), "Non-overlapping append replacement was held back by splice overlap check")
        print("PASS: proactive splice handoff preserves post-overlap buffer depth")

        // LiveRendererStallDetector: never misclassify healthy HWM->LWM hysteresis or future-buffered frames as a stall;
        // trigger recovery only after the clock drains past queued media and the renderer still refuses frames for timeout.
        var stall = LiveRendererStallDetector()
        let futureEnd = CMTime(seconds: 349.5, preferredTimescale: 1000)
        // Even 4 seconds of !isReady while holding future frames (345.0..349.0 vs 349.5) must NOT trigger recovery.
        for step in 0..<20 {
            let t = TimeInterval(step) * 0.2
            let clk = CMTime(seconds: 345.0 + t, preferredTimescale: 1000)
            precondition(!stall.evaluate(isReady: false, hasPending: true, clock: clk, lastQueuedEnd: futureEnd, now: 100 + t),
                         "Healthy video hysteresis with buffered future frames was misclassified as stalled")
        }
        // Once clock reaches/passes futureEnd (remaining <= 0.15s), stall timer starts and fires at >= 1.5s.
        let drainedClock = CMTime(seconds: 349.45, preferredTimescale: 1000)
        precondition(!stall.evaluate(isReady: false, hasPending: true, clock: drainedClock, lastQueuedEnd: futureEnd, now: 200.0))
        precondition(!stall.evaluate(isReady: false, hasPending: true, clock: drainedClock, lastQueuedEnd: futureEnd, now: 201.4))
        precondition(stall.evaluate(isReady: false, hasPending: true, clock: drainedClock, lastQueuedEnd: futureEnd, now: 201.55),
                     "Truly stalled renderer after draining queued media did not trigger recovery")
        // Becoming ready resets the stall timer.
        precondition(!stall.evaluate(isReady: true, hasPending: true, clock: drainedClock, lastQueuedEnd: futureEnd, now: 202.0))
        precondition(!stall.evaluate(isReady: false, hasPending: true, clock: drainedClock, lastQueuedEnd: futureEnd, now: 202.5))
        print("PASS: LiveRendererStallDetector protects healthy HWM->LWM hysteresis and detects genuine post-drain stalls")

        // LiveSuspendedAudioPacer: cap audio lead while video output is suspended so LiveTagBuffer is never drained empty,
        // while keeping startup/paused clock unblocked.
        let pacerClock = CMTime(seconds: 350.0, preferredTimescale: 1000)
        precondition(LiveSuspendedAudioPacer.shouldAcceptMoreTags(audioQueuedEnd: nil, clock: pacerClock, rate: 1.0))
        precondition(LiveSuspendedAudioPacer.shouldAcceptMoreTags(audioQueuedEnd: CMTime(seconds: 351.0, preferredTimescale: 1000), clock: pacerClock, rate: 1.0))
        precondition(!LiveSuspendedAudioPacer.shouldAcceptMoreTags(audioQueuedEnd: CMTime(seconds: 351.6, preferredTimescale: 1000), clock: pacerClock, rate: 1.0),
                     "Suspended audio pacer allowed draining past maxLeadSeconds")
        precondition(!LiveSuspendedAudioPacer.shouldAcceptMoreTags(audioQueuedEnd: CMTime(seconds: 353.5, preferredTimescale: 1000), clock: pacerClock, rate: 1.0))
        precondition(LiveSuspendedAudioPacer.shouldAcceptMoreTags(audioQueuedEnd: CMTime(seconds: 353.5, preferredTimescale: 1000), clock: pacerClock, rate: 0.0),
                     "Paused synchronizer must not be throttled by suspended audio pacer")
        print("PASS: LiveSuspendedAudioPacer caps audio lead during video suspension without draining LiveTagBuffer")

        // LiveVideoGOPCache: retains the latest compressed GOP starting from a keyframe, marks frames before resume clock
        // as decodeOnly while keeping frames at/after clock displayable, resets on next keyframe, and clears on cap overflow.
        struct TestFrame: Equatable {
            let pts: CMTime
            let isKeyframe: Bool
            let displayable: Bool
            func asDecodeOnly() -> TestFrame { TestFrame(pts: pts, isKeyframe: isKeyframe, displayable: false) }
        }
        var gop = LiveVideoGOPCache<TestFrame>(maxFrames: 4, maxBytes: 100)
        // Non-keyframe before first keyframe must be ignored.
        gop.record(TestFrame(pts: CMTime(seconds: 9.5, preferredTimescale: 1000), isKeyframe: false, displayable: true), isKeyframe: false, bytes: 10)
        precondition(gop.isEmpty)
        gop.record(TestFrame(pts: CMTime(seconds: 10.0, preferredTimescale: 1000), isKeyframe: true, displayable: true), isKeyframe: true, bytes: 20)
        gop.record(TestFrame(pts: CMTime(seconds: 10.5, preferredTimescale: 1000), isKeyframe: false, displayable: true), isKeyframe: false, bytes: 15)
        // New keyframe replaces previous GOP.
        gop.record(TestFrame(pts: CMTime(seconds: 12.0, preferredTimescale: 1000), isKeyframe: true, displayable: true), isKeyframe: true, bytes: 25)
        gop.record(TestFrame(pts: CMTime(seconds: 12.4, preferredTimescale: 1000), isKeyframe: false, displayable: true), isKeyframe: false, bytes: 15)
        gop.record(TestFrame(pts: CMTime(seconds: 13.0, preferredTimescale: 1000), isKeyframe: false, displayable: true), isKeyframe: false, bytes: 15)
        gop.record(TestFrame(pts: CMTime(seconds: 13.5, preferredTimescale: 1000), isKeyframe: false, displayable: true), isKeyframe: false, bytes: 15)
        precondition(gop.count == 4 && gop.totalBytes == 70)
        let replayed = gop.replayFrames(
            clock: CMTime(seconds: 13.0, preferredTimescale: 1000),
            pts: { $0.pts },
            markDecodeOnly: { $0.asDecodeOnly() }
        )
        precondition(replayed.count == 4)
        precondition(replayed[0].isKeyframe && !replayed[0].displayable, "Pre-clock keyframe was not marked decodeOnly")
        precondition(!replayed[1].displayable, "Pre-clock P-frame was not marked decodeOnly")
        precondition(replayed[2].displayable && replayed[3].displayable, "At/post-clock frames lost displayable flag")
        // Exceeding maxFrames invalidates and clears the cache safely.
        gop.record(TestFrame(pts: CMTime(seconds: 14.0, preferredTimescale: 1000), isKeyframe: false, displayable: true), isKeyframe: false, bytes: 10)
        precondition(gop.isEmpty && gop.count == 0 && gop.totalBytes == 0, "Oversized GOP did not clear safely")
        print("PASS: LiveVideoGOPCache replays latest GOP with decodeOnly reference prefix and enforces size caps")
    }
}
