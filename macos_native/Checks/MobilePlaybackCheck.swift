import AppKit
import Foundation
import SimpleLiveKit

private struct FakePayload: LiveSitePayload {}
private struct NoChat: LiveDanmakuClient {
    var events: AsyncStream<DanmakuEvent> { AsyncStream { $0.finish() } }
    func start() async {}
    func stop() async {}
}

private actor FakeSite: LiveSite {
    nonisolated let id = "fake"
    nonisolated let name = "fake"
    var fail = false
    var lineIDs = ["a", "b"]
    var statuses: [Bool?] = [true]
    var briefCalls = 0
    var urlCalls = 0
    var hold = false
    var honorLineSubset = false
    var declaredLines: [String] = []
    func declare(_ ids: [String]) { declaredLines = ids }
    var requestedLines: [[String]] = []
    var pending: [CheckedContinuation<LivePlayURL, Error>] = []
    func configure(fail: Bool = false, lines: [String] = ["a", "b"], statuses: [Bool?] = [true], hold: Bool = false) {
        self.fail = fail; lineIDs = lines; self.statuses = statuses; self.hold = hold
        briefCalls = 0; urlCalls = 0
    }
    func pendingCount() -> Int { pending.count }
    func finishPending(at index: Int, line: String) { pending.remove(at: index).resume(returning: stream([line])) }
    nonisolated func stream(_ ids: [String]) -> LivePlayURL {
        LivePlayURL(urls: ids.map { "https://\($0).invalid/signed.flv" }, lineIDs: ids)
    }
    nonisolated func makeDanmakuClient(payload: (any LiveSitePayload)?) throws -> any LiveDanmakuClient { NoChat() }
    func roomDetail(roomID: String) async throws -> LiveRoomDetail {
        LiveRoomDetail(roomID: roomID, title: "fixture", cover: "", userName: "fixture", userAvatar: "", online: 0,
                       isLiving: true, payload: FakePayload(), url: "")
    }
    func roomBrief(roomID: String) async throws -> LiveRoomBrief {
        let state = statuses[min(briefCalls, statuses.count - 1)]
        briefCalls += 1
        guard let state else { throw LiveCoreError("unknown status") }
        return LiveRoomBrief(roomID: roomID, title: "", cover: "", userName: "", userAvatar: "", online: 0, isLiving: state, isRecord: false)
    }
    func playQualities(detail: LiveRoomDetail) async throws -> [LivePlayQuality] {
        ["高", "中", "低"].enumerated().map { LivePlayQuality(quality: $0.element, payload: DouyuQualityPayload(rate: $0.offset, cdns: declaredLines), sort: $0.offset) }
    }
    func playURL(detail: LiveRoomDetail, quality: LivePlayQuality) async throws -> LivePlayURL {
        urlCalls += 1
        if fail { throw LiveCoreError("fixture stream error") }
        if hold { return try await withCheckedThrowingContinuation { pending.append($0) } }
        return stream(lineIDs)
    }
    func playURL(detail: LiveRoomDetail, quality: LivePlayQuality, lineIDs requested: [String]) async throws -> LivePlayURL {
        requestedLines.append(requested)
        guard honorLineSubset, !requested.isEmpty else { return try await playURL(detail: detail, quality: quality) }
        urlCalls += 1
        if fail { throw LiveCoreError("fixture stream error") }
        return stream(requested.map { "\($0)" })
    }
    func setHonorLineSubset(_ value: Bool) { honorLineSubset = value; requestedLines = [] }
    func categories() async throws -> [LiveCategory] { [] }
    func recommendRooms(page: Int) async throws -> LiveCategoryResult { .init(hasMore: false, items: []) }
    func categoryRooms(_ category: LiveSubCategory, page: Int) async throws -> LiveCategoryResult { .init(hasMore: false, items: []) }
    func searchRooms(_ keyword: String, page: Int) async throws -> LiveSearchRoomResult { .init(hasMore: false, items: []) }
    func searchAnchors(_ keyword: String, page: Int) async throws -> LiveSearchAnchorResult { .init(hasMore: false, items: []) }
    func liveStatus(roomID: String) async throws -> Bool { true }
}


@MainActor
private final class FakeMobilePlayer: MobilePlaybackEngine {
    var isActive = false
    var isMuted = false
    var volume = 1.0
    var onPrepareStream: (@MainActor (LiveStreamRequest) async throws -> PreparedPlaybackStream)?
    var onSmartLines: (@MainActor () -> LiveLineSelection?)?
    var onCommitStream: (@MainActor (PreparedPlaybackStream) -> Void)?
    var onSustainedUnderrun: (@MainActor () -> Void)?
    var diagnosticFields: [String: String] { ["fixture": "mobile"] }
    var starts = 0
    var stops = 0
    var failures = 0
    func start(url: String, headers: [String: String]?) { starts += 1; isActive = true }
    func stop() { stops += 1; isActive = false }
    func abortReconnect(reason: String) { failures += 1; isActive = false }
}

