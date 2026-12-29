import SimpleLiveKit
import SwiftUI
import UIKit

/// 直播间封面网格。推荐、分类和搜索共用同一种列宽与间距。
private struct RoomGrid<Rooms: RandomAccessCollection>: View where Rooms.Element == LiveRoomItem {
    let rooms: Rooms
    var loadMore: ((LiveRoomItem) async -> Void)?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        ResponsiveMediaGrid(minimumWidth: horizontalSizeClass == .regular ? 216 : 160, spacing: 12, rowSpacing: 20) {
            ForEach(rooms) { room in
                NavigationLink(value: RoomRoute(roomID: room.roomID, title: room.userName.isEmpty ? room.title : room.userName)) {
                    RoomCard(room: room)
                }
                .buttonStyle(PressableStyle())
                .contextMenu {
                    NavigationLink(value: ReplayRoute(roomID: room.roomID)) {
                        Label("查看录像", systemImage: "play.rectangle.on.rectangle")
                    }
                    Button("复制房间号", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = room.roomID
                    }
                }
                .task { await loadMore?(room) }
            }
        }
        .padding(.horizontal, 16)
    }
}

struct RecommendView: View {
    let store: RecommendStore
    @Binding var path: NavigationPath
    /// 列表本身在屏上（没有被推入的直播间盖住、所在 Tab 被选中）
    @State private var isShowing = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                RoomGrid(rooms: store.rooms) { await store.loadMoreIfNeeded(currentItem: $0) }
                    .padding(.top, 4)

                PageFooter(loading: store.isLoadingMore, canLoadMore: store.canLoadMore, load: store.loadNextPage)
                    .padding(.vertical, 12)

                PhaseStateView(phase: store.phase, isEmpty: store.rooms.isEmpty && !store.canLoadMore) {
                    Task { await store.refresh() }
                }
            }
            .navigationTitle("斗鱼推荐")
            .liveDestinations()
            .refreshable { await store.refresh() }
            // 从直播间返回、切回 Tab 都不自动刷新，否则已翻过的几页会被第一页替换、位置丢失。
            // 只在回到 App 且列表正显示时按过期刷新，或由用户下拉刷新。
            .task { if store.rooms.isEmpty && !store.canLoadMore { await store.refresh() } }
            .onAppear { isShowing = true }
            .onDisappear { isShowing = false }
            .refreshesWhenReturning { if isShowing { await store.refreshIfStale() } }
        }
    }
}

/// 分类：上方一条分区滑块，下方是当前分区的图标网格。
/// 取代原来把全部分区一次铺开的长列表，常用分区一屏可见。
struct CategoryView: View {
    let store: CategoryStore
    @State private var group: String?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var children: [LiveSubCategory] {
        store.categories.first { $0.id == group }?.children ?? []
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                ResponsiveMediaGrid(minimumWidth: horizontalSizeClass == .regular ? 96 : 76, spacing: 8, rowSpacing: 20) {
                    ForEach(children) { sub in
                        NavigationLink(value: sub) {
                            CategoryTile(category: sub)
                        }
                        .buttonStyle(PressableStyle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
                .id(group)
            }
            .safeAreaBar(edge: .top) {
                if !store.categories.isEmpty {
                    ChipBar(items: store.categories.map { ChipItem(id: $0.id, title: $0.name) }, selection: $group)
                        .contentMargins(.horizontal, 16, for: .scrollContent)
                        .padding(.bottom, 4)
                }
            }
            .navigationTitle("分类")
            .navigationDestination(for: LiveSubCategory.self) { sub in
                CategoryRoomsView(category: sub)
            }
            .liveDestinations()
            .overlay {
                PhaseStateView(phase: store.phase, isEmpty: store.categories.isEmpty) {
                    Task { await store.load() }
                }
            }
            .task {
                await store.load()
                if group == nil { group = store.categories.first?.id }
            }
            .onChange(of: store.categories.first?.id) { _, first in
                if group == nil { group = first }
            }
        }
    }
}

struct CategoryRoomsView: View {
    @State private var store: CategoryRoomsStore
    @State private var isShowing = false

