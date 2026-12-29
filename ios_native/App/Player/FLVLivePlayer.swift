import AVFoundation
import CoreMedia
import Observation
import SwiftUI
import SimpleLiveKit
#if os(macOS)
import AppKit
#endif

/// 纯 Apple 框架实现的 HTTP-FLV 直播播放器。
///
/// 背景：斗鱼只下发 HTTP-FLV（`xxx.flv?wsAuth=...`），AVPlayer 完全不支持该容器，
/// 因此不能直接用 AVPlayer / AVPlayerItem。
///
/// 这里自己完成 FLV 解复用，把 H.264 NALU 与 AAC 帧封装成 CMSampleBuffer，
/// 交给 AVSampleBufferDisplayLayer（VideoToolbox 硬解）与 AVSampleBufferAudioRenderer，
/// 由 AVSampleBufferRenderSynchronizer 统一音视频时钟。
///
/// 相比引入 FFmpeg（KSPlayer / ijkplayer）的收益：无 LGPL/GPL 授权问题、
/// 不增加数百 MB 二进制、全程硬解省电。代价是只覆盖 H.264 + AAC，
/// 遇到 HEVC 流需要另行扩展。
@Observable
final class FLVLivePlayer {
    enum State: Equatable {
        case idle
        case connecting
        case buffering
        case playing
        /// 连接中断，正在自动重连。`attempt` 从 1 开始，仅用于提示文案。
        case reconnecting(attempt: Int)
        /// 设备没有可用网络。缓冲播完后停在这里，网络恢复立刻续播，不消耗重连预算。
        case waitingForNetwork
        case failed(String)
    }

    /// 一次拉流尝试的结束原因，决定后续是重试、换地址还是放弃。
    private enum Recovery {
        /// 瞬时中断，同一地址重试即可
        case retrySameURL(reason: String)
        /// 地址或时效票已失效，必须重新取流地址
        case needFreshURL(reason: String)
        /// 重试没有意义（编解码不支持等）
        case giveUp(reason: String)
        /// 用户主动停止
        case cancelled
    }

    // MARK: 可观察状态

    var state: State = .idle {
        didSet {
            if state != oldValue {
                LiveDiagnostics.record("player.state", fields: ["player": diagnosticID, "state": String(describing: state)])
                #if os(macOS)
                syncDisplaySleepActivity(state: state)
                #endif
            }
        }
    }
    #if os(macOS)
    /// The display layer has exactly one geometry owner at a time.
    var isInFloatingWindow = false
    /// 播放期间禁用 macOS App Nap，避免切后台听直播或长时间不操作时定时器与网络回调被系统合并节流；
    /// 画面可见且处于播放/缓冲状态时额外阻止显示器休眠，避免看直播时自动息屏锁屏。
    @ObservationIgnored private let activityLock = NSLock()
    @ObservationIgnored private var playbackActivity: (any NSObjectProtocol)?
    @ObservationIgnored private var displaySleepActivity: (any NSObjectProtocol)?
    @ObservationIgnored private var _statePreventsDisplaySleep = false
    @ObservationIgnored private var _videoOutputSuspendedForSleep = false
    #endif
    let diagnosticID = UUID().uuidString
    private let audioSessionOwner = UUID()
    var videoSize: CGSize?
    @ObservationIgnored private let statsLock = NSLock()
    @ObservationIgnored private var _receivedBytes = 0
    @ObservationIgnored private var _bufferedSeconds: Double = 0
    @ObservationIgnored private var _bufferedBytes = 0
    @ObservationIgnored private var _isRenewingStream = false
    @ObservationIgnored private var _resyncCount = 0
    @ObservationIgnored private var _videoRecoverCount = 0
    @ObservationIgnored private var _audioDropCount = 0
    @ObservationIgnored private var _audioDriftDropCount = 0
    @ObservationIgnored private var _audioDriftJumpCount = 0
    @ObservationIgnored private var _audioAutoFlushCount = 0
    @ObservationIgnored private var _lastAudioEndSeconds: Double?
    @ObservationIgnored private var _lastVideoEndSeconds: Double?
    var receivedBytes: Int {
        statsLock.lock()
        defer { statsLock.unlock() }
        return _receivedBytes
    }
    var bufferedSeconds: Double {
        statsLock.lock()
        defer { statsLock.unlock() }
        return _bufferedSeconds
    }
    var bufferedBytes: Int {
        statsLock.lock()
        defer { statsLock.unlock() }
        return _bufferedBytes
    }
    var isRenewingStream: Bool {
        statsLock.lock()
        defer { statsLock.unlock() }
        return _isRenewingStream
    }
    @ObservationIgnored var onPrepareStream: (@MainActor (LiveStreamRequest) async throws -> PreparedPlaybackStream)?
    @ObservationIgnored var onSmartLines: (@MainActor () -> LiveLineSelection?)?
    @ObservationIgnored var onCommitStream: (@MainActor (PreparedPlaybackStream) -> Void)?
    /// 带宽跟不上码率、短时间内反复卡顿时调用，由房间层决定是否降清晰度。
    @ObservationIgnored var onSustainedUnderrun: (@MainActor () -> Void)?
    /// 音频输出设备断开（例如拔出耳机 / 蓝牙断开）时回调；未设置则自动停止播放。
    @ObservationIgnored var onAudioRouteLost: (@MainActor () -> Void)?
    /// iOS 后台纯音频（非画中画）时暂停向视频渲染层入队，避免系统收回硬解管线后反复 resync。
    @ObservationIgnored private let videoOutputLock = NSLock()
    @ObservationIgnored private var _isVideoOutputSuspended = false
    var isVideoOutputSuspended: Bool {
        get {
            videoOutputLock.lock()
            defer { videoOutputLock.unlock() }
            return _isVideoOutputSuspended
        }
        set {
            videoOutputLock.lock()
            let changed = _isVideoOutputSuspended != newValue
            _isVideoOutputSuspended = newValue
            videoOutputLock.unlock()
            #if os(macOS)
            if changed {
                syncDisplaySleepActivity(videoOutputSuspended: newValue)
            }
            #endif
        }
    }
    var isMuted = false {
        didSet { audioRenderer.isMuted = isMuted }
    }

    /// 播放器音量 0...1。
    ///
    /// 走渲染器自身音量，而不是去改系统音量：后者在 iOS 上没有公开可写 API，
    /// 社区惯用的 MPVolumeView 隐藏 slider 依赖私有视图层级，不可靠。
    var volume: Double = 1.0 {
        didSet {
            let clamped = min(max(volume, 0), 1)
            if clamped != volume {
                volume = clamped  // 触发再次 didSet，下一轮写入渲染器
                return
            }
            audioRenderer.volume = Float(clamped)
        }
    }

    /// 画面填充模式。全屏下允许在「适应」与「填充」之间切换。
    var videoGravity: AVLayerVideoGravity = .resizeAspect {
        didSet { displayLayer.videoGravity = videoGravity }
    }

    // MARK: 渲染管线

    /// 可从任意线程 enqueue，我们的解复用循环是串行的
    let displayLayer = AVSampleBufferDisplayLayer()
    #if os(iOS)
    @ObservationIgnored let pipFrames = PiPLiveFrameSource()
    func pictureInPictureFrame() -> CVPixelBuffer? { pipFrames.frame(at: synchronizer.currentTime()) }
    func synchronizerTimeAndRate() -> (CMTime, Float) { (synchronizer.currentTime(), synchronizer.rate) }
    #endif
    let audioRenderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    @ObservationIgnored private let audioResetLock = NSLock()
    @ObservationIgnored private var audioNeedsReset = false
    @ObservationIgnored private var audioFlushObserver: (any NSObjectProtocol)?

    /// iOS 18 起图层自身的 enqueue/flush/status 均已废弃，
    /// 统一改用 displayLayer.sampleBufferRenderer
    private var videoRenderer: AVSampleBufferVideoRenderer { displayLayer.sampleBufferRenderer }

    @ObservationIgnored private var streamTask: Task<Void, Never>?
    /// 当前这次拉流。stop() 要能立刻掐掉 socket，不能干等下一个数据块。
    @ObservationIgnored private let streamLock = NSLock()
    @ObservationIgnored private var activeStream: HTTPChunkStream?
    /// 渲染器背压事件队列：用 requestMediaDataWhenReady 替代 20ms 轮询。
    @ObservationIgnored private let readyQueue = DispatchQueue(label: "com.simplelive.player.ready", qos: .userInitiated)

    // MARK: 自动重连
    //
    // 直播断流在手机上是常态：切 WiFi / 蜂窝、基站切换、CDN 节点轮换都会断。
    // 分两层处理：
    //   1. 本类内部用同一地址快速重试，覆盖瞬时的连接中断；
    //   2. 同址重试用尽后回调 onNeedsFreshStream，由房间层重新取流——
    //      斗鱼 FLV 地址带 wsAuth 时效票，票据过期后同址重试永远不会成功，
    //      而播放器本身不认识站点，拿不到新地址。

    /// 由房间层注入：同址重试用尽时调用，实现方需重新取流并调用 `resume(url:headers:)`
    @ObservationIgnored var onNeedsFreshStream: (@MainActor () -> Void)?

    /// 仅稳定播放 30 秒或用户主动重新播放时重置，不因首帧到达清零。
    @ObservationIgnored @MainActor private var recoveryPolicy = PlaybackRecoveryPolicy()

    @ObservationIgnored private let generationGate = PlaybackGenerationGate()
    @ObservationIgnored @MainActor private let flushQueue = PlaybackFlushQueue()

    /// Confined to one pull task. MainActor helpers only access it while that task
    /// is suspended awaiting them; teardown never touches an old decode context.
    private final class DecodeContext {
        struct PendingVideo {
            let avcc: Data
            let format: CMVideoFormatDescription
            let pts: CMTime
            let dts: CMTime
            let timestamp: UInt32
            let isKeyframe: Bool
            let displayable: Bool
            var bytes: Int { avcc.count }

            func asDecodeOnly() -> PendingVideo {
                guard displayable else { return self }
                return PendingVideo(
                    avcc: avcc,
                    format: format,
                    pts: pts,
                    dts: dts,
                    timestamp: timestamp,
                    isKeyframe: isKeyframe,
                    displayable: false
                )
            }
        }

        struct PendingAudio {
            let frame: Data
            let format: CMAudioFormatDescription
            let timestamp: UInt32
            let containerPTS: CMTime
            let sampleRate: Double
        }

        var videoFormat: CMVideoFormatDescription?
        var audioFormat: CMAudioFormatDescription?
        /// 音频时间轴：严格按 `1024 / sampleRate` 首尾相接推进，超前丢帧收敛、落后前跳重锚。
        var audioTimeline = LiveAudioTimeline()
        /// 实时边缘音频迟到/排空检测器
        var drainDetector = LiveAudioDrainDetector()
        /// 首个 tag 时间戳，用于把直播流时间轴重置到 0
        var timestampBase: UInt32?
        var didStartClock = false
        var didReceiveKeyframe = false
        var continuous = false
        var clockNeedsResume = false
        var clockResumedAt: TimeInterval = 0
        var timeOffset: CMTime = .zero
        var lastQueuedEnd: CMTime = .zero
        /// 已真正入队音频渲染器的结束时间，供排空与卡死判定优先采用，避免被视频 B 帧超前 PTS 掩盖
        var lastAudioQueuedEnd: CMTime?
        /// 已真正入队视频渲染器的最后可显示帧结束时间，供渲染器真实卡死判定使用（不误杀 HWM→LWM 健康迟滞）
        var lastVideoQueuedEnd: CMTime?
        /// 最近解析的音视频 tag 原始时间戳（用于同连接内时间轴回退检测）
        var lastVideoTimestamp: UInt32?
        var lastAudioTimestamp: UInt32?
        /// 已真正送入各自渲染器的最后时间戳，换流拼接时以此对齐，避免受未入队 pending 缓冲干扰
        var lastEnqueuedVideoTimestamp: UInt32?
        var lastEnqueuedAudioTimestamp: UInt32?
        /// 续接同源新连接时，不超过该时间戳的视频只解码不显示（旧连接已经播过）
        var decodeOnlyThrough: UInt32?
        /// 同理，不超过该时间戳的音频直接丢弃
        var dropAudioThrough: UInt32?
        var consecutiveAudioDrops = 0
        /// 渲染器失败后刷掉了参考帧：下一个关键帧之前的视频都解不出来，直接丢弃
        var needsSyncSample = false
        /// 同一连接内时间戳大幅回退（推流端重启）：等下一个关键帧，在它上面重新建立时间映射
        var awaitingRebase = false
        /// 时间轴重启后短时间内过滤残留的旧时间轴高时间戳交错音频包
        var preRebaseWatermark: UInt32?
        var postRebaseAudioCount = 0
        /// 音视频解耦待投递队列：视频渲染器短暂满载或处理 splice 重叠帧时，不阻塞音频提前灌满
        var pendingVideo: [PendingVideo] = []
        var pendingVideoCursor = 0
        var pendingVideoBytes = 0
        var pendingAudio: [PendingAudio] = []
        var pendingAudioCursor = 0
        /// 渲染器真实卡死检测器（校验渲染器内仍有未来帧时不误判）
        var videoStallDetector = LiveRendererStallDetector()
        var audioStallDetector = LiveRendererStallDetector()
        /// 记录上一轮视频输出是否处于暂停态，恢复时先 flush 并重放最近 GOP 避免定格等关键帧
        var videoWasSuspended = false
        /// 压缩态最近单 GOP 缓存，用于切回窗口/前台时零等待重建解码参考帧
        var recentVideoGOP = LiveVideoGOPCache<PendingVideo>()
        /// 漂移诊断限频时间戳
        var lastDriftLogAt: TimeInterval = 0

        var pendingVideoCount: Int { pendingVideo.count - pendingVideoCursor }
        var pendingAudioCount: Int { pendingAudio.count - pendingAudioCursor }

        func appendPendingVideo(_ item: PendingVideo) {
            pendingVideo.append(item)
            pendingVideoBytes += item.bytes
        }