@main
struct MobilePlaybackCheck {
    @MainActor static func main() async throws {
        let site = FakeSite()
        let player = FakeMobilePlayer()
        let session = MobileRoomPlaybackSession(roomID: "fixture", player: player, site: site, backgroundGrace: .milliseconds(10))
        session.activate(autoPlay: false)
        await session.waitUntilLoaded()
        precondition(player.starts == 0 && player.onPrepareStream != nil && player.onCommitStream != nil)
        session.chooseQuality(2)
        await session.waitUntilLoaded()
        session.switchLine()
        precondition(session.store.selectedQualityIndex == 2 && session.store.playbackSelection.lineID == "b" && player.starts == 0)
        session.play()
        await session.waitUntilLoaded()
        precondition(player.starts == 1 && session.store.selectedQualityIndex == 2 && session.store.playbackSelection.lineID == "b")
        print("PASS: autoplay-off remains paused; manual playback retains quality/CDN and enables buffered mode")

        let prepare = player.onPrepareStream!
        let commit = player.onCommitStream!
        let prior = session.store.currentStreamURL
        await site.configure(lines: ["fresh-b", "fresh-a"])
        let candidate = try await prepare(.renew)
        precondition(session.store.currentStreamURL == prior && player.starts == 1)
        commit(candidate)
        precondition(session.store.currentStreamURL == candidate.url && player.starts == 1 && player.stops == 0)
        session.activate(autoPlay: true)
        await session.waitUntilLoaded()
        precondition(player.starts == 1)
        print("PASS: background handoff and tab reappearance do not restart/flush the player")

        session.stopPlayback()
        session.activate(autoPlay: true)
        precondition(!player.isActive && player.starts == 1)
        session.play()
        await session.waitUntilLoaded()
        precondition(player.starts == 2)
        session.setBackgroundAudio(false)
        session.setSceneBackgrounded(true)
        try await settle()
        precondition(!player.isActive)
        session.setPictureInPictureActive(false) // repeated background notifications preserve resume intent
        try await settle()
        session.setSceneBackgrounded(false)
        await session.waitUntilLoaded()
        precondition(player.isActive && player.starts == 3)
        print("PASS: manual stop survives tab changes; foreground resumes a background-suspended stream")

        session.setPictureInPictureActive(true)
        session.setSceneBackgrounded(true)
        let beforePiP = player.stops
        try await settle()
        precondition(player.isActive && player.stops == beforePiP)
        session.setPictureInPictureActive(false)
        try await settle()
        precondition(!player.isActive)
        session.setSceneBackgrounded(false)
        await session.waitUntilLoaded()
        session.setBackgroundAudio(true)
        session.setSceneBackgrounded(true)
        try await settle()
        precondition(player.isActive)
        print("PASS: system PiP and background audio keep playing; exiting PiP respects background-off")

        session.setSceneBackgrounded(false)
        session.stopPlayback()
        await site.configure(hold: true)
        session.play()
        try await waitForPending(site)
        session.stopPlayback()
        await site.finishPending(at: 0, line: "cancelled")
        try await settle()
        precondition(!player.isActive)
        print("PASS: stopping while credentials refresh prevents a late restart")

        await site.configure()
        session.play()
        await session.waitUntilLoaded()
        let beforeClose = session.store.currentStreamURL
        session.close()
        commit(candidate)
        precondition(session.store.currentStreamURL == beforeClose && player.onPrepareStream == nil && player.onCommitStream == nil && !player.isActive)
        do { _ = try await prepare(.renew); fatalError("Closed session allowed preparation") }
        catch is CancellationError {}
        print("PASS: room exit detaches callbacks and rejects stale prepare/commit")

        let pausedSite = FakeSite()
        await pausedSite.configure(hold: true)
        let pausedPlayer = FakeMobilePlayer()
        let pausedSession = MobileRoomPlaybackSession(roomID: "fixture", player: pausedPlayer, site: pausedSite, backgroundGrace: .milliseconds(10))
        pausedSession.activate(autoPlay: false)
        try await waitForPending(pausedSite)
        pausedSession.setBackgroundAudio(false)
        pausedSession.setSceneBackgrounded(true)
        try await settle()
        await pausedSite.finishPending(at: 0, line: "metadata-only")
        await pausedSession.waitUntilLoaded()
        pausedSession.setSceneBackgrounded(false)
        precondition(pausedSession.store.currentStreamURL != nil && pausedPlayer.starts == 0 && !pausedSession.isWorking)
        pausedSession.close()
        print("PASS: backgrounding an autoplay-off room does not strand its metadata load")
        try await checkMultiWatch()
        try await checkMultiWatchDanmaku()
        try await checkSmartSelection()
        try await checkWeakNetwork()
        try await checkForegroundAndReopen()
        try await checkMultiWatchDowngradeFloor()
        try await checkRoomStatus()
    }

