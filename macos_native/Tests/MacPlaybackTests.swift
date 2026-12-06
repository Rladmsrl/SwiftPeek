import Foundation
import Testing
@testable import SwiftPeek

@Suite("Mac 链接入口")
struct MacRoomLinkTests {
    @Test("识别房间号、网页和深链", arguments: [" 74751 ", "https://www.douyu.com/74751?from=search", "douyu://room/74751", "simplelive://room/74751", "https://m.douyu.com/74751/", "douyu:74751", "douyu://74751"])
    func acceptsRoom(_ input: String) { #expect(MacRoomLink.roomID(input) == "74751") }

    @Test("搜索词和不可信链接不作为房间号", arguments: ["主播名字", "https://douyu.com.evil.example/123", "https://example.com/123", "file:///123", "simplelive://wrong/123", "https://www.douyu.com/", "https://www.douyu.com/123/456", "", "simplelive://open?rid=74751&from=2", "douyu:abc"])
    func rejectsInvalid(_ input: String) { #expect(MacRoomLink.roomID(input) == nil) }
}

@Suite("Mac 共享 FLV 管线")
struct FLVTransportTests {
    // An FLV header followed by one AVC tag, split at every byte boundary.
    private let stream: [UInt8] = [0x46, 0x4c, 0x56, 1, 1, 0, 0, 0, 9, 0, 0, 0, 0,
                                   9, 0, 0, 5, 0, 0, 42, 1, 0, 0, 0,
                                   0x17, 1, 0, 0, 0, 0, 0, 0, 16]
    @Test("任意网络分块边界不丢帧")
    func chunkBoundaries() throws {
        for split in 1..<stream.count {
            var parser = FLVParser()
            parser.append(Data(stream.prefix(split)))
            #expect(try parser.nextTag() == nil)
            parser.append(Data(stream.dropFirst(split)))
            let parsed = try parser.nextTag()
            let tag = try #require(parsed)
            #expect(tag.type == .video)
            #expect(tag.timestamp == 0x0100002a)
            #expect(tag.payload == Data([0x17, 1, 0, 0, 0]))
            #expect(try parser.nextTag() == nil)
        }
    }

    @Test("CDN 错误页面被识别为非 FLV")
    func errorPage() {
        var parser = FLVParser()
        parser.append(Data("<html>expired ticket</html>".utf8))
        #expect(throws: LivePlayerError.self) { try parser.nextTag() }
    }
}

@Suite("Mac 播放防息屏")
struct MacDisplaySleepTests {
    @Test("仅在可见播放或缓冲状态下阻止显示器休眠")
    func liveDisplaySleepPolicy() {
        #expect(FLVLivePlayer.shouldPreventDisplaySleep(for: .playing, videoOutputSuspended: false))
        #expect(FLVLivePlayer.shouldPreventDisplaySleep(for: .buffering, videoOutputSuspended: false))
        #expect(!FLVLivePlayer.shouldPreventDisplaySleep(for: .playing, videoOutputSuspended: true))
        #expect(!FLVLivePlayer.shouldPreventDisplaySleep(for: .buffering, videoOutputSuspended: true))
        #expect(!FLVLivePlayer.shouldPreventDisplaySleep(for: .idle, videoOutputSuspended: false))
        #expect(!FLVLivePlayer.shouldPreventDisplaySleep(for: .connecting, videoOutputSuspended: false))
        #expect(!FLVLivePlayer.shouldPreventDisplaySleep(for: .reconnecting(attempt: 1), videoOutputSuspended: false))
        #expect(!FLVLivePlayer.shouldPreventDisplaySleep(for: .waitingForNetwork, videoOutputSuspended: false))
        #expect(!FLVLivePlayer.shouldPreventDisplaySleep(for: .failed("offline"), videoOutputSuspended: false))
    }

    @Test("直播播放器状态与可见性切换时正确申请和释放防息屏断言")
    @MainActor
    func liveDisplaySleepAssertionLifecycle() {
        let player = FLVLivePlayer()
        #expect(!player.isPreventingDisplaySleep)

        player.state = .connecting
        #expect(!player.isPreventingDisplaySleep)

        player.state = .buffering
        #expect(player.isPreventingDisplaySleep)

        player.state = .playing
        #expect(player.isPreventingDisplaySleep)

        player.isVideoOutputSuspended = true
        #expect(!player.isPreventingDisplaySleep)

        player.isVideoOutputSuspended = false
        #expect(player.isPreventingDisplaySleep)

        player.state = .waitingForNetwork
        #expect(!player.isPreventingDisplaySleep)

        player.state = .playing
        #expect(player.isPreventingDisplaySleep)

        player.stop()
        #expect(!player.isPreventingDisplaySleep)
    }

    @Test("录像播放器在可见时默认开启防息屏，遮挡时释放")
    @MainActor
    func replayDisplaySleepPolicy() {
        let replay = ReplayPlayer()
        #expect(replay.player.preventsDisplaySleepDuringVideoPlayback)

        replay.isWindowOccluded = true
        #expect(!replay.player.preventsDisplaySleepDuringVideoPlayback)

        replay.isWindowOccluded = false
        #expect(replay.player.preventsDisplaySleepDuringVideoPlayback)
        replay.shutdown()
    }
}
