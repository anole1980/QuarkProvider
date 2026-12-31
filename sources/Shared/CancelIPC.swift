import Foundation

/// 宿主 App 与 FileProvider 扩展之间的下载取消 / 手动刷新 IPC（按账号目录隔离）。
/// - 每个账号目录为 accounts/<accountID>/DownloadControl（FP 扩展容器内）
/// - 扩展只监听自己账号目录下的 cancel-requests.jsonl / refresh-requests.jsonl
/// - 宿主往目标账号的目录写入指令，避免跨账号误取消/误刷新
struct CancelIPC {
    let dir: URL

    init(dir: URL) {
        self.dir = dir
    }

    init(accountID: String) {
        self.init(dir: URL(fileURLWithPath: SharedConfig.accountDir(accountID) + "/DownloadControl", isDirectory: true))
    }

    static var defaultDir: URL {
        URL(fileURLWithPath: SharedConfig.appSupportDir + "/DownloadControl", isDirectory: true)
    }

    /// 仅迁移/旧工具兼容使用；正常业务一律走 CancelIPC(accountID:)
    static var legacy: CancelIPC { CancelIPC(dir: defaultDir) }

    struct InflightEntry: Codable {
        /// 远端路径，如 "电影/x.mp4"（夸克单卷挂载直接映射网盘根，无跨卷消歧，display == remote）
        let display: String
        /// 远端路径，与 display 相同
        let remote: String
    }

    struct CancelRequest: Codable {
        let display: String
    }

    var inflightURL: URL { dir.appendingPathComponent("inflight.json") }
    var requestsURL: URL { dir.appendingPathComponent("cancel-requests.jsonl") }

    /// 兼容旧调用的路径工具：去掉 ~/Library/CloudStorage/<挂载>/ 前缀
    static func displayPath(of url: URL) -> String? {
        let root = NSHomeDirectory() + "/Library/CloudStorage/"
        guard url.path.hasPrefix(root) else { return nil }
        let tail = String(url.path.dropFirst(root.count))
        guard let slash = tail.firstIndex(of: "/") else { return nil }
        return String(tail[tail.index(after: slash)...])
    }

    func writeInflight(_ entries: [InflightEntry]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: inflightURL, options: .atomic)
    }

    func readInflight() -> [InflightEntry] {
        guard let data = FileManager.default.contents(atPath: inflightURL.path),
              let entries = try? JSONDecoder().decode([InflightEntry].self, from: data) else { return [] }
        return entries
    }

    func appendCancelRequests(_ displays: [String]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: requestsURL.path) {
            fm.createFile(atPath: requestsURL.path, contents: nil)
        }
        let lines = displays.map { display -> String in
            let req = CancelRequest(display: display)
            guard let d = try? JSONEncoder().encode(req) else { return "" }
            return String(data: d, encoding: .utf8) ?? ""
        }.filter { !$0.isEmpty }
        guard !lines.isEmpty, let fh = try? FileHandle(forWritingTo: requestsURL) else { return }
        defer { try? fh.close() }
        fh.seekToEndOfFile()
        fh.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// 读取 requestsURL 中从 offset 起的新增完整行；返回 (解析出的指令, 新 offset)。
    func readCancelRequests(offset: Int) -> ([String], Int) {
        let fm = FileManager.default
        let path = requestsURL.path
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue else { return ([], offset) }
        var from = offset
        if size < from { from = 0 } // 文件被重建，从头读
        guard size > from else { return ([], from) }
        guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return ([], from) }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(from))
        let chunk = String(data: fh.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard let lastNL = chunk.lastIndex(of: "\n") else { return ([], from) }
        let complete = String(chunk[..<lastNL])
        let newOffset = from + complete.utf8.count + 1
        let displays = complete.split(separator: "\n").compactMap { line -> String? in
            guard let d = line.data(using: .utf8),
                  let req = try? JSONDecoder().decode(CancelRequest.self, from: d) else { return nil }
            return req.display
        }
        return (displays, newOffset)
    }

    struct RefreshRequest: Codable {
        let id: String
        let target: String?
        let ts: TimeInterval

        init(id: String, target: String?, ts: TimeInterval = Date().timeIntervalSince1970) {
            self.id = id
            self.target = target
            self.ts = ts
        }

        private enum CodingKeys: String, CodingKey { case id, target, ts }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            target = try c.decodeIfPresent(String.self, forKey: .target)
            ts = try c.decodeIfPresent(TimeInterval.self, forKey: .ts) ?? 0
        }
    }

    struct RefreshResponse: Codable {
        let id: String
        let ok: Bool
        let summary: String
    }

    var refreshRequestsURL: URL { dir.appendingPathComponent("refresh-requests.jsonl") }
    var refreshResponseDir: URL { dir.appendingPathComponent("refresh-responses", isDirectory: true) }
    func refreshResponseURL(_ id: String) -> URL {
        refreshResponseDir.appendingPathComponent("\(id).json")
    }

    func appendRefreshRequest(_ req: RefreshRequest) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: refreshRequestsURL.path) {
            fm.createFile(atPath: refreshRequestsURL.path, contents: nil)
        }
        guard let d = try? JSONEncoder().encode(req),
              let str = String(data: d, encoding: .utf8),
              let fh = try? FileHandle(forWritingTo: refreshRequestsURL) else { return }
        defer { try? fh.close() }
        fh.seekToEndOfFile()
        fh.write(Data((str + "\n").utf8))
    }

    func readRefreshRequests(offset: Int) -> ([RefreshRequest], Int) {
        let fm = FileManager.default
        let path = refreshRequestsURL.path
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue else { return ([], offset) }
        var from = offset
        if size < from { from = 0 }
        guard size > from else { return ([], from) }
        guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return ([], from) }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(from))
        let chunk = String(data: fh.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard let lastNL = chunk.lastIndex(of: "\n") else { return ([], from) }
        let complete = String(chunk[..<lastNL])
        let newOffset = from + complete.utf8.count + 1
        let reqs = complete.split(separator: "\n").compactMap { line -> RefreshRequest? in
            guard let d = line.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(RefreshRequest.self, from: d)
        }
        return (reqs, newOffset)
    }

    func writeRefreshResponse(_ resp: RefreshResponse) {
        let fm = FileManager.default
        try? fm.createDirectory(at: refreshResponseDir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(resp) else { return }
        try? data.write(to: refreshResponseURL(resp.id), options: .atomic)
    }

    func enqueueRefreshRequest(target: String?) -> String {
        let id = UUID().uuidString
        try? FileManager.default.removeItem(at: refreshResponseURL(id))
        appendRefreshRequest(RefreshRequest(id: id, target: target))
        return id
    }

    func waitRefreshResponse(id: String, timeout: TimeInterval) -> RefreshResponse? {
        let url = refreshResponseURL(id)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: url),
               let resp = try? JSONDecoder().decode(RefreshResponse.self, from: data),
               resp.id == id {
                try? FileManager.default.removeItem(at: url)
                return resp
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        try? FileManager.default.removeItem(at: url)
        return nil
    }

    func requestRefresh(target: String?, timeout: TimeInterval = 30) -> RefreshResponse? {
        let id = enqueueRefreshRequest(target: target)
        return waitRefreshResponse(id: id, timeout: timeout)
    }
}