    @MainActor private static func checkRoomStatus() async throws {
        var clock = Date(timeIntervalSince1970: 1_000)
        var calls: [String] = []
        var running = 0
        var peak = 0
        let confirmations = RoomStatusConfirmations(lookup: { id in
            calls.append(id)
            running += 1
            peak = max(peak, running)
            defer { running -= 1 }
            try await Task.sleep(for: .milliseconds(30))
            return id == "live" ? .live : id == "gone" ? .offline : .looping
        }, now: { clock })
        func room(_ id: String, _ status: LiveRoomStatus = .loopCandidate) -> LiveRoomItem {
            LiveRoomItem(roomID: id, title: "", cover: "", userName: "", status: status)
        }

        precondition(confirmations.status(of: room("x")) == .loopCandidate, "Unconfirmed loop-type room showed a status")
        await confirmations.confirmIfNeeded(room("plain", .live))
        precondition(calls.isEmpty && confirmations.status(of: room("plain", .live)) == .live)

        let ids = (0..<10).map { "loop\($0)" } + ["live", "gone"]
        let candidates = ids.map { room($0) }
        await withTaskGroup(of: Void.self) { group in
            for candidate in candidates { group.addTask { await confirmations.confirmIfNeeded(candidate) } }
        }
        precondition(peak <= RoomStatusConfirmations.concurrency, "Confirmations exceeded the concurrency cap")
        precondition(Set(calls) == Set(ids) && calls.count == ids.count)
        precondition(confirmations.status(of: room("live")) == .live, "A live anchor in a loop-type room kept the loop tag")
        precondition(confirmations.status(of: room("gone")) == .offline)
        precondition(confirmations.status(of: room("loop0")) == .looping)
        precondition(confirmations.status(of: room("live", .live)) == .live)
        print("PASS: loop-type list rooms are confirmed per room, at most four at a time, before showing a status")

        await confirmations.confirmIfNeeded(room("live"))
        precondition(calls.count == ids.count, "A fresh confirmation was requested again")
        clock = clock.addingTimeInterval(RoomStatusConfirmations.lifetime + 1)
        precondition(confirmations.status(of: room("live")) == .live, "An expired confirmation blanked the card before re-checking")
        await confirmations.confirmIfNeeded(room("live"))
        precondition(calls.count == ids.count + 1)
        let away = room("away")
        let scrolledAway = Task { await confirmations.confirmIfNeeded(away) }
        scrolledAway.cancel()
        await scrolledAway.value
        precondition(confirmations.status(of: room("away")) == .loopCandidate)
        print("PASS: confirmations are cached for two minutes and cards that scroll away cancel their request")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(storageDirectory: directory)
        for (id, living, record) in [("off", false, false), ("loop", false, true), ("on", true, false)] {
            library.toggleFollow(detail: LiveRoomDetail(roomID: id, title: id, cover: "", userName: id, userAvatar: "", online: 0,
                                                        isLiving: living, payload: FakePayload(), isRecord: record, url: ""))
        }
        let groups = library.followGroups()
        precondition(groups.live.map(\.roomID) == ["on"] && groups.looping.map(\.roomID) == ["loop"] && groups.rest.map(\.roomID) == ["off"],
                     "Looping follows were grouped as offline")
        precondition(library.followStatus("loop") == .looping && library.followStatus("off") == .offline)
        print("PASS: follows separate live, looping and offline anchors")
    }

    @MainActor private static func checkLateLines() async throws {
        let site = FakeSite()
        await site.declare(["a", "b", "c", "", "c"])
        await site.configure(lines: ["b"])
        let player = FakeMobilePlayer()
        let session = MobileRoomPlaybackSession(roomID: "late", player: player, site: site)
        session.activate(autoPlay: true)
        await session.waitUntilLoaded()
        defer { session.close() }
        precondition(session.store.lineCount == 1 && session.store.supportsSmartLines)
        let lines = player.onSmartLines?()
        precondition(lines?.ids == ["b", "a", "c"] && lines?.current == "b")
        await site.configure(lines: ["a", "b", "c"])
        await site.setHonorLineSubset(true)
        let batch = try await player.onPrepareStream!(.probe(["a", "c"]))
        precondition(batch.candidate("a") != nil && session.store.playbackSelection.lineID == "b")
        player.onCommitStream!(batch.candidate("c")!)
        precondition(session.store.lineCount == 3 && session.store.playbackSelection.lineID == "c")
        player.abortReconnect(reason: "test")
        session.retryOnNextLine()
        await session.waitUntilLoaded()
        precondition(player.starts == 2 && player.isActive && !session.store.smartLineEnabled)
        precondition(session.store.playbackSelection.lineID == "b")
        session.stopPlayback()
        session.switchLine()
        precondition(!player.isActive && player.starts == 2)
        print("PASS: initial partial resolution retains all candidates, failed-page retry plays and paused menu stays paused")
    }

