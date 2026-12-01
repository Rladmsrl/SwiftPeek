import SwiftUI
import SimpleLiveKit
import UIKit

/// Both children retain their identity across resizing, folding and fullscreen.
/// In particular the UIKit video host is never replaced by a second host.
struct AdaptivePlaybackContainer<Video: View, Companion: View>: View {
    let fullscreen: Bool
    @ViewBuilder var video: (EdgeInsets) -> Video
    @ViewBuilder var companion: () -> Companion
    @State private var windowSafeArea: UIEdgeInsets = .zero
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        ZStack {
            // Stay inside the safe area so UIKit delivers safeAreaInsetsDidChange on every
            // rotation, fold/unfold, or status-bar transition while reading window-level insets.
            WindowSafeAreaReader(insets: $windowSafeArea)
                .allowsHitTesting(false)

            GeometryReader { geometry in
                let layout = layout(in: geometry)
                let controlsInsets = controlsInsets(for: layout)
                PlaybackPaneLayout(size: geometry.size, layout: layout) {
                    video(controlsInsets)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .contentShape(.rect)
                        // A collapsed UIKit scroll/list pane can retain its old hit
                        // region. Keep player controls above it without replacing the host.
                        .zIndex(1)

                    companion()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .contentShape(.rect)
                        .opacity(layout.companion.isEmpty ? 0 : 1)
                        .allowsHitTesting(!layout.companion.isEmpty)
                        .accessibilityHidden(layout.companion.isEmpty)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                #if DEBUG
                .onChange(of: layout, initial: true) { _, value in
                    var fields = [
                        "container": String(describing: geometry.size),
                        "video": String(describing: value.video),
                        "companion": String(describing: value.companion),
                        "safeControls": String(describing: value.safeControls),
                        "fullscreen": String(fullscreen)
                    ]
                    if #available(iOS 27.1, *) {
                        fields["divisions"] = String(describing: geometry.reservedRegions(kind: .division).filter(\.isActive).map(\.frame))
                        fields["occlusions"] = String(describing: geometry.reservedRegions(kind: .occlusion).filter(\.isActive).map(\.frame))
                    }
                    LiveDiagnostics.record("ui.playbackLayout", fields: fields)
                }
                #endif
            }
            // Fullscreen video extends edge-to-edge (ignoring hidden Duo side-bar / safe-area insets)
            // while interactive controls receive `controlsInsets` from `layout.safeControls`.
            .ignoresSafeArea(fullscreen ? .all : [])
        }
        // 只在内容区内铺分隔色（视频与面板之间的 1pt 缝），不延伸到导航栏和标签栏后面
        .background(fullscreen ? Color.black : Color(uiColor: .separator), ignoresSafeAreaEdges: [])
        .background {
            if fullscreen { Color.black.ignoresSafeArea() }
        }
    }

    private func layout(in geometry: GeometryProxy) -> PlaybackLayout {
        let safeArea: CGRect? = fullscreen ? CGRect(
            x: windowSafeArea.left,
            y: windowSafeArea.top,
            width: max(0, geometry.size.width - windowSafeArea.left - windowSafeArea.right),
            height: max(0, geometry.size.height - windowSafeArea.top - windowSafeArea.bottom)
        ) : nil
        if #available(iOS 27.1, *) {
            // Reserved-region frames use this GeometryReader's local coordinates.
            func frames(_ kind: ReservedRegion.Kind) -> [CGRect] {
                // frame already includes the margins for interactive content.
                geometry.reservedRegions(kind: kind).filter(\.isActive).map(\.frame)
            }
            return PlaybackLayout(size: geometry.size, fullscreen: fullscreen, safeArea: safeArea,
                                  divisions: frames(.division), occlusions: frames(.occlusion))
        }
        return PlaybackLayout(size: geometry.size, fullscreen: fullscreen, safeArea: safeArea)
    }

    private func controlsInsets(for layout: PlaybackLayout) -> EdgeInsets {
        guard fullscreen, !layout.video.isEmpty, !layout.safeControls.isEmpty else { return EdgeInsets() }
        let top = max(0, layout.safeControls.minY - layout.video.minY)
        let left = max(0, layout.safeControls.minX - layout.video.minX)
        let bottom = max(0, layout.video.maxY - layout.safeControls.maxY)
        let right = max(0, layout.video.maxX - layout.safeControls.maxX)
        let isRTL = layoutDirection == .rightToLeft
        return EdgeInsets(
            top: top,
            leading: isRTL ? right : left,
            bottom: bottom,
            trailing: isRTL ? left : right
        )
    }
}

/// Reads the hosting window's hardware safe-area insets (excluding hidden navigation/tab-bar
/// chrome such as the Duo vertical side bar when `.toolbar(.hidden)` is active).
private struct WindowSafeAreaReader: UIViewRepresentable {
    @Binding var insets: UIEdgeInsets

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onChange = { next in insets = next }
        return view
    }

    func updateUIView(_ uiView: ReaderView, context: Context) {
        uiView.onChange = { next in insets = next }
        uiView.reportIfNeeded()
    }

    final class ReaderView: UIView {
        var onChange: ((UIEdgeInsets) -> Void)?
        private var lastReported: UIEdgeInsets?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportIfNeeded()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            reportIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportIfNeeded()
        }

        func reportIfNeeded() {
            guard let window else { return }
            let raw = window.safeAreaInsets
            guard raw != lastReported else { return }
            lastReported = raw
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lastReported == raw else { return }
                self.onChange?(raw)
            }
        }
    }
}

/// Place children through the layout system so visual and touch coordinates
/// share the same bounds when system bars disappear or change axis.
private struct PlaybackPaneLayout: Layout {
    let size: CGSize
    let layout: PlaybackLayout

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { size }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, [layout.video, layout.companion]) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading,
                       proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}

/// Keep metadata readable at large text sizes without starving the list below it.
struct PlaybackCompanion<Info: View, Content: View>: View {
    @ViewBuilder var info: () -> Info
    @ViewBuilder var content: () -> Content
    @State private var infoHeight: CGFloat = 96

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                ScrollView {
                    info()
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                            // 全屏时 companion 宽度会收为 0，不能把 0 宽下的异常换行高度写进 infoHeight
                            if size.width > 0, size.height > 0 { infoHeight = size.height }
                        }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(infoHeight, geometry.size.height * 0.4))
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        // 浅色为白，深色为次级灰：深色模式下面板与纯黑视频区分得开
        .background(Color(uiColor: .secondarySystemGroupedBackground))
    }
}
