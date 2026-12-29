import Foundation
import Observation
import SimpleLiveKit

/// 全局单例站点。后续接入虎牙/B站/抖音时改为 `[any LiveSite]` 注册表即可。
@MainActor
enum Sites {
    static let douyu = DouyuSite()
}

// MARK: - 房间状态确认

/// 按房间独立可观察，避免一个房间确认完成引起整屏所有卡片重绘。
@MainActor
@Observable
private final class RoomStatusBox {
    var status: LiveRoomStatus
    @ObservationIgnored var confirmedAt: Date?
    @ObservationIgnored var lastAccessedAt: Date

    init(status: LiveRoomStatus = .loopCandidate, confirmedAt: Date? = nil, accessedAt: Date) {
        self.status = status
        self.confirmedAt = confirmedAt
        self.lastAccessedAt = accessedAt
    }
}

/// 列表里的轮播类型房间（`.loopCandidate`）主播可能正在真直播，只有房间自身的
/// 状态接口说得准。卡片出现时逐个确认：限制并发、短时缓存，确认结果对所有列表共享。
@MainActor
final class RoomStatusConfirmations {
    static let shared = RoomStatusConfirmations()
    /// 同一房间在这段时间内不重复请求
    static let lifetime: TimeInterval = 120
    static let concurrency = 4

    private var boxes: [String: RoomStatusBox] = [:]
    private var lastPrune: Date?
    /// 每个房间最多一个进行中的确认，所有卡片共同等待它。
    /// 原先用集合占位：滑走的卡片取消后仍占着房间号，滑回来的新卡片直接返回，
    /// 而旧请求拿到名额时已取消、什么也不查，这张卡就一直停在待确认、看起来像在直播。
    private struct Pending {
        let token: Int
        let task: Task<Void, Never>
        var waiters: Int
    }
    private var inFlight: [String: Pending] = [:]
    private var nextToken = 0
    private var running = 0
    private var waiters: [(ticket: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var unavailableObservers: [UUID: @MainActor (String) -> Void] = [:]
    private let lookup: @MainActor (String) async throws -> LiveRoomStatus
    private let now: () -> Date

    init(lookup: (@MainActor (String) async throws -> LiveRoomStatus)? = nil, now: @escaping () -> Date = Date.init) {
        self.lookup = lookup ?? { try await Sites.douyu.roomBrief(roomID: $0).status }
        self.now = now
    }

    @discardableResult
    func observeUnavailable(_ handler: @escaping @MainActor (String) -> Void) -> UUID {
        let token = UUID()
        unavailableObservers[token] = handler
        return token
    }

    func removeObserver(_ token: UUID?) {
        guard let token else { return }
        unavailableObservers.removeValue(forKey: token)
    }

    /// 记录来自直播间详情、断流重连或关注刷新的权威开播状态；若确认下播/轮播，立即通知发现页移除。
    func record(roomID: String, status: LiveRoomStatus) {
        guard !roomID.isEmpty, status != .unknown, status != .loopCandidate else { return }
        let stamp = now()
        let entry = box(for: roomID)
        if entry.status != status { entry.status = status }
        entry.confirmedAt = stamp
        if status == .offline || status == .looping {
            notifyUnavailable(roomID)
        }
    }

    private func notifyUnavailable(_ roomID: String) {
        for observer in Array(unavailableObservers.values) {
            observer(roomID)
        }
    }

    private func pruneIfNeeded(keeping id: String, at stamp: Date) {
        // A follow refresh can publish thousands of confirmations in one pass.
        // Expiry is measured in minutes, so sweep at most once per minute.
        guard boxes.count > 256 else { return }
        if let lastPrune, (0..<60).contains(stamp.timeIntervalSince(lastPrune)) { return }
        lastPrune = stamp
        boxes = boxes.filter { key, box in
            key == id || inFlight[key] != nil || stamp.timeIntervalSince(box.lastAccessedAt) < Self.lifetime * 5
        }
    }

    private func box(for id: String) -> RoomStatusBox {
        let stamp = now()
        if let existing = boxes[id] {
            existing.lastAccessedAt = stamp
            return existing
        }
        pruneIfNeeded(keeping: id, at: stamp)
        let created = RoomStatusBox(accessedAt: stamp)
        boxes[id] = created
        return created
    }

    /// 待确认的房间在确认前不显示状态；确认过期后仍沿用上次结果，直到重新确认完成。
    /// 对于普通列表项，若近期已从房间详情/关注刷新/重连中拿到权威状态，则优先返回该权威状态。
    func status(of room: LiveRoomItem) -> LiveRoomStatus {
        if room.status == .loopCandidate {
            return box(for: room.roomID).status
        }
        if let existing = boxes[room.roomID],
           let confirmedAt = existing.confirmedAt,
           now().timeIntervalSince(confirmedAt) < Self.lifetime {
            return existing.status
        }
        return room.status
    }

    /// 确认并返回房间状态（用于发现页在展示前过滤掉轮播和未开播房间）。
    func confirm(_ room: LiveRoomItem) async -> LiveRoomStatus {
        await confirmIfNeeded(room)
        return status(of: room)
    }

    /// 由卡片的 `.task` 调用。卡片滑出屏幕时任务被取消；同一房间的所有卡片都走开后，
    /// 排队中的请求随之放弃。查询失败不缓存，卡片下次出现时重试。
    func confirmIfNeeded(_ room: LiveRoomItem) async {
        guard room.status == .loopCandidate, !Task.isCancelled else { return }
        let id = room.roomID
        if let confirmedAt = boxes[id]?.confirmedAt, now().timeIntervalSince(confirmedAt) < Self.lifetime { return }
        var pending: Pending
        if let existing = inFlight[id] {
            pending = existing
        } else {
            nextToken += 1
            let token = nextToken
            pending = Pending(token: token, task: Task { [weak self] in await self?.confirm(id, token: token) }, waiters: 0)
        }
        pending.waiters += 1
        inFlight[id] = pending
        let task = pending.task
        let token = pending.token
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.leave(id, token: token) }
        }
    }