    init(category: LiveSubCategory) {
        _store = State(initialValue: CategoryRoomsStore(category: category))
    }

    var body: some View {
        ScrollView {
            RoomGrid(rooms: store.rooms) { await store.loadMoreIfNeeded(currentItem: $0) }
                .padding(.top, 4)

            PageFooter(loading: store.isLoadingMore, canLoadMore: store.canLoadMore, load: store.loadNextPage)
                .padding(.vertical, 12)

            PhaseStateView(phase: store.phase, isEmpty: store.rooms.isEmpty && !store.canLoadMore) {
                Task { await store.refresh() }
            }
        }
        .navigationTitle(store.category.name)
        .refreshable { await store.refresh() }
        // 与推荐页一致：返回时不自动刷新，回到 App 且列表正显示时才按过期刷新
        .task { if store.rooms.isEmpty && !store.canLoadMore { await store.refresh() } }
        .onAppear { isShowing = true }
        .onDisappear { isShowing = false }
        .refreshesWhenReturning { if isShowing { await store.refreshIfStale() } }
    }
}

struct SearchView: View {
    @Bindable var store: SearchStore
    @State private var path = NavigationPath()

    init(store: SearchStore) {
        self.store = store
    }

    private var directRoomID: String? {
        let trimmed = store.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return trimmed
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if let directRoomID {
                    NavigationLink(value: RoomRoute(roomID: directRoomID, title: "房间 \(directRoomID)")) {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.right.circle.fill")
                                .foregroundStyle(Theme.accent)
                            Text("直接进入直播间 \(directRoomID)")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Theme.softFill, in: .rect(cornerRadius: 12))
                    }
                    .buttonStyle(PressableStyle())
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                }

                Picker("范围", selection: $store.scope) {
                    ForEach(SearchStore.Scope.allCases) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)
                .onChange(of: store.scope) { store.search() }

                switch store.scope {
                case .rooms:
                    RoomGrid(rooms: store.rooms) { await store.loadMoreIfNeeded(currentRoom: $0) }
                case .anchors:
                    LazyVStack(spacing: 0) {
                        ForEach(store.anchors) { anchor in
                            NavigationLink(
                                value: RoomRoute(roomID: anchor.roomID, title: anchor.userName)
                            ) {
                                AnchorRow(anchor: anchor)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(PressableStyle())
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(Theme.hairline).frame(height: 0.5).padding(.leading, 56)
                            }
                            .task { await store.loadMoreIfNeeded(currentAnchor: anchor) }
                        }
                    }
                    .padding(.horizontal, 16)
                }

                PageFooter(loading: store.isLoadingMore, canLoadMore: store.canLoadMore, load: store.loadNextPage)
                    .padding(.vertical, 12)

                if store.phase == .idle {
                    ContentUnavailableView {
                        Label("搜索斗鱼", systemImage: "magnifyingglass")
                    } description: {
                        Text("输入主播昵称或房间号\n也可以直接粘贴直播间、录像链接")
                    }
                    .padding(.top, 40)
                } else {
                    PhaseStateView(
                        phase: store.phase,
                        isEmpty: !store.canLoadMore && (store.scope == .rooms ? store.rooms.isEmpty : store.anchors.isEmpty),
                        emptyText: "没有找到结果"
                    ) {
                        store.search()
                    }
                }
            }
            .navigationTitle("搜索")
            .searchable(text: $store.keyword, prompt: "主播昵称、直播间或录像链接")
            .onChange(of: store.keyword) { _, value in
                if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    store.search()
                }
            }
            .onSubmit(of: .search) {
                let trimmed = store.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
                // 粘贴的完整录像链接或直播间链接直接打开；纯数字同时展示快捷直达卡片并允许按昵称搜索
                if let replay = DouyuReplayService.parseLink(trimmed) {
                    path.append(ReplayRoute(hashID: replay.hashID, start: replay.start))
                } else if trimmed.contains("://") || trimmed.contains(":"),
                          let roomID = RoomLink.roomID(from: trimmed) {
                    path.append(RoomRoute(roomID: roomID, title: "房间 \(roomID)"))
                } else {
                    store.search()
                }
            }
            .liveDestinations()
        }
    }
}
