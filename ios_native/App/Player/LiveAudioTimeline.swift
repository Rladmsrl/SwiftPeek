import CoreMedia
import Foundation

/// 直播音频单调时间轴。
///
/// FLV 时间戳只有毫秒精度，而 AAC 每帧时长为 `1024 / sampleRate`（48kHz 为 21.333ms，
/// 44.1kHz 为 23.220ms）。正常播放时严格按帧长首尾相接推进，避免毫秒取整造成微小缝隙或重叠；
/// 当合成时间与容器时间偏离超过 `driftTolerance` 时：
/// - 合成时间落后（推流丢包/断档）：前跳到容器时间重新锚定；
/// - 合成时间超前（晶振偏差/封装时间戳偏慢/多包）：丢弃当前帧且不推进 `lastEnd`，
///   既不会向后跳入已排队音频产生爆音，也不会像 `max(container, lastEnd)` 那样永久单向锁死。
struct LiveAudioTimeline {
    enum Step: Equatable {
        /// 正常按帧长推进，或首帧锚定
        case emit(CMTime)
        /// 合成时间落后于容器时间超过容忍阈值，前跳重锚
        case reanchoredForward(pts: CMTime, gapSeconds: TimeInterval)
        /// 合成时间超前于容器时间超过容忍阈值，丢弃该帧以平滑收敛
        case droppedAhead(aheadSeconds: TimeInterval)
    }

    static let defaultDriftTolerance: TimeInterval = 0.08

    var sampleRate: Double = 44100
    var driftTolerance: TimeInterval = defaultDriftTolerance
    private(set) var anchor: CMTime?
    private(set) var framesQueued: Int64 = 0
    private(set) var lastContainerPTS: CMTime?
    /// 上一已产出音频样本的结束 PTS（不含被丢弃帧）
    private(set) var lastEnd: CMTime?

    var frameDuration: CMTime {
        CMTime(value: 1024, timescale: CMTimeScale(max(1, sampleRate)))
    }

    mutating func reset(preservingFloor: Bool = false) {
        let floor = preservingFloor ? lastEnd : nil
        anchor = nil
        framesQueued = 0
        lastContainerPTS = nil
        lastEnd = floor
    }

    /// 供 `append` 模式换流或时间轴重启继承旧连接的音频终点下限，
    /// 避免新连接开头的负偏移交错音频回退到旧音频区间造成重叠爆音。
    mutating func preserveFloor(from previousEnd: CMTime?) {
        reset(preservingFloor: false)
        lastEnd = previousEnd
    }

    mutating func next(containerPTS container: CMTime) -> Step {
        lastContainerPTS = container
        let scale = CMTimeScale(max(1, sampleRate))
        let duration = CMTime(value: 1024, timescale: scale)

        if let anchor {
            let candidate = CMTimeAdd(anchor, CMTime(value: framesQueued * 1024, timescale: scale))
            let diff = CMTimeSubtract(candidate, container).seconds
            if abs(diff) <= driftTolerance {
                framesQueued += 1
                lastEnd = CMTimeAdd(candidate, duration)
                return .emit(candidate)
            }
            if diff > driftTolerance {
                // 合成时间超前过多：丢弃本帧，保持 anchor/framesQueued/lastEnd 不动。
                // 后续帧的容器时间继续前进，偏差会按每帧 ~21~23ms 收敛回容忍区间，零重叠。
                return .droppedAhead(aheadSeconds: diff)
            }
            let anchored = lastEnd.map { CMTimeMaximum(container, $0) } ?? container
            let gap = lastEnd.map { max(0, CMTimeSubtract(anchored, $0).seconds) } ?? 0
            self.anchor = anchored
            framesQueued = 1
            lastEnd = CMTimeAdd(anchored, duration)
            return .reanchoredForward(pts: anchored, gapSeconds: gap)
        }

        if let floor = lastEnd {
            let ahead = CMTimeSubtract(floor, container).seconds
            if ahead > driftTolerance {
                return .droppedAhead(aheadSeconds: ahead)
            }
            let anchored = CMTimeMaximum(container, floor)
            anchor = anchored
            framesQueued = 1
            lastEnd = CMTimeAdd(anchored, duration)
            return .emit(anchored)
        }

        anchor = container
        framesQueued = 1
        lastEnd = CMTimeAdd(container, duration)
        return .emit(container)
    }
}