    private func leave(_ id: String, token: Int) {
        guard var pending = inFlight[id], pending.token == token else { return }
        pending.waiters -= 1
        if pending.waiters > 0 {
            inFlight[id] = pending
        } else {
            inFlight[id] = nil
            pending.task.cancel()
        }
    }

    private func confirm(_ id: String, token: Int) async {
        defer { if inFlight[id]?.token == token { inFlight[id] = nil } }
        guard await acquire() else { return }
        defer { release() }
        guard !Task.isCancelled, let status = try? await lookup(id), !Task.isCancelled else { return }
        let stamp = now()
        let entry = box(for: id)
        if entry.status != status { entry.status = status }
        entry.confirmedAt = stamp
        if status == .offline || status == .looping {
            notifyUnavailable(id)
        }
    }

    /// 返回 false 表示排队期间被取消，没有拿到名额。
    private func acquire() async -> Bool {
        if running < Self.concurrency {
            running += 1
            return true
        }
        nextToken += 1
        let ticket = nextToken
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled { continuation.resume(returning: false) }
                else { waiters.append((ticket, continuation)) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.abandon(ticket) }
        }
    }

    private func abandon(_ ticket: Int) {
        guard let index = waiters.firstIndex(where: { $0.ticket == ticket }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    /// 名额直接转交给下一个等待者，`running` 不变。
    private func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().continuation.resume(returning: true) }
    }
}

// MARK: - 推荐

@MainActor
@Observable
final class RecommendStore {
    var rooms: [LiveRoomItem] = []
    var phase: LoadPhase = .idle
    var isLoadingMore = false

    private var page = 1
    private var hasMore = true
    /// 下拉刷新会让进行中的 loadMore 作废，避免旧页数据接到新列表上。
    private var loadGeneration = 0
    @ObservationIgnored private var loadMoreTask: Task<Void, Never>?
    @ObservationIgnored private let confirmations: RoomStatusConfirmations
    @ObservationIgnored private var unavailableObserver: UUID?
    private let fetch: @MainActor (Int) async throws -> LiveCategoryResult

    init(
        confirmations: RoomStatusConfirmations? = nil,
        fetch: (@MainActor (Int) async throws -> LiveCategoryResult)? = nil
    ) {
        let resolvedConfirmations = confirmations ?? .shared
        self.confirmations = resolvedConfirmations
        self.fetch = fetch ?? { try await Sites.douyu.recommendRooms(page: $0) }
        self.unavailableObserver = resolvedConfirmations.observeUnavailable { [weak self] id in
            self?.rooms.removeAll { $0.roomID == id }
        }
    }

    isolated deinit {
        confirmations.removeObserver(unavailableObserver)
    }

    /// 发现页只展示在线直播中的房间：
    /// 1. 列表明确标为未开播/轮播，或近期已确认为未开播/轮播的直接滤掉；
    /// 2. 轮播类型房间（`.loopCandidate`）并发逐房确认，仅保留确认为 `.live` 的房间；
    /// 3. 确认接口异常时保守过滤，不让未确认的轮播房混入发现页。
    private func filterLiveRooms(_ items: [LiveRoomItem]) async -> [LiveRoomItem] {
        guard !items.isEmpty else { return [] }
        let candidates = items.filter { confirmations.status(of: $0) == .loopCandidate }
        if !candidates.isEmpty {
            let store = confirmations
            await withTaskGroup(of: Void.self) { group in
                for item in candidates {
                    group.addTask { @MainActor in
                        await store.confirmIfNeeded(item)
                    }
                }
            }
        }
        return items.filter { item in
            switch confirmations.status(of: item) {
            case .offline, .looping, .loopCandidate:
                return false
            case .live, .unknown:
                return true
            }
        }
    }

    /// 列表只在这次加载时准确。App 长时间开着，回到前台时超过这个时长就重新加载。
    static let staleAfter: TimeInterval = 300
    private(set) var loadedAt: Date?

    func refreshIfStale(now: Date = Date()) async {
        guard let loadedAt, phase != .loading, now.timeIntervalSince(loadedAt) >= Self.staleAfter else { return }
        await refresh(quietly: true)
    }

    /// `quietly`: an automatic reload that fails keeps the rooms already on screen.
    /// 页码和 hasMore 只在成功时改写：静默刷新失败保留旧列表，也必须保留它对应的分页位置，
    /// 否则下一次加载会重新请求第 2 页，结果全被去重滤掉，无限滚动就此卡住。
    func refresh(quietly: Bool = false) async {
        loadGeneration += 1
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoadingMore = false
        let generation = loadGeneration
        phase = .loading
        do {
            var currentPage = 1
            var result = try await fetch(currentPage)
            guard generation == loadGeneration else { return }
            var filtered = await filterLiveRooms(result.items)
            guard generation == loadGeneration else { return }
            var extraFetches = 0
            while filtered.isEmpty, result.hasMore, extraFetches < 2 {
                currentPage += 1
                extraFetches += 1
                result = try await fetch(currentPage)
                guard generation == loadGeneration else { return }
                filtered = await filterLiveRooms(result.items)
                guard generation == loadGeneration else { return }
            }
            rooms = filtered.deduplicatedByID()
            page = currentPage
            hasMore = result.hasMore
            loadedAt = Date()
            phase = .loaded
        } catch is CancellationError {
            guard generation == loadGeneration else { return }
            phase = rooms.isEmpty ? .idle : .loaded
        } catch {
            guard generation == loadGeneration else { return }
            if Task.isCancelled {
                phase = rooms.isEmpty ? .idle : .loaded
                return
            }
            phase = quietly && !rooms.isEmpty ? .loaded : .failed(error.localizedDescription)
        }
    }

