import SimpleLiveKit
import SwiftUI

struct RoomView: View {
    let roomID: String
    let fallbackTitle: String

    // 播放器、会话与画中画控制器只在第一次用到时创建；列表页重算时不会白建一套
    @State private var playbackBox = LazyViewObject<MobileRoomPlaybackSession<FLVLivePlayer>>()
    private var playback: MobileRoomPlaybackSession<FLVLivePlayer> {
        playbackBox { MobileRoomPlaybackSession(roomID: roomID, player: FLVLivePlayer(), foreground: .shared) }
    }
    private var store: RoomStore { playback.store }
    private var player: FLVLivePlayer { playback.player }
    @State private var pipBox = LazyViewObject<PiPController>()
    private var pip: PiPController { pipBox { PiPController() } }
    private var isPiPActive: Bool { playback.isPictureInPictureActive }
    /// 进入房间时所在的 Tab。用于区分「切 Tab（界面被盖住）」与
    /// 「真正离开房间（返回上一页）」——两者都会触发 onDisappear。
    @State private var homeTab: AppTab?
    // 全屏相关
    @State private var wantsFullscreen = false
    @State private var isLocked = false
    @State private var controlsVisible = true
    @State private var showingDanmakuSettings = false
    @State private var hud: PlayerHUD?
    @State private var controlsHideTask: Task<Void, Never>?
    /// 本次全屏里手动选过的填充 / 适应；nil 表示默认适应（完整画面）
    @State private var fillOverride: Bool?
    @State private var choosingAdditionalRooms = false
    @State private var pendingRooms: [MultiWatchSelection] = []

    @State private var sceneContext = PlayerSceneContext()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(Router.self) private var router
    @Environment(PhoneMultiWatch.self) private var multiWatch

    init(roomID: String, fallbackTitle: String) {
        self.roomID = roomID
        self.fallbackTitle = fallbackTitle
    }

    private var isFullscreen: Bool { wantsFullscreen }

    /// 用真实房间号判断：别名 / 靓号进房时路由里的号与关注记录里的不同
    private var isFollowed: Bool { library.isFollowed(store.detail?.roomID ?? roomID) }