    @MainActor private static func checkSmartSelection() async throws {
        try await checkLateLines()
        let site = FakeSite()
        await site.configure(lines: ["a", "b", "c"])
        let player = FakeMobilePlayer()
        let session = MobileRoomPlaybackSession(roomID: "smart", player: player, site: site)
        session.activate(autoPlay: true)
        await session.waitUntilLoaded()
        let store = session.store
        let prepare = player.onPrepareStream!
        let commit = player.onCommitStream!
        precondition(player.onSmartLines?()?.current == "a")
        await site.setHonorLineSubset(true)
        let third = try await prepare(.rotate(target: "c"))
        commit(third)
        precondition(store.currentLineIndex == 2 && store.lineCount == 3)
        let round = try await prepare(.probe(["a", "b"]))
        let requests = await site.requestedLines
        precondition(requests == [["c"], ["a", "b"]] && store.currentLineIndex == 2)
        precondition(round.candidate("c") == nil && round.candidate("b")?.lineIndex == 1)
        commit(round.candidate("a")!)
        precondition(store.currentLineIndex == 0 && player.starts == 1 && player.stops == 0)
        await site.setHonorLineSubset(false)
        await site.configure(lines: ["c", "a", "b"])
        let reordered = try await prepare(.probe(["b", "c"]))
        precondition(reordered.candidate("b")?.url == reordered.stream.urls[1] && store.currentLineIndex == 0)
        await site.configure(lines: ["a", "c"])
        let partial = try await prepare(.probe(["b", "c"]))
        precondition(partial.candidate("b") == nil && partial.candidate("c")?.lineIndex == 2)
        do { _ = try await prepare(.probe(["b"])); fatalError("Fallback accepted as the probed line") }
        catch is CancellationError {}
        await site.configure(fail: true, statuses: [false, false])
        do { _ = try await prepare(.probe(["b"])); fatalError("Failed probe accepted") }
        catch is LiveCoreError {}
        let statusChecks = await site.briefCalls
        precondition(statusChecks == 0 && store.offlineNotice == nil && store.currentLineIndex == 0)

        await site.configure(hold: true)
        let pending = Task { try await prepare(.probe(["b", "c"])) }
        try await waitForPending(site)
        session.switchLine()
        await site.finishPending(at: 0, line: "c")
        do { _ = try await pending.value; fatalError("Stale probe survived manual selection") }
        catch is CancellationError {}
        precondition(player.onSmartLines?() == nil && store.currentLineIndex == 1)
        store.smartLineEnabled = true
        precondition(player.onSmartLines?()?.current == "b")
        store.playURL = LivePlayURL(urls: ["1", "2"], lineIDs: ["same", "same"])
        precondition(store.smartLines == nil)
        store.playURL = LivePlayURL(urls: ["1"], lineIDs: ["a"])
        precondition(store.smartLines == nil)
        session.close()
        precondition(player.onSmartLines == nil)
        print("PASS: targeted smart failover and return, missing/stale probes, manual override, no spurious offline state")
    }

    @MainActor private static func checkWeakNetwork() async throws {
        let settings = AppSettings()
        let saved = settings.data
        defer { settings.data = saved }
        settings.data.qualityPreference = .highest
        settings.data.lastQualityName = "高"
        settings.data.autoPlay = true
        settings.data.autoLowerQuality = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(storageDirectory: directory)
        let site = FakeSite()
        let player = FakeMobilePlayer()
        let session = MobileRoomPlaybackSession(roomID: "weak", player: player, site: site, backgroundGrace: .milliseconds(10))
        session.open(settings: settings, library: library)
        await session.waitUntilLoaded()
        precondition(player.starts == 1 && session.store.selectedQualityIndex == 0 && player.onSustainedUnderrun != nil)

        // Background renewal resolves only the target CDN and keeps the other lines.
        await site.setHonorLineSubset(true)
        let current = session.store.playbackSelection.lineID
        precondition(current == "a")
        let rotated = try await player.onPrepareStream!(.rotate(target: nil))
        let requested = await site.requestedLines
        precondition(requested == [["b"]], "Rotation resolved more than the target line")
        precondition(rotated.stream.lineIDs == ["a", "b"] && rotated.stream.lineID(at: rotated.lineIndex) == "b")
        let kept = try await player.onPrepareStream!(.renew)
        precondition(kept.stream.lineID(at: kept.lineIndex) == "a" && kept.stream.urls.count == 2)
        print("PASS: background renewal resolves one CDN line and merges it into the line list")

        player.onSustainedUnderrun!()
        await session.waitUntilLoaded()
        precondition(session.store.selectedQualityIndex == 1 && player.starts == 2)
        precondition(settings.data.lastQualityName == "高", "Automatic downgrade overwrote the saved quality")
        precondition(session.store.danmakuNotice?.contains("中") == true)
        settings.data.autoLowerQuality = false
        player.onSustainedUnderrun!()
        await session.waitUntilLoaded()
        precondition(session.store.selectedQualityIndex == 1 && player.starts == 2, "Disabled downgrade still switched")
        settings.data.autoLowerQuality = true
        player.onSustainedUnderrun!()
        await session.waitUntilLoaded()
        player.onSustainedUnderrun!()
        await session.waitUntilLoaded()
        precondition(session.store.selectedQualityIndex == 2 && player.starts == 3, "Downgrade went past the lowest quality")
        session.close()
        precondition(player.onSustainedUnderrun == nil)
        print("PASS: sustained underruns lower quality one step for this room only, honouring the setting")
    }