    func loadMoreIfNeeded(currentItem item: LiveRoomItem) async {
        guard hasMore, !isLoadingMore, phase == .loaded else { return }
        // 距末尾 6 个卡片时预取
        guard let index = rooms.firstIndex(of: item), index >= rooms.count - 6 else { return }
        await loadNextPage()
    }

    var canLoadMore: Bool { phase == .loaded && hasMore }

    func loadNextPage() async {
        guard canLoadMore, !isLoadingMore else { return }
        isLoadingMore = true
        let generation = loadGeneration
        let startPage = page + 1
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.loadGeneration {
                    self.isLoadingMore = false
                    self.loadMoreTask = nil
                }
            }
            do {
                var targetPage = startPage
                var attempts = 0
                while attempts < 3 {
                    attempts += 1
                    let result = try await self.fetch(targetPage)
                    guard generation == self.loadGeneration, !Task.isCancelled else { return }
                    let filtered = await self.filterLiveRooms(result.items)
                    guard generation == self.loadGeneration, !Task.isCancelled else { return }
                    self.page = targetPage
                    self.hasMore = result.hasMore
                    // 斗鱼分页偶发重复，按 roomID 去重
                    let fresh = filtered.deduplicatedByID(excluding: self.rooms)
                    if !fresh.isEmpty {
                        self.rooms.append(contentsOf: fresh)
                        return
                    }
                    guard result.hasMore else { return }
                    targetPage += 1
                }
            } catch {
                // 瞬时错误或取消不锁死 hasMore，继续滚动时可自动重试
            }
        }
        loadMoreTask = task
        await task.value
    }
}

// MARK: - 分类

@MainActor
@Observable
final class CategoryStore {
    var categories: [LiveCategory] = []
    var phase: LoadPhase = .idle

    func load(force: Bool = false) async {
        guard force || categories.isEmpty else { return }
        guard phase != .loading else { return }
        phase = .loading
        do {
            categories = try await Sites.douyu.categories()
            phase = .loaded
        } catch is CancellationError {
            phase = categories.isEmpty ? .idle : .loaded
        } catch {
            if Task.isCancelled {
                phase = categories.isEmpty ? .idle : .loaded
                return
            }
            phase = categories.isEmpty ? .failed(error.localizedDescription) : .loaded
        }
    }
}

@MainActor
@Observable
final class CategoryRoomsStore {
    let category: LiveSubCategory
    var rooms: [LiveRoomItem] = []
    var phase: LoadPhase = .idle

    private var page = 1
    private var hasMore = true
    private(set) var isLoadingMore = false
    private var loadGeneration = 0
    @ObservationIgnored private var loadMoreTask: Task<Void, Never>?
    private let fetch: @MainActor (LiveSubCategory, Int) async throws -> LiveCategoryResult

    init(category: LiveSubCategory, fetch: (@MainActor (LiveSubCategory, Int) async throws -> LiveCategoryResult)? = nil) {
        self.category = category
        self.fetch = fetch ?? { try await Sites.douyu.categoryRooms($0, page: $1) }
    }

    /// 列表只在这次加载时准确。App 长时间开着，回到前台时超过这个时长就重新加载。
    static let staleAfter: TimeInterval = 300
    private(set) var loadedAt: Date?

    func refreshIfStale(now: Date = Date()) async {
        guard let loadedAt, phase != .loading, now.timeIntervalSince(loadedAt) >= Self.staleAfter else { return }
        await refresh(quietly: true)
    }

    /// `quietly`: an automatic reload that fails keeps the rooms already on screen.
    /// 与推荐页相同：分页位置只在成功时改写。
    func refresh(quietly: Bool = false) async {
        loadGeneration += 1
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoadingMore = false
        let generation = loadGeneration
        phase = .loading
        do {
            let result = try await fetch(category, 1)
            guard generation == loadGeneration else { return }
            rooms = result.items.deduplicatedByID()
            page = 1
            hasMore = result.hasMore
            loadedAt = Date()
            phase = .loaded
        } catch is CancellationError {
            guard generation == loadGeneration else { return }
            phase = rooms.isEmpty ? .idle : .loaded
        } catch {
            guard generation == loadGeneration else { return }
            if Task.isCancelled {
                phase = rooms.isEmpty ? .idle : .loaded
                return
            }
            phase = quietly && !rooms.isEmpty ? .loaded : .failed(error.localizedDescription)
        }
    }

    func loadMoreIfNeeded(currentItem item: LiveRoomItem) async {
        guard hasMore, !isLoadingMore, phase == .loaded else { return }
        guard let index = rooms.firstIndex(of: item), index >= rooms.count - 6 else { return }
        await loadNextPage()
    }

    var canLoadMore: Bool { phase == .loaded && hasMore }