    var body: some View {
        AdaptivePlaybackContainer(fullscreen: isFullscreen) { controlsInsets in
            playerSurface(controlsInsets: controlsInsets)
        } companion: {
            PlaybackCompanion {
                infoSection
            } content: {
                VStack(spacing: 0) {
                    HStack {
                        Text("实时弹幕")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    RoomDanmakuList(store: store, isActive: !isFullscreen)
                }
            }
        }
        .background(PlayerSceneReader(context: sceneContext))
        .navigationTitle(store.detail?.userName ?? fallbackTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(isFullscreen ? .hidden : .visible, for: .navigationBar, .tabBar)
        .statusBarHidden(isFullscreen)
        .persistentSystemOverlays(isFullscreen ? .hidden : .automatic)
        // 横屏全屏时顶栏贴着屏幕上沿，先让给按钮，系统手势需要再划一次
        .defersSystemGestures(on: isFullscreen ? .vertical : [])
        .toolbar {
            // 标题和符号同时提供，系统可用于横向栏、侧边栏和溢出菜单。
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: ReplayRoute(roomID: store.detail?.roomID ?? roomID)) {
                    Label("录像", systemImage: "play.rectangle.on.rectangle")
                }
                .accessibilityLabel("查看主播的直播录像")
            }
        }
        .sheet(isPresented: $choosingAdditionalRooms, onDismiss: addSelectedRooms) {
            MultiWatchPicker(existing: [MultiWatchSelection(id: store.detail?.roomID ?? roomID,
                                                          title: store.detail?.userName ?? fallbackTitle)]) {
                pendingRooms = $0
            }
        }
        .task {
            if homeTab == nil { homeTab = router.selectedTab }
            configurePiP()
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "launchRoomLayout") { return }
            #endif
            playback.open(settings: settings, library: library)
            playback.setSceneBackgrounded(scenePhase == .background)
            await playback.waitUntilLoaded()
            #if DEBUG
            // 自动化验证入口：--args -autoFollow 1 走与右上角星标完全相同的关注逻辑
            if UserDefaults.standard.bool(forKey: "autoFollow"),
               let detail = store.detail,
               !library.isFollowed(detail.roomID) {
                library.toggleFollow(detail: detail)
            }
            if UserDefaults.standard.bool(forKey: "launchFullscreen") {
                enterFullscreen()
            }
            // 只旋转：验证横屏仍能访问弹幕面板，不隐式进入全屏。
            if UserDefaults.standard.bool(forKey: "rotateOnly") {
                sceneContext.requestOrientation(.landscapeRight)
            }
            if UserDefaults.standard.bool(forKey: "selfCheck") {
                runSelfCheck()
            }
            // 手势产生的瞬时 UI（HUD、锁屏）无法用 simctl 触发，
            // 这两个开关用于让它们可复现地呈现出来做视觉校验
            if UserDefaults.standard.bool(forKey: "hudDemo") {
                hud = PlayerHUD(kind: .volume, value: 0.62)
            }
            if UserDefaults.standard.bool(forKey: "lockDemo") {
                isLocked = true
            }
            // 切 Tab 不该停播：脚本化地切走再切回，打印三个时点的播放器状态
            if UserDefaults.standard.bool(forKey: "tabSwitchDemo") {
                runTabSwitchDemo()
            }
            // 断流自动重连：伪造网络中断，逐秒打印恢复过程。值即断流次数
            let drops = UserDefaults.standard.integer(forKey: "dropDemo")
            if drops > 0 {
                runDropDemo(drops)
            }
            // 纯观察播放链路，不制造中断
            if UserDefaults.standard.bool(forKey: "stallProbe") {
                runStallProbe()
            }
            #endif
        }
        .onDisappear {
            controlsHideTask?.cancel()
            // 全屏时无论进入多画面还是深链切走，都要先恢复方向与系统栏状态
            if isFullscreen { exitFullscreen() }
            if multiWatch.isPresented { pip.detach(); return }

            // 切 Tab 只是界面被盖住，人还在 App 里浏览——不该停流，
            // 否则切回来要整套重新拉（详情 + 签名 + 取流 + 弹幕重连）。
            // 只有真正离开房间才收摊。同时只播一路由前台归属保证：别的页面接管时这里会暂停。
            let isTabSwitch = homeTab != nil && router.selectedTab != homeTab
            guard !isTabSwitch else { return }

            playback.close()
            pip.detach()
        }
        .onChange(of: settings.autoPictureInPicture) { configurePiP() }
        .onChange(of: multiWatch.isPresented) { _, presented in
            if presented { pip.detach() } else { configurePiP() }
        }
        .onChange(of: store.isDanmakuVisible) { pip.refreshDanmaku() }
        .onChange(of: settings.backgroundAudio) { _, enabled in
            if !multiWatch.owns(playback) { playback.setBackgroundAudio(enabled) }
        }
        .onChange(of: player.state) {
            pip.invalidatePlaybackState()
            if player.state == .playing { resetControlsTimer() }
            else if !player.isActive { controlsHideTask?.cancel(); controlsVisible = true }
        }
        .onChange(of: voiceOver) { _, enabled in
            if enabled { controlsHideTask?.cancel(); controlsVisible = true }
            else { resetControlsTimer() }
        }
        .onChange(of: playback.isWorking) { pip.invalidatePlaybackState() }
        .onChange(of: scenePhase) { _, phase in
            if !multiWatch.owns(playback) { handleScenePhase(phase) }
        }
    }

    // MARK: - 稳定的播放器宿主

    private func playerSurface(controlsInsets: EdgeInsets) -> some View {
        @Bindable var player = player
        return ZStack {
            Color.black
            FLVVideoLayerView(player: player, enabled: !multiWatch.owns(playback))
                .allowsHitTesting(false)
            if !multiWatch.owns(playback) {
                LiveDanmakuLayer(store: store, settings: store.danmakuRenderSettings,
                                 isVisible: store.isDanmakuVisible)
                    .padding(.top, controlsInsets.top)
            }

            if isFullscreen {
                PlayerGestureSurface(
                    volume: $player.volume, hud: $hud, sceneContext: sceneContext,
                    isLocked: isLocked, onSingleTap: toggleControls, onDoubleTap: togglePlayback
                )
            } else {
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture(count: 2) { togglePlayback() }
                    .onTapGesture { toggleControls() }
            }
            playerStatusOverlay
            if let hud { PlayerHUDView(hud: hud) }
            if isFullscreen {
                if controlsVisible {
                    if isLocked {
                        lockToggle
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                            .padding(.leading, 16)
                            .padding(controlsInsets)
                    } else {
                        fullscreenChrome
                            .padding(controlsInsets)
                    }
                }
            } else if controlsVisible || !player.isActive {
                VStack {
                    Spacer(minLength: 0)
                    controlBar
                }
                .background(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 84)
                        .allowsHitTesting(false)
                }
                .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: controlsVisible)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isLocked)
        .onChange(of: fillsVideo, initial: true) { _, fill in
            player.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        }
    }

    /// 全屏默认显示完整画面，不裁掉画面边缘；右上角可切到填满屏幕，只对本次全屏生效。
    /// 非全屏始终显示完整画面。
    private var fillsVideo: Bool { isFullscreen && (fillOverride ?? false) }

    // MARK: - 全屏 chrome

    private var fullscreenChrome: some View {
        VStack(spacing: 0) {
            fullscreenTopBar
            Spacer(minLength: 0)
            fullscreenBottomBar
        }
        .overlay(alignment: .leading) {
            lockToggle.padding(.leading, 16)
        }
        .transition(.opacity)
    }

    private var fullscreenTopBar: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    exitFullscreen()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel("退出全屏")

                VStack(alignment: .leading, spacing: 1) {
                    Text(store.detail?.title ?? fallbackTitle)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                    Text(store.detail?.userName ?? "")
                        .font(.caption2)
                        .opacity(0.75)
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .shadow(radius: 3)

                Spacer(minLength: 0)

                Button {
                    toggleVideoGravity()
                    resetControlsTimer()
                } label: {
                    Image(systemName: player.videoGravity == .resizeAspect
                          ? "rectangle.arrowtriangle.2.outward"
                          : "rectangle.arrowtriangle.2.inward")
                }
                .accessibilityLabel(player.videoGravity == .resizeAspect ? "填充画面" : "适应画面")
            }
            .buttonStyle(PlayerControlButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private var fullscreenBottomBar: some View {
        GlassEffectContainer(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                inlineControlRow(expanded: true, showsFullscreen: false)
                inlineControlRow(expanded: false, showsFullscreen: false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private var lockToggle: some View {
        Button {
            isLocked.toggle()
            resetControlsTimer()
        } label: {
            Image(systemName: isLocked ? "lock.fill" : "lock.open")
        }
        .buttonStyle(PlayerControlButtonStyle())
        .accessibilityLabel(isLocked ? "解锁屏幕" : "锁定屏幕")
    }

    @ViewBuilder
    private var playerStatusOverlay: some View {
        switch player.state {
        case .idle where playback.isWorking:
            ProgressView("正在准备播放…").tint(.white).foregroundStyle(.white)

        case .idle where store.phase.errorText != nil || (store.currentStreamURL == nil && store.danmakuNotice != nil):
            VStack(spacing: 12) {
                Text(store.phase.errorText ?? store.danmakuNotice ?? "加载失败")
                    .font(.caption).multilineTextAlignment(.center)
                Button("重试") { playback.play() }.buttonStyle(.glass)
            }.padding(20).foregroundStyle(.white)

        case .idle where store.detail?.isLiving == false:
            VStack(spacing: 8) {
                Image(systemName: "moon.zzz")
                    .font(.largeTitle)
                Text(store.detail?.isRecord == true ? "当前为轮播内容" : "主播未开播")
                    .font(.subheadline)
                // 没开播时最需要录像，在这里给出明显入口
                HStack(spacing: 10) {
                    Button("重新查询") { playback.play() }.buttonStyle(.glass)
                    NavigationLink(value: ReplayRoute(roomID: store.detail?.roomID ?? roomID)) {
                        Label("看录像", systemImage: "play.rectangle.on.rectangle")
                    }
                    .buttonStyle(.glassProminent)
                }
                .font(.subheadline)
            }
            .foregroundStyle(.white.opacity(0.85))

        case .idle where store.currentStreamURL != nil:
            // 关闭了自动播放，或被双击暂停
            Button {
                startPlaybackNow()
            } label: {
                Label("播放", systemImage: "play.fill")
                    .font(.headline)
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.glassProminent)

        case .idle where store.detail?.isLiving == true && store.currentStreamURL == nil:
            // 接口返回开播但未返回清晰度或播放线路，提供重试入口避免黑屏无响应
            VStack(spacing: 10) {
                Text("未获取到可用清晰度或线路")
                    .font(.caption)
                Button("重试") { playback.play() }
                    .buttonStyle(.glass)
            }
            .foregroundStyle(.white)

        case .connecting, .buffering:
            VStack(spacing: 10) {
                ProgressView()
                    .tint(.white)
                Text(player.state == .connecting ? "连接中…" : "缓冲中…")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
            }

        case .reconnecting(let attempt):
            // 重连时最后一帧仍留在图层上（resume 不清画面），
            // 这里只叠一个轻量玻璃提示，避免网络抖动时整屏闪黑。
            VStack(spacing: 8) {
                ProgressView()
                    .tint(.white)
                Text("连接中断，正在重连…（第 \(attempt.description) 次）")
                    .font(.caption)
                    .foregroundStyle(.white)
            }
            .padding(14)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))

        case .waitingForNetwork:
            VStack(spacing: 8) {
                Image(systemName: "wifi.slash")
                Text("网络已断开，恢复后自动续播")
                    .font(.caption)
            }
            .foregroundStyle(.white)
            .padding(14)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))

        case .failed(let message):
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title2)
                // 重连时若查明是主播下播，给出确切原因而不是笼统的连接错误
                Text(store.offlineNotice ?? message)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                HStack(spacing: 10) {
                    Button("重试") { startPlaybackNow() }
                    if store.lineCount > 1 {
                        Button("切换线路") { playback.retryOnNextLine() }
                    }
                }
                .buttonStyle(.glass)
                .font(.caption)
                .disabled(playback.isWorking)
                if playback.isWorking { ProgressView().tint(.white) }
            }
            .foregroundStyle(.white)

        default:
            EmptyView()
        }
    }

    /// Liquid Glass 控制条。GlassEffectContainer 让相邻玻璃元素共享折射、
    /// 在滚动和交互时表现为一体而不是各自独立的一块块玻璃。
    private var controlBar: some View {
        GlassEffectContainer(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                inlineControlRow(expanded: true)
                inlineControlRow(expanded: false)
            }
        }
        // 控制条属于前景交互元素，必须留在安全区内（Duo 上安全区是非对称的）
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    private func inlineControlRow(expanded: Bool, showsFullscreen: Bool = true) -> some View {
        HStack(spacing: 8) {
            Button {
                togglePlayback()
            } label: {
                Image(systemName: (player.isActive || playback.isWorking) ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel((player.isActive || playback.isWorking) ? "停止播放" : "开始播放")
            danmakuToggleButton
            Button {
                pendingRooms = []
                choosingAdditionalRooms = true
                controlsHideTask?.cancel()
            } label: {
                Label("加看", systemImage: "rectangle.badge.plus").labelStyle(.iconOnly)
            }
            .accessibilityLabel("加看直播间")
            .accessibilityIdentifier("multiwatch.entry")
            if expanded {
                muteButton
                qualityMenu
                lineButton
            } else {
                Menu {
                    Button(player.isMuted ? "取消静音" : "静音", systemImage: player.isMuted ? "speaker.wave.2" : "speaker.slash") {
                        player.isMuted.toggle()
                        resetControlsTimer()
                    }
                    qualityMenu
                    if store.qualities.isEmpty { lineButton }
                    if PiPController.isSupported {
                        Button(isPiPActive ? "退出画中画" : "画中画", systemImage: isPiPActive ? "pip.exit" : "pip.enter") {
                            pip.toggle()
                            resetControlsTimer()
                        }
                        .disabled(!isPiPActive && !player.isActive)
                    }
                } label: {
                    Label("播放选项", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .playerControlChrome()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放选项")
            }
            Spacer(minLength: 0)
            if expanded { resolutionBadge.fixedSize() }
            if expanded { pipButton }
            if showsFullscreen {
                Button { enterFullscreen() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .accessibilityLabel("全屏")
            }
        }
        .buttonStyle(PlayerControlButtonStyle())
    }

    // MARK: - 控制条零件（全屏与非全屏共用）

    private var danmakuToggleButton: some View {
        PlayerDanmakuControl(isVisible: Binding(get: { store.isDanmakuVisible }, set: { store.isDanmakuVisible = $0 }),
                             onPresentationChange: { shown in
                                 showingDanmakuSettings = shown
                                 if shown { controlsHideTask?.cancel(); controlsVisible = true }
                                 else { resetControlsTimer() }
                             }, onToggle: resetControlsTimer)
    }

    private var muteButton: some View {
        Button {
            player.isMuted.toggle()
            resetControlsTimer()
        } label: {
            Image(systemName: player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        }
        .accessibilityLabel(player.isMuted ? "取消静音" : "静音")
    }

    @ViewBuilder
    private var qualityMenu: some View {
        if !store.qualities.isEmpty {
            Menu {
                ForEach(Array(store.qualities.enumerated()), id: \.offset) { index, quality in
                    Button {
                        playback.chooseQuality(index)
                        resetControlsTimer()
                    } label: {
                        if index == store.selectedQualityIndex {
                            Label(quality.quality, systemImage: "checkmark")
                        } else {
                            Text(quality.quality)
                        }
                    }
                }
                if store.supportsSmartLines || store.lineCount > 1 { Divider() }
                if store.supportsSmartLines {
                    Toggle("智能选线", isOn: Bindable(store).smartLineEnabled)
                }
                if store.lineCount > 1 {
                    Button("手动切线（当前线路 \(store.currentLineIndex + 1)）") {
                        playback.switchLine()
                        resetControlsTimer()
                    }
                }
            } label: {
                Text(store.qualities[safe: store.selectedQualityIndex]?.quality ?? "清晰度")
                    .font(.subheadline.weight(.medium))
                    .playerControlChrome()
            }
            .buttonStyle(.plain)
            .disabled(playback.isWorking)
        }
    }

    @ViewBuilder
    private var lineButton: some View {
        if store.lineCount > 1 {
            Button {
                playback.switchLine()
                resetControlsTimer()
            } label: {
                Text("线路\(store.currentLineIndex + 1)")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(playback.isWorking)
        }
    }

    @ViewBuilder
    private var pipButton: some View {
        if PiPController.isSupported {
            Button {
                pip.toggle()
                resetControlsTimer()
            } label: {
                Image(systemName: isPiPActive
                      ? "pip.exit"
                      : "pip.enter")
            }
            .disabled(!isPiPActive && !player.isActive)
            .accessibilityLabel(isPiPActive ? "退出画中画" : "画中画")
        }
    }

    @ViewBuilder
    private var resolutionBadge: some View {
        if let size = player.videoSize, store.showResolutionBadge {
            // 用 description 拼接，避免 Text 插值对 Int 自动加千位分隔符
            Text("\(Int(size.width).description)×\(Int(size.height).description)")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .glassEffect(.regular, in: .capsule)
        }
    }

    // MARK: - 全屏与手势动作

    #if DEBUG
    /// 手势会改写的两个量（音量、亮度）在截图里看不出来，这里直接跑一遍读写回路。
    private func runSelfCheck() {
        var lines: [String] = []
        let savedVolume = player.volume

        player.volume = 1.5
        lines.append("volume(1.5)=\(player.volume)")
        player.volume = -0.3
        lines.append("volume(-0.3)=\(player.volume)")
        player.volume = 0.42
        lines.append("volume(0.42)=\(player.volume)")
        lines.append("renderer=\(player.audioRenderer.volume)")
        player.volume = savedVolume

        let savedBrightness = sceneContext.brightness
        lines.append("scene=\(sceneContext.window?.windowScene != nil)")
        print("[SELFCHECK] " + lines.joined(separator: " | "))

        // 亮度必须写后延迟再读：setter 是异步生效的，
        // 紧接着读会拿到写入前的值，看起来像「写不进去」。
        Task { @MainActor in
            var brightness = [String(format: "before=%.3f", savedBrightness)]
            for target in [0.31, 2.0] {
                sceneContext.brightness = target
                try? await Task.sleep(for: .milliseconds(500))
                brightness.append(String(format: "set(%.2f)→%.3f", target, sceneContext.brightness))
            }
            sceneContext.brightness = savedBrightness
            try? await Task.sleep(for: .milliseconds(500))
            brightness.append(String(format: "restored=%.3f", sceneContext.brightness))
            print("[SELFCHECK-BRIGHTNESS] " + brightness.joined(separator: " | "))
        }

        // 画中画要等图层真的收到帧才「可用」，所以延后再采一次
        Task {
            try? await Task.sleep(for: .seconds(6))
            print("[SELFCHECK-PIP] supported=\(PiPController.isSupported) "
                  + "possible=\(pip.isPossible) "
                  + "auto=\(settings.data.autoPictureInPicture) "
                  + "playerState=\(player.state)")
        }
    }

    /// 「切 Tab 不停播」的可复现验证：等起播稳定后切到关注页、停留、再切回来，
    /// 三个时点各打一次播放器状态。修复前第二次会是 idle。
    private func runTabSwitchDemo() {
        let home = homeTab ?? .recommend
        Task { @MainActor in
            @MainActor func snapshot(_ label: String) {                print("[TABTEST] \(label): state=\(player.state) "
                      + "active=\(player.isActive) "
                      + "detail=\(store.detail != nil) "
                      + "danmaku=\(store.messages.count)")
            }
            try? await Task.sleep(for: .seconds(12))
            snapshot("切走前 ")
            router.selectedTab = .follow
            try? await Task.sleep(for: .seconds(5))
            snapshot("在别的Tab")
            router.selectedTab = home
            try? await Task.sleep(for: .seconds(4))
            snapshot("切回来后")
        }
    }

    /// 纯观察：不制造任何中断，只逐秒采样播放链路，
    /// 用于判断「状态是 playing 但字节数不增长」到底停在哪一环。
    private func runStallProbe() {
        Task { @MainActor in
            for tick in 1...40 {
                try? await Task.sleep(for: .seconds(1))
                print("[STALL] \(tick.description)s state=\(player.state) "
                      + "bytes=\(player.receivedBytes.description) "
                      + "\(player.pipelineDiagnostics)")
            }
        }
    }

    /// 自动重连的可复现验证：起播稳定后伪造断流，逐秒采样恢复过程。
    ///
    /// `-dropDemo 1` 只断一次，验证同址快速重试；
    /// `-dropDemo 5` 连续断 5 次，把「同址重试用尽 → 重新取流 → 轮转线路」
    /// 的升级路径也走一遍。伪造的错误与真实断网同路。
    private func runDropDemo(_ drops: Int) {
        Task { @MainActor in
            @MainActor func snapshot(_ label: String) {
                print("[DROPTEST] \(label): state=\(player.state) "
                      + "bytes=\(player.receivedBytes.description) "
                      + "line=\(store.currentLineIndex.description)/\(store.lineCount.description) "
                      + "offline=\(store.offlineNotice ?? "-")")
            }
            try? await Task.sleep(for: .seconds(14))
            snapshot("断流前")
            player.simulateStreamDrops(drops)
            for tick in 1...40 {
                try? await Task.sleep(for: .seconds(1))
                snapshot("断后\(tick.description)秒")
                // 走到终态就收尾：重连要么恢复播放，要么在预算内停止，
                // 不允许无限重连下去
                if case .failed = player.state {
                    print("[DROPTEST] 已进入终态，停止采样")
                    break
                }
            }
        }
    }
    #endif

    private func enterFullscreen() {
        LiveDiagnostics.record("ui.fullscreen", fields: ["page": "live", "enabled": "true"])
        wantsFullscreen = true
        fillOverride = nil
        sceneContext.requestLandscapeFullscreen()
        controlsVisible = true
        resetControlsTimer()
    }

    private func exitFullscreen() {
        LiveDiagnostics.record("ui.fullscreen", fields: ["page": "live", "enabled": "false"])
        wantsFullscreen = false
        fillOverride = nil
        sceneContext.restoreOrientationBeforeFullscreen()
        isLocked = false
        controlsVisible = true
        hud = nil  // 否则拖动中途退出，再次进全屏会看到上次残留的 HUD
        controlsHideTask?.cancel()
    }

    private func toggleControls() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            controlsVisible.toggle()
        }
        if controlsVisible { resetControlsTimer() }
    }

    /// 双击播放 / 停止。直播无法真正「暂停」（没有缓冲区可续播），
    /// 因此这里是停止拉流与重新拉流，语义上对用户等价。
    private func togglePlayback() {
        playback.togglePlayback()
        resetControlsTimer()
    }

    private func toggleVideoGravity() {
        fillOverride = !fillsVideo
    }

    // MARK: - 画中画

    private func configurePiP() {
        guard !multiWatch.owns(playback) else { return }
        let session = playback
        session.player.onAudioRouteLost = { [weak session] in session?.stopPlayback() }
        pip.attach(player: session.player, automatic: settings.autoPictureInPicture, settings: settings)
        pip.danmakuSnapshot = { [weak session, weak settings] in
            guard let session, let settings else { return PiPDanmakuSnapshot() }
            let store = session.store
            return PiPDanmakuSnapshot(messages: store.messages, settings: settings.danmakuSettings,
                                      isVisible: settings.pictureInPictureDanmaku && store.isDanmakuVisible,
                                      isPaused: !session.playbackRequested, frameRevision: session.player.pipFrames.revision,
                                      sourceID: store.roomID)
        }
        pip.onRequestPlay = { [weak session] in session?.play() }
        pip.onRequestPause = { [weak session] in session?.stopPlayback() }
        pip.isPlaybackRequested = { [weak session] in session?.playbackRequested ?? false }
        pip.onStateChange = { [weak session] active in
            session?.setPictureInPictureActive(active)
        }
    }

    private func addSelectedRooms() {
        guard !pendingRooms.isEmpty else { resetControlsTimer(); return }
        let additions = pendingRooms
        pendingRooms = []
        pip.detach()
        playback.setPictureInPictureActive(false)
        multiWatch.begin(from: playback, id: store.detail?.roomID ?? roomID,
                         title: store.detail?.userName ?? fallbackTitle)
        for room in additions { multiWatch.add(id: room.id, title: room.title) }
    }

    /// 控制条 4 秒无操作自动隐藏；任何一次交互都把计时重置
    private func resetControlsTimer() {
        controlsHideTask?.cancel()
        guard !showingDanmakuSettings, !voiceOver, player.isActive else { return }
        #if DEBUG
        // 截图校验时关掉自动隐藏，否则控制条是否出现取决于抓图时机
        if UserDefaults.standard.bool(forKey: "keepControls") { return }
        #endif
        controlsHideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, player.isActive, !showingDanmakuSettings, !voiceOver else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { controlsVisible = false }
        }
    }

    // MARK: - 播放控制

    private func startPlaybackNow() { playback.play() }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background: playback.setSceneBackgrounded(true)
        case .active: playback.setSceneBackgrounded(false)
        default: break
        }
    }

    // MARK: - 信息区

    /// 标题在上；主播、热度和关注按钮在同一行——关注属于主播，不属于页面。
    private var infoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(store.detail?.title ?? fallbackTitle)
                .font(.headline)
                .lineLimit(2)

            HStack(spacing: 10) {
                AvatarImage(url: store.detail?.userAvatar ?? "", name: store.detail?.userName ?? "",
                            size: 36, live: store.detail?.isLiving == true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(store.detail?.userName ?? " ")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { roomStatistics }
                        VStack(alignment: .leading, spacing: 2) { roomStatistics }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .labelStyle(CompactLabelStyle())
                }

                Spacer(minLength: 8)

                FollowButton(isFollowed: isFollowed) {
                    // 只在按钮显示的状态与关注记录一致时切换，状态不同步时不会误取消
                    guard let detail = store.detail, library.isFollowed(detail.roomID) == isFollowed else { return }
                    if !library.toggleFollow(detail: detail) {
                        store.showTransientNotice("未能保存关注更改，请重试。")
                    }
                }
                .disabled(store.detail == nil)
            }

            if let notice = store.danmakuNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 0.5) }
    }

    @ViewBuilder
    private var roomStatistics: some View {
        if let online = store.detail?.online, online > 0 {
            Label(Theme.formatHot(online), systemImage: "flame")
                .fixedSize(horizontal: true, vertical: false)
        }
        if store.detail?.liveDuration != nil {
            TimelineView(.periodic(from: .now, by: 60)) { _ in
                if let duration = store.detail?.liveDuration {
                    Label("已播 " + Theme.formatDuration(duration), systemImage: "clock")
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }
}

// MARK: - 弹幕列表

/// 独立成视图，弹幕到达时只重算列表本身。
/// 全屏时侧栏尺寸为零，`isActive` 为 false：不读 `messages`，也不跟着每批弹幕比对和滚动。
private struct RoomDanmakuList: View {
    let store: RoomStore
    let isActive: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var following = true

    var body: some View {
        let messages = isActive ? store.messages : []
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(messages) { message in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(message.userName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(minWidth: 44, maxWidth: 88, alignment: .leading)
                            Text(message.message)
                                .font(.callout)
                                .foregroundStyle(message.color.listForeground(for: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .combine)
                        .id(message.id)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if isActive, messages.isEmpty {
                    Text(store.phase == .loading ? "连接弹幕中…" : "暂无弹幕")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                let maxOffset = max(0, geometry.contentSize.height - geometry.containerSize.height)
                return maxOffset - geometry.contentOffset.y <= 48
            } action: { _, nearBottom in
                following = nearBottom
            }
            .overlay(alignment: .bottomTrailing) {
                if !following, let lastID = messages.last?.id {
                    Button {
                        following = true
                        proxy.scrollTo(lastID, anchor: .bottom)
                    } label: {
                        Label("回到最新", systemImage: "arrow.down")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .glassEffect(.regular.tint(Theme.accent).interactive(), in: .capsule)
                    .padding(14)
                }
            }
            .onChange(of: messages.last?.id) { _, newValue in
                guard following, let newValue else { return }
                // 不做动画：热门房一批弹幕就会滚一次，动画会把主线程占住
                proxy.scrollTo(newValue, anchor: .bottom)
            }
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