        func peekPendingVideo() -> PendingVideo? {
            guard pendingVideoCursor < pendingVideo.count else { return nil }
            return pendingVideo[pendingVideoCursor]
        }

        @discardableResult
        func popPendingVideo() -> PendingVideo? {
            guard pendingVideoCursor < pendingVideo.count else { return nil }
            let item = pendingVideo[pendingVideoCursor]
            pendingVideoCursor += 1
            pendingVideoBytes -= item.bytes
            if pendingVideoCursor >= 64 || pendingVideoCursor == pendingVideo.count {
                pendingVideo.removeFirst(pendingVideoCursor)
                pendingVideoCursor = 0
            }
            return item
        }

        func clearPendingVideo() {
            pendingVideo.removeAll(keepingCapacity: true)
            pendingVideoCursor = 0
            pendingVideoBytes = 0
        }

        func prependPendingVideo(_ items: [PendingVideo]) {
            guard !items.isEmpty else { return }
            let tail: ArraySlice<PendingVideo> = pendingVideoCursor < pendingVideo.count
                ? pendingVideo[pendingVideoCursor...]
                : []
            var combined: [PendingVideo] = []
            combined.reserveCapacity(items.count + tail.count)
            combined.append(contentsOf: items)
            combined.append(contentsOf: tail)
            pendingVideo = combined
            pendingVideoCursor = 0
            pendingVideoBytes = combined.reduce(0) { $0 + $1.bytes }
        }

        func appendPendingAudio(_ item: PendingAudio) {
            pendingAudio.append(item)
        }

        func peekPendingAudio() -> PendingAudio? {
            guard pendingAudioCursor < pendingAudio.count else { return nil }
            return pendingAudio[pendingAudioCursor]
        }

        @discardableResult
        func popPendingAudio() -> PendingAudio? {
            guard pendingAudioCursor < pendingAudio.count else { return nil }
            let item = pendingAudio[pendingAudioCursor]
            pendingAudioCursor += 1
            if pendingAudioCursor >= 64 || pendingAudioCursor == pendingAudio.count {
                pendingAudio.removeFirst(pendingAudioCursor)
                pendingAudioCursor = 0
            }
            return item
        }

        func clearPendingAudio() {
            pendingAudio.removeAll(keepingCapacity: true)
            pendingAudioCursor = 0
        }

        func resetAudioTimeline(preservingFloor: Bool = false) {
            audioTimeline.reset(preservingFloor: preservingFloor)
            drainDetector.reset()
        }

        /// 新连接与旧连接时间戳同源：沿用旧的时间映射和已入队音频节拍，
        /// 重叠部分只解码不显示，换流既不重复也不跳内容。
        func continueTimeline(from previous: DecodeContext, decodeOnlyThrough cut: UInt32) {
            timestampBase = previous.timestampBase
            timeOffset = previous.timeOffset
            lastQueuedEnd = previous.lastQueuedEnd
            lastAudioQueuedEnd = previous.lastAudioQueuedEnd
            lastVideoQueuedEnd = previous.lastVideoQueuedEnd
            lastEnqueuedVideoTimestamp = previous.lastEnqueuedVideoTimestamp
            lastEnqueuedAudioTimestamp = previous.lastEnqueuedAudioTimestamp
            clockResumedAt = previous.clockResumedAt
            decodeOnlyThrough = cut
            dropAudioThrough = previous.lastEnqueuedAudioTimestamp ?? previous.lastAudioTimestamp ?? cut
            audioFormat = previous.audioFormat
            audioTimeline = previous.audioTimeline
            drainDetector = previous.drainDetector
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        !Task.isCancelled && generationGate.isCurrent(generation)
    }

    private static let timescale: CMTimeScale = 1000
    /// Generated audio time may differ from the container by rounding, never by this much.
    static let audioDriftTolerance: TimeInterval = LiveAudioTimeline.defaultDriftTolerance
    /// A DTS step further back than this on one connection is a new timeline, not jitter.
    static let timelineRestartMS: Int64 = 1000
    /// 音视频解耦待投递队列上限：足以吸收音视频水位差，同时把多余缓冲留在 LiveTagBuffer 中，
    /// 避免把压缩缓冲抽成 0s 或让视频与时钟拉开过大时间差。
    private static let maxPendingVideoCount = 90
    private static let maxPendingVideoBytes = 4 * 1024 * 1024
    private static let maxSplicePendingVideoCount = 360
    private static let maxSplicePendingVideoBytes = 10 * 1024 * 1024
    private static let maxPendingAudioCount = 48

    init() {
        displayLayer.videoGravity = .resizeAspect
        // 直播恒为 1 倍速。默认的 timeDomain 算法会做时域拉伸，
        // 真机上会把微小的时间误差放大成爆音和卡顿；varispeed 在 1 倍速是直通。
        audioRenderer.audioTimePitchAlgorithm = .varispeed
        // 这个开关为 true 时，要等音视频都“缓冲够了”时钟才真正跑。
        // 直播 CDN 会先突发一两秒数据，视频队列先满、时钟仍是 0，排空不了，
        // 只能 resync，画面就停在第一帧直到下一个关键帧——开播卡几秒就是这个。
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        synchronizer.addRenderer(displayLayer.sampleBufferRenderer)
        synchronizer.addRenderer(audioRenderer)
        audioFlushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: audioRenderer,
            queue: nil
        ) { [weak self] note in
            let flushTime = (note.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue
            self?.handleAudioAutoFlushed(flushTime: flushTime)
        }
    }

    /// 兜底：视图被销毁而没走到 stop() 时（例如深链直接替换了房间），
    /// 至少要把拉流任务取消，不能留一个还在下行的孤儿播放器。
    deinit {
        if let audioFlushObserver { NotificationCenter.default.removeObserver(audioFlushObserver) }
        cancelActiveStream()
        streamTask?.cancel()
        #if os(macOS)
        endPlaybackActivity()
        #endif
        #if os(iOS)
        let owner = audioSessionOwner
        Task { @MainActor in PlaybackAudioSession.shared.release(owner) }
        #endif
    }

    /// 是否正在拉流、播放或重连。用于避免重复 start——
    /// 切 Tab 回来时 `.task` 会重跑一次，重连过程中也不该被打断重来。
    var isActive: Bool {
        switch state {
        case .playing, .buffering, .connecting, .reconnecting, .waitingForNetwork: return true
        case .idle, .failed: return false
        }
    }

    /// 是否正在自动重连，供 UI 决定显示重连提示而不是错误页。
    var isReconnecting: Bool {
        if case .reconnecting = state { return true }
        return false
    }

    // MARK: - 生命周期

    /// 用户主动起播。会重置重连预算。
    @MainActor
    func start(url: String, headers: [String: String]?) {
        teardown(removingImage: true)
        recoveryPolicy = PlaybackRecoveryPolicy()
        launch(url: url, headers: headers)
    }

    /// 重连时用新取到的地址续播。
    ///
    /// 与 `start` 有两点区别：**不重置重连预算**——否则「取新址 → 失败 → 再取新址」
    /// 会变成无限循环，永远走不到放弃分支；以及**保留最后一帧画面**，
    /// 让重连过程表现为画面定格而不是黑屏闪烁。
    @MainActor
    func resume(url: String, headers: [String: String]?) {
        teardown(removingImage: false)
        launch(url: url, headers: headers)
    }

    @MainActor
    private func launch(url: String, headers: [String: String]?) {
        guard let target = URL(string: url) else {
            state = .failed("播放地址非法")
            return
        }

        state = .connecting
        LiveDiagnostics.record("player.connect", fields: ["player": diagnosticID, "host": target.host ?? "unknown"])
        #if os(macOS)
        beginPlaybackActivity()
        #endif
        configureAudioSession()
        resetAttemptPresentation()

        var request = URLRequest(url: target)
        request.timeoutInterval = 15
        headers?.forEach { request.setValue($1, forHTTPHeaderField: $0) }

        let generation = generationGate.current
        let buffered = onPrepareStream != nil
        let flush = flushQueue.tail
        streamTask = Task.detached(priority: .userInitiated) { [weak self] in
            await flush?.value
            if buffered { await self?.runBufferedPlayback(request: request, generation: generation) }
            else { await self?.runWithReconnect(request: request, generation: generation) }
        }
    }

    @MainActor
    func stop() {
        teardown(removingImage: true)
        recoveryPolicy = PlaybackRecoveryPolicy()
        state = .idle
        deactivateAudioSession()
    }

    /// 重连兜底失败：房间层取不到新地址（例如主播已下播）时调用，结束重连并给出原因。
    @MainActor
    func abortReconnect(reason: String) {
        teardown(removingImage: true)
        state = .failed(reason)
        deactivateAudioSession()
    }

    #if DEBUG
    @MainActor
    func simulateStreamDrops(_ count: Int = 1) {
        statsLock.lock()
        dropBudget = count
        statsLock.unlock()
    }

    @ObservationIgnored private var dropBudget = 0
    #endif

    /// 诊断用：渲染管线还能不能吃数据、同步器时钟是否在走。
    /// 排查「状态仍是 playing 但字节数不再增长」这类静默停滞。
    var pipelineDiagnostics: String {
        let video = videoRenderer.isReadyForMoreMediaData
        let audio = audioRenderer.isReadyForMoreMediaData
        let clock = synchronizer.currentTime().seconds
        let statusText: String
        switch videoRenderer.status {
        case .unknown: statusText = "unknown"
        case .rendering: statusText = "rendering"
        case .failed: statusText = "failed(\(videoRenderer.error?.localizedDescription ?? "?"))"
        @unknown default: statusText = "other"
        }
        let audioStatusText: String
        switch audioRenderer.status {
        case .unknown: audioStatusText = "unknown"
        case .rendering: audioStatusText = "rendering"
        case .failed: audioStatusText = "failed(\(audioRenderer.error?.localizedDescription ?? "?"))"
        @unknown default: audioStatusText = "other"
        }
        statsLock.lock()
        let resync = _resyncCount
        let vRec = _videoRecoverCount
        let aDrop = _audioDropCount
        let aDriftDrop = _audioDriftDropCount
        let aDriftJump = _audioDriftJumpCount
        let aFlush = _audioAutoFlushCount
        let aEnd = _lastAudioEndSeconds
        let vEnd = _lastVideoEndSeconds
        statsLock.unlock()
        let aLead = aEnd.map { String(format: "%.2f", $0 - clock) } ?? "-"
        let vLead = vEnd.map { String(format: "%.2f", $0 - clock) } ?? "-"
        return "vRdy=\(video) aRdy=\(audio) vSusp=\(isVideoOutputSuspended) "
            + "clock=\(String(format: "%.1f", clock)) rate=\(synchronizer.rate.description) "
            + "aLead=\(aLead) vLead=\(vLead) "
            + "vStatus=\(statusText) aStatus=\(audioStatusText) "
            + "resync=\(resync) vRec=\(vRec) aDrop=\(aDrop) aDrift=\(aDriftDrop)/\(aDriftJump) aFlush=\(aFlush) "
            + "size=\(videoSize.map { "\(Int($0.width).description)x\(Int($0.height).description)" } ?? "-")"
    }

    /// 拆掉当前拉流与渲染状态，但不改 `state`、不动重连预算。
    @MainActor
    private func teardown(removingImage: Bool) {
        // Invalidate under the render lock before flushing or starting another stream.
        _ = generationGate.advance()
        // 先掐 socket，再取消任务。只取消 Task 的话，for-await 会停在下一个
        // 数据块上，断网时要空等请求超时。
        cancelActiveStream()
        streamTask?.cancel()
        streamTask = nil
        resetRenderPipeline(removingImage: removingImage)
        resetAttemptPresentation()
        statsLock.lock()
        _bufferedSeconds = 0
        _bufferedBytes = 0
        _isRenewingStream = false
        _lastAudioEndSeconds = nil
        _lastVideoEndSeconds = nil
        statsLock.unlock()
        #if os(macOS)
        endPlaybackActivity()
        #endif
    }

    #if os(macOS)
    static func shouldPreventDisplaySleep(for state: State, videoOutputSuspended: Bool) -> Bool {
        guard !videoOutputSuspended else { return false }
        switch state {
        case .playing, .buffering:
            return true
        case .idle, .connecting, .reconnecting, .waitingForNetwork, .failed:
            return false
        }
    }

    var isPreventingDisplaySleep: Bool {
        activityLock.lock()
        defer { activityLock.unlock() }
        return displaySleepActivity != nil
    }

    private func beginPlaybackActivity() {
        activityLock.lock()
        defer { activityLock.unlock() }
        guard playbackActivity == nil else { return }
        playbackActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "SwiftPeek live playback"
        )
    }

    private func endPlaybackActivity() {
        activityLock.lock()
        let playbackToken = playbackActivity
        playbackActivity = nil
        let displayToken = displaySleepActivity
        displaySleepActivity = nil
        _statePreventsDisplaySleep = false
        activityLock.unlock()
        if let playbackToken {
            ProcessInfo.processInfo.endActivity(playbackToken)
        }
        if let displayToken {
            ProcessInfo.processInfo.endActivity(displayToken)
        }
    }

    private func syncDisplaySleepActivity(state: State? = nil, videoOutputSuspended: Bool? = nil) {
        var tokenToEnd: (any NSObjectProtocol)?
        activityLock.lock()
        if let state {
            _statePreventsDisplaySleep = Self.shouldPreventDisplaySleep(for: state, videoOutputSuspended: false)
        }
        if let videoOutputSuspended {
            _videoOutputSuspendedForSleep = videoOutputSuspended
        }
        let shouldPrevent = _statePreventsDisplaySleep && !_videoOutputSuspendedForSleep
        if shouldPrevent {
            if displaySleepActivity == nil {
                displaySleepActivity = ProcessInfo.processInfo.beginActivity(
                    options: .idleDisplaySleepDisabled,
                    reason: "SwiftPeek live video playback"
                )
            }
        } else if let token = displaySleepActivity {
            displaySleepActivity = nil
            tokenToEnd = token
        }
        activityLock.unlock()
        if let tokenToEnd {
            ProcessInfo.processInfo.endActivity(tokenToEnd)
        }
    }
    #endif