    func loadNextPage() async {
        guard canLoadMore, !isLoadingMore else { return }
        isLoadingMore = true
        let generation = loadGeneration
        let nextPage = page + 1
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.loadGeneration {
                    self.isLoadingMore = false
                    self.loadMoreTask = nil
                }
            }
            do {
                let result = try await self.fetch(self.category, nextPage)
                guard generation == self.loadGeneration, !Task.isCancelled else { return }
                self.page = nextPage
                self.rooms.append(contentsOf: result.items.deduplicatedByID(excluding: self.rooms))
                self.hasMore = result.hasMore
            } catch {
                // 瞬时错误或取消不锁死 hasMore，继续滚动时可自动重试
            }
        }
        loadMoreTask = task
        await task.value
    }
}

// MARK: - 搜索

@MainActor
@Observable
final class SearchStore {
    enum Scope: String, CaseIterable, Identifiable {
        case rooms = "直播间"
        case anchors = "主播"
        var id: String { rawValue }
    }

    var keyword = ""
    var scope: Scope = .rooms
    var rooms: [LiveRoomItem] = []
    var anchors: [LiveAnchorItem] = []
    var phase: LoadPhase = .idle
    var isLoadingMore = false

    private var page = 1
    private var hasMore = false
    private var activeKeyword = ""
    private var searchGeneration = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var loadMoreTask: Task<Void, Never>?

    func search() {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        searchGeneration += 1
        task?.cancel()
        task = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoadingMore = false
        page = 1
        hasMore = false
        guard !trimmed.isEmpty else {
            activeKeyword = ""
            rooms = []
            anchors = []
            phase = .idle
            return
        }
        if trimmed != activeKeyword {
            rooms = []
            anchors = []
        }
        activeKeyword = trimmed
        let generation = searchGeneration
        let currentScope = scope
        phase = .loading
        task = Task { [weak self] in
            guard let self else { return }
            do {
                switch currentScope {
                case .rooms:
                    let result = try await Sites.douyu.searchRooms(trimmed, page: 1)
                    guard !Task.isCancelled, generation == self.searchGeneration else { return }
                    self.rooms = result.items.deduplicatedByID()
                    self.hasMore = result.hasMore
                case .anchors:
                    let result = try await Sites.douyu.searchAnchors(trimmed, page: 1)
                    guard !Task.isCancelled, generation == self.searchGeneration else { return }
                    self.anchors = result.items.deduplicatedByID()
                    self.hasMore = result.hasMore
                }
                self.phase = .loaded
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, generation == self.searchGeneration else { return }
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func loadMoreIfNeeded(currentRoom item: LiveRoomItem) async {
        guard scope == .rooms, hasMore, !isLoadingMore, phase == .loaded, !activeKeyword.isEmpty else { return }
        guard let index = rooms.firstIndex(of: item), index >= rooms.count - 6 else { return }
        await loadNextPage()
    }

    func loadMoreIfNeeded(currentAnchor item: LiveAnchorItem) async {
        guard scope == .anchors, hasMore, !isLoadingMore, phase == .loaded, !activeKeyword.isEmpty else { return }
        guard let index = anchors.firstIndex(of: item), index >= anchors.count - 6 else { return }
        await loadNextPage()
    }

    var canLoadMore: Bool { phase == .loaded && hasMore && !activeKeyword.isEmpty }

    func loadNextPage() async {
        guard canLoadMore, !isLoadingMore else { return }
        let currentScope = scope
        isLoadingMore = true
        let generation = searchGeneration
        let nextPage = page + 1
        let query = activeKeyword
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.searchGeneration {
                    self.isLoadingMore = false
                    self.loadMoreTask = nil
                }
            }
            do {
                switch currentScope {
                case .rooms:
                    let result = try await Sites.douyu.searchRooms(query, page: nextPage)
                    guard generation == self.searchGeneration, !Task.isCancelled else { return }
                    self.page = nextPage
                    self.rooms.append(contentsOf: result.items.deduplicatedByID(excluding: self.rooms))
                    self.hasMore = result.hasMore
                case .anchors:
                    let result = try await Sites.douyu.searchAnchors(query, page: nextPage)
                    guard generation == self.searchGeneration, !Task.isCancelled else { return }
                    self.page = nextPage
                    self.anchors.append(contentsOf: result.items.deduplicatedByID(excluding: self.anchors))
                    self.hasMore = result.hasMore
                }
            } catch {
                // 瞬时错误或取消不锁死 hasMore
            }
        }
        loadMoreTask = task
        await task.value
    }
}

// MARK: - 直播间

/// Spaced admission, with no backlog or catch-up burst after an idle period.
struct DanmakuDeliveryLimiter {
    let messagesPerSecond: Int?
    private var nextAllowedAt: TimeInterval?

    init(messagesPerSecond: Int? = nil) { self.messagesPerSecond = messagesPerSecond }

    mutating func accept(at time: TimeInterval) -> Bool {
        guard let limit = messagesPerSecond else { return true }
        guard limit > 0, time >= (nextAllowedAt ?? time) else { return false }
        nextAllowedAt = time + 1 / Double(limit)
        return true
    }
}

@MainActor
@Observable
final class RoomStore {
    let roomID: String
    private let site: any LiveSite
    private var streamRequestGeneration = 0

    struct Selection {
        let qualityName: String?
        let lineID: String?
        let smartLineEnabled: Bool
    }

    var playbackSelection: Selection {
        Selection(qualityName: qualities.indices.contains(selectedQualityIndex) ? qualities[selectedQualityIndex].quality : nil,
                  lineID: playURL?.lineID(at: currentLineIndex), smartLineEnabled: smartLineEnabled)
    }

    func cancelPendingStreamRequest() { streamRequestGeneration += 1 }

