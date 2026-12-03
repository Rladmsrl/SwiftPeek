import CoreMedia

enum LiveHandoffTimeline {
    /// A replacement starting this far after the last delivered frame is a short
    /// hold the clock walks through; further means a different timebase.
    static let maximumSpliceGapMS: Int64 = 300
    /// A replacement starting this far before is an overlap worth hiding; further
    /// back is treated as a different timebase.
    static let maximumSpliceOverlapMS: Int64 = 10_000

    /// Both streams can start their FLV timestamps at zero. Map the new keyframe
    /// after the last queued audio/video sample, without resetting the shared clock.
    static func continuationOffset(end: CMTime, clock: CMTime) -> CMTime {
        CMTimeMaximum(end, CMTimeAdd(clock, CMTime(seconds: 0.05, preferredTimescale: 1000)))
    }

    /// Connections to the same origin usually share FLV timestamps. When the
    /// replacement's first keyframe is close to the last delivered video
    /// timestamp, keep the old timeline: frames up to the returned cut are decoded
    /// without being shown, so the handoff neither repeats nor skips content.
    ///
    /// Rebased streams (every connection starting near zero) can look aligned by
    /// coincidence early on, so the old timeline must be absolute, and the
    /// replacement must already hold media past the cut or the picture would wait
    /// for the live edge. Returns nil when the timelines cannot be aligned.
    static func spliceCut(lastVideo: UInt32?, previousBase: UInt32?, replacementStart: UInt32?, replacementEnd: UInt32?,
                          minimumPlayableMS: Int64 = minimumSplicePlayableMS) -> UInt32? {
        guard let lastVideo, let previousBase, let replacementStart, let replacementEnd,
              Int64(previousBase) > maximumSpliceOverlapMS,
              replacementStart >= previousBase else { return nil }
        let lead = Int64(replacementStart) - Int64(lastVideo)
        guard lead <= maximumSpliceGapMS, lead >= -maximumSpliceOverlapMS,
              Int64(replacementEnd) - Int64(lastVideo) >= minimumPlayableMS else { return nil }
        return lastVideo
    }

    /// 主动健康换流时，候选流在同源重叠（splice）模式下应额外多缓冲的新媒体时长，
    /// 避免 3~4 秒重叠 GOP 消耗掉后，安全缓冲瞬间跌到 0.5 秒贴近实时边缘。
    static func desiredPostCutMS(oldBufferSeconds: Double) -> Int64 {
        let targetSeconds = min(2.5, max(1.0, oldBufferSeconds - 0.5))
        return max(minimumSplicePlayableMS, Int64(targetSeconds * 1000))
    }

    /// 主动换流准备期间判断同源候选流是否已攒够重叠之后的新媒体。
    /// 非同源流（后续走 append）直接返回 true，不阻塞准备流程。
    static func isReplacementPlayableAfterOverlap(
        lastVideo: UInt32?,
        previousBase: UInt32?,
        replacementStart: UInt32?,
        replacementEnd: UInt32?,
        oldBufferSeconds: Double,
        capacityLimited: Bool
    ) -> Bool {
        guard !capacityLimited,
              let lastVideo, let previousBase, let replacementStart, let replacementEnd,
              Int64(previousBase) > maximumSpliceOverlapMS,
              replacementStart >= previousBase else { return true }
        let lead = Int64(replacementStart) - Int64(lastVideo)
        // 仅当落在同源重叠窗口内才等待补足 cut 之后的新缓冲
        guard lead <= maximumSpliceGapMS, lead >= -maximumSpliceOverlapMS else { return true }
        return Int64(replacementEnd) - Int64(lastVideo) >= desiredPostCutMS(oldBufferSeconds: oldBufferSeconds)
    }

    /// Media the replacement must already hold beyond the cut.
    static let minimumSplicePlayableMS: Int64 = 500
}