    @MainActor private static func checkMultiWatchDanmaku() async throws {
        var limiter = DanmakuDeliveryLimiter(messagesPerSecond: 3)
        precondition(limiter.accept(at: 0))
        for _ in 0..<1000 { precondition(!limiter.accept(at: 0.1), "Burst escaped the admission limit") }
        precondition(limiter.accept(at: 0.34))
        precondition(limiter.accept(at: 0.68))
        precondition(!limiter.accept(at: 0.99))
        precondition(limiter.accept(at: 100))
        precondition(!limiter.accept(at: 100), "Idle time accumulated a catch-up burst")
        var unrestricted = DanmakuDeliveryLimiter()
        for _ in 0..<1000 { precondition(unrestricted.accept(at: 0), "Primary-only delivery was throttled") }

        let settings = AppSettings()
        let saved = settings.data
        defer { settings.data = saved }
        settings.data.multiWatchDanmakuMode = .selected
        settings.data.danmakuVisibleByDefault = true
        settings.data.pictureInPictureDanmaku = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(storageDirectory: directory)
        let multi = MultiWatchSession(makePlayer: { FakeMobilePlayer() }, site: FakeSite())
        multi.configure(settings: settings, library: library)
        for id in ["1", "2", "3", "4"] { multi.add(id: id, title: id) }
        let identities = multi.rooms.map { ObjectIdentifier($0.playback.player) }
        func delivering() -> [String] { multi.rooms.filter { $0.playback.store.danmakuDeliveryEnabled }.map(\.id) }
        precondition(delivering() == ["1"])
        precondition(multi.rooms.allSatisfy { $0.playback.store.danmakuMessagesPerSecond == nil })
        let regular = multi.danmakuSettings(for: multi.rooms[0])
        multi.danmakuMode = .all
        precondition(delivering() == ["1", "2", "3", "4"])
        precondition(multi.rooms.allSatisfy { $0.playback.store.danmakuMessagesPerSecond == 3 })
        precondition(multi.danmakuSettings(for: multi.rooms[0]).areaRatio < regular.areaRatio)
        precondition(multi.danmakuSettings(for: multi.rooms[0]).gap > regular.gap)
        multi.setDanmakuVisible(false, for: multi.rooms[1])
        precondition(delivering() == ["1", "3", "4"])
        multi.setDanmakuVisible(true, for: multi.rooms[1])
        multi.focused = true
        precondition(delivering() == ["1"], "Hidden tiles kept publishing chat")
        multi.focused = false
        multi.setConstrained(true)
        precondition(delivering() == ["1"], "All-room mode did not shed secondary overlays under pressure")
        multi.setConstrained(false)
        precondition(delivering().count == 4)
        multi.setPiP("2")
        multi.setBackgrounded(true)
        precondition(delivering() == ["2"])
        multi.danmakuMode = .off
        precondition(delivering().isEmpty)
        multi.setBackgrounded(false)
        multi.setPiP(nil)
        precondition(delivering().isEmpty)
        multi.danmakuMode = .selected
        multi.select("3")
        multi.setConstrained(true)
        precondition(delivering() == ["3"])
        precondition(multi.rooms.allSatisfy { $0.playback.store.danmakuMessagesPerSecond == nil })
        precondition(multi.danmakuSettings(for: multi.rooms[2]) == regular, "Primary-only density changed")
        precondition(multi.rooms.map { ObjectIdentifier($0.playback.player) } == identities)
        multi.setConstrained(false)
        multi.finish()

        let original = MobileRoomPlaybackSession(roomID: "original", player: FakeMobilePlayer(), site: FakeSite())
        original.open(settings: settings, library: library, autoPlay: true)
        await original.waitUntilLoaded()
        multi.begin(from: original, id: "original", title: "Original")
        multi.danmakuMode = .all
        multi.setDanmakuVisible(false, for: multi.rooms[0])
        let previousStore = original.store
        original.store.detail = nil
        original.play()
        await original.waitUntilLoaded()
        precondition(original.store !== previousStore)
        precondition(!original.store.isDanmakuVisible && !original.store.danmakuDeliveryEnabled,
                     "Metadata retry lost the per-room danmaku opt-out")
        precondition(original.store.danmakuMessagesPerSecond == 3)
        multi.finish()
        precondition(original.store.danmakuMessagesPerSecond == nil && original.store.danmakuDeliveryEnabled,
                     "Returning to single-room playback retained multi-watch throttling")
        precondition(original.store.danmakuVisibilityOverride == nil)
        original.close()
        let persisted = try JSONDecoder().decode(SettingsData.self, from: JSONEncoder().encode(settings.data))
        precondition(persisted.multiWatchDanmakuMode == .all)
        let legacy = try JSONDecoder().decode(SettingsData.self, from: Data("{}".utf8))
        precondition(legacy.multiWatchDanmakuMode == .selected)
        print("PASS: three danmaku modes, per-room opt-out, bounded admission without bursts, pressure/focus/background and unthrottled single-room return")
    }