    private func isCurrentRequest(_ generation: Int) -> Bool {
        generation == streamRequestGeneration && !Task.isCancelled
    }

    var detail: LiveRoomDetail?
    var phase: LoadPhase = .idle

    var qualities: [LivePlayQuality] = []
    var selectedQualityIndex = 0
    var qualityPreferenceOverride: QualityPreference?
    var remembersQuality = true
    var playURL: LivePlayURL?
    var currentLineIndex = 0
    var smartLineEnabled = true

    // 首次取流的宽限期只限制起播等待。迟到的 CDN 仍有资格参加下一轮评测。
    private var lineSelection: LiveLineSelection? {
        guard let playURL, lineCount == playURL.lineIDs.count,
              let current = playURL.lineID(at: currentLineIndex),
              !playURL.lineIDs.contains(""), Set(playURL.lineIDs).count == lineCount else { return nil }
        var ids = playURL.lineIDs
        if qualities.indices.contains(selectedQualityIndex),
           let payload = qualities[selectedQualityIndex].payload as? DouyuQualityPayload {
            for id in payload.cdns where !id.isEmpty && !ids.contains(id) { ids.append(id) }
        }
        return ids.count > 1 ? LiveLineSelection(ids: ids, current: current) : nil
    }

    var supportsSmartLines: Bool { lineSelection != nil }
    var smartLines: LiveLineSelection? { smartLineEnabled ? lineSelection : nil }

    var messages: [LiveMessage] = []
    var danmakuNotice: String?
    var isDanmakuVisible = true
    /// A per-room choice made in multi-watch survives metadata reloads.
    var danmakuVisibilityOverride: Bool?

    /// 重连过程中确认主播已下播时置位，供 UI 显示明确原因而不是笼统的连接失败。
    var offlineNotice: String?

    /// 最近一次播放地址变更是否来自自动重连。
    ///
    /// 播放地址变更有两个来源——用户切清晰度/线路，和自动重连取到新址——
    /// 二者语义相反：前者应重置重连预算，后者必须保留，否则
    /// 「取新址 → 失败 → 重置预算 → 再取新址」永远走不到放弃分支。
    /// 光看地址字符串分不出来源，所以在每个写入点显式标注。
    var lastStreamChangeWasReconnect = false

    private var danmaku: (any LiveDanmakuClient)?
    private var danmakuPump: Task<Void, Never>?
    /// 每建一个弹幕客户端加一；旧客户端的收尾不能清掉新客户端。
    private var danmakuSession = 0
    /// 弹幕连接自己的提示。它和取流错误共用 `danmakuNotice` 展示，
    /// 但弹幕恢复只撤回自己发的那条，不能把「取流失败…」一起清掉；
    /// 取流错误正在显示时，弹幕提示也不覆盖它。
    private var danmakuConnectionNotice: String?
    @ObservationIgnored private var transientNoticeTask: Task<Void, Never>?

    /// 展示短暂提示（如弱网自动降清晰度），数秒后自动淡出，避免常驻遮挡弹幕栏。
    func showTransientNotice(_ text: String, duration: Duration = .seconds(5)) {
        transientNoticeTask?.cancel()
        danmakuNotice = text
        transientNoticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, self.danmakuNotice == text else { return }
            self.danmakuNotice = self.danmakuConnectionNotice
            self.transientNoticeTask = nil
        }
    }

    /// 由 RoomView 注入：用于按设置过滤弹幕、选默认清晰度、写观看历史
    private var settings: AppSettings?
    private var library: LibraryStore?

    /// 弹幕列表上限，避免长时间观看内存无上界增长
    private let messageLimit = 300
    /// 先攒一小段再一次性改 `messages`。每条都刷新 SwiftUI 会把主线程打满。
    private var pendingMessages: [LiveMessage] = []
    private var flushTask: Task<Void, Never>?
    private var flushGeneration = 0
    private(set) var danmakuDeliveryEnabled = true
    private var danmakuLimiter = DanmakuDeliveryLimiter()
    var danmakuMessagesPerSecond: Int? { danmakuLimiter.messagesPerSecond }

    func setDanmakuDeliveryLimit(_ messagesPerSecond: Int?) {
        guard danmakuMessagesPerSecond != messagesPerSecond else { return }
        danmakuLimiter = DanmakuDeliveryLimiter(messagesPerSecond: messagesPerSecond)
        clearDeliveredDanmaku()
    }

    private func clearDeliveredDanmaku() {
        flushGeneration += 1
        flushTask?.cancel()
        flushTask = nil
        pendingMessages.removeAll()
        messages.removeAll()
    }

    /// A hidden multi-watch room keeps its socket but does not accumulate or
    /// publish message batches. Selection can resume immediately without a login.
    func setDanmakuDeliveryEnabled(_ enabled: Bool) {
        guard danmakuDeliveryEnabled != enabled else { return }
        danmakuDeliveryEnabled = enabled
        if !enabled {
            clearDeliveredDanmaku()
            danmakuLimiter = DanmakuDeliveryLimiter(messagesPerSecond: danmakuMessagesPerSecond)
        }
    }

    /// 防止 `.task` 重跑时并发进入 load()
    private var isLoading = false

    init(roomID: String, site: (any LiveSite)? = nil) {
        self.roomID = roomID
        self.site = site ?? Sites.douyu
    }

    var currentStreamURL: String? {
        guard let playURL, playURL.urls.indices.contains(currentLineIndex) else { return nil }
        return playURL.urls[currentLineIndex]
    }

    var lineCount: Int { playURL?.urls.count ?? 0 }