/// 直播实时边缘的音频欠载与排空判定。
///
/// 将音频排空点与视频 B 帧超前 PTS 分离，避免音频已经播空、持续迟到丢帧时，
/// 仍被视频 PTS 掩盖而无法触发暂停补缓冲（refill）。
struct LiveAudioDrainDetector {
    /// 连续落到播放时钟之后的音频帧数达到该阈值才判定为实时边缘欠载
    static let lateStreakThreshold = 5
    /// 单帧结束时间落后播放时钟超过该值才记为迟到
    static let lateToleranceSeconds: TimeInterval = 0.02
    /// 只有压缩缓冲也已见底时才由迟到帧触发补缓冲，避免缓冲充足时误暂停
    static let lowBufferSeconds: Double = 0.35
    /// 起播或刚恢复时钟后的宽限期，避免首帧对齐抖动误触发
    static let resumeGraceSeconds: TimeInterval = 1.0

    private(set) var lateStreak = 0

    mutating func reset() {
        lateStreak = 0
    }

    /// 记录一帧即将入队的音频相对当前时钟的超前/落后情况。
    /// 返回 `true` 表示音频已持续落到时钟之后且缓冲见底，需要暂停补缓冲。
    mutating func recordAudioFrame(
        endPTS: CMTime,
        clock: CMTime,
        bufferedSeconds: Double,
        pendingAudioCount: Int,
        sinceClockResume: TimeInterval
    ) -> Bool {
        guard endPTS.isValid, clock.isValid, endPTS.isNumeric, clock.isNumeric else { return false }
        let lead = CMTimeSubtract(endPTS, clock).seconds
        if lead < -Self.lateToleranceSeconds {
            lateStreak += 1
        } else {
            lateStreak = 0
        }
        guard sinceClockResume >= Self.resumeGraceSeconds,
              pendingAudioCount == 0,
              bufferedSeconds < Self.lowBufferSeconds,
              lateStreak >= Self.lateStreakThreshold else {
            return false
        }
        lateStreak = 0
        return true
    }

    /// 计算排空暂停的目标终点：优先以音频终点为准，避免视频 B 帧 PTS 掩盖音频播空；
    /// 无音频流时回落到视频/综合终点。
    static func drainTarget(audioEnd: CMTime?, fallbackEnd: CMTime) -> CMTime {
        if let audioEnd, audioEnd.isValid, audioEnd.isNumeric, CMTimeCompare(audioEnd, .zero) > 0 {
            return audioEnd
        }
        return fallbackEnd
    }
}

/// 渲染器真实卡死判定（替代盲目的墙钟超时）。
///
/// macOS 上 `AVSampleBufferVideoRenderer` 的内部高/低水位为 `HWM = 2.0s / LWM = 1.0s`，
/// 满队列后正常播放回落到低水位本身就需要 `1.0 ~ 1.5s+`（恢复首帧超前更多时甚至 >2s）。
/// 只要渲染器队列里仍有未播完的未来帧（`lastQueuedEnd > clock + margin`），
/// `!isReadyForMoreMediaData` 是完全健康的背压，绝不能误判卡死并 flush。
/// 只有时钟已经播到最后送入帧附近/之后、渲染器本该排空却依然拒收超过 `timeout`，才判定为真卡死。
struct LiveRendererStallDetector {
    /// 渲染器内仍有超过该时长的未来未播媒体时，一律视为健康背压而非卡死
    static let healthyQueuedMarginSeconds: TimeInterval = 0.15
    /// 渲染器本该已播空却仍持续 `!isReadyForMoreMediaData` 超过该时长才触发恢复
    static let defaultTimeout: TimeInterval = 1.5

    var timeout: TimeInterval = defaultTimeout
    private(set) var blockedSince: TimeInterval?

    mutating func reset() {
        blockedSince = nil
    }

    /// 检查当前是否构成真实卡死。
    /// - Parameters:
    ///   - isReady: 渲染器当前 `isReadyForMoreMediaData`
    ///   - hasPending: 消费侧是否有待送样本
    ///   - clock: 同步器当前时间
    ///   - lastQueuedEnd: 已真正送入该渲染器的最后一帧结束 PTS
    ///   - now: 当前单调时间（`systemUptime`）
    mutating func evaluate(
        isReady: Bool,
        hasPending: Bool,
        clock: CMTime,
        lastQueuedEnd: CMTime?,
        now: TimeInterval
    ) -> Bool {
        guard hasPending, !isReady else {
            blockedSince = nil
            return false
        }
        if let lastQueuedEnd, lastQueuedEnd.isValid, lastQueuedEnd.isNumeric,
           clock.isValid, clock.isNumeric {
            let remaining = CMTimeSubtract(lastQueuedEnd, clock).seconds
            if remaining > Self.healthyQueuedMarginSeconds {
                // 渲染器里还有充足的未来未播帧：纯属正常的 HWM→LWM 迟滞，不是卡死
                blockedSince = nil
                return false
            }
        }
        let since = blockedSince ?? now
        blockedSince = since
        return now - since >= timeout
    }
}

