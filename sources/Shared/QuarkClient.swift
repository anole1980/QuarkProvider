import Foundation
import CryptoKit
import UniformTypeIdentifiers

struct QuarkConfig: Codable {
    let cookie: String
    var settings: ProviderSettings? = nil
}

enum QuarkError: LocalizedError {
    case badResponse(String)
    case notFound
    case sessionExpired
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .badResponse(let msg): return "badResponse: \(msg)"
        case .notFound: return "notFound"
        case .sessionExpired: return "sessionExpired"
        case .http(let code, let msg): return "http \(code): \(String(msg.prefix(200)))"
        }
    }

    /// sessionExpired 或 http 状态 401/412 → 会话失效（Cookie 过期）
    var isSessionError: Bool {
        switch self {
        case .sessionExpired: return true
        case .http(let code, _) where code == 401 || code == 412: return true
        default: return false
        }
    }

    /// notFound、http 404 或夸克业务 notFound 状态码 → 条目不存在
    var isNotFound: Bool {
        switch self {
        case .notFound: return true
        case .http(let code, let msg):
            if code == 404 || code == 41008 || code == 41012 { return true }
            if code >= 40000 && code < 42000 && (msg.contains("不存在") || msg.lowercased().contains("not found")) {
                return true
            }
            return false
        default: return false
        }
    }
}

struct QuarkEntry {
    let name: String
    let path: String
    let fid: String
    let isDirectory: Bool
    let size: Int64
    let mtime: Date
    let thumbnailURL: String?
}

/// 夸克服务端回收站顶层记录（/file/recycle/list 返回项）
struct QuarkRecycleItem {
    let recordID: String
    let fid: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    let mtime: Date
    let trashedAt: Date
    let pdirFid: String
}

final class QuarkClient {
    private let config: QuarkConfig
    private let session: URLSession
    private let mapLock = NSLock()
    /// 路径 → fid 映射（list 时逐条填充；不持久化，靠枚举重建）
    private var fidMap: [String: String] = [:]