    func configure(settings: AppSettings, library: LibraryStore) {
        self.settings = settings
        self.library = library
        isDanmakuVisible = danmakuVisibilityOverride ?? settings.danmakuVisibleByDefault
    }

    func load(selection: Selection? = nil) async {
        guard !isLoading else { return }
        if let selection { smartLineEnabled = selection.smartLineEnabled }
        isLoading = true
        streamRequestGeneration += 1
        let generation = streamRequestGeneration
        defer { isLoading = false }
        do {
            if detail == nil {
                phase = .loading
                let loaded = try await site.roomDetail(roomID: roomID)
                guard isCurrentRequest(generation) else { return }
                detail = loaded
                phase = .loaded
                let authoritativeStatus = LiveRoomStatus(isLiving: loaded.isLiving, isRecord: loaded.isRecord)
                RoomStatusConfirmations.shared.record(roomID: loaded.roomID, status: authoritativeStatus)
                if roomID != loaded.roomID {
                    RoomStatusConfirmations.shared.record(roomID: roomID, status: authoritativeStatus)
                }
                if let settings, settings.historyEnabled, let library,
                   !library.recordHistory(detail: loaded, limit: settings.historyLimit) {
                    showTransientNotice("未能保存这次观看记录")
                }
                await startDanmaku(detail: loaded)
                guard isCurrentRequest(generation) else { return }
            } else if danmaku == nil, let detail {
                // 关闭后再次进入（例如从录像列表返回）或连接已结束：详情还在，弹幕要重新连上
                await startDanmaku(detail: detail)
                guard isCurrentRequest(generation) else { return }
            }
            guard let detail, detail.isLiving else { return }
            if qualities.isEmpty {
                let loadedQualities = try await site.playQualities(detail: detail)
                guard isCurrentRequest(generation) else { return }
                qualities = loadedQualities
                guard !qualities.isEmpty else { return }
                selectedQualityIndex = selection?.qualityName.flatMap { name in
                    qualities.firstIndex { $0.quality == name }
                } ?? preferredQualityIndex(for: qualities)
            }
            if playURL == nil {
                let fresh = try await site.playURL(detail: detail, quality: qualities[selectedQualityIndex])
                guard isCurrentRequest(generation) else { return }
                try requireUsable(fresh)
                lastStreamChangeWasReconnect = false
                playURL = fresh
                currentLineIndex = fresh.index(forLineID: selection?.lineID)
                offlineNotice = nil
            }
        } catch {
            guard isCurrentRequest(generation) else { return }
            if detail == nil { phase = .failed(error.localizedDescription) }
            else { danmakuNotice = "取流失败：\(error.localizedDescription)" }
        }
    }

    private func requireUsable(_ stream: LivePlayURL) throws {
        guard !stream.urls.isEmpty else { throw LiveCoreError("未取到可用线路") }
    }

    private func preferredQualityIndex(for qualities: [LivePlayQuality]) -> Int {
        if let preference = qualityPreferenceOverride {
            return preference.index(in: qualities.count, lastQualityName: nil, names: qualities.map(\.quality))
        }
        guard let settings, !qualities.isEmpty else { return 0 }
        let index = settings.qualityPreference.index(
            in: qualities.count,
            lastQualityName: settings.lastQualityName,
            names: qualities.map(\.quality)
        )
        return min(max(index, 0), qualities.count - 1)
    }

    /// 当前是否被设置为「不自动播放」
    var autoPlayEnabled: Bool { settings?.autoPlay ?? true }
    var backgroundAudioEnabled: Bool { settings?.backgroundAudio ?? true }
    var showResolutionBadge: Bool { settings?.showResolutionBadge ?? true }
    var danmakuRenderSettings: DanmakuSettings {
        settings?.danmakuSettings ?? DanmakuSettings()
    }

    /// Commit quality, URL, line and preference together only after a successful request.
    @discardableResult
    func selectQuality(_ index: Int, remember: Bool = true) async -> Bool {
        guard let detail, index != selectedQualityIndex, qualities.indices.contains(index) else { return false }
        streamRequestGeneration += 1
        let generation = streamRequestGeneration
        let quality = qualities[index]
        let previousLine = playbackSelection.lineID
        do {
            let fresh = try await site.playURL(detail: detail, quality: quality)
            guard isCurrentRequest(generation) else { return false }
            try requireUsable(fresh)
            selectedQualityIndex = index
            currentLineIndex = fresh.index(forLineID: previousLine)
            lastStreamChangeWasReconnect = false
            playURL = fresh
            if remember, remembersQuality { settings?.lastQualityName = quality.quality }
            clearStreamNotice()
            offlineNotice = nil
            return true
        } catch {
            guard isCurrentRequest(generation) else { return false }
            danmakuNotice = "切换清晰度失败：\(error.localizedDescription)"
            return false
        }
    }

    func switchToNextLine() {
        guard lineCount > 1 else { return }
        smartLineEnabled = false
        cancelPendingStreamRequest()
        lastStreamChangeWasReconnect = false
        currentLineIndex = (currentLineIndex + 1) % lineCount
    }

