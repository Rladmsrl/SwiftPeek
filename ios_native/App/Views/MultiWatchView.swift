import SwiftUI
import SimpleLiveKit

typealias PhoneMultiWatch = MultiWatchSession<FLVLivePlayer>
typealias PhoneMultiWatchRoom = MultiWatchRoom<FLVLivePlayer>

struct MultiWatchView: View {
    @Environment(PhoneMultiWatch.self) private var workspace
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    @State private var choosingRooms = false
    @State private var pipBox = LazyViewObject<PiPController>()
    private var pip: PiPController { pipBox { PiPController() } }
    @State private var pipRoomID: String?
    private var pipActive: Bool { workspace.pipID != nil }
    @State private var tileControlsVisible = true
    @State private var tileControlsHideTask: Task<Void, Never>?
    @State private var showsConstrainedNotice = false
    @State private var constrainedNoticeTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        pipNavigation
        .onChange(of: settings.backgroundAudio) { workspace.refreshSettings() }
        .onChange(of: settings.pictureInPictureDanmaku) { workspace.refreshSettings(); pip.refreshDanmaku() }
        .onChange(of: workspace.danmakuMode) { pip.refreshDanmaku() }
        .onChange(of: workspace.pipCandidate?.playback.store.isDanmakuVisible) { pip.refreshDanmaku() }
        .onChange(of: settings.autoPictureInPicture) { configurePiP() }
        .onChange(of: scenePhase) { _, value in workspace.setBackgrounded(value == .background) }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in updateResourcePressure() }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in updateResourcePressure() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            workspace.setConstrained(true)
            workspace.focused = true
        }
        .onChange(of: workspace.constrained) { _, constrained in
            if constrained { showConstrainedNotice() } else { showsConstrainedNotice = false }
        }
        .onChange(of: workspace.rooms.count) { showTileControls() }
        .onChange(of: workspace.focused) { showTileControls() }
        .onChange(of: voiceOver) { showTileControls() }
        .onDisappear {
            pip.detach()
            tileControlsHideTask?.cancel()
            constrainedNoticeTask?.cancel()
        }
    }

    private var pipNavigation: some View {
        navigation
            .task {
                updateResourcePressure()
                if workspace.constrained { showConstrainedNotice() }
                showTileControls()
                workspace.setBackgrounded(scenePhase == .background)
                if workspace.rooms.isEmpty { choosingRooms = true }
                configurePiP()
            }
            .onChange(of: workspace.pipCandidate?.id) { configurePiP() }
            .onChange(of: workspace.isRunning) { configurePiP() }
            .onChange(of: workspace.pipCandidate?.playback.player.state) { pip.invalidatePlaybackState() }
            .onChange(of: workspace.pipCandidate?.playback.isWorking) { pip.invalidatePlaybackState() }
    }

    private var navigation: some View {
        NavigationStack {
            playback
                .navigationTitle("多画面")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(workspace.hasOrigin ? "返回单画面" : "完成", systemImage: "chevron.left") { pip.detach(); workspace.finish() }
                            .tint(.primary)
                            .accessibilityIdentifier("multiwatch.close")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("添加直播间", systemImage: "plus") { choosingRooms = true }
                            .disabled(workspace.rooms.count >= 4)
                            .accessibilityIdentifier("multiwatch.add")
                    }
                }
                // 系统底部工具栏：玻璃样式与位置交给系统，Duo 内外屏和横竖屏自动适配
                .toolbar {
                    if workspace.isRunning { controls }
                }
                .sheet(isPresented: $choosingRooms) {
                    MultiWatchPicker(existing: workspace.rooms.map { MultiWatchSelection(id: $0.id, title: $0.name) }) { additions in
                        for room in additions { workspace.add(id: room.id, title: room.title) }
                    }
                }
        }
    }

    private var playback: some View {
        GeometryReader { geometry in
            let layout = layout(in: geometry)
            MultiWatchPaneLayout(size: geometry.size, frames: layout.tiles) {
                ForEach(Array(workspace.rooms.enumerated()), id: \.element.id) { index, room in
                    MultiWatchTile(room: room, pipActive: workspace.pipID == room.id,
                                   controlsVisible: tileControlsVisible,
                                   showControls: showTileControls, toggleControls: toggleTileControls)
                        .clipped()
                        .opacity(layout.tiles[index].isEmpty ? 0 : 1)
                        .allowsHitTesting(!layout.tiles[index].isEmpty)
                        .accessibilityHidden(layout.tiles[index].isEmpty)
                }
            }
        }
        .padding(8)
        .background(Color(uiColor: .secondarySystemBackground))
        .overlay(alignment: .top) {
            if workspace.constrained && showsConstrainedNotice {
                Text("已降低自动画质，减轻设备负载")
                    .font(.caption)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, 14)
                    .transition(.opacity)
            }
        }
    }

    private func layout(in geometry: GeometryProxy) -> MultiWatchLayout {
        var divisions: [CGRect] = [], occlusions: [CGRect] = []
        if #available(iOS 27.1, *) {
            divisions = geometry.reservedRegions(kind: .division).filter(\.isActive).map(\.frame)
            occlusions = geometry.reservedRegions(kind: .occlusion).filter(\.isActive).map(\.frame)
        }
        return MultiWatchLayout(size: geometry.size, count: workspace.rooms.count,
                               selected: workspace.rooms.firstIndex { $0.id == workspace.selectedID } ?? 0,
                               mode: workspace.layoutMode, focused: workspace.focused,
                               divisions: divisions, occlusions: occlusions)
    }

    @ToolbarContentBuilder private var controls: some ToolbarContent {
        @Bindable var workspace = workspace
        ToolbarItemGroup(placement: .bottomBar) {
            Button(workspace.focused ? "返回多画面" : "放大主画面",
                   systemImage: workspace.focused ? "rectangle.split.2x2" : "arrow.up.left.and.arrow.down.right") {
                withAnimation(reduceMotion ? nil : Theme.glide) { workspace.focused.toggle() }
            }
            .accessibilityIdentifier("multiwatch.focus")
            .tint(.primary)
            Spacer()
            Button(workspace.hasSound ? "全部静音" : "取消静音", systemImage: workspace.hasSound ? "speaker.wave.2" : "speaker.slash") {
                workspace.toggleAllSound()
            }
            .accessibilityIdentifier("multiwatch.mute")
            .tint(.primary)
            Spacer()
            Menu {
                Picker("弹幕", selection: $workspace.danmakuMode) {
                    ForEach(MultiWatchDanmakuMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                            .accessibilityIdentifier("multiwatch.danmaku.\(mode.rawValue)")
                    }
                }
            } label: {
                Label("弹幕：\(workspace.danmakuMode.label)", systemImage: workspace.danmakuMode == .off ? "text.bubble" : "text.bubble.fill")
            }
            .accessibilityValue(workspace.danmakuMode.label)
            .accessibilityIdentifier("multiwatch.danmaku")
            .tint(.primary)
            Spacer()
            Menu {
                if workspace.rooms.count > 1 {
                    Picker("布局", selection: $workspace.layoutMode) {
                        ForEach(MultiWatchLayout.Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                }
                Toggle("锁定当前声音", isOn: $workspace.audioLocked)
                if let room = workspace.pipCandidate {
                    Button(pipActive ? "退出画中画" : "画中画：\(room.name)",
                           systemImage: pipActive ? "pip.exit" : "pip.enter") {
                        configurePiP(); pip.toggle()
                    }
                    .disabled(!pipActive && !room.playback.player.isActive)
                }
                Button("结束全部播放", role: .destructive) { pip.detach(); workspace.finish(stopOrigin: true) }
            } label: { Label("更多", systemImage: "ellipsis") }
            .accessibilityIdentifier("multiwatch.more")
            .tint(.primary)
        }
    }

    // MARK: 画面上的玻璃控件

    /// 每路画面底部的玻璃按钮 4 秒无操作后淡出，点画面再唤出。
    /// 玻璃要对身后逐帧变化的视频重新采样，常驻在四路画面上会一直占着 GPU。
    private func showTileControls() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { tileControlsVisible = true }
        scheduleTileControlsHide()
    }

    private func toggleTileControls() {
        if tileControlsVisible {
            tileControlsHideTask?.cancel()
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { tileControlsVisible = false }
        } else {
            showTileControls()
        }
    }

    private func scheduleTileControlsHide() {
        tileControlsHideTask?.cancel()
        // 旁白用户靠焦点找按钮，不自动隐藏
        guard !voiceOver else { return }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "keepControls") { return }
        #endif
        tileControlsHideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { tileControlsVisible = false }
        }
    }

    /// 降载提示也是玻璃，提示几秒后收起
    private func showConstrainedNotice() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showsConstrainedNotice = true }
        constrainedNoticeTask?.cancel()
        constrainedNoticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showsConstrainedNotice = false }
        }
    }

    private func updateResourcePressure() {
        let process = ProcessInfo.processInfo
        workspace.setConstrained(process.isLowPowerModeEnabled || process.thermalState == .serious || process.thermalState == .critical)
    }

    private func configurePiP() {
        guard workspace.isRunning, let room = workspace.pipCandidate else {
            pip.detach(); pipRoomID = nil; workspace.setPiP(nil)
            return
        }
        if pipRoomID != room.id {
            pip.detach()
            workspace.setPiP(nil)
            pipRoomID = room.id
        }
        pip.attach(player: room.playback.player, automatic: settings.autoPictureInPicture, settings: settings)
        pip.onRequestPlay = { [weak room] in room?.playback.play() }
        pip.onRequestPause = { [weak room] in room?.playback.stopPlayback() }
        pip.isPlaybackRequested = { [weak room] in room?.playback.playbackRequested ?? false }
        pip.onStateChange = { [weak workspace, weak room] active in
            workspace?.setPiP(active ? room?.id : nil)
        }
        pip.danmakuSnapshot = { [weak room, weak settings, weak workspace] in
            guard let room, let settings, let workspace else { return PiPDanmakuSnapshot() }
            return PiPDanmakuSnapshot(messages: room.playback.store.messages, settings: settings.danmakuSettings,
                                      isVisible: workspace.danmakuMode != .off && settings.pictureInPictureDanmaku && room.playback.store.isDanmakuVisible,
                                      isPaused: !room.playback.playbackRequested,
                                      frameRevision: room.playback.player.pipFrames.revision,
                                      sourceID: room.id)
        }
    }
}

