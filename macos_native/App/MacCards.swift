import AppKit
import SimpleLiveKit
import SwiftUI

/// 直播间卡片：与 iOS 共用 `RoomCard`，悬停时封面在圆角内轻微放大。
struct MacRoomCard: View {
    let room: LiveRoomItem
    var watchedAt: Date?
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: open) {
            RoomCard(room: room, watchedAt: watchedAt, highlighted: hovered)
        }
        .buttonStyle(PressableStyle())
        .onHover { hovered = $0 }
        .help("打开 \(room.userName) 的直播间")
    }
}

struct MacCategoryButton: View {
    let category: LiveSubCategory
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: open) {
            CategoryTile(category: category, highlighted: hovered)
        }
        .buttonStyle(PressableStyle())
        .onHover { hovered = $0 }
        .help("浏览\(category.name)直播")
    }
}

/// 关注的主播：头像、名字和当前标题一行排开，正在直播的带橙色细环和橙点，轮播的带循环图标。
struct MacFollowTile: View {
    let item: FollowedRoom
    /// nil 表示尚未刷新
    let status: LiveRoomStatus?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                AvatarImage(url: item.avatar, name: item.userName, size: 40, live: status == .live)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.userName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(item.title).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                if status == .live {
                    LiveDot()
                } else if status == .looping {
                    Image(systemName: "repeat").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .macHoverFill(radius: 12)
        }
        .buttonStyle(PressableStyle())
        .help("进入 \(item.userName) 的直播间")
        .accessibilityValue(status?.label ?? "")
    }
}

struct MacRoomGrid: View {
    let rooms: [LiveRoomItem]
    let phase: LoadPhase
    var isLoadingMore = false
    let canLoadMore: Bool
    let loadNextPage: @MainActor () async -> Void
    let open: (String) -> Void
    var openReplays: ((String) -> Void)?
    let retry: () -> Void
    var loadMore: ((LiveRoomItem) async -> Void)?

    var body: some View {
        VStack(spacing: 20) {
            PhaseStateView(phase: phase, isEmpty: rooms.isEmpty && !canLoadMore, emptyText: "暂无直播间", retry: retry)
            LazyVGrid(columns: MacDesign.columns, spacing: 28) {
                ForEach(rooms) { room in
                    MacRoomCard(room: room) { open(room.roomID) }
                        .contextMenu {
                            if let openReplays {
                                Button("查看录像") { openReplays(room.roomID) }
                            }
                            Button("复制房间号") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(room.roomID, forType: .string)
                            }
                        }
                        .task { await loadMore?(room) }
                }
            }
            PageFooter(loading: isLoadingMore, canLoadMore: canLoadMore, load: loadNextPage)
        }
    }
}
