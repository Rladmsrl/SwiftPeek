import AppKit
import SimpleLiveKit
import SwiftUI

/// A window owns its playback session. Reconnection never depends on view onChange order.
@MainActor
@Observable
final class MacRoomSession {
    let roomID: String
    private(set) var store: RoomStore
    let player = FLVLivePlayer()
    let pip = PiPController()
    var pipActive = false { didSet { updateVisibility() } }
    var isWorking = false
    /// Minimized, covered or on another Space. Danmaku and video decode output pause while hidden so audio never stalls.
    var windowOccluded = false { didSet { updateVisibility() } }
    @ObservationIgnored weak var window: NSWindow?
    private var opened = false
    /// A window can disappear and reappear without closing; the old store's danmaku is gone by then.
    private var wasClosed = false
    private var generation = 0
    private var operation: Task<Void, Never>?
    private var telemetry: Task<Void, Never>?
    private var videoSuspendTask: Task<Void, Never>?
    /// 短暂切应用（1~2 秒内切回）不暂停视频输出，避免无谓的 flush 与重解。
    private static let videoSuspendGrace: Duration = .seconds(1.5)
    private var settings: AppSettings?
    private var library: LibraryStore?

    init(roomID: String) {
        self.roomID = roomID
        store = RoomStore(roomID: roomID)
    }

