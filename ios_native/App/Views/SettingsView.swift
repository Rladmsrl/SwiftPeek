import SwiftUI
import SimpleLiveKit

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library

    @State private var privacyError: String?
    @State private var newKeyword = ""
    @State private var showResetConfirm = false
    @State private var showClearViewingConfirm = false
    @State private var showClearFollowsConfirm = false

    var body: some View {
        @Bindable var settings = settings

        Form {
            // MARK: 外观
            Section("外观") {
                Picker("主题", selection: $settings.appearance) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                Toggle("列表显示热度", isOn: $settings.showHotBadge)
            }

            // MARK: 播放
            Section {
                Picker("默认清晰度", selection: $settings.qualityPreference) {
                    ForEach(QualityPreference.allCases) { preference in
                        Text(preference.label).tag(preference)
                    }
                }
                Toggle("进入直播间自动播放", isOn: $settings.autoPlay)
                Toggle("后台继续播放声音", isOn: $settings.backgroundAudio)
                if PiPController.isSupported {
                    Toggle("切到后台自动画中画", isOn: $settings.autoPictureInPicture)
                }
                Toggle("显示分辨率角标", isOn: $settings.showResolutionBadge)
                Toggle("弱网自动降低清晰度", isOn: $settings.autoLowerQuality)
                LabeledContent("自动播放缓冲", value: "2–6 秒自适应")
            } header: {
                Text("播放")
            } footer: {
                Text("内存缓冲和后台换流可减少中断，网络不稳时缓冲会自动加大，带来少量直播延迟，不保存视频到磁盘。弱网降档只影响当前直播间，不改默认清晰度。关闭后台播放且未进入画中画时，退到后台会停止拉流以节省流量和电量。")
            }

            // MARK: 弹幕
            Section("弹幕") {
                Toggle("默认显示弹幕", isOn: $settings.danmakuVisibleByDefault)

                Text("字体、字号、可见度与画中画弹幕，可在播放页的“弹幕”下拉面板中调整。")
                    .font(.caption).foregroundStyle(.secondary)
                sliderRow(
                    title: "显示区域",
                    value: $settings.danmakuAreaRatio,
                    range: 0.2...1.0,
                    step: 0.1,
                    display: "\(Int((settings.danmakuAreaRatio * 100).rounded()))%"
                )
                sliderRow(
                    title: "滚动速度",
                    value: $settings.danmakuSpeed,
                    range: 60...260,
                    step: 10,
                    display: "\(Int(settings.danmakuSpeed))"
                )
                Toggle("文字描边", isOn: $settings.danmakuStroke)
            }

            // MARK: 屏蔽词
            Section {
                HStack {
                    TextField("添加屏蔽词", text: $newKeyword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(addKeyword)
                    Button("添加", action: addKeyword)
                        .disabled(newKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ForEach(settings.blockKeywords, id: \.self) { keyword in
                    Text(keyword)
                }
                .onDelete { settings.removeBlockKeywords(at: $0) }
            } header: {
                Text("弹幕屏蔽词")
            } footer: {
                Text("命中任一关键词的弹幕不会出现在飞幕和列表中，匹配不区分大小写。")
            }

            // MARK: 历史与关注
            Section {
                Toggle("记录观看历史", isOn: $settings.historyEnabled)
                Picker("历史保留条数", selection: $settings.historyLimit) {
                    ForEach([50, 100, 200, 500], id: \.self) { limit in
                        Text("\(limit) 条").tag(limit)
                    }
                }
                .disabled(!settings.historyEnabled)
                Button("清空观看记录与日志", role: .destructive) {
                    showClearViewingConfirm = true
                }

                Button("清空关注（\(library.follows.count)）", role: .destructive) {
                    showClearFollowsConfirm = true
                }
                .disabled(library.follows.isEmpty)
            } header: {
                Text("数据")
            }

            Section("隐私与诊断") {
                Toggle("记录本地诊断日志", isOn: $settings.diagnosticsEnabled)
                let logFile = LiveDiagnostics.directory.appendingPathComponent("playback.log")
                if FileManager.default.fileExists(atPath: logFile.path) {
                    ShareLink(item: logFile) {
                        Label("分享诊断日志", systemImage: "square.and.arrow.up")
                    }
                }
                Text("默认关闭。开启后在本机记录房间号、时间和播放状态，最多约 8 MB。分享前请检查内容。历史开关同时控制录像续播记录；清理保留关注，并删除本机分享临时文件。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Button("恢复默认设置", role: .destructive) { showResetConfirm = true }
            }
        }
        .alert("清理未完成", isPresented: Binding(get: { privacyError != nil }, set: { if !$0 { privacyError = nil } })) {
            Button("好") { privacyError = nil }
        } message: { Text(privacyError ?? "") }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: settings.historyLimit) { _, limit in
            // 调小上限立即生效，而不是等下一次写入才裁剪
            if !library.trimHistory(to: limit) { privacyError = "未能更新本地观看记录，请重试。" }
        }
        .confirmationDialog(
            "恢复全部设置为默认值？",
            isPresented: $showResetConfirm,
            titleVisibility: .visible
        ) {
            Button("恢复默认", role: .destructive) { settings.resetToDefaults() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog(
            "清空观看历史、录像续播进度与本地诊断日志？",
            isPresented: $showClearViewingConfirm,
            titleVisibility: .visible
        ) {
            Button("清空", role: .destructive) { clearViewingData() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog(
            "清空全部 \(library.follows.count) 个关注？此操作无法撤销。",
            isPresented: $showClearFollowsConfirm,
            titleVisibility: .visible
        ) {
            Button("清空关注", role: .destructive) {
                if !library.clearFollows() { privacyError = "未能清空关注，请重试。" }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func clearViewingData() {
        do {
            try LiveDiagnostics.clear()
            let shares = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleLiveFollowShares", isDirectory: true)
            if FileManager.default.fileExists(atPath: shares.path) { try FileManager.default.removeItem(at: shares) }
            ReplayProgressStore.shared.clear()
            try library.clearHistory()
        } catch {
            privacyError = "未能清除全部记录，请重试。"
        }
    }

    private func addKeyword() {
        settings.addBlockKeyword(newKeyword)
        newKeyword = ""
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        display: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(display)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .font(.callout)
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(title)
                .accessibilityValue(display)
        }
    }
}