    private func adopt(stream: HTTPChunkStream) {
        streamLock.lock()
        activeStream = stream
        streamLock.unlock()
    }

    private func release(stream: HTTPChunkStream) {
        streamLock.lock()
        if activeStream === stream {
            activeStream = nil
        }
        streamLock.unlock()
        stream.cancel()
    }

    private func cancelActiveStream() {
        streamLock.lock()
        let stream = activeStream
        streamLock.unlock()
        stream?.cancel()
    }

    /// 重置渲染管线时钟。
    ///
    /// 重连必须做这件事：新连接的 FLV 时间戳会被重新基准化到 0，
    /// 而同步器时钟已经走到了断流那一刻。若不把时钟归零，
    /// 新样本的 PTS 全部落在「过去」，会被直接丢弃 —— 画面永远不恢复。
    @MainActor
    private func resetRenderPipeline(removingImage: Bool) {
        #if os(iOS)
        pipFrames.reset(streamGeneration: generationGate.current)
        #endif
        synchronizer.setRate(0, time: .zero)
        scheduleVideoFlush(removingImage: removingImage)
        audioRenderer.flush()
    }

    @MainActor
    @discardableResult
    private func scheduleVideoFlush(removingImage: Bool) -> Task<Void, Never> {
        let renderer = videoRenderer
        return flushQueue.enqueue {
            await withCheckedContinuation { continuation in
                renderer.flush(removingDisplayedImage: removingImage) { continuation.resume() }
            }
        }
    }

    @MainActor
    private func resetAttemptPresentation() {
        recoveryPolicy.beginAttempt()
        statsLock.lock()
        _receivedBytes = 0
        statsLock.unlock()
        videoSize = nil
    }

    @MainActor private func configureAudioSession() {
        #if os(iOS)
        PlaybackAudioSession.shared.register(
            owner: audioSessionOwner,
            onInterruptionBegan: { [weak self] in self?.markAudioReset() },
            onInterruptionEnded: { [weak self] in self?.handleAudioInterruptionEnded() },
            onRouteLost: { [weak self] in self?.handleAudioRouteLost() }
        )
        PlaybackAudioSession.shared.acquire(audioSessionOwner)
        #endif
    }

    @MainActor private func handleAudioInterruptionEnded() {
        markAudioReset()
        audioRenderer.flush()
        if isActive, synchronizer.rate == 0 {
            synchronizer.setRate(1.0, time: synchronizer.currentTime())
        }
    }

    private func handleAudioAutoFlushed(flushTime: CMTime?) {
        statsLock.lock()
        _audioAutoFlushCount += 1
        statsLock.unlock()
        let flushSeconds = flushTime.flatMap { $0.isNumeric ? String(format: "%.3f", $0.seconds) : nil } ?? "unknown"
        LiveDiagnostics.record("player.audioAutoFlushed", fields: ["player": diagnosticID, "flushTime": flushSeconds])
        markAudioReset()
        // macOS 切换音频输出设备（蓝牙/耳机/外接屏）或休眠唤醒后，系统自动 flush 可能顺带停住时钟
        Task { @MainActor [weak self] in
            guard let self, self.state == .playing, self.synchronizer.rate == 0 else { return }
            self.synchronizer.setRate(1.0, time: self.synchronizer.currentTime())
        }
    }

    /// 离开播放（用户停止、重连放弃）时把音频会话还回去，否则其他 App 会一直被压声。
    @MainActor private func deactivateAudioSession() {
        #if os(macOS)
        endPlaybackActivity()
        #endif
        #if os(iOS)
        PlaybackAudioSession.shared.release(audioSessionOwner)
        #endif
    }

    private func markAudioReset() {
        audioResetLock.lock()
        audioNeedsReset = true
        audioResetLock.unlock()
    }

    private func consumeAudioReset() -> Bool {
        audioResetLock.lock()
        let needed = audioNeedsReset
        audioNeedsReset = false
        audioResetLock.unlock()
        return needed
    }

    @MainActor private func handleAudioRouteLost() {
        guard isActive, !isMuted else { return }
        if let onAudioRouteLost {
            onAudioRouteLost()
        } else {
            stop()
        }
    }

    // MARK: - 拉流主循环

    /// 包一层自动重连：反复调用 `pump`，按结束原因决定重试、换地址还是放弃。
    private func runWithReconnect(request: URLRequest, generation: UInt64) async {
        while isCurrent(generation) {
            let recovery = await pump(request: request, generation: generation)
            guard isCurrent(generation) else { return }
            let retryAttempt = await currentRetryAttempt()
            LiveDiagnostics.record("player.streamEnded", fields: ["player": diagnosticID, "recovery": String(describing: recovery), "attempt": String(retryAttempt)])

            switch recovery {
            case .cancelled:
                return

            case .giveUp(let reason):
                await setState(.failed(reason), generation: generation)
                await MainActor.run { if self.isCurrent(generation) { self.deactivateAudioSession() } }
                return

            case .needFreshURL(let reason):
                await requestFreshStream(reason: reason, generation: generation)
                return

            case .retrySameURL(let reason):
                guard let sameURLAttempt = await nextSameURLAttempt(generation: generation) else {
                    await requestFreshStream(reason: reason, generation: generation)
                    return
                }
                await setState(.reconnecting(attempt: sameURLAttempt), generation: generation)
                await resetForRetry(generation: generation)

                // 退避 1s、2s。sleep 可被取消，用户退出房间时立刻结束。
                let backoff = Duration.seconds(1 << (sameURLAttempt - 1))
                do {
                    try await Task.sleep(for: backoff)
                } catch {
                    return
                }
            }
        }
    }

    /// 同址重试用尽，回调房间层重新取流地址；预算也用尽则直接失败。
    @MainActor
    private func requestFreshStream(reason: String, generation: UInt64) {
        guard isCurrent(generation) else { return }
        guard let onNeedsFreshStream,
              let cycle = recoveryPolicy.nextFreshStreamCycle() else {
            state = .failed("\(reason)，重连多次仍未成功")
            deactivateAudioSession()
            return
        }
        state = .reconnecting(attempt: PlaybackRecoveryPolicy.maxSameURLAttempts + cycle)
        onNeedsFreshStream()
    }

    @MainActor
    private func currentRetryAttempt() -> Int { recoveryPolicy.sameURLAttempts }

    @MainActor
    private func nextSameURLAttempt(generation: UInt64) -> Int? {
        guard isCurrent(generation) else { return nil }
        let attempt = recoveryPolicy.nextSameURLAttempt(at: ProcessInfo.processInfo.systemUptime)
        LiveDiagnostics.record("player.recoveryBudget", fields: [
            "player": diagnosticID, "sameURLAttempts": String(recoveryPolicy.sameURLAttempts),
            "freshStreamCycles": String(recoveryPolicy.freshStreamCycles), "needsFreshURL": String(attempt == nil),
        ])
        return attempt
    }

    @MainActor
    private func resetForRetry(generation: UInt64) async {
        guard isCurrent(generation) else { return }
        resetRenderPipeline(removingImage: false)
        await flushQueue.tail?.value
        guard isCurrent(generation) else { return }
        resetAttemptPresentation()
    }

    /// 单次拉流尝试。返回结束原因，不直接改成 `.failed`——
    /// 是否算最终失败由 `runWithReconnect` 统一裁决。
    private func pump(request: URLRequest, generation: UInt64) async -> Recovery {
        if !isCurrent(generation) { return .cancelled }
        let stream = HTTPChunkStream(diagnosticID: diagnosticID)
        guard generationGate.withCurrent(generation, { adopt(stream: stream); return true }) == true else {
            stream.cancel()
            return .cancelled
        }
        return await withTaskCancellationHandler {
            defer { release(stream: stream) }
            return await pull(stream, request: request, generation: generation)
        } onCancel: {
            stream.cancel()
        }
    }

    private func pull(_ stream: HTTPChunkStream, request: URLRequest, generation: UInt64) async -> Recovery {
        var parser = FLVParser()
        let context = DecodeContext()

        do {
            await setState(.buffering, generation: generation)
            // 字节计数只给诊断用。每块都跳主线程会把解复用拖在 UI 后面，
            // 音频样本迟到就会被渲染器丢掉，真机上听感就是声音卡。
            var unpublished = 0
            for try await chunk in stream.start(request: request) {
                // 无论中途成功还是抛错，都要把名额还给接收器，否则 delegate 队列会堵死
                defer { stream.acknowledge() }
                if !isCurrent(generation) { return .cancelled }
                parser.append(chunk)
                unpublished += chunk.count
                if unpublished >= 64 * 1024 {
                    let count = unpublished
                    unpublished = 0
                    if recordReceived(count, generation: generation) {
                        // Debug 伪造断流：抛真实的网络错误，走与线上完全相同的恢复路径
                        throw URLError(.networkConnectionLost)
                    }
                }

                while let tag = try parser.nextTag() {
                    if !isCurrent(generation) { return .cancelled }
                    try await ingest(tag, context: context, generation: generation)
                    _ = try await drainPendingMedia(context: context, bufferedSeconds: 1.0, generation: generation, spliceProgress: nil)
                    while isCurrent(generation) && !canAcceptMoreTags(context: context) {
                        let needVideo = !isVideoOutputSuspended && (context.pendingVideoCount > 0 || !videoRenderer.isReadyForMoreMediaData)
                        let needAudio = context.pendingAudioCount > 0 || !audioRenderer.isReadyForMoreMediaData
                        guard needVideo || needAudio else { break }
                        await waitForAnyRoom(video: needVideo, audio: needAudio, generation: generation, limit: 0.25)
                        _ = try await drainPendingMedia(context: context, bufferedSeconds: 1.0, generation: generation, spliceProgress: nil)
                    }
                }
            }
            if unpublished > 0 {
                _ = recordReceived(unpublished, generation: generation)
            }
            if !isCurrent(generation) { return .cancelled }
            // 流被对端正常关闭。直播不该"正常结束"，通常是 CDN 节点轮换或主播下播，
            // 先按瞬时中断同址重试；连不上再交给房间层判断是否已下播。
            return .retrySameURL(reason: "直播流已结束")
        } catch is CancellationError {
            return .cancelled
        } catch {
            if !isCurrent(generation) { return .cancelled }
            return classify(error)
        }
    }

    /// 判断一个错误值不值得重试，以及该怎么重试。
    private func classify(_ error: Error) -> Recovery {
        let message = error.localizedDescription
        if let offline = error as? LiveStreamOfflineError { return .giveUp(reason: offline.reason) }
        if let http = error as? LiveHTTPError, http.requiresFreshURL { return .needFreshURL(reason: message) }

        if let playerError = error as? LivePlayerError {
            switch playerError {
            case .unsupportedCodec, .videoFormatFailed, .audioFormatFailed:
                // 换地址也还是同一路编码，重试没有意义
                return .giveUp(reason: message)
            case .notFLV:
                // 返回的不是 FLV，多半是 CDN 的错误页——同址重试只会拿到同一张错误页
                return .needFreshURL(reason: message)
            case .sampleBufferFailed, .network:
                return .retrySameURL(reason: message)
            }
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .badURL, .unsupportedURL:
                return .giveUp(reason: friendlyMessage(for: urlError))
            default:
                return .retrySameURL(reason: friendlyMessage(for: urlError))
            }
        }

