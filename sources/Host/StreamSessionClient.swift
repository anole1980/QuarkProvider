import Foundation
import FileProvider
import OSLog

// MARK: - 与飞牛扩展严格一致的 XPC 协议（selector 与参数类型必须一致）

@objc(RFStreamSessionProtocol)
protocol RFStreamSessionProtocol {
    @objc(startSessionWithExpectedSize:mtime:concurrency:reply:)
    func startSession(expectedSize: Int64, mtime: Double, concurrency: Int,
                      reply: @escaping (NSDictionary?, String?) -> Void)

    @objc(fetchRangeWithStart:length:reply:)
    func fetchRange(start: Int64, length: Int64,
                    reply: @escaping (NSData?, String?) -> Void)

    @objc(pauseSessionWithMode:reply:)
    func pauseSession(mode: String,
                      reply: @escaping (NSDictionary?, String?) -> Void)

    @objc(queryStatusWithReply:)
    func queryStatus(reply: @escaping (NSDictionary?, String?) -> Void)
}

// MARK: - 供 LoopbackStreamServer 会话路由调用的抽象

protocol LoopbackStreamSource: AnyObject {
    var streamSize: Int64 { get }
    var sourcePathExtension: String { get }
    var fileURL: URL { get }
    var isChannelRetired: Bool { get }
    func readChunk(start: Int64, length: Int64) throws -> Data
    func connectionOpened()
    func connectionClosed()
}

// MARK: - 单次 RPC 等待器（支持 XPC 异常断连时一次性唤醒所有挂起调用）

private final class StreamRPCWaiter {
    let lock = NSLock()
    let sem = DispatchSemaphore(value: 0)
    private var finished = false
    var data: Data?
    var dict: NSDictionary?
    var err: String?

    func complete(data: Data? = nil, dict: NSDictionary? = nil, err: String?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        self.data = data
        self.dict = dict
        self.err = err
        lock.unlock()
        sem.signal()
    }

    func wait(timeout: TimeInterval) -> Bool {
        if sem.wait(timeout: .now() + timeout) != .timedOut { return true }
        complete(err: "边下边存会话响应超时")
        return false
    }
}

// MARK: - 一个 XPC 连接对应扩展侧一个会话句柄绑定；多个 HTTP 连接/多个播放器可共享同一通道

private final class StreamSessionChannel {
    let key: String
    let fileURL: URL
    let size: Int64
    let mtime: Double
    let conn: NSXPCConnection
    let proxy: RFStreamSessionProtocol

    static let idleTimeout: TimeInterval = 10

    private let lock = NSLock()
    private var openConns = 0
    private var idleWork: DispatchWorkItem?
    private var retired = false
    var onIdleClose: ((StreamSessionChannel) -> Void)?
    private var pending: [ObjectIdentifier: StreamRPCWaiter] = [:]

    var isRetired: Bool {
        lock.lock(); defer { lock.unlock() }
        return retired
    }

    init(key: String, fileURL: URL, size: Int64, mtime: Double, conn: NSXPCConnection, proxy: RFStreamSessionProtocol) {
        self.key = key
        self.fileURL = fileURL
        self.size = size
        self.mtime = mtime
        self.conn = conn
        self.proxy = proxy
    }

    func connectionOpened() {
        lock.lock()
        openConns += 1
        idleWork?.cancel()
        idleWork = nil
        lock.unlock()
    }