    private static let apiBase = "https://drive.quark.cn"
    private static let apiBasePC = "https://drive-pc.quark.cn"
    private static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) " +
        "quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch"
    private static let ossUserAgent =
        "aliyun-sdk-js/6.6.1 Chrome 98.0.4758.80 on Windows 10 64-bit"

    init(config: QuarkConfig) {
        self.config = config
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = nil // Cookie 统一由请求头携带，避免系统 Cookie 干扰
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 60 * 30
        self.session = URLSession(configuration: cfg)
    }

    deinit {
        session.invalidateAndCancel()
    }

    // MARK: - 请求基础设施

    private func baseHeaders() -> [String: String] {
        [
            "User-Agent": Self.userAgent,
            "Cookie": config.cookie,
            "Origin": "https://pan.quark.cn",
            "Referer": "https://pan.quark.cn/",
        ]
    }

    /// 统一请求：校验 HTTP 状态与业务 status；返回 (data, metadata)，可能为 nil
    private func apiRequest(_ method: String, _ urlString: String,
                            body: [String: Any]? = nil,
                            extraHeaders: [String: String] = [:]) async throws -> (Any?, Any?) {
        guard let url = URL(string: urlString) else { throw QuarkError.badResponse("URL 无效") }
        var req = URLRequest(url: url)
        req.timeoutInterval = TimeInterval(config.settings?.requestTimeoutSec ?? ProviderSettings.defaults.requestTimeoutSec)
        req.httpMethod = method
        for (k, v) in baseHeaders() { req.setValue(v, forHTTPHeaderField: k) }
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw QuarkError.badResponse("非 HTTP 响应") }
        guard (200...299).contains(http.statusCode) else {
            throw QuarkError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            // 完成等接口可能返回空体/非 JSON（OSS 回调），调用方自行容忍
            return (nil, nil)
        }
        let status = (dict["status"] as? NSNumber)?.intValue ?? 200
        guard status == 200 else {
            if status == 401 || status == 412 { throw QuarkError.sessionExpired }
            throw QuarkError.http(status, (dict["message"] as? String) ?? "")
        }
        return (dict["data"], dict["metadata"])
    }

    /// 发 JSON POST 并断言 data 为字典返回
    private func postJSON(_ urlString: String, body: [String: Any]) async throws -> ([String: Any], [String: Any]) {
        let (data, meta) = try await apiRequest("POST", urlString, body: body)
        guard let d = data as? [String: Any] else { throw QuarkError.badResponse("响应缺少 data") }
        return (d, (meta as? [String: Any]) ?? [:])
    }

    // MARK: - 路径 ↔ fid 映射

    private func mapGet(_ path: String) -> String? {
        mapLock.lock(); defer { mapLock.unlock() }
        return fidMap[path]
    }

    private func mapPut(_ path: String, fid: String) {
        guard !path.isEmpty else { return }
        mapLock.lock(); fidMap[path] = fid; mapLock.unlock()
    }

    /// 清除路径及其子路径的 fid 缓存（目录被删除/改名后，旧 fid 枚举只会返回空列表）
    func invalidateFidCache(_ path: String) {
        mapRemovePrefix(normalize(path))
    }

    /// 删除键及其全部子前缀
    private func mapRemovePrefix(_ path: String) {
        mapLock.lock()
        fidMap.removeValue(forKey: path)
        let prefix = path + "/"
        fidMap = fidMap.filter { !$0.key.hasPrefix(prefix) }
        mapLock.unlock()
    }

    /// rename 成功后更新 map 键（同父目录前缀替换）
    private func mapRenameKeys(oldPath: String, newPath: String) {
        mapLock.lock()
        let oldPrefix = oldPath + "/"
        var updated: [String: String] = [:]
        for (k, v) in fidMap {
            if k == oldPath {
                updated[newPath] = v
            } else if k.hasPrefix(oldPrefix) {
                updated[newPath + k.dropFirst(oldPath.count)] = v
            } else {
                updated[k] = v
            }
        }
        fidMap = updated
        mapLock.unlock()
    }

    /// move 成功后更新前缀
    private func mapMoveKeys(of paths: [String], to dirPath: String) {
        mapLock.lock()
        for p in paths {
            let name = (p as NSString).lastPathComponent
            let newPath = dirPath.isEmpty ? name : dirPath + "/" + name
            let oldPrefix = p + "/"
            var updated: [String: String] = [:]
            for (k, v) in fidMap {
                if k == p {
                    updated[newPath] = v
                } else if k.hasPrefix(oldPrefix) {
                    updated[newPath + k.dropFirst(p.count)] = v
                } else {
                    updated[k] = v
                }
            }
            fidMap = updated
        }
        mapLock.unlock()
    }

    private func normalize(_ path: String) -> String {
        var p = path
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// 路径 → fid：""/nil → "0"；命中直接用；未命中从最近已知祖先逐段 list 重建
    func resolveFid(_ path: String?) async throws -> String {
        guard let path, !path.isEmpty else { return "0" }
        let clean = normalize(path)
        guard !clean.isEmpty else { return "0" }
        if let fid = mapGet(clean) { return fid }
        let segments = clean.split(separator: "/").map(String.init)
        // 找最近已知祖先
        var knownDepth = 0
        var currentFid = "0"
        for i in 0..<segments.count {
            let probe = segments.prefix(i + 1).joined(separator: "/")
            if let f = mapGet(probe) {
                knownDepth = i + 1
                currentFid = f
            } else {
                break
            }
        }
        for i in knownDepth..<segments.count {
            let parentPath = segments.prefix(i).joined(separator: "/")
            let entries = try await list(parentPath.isEmpty ? nil : parentPath)
            guard let hit = entries.first(where: { $0.name == segments[i] }) else {
                throw QuarkError.notFound
            }
            mapPut(hit.path, fid: hit.fid)
            currentFid = hit.fid
        }
        return currentFid
    }

    // MARK: - 目录枚举

    /// list(path)：path 为 nil 即根目录
    @discardableResult
    func list(_ path: String?) async throws -> [QuarkEntry] {
        let clean = path.flatMap { p -> String? in
            let c = normalize(p)
            return c.isEmpty ? nil : c
        }
        let fid = try await resolveFid(clean)
        let pageSize = 100
        var results: [QuarkEntry] = []
        var page = 1
        while true {
            // 手工拼 query：URLComponents 会把 _sort 里的 :/, 百分号编码，服务端行为有差异
            let urlStr = Self.apiBase
                + "/1/clouddrive/file/sort?pr=ucpro&fr=pc&pdir_fid=\(fid)&_page=\(page)&_size=\(pageSize)"
                + "&_fetch_total=1&_fetch_sub_dirs=0&_sort=file_type:asc,updated_at:desc,"
            let (data, meta) = try await apiRequest("GET", urlStr)
            // 实测响应 data 为字典 {"list":[...]}
            let dict = data as? [String: Any]
            guard let arr = (dict?["list"] ?? data) as? [[String: Any]] else {
                throw QuarkError.badResponse("枚举响应缺少列表")
            }
            let parentPath = clean ?? ""
            for item in arr {
                guard let name = item["file_name"] as? String,
                      let itemFid = item["fid"] as? String else { continue }
                let isDir = (item["dir"] as? Bool) ?? false
                let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                let ms = (item["updated_at"] as? NSNumber)?.doubleValue ?? 0
                let mtime = ms > 0 ? Date(timeIntervalSince1970: ms / 1000)
                                   : Date(timeIntervalSince1970: 0)
                let thumb = (item["big_thumbnail"] as? String) ?? (item["thumbnail"] as? String)
                let entryPath = parentPath.isEmpty ? name : parentPath + "/" + name
                results.append(QuarkEntry(name: name, path: entryPath, fid: itemFid,
                                          isDirectory: isDir, size: size, mtime: mtime,
                                          thumbnailURL: thumb))
                mapPut(entryPath, fid: itemFid)
            }
            var total = -1
            if let metaDict = meta as? [String: Any] {
                total = (metaDict["_total"] as? NSNumber)?.intValue
                    ?? (metaDict["total"] as? NSNumber)?.intValue ?? -1
            }
            if arr.isEmpty { break }
            if total >= 0 {
                if results.count >= total { break }
            } else if arr.count < pageSize {
                // total 缺失：只有不足一页才能确认到尾，否则继续翻页避免 100 条截断引发误删
                break
            }
            page += 1
            if page > 1000 { break } // 防御性上限
        }
        return results
    }

    // MARK: - 下载

    /// 全量下载（夸克直链不支持 Range，无断点续传）
    func download(to url: URL, remotePath: String, progress: Progress? = nil,
                  expectedSize: Int64? = nil) async throws {
        let fid = try await resolveFid(remotePath)
        let (data, _) = try await apiRequest("POST",
            Self.apiBase + "/1/clouddrive/file/download?pr=ucpro&fr=pc",
            body: ["fids": [fid]])
        guard let arr = data as? [[String: Any]], let first = arr.first,
              let dlURL = first["download_url"] as? String, !dlURL.isEmpty else {
            throw QuarkError.notFound
        }
        guard let target = URL(string: dlURL) else { throw QuarkError.badResponse("直链无效") }

        try? FileManager.default.createDirectory(atPath: url.deletingLastPathComponent().path,
                                                 withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)

        var req = URLRequest(url: target)
        req.httpMethod = "GET"
        for (k, v) in baseHeaders() { req.setValue(v, forHTTPHeaderField: k) }
        let (bytes, resp) = try await session.bytes(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw QuarkError.http((resp as? HTTPURLResponse)?.statusCode ?? -1, "")
        }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }

        var head = Data()
        var pending = Data()
        var count: Int64 = 0
        var headChecked = false
        let flushSize = 1 << 20
        let expectedTotal = expectedSize.map { max($0, 1) }
            ?? (http.expectedContentLength > 0 ? Int64(http.expectedContentLength) : 1)
        progress?.totalUnitCount = expectedTotal
        do {
            for try await byte in bytes {
                if headChecked {
                    pending.append(byte)
                } else {
                    head.append(byte)
                    pending.append(byte)
                    if head.count >= 512 {
                        headChecked = true
                        if let s = String(data: head.prefix(512), encoding: .utf8)?.lowercased(),
                           s.contains("errno") || s.contains("<html") {
                            throw QuarkError.badResponse("错误页")
                        }
                    }
                }
                count += 1
                if pending.count >= flushSize {
                    try fh.write(contentsOf: pending)
                    pending.removeAll(keepingCapacity: true)
                }
                if count % Int64(flushSize) == 0 {
                    progress?.completedUnitCount = min(count, expectedTotal)
                }
                if progress?.isCancelled == true || Task.isCancelled {
                    throw CancellationError()
                }
            }
            if !headChecked, let s = String(data: head, encoding: .utf8)?.lowercased(),
               s.contains("errno") || s.contains("<html") {
                throw QuarkError.badResponse("错误页")
            }
            if !pending.isEmpty { try fh.write(contentsOf: pending) }
        } catch {
            // 失败即删除半成品，避免残留垃圾文件
            try? fh.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        if let expected = expectedSize, count != expected {
            try? FileManager.default.removeItem(at: url)
            throw QuarkError.badResponse("大小不符 \(count) != \(expected)")
        }
        progress?.completedUnitCount = expectedTotal
    }

    // MARK: - 上传（分片 + 秒传，见 PROTOCOL.md 第 6 节）

    func upload(localURL: URL, destPath: String) async throws {
        let clean = normalize(destPath)
        guard !clean.isEmpty else { throw QuarkError.badResponse("目标路径无效") }
        let name = (clean as NSString).lastPathComponent
        let parentPath = (clean as NSString).deletingLastPathComponent
        let parentFid = try await resolveFid(parentPath.isEmpty ? nil : parentPath)

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let ext = (name as NSString).pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let (preData, preMeta) = try await postJSON(
            Self.apiBase + "/1/clouddrive/file/upload/pre?pr=ucpro&fr=pc",
            body: [
                "file_name": name,
                "size": size,
                "pdir_fid": parentFid,
                "format_type": mime,
                "ccp_hash_update": true,
                "l_created_at": nowMs,
                "l_updated_at": nowMs,
                "dir_name": "",
                "parallel_upload": false,
            ])
        guard let taskID = preData["task_id"] as? String,
              let uploadID = preData["upload_id"] as? String,
              let authInfo = preData["auth_info"] as? String,
              let uploadURL = preData["upload_url"] as? String,
              let objKey = preData["obj_key"] as? String,
              let bucket = preData["bucket"] as? String,
              let fid = preData["fid"] as? String else {
            let missing = ["task_id", "upload_id", "auth_info", "upload_url", "obj_key", "bucket", "fid"]
                .filter { preData[$0] == nil || preData[$0] is NSNull }
            throw QuarkError.badResponse("upload/pre 字段缺失 \(missing) 现有keys=\(preData.keys.sorted()) preMetaKeys=\(preMeta.keys.sorted())")
        }
        // callback 是 JSON 对象（{callback_url, callback_body}），commit 时需整体序列化后 base64
        guard let callbackObj = preData["callback"] as? [String: Any],
              let callbackData = try? JSONSerialization.data(withJSONObject: callbackObj) else {
            throw QuarkError.badResponse("upload/pre callback 非字典 type=\(String(describing: preData["callback"].map { type(of: $0) }))")
        }
        let partSize = (preMeta["part_size"] as? NSNumber)?.int64Value ?? Int64(max(4, config.settings?.uploadChunkMB ?? ProviderSettings.defaults.uploadChunkMB)) << 20

        // 本地流式计算 md5 + sha1 → 秒传判定
        let (md5Hex, sha1Hex) = try Self.computeHashes(localURL: localURL)
        let (hashData, _) = try await postJSON(
            Self.apiBase + "/1/clouddrive/file/update/hash?pr=ucpro&fr=pc",
            body: ["md5": md5Hex, "sha1": sha1Hex, "task_id": taskID])
        if (hashData["finish"] as? Bool) == true {
            mapPut(clean, fid: fid)
            _ = try await apiRequest("POST",
                Self.apiBase + "/1/clouddrive/file/upload/finish?pr=ucpro&fr=pc",
                body: ["obj_key": objKey, "task_id": taskID])
            return
        }

        // upload/pre 返回的 upload_url 自带 scheme（如 http://pds.quark.cn），拼虚拟主机域名只能取 host
        guard let uploadHost = Self.ossHost(from: uploadURL) else {
            throw QuarkError.badResponse("upload_url 无法解析 host: \(uploadURL)")
        }

        // 分片上传：每片先换 auth_key，再 PUT 到 OSS
        let totalParts = max(1, Int((size + partSize - 1) / partSize))
        var etags: [String] = []
        let fh = try FileHandle(forReadingFrom: localURL)
        defer { try? fh.close() }
        for partNumber in 1...totalParts {
            guard let chunk = try fh.read(upToCount: Int(partSize)), !chunk.isEmpty else { break }
            let utc = Self.gmtString(Date())
            let authMeta = "PUT\n\n\(mime)\n\(utc)\nx-oss-date:\(utc)\n"
                + "x-oss-user-agent:\(Self.ossUserAgent)\n"
                + "/\(bucket)/\(objKey)?partNumber=\(partNumber)&uploadId=\(uploadID)"
            let (authData, _) = try await postJSON(
                Self.apiBase + "/1/clouddrive/file/upload/auth?pr=ucpro&fr=pc",
                body: ["auth_info": authInfo, "auth_meta": authMeta, "task_id": taskID])
            guard let authKey = authData["auth_key"] as? String else {
                throw QuarkError.badResponse("upload/auth 缺少 auth_key keys=\(authData.keys.sorted())")
            }
            let putURL = "https://\(bucket).\(uploadHost)/\(objKey)?partNumber=\(partNumber)&uploadId=\(uploadID)"
            let etag = try await ossRequest(urlString: putURL, body: chunk, method: "PUT", headers: [
                "Authorization": authKey,
                "Content-Type": mime,
                "x-oss-date": utc,
                "x-oss-user-agent": Self.ossUserAgent,
                "Referer": "https://pan.quark.cn/",
                "Cookie": config.cookie,
                "User-Agent": Self.userAgent,
                "Origin": "https://pan.quark.cn",
            ])
            etags.append(etag)
        }

        // 完成：CompleteMultipartUpload XML + callback
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<CompleteMultipartUpload>\n"
        for (i, etag) in etags.enumerated() {
            xml += "<Part>\n<PartNumber>\(i + 1)</PartNumber>\n<ETag>\(etag)</ETag>\n</Part>\n"
        }
        xml += "</CompleteMultipartUpload>"
        let xmlData = Data(xml.utf8)
        let contentMD5 = Data(Insecure.MD5.hash(data: xmlData)).base64EncodedString()
        let callbackB64 = callbackData.base64EncodedString()
        let utc2 = Self.gmtString(Date())
        let commitAuthMeta = "POST\n\(contentMD5)\napplication/xml\n\(utc2)\n"
            + "x-oss-callback:\(callbackB64)\n"
            + "x-oss-date:\(utc2)\nx-oss-user-agent:\(Self.ossUserAgent)\n"
            + "/\(bucket)/\(objKey)?uploadId=\(uploadID)"
        let (commitAuth, _) = try await postJSON(
            Self.apiBase + "/1/clouddrive/file/upload/auth?pr=ucpro&fr=pc",
            body: ["auth_info": authInfo, "auth_meta": commitAuthMeta, "task_id": taskID])
        guard let commitKey = commitAuth["auth_key"] as? String else {
            throw QuarkError.badResponse("commit upload/auth 响应缺少 auth_key")
        }
        let commitURL = "https://\(bucket).\(uploadHost)/\(objKey)?uploadId=\(uploadID)"
        // commitAuthMeta 按 POST 签名，OSS CompleteMultipartUpload 也必须用 POST；失败不能吞，否则分片传完但文件未合并
        _ = try await ossRequest(urlString: commitURL, body: xmlData, method: "POST", headers: [
            "Authorization": commitKey,
            "Content-MD5": contentMD5,
            "x-oss-callback": callbackB64,
            "Content-Type": "application/xml",
            "x-oss-date": utc2,
            "x-oss-user-agent": Self.ossUserAgent,
            "Referer": "https://pan.quark.cn/",
            "Cookie": config.cookie,
            "User-Agent": Self.userAgent,
            "Origin": "https://pan.quark.cn",
        ])
        _ = try await apiRequest("POST",
            Self.apiBase + "/1/clouddrive/file/upload/finish?pr=ucpro&fr=pc",
            body: ["obj_key": objKey, "task_id": taskID])
        mapPut(clean, fid: fid)
    }

    private static func ossHost(from uploadURL: String) -> String? {
        if let host = URLComponents(string: uploadURL)?.host, !host.isEmpty {
            return host
        }
        var s = uploadURL
        for prefix in ["https://", "http://"] where s.hasPrefix(prefix) {
            s.removeFirst(prefix.count)
        }
        if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
        return s.contains(".") && !s.contains(":") ? s : nil
    }

    /// OSS 分片 PUT / 合并 POST，返回响应头 ETag（非 2xx 抛 QuarkError.http）
    private func ossRequest(urlString: String, body: Data, method: String,
                            headers: [String: String]) async throws -> String {
        guard let url = URL(string: urlString) else { throw QuarkError.badResponse("OSS URL 无效") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw QuarkError.http((resp as? HTTPURLResponse)?.statusCode ?? -1,
                                  String(data: data, encoding: .utf8) ?? "")
        }
        return http.value(forHTTPHeaderField: "ETag")
            ?? http.value(forHTTPHeaderField: "Etag") ?? ""
    }

    private static func computeHashes(localURL: URL) throws -> (String, String) {
        var md5 = Insecure.MD5()
        var sha1 = Insecure.SHA1()
        let fh = try FileHandle(forReadingFrom: localURL)
        defer { try? fh.close() }
        let chunkSize = 1 << 20
        while let chunk = try fh.read(upToCount: chunkSize), !chunk.isEmpty {
            md5.update(data: chunk)
            sha1.update(data: chunk)
        }
        func hex(_ bytes: [UInt8]) -> String {
            bytes.map { String(format: "%02x", $0) }.joined()
        }
        return (hex(Array(md5.finalize())), hex(Array(sha1.finalize())))
    }

    /// GMT 时间串（OSS 签名用，对齐 RFC1123 / http.TimeFormat）
    static func gmtString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "GMT")
        fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return fmt.string(from: date)
    }

    // MARK: - 写操作

    func mkdir(_ path: String) async throws {
        let clean = normalize(path)
        guard !clean.isEmpty else { throw QuarkError.badResponse("路径无效") }
        let name = (clean as NSString).lastPathComponent
        let parentPath = (clean as NSString).deletingLastPathComponent
        let parentFid = try await resolveFid(parentPath.isEmpty ? nil : parentPath)
        let (data, _) = try await postJSON(Self.apiBase + "/1/clouddrive/file?pr=ucpro&fr=pc",
                                           body: ["pdir_fid": parentFid, "file_name": name,
                                                  "dir_path": "", "dir_init_lock": false])
        guard let fid = data["fid"] as? String else {
            throw QuarkError.badResponse("mkdir 响应缺少 fid")
        }
        mapPut(clean, fid: fid)
    }

    func rename(_ path: String, to newName: String) async throws {
        let clean = normalize(path)
        let fid = try await resolveFid(clean)
        // rename 端点域名为 drive-pc.quark.cn（注意）
        _ = try await postJSON(Self.apiBasePC + "/1/clouddrive/file/rename?pr=ucpro&fr=pc&uc_param_str=",
                               body: ["fid": fid, "file_name": newName])
        let parentPath = (clean as NSString).deletingLastPathComponent
        let newPath = parentPath.isEmpty ? newName : parentPath + "/" + newName
        mapRenameKeys(oldPath: clean, newPath: newPath)
    }

    /// 移动（端点为推测，待实测）
    func move(_ paths: [String], to dirPath: String) async throws {
        var fids: [String] = []
        for p in paths { fids.append(try await resolveFid(p)) }
        let targetFid = try await resolveFid(dirPath)
        _ = try await postJSON(Self.apiBase + "/1/clouddrive/file/move?pr=ucpro&fr=pc",
                               body: ["action_type": 1, "filelist": fids,
                                      "to_pdir_fid": targetFid, "exclude_fids": []])
        mapMoveKeys(of: paths.map { normalize($0) }, to: normalize(dirPath))
    }

    /// 删除（action_type=2 进回收站；彻底删除端点未知，moveToTrashbin=false 时同样发 2，待实测）
    func remove(_ paths: [String], moveToTrashbin: Bool = true) async throws {
        var fids: [String] = []
        for p in paths { fids.append(try await resolveFid(p)) }
        _ = try await postJSON(Self.apiBase + "/1/clouddrive/file/delete?pr=ucpro&fr=pc",
                               body: ["action_type": 2, "exclude_fids": [], "filelist": fids])
        for p in paths { mapRemovePrefix(normalize(p)) }
        _ = moveToTrashbin
    }

    // MARK: - 服务端回收站

    /// 回收站列表（GET /file/recycle/list，按 record_id 唯一标识一次删除记录；file_type==0 为目录）
    func listRecycleBin() async throws -> [QuarkRecycleItem] {
        let pageSize = 50
        var results: [QuarkRecycleItem] = []
        var page = 1
        while true {
            let urlStr = Self.apiBase
                + "/1/clouddrive/file/recycle/list?pr=ucpro&fr=pc&uc_param_str="
                + "&_page=\(page)&_size=\(pageSize)&_fetch_total=1"
            let (data, _) = try await apiRequest("GET", urlStr)
            guard let dict = data as? [String: Any],
                  let arr = dict["list"] as? [[String: Any]] else {
                throw QuarkError.badResponse("回收站列表响应缺少 list")
            }
            for item in arr {
                guard let recordID = item["record_id"] as? String, !recordID.isEmpty,
                      let name = item["file_name"] as? String else { continue }
                let fileType = (item["file_type"] as? NSNumber)?.intValue ?? 1
                let isDir = fileType == 0
                let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                let updatedMs = (item["updated_at"] as? NSNumber)?.doubleValue ?? 0
                let recycleMs = (item["move_recycle_at"] as? NSNumber)?.doubleValue ?? 0
                let mtimeSec = (updatedMs > 0 ? updatedMs : recycleMs) / 1000
                let pdirFid = (item["pdir_fid"] as? String) ?? "0"
                results.append(QuarkRecycleItem(
                    recordID: recordID,
                    fid: (item["fid"] as? String) ?? "",
                    name: name,
                    isDirectory: isDir,
                    size: isDir ? 0 : size,
                    mtime: Date(timeIntervalSince1970: mtimeSec),
                    trashedAt: Date(timeIntervalSince1970: recycleMs / 1000),
                    pdirFid: pdirFid))
            }
            let total = (dict["total"] as? NSNumber)?.intValue ?? -1
            if arr.isEmpty { break }
            if total >= 0 {
                if results.count >= total { break }
            } else if arr.count < pageSize {
                break
            }
            page += 1
            if page > 200 { break }
        }
        return results
    }

    /// 从回收站恢复（恢复到夸克侧原父目录；若原目录不存在由服务端决定兜底位置）
    func recoverFromRecycle(recordIDs: [String]) async throws {
        guard !recordIDs.isEmpty else { return }
        let (data, _) = try await apiRequest(
            "POST",
            Self.apiBase + "/1/clouddrive/file/recycle/recover?pr=ucpro&fr=pc&uc_param_str=",
            body: ["select_mode": 2, "record_list": recordIDs])
        try await waitRecycleTaskIfNeeded(data, label: "回收站恢复")
    }

    /// 从回收站彻底删除（仅删回收站记录，不碰网盘正常目录）
    func removeFromRecycle(recordIDs: [String]) async throws {
        guard !recordIDs.isEmpty else { return }
        let (data, _) = try await apiRequest(
            "POST",
            Self.apiBase + "/1/clouddrive/file/recycle/remove?pr=ucpro&fr=pc&uc_param_str=",
            body: ["select_mode": 2, "record_list": recordIDs])
        try await waitRecycleTaskIfNeeded(data, label: "回收站删除")
    }

    private func waitRecycleTaskIfNeeded(_ data: Any?, label: String) async throws {
        guard let dict = data as? [String: Any] else { return }
        if (dict["finish"] as? Bool) == true { return }
        guard let taskID = dict["task_id"] as? String, !taskID.isEmpty else { return }
        for _ in 0..<60 {
            let urlStr = Self.apiBase
                + "/1/clouddrive/task?pr=ucpro&fr=pc&task_id=\(taskID)&retry_index=0"
            let (td, _) = try await apiRequest("GET", urlStr)
            if let t = td as? [String: Any] {
                let status = (t["status"] as? NSNumber)?.intValue ?? -1
                if status == 2 { return }
                if status == 3 {
                    throw QuarkError.badResponse("\(label)任务失败")
                }
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw QuarkError.badResponse("\(label)任务超时")
    }

    // MARK: - 缩略图

    /// 拉取条目缩略图（302 → 图床，需 Cookie；校验图片魔数）
    func thumbnailData(for entry: QuarkEntry) async throws -> Data {
        guard let thumb = entry.thumbnailURL, !thumb.isEmpty, let url = URL(string: thumb) else {
            throw QuarkError.notFound
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in baseHeaders() { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw QuarkError.http((resp as? HTTPURLResponse)?.statusCode ?? -1, "")
        }
        guard Self.isImageMagic(data) else { throw QuarkError.badResponse("非图片") }
        return data
    }

    static func isImageMagic(_ d: Data) -> Bool {
        guard d.count >= 12 else { return false }
        let b = [UInt8](d.prefix(12))
        if b[0] == 0x89 && b[1] == 0x50 { return true }                    // PNG
        if b[0] == 0xFF && b[1] == 0xD8 { return true }                    // JPEG
        if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return true }    // GIF
        if b[0] == 0x42 && b[1] == 0x4D { return true }                    // BMP
        if b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A { return true }    // TIFF (LE)
        if b[0] == 0x4D && b[1] == 0x4D && b[3] == 0x2A { return true }    // TIFF (BE)
        if b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return true } // WebP
        return false
    }

    /// 清空 fid 映射缓存
    private func clearMap() {
        mapLock.lock(); fidMap.removeAll(); mapLock.unlock()
    }

    /// 夸克无程序化重登：清缓存重载 config 即可，占位
    func refreshSession() async {
        clearMap()
    }
}