        return .retrySameURL(reason: message)
    }

    /// 把 URLError 翻成用户能看懂的话。
    ///
    /// 系统的 localizedDescription 会给出「未能完成操作。（NSURLErrorDomain错误-1005。）」
    /// 这类内容，而重连耗尽后这段文案是直接显示在播放器上的。
    private func friendlyMessage(for error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet:
            return "网络已断开"
        case .networkConnectionLost:
            return "网络连接中断"
        case .timedOut:
            return "连接超时"
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return "无法连接到直播服务器"
        case .badURL, .unsupportedURL:
            return "播放地址无效"
        case .badServerResponse:
            return "直播服务器返回异常"
        default:
            return error.localizedDescription
        }
    }

    @MainActor
    private func setState(_ new: State, generation: UInt64) {
        guard isCurrent(generation), state != new else { return }
        state = new
    }

    /// 累计已接收字节，锁保护、不切主线程。返回值仅在 Debug 下用于伪造断流。
    private func recordReceived(_ count: Int, generation: UInt64) -> Bool {
        guard isCurrent(generation) else { return false }
        statsLock.lock()
        defer { statsLock.unlock() }
        _receivedBytes += count
        #if DEBUG
        if dropBudget > 0 {
            dropBudget -= 1
            return true
        }
        #endif
        return false
    }

    @MainActor
    private func setVideoSize(_ size: CGSize, generation: UInt64) {
        guard isCurrent(generation) else { return }
        guard videoSize != size else { return }
        videoSize = size
    }

    // MARK: - Buffered background renewal

    /// 线程安全共享当前播放进度，供后台换流准备任务估算同源重叠后剩余可播时长。
    private final class LiveSpliceProgress: @unchecked Sendable {
        struct Snapshot {
            var lastVideo: UInt32?
            var base: UInt32?
            var bufferSeconds: Double = 0
        }
        private let lock = NSLock()
        private var state = Snapshot()

        func update(lastVideo: UInt32?, base: UInt32?) {
            lock.lock()
            state.lastVideo = lastVideo
            state.base = base
            lock.unlock()
        }

        func updateBuffer(seconds: Double) {
            lock.lock()
            state.bufferSeconds = seconds
            lock.unlock()
        }

        func snapshot() -> Snapshot {
            lock.lock()
            defer { lock.unlock() }
            return state
        }
    }

    private func runBufferedPlayback(request: URLRequest, generation: UInt64) async {
        let sources = BufferedSourceRegistry()
        await withTaskCancellationHandler {
            await consumeBufferedPlayback(request: request, generation: generation, sources: sources)
        } onCancel: { sources.cancelAll() }
    }

    private struct Preparation {
        let request: LiveStreamRequest
        let lines: LiveLineSelection?
        let deadline: TimeInterval
        let reserve: LiveProbeReserve?
        let recovers: Bool
        let task: Task<Void, Never>
    }

    private func consumeBufferedPlayback(request: URLRequest, generation: UInt64, sources: BufferedSourceRegistry) async {
        guard isCurrent(generation) else { return }
        var source = BufferedLiveSource(request: request, diagnosticID: diagnosticID)
        sources.insert(source)
        var context = DecodeContext()
        context.continuous = true
        let spliceProgress = LiveSpliceProgress()
        var initialized = false
        var policy = LiveHandoffPolicy(renewalAge: LiveHandoffPolicy.jitteredRenewalAge())
        var jitter = LiveJitterPolicy()
        var linePolicy = LiveLinePolicy(now: source.startedAt)
        let mailbox = LiveReplacementMailbox(sources: sources)
        var preparation: Preparation?
        var preparationToken: UInt64 = 0
        var nextReserveCheck: TimeInterval = 0
        var nextModeCheck: TimeInterval = 0
        var nextPressureReport: TimeInterval = 0
        let probeBudget = LiveLineProbeBudget.shared
        var lastDelivery = ProcessInfo.processInfo.systemUptime
        var lastReport: TimeInterval = 0
        var stableSince: TimeInterval?
        var lastError = "等待直播数据"
        var terminalObserved = false
        var unpublished = 0
        /// Set when the renderer drained: feeding resumes once this much media is buffered again.
        var refill: (target: Double, since: TimeInterval)?
        var presented: State?
        var network = NetworkPathMonitor.shared.snapshot()
        var networkRenewal = false
        /// Tags from the active source keep failing to decode: replace it rather than end playback.
        var consecutiveTagErrors = 0
        var brokenSource = false
        var terminalFailure: String?
        defer {
            sources.cancelAll()
            preparation?.task.cancel()
            // A prepared source may have been published just as cancellation won.
            Task { await mailbox.close() }
        }
        // Compressed tags alone can look empty while a renderer holds several
        // seconds. Read its clock only at admission and during an active probe.
        func playableReserve(_ snapshot: LiveTagBuffer.Snapshot) -> Double {
            let pending = Double(context.pendingAudioCount) * (1024.0 / max(1, context.audioTimeline.sampleRate))
            let end = context.lastAudioQueuedEnd ?? context.lastQueuedEnd
            let queued = end.seconds - synchronizer.currentTime().seconds
            return snapshot.seconds + pending + max(0, queued)
        }

        await setState(.buffering, generation: generation)
        while isCurrent(generation) {
            let now = ProcessInfo.processInfo.systemUptime
            var snapshot = await source.buffer.snapshot()
            guard isCurrent(generation) else { return }
            spliceProgress.updateBuffer(seconds: snapshot.seconds)
            let path = NetworkPathMonitor.shared.snapshot()
            let pathChanged = path.generation != network.generation
            // Optional work must yield immediately to a starving or broken source.
            if let active = preparation {
                var stopProbe = false
                if let reserve = active.reserve {
                    stopProbe = now >= active.deadline || snapshot.ended || brokenSource || refill != nil
                        || !path.satisfied || path.constrained || isVideoOutputSuspended
                        || now - (source.lastReceivedAt ?? source.startedAt) > 1
                        || now - source.startedAt >= policy.renewalAge
                    if now >= nextReserveCheck {
                        nextReserveCheck = now + 0.2
                        stopProbe = stopProbe || !reserve.canContinue(seconds: playableReserve(snapshot))
                            || probeBudget.underPressure(at: now) || ProcessInfo.processInfo.isLowPowerModeEnabled
                    }
                }
                if let expected = active.lines, active.request.isProbe, !stopProbe, now >= nextModeCheck {
                    // Only poll while a probe is active. Toggling off, a quality change
                    // or multi-watch resource pressure also cancels slow URL resolution.
                    nextModeCheck = now + 1
                    stopProbe = await smartLines(generation: generation) != expected
                }
                if pathChanged || stopProbe {
                    active.task.cancel()
                    preparation = nil
                    preparationToken += 1
                    await mailbox.invalidate(nextToken: preparationToken)
                }
            }
            network = path
            if pathChanged {
                LiveDiagnostics.record("buffer.networkChanged", fields: ["player": diagnosticID, "satisfied": String(path.satisfied)])
                linePolicy = LiveLinePolicy(now: now)
                // The old socket is bound to the previous interface; renew immediately.
                if path.satisfied {
                    policy.networkChanged()
                    networkRenewal = true
                }
            }
            if snapshot.ended, !terminalObserved {
                terminalObserved = true
                lastError = snapshot.error?.localizedDescription ?? "直播连接已结束"
                LiveDiagnostics.record("buffer.sourceEnded", fields: ["player": diagnosticID,
                    "bufferSeconds": String(snapshot.seconds), "error": lastError])
                if let error = snapshot.error, case .giveUp(let reason) = classify(error) {
                    await failBuffered(reason, generation: generation)
                    return
                }
            }
            if let stableStart = stableSince, now - stableStart >= 30, !snapshot.ended {
                policy.stablePlayback()
                stableSince = nil
            }
            if let active = preparation, let outcome = await mailbox.take() {
                preparation = nil
                let probing = active.request.isProbe
                switch outcome {
                case .deferred:
                    // No connection opened. Keep previous scores and recheck all
                    // admission conditions before competing for the slot again.
                    linePolicy.deferred(at: now)
                case .assessed(let scores):
                    linePolicy.assessed(scores, now: now)
                case .ready(let replacement):
                    guard isCurrent(generation) else { replacement.source.cancel(); return }
                    let next = await replacement.source.buffer.snapshot()
                    if next.ready || next.seconds >= replacement.minimumSeconds, !next.ended {
                        let old = source
                        let nextContext = DecodeContext()
                        nextContext.continuous = true
                        nextContext.didStartClock = context.didStartClock
                        nextContext.clockNeedsResume = context.clockNeedsResume
                        nextContext.clockResumedAt = context.clockResumedAt
                        nextContext.videoWasSuspended = context.videoWasSuspended
                        // 换流以已真正送入各自渲染器的最后时间戳为准，避免被未入队的 pending 缓冲干扰
                        let deliveredVideo = context.lastEnqueuedVideoTimestamp ?? context.lastVideoTimestamp
                        let mode: String
                        if let cut = LiveHandoffTimeline.spliceCut(lastVideo: deliveredVideo, previousBase: context.timestampBase,
                                                                   replacementStart: next.firstTimestamp, replacementEnd: next.lastTimestamp) {
                            nextContext.continueTimeline(from: context, decodeOnlyThrough: cut)
                            mode = "splice"
                        } else {
                            let previousEnd = CMTimeMaximum(context.lastQueuedEnd, context.lastAudioQueuedEnd ?? .zero)
                            nextContext.timeOffset = await handoffOffset(after: previousEnd, generation: generation)
                            nextContext.lastQueuedEnd = CMTimeMaximum(previousEnd, nextContext.timeOffset)
                            nextContext.lastAudioQueuedEnd = context.lastAudioQueuedEnd
                            // 继承旧连接音频终点下限，避免新连接开头负偏移交错音频倒退重叠爆音
                            nextContext.audioTimeline.preserveFloor(from: context.lastAudioQueuedEnd ?? context.audioTimeline.lastEnd)
                            mode = "append"
                        }
                        let lead = next.firstTimestamp.flatMap { first in deliveredVideo.map { Int64(first) - Int64($0) } }
                        guard await commitBufferedReplacement(replacement.selection, generation: generation,
                                                              expectedLines: probing ? active.lines : nil) else {
                            replacement.source.cancel()
                            sources.remove(replacement.source)
                            continue
                        }
                        if probing { replacement.source.promote() }
                        context = nextContext
                        source = replacement.source
                        spliceProgress.update(lastVideo: context.lastEnqueuedVideoTimestamp, base: context.timestampBase)
                        spliceProgress.updateBuffer(seconds: next.seconds)
                        initialized = true
                        terminalObserved = false
                        terminalFailure = nil
                        consecutiveTagErrors = 0
                        brokenSource = false
                        snapshot = next
                        stableSince = now
                        policy.committed()
                        let newLine = replacement.selection.stream.lineID(at: replacement.selection.lineIndex)
                        if let previous = active.lines?.current, previous != newLine {
                            linePolicy.switched(from: previous, now: now, recovering: active.recovers)
                        }
                        lastDelivery = now
                        if let hold = refill {
                            refill = (hold.target, LiveJitterPolicy.refillStart(afterHandoff: hold.since, now: now))
                        }
                        old.cancel()
                        sources.remove(old)
                        LiveDiagnostics.record("buffer.handoff", fields: ["player": diagnosticID,
                            "readySeconds": String(next.seconds), "mode": mode, "leadMS": lead.map(String.init) ?? "unknown",
                            "timelineOffset": String(context.timeOffset.seconds)])
                    } else {
                        replacement.source.cancel()
                        sources.remove(replacement.source)
                        if let id = active.request.target { linePolicy.failed(id, now: now) }
                        if !probing {
                            policy.failed(at: now)
                            lastError = next.error?.localizedDescription ?? "备用直播连接提前结束"
                        }
                    }
                case .failed(let reason):
                    if let id = active.request.target { linePolicy.failed(id, now: now) }
                    if !probing {
                        lastError = reason
                        if !network.satisfied { policy.forgive() }
                        else { policy.failed(at: now) }
                    }
                    LiveDiagnostics.record("buffer.prepareFailed", fields: ["player": diagnosticID, "error": probing ? "probe" : reason,
                        "online": String(network.satisfied)])
                case .giveUp(let reason):
                    terminalFailure = reason
                    lastError = reason
                    LiveDiagnostics.record("buffer.prepareGiveUp", fields: ["player": diagnosticID, "reason": reason])
                }
            }
            // A silent open socket is a dead connection. Detect it from received bytes rather
            // than waiting for the reserve to play out and the 15-second request timeout.
            let lastReceived = source.lastReceivedAt
            let idleLimit = lastReceived == nil ? LiveJitterPolicy.connectTimeout : LiveJitterPolicy.receiveStallTimeout
            let silent = !snapshot.ended && !snapshot.capacityLimited && now - (lastReceived ?? source.startedAt) > idleLimit
            // A refill holding tags back is not a dead stream. Counting the hold, a refill that ran
            // to its 10-second timeout on a slow network could pass 12 s and start a line-rotating recovery.
            let deliveryStalled = LiveJitterPolicy.deliveryStalled(sinceDelivery: now - lastDelivery,
                                                                   holding: !initialized || refill != nil, buffered: snapshot.count)
            let stalled = silent || brokenSource || deliveryStalled
            let pendingAudioSeconds = Double(context.pendingAudioCount) * (1024.0 / max(1, context.audioTimeline.sampleRate))
            let effectiveBufferedSeconds = snapshot.seconds + pendingAudioSeconds
            let healthy = refill == nil && effectiveBufferedSeconds >= LiveJitterPolicy.healthyRenewalSeconds
            if let refill { linePolicy.underrun(at: refill.since) }
            if initialized, !snapshot.capacityLimited, let lastReceived {
                linePolicy.observeSilence(since: lastReceived, now: now)
                if let videoMS = snapshot.receivedVideoMS,
                   linePolicy.observeDelivery(videoMS: videoMS, now: now) {
                    probeBudget.reportPressure(at: now)
                }
            }
            if initialized, now >= nextPressureReport, refill != nil || stalled || snapshot.ended {
                probeBudget.reportPressure(at: now)
                nextPressureReport = now + 1
            }
            if preparation == nil, terminalFailure == nil, network.satisfied {
                let age = now - source.startedAt
                let required = policy.begin(now: now, sourceAge: age, ended: snapshot.ended,
                                            stalled: stalled || networkRenewal, healthy: healthy)
                let recovering = snapshot.ended || stalled
                var request: LiveStreamRequest?
                var lines: LiveLineSelection?
                var reserve: LiveProbeReserve?
                var deadline = TimeInterval.infinity
                if required {
                    // An expired ticket or a new interface says nothing about the CDN itself.
                    let expired = (snapshot.error as? LiveHTTPError)?.requiresFreshURL == true
                    let rotate = policy.attempts > 1 || (recovering && !expired && !networkRenewal)
                    if rotate {
                        lines = await smartLines(generation: generation)
                        request = .rotate(target: lines.flatMap { linePolicy.recoveryTarget(in: $0, now: now) })
                    } else {
                        request = .renew
                    }
                } else if initialized, context.didStartClock, !context.clockNeedsResume,
                          !recovering, !networkRenewal, policy.attempts == 0, refill == nil,
                          !network.constrained, !isVideoOutputSuspended, !snapshot.capacityLimited,
                          age + LiveLinePolicy.confirmationTimeout < policy.renewalAge,
                          now - (lastReceived ?? source.startedAt) < 0.4,
                          linePolicy.checkDue(now: now, expensive: network.expensive),
                          !ProcessInfo.processInfo.isLowPowerModeEnabled,
                          let available = await smartLines(generation: generation) {
                    let seconds = playableReserve(snapshot)
                    let ids = linePolicy.probeTargets(in: available, now: now)
                    if seconds >= LiveProbeReserve.minimumStart, !ids.isEmpty, !probeBudget.underPressure(at: now) {
                        lines = available
                        reserve = LiveProbeReserve(initial: seconds)
                        deadline = now + 4 + Double(ids.count) * LiveLinePolicy.sampleTimeout + LiveLinePolicy.confirmationTimeout
                        request = .probe(ids)
                    } else {
                        linePolicy.deferred(at: now)
                    }
                }
                if let request {
                    let minimumSeconds = recovering ? 0.5 : min(LiveTagBuffer.targetSeconds, max(1, effectiveBufferedSeconds))
                    let reason = request.isProbe ? "probe" : networkRenewal ? "network" : snapshot.ended ? "ended"
                        : silent ? "silent" : brokenSource ? "decode" : stalled ? "stalled" : "renewal"
                    LiveDiagnostics.record("buffer.prepare", fields: ["player": diagnosticID,
                        "sourceAge": String(age), "attempt": String(policy.attempts),
                        "bufferSeconds": String(snapshot.seconds), "reason": reason])
                    preparationToken += 1
                    let token = preparationToken
                    let task = Task(priority: request.isProbe ? .utility : .userInitiated) { [weak self, source] in
                        guard let self else { return }
                        await self.prepareReplacement(request, active: source, minimumSeconds: minimumSeconds, recovering: recovering,
                                                      progress: spliceProgress, generation: generation, network: path.generation,
                                                      mailbox: mailbox, token: token, sources: sources)
                    }
                    preparation = Preparation(request: request, lines: lines, deadline: deadline, reserve: reserve,
                                              recovers: recovering || networkRenewal, task: task)
                    networkRenewal = false
                }
            }
            if !initialized, LiveJitterPolicy.shouldStart(seconds: snapshot.seconds, ready: snapshot.ready, count: snapshot.count,
                                                          ended: snapshot.ended, waited: now - source.startedAt) {
                initialized = true
                stableSince = now
                LiveDiagnostics.record("buffer.start", fields: ["player": diagnosticID,
                    "bufferSeconds": String(snapshot.seconds), "waited": String(now - source.startedAt)])
            }
            if let hold = refill, LiveJitterPolicy.shouldResume(seconds: snapshot.seconds, target: hold.target,
                                                                capacityLimited: snapshot.capacityLimited,
                                                                count: snapshot.count, ended: snapshot.ended, waited: now - hold.since) {
                refill = nil
                presented = nil
                LiveDiagnostics.record("buffer.refilled", fields: ["player": diagnosticID,
                    "bufferSeconds": String(snapshot.seconds), "target": String(hold.target), "waited": String(now - hold.since)])
            }
            if initialized, refill == nil {
                // 先尽力排空已有待送音视频：音频与视频完全解耦，视频满载绝不阻断音频灌入
                var drainOutcome = DrainOutcome()
                do {
                    drainOutcome = try await drainPendingMedia(
                        context: context,
                        bufferedSeconds: effectiveBufferedSeconds,
                        generation: generation,
                        spliceProgress: spliceProgress
                    )
                } catch {
                    guard isCurrent(generation) else { return }
                    switch classify(error) {
                    case .cancelled:
                        return
                    case .giveUp(let reason):
                        await failBuffered(reason, generation: generation)
                        return
                    case .retrySameURL(let reason), .needFreshURL(let reason):
                        consecutiveTagErrors += 1
                        lastError = reason
                        if consecutiveTagErrors == Self.brokenSourceTagErrors {
                            brokenSource = true
                            LiveDiagnostics.record("buffer.decodeFailed", fields: ["player": diagnosticID, "error": reason])
                        }
                    }
                }
                if drainOutcome.delivered {
                    lastDelivery = ProcessInfo.processInfo.systemUptime
                    consecutiveTagErrors = 0
                }
                if drainOutcome.audioLateUnderrun, context.didStartClock {
                    let drainTarget = LiveAudioDrainDetector.drainTarget(
                        audioEnd: context.lastAudioQueuedEnd,
                        fallbackEnd: context.lastQueuedEnd
                    )
                    if await pauseForRefill(at: drainTarget, generation: generation) {
                        context.clockNeedsResume = true
                        refill = (jitter.stalled(at: now), now)
                        let bandwidthLimited = !snapshot.ended && !silent && network.satisfied
                        LiveDiagnostics.record("buffer.audioLateUnderrun", fields: [
                            "player": diagnosticID,
                            "refillTarget": String(refill?.target ?? 0),
                            "bandwidthLimited": String(bandwidthLimited),
                        ])
                        if bandwidthLimited, jitter.recordUnderrun(at: now) {
                            await reportSustainedUnderrun(generation: generation)
                        }
                        continue
                    }
                }
                if snapshot.count > 0, canAcceptMoreTags(context: context) {
                    let batch = await source.buffer.popBatch(maxCount: 16)
                    snapshot = batch.snapshot
                    spliceProgress.updateBuffer(seconds: snapshot.seconds)
                    guard isCurrent(generation) else { return }
                    if !batch.tags.isEmpty {
                        for tag in batch.tags {
                            guard isCurrent(generation) else { return }
                            do {
                                unpublished += tag.payload.count
                                if unpublished >= 64 * 1024 {
                                    _ = recordReceived(unpublished, generation: generation)
                                    unpublished = 0
                                }
                                try await ingest(tag, context: context, generation: generation)
                                consecutiveTagErrors = 0
                            } catch {
                                guard isCurrent(generation) else { return }
                                // One malformed tag must not discard seconds of good buffered media.
                                // Only an unsupported stream is final; anything else drops the tag, and
                                // a source that keeps failing is replaced like a dead connection.
                                switch classify(error) {
                                case .cancelled:
                                    return
                                case .giveUp(let reason):
                                    await failBuffered(reason, generation: generation)
                                    return
                                case .retrySameURL(let reason), .needFreshURL(let reason):
                                    if tag.type == .video { context.needsSyncSample = true }
                                    consecutiveTagErrors += 1
                                    lastError = reason
                                    if consecutiveTagErrors == Self.brokenSourceTagErrors {
                                        brokenSource = true
                                        LiveDiagnostics.record("buffer.decodeFailed", fields: ["player": diagnosticID, "error": reason])
                                    }
                                }
                            }
                        }
                        do {
                            let postBufferedSeconds = snapshot.seconds
                                + Double(context.pendingAudioCount) * (1024.0 / max(1, context.audioTimeline.sampleRate))
                            let postDrain = try await drainPendingMedia(
                                context: context,
                                bufferedSeconds: postBufferedSeconds,
                                generation: generation,
                                spliceProgress: spliceProgress
                            )
                            if postDrain.delivered {
                                lastDelivery = ProcessInfo.processInfo.systemUptime
                            }
                            if postDrain.audioLateUnderrun, context.didStartClock {
                                let drainTarget = LiveAudioDrainDetector.drainTarget(
                                    audioEnd: context.lastAudioQueuedEnd,
                                    fallbackEnd: context.lastQueuedEnd
                                )
                                if await pauseForRefill(at: drainTarget, generation: generation) {
                                    context.clockNeedsResume = true
                                    refill = (jitter.stalled(at: now), now)
                                    let bandwidthLimited = !snapshot.ended && !silent && network.satisfied
                                    LiveDiagnostics.record("buffer.audioLateUnderrun", fields: [
                                        "player": diagnosticID,
                                        "refillTarget": String(refill?.target ?? 0),
                                        "bandwidthLimited": String(bandwidthLimited),
                                    ])
                                    if bandwidthLimited, jitter.recordUnderrun(at: now) {
                                        await reportSustainedUnderrun(generation: generation)
                                    }
                                    continue
                                }
                            }
                        } catch {
                            guard isCurrent(generation) else { return }
                            switch classify(error) {
                            case .cancelled:
                                return
                            case .giveUp(let reason):
                                await failBuffered(reason, generation: generation)
                                return
                            case .retrySameURL(let reason), .needFreshURL(let reason):
                                consecutiveTagErrors += 1
                                lastError = reason
                                if consecutiveTagErrors == Self.brokenSourceTagErrors {
                                    brokenSource = true
                                    LiveDiagnostics.record("buffer.decodeFailed", fields: ["player": diagnosticID, "error": reason])
                                }
                            }
                        }
                        if now - lastReport >= 1 {
                            lastReport = now
                            reportBuffer(snapshot, renewing: preparation != nil, generation: generation)
                        }
                        continue
                    }
                }
                let haveBufferedToFeed = snapshot.count > 0
                let needVideo = !isVideoOutputSuspended
                    && (context.pendingVideoCount > 0 || (haveBufferedToFeed && !videoRenderer.isReadyForMoreMediaData))
                let needAudio = context.pendingAudioCount > 0
                    || (haveBufferedToFeed && !audioRenderer.isReadyForMoreMediaData)
                if needVideo || needAudio {
                    // 压缩缓冲还有数据时只需等任一渲染器腾空；若已到实时边缘且未满载，用较短超时以便新到达音频及时送入
                    let limit: TimeInterval = (snapshot.count == 0 && canAcceptMoreTags(context: context)) ? 0.04 : 0.25
                    await waitForAnyRoom(video: needVideo, audio: needAudio, generation: generation, limit: limit)
                    if now - lastReport >= 1 {
                        lastReport = now
                        reportBuffer(snapshot, renewing: preparation != nil, generation: generation)
                    }
                    continue
                }
                if haveBufferedToFeed, isSuspendedAudioLeadCapped(context: context) {
                    // 视频暂停且音频超前已达安全上限：把其余压缩数据留在 LiveTagBuffer，短睡避开忙等并保证切回 ≤50ms 响应
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    if now - lastReport >= 1 {
                        lastReport = now
                        reportBuffer(snapshot, renewing: preparation != nil, generation: generation)
                    }
                    continue
                }
            }
            if context.didStartClock, refill == nil, context.pendingAudioCount == 0 {
                let drainTarget = LiveAudioDrainDetector.drainTarget(
                    audioEnd: context.lastAudioQueuedEnd,
                    fallbackEnd: context.lastQueuedEnd
                )
                if synchronizer.currentTime() >= drainTarget,
                   await pauseWhenDrained(end: drainTarget, generation: generation) {
                    context.clockNeedsResume = true
                    refill = (jitter.stalled(at: now), now)
                    // Bytes still arriving on a live socket: the network is slower than the stream.
                    let bandwidthLimited = !snapshot.ended && !silent && network.satisfied
                    LiveDiagnostics.record("buffer.underrun", fields: ["player": diagnosticID,
                        "refillTarget": String(refill?.target ?? 0), "bandwidthLimited": String(bandwidthLimited)])
                    if bandwidthLimited, jitter.recordUnderrun(at: now) {
                        await reportSustainedUnderrun(generation: generation)
                    }
                }
            }
            if let reason = terminalFailure, snapshot.count == 0,
               !context.didStartClock || context.clockNeedsResume {
                await failBuffered(reason, generation: generation)
                return
            }
            if !initialized || refill != nil {
                let desired: State = !network.satisfied ? .waitingForNetwork
                    : preparation?.recovers == true || (snapshot.ended && snapshot.count == 0) ? .reconnecting(attempt: max(1, policy.attempts))
                    : .buffering
                if desired != presented {
                    presented = desired
                    await setState(desired, generation: generation)
                }
            }
            if policy.exhausted(at: now), preparation == nil, network.satisfied, snapshot.count == 0,
               !context.didStartClock || context.clockNeedsResume,
               snapshot.ended || now - lastDelivery > 20 {
                await failBuffered("\(lastError)，刷新多次仍未成功", generation: generation)
                return
            }
            if initialized, refill == nil, !snapshot.ended {
                // Playing at the live edge: wake as soon as the next tag arrives.
                await source.buffer.waitForTag(timeout: .milliseconds(100))
            } else {
                // Startup, refill and offline waits are measured in seconds.
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            if now - lastReport >= 1 {
                lastReport = now
                reportBuffer(snapshot, renewing: preparation != nil, generation: generation)
            }
        }
    }

    @MainActor
    private func smartLines(generation: UInt64) -> LiveLineSelection? {
        guard isCurrent(generation) else { return nil }
        return onSmartLines?()
    }

    @MainActor
    private func prepareBufferedSelection(_ request: LiveStreamRequest, generation: UInt64) async throws -> PreparedPlaybackStream {
        guard isCurrent(generation), let onPrepareStream else { throw CancellationError() }
        let result = try await onPrepareStream(request)
        guard isCurrent(generation) else { throw CancellationError() }
        return result
    }

    /// The accepted probe itself becomes the replacement. A second connection to
    /// the same CDN could land on another server and lose the verified reserve.
    private func prepareReplacement(_ request: LiveStreamRequest, active: BufferedLiveSource, minimumSeconds: Double, recovering: Bool,
                                    progress: LiveSpliceProgress, generation: UInt64, network: UInt64,
                                    mailbox: LiveReplacementMailbox, token: UInt64, sources: BufferedSourceRegistry) async {
        if request.isProbe, !LiveLineProbeBudget.shared.acquire() {
            await mailbox.put(.deferred, token: token)
            return
        }
        defer { if request.isProbe { LiveLineProbeBudget.shared.release() } }
        do {
            let selection = try await prepareBufferedSelection(request, generation: generation)
            try Task.checkCancellation()
            func overlapReady(_ ready: LiveTagBuffer.Snapshot) -> Bool {
                let current = progress.snapshot()
                return LiveHandoffTimeline.isReplacementPlayableAfterOverlap(
                    lastVideo: current.lastVideo, previousBase: current.base,
                    replacementStart: ready.firstTimestamp, replacementEnd: ready.lastTimestamp,
                    oldBufferSeconds: current.bufferSeconds, capacityLimited: !request.isProbe && ready.capacityLimited)
            }
            if request.isProbe {
                guard !LiveLineProbeBudget.shared.underPressure(at: ProcessInfo.processInfo.systemUptime) else {
                    await mailbox.put(.deferred, token: token)
                    return
                }
                let evaluation = LiveLineAssessment(active: active, sources: sources, diagnosticID: diagnosticID)
                let outcome = try await evaluation.evaluate(selection, overlapReady: overlapReady) {
                    await self.smartLines(generation: generation) != nil
                }
                await mailbox.put(outcome, token: token)
                return
            }
            guard let url = URL(string: selection.url) else { throw URLError(.badURL) }
            var freshRequest = URLRequest(url: url)
            freshRequest.timeoutInterval = 15
            selection.stream.headers?.forEach { freshRequest.setValue($1, forHTTPHeaderField: $0) }
            let fresh = BufferedLiveSource(request: freshRequest, diagnosticID: diagnosticID)
            sources.insert(fresh)
            var published = false
            defer {
                if !published {
                    fresh.cancel()
                    sources.remove(fresh)
                }
            }
            while isCurrent(generation) {
                let ready = await fresh.buffer.snapshot()
                if ready.ended { throw ready.error ?? LivePlayerError.network("备用直播连接提前结束") }
                let waited = ProcessInfo.processInfo.systemUptime - fresh.startedAt
                let enough = ready.ready || ready.seconds >= minimumSeconds
                if enough && (recovering || waited >= 8 || overlapReady(ready)) {
                    try Task.checkCancellation()
                    guard NetworkPathMonitor.shared.snapshot().generation == network else {
                        throw CancellationError()
                    }
                    let result = ReadyLiveReplacement(source: fresh, selection: selection, minimumSeconds: minimumSeconds)
                    await mailbox.put(.ready(result), token: token)
                    published = true
                    return
                }
                if waited > LiveHandoffPolicy.preparationTimeout { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            guard !Task.isCancelled, isCurrent(generation) else { return }
            if !request.isProbe, case .giveUp(let reason) = classify(error) {
                await mailbox.put(.giveUp(reason), token: token)
            } else {
                await mailbox.put(.failed(error.localizedDescription), token: token)
            }
        }
    }

    @MainActor
    private func commitBufferedReplacement(_ selection: PreparedPlaybackStream, generation: UInt64,
                                           expectedLines: LiveLineSelection?) -> Bool {
        guard isCurrent(generation) else { return false }
        // Do not race a manual selection, disabling smart mode, or a quality change.
        if let expectedLines {
            guard onSmartLines?() == expectedLines,
                  !LiveLineProbeBudget.shared.underPressure(at: ProcessInfo.processInfo.systemUptime) else { return false }
        }
        onCommitStream?(selection)
        statsLock.lock()
        _isRenewingStream = false
        statsLock.unlock()
        return true
    }

    @MainActor
    private func handoffOffset(after end: CMTime, generation: UInt64) -> CMTime {
        guard isCurrent(generation) else { return .zero }
        return LiveHandoffTimeline.continuationOffset(end: end, clock: synchronizer.currentTime())
    }

    /// Holds the clock at the last queued sample once the renderer has played everything.
    @MainActor
    private func pauseWhenDrained(end: CMTime, generation: UInt64) -> Bool {
        guard isCurrent(generation), synchronizer.currentTime() >= end else { return false }
        synchronizer.setRate(0, time: end)
        return true
    }

    /// 音频持续落到播放时钟之后且压缩缓冲已见底时，把时钟停回已入队音频终点等待补缓冲。
    @MainActor
    private func pauseForRefill(at end: CMTime, generation: UInt64) -> Bool {
        guard isCurrent(generation) else { return false }
        let target = (end.isValid && end.isNumeric && CMTimeCompare(end, .zero) > 0) ? end : synchronizer.currentTime()
        synchronizer.setRate(0, time: target)
        return true
    }

    @MainActor
    private func reportSustainedUnderrun(generation: UInt64) {
        guard isCurrent(generation) else { return }
        LiveDiagnostics.record("player.sustainedUnderrun", fields: ["player": diagnosticID])
        onSustainedUnderrun?()
    }

    /// Consecutive undecodable tags after which the active source is replaced.
    private static let brokenSourceTagErrors = 30

    /// Buffered playback ended for good: show why and give the audio session back.
    @MainActor
    private func failBuffered(_ reason: String, generation: UInt64) {
        guard isCurrent(generation) else { return }
        state = .failed(reason)
        deactivateAudioSession()
    }

    /// 锁保护记录缓冲水位，不切主线程，避免 macOS 菜单/窗口拖动时主线程阻塞实时音频投递。
    private func reportBuffer(_ snapshot: LiveTagBuffer.Snapshot, renewing: Bool, generation: UInt64) {
        guard isCurrent(generation) else { return }
        statsLock.lock()
        _bufferedSeconds = snapshot.seconds
        _bufferedBytes = snapshot.bytes
        _isRenewingStream = renewing
        statsLock.unlock()
    }


    // MARK: - tag 分派与双轨解耦投递

    private struct DrainOutcome {
        var delivered = false
        var audioLateUnderrun = false
    }

    private func isSuspendedAudioLeadCapped(context: DecodeContext) -> Bool {
        guard isVideoOutputSuspended,
              context.continuous,
              context.decodeOnlyThrough == nil,
              context.didStartClock,
              !context.clockNeedsResume else { return false }
        return !LiveSuspendedAudioPacer.shouldAcceptMoreTags(
            audioQueuedEnd: context.lastAudioQueuedEnd,
            clock: synchronizer.currentTime(),
            rate: synchronizer.rate
        )
    }

    private func canAcceptMoreTags(context: DecodeContext) -> Bool {
        let splicing = context.decodeOnlyThrough != nil
        let videoCap = splicing ? Self.maxSplicePendingVideoCount : Self.maxPendingVideoCount
        let videoByteCap = splicing ? Self.maxSplicePendingVideoBytes : Self.maxPendingVideoBytes
        let videoRoom = isVideoOutputSuspended || (context.pendingVideoCount < videoCap && context.pendingVideoBytes < videoByteCap)
        let audioRoom = context.pendingAudioCount < Self.maxPendingAudioCount
        guard videoRoom && audioRoom else { return false }
        if isSuspendedAudioLeadCapped(context: context) {
            return false
        }
        // 稳态播放（非换流重叠消化）时，仅当至少一条渲染管线仍可接收数据时才继续从 LiveTagBuffer 抽包，
        // 把其余缓冲留在 LiveTagBuffer 中，避免将其抽成 0s 或把音视频时间差拉大到数秒。
        if !splicing, context.didStartClock, !context.clockNeedsResume {
            let videoReady = isVideoOutputSuspended || videoRenderer.isReadyForMoreMediaData
            let audioReady = audioRenderer.isReadyForMoreMediaData
            if !videoReady && !audioReady {
                return false
            }
        }
        return true
    }

    private func ingest(_ tag: FLVTag, context: DecodeContext, generation: UInt64) async throws {
        switch tag.type {
        case .video:
            try await handleVideo(tag, context: context, generation: generation)
        case .audio:
            try await handleAudio(tag, context: context, generation: generation)
        case .script:
            break  // onMetaData 暂不需要
        }
    }

    private func relativeTime(_ timestamp: UInt32, offsetMS: Int32 = 0, context: DecodeContext) -> CMTime {
        let base = context.timestampBase ?? 0
        let relative = (Int64(timestamp) - Int64(base)) + Int64(offsetMS)
        let shifted = CMTimeAdd(context.timeOffset, CMTime(value: relative, timescale: Self.timescale))
        return CMTimeMaximum(.zero, shifted)
    }

    private func handleVideo(_ tag: FLVTag, context: DecodeContext, generation: UInt64) async throws {
        guard let video = FLVVideoTag(payload: tag.payload) else {
            // FLV command frame (frameType == 5) 忽略即可；非 H.264（例如 HEVC）抛出不支持
            if let header = FLVVideoTag.Header(payload: tag.payload), !header.isCommandFrame, !header.isAVC {
                throw LivePlayerError.unsupportedCodec
            }
            return
        }

        switch video.packet {
        case .sequenceHeader(let record):
            guard let config = AVCConfig(record: record) else {
                throw LivePlayerError.unsupportedCodec
            }
            let format = try config.makeFormatDescription()
            context.videoFormat = format
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            await setVideoSize(CGSize(width: Int(dimensions.width), height: Int(dimensions.height)), generation: generation)

        case .nalus(let avcc):
            // 空帧（只有 5 字节头）CoreMedia 封装不了，跳过即可
            guard let format = context.videoFormat, !avcc.isEmpty else { return }
            // 必须从关键帧起播，否则首屏是花屏。
            // 时间基准也得落在这个关键帧上：前面的音频帧 / P 帧会被丢掉，
            // 若用它们当基准，关键帧的 PTS 会落在时钟的「未来」，画面要空等一个 GOP。
            if !context.didReceiveKeyframe {
                guard video.isKeyframe else { return }
                context.didReceiveKeyframe = true
                if context.timestampBase == nil {
                    context.timestampBase = tag.timestamp
                }
            }
            // 续接同源新连接：旧连接已播过的帧只用来建立解码参考
            let decodeOnly = context.decodeOnlyThrough.map { tag.timestamp <= $0 } ?? false
            if !decodeOnly { context.decodeOnlyThrough = nil }
            // 同一连接里 DTS 大幅回退说明时间轴重开了（推流端重连而 CDN 保留了连接）。
            // 不处理的话新帧全落在过去，画面冻住。续接的重叠帧本来就会回退，不算；
            // B 帧只影响 PTS，DTS 单调，也不会误触发。
            if !decodeOnly, let last = context.lastVideoTimestamp,
               Int64(tag.timestamp) < Int64(last) - Self.timelineRestartMS {
                context.awaitingRebase = true
                LiveDiagnostics.record("player.timelineRestart", fields: ["player": diagnosticID,
                    "stepMS": String(Int64(tag.timestamp) - Int64(last))])
            }
            if context.awaitingRebase {
                guard video.isKeyframe else { context.lastVideoTimestamp = tag.timestamp; return }
                await rebaseTimeline(at: tag.timestamp, context: context, generation: generation)
            }
            let dts = relativeTime(tag.timestamp, context: context)
            let pts = relativeTime(tag.timestamp, offsetMS: video.compositionTimeOffset, context: context)
            context.lastVideoTimestamp = tag.timestamp
            context.appendPendingVideo(DecodeContext.PendingVideo(
                avcc: avcc,
                format: format,
                pts: pts,
                dts: dts,
                timestamp: tag.timestamp,
                isKeyframe: video.isKeyframe,
                displayable: !decodeOnly
            ))

        case .end:
            break
        }
    }

    /// 在新时间轴的关键帧上重建映射：接在已排队媒体之后，时钟不归零、画面不黑屏。
    private func rebaseTimeline(at timestamp: UInt32, context: DecodeContext, generation: UInt64) async {
        let previousAudioEnd = context.lastAudioQueuedEnd ?? context.audioTimeline.lastEnd
        context.clearPendingVideo()
        context.clearPendingAudio()
        context.recentVideoGOP.clear()
        context.preRebaseWatermark = context.lastAudioTimestamp ?? context.lastVideoTimestamp
        context.postRebaseAudioCount = 0
        let anchorEnd = CMTimeMaximum(context.lastQueuedEnd, previousAudioEnd ?? .zero)
        context.timeOffset = await handoffOffset(after: anchorEnd, generation: generation)
        context.timestampBase = timestamp
        context.decodeOnlyThrough = nil
        context.dropAudioThrough = nil
        context.audioTimeline.preserveFloor(from: previousAudioEnd)
        context.drainDetector.reset()
        context.lastVideoTimestamp = nil
        context.lastAudioTimestamp = nil
        context.awaitingRebase = false
    }

    private func handleAudio(_ tag: FLVTag, context: DecodeContext, generation: UInt64) async throws {
        guard let audio = FLVAudioTag(payload: tag.payload) else { return }

        switch audio.packet {
        case .sequenceHeader(let config):
            guard let parsed = AACConfig(config: config) else { return }
            if context.audioFormat == nil || context.audioTimeline.sampleRate != parsed.sampleRate {
                context.audioTimeline.sampleRate = parsed.sampleRate
                context.resetAudioTimeline(preservingFloor: context.audioTimeline.lastEnd != nil)
                await preferHardwareSampleRate(parsed.sampleRate, generation: generation)
            }
            context.audioFormat = try parsed.makeFormatDescription()

        case .metadata:
            // 非音频元数据负载（如仅含 ID_FIL / ID_DSE 的水印信息）不产生活动样本，
            // 不能送入音频解码器，也不能推进合成 PTS 或影响时间戳回退检测。
            return

        case .raw(let frame):
            guard let format = context.audioFormat, context.didReceiveKeyframe, !frame.isEmpty else { return }
            if let through = context.dropAudioThrough {
                if tag.timestamp <= through { return }
                context.dropAudioThrough = nil
            }
            // 时间轴重启后短时间内可能仍有旧时间轴的高时间戳交错音频，丢弃以免把 PTS 拉到数百秒之后
            if context.preRebaseWatermark != nil {
                let base = Int64(context.timestampBase ?? 0)
                if Int64(tag.timestamp) > base + 60_000 { return }
                context.postRebaseAudioCount += 1
                if context.postRebaseAudioCount >= 10 {
                    context.preRebaseWatermark = nil
                    context.postRebaseAudioCount = 0
                }
            }
            // 时间轴重开：等视频在新关键帧上重建映射，旧基准下的音频会全挤到 0 点
            if let last = context.lastAudioTimestamp, Int64(tag.timestamp) < Int64(last) - Self.timelineRestartMS {
                context.awaitingRebase = true
            }
            if context.awaitingRebase { context.lastAudioTimestamp = tag.timestamp; return }
            context.lastAudioTimestamp = tag.timestamp
            let containerPTS = relativeTime(tag.timestamp, context: context)
            context.appendPendingAudio(DecodeContext.PendingAudio(
                frame: frame,
                format: format,
                timestamp: tag.timestamp,
                containerPTS: containerPTS,
                sampleRate: context.audioTimeline.sampleRate
            ))
        }
    }

    /// 音频优先非阻塞排空：先尽量填满音频硬件缓冲，再排空视频队列。
    /// 音频和视频彼此不等待对方，彻底消除视频队头阻塞导致的音频欠载卡顿。
    private func drainPendingMedia(
        context: DecodeContext,
        bufferedSeconds: Double,
        generation: UInt64,
        spliceProgress: LiveSpliceProgress?
    ) async throws -> DrainOutcome {
        var outcome = DrainOutcome()
        let audioOutcome = try await drainPendingAudio(
            context: context,
            bufferedSeconds: bufferedSeconds,
            generation: generation
        )
        outcome.delivered = outcome.delivered || audioOutcome.delivered
        outcome.audioLateUnderrun = audioOutcome.audioLateUnderrun
        guard isCurrent(generation) else { return outcome }
        let videoDelivered = try await drainPendingVideo(
            context: context,
            generation: generation,
            spliceProgress: spliceProgress
        )
        outcome.delivered = outcome.delivered || videoDelivered
        return outcome
    }

    private func drainPendingAudio(
        context: DecodeContext,
        bufferedSeconds: Double,
        generation: UInt64
    ) async throws -> DrainOutcome {
        var outcome = DrainOutcome()
        guard isCurrent(generation) else { return outcome }
        if consumeAudioReset() {
            context.clearPendingAudio()
            context.lastAudioQueuedEnd = nil
            statsLock.withLock { _lastAudioEndSeconds = nil }
            context.resetAudioTimeline(preservingFloor: false)
            context.audioStallDetector.reset()
            context.consecutiveAudioDrops = 0
        }
        let failedReason: String? = generationGate.withCurrent(generation) { () -> String? in
            guard audioRenderer.status == .failed else { return nil }
            let message = audioRenderer.error?.localizedDescription ?? "unknown"
            audioRenderer.flush()
            return message
        } ?? nil
        if let failedReason {
            context.clearPendingAudio()
            context.lastAudioQueuedEnd = nil
            statsLock.withLock { _lastAudioEndSeconds = nil }
            context.resetAudioTimeline(preservingFloor: false)
            context.audioStallDetector.reset()
            context.consecutiveAudioDrops = 0
            LiveDiagnostics.record("player.audioRendererFailed", fields: ["player": diagnosticID, "error": failedReason])
        }

        let now = ProcessInfo.processInfo.systemUptime
        while isCurrent(generation), let item = context.peekPendingAudio() {
            if !audioRenderer.isReadyForMoreMediaData {
                if synchronizer.rate == 0 {
                    if context.didStartClock {
                        await continueBufferedClock(context: context, generation: generation)
                        context.clockNeedsResume = false
                    } else {
                        await startClockIfNeeded(context: context, generation: generation)
                    }
                    guard isCurrent(generation), audioRenderer.isReadyForMoreMediaData else { break }
                } else {
                    break
                }
            }
            _ = context.popPendingAudio()
            let pts: CMTime
            switch context.audioTimeline.next(containerPTS: item.containerPTS) {
            case .emit(let emitted):
                pts = emitted
            case .reanchoredForward(let emitted, let gap):
                pts = emitted
                let (drops, jumps) = statsLock.withLock { () -> (Int, Int) in
                    _audioDriftJumpCount += 1
                    return (_audioDriftDropCount, _audioDriftJumpCount)
                }
                if now - context.lastDriftLogAt >= 10 {
                    context.lastDriftLogAt = now
                    LiveDiagnostics.record("player.audioDrift", fields: [
                        "player": diagnosticID, "kind": "forwardJump",
                        "gapMS": String(Int(gap * 1000)), "drops": String(drops), "jumps": String(jumps),
                    ])
                }
            case .droppedAhead(let ahead):
                let (drops, jumps) = statsLock.withLock { () -> (Int, Int) in
                    _audioDriftDropCount += 1
                    return (_audioDriftDropCount, _audioDriftJumpCount)
                }
                if now - context.lastDriftLogAt >= 10 {
                    context.lastDriftLogAt = now
                    LiveDiagnostics.record("player.audioDrift", fields: [
                        "player": diagnosticID, "kind": "dropAhead",
                        "aheadMS": String(Int(ahead * 1000)), "drops": String(drops), "jumps": String(jumps),
                    ])
                }
                continue
            }

            let sample = try makeAudioSampleBuffer(
                data: item.frame,
                format: item.format,
                pts: pts,
                sampleRate: item.sampleRate
            )
            let enqueued = generationGate.withCurrent(generation) { () -> Bool in
                guard !Task.isCancelled, audioRenderer.isReadyForMoreMediaData else { return false }
                audioRenderer.enqueue(sample)
                return true
            } ?? false
            guard enqueued else {
                statsLock.withLock { _audioDropCount += 1 }
                context.consecutiveAudioDrops += 1
                if context.consecutiveAudioDrops >= 2 {
                    generationGate.withCurrent(generation) { audioRenderer.flush() }
                    context.clearPendingAudio()
                    context.lastAudioQueuedEnd = nil
                    statsLock.withLock { _lastAudioEndSeconds = nil }
                    context.resetAudioTimeline(preservingFloor: false)
                    context.consecutiveAudioDrops = 0
                    context.audioStallDetector.reset()
                    LiveDiagnostics.record("player.audioDropped", fields: ["player": diagnosticID, "action": "flush"])
                }
                break
            }

            outcome.delivered = true
            context.consecutiveAudioDrops = 0
            context.audioStallDetector.reset()
            let end = CMTimeAdd(pts, CMSampleBufferGetDuration(sample))
            context.lastEnqueuedAudioTimestamp = item.timestamp
            context.lastAudioQueuedEnd = end
            statsLock.withLock { _lastAudioEndSeconds = end.seconds }
            context.lastQueuedEnd = CMTimeMaximum(context.lastQueuedEnd, end)

            if context.continuous && context.clockNeedsResume && context.didStartClock
                && (isVideoOutputSuspended || context.pendingVideoCount == 0) {
                await continueBufferedClock(context: context, generation: generation)
                context.clockNeedsResume = false
            }

            if context.continuous && context.didStartClock && !context.clockNeedsResume && synchronizer.rate > 0 {
                let lateUnderrun = context.drainDetector.recordAudioFrame(
                    endPTS: end,
                    clock: synchronizer.currentTime(),
                    bufferedSeconds: bufferedSeconds,
                    pendingAudioCount: context.pendingAudioCount,
                    sinceClockResume: now - context.clockResumedAt
                )
                if lateUnderrun {
                    outcome.audioLateUnderrun = true
                    break
                }
            }
        }

        if context.audioStallDetector.evaluate(
            isReady: audioRenderer.isReadyForMoreMediaData,
            hasPending: context.pendingAudioCount > 0,
            clock: synchronizer.currentTime(),
            lastQueuedEnd: context.lastAudioQueuedEnd,
            now: now
        ) {
            _ = context.popPendingAudio()
            context.audioStallDetector.reset()
            context.consecutiveAudioDrops += 1
            statsLock.withLock { _audioDropCount += 1 }
            if context.consecutiveAudioDrops >= 2 {
                generationGate.withCurrent(generation) { audioRenderer.flush() }
                context.clearPendingAudio()
                context.lastAudioQueuedEnd = nil
                statsLock.withLock { _lastAudioEndSeconds = nil }
                context.resetAudioTimeline(preservingFloor: false)
                context.consecutiveAudioDrops = 0
                LiveDiagnostics.record("player.audioDropped", fields: ["player": diagnosticID, "action": "flush"])
            } else {
                LiveDiagnostics.record("player.audioDropped", fields: ["player": diagnosticID, "action": "dropOne"])
            }
        }

        return outcome
    }

    private func drainPendingVideo(
        context: DecodeContext,
        generation: UInt64,
        spliceProgress: LiveSpliceProgress?
    ) async throws -> Bool {
        var delivered = false
        guard isCurrent(generation) else { return false }

        if isVideoOutputSuspended {
            // iOS 后台纯音频 / macOS 窗口被遮挡最小化（非悬浮窗）时跳过视频硬解入队，
            // 同时仅缓存最近单个压缩 GOP，切回时零等待重放并重建参考帧。
            context.videoWasSuspended = true
            while isCurrent(generation), let item = context.popPendingVideo() {
                context.recentVideoGOP.record(item, isKeyframe: item.isKeyframe, bytes: item.bytes)
                context.needsSyncSample = true
                context.lastEnqueuedVideoTimestamp = item.timestamp
                spliceProgress?.update(lastVideo: item.timestamp, base: context.timestampBase)
                delivered = true
                if item.displayable {
                    context.lastQueuedEnd = CMTimeMaximum(context.lastQueuedEnd,
                        CMTimeAdd(item.pts, CMTime(seconds: 1.0 / 60, preferredTimescale: 60000)))
                    if context.continuous && context.clockNeedsResume {
                        await continueBufferedClock(context: context, generation: generation)
                        context.clockNeedsResume = false
                    }
                    if !context.didStartClock { await startClockIfNeeded(context: context, generation: generation) }
                }
            }
            context.lastVideoQueuedEnd = nil
            statsLock.withLock { _lastVideoEndSeconds = nil }
            context.videoStallDetector.reset()
            return delivered
        }

        if context.videoWasSuspended {
            context.videoWasSuspended = false
            await resumeVideoAfterSuspension(context: context, generation: generation)
            guard isCurrent(generation) else { return delivered }
        }

        let renderer = videoRenderer
        // 解码器被系统收回（后台、资源不足、切显卡/显示路径）时渲染器进入 failed，flush 后参考帧都没了。
        // 下一个关键帧之前的帧解不出来，送进去只会花屏或继续失败。
        let flushed = generationGate.withCurrent(generation) { () -> Bool in
            guard renderer.status == .failed else { return false }
            renderer.flush()
            return true
        } ?? false
        if flushed {
            context.clearPendingVideo()
            context.recentVideoGOP.clear()
            context.lastVideoQueuedEnd = nil
            statsLock.withLock { _lastVideoEndSeconds = nil }
            context.needsSyncSample = true
            context.videoStallDetector.reset()
            LiveDiagnostics.record("player.rendererFlushed", fields: ["player": diagnosticID])
        }

        let now = ProcessInfo.processInfo.systemUptime
        while isCurrent(generation), let item = context.peekPendingVideo() {
            if context.needsSyncSample {
                guard item.isKeyframe else {
                    _ = context.popPendingVideo()
                    continue
                }
                context.needsSyncSample = false
            }
            if !renderer.isReadyForMoreMediaData {
                if synchronizer.rate == 0 {
                    if context.didStartClock {
                        await continueBufferedClock(context: context, generation: generation)
                        context.clockNeedsResume = false
                    } else {
                        await startClockIfNeeded(context: context, generation: generation)
                    }
                    guard isCurrent(generation), renderer.isReadyForMoreMediaData else { break }
                } else {
                    break
                }
            }
            let sample = try makeSampleBuffer(
                data: item.avcc,
                format: item.format,
                pts: item.pts,
                dts: item.dts,
                isKeyframe: item.isKeyframe,
                decodeOnly: !item.displayable
            )
            let enqueued = generationGate.withCurrent(generation) { () -> Bool in
                guard !Task.isCancelled, renderer.isReadyForMoreMediaData else { return false }
                renderer.enqueue(sample)
                return true
            } ?? false
            guard enqueued else { break }

            _ = context.popPendingVideo()
            context.recentVideoGOP.record(item, isKeyframe: item.isKeyframe, bytes: item.bytes)
            delivered = true
            context.videoStallDetector.reset()
            context.lastEnqueuedVideoTimestamp = item.timestamp
            spliceProgress?.update(lastVideo: item.timestamp, base: context.timestampBase)
            #if os(iOS)
            pipFrames.append(sample, generation: generation)
            #endif
            // 只解码的帧不推进时间轴，也不能把暂停的时钟拉起来
            guard item.displayable else { continue }
            let videoEnd = CMTimeAdd(item.pts, CMTime(seconds: 1.0 / 60, preferredTimescale: 60000))
            context.lastVideoQueuedEnd = context.lastVideoQueuedEnd.map { CMTimeMaximum($0, videoEnd) } ?? videoEnd
            if let vEnd = context.lastVideoQueuedEnd?.seconds {
                statsLock.withLock { _lastVideoEndSeconds = vEnd }
            }
            context.lastQueuedEnd = CMTimeMaximum(context.lastQueuedEnd, videoEnd)
            if context.continuous && context.clockNeedsResume {
                await continueBufferedClock(context: context, generation: generation)
                context.clockNeedsResume = false
            }
            if !context.didStartClock { await startClockIfNeeded(context: context, generation: generation) }
        }

        if context.videoStallDetector.evaluate(
            isReady: renderer.isReadyForMoreMediaData,
            hasPending: context.pendingVideoCount > 0,
            clock: synchronizer.currentTime(),
            lastQueuedEnd: context.lastVideoQueuedEnd,
            now: now
        ) {
            if context.didStartClock, synchronizer.rate > 0, audioRenderer.status != .failed {
                // 仅当渲染器已播完所有已入队帧仍持续拒收超过阈值时，重建视频解码参考帧，绝不误杀正常 HWM→LWM 迟滞
                await recoverVideoRendererOnly(context: context, generation: generation)
            } else {
                await resyncToLive(context: context, generation: generation, reason: "videoStall")
            }
        }

        return delivered
    }

    /// 让硬件采样率尽量跟上流的采样率。
    ///
    /// 真机扬声器/听筒经常锁在 48kHz，44.1kHz 的 AAC 就要在很小的 IO 缓冲里重采样，
    /// 听感是周期性卡顿。模拟器不走这条硬件通路，所以只有真机明显。
    /// 仅在本播放器独占音频会话时调整；多路播放保持共同输出采样率。
    @MainActor
    private func preferHardwareSampleRate(_ sampleRate: Double, generation: UInt64) {
        guard isCurrent(generation) else { return }
        #if os(iOS)
        PlaybackAudioSession.shared.preferSampleRate(sampleRate, owner: audioSessionOwner)
        #endif
    }

    // MARK: - CMSampleBuffer 构造

    /// 让 CoreMedia 自行用 kCFAllocatorDefault 分配并托管内存，避免跨分配器释放。
    private func makeBlockBuffer(from data: Data) throws -> CMBlockBuffer {
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let blockBuffer else {
            throw LivePlayerError.sampleBufferFailed(status)
        }
        status = data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return noErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        guard status == noErr else {
            throw LivePlayerError.sampleBufferFailed(status)
        }
        return blockBuffer
    }

    private func makeSampleBuffer(
        data: Data,
        format: CMVideoFormatDescription,
        pts: CMTime,
        dts: CMTime,
        isKeyframe: Bool,
        decodeOnly: Bool = false
    ) throws -> CMSampleBuffer {
        let blockBuffer = try makeBlockBuffer(from: data)

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: dts
        )
        var sampleSize = data.count
        var sampleBuffer: CMSampleBuffer?

        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw LivePlayerError.sampleBufferFailed(status)
        }

        // 缺省值是「同步帧」。非关键帧不写 true 的话，B 帧会被显示层当成关键帧，花屏或抖动。
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            let notSync: CFBoolean = isKeyframe ? kCFBooleanFalse : kCFBooleanTrue
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(notSync).toOpaque()
            )
            if decodeOnly {
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }
        return sampleBuffer
    }

    private func makeAudioSampleBuffer(
        data: Data,
        format: CMAudioFormatDescription,
        pts: CMTime,
        sampleRate: Double
    ) throws -> CMSampleBuffer {
        let blockBuffer = try makeBlockBuffer(from: data)

        // AAC 每包固定 1024 帧，时长按流的真实采样率计算
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1024, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleSize = data.count
        var sampleBuffer: CMSampleBuffer?

        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw LivePlayerError.sampleBufferFailed(status)
        }
        return sampleBuffer
    }

    // MARK: - 背压等待与管线恢复

    /// 一次性线程安全唤醒器，配合 requestMediaDataWhenReady 实现零轮询事件驱动背压。
    private final class ReadyWaiter: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var finished = false

        var isFinished: Bool {
            lock.lock()
            defer { lock.unlock() }
            return finished
        }

        func attach(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if finished { return false }
            self.continuation = continuation
            return true
        }

        func finish() -> Bool {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return false
            }
            finished = true
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume()
            return true
        }
    }

    /// 仅在 `readyQueue` 上串行读写的监听状态，杜绝重复注册或漏调 `stopRequestingMediaData()`。
    private final class ReadyRegistrationState: @unchecked Sendable {
        var videoRegistered = false
        var audioRegistered = false
        var timeoutItem: DispatchWorkItem?
    }

    private struct SendableBox<T>: @unchecked Sendable {
        let value: T
    }

    private final class WeakBox<T: AnyObject>: @unchecked Sendable {
        weak var value: T?
        init(_ value: T) { self.value = value }
    }

    /// 事件驱动双路背压等待：监听需要的视频/音频渲染器，任一腾出空位、进入 failed、
    /// 超时或任务取消即刻唤醒；全部注册与反注册在 `readyQueue` 串行执行，彻底消除竞态与高频 Task 分配。
    private func waitForAnyRoom(video waitVideo: Bool, audio waitAudio: Bool, generation: UInt64, limit: TimeInterval = 0.25) async {
        guard isCurrent(generation), waitVideo || waitAudio else { return }
        let vRenderer = videoRenderer
        let aRenderer = audioRenderer
        if waitVideo && (vRenderer.isReadyForMoreMediaData || vRenderer.status == .failed || isVideoOutputSuspended) { return }
        if waitAudio && (aRenderer.isReadyForMoreMediaData || aRenderer.status == .failed) { return }

        let waiter = ReadyWaiter()
        let state = ReadyRegistrationState()
        let queue = readyQueue
        let vBox = SendableBox(value: vRenderer)
        let aBox = SendableBox(value: aRenderer)
        let weakSelf = WeakBox(self)

        let stopAll: @Sendable () -> Void = {
            state.timeoutItem?.cancel()
            state.timeoutItem = nil
            if state.videoRegistered {
                state.videoRegistered = false
                vBox.value.stopRequestingMediaData()
            }
            if state.audioRegistered {
                state.audioRegistered = false
                aBox.value.stopRequestingMediaData()
            }
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if !waiter.attach(continuation) {
                    continuation.resume()
                    return
                }
                queue.async {
                    // 若 onCancel 已抢先完成，绝不再注册 requestMediaDataWhenReady
                    guard !waiter.isFinished else { return }
                    guard let player = weakSelf.value, player.isCurrent(generation) else {
                        if waiter.finish() { stopAll() }
                        return
                    }
                    let videoDone = waitVideo && (vBox.value.isReadyForMoreMediaData || vBox.value.status == .failed || player.isVideoOutputSuspended)
                    let audioDone = waitAudio && (aBox.value.isReadyForMoreMediaData || aBox.value.status == .failed)
                    if videoDone || audioDone {
                        if waiter.finish() { stopAll() }
                        return
                    }
                    if waitVideo {
                        state.videoRegistered = true
                        vBox.value.requestMediaDataWhenReady(on: queue) {
                            let player = weakSelf.value
                            let done = player?.isCurrent(generation) != true
                                || player?.isVideoOutputSuspended == true
                                || vBox.value.isReadyForMoreMediaData
                                || vBox.value.status == .failed
                            if done, waiter.finish() { stopAll() }
                        }
                    }
                    if waitAudio, !waiter.isFinished {
                        state.audioRegistered = true
                        aBox.value.requestMediaDataWhenReady(on: queue) {
                            let done = weakSelf.value?.isCurrent(generation) != true
                                || aBox.value.isReadyForMoreMediaData
                                || aBox.value.status == .failed
                            if done, waiter.finish() { stopAll() }
                        }
                    }
                    guard !waiter.isFinished else { return }
                    let item = DispatchWorkItem {
                        if waiter.finish() { stopAll() }
                    }
                    state.timeoutItem = item
                    queue.asyncAfter(deadline: .now() + max(0.01, limit), execute: item)
                }
            }
        } onCancel: {
            queue.async {
                if waiter.finish() { stopAll() }
            }
        }
    }

    /// 切回可见窗口/前台恢复视频输出前，仅刷掉可能已过期或失效的视频渲染器（保留最后一帧不黑屏），
    /// 返回当前同步器时钟以决定重放 GOP 中哪些帧只解码不显示。
    @MainActor
    private func flushVideoForResume(generation: UInt64) async -> CMTime? {
        guard isCurrent(generation) else { return nil }
        await scheduleVideoFlush(removingImage: false).value
        guard isCurrent(generation) else { return nil }
        #if os(iOS)
        pipFrames.reset(streamGeneration: generation)
        #endif
        return synchronizer.currentTime()
    }

    private func resumeVideoAfterSuspension(context: DecodeContext, generation: UInt64) async {
        guard let clock = await flushVideoForResume(generation: generation), isCurrent(generation) else { return }
        context.lastVideoQueuedEnd = nil
        statsLock.withLock { _lastVideoEndSeconds = nil }
        context.videoStallDetector.reset()
        let replay = context.recentVideoGOP.replayFrames(
            clock: clock,
            pts: { $0.pts },
            markDecodeOnly: { $0.asDecodeOnly() }
        )
        context.recentVideoGOP.clear()
        let decodeOnlyCount: Int
        if !replay.isEmpty {
            decodeOnlyCount = replay.reduce(0) { $0 + ($1.displayable ? 0 : 1) }
            context.prependPendingVideo(replay)
            context.needsSyncSample = false
        } else {
            decodeOnlyCount = 0
            context.needsSyncSample = true
        }
        LiveDiagnostics.record("player.videoResumed", fields: [
            "player": diagnosticID,
            "gopFrames": String(replay.count),
            "decodeOnly": String(decodeOnlyCount),
            "fallbackSync": String(replay.isEmpty),
            "clock": String(format: "%.1f", clock.seconds),
        ])
    }

    /// 音频和时钟健康时，仅刷掉卡住的视频渲染器并等待下一个关键帧，全程不断音、不归零时钟。
    @MainActor
    private func recoverVideoRendererOnly(context: DecodeContext, generation: UInt64) async {
        guard isCurrent(generation) else { return }
        await scheduleVideoFlush(removingImage: false).value
        guard isCurrent(generation) else { return }
        #if os(iOS)
        pipFrames.reset(streamGeneration: generation)
        #endif
        context.clearPendingVideo()
        context.recentVideoGOP.clear()
        context.lastVideoQueuedEnd = nil
        statsLock.withLock { _lastVideoEndSeconds = nil }
        context.needsSyncSample = true
        context.videoStallDetector.reset()
        let count = statsLock.withLock { () -> Int in
            _videoRecoverCount += 1
            return _videoRecoverCount
        }
        LiveDiagnostics.record("player.videoRecovered", fields: [
            "player": diagnosticID,
            "count": String(count),
            "clock": String(format: "%.1f", synchronizer.currentTime().seconds),
        ])
    }

    @MainActor
    private func resyncToLive(context: DecodeContext, generation: UInt64, reason: String = "unknown") async {
        guard isCurrent(generation) else { return }
        LiveDiagnostics.record("player.resync", fields: [
            "player": diagnosticID,
            "reason": reason,
            "pipeline": pipelineDiagnostics,
        ])
        synchronizer.setRate(0, time: .zero)
        await scheduleVideoFlush(removingImage: false).value
        // A new stream may have started while the renderer's async flush completed.
        guard isCurrent(generation) else { return }
        audioRenderer.flush()
        #if os(iOS)
        pipFrames.reset(streamGeneration: generation)
        #endif
        context.clearPendingVideo()
        context.clearPendingAudio()
        context.recentVideoGOP.clear()
        context.videoWasSuspended = false
        statsLock.withLock {
            _lastAudioEndSeconds = nil
            _lastVideoEndSeconds = nil
        }
        context.didStartClock = false
        context.didReceiveKeyframe = false
        context.clockNeedsResume = false
        context.clockResumedAt = 0
        context.timestampBase = nil
        context.timeOffset = .zero
        context.lastQueuedEnd = .zero
        context.lastAudioQueuedEnd = nil
        context.lastVideoQueuedEnd = nil
        context.lastVideoTimestamp = nil
        context.lastAudioTimestamp = nil
        context.lastEnqueuedVideoTimestamp = nil
        context.lastEnqueuedAudioTimestamp = nil
        context.decodeOnlyThrough = nil
        context.dropAudioThrough = nil
        context.needsSyncSample = false
        context.awaitingRebase = false
        context.preRebaseWatermark = nil
        context.postRebaseAudioCount = 0
        context.videoStallDetector.reset()
        context.audioStallDetector.reset()
        context.consecutiveAudioDrops = 0
        context.resetAudioTimeline(preservingFloor: false)
        statsLock.withLock { _resyncCount += 1 }
    }

    var resyncCount: Int {
        statsLock.lock()
        defer { statsLock.unlock() }
        return _resyncCount
    }

    @MainActor
    private func continueBufferedClock(context: DecodeContext, generation: UInt64) {
        guard isCurrent(generation), context.didStartClock else { return }
        if synchronizer.rate == 0 {
            synchronizer.setRate(1, time: synchronizer.currentTime())
            context.clockResumedAt = ProcessInfo.processInfo.systemUptime
            context.drainDetector.reset()
        }
        if state != .playing { state = .playing }
    }

    @MainActor
    private func startClockIfNeeded(context: DecodeContext, generation: UInt64) {
        guard isCurrent(generation) else { return }
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        let now = ProcessInfo.processInfo.systemUptime
        guard !context.didStartClock else {
            if synchronizer.rate == 0 {
                synchronizer.setRate(1.0, time: synchronizer.currentTime())
                context.clockResumedAt = now
                context.drainDetector.reset()
            }
            return
        }
        context.didStartClock = true
        context.clockResumedAt = now
        context.drainDetector.reset()
        recoveryPolicy.playbackStarted(at: now)
        synchronizer.setRate(1.0, time: .zero)
        state = .playing
    }

}