private struct MultiWatchPaneLayout: Layout {
    let size: CGSize
    let frames: [CGRect]
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { size }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                       proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}

private struct MultiWatchTile: View {
    let room: PhoneMultiWatchRoom
    let pipActive: Bool
    let controlsVisible: Bool
    let showControls: () -> Void
    let toggleControls: () -> Void
    @Environment(PhoneMultiWatch.self) private var workspace
    private var selected: Bool { workspace.selectedID == room.id }
    private var audible: Bool { !workspace.muted && workspace.audibleID == room.id }
    private var player: FLVLivePlayer { room.playback.player }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                Color.black
                FLVVideoLayerView(player: player).allowsHitTesting(false)
                if workspace.showsDanmaku(for: room) {
                    LiveDanmakuLayer(store: room.playback.store, settings: workspace.danmakuSettings(for: room),
                                     isVisible: true)
                }
                status
            }
            .contentShape(.rect)
            .onTapGesture {
                // 点主画面唤出或收起按钮；点其他画面先切过去
                if selected {
                    toggleControls()
                } else {
                    withAnimation(reduceMotion ? nil : Theme.glide) { workspace.select(room.id) }
                    showControls()
                }
            }
            .accessibilityLabel(selected ? "主画面：\(room.name)" : "副画面：\(room.name)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { workspace.select(room.id) }
            .accessibilityIdentifier("multiwatch.tile.\(room.id)")

            // 用透明度而不是移除：菜单打开时按钮淡出也不会把菜单收掉
            tileBar
                .opacity(controlsVisible ? 1 : 0)
                .allowsHitTesting(controlsVisible)
                .accessibilityHidden(!controlsVisible)
        }
        .clipShape(.rect(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(selected && !workspace.focused && workspace.rooms.count > 1 ? Theme.accent : Color.clear, lineWidth: 2)
        )
        .animation(reduceMotion ? nil : Theme.snap, value: selected)
        .onChange(of: room.playback.isWorking) { _, working in
            if !working { workspace.refreshAutomaticQuality() }
        }
    }

    /// 浮在画面底部的玻璃操作：声音、名字（点按设为主画面）、更多。
    /// 不再占一条实底栏，四路同看时每路多出约 44pt 画面。
    private var tileBar: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 6) {
                Button { workspace.toggleSound(room.id); showControls() } label: {
                    Image(systemName: audible ? "speaker.wave.2.fill" : "speaker.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 38, height: 38)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .frame(width: 44, height: 44).contentShape(.rect)
                }
                .accessibilityLabel(audible ? "关闭\(room.name)的声音" : "收听\(room.name)")
                .accessibilityValue(audible ? "有声" : "静音")
                .accessibilityIdentifier("multiwatch.sound.\(room.id)")

                Button {
                    withAnimation(reduceMotion ? nil : Theme.glide) { workspace.select(room.id) }
                    showControls()
                } label: {
                    Text(room.name).lineLimit(1)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .glassEffect(selected ? .regular.tint(Theme.accent).interactive() : .regular.interactive(),
                                     in: .capsule)
                        .frame(minHeight: 44).contentShape(.rect)
                }
                .layoutPriority(-1)
                .accessibilityLabel("切换到\(room.name)")
                .accessibilityValue((selected ? "主画面" : "副画面") + (audible ? "，正在出声" : "，静音"))
                .accessibilityIdentifier("multiwatch.select.\(room.id)")

                Spacer(minLength: 0)

                Menu {
                    menuItems
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 15, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .frame(width: 44, height: 44).contentShape(.rect)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .accessibilityLabel("\(room.name)的播放选项")
                .accessibilityIdentifier("multiwatch.options.\(room.id)")
            }
            .foregroundStyle(.white)
            .buttonStyle(.plain)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 4)
        // 画面上的玻璃统一用深色，亮画面上白字仍可读
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var menuItems: some View {
        Button("放大这一路", systemImage: "arrow.up.left.and.arrow.down.right") {
            withAnimation(reduceMotion ? nil : Theme.glide) { workspace.select(room.id); workspace.focused = true }
        }
        Button("听这一路", systemImage: "speaker.wave.2") { workspace.listen(room.id) }
        Button(player.isActive || room.playback.isWorking ? "暂停" : "播放 / 重试",
               systemImage: (player.isActive || room.playback.isWorking) ? "pause" : "play") {
            room.playback.togglePlayback()
        }
        Toggle("本画面弹幕", isOn: Binding(get: { room.playback.store.isDanmakuVisible }, set: { workspace.setDanmakuVisible($0, for: room) }))
        Menu("画质") {
            Button(room.manualQuality ? "自动" : "自动 ✓") { workspace.useAutomaticQuality(room) }
            ForEach(Array(room.playback.store.qualities.enumerated()), id: \.offset) { index, quality in
                Button(quality.quality + (index == room.playback.store.selectedQualityIndex ? " ✓" : "")) {
                    workspace.chooseQuality(index, for: room)
                }
            }
        }
        .disabled(room.playback.isWorking)
        if room.playback.store.supportsSmartLines {
            Toggle("智能选线", isOn: Bindable(room.playback.store).smartLineEnabled)
        }
        if room.playback.store.lineCount > 1 {
            Button("手动切线（当前线路 \(room.playback.store.currentLineIndex + 1)）") {
                room.playback.switchLine()
            }.disabled(room.playback.isWorking)
        }
        if workspace.rooms.count > 1 {
            Menu("交换位置") {
                ForEach(workspace.rooms.filter { $0.id != room.id }) { other in
                    Button(other.name) { withAnimation(reduceMotion ? nil : Theme.glide) { workspace.move(room.id, to: other.id) } }
                }
            }
        }
        Button("移除直播间", role: .destructive) { withAnimation(reduceMotion ? nil : Theme.glide) { workspace.remove(room.id) } }
    }

    @ViewBuilder private var status: some View {
        if pipActive {
            Text("正在画中画中播放").font(.caption).foregroundStyle(.white)
        } else if room.playback.isWorking || player.state == .connecting || player.state == .buffering {
            ProgressView().tint(.white)
        } else if case .failed = player.state {
            retry("播放中断")
        } else if room.playback.store.detail?.isLiving == false {
            retry("主播未开播")
        } else if case .failed = room.playback.store.phase {
            retry("加载失败")
        } else if case .reconnecting = player.state {
            Text("正在重连…").font(.caption).foregroundStyle(.white)
        } else if player.state == .waitingForNetwork {
            Label("网络已断开", systemImage: "wifi.slash").font(.caption).foregroundStyle(.white)
        } else if player.state == .idle {
            Button { room.playback.play() } label: {
                Label("播放", systemImage: "play.fill")
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .environment(\.colorScheme, .dark)
        }
    }

    private func retry(_ title: String) -> some View {
        Button { room.playback.play() } label: {
            Label(title + " · 重试", systemImage: "arrow.clockwise")
                .font(.caption.weight(.medium))
        }
        .buttonStyle(.glass)
        .environment(\.colorScheme, .dark)
    }
}

struct MultiWatchPicker: View {
    enum Source: String, CaseIterable, Identifiable {
        case history = "历史", follow = "关注", search = "搜索"
        var id: Self { self }
    }

    let existing: [MultiWatchSelection]
    let onAdd: ([MultiWatchSelection]) -> Void
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var search = SearchStore()
    @State private var query = ""
    @State private var source: Source = .history
    @State private var selection: [MultiWatchSelection] = []

    private var count: Int { existing.count + selection.count }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("正在看 \(existing.count) 路 · 已选 \(selection.count) 路")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Picker("添加来源", selection: $source) {
                        ForEach(Source.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("multiwatch.picker.source")
                }
                switch source {
                case .history:
                    Section("最近观看") {
                        ForEach(library.history.prefix(50)) { room in
                            row(id: room.roomID, title: room.userName, subtitle: room.title)
                        }
                        if library.history.isEmpty { Text("暂无历史记录，可切换关注或搜索").foregroundStyle(.secondary) }
                    }
                case .follow:
                    let groups = library.followGroups()
                    let orderedFollows = groups.live + groups.looping + groups.offline + groups.unknown
                    Section("关注的主播") {
                        ForEach(orderedFollows) { room in
                            row(id: room.roomID, title: room.userName, subtitle: room.title,
                                avatar: room.avatar, status: library.followStatus(room.roomID))
                        }
                        if library.follows.isEmpty { Text("暂无关注，可切换历史或搜索").foregroundStyle(.secondary) }
                    }
                case .search:
                    if let id = MultiWatchRoomInput.roomID(query) {
                        Section("房间号 / 链接") { row(id: id, title: "直播间 \(id)") }
                    }
                    Section("搜索结果") {
                        ForEach(search.rooms) { room in
                            row(id: room.roomID, title: room.userName, subtitle: room.title)
                                .task { await search.loadMoreIfNeeded(currentRoom: room) }
                        }
                        PageFooter(loading: search.isLoadingMore, canLoadMore: search.canLoadMore, load: search.loadNextPage)
                        if search.phase == .loading && search.rooms.isEmpty { ProgressView("搜索中…") }
                        if case .failed(let error) = search.phase {
                            HStack {
                                Text(error).foregroundStyle(.secondary)
                                Spacer()
                                Button("重试") { search.search() }.buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                        if search.phase == .loaded && search.rooms.isEmpty && !search.canLoadMore { Text("没有找到直播间") }
                        if search.phase == .idle { Text("输入主播名后搜索，也可直接粘贴房间号或斗鱼链接").foregroundStyle(.secondary) }
                    }
                }
                if !selection.isEmpty {
                    Section("待添加 · 最多同时看 4 路") {
                        ForEach(selection) { room in row(id: room.id, title: room.title) }
                    }
                }
            }
            .task(id: source) {
                if source == .follow { await library.refreshFollowStatusIfStale() }
            }
            .navigationTitle("加看直播间")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Text("已选 \(selection.count) 路，还可选 \(max(0, 4 - count)) 路")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("添加（\(selection.count)）", action: commit)
                        .buttonStyle(.borderedProminent).disabled(selection.isEmpty)
                        .accessibilityIdentifier("multiwatch.picker.add")
                }
                .padding(12)
                .background(.bar)
            }
            .searchable(text: $query, prompt: "主播、房间号或斗鱼链接")
            .onSubmit(of: .search) { source = .search; search.keyword = query; search.search() }
            .onChange(of: query) { _, value in
                if !value.isEmpty { source = .search }
                search.keyword = ""; search.search()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.accessibilityIdentifier("multiwatch.picker.cancel")
                }
            }
        }
    }

    private func commit() {
        guard !selection.isEmpty, count <= 4 else { return }
        onAdd(selection)
        dismiss()
    }

    /// `status` 只在关注来源提供；未刷新或其他来源不显示。
    private func row(id: String, title: String, subtitle: String? = nil, avatar: String? = nil, status: LiveRoomStatus? = nil) -> some View {
        let playing = existing.contains { $0.id == id }
        let selected = selection.contains { $0.id == id }
        let meta = playing
            ? "正在播放"
            : [status?.label, (subtitle?.isEmpty == false ? subtitle : nil), id]
                .compactMap { $0 }
                .joined(separator: " · ")
        return Button {
            if selected { selection.removeAll { $0.id == id } }
            else if count < 4 { selection.append(MultiWatchSelection(id: id, title: title)) }
        } label: {
            HStack(spacing: 10) {
                if let avatar {
                    AvatarImage(url: avatar, name: title, size: 34, live: status == .live)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).foregroundStyle(.primary).lineLimit(1)
                    Text(meta)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: playing ? "play.circle.fill" : (selected ? "checkmark.circle.fill" : "plus.circle"))
                    .foregroundStyle(Theme.accent)
            }.frame(minHeight: 44)
        }
        .disabled(playing || (!selected && count >= 4))
        .accessibilityIdentifier("multiwatch.pick.\(id)")
    }
}