    /// Recovery rotates CDN; a user resuming playback retains the selected CDN.
    /// An offline result must be confirmed; failed/unknown status still permits fetching a stream.
    func refreshStreamURL(rotateLine: Bool = true) async -> String? {
        guard let detail, qualities.indices.contains(selectedQualityIndex) else { return nil }
        streamRequestGeneration += 1
        let generation = streamRequestGeneration
        let quality = qualities[selectedQualityIndex]
        let previousLine = playbackSelection.lineID
        offlineNotice = nil
        LiveDiagnostics.record("room.refreshStream", roomID: roomID, fields: ["line": String(currentLineIndex), "rotate": String(rotateLine)])
        do {
            let first = try await site.roomBrief(roomID: roomID)
            guard isCurrentRequest(generation) else { return nil }
            LiveDiagnostics.record("room.reconnectStatus", roomID: roomID, fields: ["living": String(first.isLiving), "loop": String(first.isRecord)])
            if !first.isLiving {
                try await Task.sleep(for: .milliseconds(300))
                let confirmed = try await site.roomBrief(roomID: roomID)
                guard isCurrentRequest(generation) else { return nil }
                if !confirmed.isLiving {
                    offlineNotice = confirmed.isRecord ? "当前为轮播内容" : "主播已下播"
                    RoomStatusConfirmations.shared.record(roomID: roomID, status: confirmed.status)
                    if detail.roomID != roomID {
                        RoomStatusConfirmations.shared.record(roomID: detail.roomID, status: confirmed.status)
                    }
                    LiveDiagnostics.record("room.offlineConfirmed", roomID: roomID)
                    return nil
                }
            }
        } catch {
            guard isCurrentRequest(generation) else { return nil }
            LiveDiagnostics.record("room.statusFailed", roomID: roomID, fields: ["error": error.localizedDescription])
        }
        do {
            let fresh = try await site.playURL(detail: detail, quality: quality)
            guard isCurrentRequest(generation) else { return nil }
            try requireUsable(fresh)
            let matchedLine = fresh.index(forLineID: previousLine)
            // If the old CDN disappeared, use the first healthy one, not an unrelated numeric index.
            let previousStillExists = previousLine.map { fresh.lineIDs.contains($0) } ?? false
            currentLineIndex = rotateLine && previousStillExists && fresh.urls.count > 1
                ? (matchedLine + 1) % fresh.urls.count : matchedLine
            lastStreamChangeWasReconnect = rotateLine
            playURL = fresh
            offlineNotice = nil
            clearStreamNotice()
            return currentStreamURL
        } catch {
            guard isCurrentRequest(generation) else { return nil }
            danmakuNotice = "取流失败：\(error.localizedDescription)"
            LiveDiagnostics.record("room.refreshFailed", roomID: roomID, fields: ["error": error.localizedDescription])
            return nil
        }
    }

    /// Prepare without touching the active URL, selected line, or the UI. The
    /// player commits this only after the replacement has media ready to consume.
    func prepareReplacementStream(_ request: LiveStreamRequest) async throws -> PreparedPlaybackStream {
        guard let detail, qualities.indices.contains(selectedQualityIndex) else {
            throw LiveCoreError("直播间尚未就绪")
        }
        let quality = qualities[selectedQualityIndex]
        let previousLine = playbackSelection.lineID
        let current = playURL
        let generation = streamRequestGeneration
        // 评测只签名一次。保留完整线路表，但只试本轮实际返回的备用地址。
        let target: String?
        switch request {
        case .renew: target = previousLine
        case .rotate(let preferred):
            target = preferred ?? Self.nextLine(in: current, previous: previousLine)
        case .probe(let ids):
            guard let current, let lines = smartLines, !ids.isEmpty,
                  ids.allSatisfy({ $0 != lines.current && lines.ids.contains($0) }) else { throw CancellationError() }
            let fresh = try await site.probeURLs(detail: detail, quality: quality, lineIDs: ids)
            guard isCurrentRequest(generation), smartLines == lines,
                  fresh.urls.count == fresh.lineIDs.count, !fresh.lineIDs.contains(""),
                  Set(fresh.lineIDs).count == fresh.urls.count else { throw CancellationError() }
            let resolved = ids.filter { fresh.lineIDs.contains($0) }
            guard !resolved.isEmpty else { throw CancellationError() }
            return PreparedPlaybackStream(stream: current.merging(fresh), lineIndex: currentLineIndex,
                                          qualityName: quality.quality, probeLineIDs: resolved)
        }
        do {
            let fresh = try await site.playURL(detail: detail, quality: quality, lineIDs: target.map { [$0] } ?? [])
            try Task.checkCancellation()
            try requireUsable(fresh)
            // 只有恰好拿回目标线路时才合并。站点退回全量解析（目标线路坏了、或不支持按线路取）
            // 时，结果就是完整线路表，按原逻辑处理，不保留已消失线路的过期地址。
            if let current, let target, fresh.lineIDs == [target] {
                let merged = current.merging(fresh)
                return PreparedPlaybackStream(stream: merged, lineIndex: merged.index(forLineID: target), qualityName: quality.quality)
            }
            let index: Int
            if let target, let exact = fresh.lineIDs.firstIndex(of: target), fresh.urls.indices.contains(exact) {
                index = exact
            } else if case .rotate = request, let previousLine, fresh.lineIDs.contains(previousLine) {
                index = (fresh.index(forLineID: previousLine) + 1) % fresh.urls.count
            } else {
                index = fresh.index(forLineID: previousLine)
            }
            return PreparedPlaybackStream(stream: fresh, lineIndex: index, qualityName: quality.quality)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if let reason = await confirmOfflineNotice() {
                offlineNotice = reason
                LiveDiagnostics.record("room.offlineConfirmed", roomID: roomID)
                throw LiveStreamOfflineError(reason: reason)
            }
            throw error
        }
    }