// MARK: - SwiftUI 桥接

/// 把 AVSampleBufferDisplayLayer 挂到 SwiftUI 视图树
#if os(iOS)
struct FLVVideoLayerView: UIViewRepresentable {
    let player: FLVLivePlayer
    var enabled = true

    func makeUIView(context: Context) -> LayerHostView {
        let view = LayerHostView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.hostedLayer = enabled ? player.displayLayer : nil
        return view
    }

    func updateUIView(_ uiView: LayerHostView, context: Context) {
        uiView.hostedLayer = enabled ? player.displayLayer : nil
    }

    static func dismantleUIView(_ uiView: LayerHostView, coordinator: ()) {
        uiView.hostedLayer = nil
    }

    final class LayerHostView: UIView {
        var hostedLayer: AVSampleBufferDisplayLayer? {
            didSet {
                if oldValue === hostedLayer, hostedLayer?.superlayer === layer { return }
                if oldValue?.superlayer === layer { oldValue?.removeFromSuperlayer() }
                if let hostedLayer {
                    layer.addSublayer(hostedLayer)
                    setNeedsLayout()
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // 不依赖任何屏幕尺寸假设，始终跟随自身 bounds
            guard hostedLayer?.superlayer === layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedLayer?.frame = bounds
            CATransaction.commit()
        }
    }
}
#else
struct FLVVideoLayerView: NSViewRepresentable {
    let player: FLVLivePlayer
    var floating = false

    func makeNSView(context: Context) -> LayerHostView {
        let view = LayerHostView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        if floating == player.isInFloatingWindow { view.hostedLayer = player.displayLayer }
        return view
    }

    func updateNSView(_ nsView: LayerHostView, context: Context) {
        guard floating == player.isInFloatingWindow else { return }
        nsView.hostedLayer = player.displayLayer
    }

    final class LayerHostView: NSView {
        var hostedLayer: AVSampleBufferDisplayLayer? {
            didSet {
                if oldValue === hostedLayer, hostedLayer?.superlayer === layer { return }
                if oldValue?.superlayer === layer { oldValue?.removeFromSuperlayer() }
                if let hostedLayer { layer?.addSublayer(hostedLayer) }
                needsLayout = true
            }
        }

        override func layout() {
            super.layout()
            // A hidden inline view must not overwrite the floating view's geometry.
            guard let hostedLayer, let layer else { return }
            VideoLayerLayout.resize(hostedLayer, ownedBy: layer, bounds: bounds)
        }
    }
}
#endif