    func connectionClosed() {
        lock.lock()
        openConns = max(0, openConns - 1)
        if openConns == 0 && !retired {
            idleWork?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.performIdleClose() }
            idleWork = w
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.idleTimeout, execute: w)
        }
        lock.unlock()
    }

    private func register(_ w: StreamRPCWaiter) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if retired { return false }
        pending[ObjectIdentifier(w)] = w
        return true
    }

    private func unregister(_ w: StreamRPCWaiter) {
        lock.lock()
        pending.removeValue(forKey: ObjectIdentifier(w))
        lock.unlock()
    }

    private func failAllPending(_ msg: String) {
        lock.lock()
        let list = Array(pending.values)
        pending.removeAll()
        lock.unlock()
        for w in list { w.complete(err: msg) }
    }

    func installConnectionHandlers(on conn: NSXPCConnection) {
        conn.invalidationHandler = { [weak self] in
            self?.failAllPending("边下边存 XPC 连接已断开")
        }
        conn.interruptionHandler = { [weak self] in
            self?.failAllPending("边下边存扩展连接中断")
        }
    }

    func fetchRange(start: Int64, length: Int64) throws -> Data {
        let w = StreamRPCWaiter()
        guard register(w) else { throw NSError(domain: "StreamSession", code: -1, userInfo: [NSLocalizedDescriptionKey: "播放会话已关闭"]) }
        proxy.fetchRange(start: start, length: length) { [weak self, weak w] data, errStr in
            guard let w else { return }
            defer { self?.unregister(w) }
            if let data {
                w.complete(data: data as Data, err: nil)
            } else {
                w.complete(err: errStr ?? "分片读取失败")
            }
        }
        guard w.wait(timeout: 120) else { throw wError(w) }
        if let data = w.data { return data }
        throw wError(w)
    }

    private func wError(_ w: StreamRPCWaiter) -> NSError {
        w.lock.lock(); defer { w.lock.unlock() }
        return NSError(domain: "StreamSession", code: -2,
                       userInfo: [NSLocalizedDescriptionKey: w.err ?? "分片读取失败"])
    }

    func retire() {
        lock.lock()
        if retired { lock.unlock(); return }
        retired = true
        idleWork?.cancel()
        idleWork = nil
        lock.unlock()
        failAllPending("播放会话已关闭")
        conn.invalidate()
    }

    private func performIdleClose() {
        lock.lock()
        if retired || openConns > 0 { lock.unlock(); return }
        retired = true
        idleWork = nil
        lock.unlock()

        let closeAction = GlobalSettingsStore.current.streamCloseAction
        StreamPlaybackCoordinator.logger.info("边下边存空闲 \(Int(Self.idleTimeout), privacy: .public)s 无连接，执行 closeAction=\(closeAction, privacy: .public)")

        let xpcConn = conn
        let p = proxy
        switch closeAction {
        case "continue":
            xpcConn.invalidate()
        case "discard":
            p.pauseSession(mode: "discard") { _, _ in xpcConn.invalidate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { xpcConn.invalidate() }
        default:
            p.pauseSession(mode: "pause") { _, _ in xpcConn.invalidate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { xpcConn.invalidate() }
        }
        onIdleClose?(self)
    }
}

// MARK: - 单个 HTTP 路由 token 对应的流数据源

private final class StreamSessionSource: LoopbackStreamSource {
    let channel: StreamSessionChannel
    private let size: Int64

    init(channel: StreamSessionChannel, resolvedSize: Int64) {
        self.channel = channel
        self.size = resolvedSize > 0 ? resolvedSize : channel.size
    }

    var streamSize: Int64 { size }
    var sourcePathExtension: String { channel.fileURL.pathExtension }
    var fileURL: URL { channel.fileURL }
    var isChannelRetired: Bool { channel.isRetired }

    func readChunk(start: Int64, length: Int64) throws -> Data {
        let data = try channel.fetchRange(start: start, length: length)
        if Int64(data.count) != length {
            throw NSError(domain: "StreamSession", code: -3, userInfo: [NSLocalizedDescriptionKey: "读取长度不足"])
        }
        return data
    }

    func connectionOpened() { channel.connectionOpened() }
    func connectionClosed() { channel.connectionClosed() }
}

// MARK: - 宿主会话协调器（按 itemID 复用下载通道；最后连接关闭满 10s 空闲关闭）

final class StreamPlaybackCoordinator {
    static let shared = StreamPlaybackCoordinator()

    private let serviceName = NSFileProviderServiceName(rawValue: "com.guobin.fileprovider.stream-session")
    static let logger = Logger(subsystem: "com.guobin.quarkpan", category: "open-in-place")
    private let lock = NSLock()
    private var channels: [String: StreamSessionChannel] = [:]

    private init() {}

    private func removeChannel(_ ch: StreamSessionChannel) {
        lock.lock()
        if channels[ch.key] === ch { channels.removeValue(forKey: ch.key) }
        lock.unlock()
    }

    private func channelKey(itemID: NSFileProviderItemIdentifier, domainID: NSFileProviderDomainIdentifier) -> String {
        "\(domainID.rawValue)|\(itemID.rawValue)"
    }

    // 异步建立/复用会话通道，回调统一在主线程返回；失败时由调用方回退纯分片流
    func makeSource(for fileURL: URL, completion: @escaping (LoopbackStreamSource?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var st = stat()
            let statOK = stat(fileURL.path, &st) == 0
            let size = statOK ? Int64(st.st_size) : 0
            let mtime = statOK ? (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0) : 0
            guard size > 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            self.resolveAndStart(fileURL: fileURL, expectedSize: size, mtime: mtime) { source in
                completion(source)
            }
        }
    }

    private func resolveAndStart(fileURL: URL, expectedSize: Int64, mtime: Double,
                                 completion: @escaping (LoopbackStreamSource?) -> Void) {
        NSFileProviderManager.getIdentifierForUserVisibleFile(at: fileURL) { [weak self] itemID, domainID, idErr in
            guard let self, let itemID, let domainID else {
                Self.logger.error("边下边存建链失败 getIdentifierForUserVisibleFile: \(String(describing: idErr), privacy: .public)")
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let key = self.channelKey(itemID: itemID, domainID: domainID)
            self.lock.lock()
            let existing = self.channels[key]
            self.lock.unlock()
            if let ch = existing, !ch.isRetired, ch.size == expectedSize {
                ch.connectionOpened()
                ch.connectionClosed()
                DispatchQueue.main.async {
                    completion(StreamSessionSource(channel: ch, resolvedSize: ch.size))
                }
                return
            }

            FileManager.default.getFileProviderServicesForItem(at: fileURL) { services, svcListErr in
                guard let svc = services?[self.serviceName] else {
                    Self.logger.info("文件不支持边下边存服务（回退纯分片）: \(String(describing: svcListErr), privacy: .public)")
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                svc.getFileProviderConnection { conn, connErr in
                    guard let conn else {
                        Self.logger.error("边下边存建链失败 getFileProviderConnection: \(String(describing: connErr), privacy: .public)")
                        DispatchQueue.main.async { completion(nil) }
                        return
                    }
                    conn.remoteObjectInterface = NSXPCInterface(with: RFStreamSessionProtocol.self)
                    // 先占位创建 handler 再 resume，保证断连回调能清理挂起 RPC
                    let tempProxy = conn.remoteObjectProxy as? RFStreamSessionProtocol
                    conn.resume()
                    guard let proxy = tempProxy else {
                        conn.invalidate()
                        DispatchQueue.main.async { completion(nil) }
                        return
                    }

                    // 临时通道包装用于启动阶段 RPC 管理（复用 Channel 内部逻辑，启动成功后再放入字典）
                    let ch = StreamSessionChannel(key: key, fileURL: fileURL, size: expectedSize, mtime: mtime, conn: conn, proxy: proxy)
                    ch.onIdleClose = { [weak self] ch in self?.removeChannel(ch) }
                    ch.installConnectionHandlers(on: conn)
                    ch.connectionOpened()

                    let sem = DispatchSemaphore(value: 0)
                    var startDict: NSDictionary?
                    var startErr: String?
                    proxy.startSession(expectedSize: expectedSize, mtime: mtime, concurrency: 4) { dict, errStr in
                        startDict = dict
                        startErr = errStr
                        sem.signal()
                    }
                    let ok = sem.wait(timeout: .now() + 30) != .timedOut
                    ch.connectionClosed()
                    if !ok || startDict == nil {
                        Self.logger.error("边下边存 startSession 失败 ok=\(ok, privacy: .public) err=\(startErr ?? "nil", privacy: .public)")
                        ch.retire()
                        DispatchQueue.main.async { completion(nil) }
                        return
                    }
                    _ = startErr
                    let resolvedSize = (startDict?["fileSize"] as? Int64) ?? expectedSize

                    self.lock.lock()
                    // 若并发双击已放入同尺寸新通道，复用刚建好的即可；否则放入本次通道
                    if let winner = self.channels[key], winner !== ch, !winner.isRetired, winner.size == resolvedSize {
                        self.lock.unlock()
                        ch.retire()
                        DispatchQueue.main.async {
                            completion(StreamSessionSource(channel: winner, resolvedSize: winner.size))
                        }
                        return
                    }
                    self.channels[key] = ch
                    self.lock.unlock()
                    DispatchQueue.main.async {
                        completion(StreamSessionSource(channel: ch, resolvedSize: resolvedSize))
                    }
                }
            }
        }
    }
}
