import Foundation
import SimpleLiveKit

/// Use CDN identities, never signed URLs or positions from an earlier response.
struct LiveLineSelection: Equatable, Sendable {
    let ids: [String]
    let current: String
}

enum LiveStreamRequest: Sendable {
    case renew
    case rotate(target: String?)
    /// Resolve candidates in one batch. Only the winner can be committed.
    case probe([String])

    var isProbe: Bool {
        if case .probe = self { return true }
        return false
    }

    var target: String? {
        if case .rotate(let id) = self { return id }
        return nil
    }
}

struct PreparedPlaybackStream: Sendable {
    let stream: LivePlayURL
    let lineIndex: Int
    let qualityName: String
    var url: String { stream.urls[lineIndex] }
    /// The merged table can also contain old tickets. Never probe those.
    var probeLineIDs: [String] = []

    func candidate(_ id: String) -> PreparedPlaybackStream? {
        guard probeLineIDs.contains(id), let index = stream.lineIDs.firstIndex(of: id),
              stream.urls.indices.contains(index), index != lineIndex else { return nil }
        return PreparedPlaybackStream(stream: stream, lineIndex: index, qualityName: qualityName)
    }
}

/// 后台续流已通过两次有效房间状态查询确认主播下播/轮播，播放器应终止重试而非继续空转 60 秒。
struct LiveStreamOfflineError: LocalizedError, Sendable {
    let reason: String
    var errorDescription: String? { reason }
}