    func open(settings: AppSettings, library: LibraryStore) {
        guard !opened else { return }
        opened = true
        MacSessionRegistry.register(self)
        var selection: RoomStore.Selection?
        if wasClosed {
            selection = store.playbackSelection
            store = RoomStore(roomID: roomID)
        }
        updateVisibility()
        self.settings = settings
        self.library = library
        player.volume = settings.playerVolume
        pip.attach(player: player, automatic: false, settings: settings)
        pip.danmakuSnapshot = { [weak self, weak settings] in
            guard let self, let settings else { return PiPDanmakuSnapshot() }
            return PiPDanmakuSnapshot(messages: self.store.messages, settings: settings.danmakuSettings,
                                      isVisible: settings.pictureInPictureDanmaku && self.store.isDanmakuVisible,
                                      sourceID: self.roomID)
        }
        pip.onRequestPlay = { [weak self] in self?.play() }
        pip.onRequestPause = { [weak self] in self?.togglePlayback() }
        pip.onStateChange = { [weak self] in self?.pipActive = $0 }
        player.onNeedsFreshStream = { [weak self] in self?.reconnect() }
        player.onSmartLines = { [weak self] in
            guard let self, self.opened, !self.isWorking else { return nil }
            return self.store.smartLines
        }
        player.onPrepareStream = { [weak self] request in
            guard let self, self.opened else { throw CancellationError() }
            return try await self.store.prepareReplacementStream(request)
        }
        player.onCommitStream = { [weak self] selection in
            guard let self, self.opened else { return }
            self.store.commitReplacementStream(selection)
        }
        player.onSustainedUnderrun = { [weak self] in self?.lowerQualityForWeakNetwork() }
        LiveDiagnostics.record("room.open", roomID: roomID, fields: ["player": player.diagnosticID])
        loadRoom(autoplay: settings.autoPlay, selection: selection)
        telemetry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, self.opened else { return }
                self.snapshot(event: "player.heartbeat")
            }
        }
    }

    private func loadRoom(autoplay: Bool, selection: RoomStore.Selection? = nil) {
        guard let settings, let library else { return }
        let token = beginOperation()
        let store = self.store
        store.configure(settings: settings, library: library)
        operation = Task { [weak self] in
            await store.load(selection: selection)
            guard let self, self.isCurrent(token) else { return }
            self.isWorking = false
            self.snapshot(event: "room.loaded")
            if self.yieldToOpenWindow() { return }
            if autoplay, let url = store.currentStreamURL {
                self.player.start(url: url, headers: store.playURL?.headers)
            }
        }
    }

    /// An alias or short room number can resolve to a room that is already open in
    /// another window. Bring that window forward instead of playing the room twice.
    private func yieldToOpenWindow() -> Bool {
        guard let resolved = store.detail?.roomID,
              let other = MacSessionRegistry.room(resolvedID: resolved, excluding: self) else { return false }
        LiveDiagnostics.record("room.duplicateWindow", roomID: roomID, fields: ["resolved": resolved])
        other.window?.deminiaturize(nil)
        other.window?.makeKeyAndOrderFront(nil)
        let mine = window
        close()
        mine?.close()
        return true
    }

    /// Manual retry rechecks room info and obtains fresh URLs, including a room that went live later.
    func retry() {
        guard opened, !isWorking else { return }
        player.stop()
        let oldStore = store
        let selection = oldStore.playbackSelection
        Task { await oldStore.stop() }
        store = RoomStore(roomID: roomID)
        updateVisibility()
        loadRoom(autoplay: true, selection: selection)
    }

    /// 悬浮小窗仍可见画面与弹幕；仅当主窗口被遮挡/最小化且未开小窗时暂停弹幕，
    /// 并在短延迟后暂停视频渲染输出，避免阻塞音频的同时消除快速切换应用带来的画面定格。
    private func updateVisibility() {
        let hidden = windowOccluded && !pipActive
        store.setDanmakuDeliveryEnabled(!hidden)
        if hidden {
            guard opened, !player.isVideoOutputSuspended, videoSuspendTask == nil else { return }
            videoSuspendTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: Self.videoSuspendGrace) } catch { return }
                guard let self, self.opened, self.windowOccluded && !self.pipActive else { return }
                self.videoSuspendTask = nil
                self.player.isVideoOutputSuspended = true
                LiveDiagnostics.record("room.visibility", roomID: self.roomID, fields: [
                    "player": self.player.diagnosticID,
                    "occluded": "true",
                    "pip": "false",
                    "vSusp": "true",
                ])
            }
        } else {
            videoSuspendTask?.cancel()
            videoSuspendTask = nil
            if player.isVideoOutputSuspended {
                player.isVideoOutputSuspended = false
                LiveDiagnostics.record("room.visibility", roomID: roomID, fields: [
                    "player": player.diagnosticID,
                    "occluded": String(windowOccluded),
                    "pip": String(pipActive),
                    "vSusp": "false",
                ])
            }
        }
    }

    /// Resume using a fresh signed URL without discarding the user's choices.
    func play() {
        guard opened, !isWorking else { return }
        guard store.detail?.isLiving == true, !store.qualities.isEmpty else { retry(); return }
        let token = beginOperation()
        let store = self.store
        operation = Task { [weak self] in
            let fresh = await store.refreshStreamURL(rotateLine: false)
            guard let self, self.isCurrent(token) else { return }
            self.isWorking = false
            if let fresh { self.player.start(url: fresh, headers: store.playURL?.headers) }
            else { self.player.abortReconnect(reason: store.offlineNotice ?? store.danmakuNotice ?? "取流失败") }
        }
    }

    func togglePlayback() {
        if player.isActive || isWorking {
            generation += 1
            operation?.cancel()
            operation = nil
            store.cancelPendingStreamRequest()
            isWorking = false
            player.stop()
        } else { play() }
    }

    func chooseQuality(_ index: Int) {
        guard opened, !isWorking, index != store.selectedQualityIndex else { return }
        let wasActive = player.isActive
        let token = beginOperation()
        let store = self.store
        operation = Task { [weak self] in
            let changed = await store.selectQuality(index)
            guard let self, self.isCurrent(token) else { return }
            self.isWorking = false
            if changed, wasActive, let url = store.currentStreamURL {
                self.player.start(url: url, headers: store.playURL?.headers)
            }
        }
    }

    /// Weak-network downgrade applies to this window only; the default preference is untouched.
    private func lowerQualityForWeakNetwork() {
        guard opened, !isWorking, player.isActive, settings?.autoLowerQuality == true,
              let index = store.lowerQualityIndex else { return }
        let name = store.qualities[index].quality
        LiveDiagnostics.record("room.autoLowerQuality", roomID: roomID, fields: ["quality": name])
        let token = beginOperation()
        let store = self.store
        operation = Task { [weak self] in
            let changed = await store.selectQuality(index, remember: false)
            guard let self, self.isCurrent(token) else { return }
            self.isWorking = false
            guard changed, self.player.isActive, let url = store.currentStreamURL else { return }
            store.showTransientNotice("网络较差，已自动切换到\(name)")
            self.player.start(url: url, headers: store.playURL?.headers)
        }
    }

    func switchLine() {
        guard !isWorking else { return }
        let wasActive = player.isActive
        store.switchToNextLine()
        if wasActive, let url = store.currentStreamURL {
            player.start(url: url, headers: store.playURL?.headers)
        }
    }

    private func reconnect() {
        guard opened else { return }
        let token = beginOperation()
        let store = self.store
        operation = Task { [weak self] in
            let fresh = await store.refreshStreamURL()
            guard let self, self.isCurrent(token) else { return }
            self.isWorking = false
            if let fresh {
                self.player.resume(url: fresh, headers: store.playURL?.headers)
            } else {
                self.player.abortReconnect(reason: store.offlineNotice ?? store.danmakuNotice ?? "重连失败")
            }
            self.snapshot(event: "room.reconnectComplete")
        }
    }

    private func beginOperation() -> Int {
        generation += 1
        operation?.cancel()
        isWorking = true
        return generation
    }
    private func isCurrent(_ token: Int) -> Bool { opened && generation == token && !Task.isCancelled }

    func close() {
        guard opened else { return }
        opened = false
        wasClosed = true
        MacSessionRegistry.unregister(self)
        generation += 1
        operation?.cancel()
        operation = nil
        telemetry?.cancel()
        telemetry = nil
        videoSuspendTask?.cancel()
        videoSuspendTask = nil
        isWorking = false
        settings?.playerVolume = player.volume
        pip.detach()
        player.onNeedsFreshStream = nil
        player.onSmartLines = nil
        player.onPrepareStream = nil
        player.onCommitStream = nil
        player.onSustainedUnderrun = nil
        player.isVideoOutputSuspended = false
        player.stop()
        let store = self.store
        Task { await store.stop() }
        snapshot(event: "room.close")
    }

    func snapshot(event: String) {
        LiveDiagnostics.record(event, roomID: roomID, fields: [
            "player": player.diagnosticID,
            "state": String(describing: player.state),
            "bytes": String(player.receivedBytes),
            "line": String(store.currentLineIndex),
            "lines": String(store.lineCount),
            "pipeline": player.pipelineDiagnostics,
            "bufferSeconds": String(player.bufferedSeconds), "bufferBytes": String(player.bufferedBytes),
            "renewing": String(player.isRenewingStream),
            "offline": store.offlineNotice ?? "none",
        ])
    }
}

