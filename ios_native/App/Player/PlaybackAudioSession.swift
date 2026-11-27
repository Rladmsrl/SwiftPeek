import Foundation
#if os(iOS)
import AVFAudio
#endif

/// A player releases only its own lease. Stopping one stream must not deactivate
/// the application audio session while another live stream or replay still uses it.
@MainActor
final class PlaybackAudioSession {
    static let shared = PlaybackAudioSession()
    private(set) var owners: Set<UUID> = []
    private var isActive = false
    private let activate: () throws -> Void
    private let deactivate: () throws -> Void
    private let setSampleRate: (Double) throws -> Void
    #if os(iOS)
    private struct Listener {
        let onInterruptionBegan: () -> Void
        let onInterruptionEnded: () -> Void
        let onRouteLost: () -> Void
    }
    private var listeners: [UUID: Listener] = [:]
    private var observingSystemNotifications = false
    private var systemObservers: [any NSObjectProtocol] = []
    #endif

    init(activate: @escaping () throws -> Void = {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback)
        try session.setActive(true)
        #endif
    }, deactivate: @escaping () throws -> Void = {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }, setSampleRate: @escaping (Double) throws -> Void = { rate in
        #if os(iOS)
        try AVAudioSession.sharedInstance().setPreferredSampleRate(rate)
        #endif
    }) {
        self.activate = activate
        self.deactivate = deactivate
        self.setSampleRate = setSampleRate
    }

    func acquire(_ owner: UUID) {
        #if os(iOS)
        installSystemObserversIfNeeded()
        #endif
        let inserted = owners.insert(owner).inserted
        guard inserted || !isActive else { return }
        if !isActive {
            do {
                try activate()
                isActive = true
            } catch {
                // 保持 owner 登记（例如来电中断期间起播），待系统中断结束且允许恢复时自动激活。
            }
        }
    }

    func release(_ owner: UUID) {
        #if os(iOS)
        listeners.removeValue(forKey: owner)
        #endif
        guard owners.remove(owner) != nil, owners.isEmpty else { return }
        if isActive {
            try? deactivate()
            isActive = false
        }
    }

    func preferSampleRate(_ rate: Double, owner: UUID) {
        // A new room must not reconfigure hardware used by another live room.
        guard owners.count == 1, owners.contains(owner) else { return }
        try? setSampleRate(rate)
    }

    #if os(iOS)
    /// 自研音频渲染器（AVSampleBufferAudioRenderer）不会自动响应来电中断或耳机拔出；
    /// 在此统一监听系统通知，恢复会话后回调渲染器重对齐，耳机拔出时通知播放器静音/暂停。
    func register(
        owner: UUID,
        onInterruptionBegan: @escaping () -> Void = {},
        onInterruptionEnded: @escaping () -> Void,
        onRouteLost: @escaping () -> Void
    ) {
        installSystemObserversIfNeeded()
        listeners[owner] = Listener(
            onInterruptionBegan: onInterruptionBegan,
            onInterruptionEnded: onInterruptionEnded,
            onRouteLost: onRouteLost
        )
    }

    private func installSystemObserversIfNeeded() {
        guard !observingSystemNotifications else { return }
        observingSystemNotifications = true
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        systemObservers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
                let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                MainActor.assumeIsolated {
                    guard let self, let rawType,
                          let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                    switch type {
                    case .began:
                        self.isActive = false
                        for listener in Array(self.listeners.values) { listener.onInterruptionBegan() }
                    case .ended:
                        guard !self.owners.isEmpty else { return }
                        let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                        guard options.contains(.shouldResume) else { return }
                        if (try? self.activate()) != nil { self.isActive = true }
                        for listener in Array(self.listeners.values) { listener.onInterruptionEnded() }
                    @unknown default:
                        break
                    }
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
                let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                MainActor.assumeIsolated {
                    guard let self, let rawReason,
                          AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable,
                          !self.owners.isEmpty else { return }
                    for listener in Array(self.listeners.values) { listener.onRouteLost() }
                }
            },
        ]
    }
    #endif
}

/// Suspend ordinary playback while the multi-watch workspace owns the screen.
/// Callbacks live with the sessions, including pages hidden behind another tab.
@MainActor
final class MobilePlaybackInterruption {
    static let shared = MobilePlaybackInterruption()
    private var callbacks: [UUID: (Bool) -> Void] = [:]
    private(set) var isActive = false

    func observe(_ callback: @escaping (Bool) -> Void) -> UUID {
        let id = UUID()
        callbacks[id] = callback
        callback(isActive)
        return id
    }
    func remove(_ id: UUID?) {
        if let id { callbacks.removeValue(forKey: id) }
    }
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        for callback in Array(callbacks.values) { callback(active) }
    }
}

/// 单画面播放（直播间、录像页）的前台归属。
@MainActor
protocol ForegroundPlaybackParticipant: AnyObject {
    /// `false`：让出播放，暂停并记住是否需要续播；`true`：重新拿到播放，按记住的意图续播。
    func foregroundPlaybackChanged(owned: Bool)
}

/// 同一时间只有一个单画面页面在播。切 Tab 不停播，但后打开、重新出现或用户点了播放的
/// 页面会接管，之前的页面暂停；回到那个页面时它再接管回来，不重新加载房间。
/// 多画面由 `MobilePlaybackInterruption` 单独管理，两者叠加。
@MainActor
final class ForegroundPlayback {
    static let shared = ForegroundPlayback()
    private(set) weak var owner: (any ForegroundPlaybackParticipant)?

    func claim(_ participant: any ForegroundPlaybackParticipant) {
        guard owner !== participant else { return }
        let previous = owner
        owner = participant
        previous?.foregroundPlaybackChanged(owned: false)
        participant.foregroundPlaybackChanged(owned: true)
    }

    /// 页面真正关闭时调用。被让出的其他页面不会因此自动恢复，等它们自己的页面出现再接管。
    func release(_ participant: any ForegroundPlaybackParticipant) {
        if owner === participant { owner = nil }
    }
}