    @MainActor private static func checkForegroundAndReopen() async throws {
        let settings = AppSettings()
        let saved = settings.data
        defer { settings.data = saved }
        settings.data.autoPlay = true
        settings.data.backgroundAudio = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(storageDirectory: directory)
        let site = FakeSite()
        let foreground = ForegroundPlayback()
        let playerA = FakeMobilePlayer(), playerB = FakeMobilePlayer()
        let a = MobileRoomPlaybackSession(roomID: "a", player: playerA, site: site, backgroundGrace: .milliseconds(10), foreground: foreground)
        let b = MobileRoomPlaybackSession(roomID: "b", player: playerB, site: site, backgroundGrace: .milliseconds(10), foreground: foreground)
        a.open(settings: settings, library: library)
        await a.waitUntilLoaded()
        precondition(playerA.isActive && foreground.owner === a)
        b.open(settings: settings, library: library)
        await b.waitUntilLoaded()
        precondition(playerB.isActive && !playerA.isActive, "Two single-room pages played at once")
        let storeA = a.store
        a.open(settings: settings, library: library) // A's tab is selected again
        await a.waitUntilLoaded()
        precondition(playerA.isActive && !playerB.isActive && a.store === storeA, "Reappearing page reloaded or did not take over")
        a.stopPlayback()
        b.open(settings: settings, library: library)
        await b.waitUntilLoaded()
        a.open(settings: settings, library: library)
        precondition(playerB.isActive && !playerA.isActive, "A manually stopped page stole playback on reappearance")
        print("PASS: one single-room page plays at a time; a reappearing page takes over without reloading")

        // iOS wires these through MobilePlaybackInterruption while multi-watch is presented.
        a.setSuspended(true); b.setSuspended(true)
        try await settle()
        precondition(!playerA.isActive && !playerB.isActive)
        a.setSuspended(false); b.setSuspended(false)
        await b.waitUntilLoaded()
        try await settle()
        precondition(playerB.isActive && !playerA.isActive, "Leaving multi-watch restarted a hidden room")
        print("PASS: leaving multi-watch resumes only the foreground room")

        b.chooseQuality(2)
        await b.waitUntilLoaded()
        let storeB = b.store
        b.close()
        precondition(!playerB.isActive && foreground.owner == nil)
        b.open(settings: settings, library: library) // back from the replay list
        await b.waitUntilLoaded()
        precondition(b.store !== storeB && b.store.detail != nil, "Reopened room reused the stopped store")
        precondition(b.store.selectedQualityIndex == 2 && playerB.isActive && foreground.owner === b)
        a.close(); b.close()
        print("PASS: reopening after leaving gets a fresh store (danmaku, URL) and keeps the chosen quality")

        let orphanPlayer = FakeMobilePlayer()
        var orphan: MobileRoomPlaybackSession<FakeMobilePlayer>? =
            MobileRoomPlaybackSession(roomID: "orphan", player: orphanPlayer, site: site, backgroundGrace: .milliseconds(10), foreground: foreground)
        orphan?.open(settings: settings, library: library)
        await orphan?.waitUntilLoaded()
        precondition(orphanPlayer.isActive)
        orphan = nil
        try await settle()
        precondition(orphan == nil && !orphanPlayer.isActive && orphanPlayer.onPrepareStream == nil,
                     "A page destroyed without close() left its stream running")
        print("PASS: a room page destroyed without leaving (deep link) stops its stream")
    }