struct MacRoomView: View {
    let roomID: String
    @State private var sessionBox = LazyBox<MacRoomSession>()
    @State private var showChat = true
    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var showingDanmakuSettings = false
    @State private var hoveringControls = false
    @State private var isFullscreen = false
    @State private var followChat = true
    @State private var window: NSWindow?
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(roomID: String) {
        self.roomID = roomID
    }

    /// Created once per window; re-initialising the view never builds a throwaway player.
    private var session: MacRoomSession { sessionBox.get { MacRoomSession(roomID: roomID) } }

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 12) {
                video.frame(maxWidth: .infinity, maxHeight: .infinity)
                if showChat {
                    sidePanel.frame(width: geometry.size.width < 1000 ? 260 : 300)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .padding(12)
        .navigationTitle(session.store.detail?.userName ?? "斗鱼 · \(roomID)")
        .navigationSubtitle(session.store.detail?.title ?? "")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    openWindow(id: "replay", value: ReplayRoute(roomID: session.store.detail?.roomID ?? roomID))
                } label: { Label("录像", systemImage: "play.rectangle.on.rectangle") }
                    .help("查看主播的直播录像")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    withAnimation(reduceMotion ? nil : Theme.glide) { showChat.toggle() }
                } label: { Label("弹幕列表", systemImage: "sidebar.right") }
                    .help("显示 / 隐藏弹幕列表")
            }
        }
        .background { shortcuts }
        .background(WindowReader { resolved in
            guard let resolved else { return }
            window = resolved
            session.window = resolved
            resolved.isReleasedWhenClosed = false
            isFullscreen = resolved.styleMask.contains(.fullScreen)
            session.windowOccluded = !resolved.occlusionState.contains(.visible)
            session.pip.onRequestRestore = { [weak resolved] in
                resolved?.deminiaturize(nil)
                resolved?.makeKeyAndOrderFront(nil)
            }
        })
        .task { session.open(settings: settings, library: library) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if let closing = notification.object as? NSWindow, closing === window { session.close() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { notification in
            guard let changed = notification.object as? NSWindow, changed === window else { return }
            session.windowOccluded = !changed.occlusionState.contains(.visible)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { notification in
            if let target = notification.object as? NSWindow, target === window { isFullscreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { notification in
            if let target = notification.object as? NSWindow, target === window { isFullscreen = false }
        }
        // 外部链接统一交给主窗口处理
        .onOpenURL { MacExternalLinks.deliver($0) }
        .onDisappear {
            hideTask?.cancel()
            session.close()
        }
        .onChange(of: settings.danmakuVisibleByDefault) { _, value in session.store.isDanmakuVisible = value }
        .onChange(of: session.player.videoSize) { _, size in session.pip.updateVideoSize(size) }
    }

    private var followed: Bool { library.isFollowed(session.store.detail?.roomID ?? roomID) }

    private var video: some View {
        ZStack {
            Color.black
            FLVVideoLayerView(player: session.player)
            LiveDanmakuLayer(store: session.store, settings: settings.danmakuSettings,
                             isVisible: session.store.isDanmakuVisible && !session.pipActive && !session.windowOccluded)
            if session.pipActive {
                VStack(spacing: 14) {
                    Image(systemName: "pip").font(.system(size: 32, weight: .light))
                    Text("正在画中画中播放").font(.system(size: 13))
                    Button("返回此窗口") { session.pip.stop() }.buttonStyle(.glass)
                }.foregroundStyle(.white.opacity(0.8)).environment(\.colorScheme, .dark)
            } else {
                statusOverlay
            }
        }
        .overlay(alignment: .bottom) {
            if controlsVisible || showingDanmakuSettings || hoveringControls || session.player.state != .playing {
                VStack(spacing: 10) {
                    HStack {
                        Spacer()
                        if settings.showResolutionBadge, let size = session.player.videoSize {
                            Text("\(Int(size.width).description) × \(Int(size.height).description)")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.45), in: .capsule)
                        }
                    }.padding(.horizontal, 8)
                    controls
                }.padding(16)
                    .background(alignment: .bottom) {
                        LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                            .padding(.top, -36).allowsHitTesting(false)
                    }
                    .transition(.opacity)
            }
        }
        .clipShape(.rect(cornerRadius: 12))
        .contentShape(.rect)
        .onContinuousHover { phase in
            switch phase {
            case .active: revealControls()
            case .ended:
                hideTask?.cancel()
                guard !hoveringControls, !showingDanmakuSettings else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { controlsVisible = false }
            }
        }
        .onTapGesture(count: 2) { window?.toggleFullScreen(nil) }
    }

    /// 鼠标一动就显示控件，静止 2.5 秒后隐藏；全屏时顺便藏起光标（与录像窗口一致）
    private func revealControls() {
        if !controlsVisible {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { controlsVisible = true }
        }
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, session.player.state == .playing, !showingDanmakuSettings, !hoveringControls else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) { controlsVisible = false }
            if window?.styleMask.contains(.fullScreen) == true { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }

    /// 键盘操作挂在隐藏按钮上：控制条隐藏时也生效，且只注册一次
    private var shortcuts: some View {
        Group {
            Button("") { session.togglePlayback() }.keyboardShortcut(.space, modifiers: [])
            Button("") { session.player.isMuted.toggle() }.keyboardShortcut("m", modifiers: [])
            Button("") { session.store.isDanmakuVisible.toggle() }.keyboardShortcut("d", modifiers: [])
            Button("") { window?.toggleFullScreen(nil) }.keyboardShortcut("f", modifiers: [.command, .control])
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }

    @ViewBuilder private var statusOverlay: some View {
        switch session.player.state {
        case .playing: EmptyView()
        case .connecting: statusCard("正在连接直播…", loading: true)
        case .buffering: statusCard("缓冲中…", loading: true)
        case .waitingForNetwork: statusCard("网络已断开，恢复后自动续播", loading: true)
        case .reconnecting(let attempt): statusCard("连接中断，正在重连（\(attempt)）", loading: true)
        case .failed(let reason): statusCard(session.store.offlineNotice ?? reason, loading: false)
        case .idle:
            if session.isWorking { statusCard("正在加载直播间…", loading: true) }
            else if case .failed(let reason) = session.store.phase { statusCard(reason, loading: false) }
            else if session.store.detail?.isLiving == false {
                statusCard(session.store.detail?.isRecord == true ? "当前为轮播内容" : "主播未开播", loading: false, showReplay: true)
            } else if let notice = session.store.danmakuNotice, session.store.currentStreamURL == nil {
                statusCard(notice, loading: false)
            } else {
                Button { session.play() } label: {
                    Image(systemName: "play.fill").font(.system(size: 24)).frame(width: 72, height: 72)
                }.buttonStyle(.plain).foregroundStyle(.white)
                    .glassEffect(.regular.interactive(), in: .circle).environment(\.colorScheme, .dark)
                    .help("播放").accessibilityLabel("播放")
            }
        }
    }

    private func statusCard(_ text: String, loading: Bool, showReplay: Bool = false) -> some View {
        VStack(spacing: 18) {
            if loading { ProgressView().controlSize(.large) }
            else { Image(systemName: showReplay ? "moon.zzz" : "play.tv").font(.system(size: 32, weight: .light)).foregroundStyle(.secondary) }
            Text(text).font(.system(size: 13, weight: .medium)).multilineTextAlignment(.center).textSelection(.enabled)
            if !loading {
                HStack(spacing: 10) {
                    Button("重新加载直播间") { session.retry() }.buttonStyle(.glassProminent).tint(Theme.accent)
                    if showReplay {
                        Button("看录像") {
                            openWindow(id: "replay", value: ReplayRoute(roomID: session.store.detail?.roomID ?? roomID))
                        }
                        .buttonStyle(.glass)
                    }
                }
            }
        }.padding(28).frame(maxWidth: 340)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
            .environment(\.colorScheme, .dark)
            .contentShape(.rect)
            .onTapGesture(count: 2) {}
            .onTapGesture {}
            .padding(.horizontal, 20)
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            controlRow(expanded: true)
            controlRow(expanded: false)
        }
        .padding(.horizontal, 10).padding(.vertical, 12)
        .glassEffect(.regular, in: .capsule)
        .environment(\.colorScheme, .dark)
        .contentShape(.capsule)
        .onHover { hovering in
            hoveringControls = hovering
            if hovering { hideTask?.cancel() } else { revealControls() }
        }
        .onTapGesture(count: 2) {}  // 双击控制条空白处不切换全屏
    }

    private func controlRow(expanded: Bool) -> some View {
        HStack(spacing: expanded ? 8 : 4) {
            Button { session.togglePlayback() } label: {
                Image(systemName: session.player.isActive || session.isWorking ? "pause.fill" : "play.fill")
                    .frame(width: 18)
            }
            .help("播放 / 停止（空格）")
            .accessibilityLabel(session.player.isActive || session.isWorking ? "停止播放" : "开始播放")
            Button { session.player.isMuted.toggle() } label: {
                Image(systemName: session.player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }
            .help("静音（M）")
            .accessibilityLabel(session.player.isMuted ? "取消静音" : "静音")
            if expanded {
                Slider(value: Binding(
                    get: { session.player.isMuted ? 0 : session.player.volume },
                    set: { session.player.volume = $0; session.player.isMuted = $0 <= 0.001 }
                ), in: 0...1)
                    .frame(width: 66).tint(.white).accessibilityLabel("播放器音量")
                    .padding(.leading, 4)
            }
            Spacer(minLength: 12)
            Menu {
                ForEach(Array(session.store.qualities.enumerated()), id: \.offset) { index, quality in
                    Button { session.chooseQuality(index) } label: {
                        if index == session.store.selectedQualityIndex {
                            Label(quality.quality, systemImage: "checkmark")
                        } else {
                            Text(quality.quality)
                        }
                    }
                }
            } label: {
                Text(session.store.qualities.indices.contains(session.store.selectedQualityIndex)
                     ? session.store.qualities[session.store.selectedQualityIndex].quality : "清晰度")
                    .font(.system(size: 11, weight: .medium))
            }.menuStyle(.borderlessButton).fixedSize()
                .disabled(session.isWorking || session.store.qualities.isEmpty)
                .padding(.horizontal, 6)
            if expanded, session.store.lineCount >= 2 {
                Button("线路 \(session.store.currentLineIndex + 1)") { session.switchLine() }
                    .font(.system(size: 11, weight: .medium)).disabled(session.isWorking)
                    .help("手动切换到下一条线路并关闭智能选线")
            }
            PlayerDanmakuControl(isVisible: Binding(get: { session.store.isDanmakuVisible },
                                                    set: { session.store.isDanmakuVisible = $0 }),
                                 onPresentationChange: { shown in
                                     showingDanmakuSettings = shown
                                     if shown { hideTask?.cancel() } else { revealControls() }
                                 })
            if PiPController.isSupported {
                Button { session.pip.toggle() } label: { Image(systemName: session.pipActive ? "pip.exit" : "pip.enter") }
                    .help("画中画")
                    .accessibilityLabel(session.pipActive ? "退出画中画" : "画中画")
                    .disabled(!session.pipActive && !session.player.isActive)
            }
            Button { window?.toggleFullScreen(nil) } label: {
                Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .help(isFullscreen ? "退出全屏（⌃⌘F）" : "全屏（⌃⌘F）")
            .accessibilityLabel(isFullscreen ? "退出全屏" : "全屏")
            Menu {
                Button("重新加载直播间") { session.retry() }
                if session.store.supportsSmartLines {
                    Toggle("智能选线", isOn: Bindable(session.store).smartLineEnabled)
                }
                if session.store.lineCount > 1 {
                    Button("手动切线（当前线路 \(session.store.currentLineIndex + 1)）") {
                        session.switchLine()
                    }.disabled(session.isWorking)
                }
                if !expanded {
                    Divider()
                    Menu("音量") {
                        ForEach([1.0, 0.75, 0.5, 0.25, 0.0], id: \.self) { level in
                            Button("\(Int(level * 100))%") {
                                session.player.volume = level
                                session.player.isMuted = level <= 0.001
                            }
                        }
                    }
                }
                Divider()
                Button("记录当前播放状态") { session.snapshot(event: "user.mark") }
                Button("打开播放日志", action: MacDiagnostics.reveal)
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .padding(.horizontal, 6)
                .help("更多")
                .accessibilityLabel("更多操作")
        }.buttonStyle(MacPlayerButtonStyle()).font(.system(size: 13)).foregroundStyle(.white).tint(.white)
    }

    // MARK: 侧栏：主播信息 + 实时弹幕

    private var sidePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            roomInfo.padding(14)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if let notice = session.store.danmakuNotice {
                Text(notice).font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.top, 10)
            }
            MacDanmakuList(store: session.store, followChat: followChat && !session.windowOccluded)
            Toggle("跟随最新弹幕", isOn: $followChat).toggleStyle(.checkbox)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .macPanel()
    }

    /// 主播、热度与关注放在同一行——与 iOS 播放页的信息行一致。全屏时补充显示直播标题。
    private var roomInfo: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isFullscreen, let title = session.store.detail?.title, !title.isEmpty {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(2)
            }
            HStack(spacing: 10) {
                AvatarImage(url: session.store.detail?.userAvatar ?? "", name: session.store.detail?.userName ?? "斗",
                            size: 36, live: session.store.detail?.isLiving == true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.store.detail?.userName ?? "直播间 \(roomID)")
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 8) {
                        if let online = session.store.detail?.online, online > 0 {
                            Label(Theme.formatHot(online), systemImage: "flame")
                        }
                        if session.store.detail?.liveDuration != nil {
                            TimelineView(.periodic(from: .now, by: 60)) { _ in
                                if let duration = session.store.detail?.liveDuration {
                                    Label(Theme.formatDuration(duration), systemImage: "clock")
                                }
                            }
                        }
                        if session.store.detail == nil { Text(roomID) }
                    }
                    .labelStyle(CompactLabelStyle()).monospacedDigit()
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                FollowButton(isFollowed: followed) {
                    if let detail = session.store.detail, !library.toggleFollow(detail: detail) {
                        session.store.showTransientNotice("未能保存关注更改，请重试。")
                    }
                }
                .controlSize(.small)
                .disabled(session.store.detail == nil)
            }
        }
    }
}