    private func confirmOfflineNotice() async -> String? {
        guard let first = try? await site.roomBrief(roomID: roomID), !Task.isCancelled else { return nil }
        guard !first.isLiving else { return nil }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled,
              let confirmed = try? await site.roomBrief(roomID: roomID), !Task.isCancelled,
              !confirmed.isLiving else { return nil }
        RoomStatusConfirmations.shared.record(roomID: roomID, status: confirmed.status)
        if let canonical = detail?.roomID, canonical != roomID {
            RoomStatusConfirmations.shared.record(roomID: canonical, status: confirmed.status)
        }
        return confirmed.isRecord ? "当前为轮播内容" : "主播已下播"
    }

    /// 智能选线关闭时沿用顺序轮转。没有线路身份时返回 nil（解析全部线路）。
    private static func nextLine(in current: LivePlayURL?, previous: String?) -> String? {
        guard let previous else { return nil }
        guard let current, current.lineIDs.count > 1,
              let index = current.lineIDs.firstIndex(of: previous) else { return previous }
        return current.lineIDs[(index + 1) % current.lineIDs.count]
    }

    /// 弱网自动降档的目标：清晰度列表从高到低排列，取下一档。
    var lowerQualityIndex: Int? {
        let next = selectedQualityIndex + 1
        return qualities.indices.contains(next) ? next : nil
    }

    func commitReplacementStream(_ prepared: PreparedPlaybackStream) {
        guard qualities.indices.contains(selectedQualityIndex),
              qualities[selectedQualityIndex].quality == prepared.qualityName else { return }
        lastStreamChangeWasReconnect = true
        playURL = prepared.stream
        currentLineIndex = prepared.lineIndex
        offlineNotice = nil
        LiveDiagnostics.record("room.backgroundStreamCommitted", roomID: roomID,
                               fields: ["line": String(currentLineIndex), "cdn": playURL?.lineID(at: currentLineIndex) ?? "unknown"])
    }

    // MARK: 弹幕

    private func startDanmaku(detail: LiveRoomDetail) async {
        guard !Task.isCancelled else { return }
        guard danmaku == nil else { return }
        do {
            let client = try site.makeDanmakuClient(payload: detail.danmakuPayload)
            danmakuSession += 1
            let session = danmakuSession
            danmaku = client
            let stream = client.events
            danmakuPump = Task { @MainActor [weak self] in
                defer {
                    if let self, !Task.isCancelled {
                        self.flushPendingMessages()
                        // 事件流自己结束（连接被关闭）：放掉这个客户端，下次 load() 会重新连接
                        if self.danmakuSession == session {
                            self.danmaku = nil
                            self.danmakuPump = nil
                            Task { await client.stop() }
                        }
                    }
                }
                for await event in stream {
                    guard let self else { return }
                    if Task.isCancelled { return }
                    switch event {
                    case .ready:
                        self.setDanmakuConnectionNotice(nil)
                    case .message(let message):
                        guard self.danmakuDeliveryEnabled else { continue }
                        // 屏蔽词在入口处过滤一次，飞幕和列表同时生效
                        self.enqueueDanmaku(message)
                    case .notice(let text):
                        self.setDanmakuConnectionNotice(text)
                    case .closed(let reason):
                        self.flushSoon()
                        self.setDanmakuConnectionNotice(reason)
                    }
                    // 连接已终结：结束循环，由 defer 放掉客户端，下次 load() / 播放时重建
                    if case .closed = event { break }
                }
            }
            await client.start()
        } catch {
            setDanmakuConnectionNotice("弹幕连接失败：\(error.localizedDescription)")
        }
    }

    private func setDanmakuConnectionNotice(_ text: String?) {
        let showingOwn = danmakuNotice == nil || danmakuNotice == danmakuConnectionNotice
        danmakuConnectionNotice = text
        if showingOwn { danmakuNotice = text }
    }

    /// 取流成功：撤下取流错误，若弹幕仍在重连则露出弹幕自己的提示。
    private func clearStreamNotice() {
        danmakuNotice = danmakuConnectionNotice
    }

    /// 约 80ms 合并一次。安静的房间几乎无感，热门房不会每条弹幕都刷新整页。
    private func enqueueDanmaku(_ message: LiveMessage) {
        if settings?.isBlocked(message.message) == true { return }
        guard danmakuLimiter.accept(at: ProcessInfo.processInfo.systemUptime) else { return }
        pendingMessages.append(message)
        guard flushTask == nil else { return }
        flushGeneration += 1
        let generation = flushGeneration
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self, !Task.isCancelled, generation == self.flushGeneration else { return }
            self.flushPendingMessages()
        }
    }

    /// 连接结束时把不足一个窗口的尾巴立刻刷出来。
    private func flushSoon() {
        flushGeneration += 1
        flushTask?.cancel()
        flushTask = nil
        flushPendingMessages()
    }

    private func flushPendingMessages() {
        flushTask = nil
        let batch = pendingMessages
        pendingMessages.removeAll(keepingCapacity: true)
        guard !batch.isEmpty else { return }
        messages.append(contentsOf: batch)
        if messages.count > messageLimit {
            messages.removeFirst(messages.count - messageLimit)
        }
    }

    func stop() async {
        cancelPendingStreamRequest()
        transientNoticeTask?.cancel()
        transientNoticeTask = nil
        flushGeneration += 1
        flushTask?.cancel()
        flushTask = nil
        pendingMessages.removeAll()
        danmakuSession += 1
        danmakuPump?.cancel()
        danmakuPump = nil
        // 先摘下再等待：stop 进行中再次 load() 会新建连接，而不是撞上正在关闭的旧客户端
        let client = danmaku
        danmaku = nil
        if danmakuNotice == danmakuConnectionNotice { danmakuNotice = nil }
        danmakuConnectionNotice = nil
        await client?.stop()
    }
}