    @MainActor private static func checkMultiWatchDowngradeFloor() async throws {
        let settings = AppSettings()
        let saved = settings.data
        defer { settings.data = saved }
        settings.data.autoLowerQuality = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(storageDirectory: directory)
        let site = FakeSite()
        let multi = MultiWatchSession(makePlayer: { FakeMobilePlayer() }, site: site)
        multi.configure(settings: settings, library: library)
        precondition(multi.add(id: "solo", title: "solo"))
        multi.start()
        let room = multi.rooms[0]
        for _ in 0..<500 {
            if room.playback.store.qualities.count == 3, !room.playback.isWorking, room.playback.player.isActive { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(room.playback.store.selectedQualityIndex == 1, "Single multi-watch room should start at medium")
        await site.configure(fail: true)
        precondition(room.playback.player.onSmartLines?() != nil)
        multi.setConstrained(true)
        precondition(room.playback.player.onSmartLines?() == nil)
        for _ in 0..<2 {
            try await Task.sleep(for: .milliseconds(1100))
            await room.playback.waitUntilLoaded()
            multi.refreshAutomaticQuality()
        }
        let calls = await site.urlCalls
        precondition(calls == 1 && room.playback.store.selectedQualityIndex == 1)
        print("PASS: a failed automatic quality transition cannot retrigger itself via isWorking")
        multi.setConstrained(false)
        precondition(room.playback.player.onSmartLines?() != nil)
        await site.configure()
        room.playback.player.onSustainedUnderrun!()
        await room.playback.waitUntilLoaded()
        precondition(room.playback.store.selectedQualityIndex == 2 && room.playback.weakNetworkQualityFloor == 2)
        multi.refreshAutomaticQuality()
        try await Task.sleep(for: .milliseconds(1100))
        precondition(room.playback.store.selectedQualityIndex == 2, "Automatic quality undid the weak-network downgrade")
        multi.finish()
        print("PASS: multi-watch automatic quality never rises above a weak-network downgrade")
    }

    @MainActor private static func checkMultiWatch() async throws {
        let fixtureSite = FakeSite()
        let settings = AppSettings()
        let originalSettings = settings.data
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(storageDirectory: directory)
        let multi = MultiWatchSession(makePlayer: { FakeMobilePlayer() }, site: fixtureSite)
        multi.configure(settings: settings, library: library)
        for id in ["1", "2", "3", "4"] { precondition(multi.add(id: id, title: id)) }
        precondition(!multi.add(id: "5", title: "fifth"))
        precondition(multi.rooms.allSatisfy { $0.playback.player.starts == 0 }, "Selection must not start streams")
        let identities = multi.rooms.map { ObjectIdentifier($0.playback.player) }
        precondition(multi.add(id: "1", title: "duplicate") && multi.rooms.count == 4)
        multi.start()
        try await Task.sleep(for: .milliseconds(1400))
        for room in multi.rooms { await room.playback.waitUntilLoaded() }
        precondition(multi.rooms.allSatisfy { $0.playback.player.isActive })
        precondition(multi.rooms.filter { !$0.playback.player.isMuted }.map(\.id) == ["1"])
        multi.toggleSound("1")
        precondition(multi.rooms.allSatisfy { $0.playback.player.isMuted })
        multi.select("1")
        precondition(multi.rooms.allSatisfy { $0.playback.player.isMuted }, "Selecting the current tile undid its quick mute")
        multi.toggleSound("4")
        precondition(multi.selectedID == "1" && multi.rooms.filter { !$0.playback.player.isMuted }.map(\.id) == ["4"])
        multi.toggleSound("1")
        precondition(multi.rooms[0].playback.store.selectedQualityIndex == 1)
        precondition(multi.rooms.dropFirst().allSatisfy { $0.playback.store.selectedQualityIndex == 2 })
        let starts = multi.rooms.map { $0.playback.player.starts }
        multi.layoutMode = .stage
        multi.move("1", to: "4")
        multi.move("1", to: "4")
        precondition(multi.rooms.map { ObjectIdentifier($0.playback.player) } == identities)
        precondition(multi.rooms.map { $0.playback.player.starts } == starts)
        multi.select("2")
        precondition(multi.rooms.filter { !$0.playback.player.isMuted }.map(\.id) == ["2"])
        multi.audioLocked = true
        multi.select("3")
        precondition(multi.audibleID == "2" && multi.selectedID == "3")
        multi.muted = true
        precondition(multi.rooms.allSatisfy { $0.playback.player.isMuted })
        multi.audioLocked = false
        multi.select("3")
        multi.muted = false
        multi.focused = true
        precondition(multi.rooms.filter { $0.playback.player.isActive }.map(\.id) == ["3"])
        multi.focused = false
        for room in multi.rooms { await room.playback.waitUntilLoaded() }
        precondition(multi.rooms.allSatisfy { $0.playback.player.isActive })
        multi.rooms[0].playback.stopPlayback()
        multi.focused = true
        multi.focused = false
        for room in multi.rooms { await room.playback.waitUntilLoaded() }
        precondition(!multi.rooms[0].playback.player.isActive, "User-paused tile resumed on layout change")
        multi.setPiP("3")
        multi.setBackgrounded(true)
        precondition(multi.rooms.filter { $0.playback.player.isActive }.map(\.id) == ["3"])
        multi.setBackgrounded(false)
        multi.setPiP(nil)
        for room in multi.rooms { await room.playback.waitUntilLoaded() }
        multi.remove("3")
        precondition(multi.rooms.count == 3 && multi.audibleID == multi.selectedID)
        precondition(multi.rooms.filter { !$0.playback.player.isMuted }.count == 1)
        let players = multi.rooms.map { $0.playback.player }
        multi.finish()
        try await Task.sleep(for: .milliseconds(1000))
        precondition(players.allSatisfy { !$0.isActive && $0.onPrepareStream == nil })
        precondition(settings.data == originalSettings, "Multi-watch overwrote global quality/volume preferences")
        print("PASS: four independent streams, exclusive audio, lock/mute, stable layouts, focus/background suspension and cleanup")

        let originalPlayer = FakeMobilePlayer()
        let original = MobileRoomPlaybackSession(roomID: "original", player: originalPlayer, site: fixtureSite)
        original.open(settings: settings, library: library, autoPlay: true)
        await original.waitUntilLoaded()
        let originalStarts = originalPlayer.starts
        let originalStops = originalPlayer.stops
        let originalQuality = original.store.selectedQualityIndex
        multi.begin(from: original, id: "original", title: "Original")
        precondition(multi.owns(original) && multi.rooms[0].playback === original)
        multi.add(id: "extra", title: "Extra")
        try await Task.sleep(for: .milliseconds(1100))
        await multi.rooms[1].playback.waitUntilLoaded()
        precondition(originalPlayer.isActive && originalPlayer.starts == originalStarts && originalPlayer.stops == originalStops,
                     "Adding a room interrupted the existing stream")
        precondition(original.store.selectedQualityIndex == originalQuality, "Entry changed original quality")
        let extra = multi.rooms[1].playback.player
        multi.select("extra")
        precondition(originalPlayer.isMuted && !extra.isMuted)
        multi.finish()
        precondition(!extra.isActive && originalPlayer.isActive && !multi.owns(original))
        precondition(!originalPlayer.isMuted, "Returning from another audible room left the original muted")
        precondition(originalPlayer.starts == originalStarts && originalPlayer.stops == originalStops,
                     "Returning to the original player reconnected it")
        precondition(original.store.remembersQuality && original.store.qualityPreferenceOverride == nil)

        multi.begin(from: original, id: "original", title: "Original")
        multi.toggleAllSound()
        multi.finish()
        precondition(originalPlayer.isMuted, "Returning from multi-watch undid an explicit mute")
        originalPlayer.isMuted = false

        original.stopPlayback()
        multi.begin(from: original, id: "original", title: "Original")
        multi.finish()
        precondition(!originalPlayer.isActive, "Entry resumed a manually paused original room")
        original.play()
        await original.waitUntilLoaded()
        multi.begin(from: original, id: "original", title: "Original")
        multi.add(id: "extra", title: "Extra")
        multi.remove("original")
        multi.finish()
        precondition(!originalPlayer.isActive, "Removing the original room resumed it on return")
        original.play()
        await original.waitUntilLoaded()
        multi.begin(from: original, id: "original", title: "Original")
        multi.finish(stopOrigin: true)
        precondition(!originalPlayer.isActive, "End-all left the original stream running")
        original.close()
        print("PASS: player entry/return reuse the original session without reconnects; pause/remove/end-all intent survives")

        // Cancel an initial pending stream before its response arrives, then resume.
        let slowSite = FakeSite()
        await slowSite.configure(hold: true)
        let slow = MobileRoomPlaybackSession(roomID: "slow", player: FakeMobilePlayer(), site: slowSite)
        slow.activate(autoPlay: true)
        try await waitForPending(slowSite)
        slow.setSuspended(true)
        await slowSite.finishPending(at: 0, line: "stale")
        try await settle()
        precondition(!slow.player.isActive)
        await slowSite.configure()
        slow.setSuspended(false)
        await slow.waitUntilLoaded()
        precondition(slow.player.isActive, "Suspended initial load did not resume")
        slow.close()
        print("PASS: suspended in-flight loads cannot start late and resume with fresh credentials")

        let backgroundSite = FakeSite()
        await backgroundSite.configure(hold: true)
        let backgroundLoad = MobileRoomPlaybackSession(roomID: "background-load", player: FakeMobilePlayer(), site: backgroundSite, backgroundGrace: .milliseconds(100))
        backgroundLoad.activate(autoPlay: true)
        try await waitForPending(backgroundSite)
        backgroundLoad.setBackgroundAudio(false)
        backgroundLoad.setSceneBackgrounded(true)
        await backgroundSite.finishPending(at: 0, line: "loaded-in-background")
        await backgroundLoad.waitUntilLoaded()
        try await Task.sleep(for: .milliseconds(150))
        precondition(!backgroundLoad.player.isActive)
        await backgroundSite.configure()
        backgroundLoad.setSceneBackgrounded(false)
        await backgroundLoad.waitUntilLoaded()
        precondition(backgroundLoad.player.isActive, "Fast background load lost playback intent")
        backgroundLoad.close()
        print("PASS: initial load finishing inside the PiP grace period resumes on foreground")

        var activations = 0, deactivations = 0
        var sampleRates: [Double] = []
        let audio = PlaybackAudioSession(activate: { activations += 1 }, deactivate: { deactivations += 1 }, setSampleRate: { sampleRates.append($0) })
        let a = UUID(), b = UUID()
        audio.acquire(a); audio.acquire(a)
        audio.preferSampleRate(44100, owner: a)
        audio.acquire(b)
        audio.preferSampleRate(48000, owner: b)
        precondition(sampleRates == [44100], "Second stream changed shared hardware sample rate")
        audio.release(a); audio.release(a); audio.release(UUID())
        precondition(activations == 1 && deactivations == 0 && audio.owners.count == 1)
        audio.release(b)
        precondition(deactivations == 1 && audio.owners.isEmpty)
        print("PASS: releasing one player's audio lease cannot deactivate another player's session")
    }
    private static func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }
    private static func waitForPending(_ site: FakeSite) async throws {
        for _ in 0..<1000 {
            if await site.pendingCount() == 1 { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        fatalError("No fixture request")
    }
}