struct WindowReader: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void
    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onResolve = onResolve
        return view
    }
    func updateNSView(_ nsView: ReaderView, context: Context) { nsView.onResolve = onResolve }
    final class ReaderView: NSView {
        var onResolve: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let current = window
            DispatchQueue.main.async { [weak self] in self?.onResolve?(current) }
        }
    }
}

/// 实时弹幕列表。独立成视图，弹幕到达时只重算列表，不带动整个直播间窗口
private struct MacDanmakuList: View {
    let store: RoomStore
    let followChat: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if store.messages.isEmpty {
                        Text(store.phase == .loading ? "正在连接弹幕…" : "还没有弹幕")
                            .font(.system(size: 12)).foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity).padding(.vertical, 48)
                    }
                    ForEach(store.messages) { message in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(message.userName).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                            Text(message.message).font(.system(size: 13)).foregroundStyle(message.color.listForeground(for: colorScheme))
                                .lineSpacing(2).textSelection(.enabled)
                        }.id(message.id).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(14)
            }.scrollIndicators(.hidden)
                .onChange(of: store.messages.last?.id) { _, id in
                    if followChat, let id { proxy.scrollTo(id, anchor: .bottom) }
                }
                .onChange(of: followChat) { _, following in
                    if following, let id = store.messages.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                }
        }
    }
}
