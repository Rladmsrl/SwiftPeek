import Foundation

/// 斗鱼弹幕连接所需载荷
public struct DouyuDanmakuPayload: LiveSitePayload {
    public let roomID: String

    public init(roomID: String) {
        self.roomID = roomID
    }
}

/// 斗鱼弹幕客户端。
///
/// 协议流程：连接 `wss://danmuproxy.douyu.com:8506` →
/// 发送 `loginreq` + `joingroup` → 每 45 秒发 `mrkl` 心跳。
public actor DouyuDanmakuClient: LiveDanmakuClient {
    private static let endpoint = "wss://danmuproxy.douyu.com:8506"
    private static let backupEndpoint = "wss://danmuproxy.douyu.com:8502"
    private static let heartbeat = Duration.seconds(45)

    private let roomID: String
    private let socket: WebSocketClient
    private let continuation: AsyncStream<DanmakuEvent>.Continuation
    public nonisolated let events: AsyncStream<DanmakuEvent>

    private var pumpTask: Task<Void, Never>?
    /// 已发登录包、还没收到服务器的第一帧。收到之前不算就绪：
    /// 握手失败的每次重连都报就绪，会把界面上的断开提示反复清掉。
    private var awaitingFirstFrame = false

    public init(roomID: String) throws {
        self.roomID = roomID

        var cont: AsyncStream<DanmakuEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .bufferingNewest(512)) { cont = $0 }
        self.continuation = cont

        self.socket = try WebSocketClient(
            url: Self.endpoint,
            backupURL: Self.backupEndpoint,
            heartbeatInterval: Self.heartbeat,
            heartbeatProvider: { DouyuPacket.encode("type@=mrkl/") }
        )
    }

    public func start() async {
        guard pumpTask == nil else { return }
        let stream = socket.events
        pumpTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.handle(event)
            }
        }
        await socket.connect()
    }

    public func stop() async {
        pumpTask?.cancel()
        pumpTask = nil
        await socket.close()
        continuation.finish()
    }

    // MARK: - 内部

    private func handle(_ event: WebSocketEvent) async {
        switch event {
        case .opened:
            awaitingFirstFrame = true
            await joinRoom()
        case .binary(let data):
            if awaitingFirstFrame {
                awaitingFirstFrame = false
                continuation.yield(.ready)
            }
            decode(data)
        case .text(let text):
            // 斗鱼只走二进制帧，出现文本帧说明协议异常
            continuation.yield(.notice("收到非预期文本帧：\(text.prefix(64))"))
        case .reconnecting(let attempt):
            awaitingFirstFrame = false
            continuation.yield(.notice("与弹幕服务器断开，正在重连（第 \(attempt) 次）"))
        case .closed(let reason):
            continuation.yield(.closed(reason))
            continuation.finish()
        }
    }

    private func joinRoom() async {
        guard await socket.send(DouyuPacket.encode("type@=loginreq/roomid@=\(roomID)/")) else { return }
        _ = await socket.send(DouyuPacket.encode("type@=joingroup/rid@=\(roomID)/gid@=-9999/"))
    }

    private func decode(_ data: Data) {
        for raw in DouyuPacket.decode(data) {
            // 热门房大量非弹幕协议帧（礼物、进房、榜单等），先快筛再解析，减少无谓 STT 递归开销。
            guard raw.contains("type@=chatmsg") else { continue }
            // 单帧内含 "//" 分隔的对象数组或空字段时，按数组元素与扁平字段兼容提取，避免误丢弹幕。
            let fragments = raw.contains("//") ? raw.components(separatedBy: "//").filter { !$0.isEmpty } : [raw]
            for fragment in fragments {
                guard fragment.contains("type@=chatmsg") else { continue }
                let flat = DouyuSTT.flatFields(fragment)
                guard flat["type"] == "chatmsg", flat["dms"] != nil else { continue }
                let userName = flat["nn"] ?? ""
                let text = flat["txt"] ?? ""
                let colorCode = flat["col"].flatMap(Int.init) ?? 0
                let message = LiveMessage(
                    kind: .chat,
                    userName: userName,
                    message: text,
                    color: Self.color(for: colorCode)
                )
                continuation.yield(.message(message))
            }
        }
    }

    /// 斗鱼弹幕颜色编号 → RGB，取值与 Dart 版一致
    static func color(for code: Int) -> LiveMessageColor {
        switch code {
        case 1: return LiveMessageColor(255, 0, 0)
        case 2: return LiveMessageColor(30, 135, 240)
        case 3: return LiveMessageColor(122, 200, 75)
        case 4: return LiveMessageColor(255, 127, 0)
        case 5: return LiveMessageColor(155, 57, 244)
        case 6: return LiveMessageColor(255, 105, 180)
        default: return .white
        }
    }
}