/// 视频输出暂停（macOS 窗口遮挡 / iOS 后台纯音频）期间的音频超前限流器。
///
/// macOS 的 `AVSampleBufferAudioRenderer` 可接收容量远超视频渲染器；若暂停视频时
/// 不限制音频超前量，会把 `LiveTagBuffer` 里的数秒缓冲瞬间抽空并把视频全丢掉，
/// 切回前台时下一个关键帧的 PTS 会落在当前时钟 5~8 秒之后，导致画面长时间定格。
/// 将音频队列控制在略高于时钟的安全水位，既保障不断音，又把其余压缩数据留在缓冲里。
struct LiveSuspendedAudioPacer {
    /// 视频暂停时允许音频队列领先同步器时钟的上限（低于视频渲染器 2.0s HWM，切回后可一次排空）
    static let maxLeadSeconds: TimeInterval = 1.5

    static func shouldAcceptMoreTags(
        audioQueuedEnd: CMTime?,
        clock: CMTime,
        rate: Float,
        maxLead: TimeInterval = maxLeadSeconds
    ) -> Bool {
        guard rate > 0,
              let audioQueuedEnd,
              audioQueuedEnd.isValid, audioQueuedEnd.isNumeric,
              clock.isValid, clock.isNumeric else {
            return true
        }
        return CMTimeSubtract(audioQueuedEnd, clock).seconds < maxLead
    }
}

/// 压缩态最近单个 GOP 缓存（仅保存最近关键帧及后续压缩帧，不解码、不存像素）。
///
/// 窗口被遮挡或切后台暂停视频渲染期间，音频仍在推进；切回前台时先 flush 视频渲染器，
/// 再把本缓存从最近关键帧重放：早于当前时钟的帧标记为 `decodeOnly` 建立参考帧，
/// 不早于时钟的帧正常显示，从而免去等待下一个 2~4 秒关键帧的画面定格。
struct LiveVideoGOPCache<Frame> {
    static var defaultMaxFrames: Int { 300 }
    static var defaultMaxBytes: Int { 6 * 1024 * 1024 }

    let maxFrames: Int
    let maxBytes: Int
    private var frames: [Frame] = []
    private(set) var totalBytes = 0
    private var valid = false

    init(maxFrames: Int = 300, maxBytes: Int = 6 * 1024 * 1024) {
        self.maxFrames = max(1, maxFrames)
        self.maxBytes = max(1, maxBytes)
    }

    var isEmpty: Bool { !valid || frames.isEmpty }
    var count: Int { valid ? frames.count : 0 }

    mutating func clear() {
        frames.removeAll(keepingCapacity: true)
        totalBytes = 0
        valid = false
    }

    mutating func record(_ frame: Frame, isKeyframe: Bool, bytes: Int) {
        if isKeyframe {
            frames.removeAll(keepingCapacity: true)
            totalBytes = 0
            guard bytes <= maxBytes else {
                valid = false
                return
            }
            frames.append(frame)
            totalBytes = bytes
            valid = true
            return
        }
        guard valid else { return }
        guard frames.count + 1 <= maxFrames, totalBytes + bytes <= maxBytes else {
            clear()
            return
        }
        frames.append(frame)
        totalBytes += bytes
    }

    /// 按当前播放时钟生成恢复队列：早于 `clock` 的帧转成只解码参考帧，不早于 `clock` 的保持可显示。
    func replayFrames(
        clock: CMTime,
        pts: (Frame) -> CMTime,
        markDecodeOnly: (Frame) -> Frame
    ) -> [Frame] {
        guard valid, !frames.isEmpty else { return [] }
        let clockValid = clock.isValid && clock.isNumeric
        return frames.map { frame in
            let framePTS = pts(frame)
            if clockValid, framePTS.isValid, framePTS.isNumeric, CMTimeCompare(framePTS, clock) < 0 {
                return markDecodeOnly(frame)
            }
            return frame
        }
    }
}
