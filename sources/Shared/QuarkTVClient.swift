import Foundation
import CryptoKit
import CoreImage
import CoreGraphics
import ImageIO

// MARK: - TV 端状态（独立于 Web Cookie 的预览播放器通道，见 PROTOCOL.md 第 9 节）

struct QuarkTVState: Codable {
    var deviceID: String?
    var queryToken: String?
    var refreshToken: String?
    var accessToken: String?
}

enum QuarkTVError: Error {
    case badResponse(String)
    case http(Int, String)

    var localizedDescription: String {
        switch self {
        case .badResponse(let msg): return msg
        case .http(let code, let msg): return "HTTP \(code): \(msg.isEmpty ? "(无错误信息)" : msg)"
        }
    }
}

struct QuarkTVFile {
    let fid: String
    let filename: String
    let isDir: Bool
    let size: Int64
    /// TV 侧 category：1 = 视频，2 = 音频，3 = 图片
    let category: Int
    /// TV 列表内嵌缩略图 CDN 直链（自带 auth_key，约 3 小时有效，无需网页 Cookie）
    let thumbnailURL: String?
    let bigThumbnailURL: String?
}

// MARK: - TV 客户端（OpenList quark_uc_tv 驱动语义，PoC /tmp/qtv_poc 实测通过）

final class QuarkTVClient {
    private static let apiBase = "https://open-api-drive.quark.cn"
    private static let clientID = "d3194e61504e493eb6222857bccfed94"
    private static let signKey = "kw2dvtd7p4t3pjl2d9ed9yc8yej8kw2d"
    private static let appVer = "1.8.2.2"
    private static let channel = "GENERAL"
    /// extscreen 中转换取 token（http 明文，宿主 Info.plist 放行 ATS）
    private static let codeAPI = "http://api.extscreen.com/quarkdrive"

    // 设备伪装：Xiaomi M2004J7AC + TV UA
    private static let userAgent =
        "Mozilla/5.0 (Linux; U; Android 13; zh-cn; M2004J7AC Build/UKQ1.231108.001) " +
        "AppleWebKit/533.1 (KHTML, like Gecko) Mobile Safari/533.1"
    private static let deviceBrand = "Xiaomi"
    private static let platformTv = "tv"
    private static let deviceName = "M2004J7AC"
    private static let deviceModel = "M2004J7AC"
    private static let buildDevice = "M2004J7AC"
    private static let buildProduct = "M2004J7AC"
    private static let deviceGpu = "Adreno (TM) 550"
    private static let activityRect = "{}"

    /// PoC state.json（开发期一次性迁移源，正式版随迁移逻辑一起删除）
    private static let pocStatePath = "/tmp/qtv_poc/state.json"
    private struct PoCState: Codable {
        var device_id: String?
        var refresh_token: String?
    }

    /// TV 状态统一存放于 QL 预览扩展容器：QuickLook appex 是独立沙箱进程（有自己的容器，
    /// 沙箱内 NSHomeDirectory() 即其容器 Data 目录）；其他进程（宿主/服务，非沙箱）直接写
    /// QL 容器内固定路径（模式同 SharedConfig）
    private static let quickLookBundleID = "com.guobin.quarkpan.quicklook"
    private static let fileProviderBundleID = "com.guobin.quarkpan.fileprovider"

    /// tvstate.json 所在 Application Support 目录：
    /// QL / FP 沙箱扩展进程 → 各自容器的 Application Support；宿主进程（非沙箱）→ QL 扩展容器绝对路径
    private static var tvStateSupportDir: String {
        if Bundle.main.bundleIdentifier == quickLookBundleID
            || Bundle.main.bundleIdentifier == fileProviderBundleID {
            return NSHomeDirectory() + "/Library/Application Support/QuarkPanProvider"
        }
        return NSHomeDirectory() +
            "/Library/Containers/\(quickLookBundleID)/Data/Library/Application Support/QuarkPanProvider"
    }

    private static var defaultStatePath: String { tvStateSupportDir + "/tvstate.json" }

    private let explicitStatePath: String?
    private let extraSyncPaths: [String]
    private var statePath: String { explicitStatePath ?? Self.defaultStatePath }

    private let session: URLSession
    private let stateLock = NSLock()
    private var stateValue: QuarkTVState
    private var lastLoadedModDate: Date?
    private var lastModCheckAt: Date = .distantPast

    /// 当前 TV 状态（device/query/refresh/access token）；读取前节流检查磁盘更新
    var state: QuarkTVState {
        reloadFromDiskIfNeeded()
        stateLock.lock(); defer { stateLock.unlock() }
        return stateValue
    }

    /// 检查 tvstate 文件 mtime（最多每 2 秒一次），外部进程写入新 token 时无需重启进程即可加载。
    func reloadFromDiskIfNeeded() {
        stateLock.lock()
        defer { stateLock.unlock() }
        let now = Date()
        if now.timeIntervalSince(lastModCheckAt) < 2 { return }
        lastModCheckAt = now
        let path = statePath
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        guard mtime != lastLoadedModDate else { return }
        if let data = FileManager.default.contents(atPath: path),
           let loaded = try? JSONDecoder().decode(QuarkTVState.self, from: data) {
            stateValue = loaded
        }
        lastLoadedModDate = mtime
    }

    /// 一次性迁移：tvstate.json 旧位置在 FP 扩展容器，而 QL 扩展容器读不到它。
    private static func migrateLegacyTVStateIfNeeded() {
        guard Bundle.main.bundleIdentifier != quickLookBundleID,
              Bundle.main.bundleIdentifier != fileProviderBundleID else { return }
        let legacyPath = NSHomeDirectory() +
            "/Library/Containers/com.guobin.quarkpan.fileprovider/Data/Library/Application Support/QuarkPanProvider/tvstate.json"
        guard FileManager.default.fileExists(atPath: legacyPath),
              !FileManager.default.fileExists(atPath: defaultStatePath),
              let data = FileManager.default.contents(atPath: legacyPath) else { return }
        do {
            try FileManager.default.createDirectory(atPath: tvStateSupportDir, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: defaultStatePath), options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: defaultStatePath)
        } catch {
            // 迁移失败不影响既有登录态
        }
    }

    init(statePath: String? = nil, extraSyncPaths: [String] = []) {
        self.explicitStatePath = statePath
        self.extraSyncPaths = extraSyncPaths
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = nil
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: cfg)
        if statePath == nil { Self.migrateLegacyTVStateIfNeeded() }
        let p = statePath ?? Self.defaultStatePath
        self.stateValue = FileManager.default.contents(atPath: p)
            .flatMap { try? JSONDecoder().decode(QuarkTVState.self, from: $0) } ?? QuarkTVState()
        self.lastLoadedModDate = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date
    }

    deinit {
        session.invalidateAndCancel()
    }

    // MARK: - 状态持久化（0600）

    @discardableResult
    private func mutateState(_ block: (inout QuarkTVState) -> Void) -> QuarkTVState {
        stateLock.lock()
        block(&stateValue)
        let snapshot = stateValue
        stateLock.unlock()
        saveState(snapshot)
        return snapshot
    }

    private func saveState(_ s: QuarkTVState) {
        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(s)
            let targetURL = URL(fileURLWithPath: statePath)
            try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: targetURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)

            // 额外镜像目标（如 QL tvstate-<id>.json / 旧路径镜像）
            for extra in extraSyncPaths where extra != targetURL.path {
                let u = URL(fileURLWithPath: extra)
                try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? data.write(to: u, options: .atomic)) != nil {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path)
                }
            }

            // 旧默认实例（未指定 statePath）保持原行为：宿主写状态后同步一份到 FP 旧根 tvstate.json
            if explicitStatePath == nil,
               Bundle.main.bundleIdentifier != Self.quickLookBundleID,
               Bundle.main.bundleIdentifier != Self.fileProviderBundleID {
                let fpURL = URL(fileURLWithPath: NSHomeDirectory() +
                    "/Library/Containers/\(Self.fileProviderBundleID)/Data/Library/Application Support/QuarkPanProvider/tvstate.json")
                if fpURL.path != targetURL.path {
                    try FileManager.default.createDirectory(at: fpURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: fpURL, options: .atomic)
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fpURL.path)
                }
            }
            let mtime = (try? FileManager.default.attributesOfItem(atPath: targetURL.path))?[.modificationDate] as? Date
            stateLock.lock()
            lastLoadedModDate = mtime
            lastModCheckAt = Date()
            stateLock.unlock()
        } catch {
            // 持久化失败仅影响下次启动的登录态，不阻断当前流程
        }
    }

    // MARK: - 签名与请求（qtv_util.go generateReqSign / request 语义）

    /// 设备 ID：首次生成 md5(13 位毫秒时间戳) 并持久化
    private func currentDeviceID() -> String {
        if let id = state.deviceID, !id.isEmpty { return id }
        let id = Self.md5Hex(String(Int64(Date().timeIntervalSince1970 * 1000)))
        mutateState { $0.deviceID = id }
        return id
    }

    private func buildAPIRequest(_ method: String, _ pathname: String, extraQuery: [String: String]) -> URLRequest {
        let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let deviceID = currentDeviceID()
        // x-pan-token = sha256("METHOD&path&timestamp13&signKey")
        let xPanToken = Self.sha256Hex("\(method)&\(pathname)&\(timestamp)&\(Self.signKey)")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "req_id",        value: Self.md5Hex(deviceID + timestamp)),
            URLQueryItem(name: "access_token",  value: state.accessToken ?? ""),
            URLQueryItem(name: "app_ver",       value: Self.appVer),
            URLQueryItem(name: "device_id",     value: deviceID),
            URLQueryItem(name: "device_brand",  value: Self.deviceBrand),
            URLQueryItem(name: "platform",      value: Self.platformTv),
            URLQueryItem(name: "device_name",   value: Self.deviceName),
            URLQueryItem(name: "device_model",  value: Self.deviceModel),
            URLQueryItem(name: "build_device",  value: Self.buildDevice),
            URLQueryItem(name: "build_product", value: Self.buildProduct),
            URLQueryItem(name: "device_gpu",    value: Self.deviceGpu),
            URLQueryItem(name: "activity_rect", value: Self.activityRect),
            URLQueryItem(name: "channel",       value: Self.channel),
        ]
        for (k, v) in extraQuery { items.append(URLQueryItem(name: k, value: v)) }
        var comps = URLComponents(string: Self.apiBase + pathname)!
        comps.queryItems = items
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.timeoutInterval = 30
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(timestamp, forHTTPHeaderField: "x-pan-tm")
        req.setValue(xPanToken, forHTTPHeaderField: "x-pan-token")
        req.setValue(Self.clientID, forHTTPHeaderField: "x-pan-client-id")
        return req
    }

    /// TV API 统一请求：errno==0 且 status<400 视为成功，返回根对象与 data 子对象
    /// （qr_data/query_token/code 等字段在 data 或根层级，调用方自行兼容）
    private func tvRequest(_ req: URLRequest) async throws -> (root: [String: Any], data: [String: Any]) {
        let (data, _) = try await session.data(for: req)
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let snippet = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw QuarkTVError.badResponse("响应非 JSON: \(snippet)")
        }
        let errno = Self.int(root, "errno")
        let status = Self.int(root, "status")
        guard errno == 0, status < 400 else {
            throw QuarkTVError.badResponse("errno=\(errno) status=\(status) \(Self.string(root, "error_info"))")
        }
        return (root, root["data"] as? [String: Any] ?? [:])
    }

    // MARK: - 登录

    /// 获取扫码登录二维码（GET /oauth/authorize）；
    /// qr_data 为 base64 图片（data:image 前缀或纯 base64 长串）时直接解码，否则按内容字符串本地生成二维码 PNG
    func loginQR() async throws -> (qrImage: Data, queryToken: String) {
        let req = buildAPIRequest("GET", "/oauth/authorize", extraQuery: [
            "auth_type": "code",
            "client_id": Self.clientID,
            "scope": "netdisk",
            "qrcode": "1",
            "qr_width": "460",
            "qr_height": "460",
        ])
        let (root, dd) = try await tvRequest(req)
        var qrData = Self.string(dd, "qr_data")
        if qrData.isEmpty { qrData = Self.string(root, "qr_data") }
        var queryToken = Self.string(dd, "query_token")
        if queryToken.isEmpty { queryToken = Self.string(root, "query_token") }
        guard !qrData.isEmpty, !queryToken.isEmpty else {
            throw QuarkTVError.badResponse("authorize 响应缺少 qr_data/query_token")
        }
        mutateState { $0.queryToken = queryToken }
        guard let image = Self.qrImageData(from: qrData) else {
            throw QuarkTVError.badResponse("二维码生成失败")
        }
        return (image, queryToken)
    }

    /// 轮询扫码结果（2s × 最多 120 次，网络/业务错误继续等），
    /// 拿到 code 后内部经 extscreen /token 换 access_token/refresh_token 并持久化，返回 code
    @discardableResult
    func pollCode(queryToken: String) async throws -> String {
        for _ in 1...120 {
            var code = ""
            let req = buildAPIRequest("GET", "/oauth/code", extraQuery: [
                "client_id": Self.clientID,
                "scope": "netdisk",
                "query_token": queryToken,
            ])
            if let (data, _) = try? await session.data(for: req),
               let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let dd = root["data"] as? [String: Any]
                code = Self.string(dd, "code")
                if code.isEmpty { code = Self.string(root, "code") }
            }
            if !code.isEmpty {
                try await tokenExchange(code: code, refreshToken: nil)
                return code
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        throw QuarkTVError.badResponse("轮询 120 次（约 4 分钟）内未获取到扫码确认")
    }

    /// refresh_token 换新 access_token
    func refresh() async throws {
        let rt = state.refreshToken
        guard let rt, !rt.isEmpty else {
            throw QuarkTVError.badResponse("无 refresh_token，请先扫码登录")
        }
        try await tokenExchange(code: nil, refreshToken: rt)
    }

    /// extscreen /token 换取（code 登录或 refresh_token 刷新；该域名无需 x-pan-* 签名头）
    private func tokenExchange(code: String?, refreshToken: String?) async throws {
        let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let deviceID = currentDeviceID()
        var body: [String: String] = [
            "req_id":        Self.md5Hex(deviceID + timestamp),
            "app_ver":       Self.appVer,
            "device_id":     deviceID,
            "device_brand":  Self.deviceBrand,
            "platform":      Self.platformTv,
            "device_name":   Self.deviceName,
            "device_model":  Self.deviceModel,
            "build_device":  Self.buildDevice,
            "build_product": Self.buildProduct,
            "device_gpu":    Self.deviceGpu,
            "activity_rect": Self.activityRect,
            "channel":       Self.channel,
        ]
        if let code { body["code"] = code }
        if let refreshToken { body["refresh_token"] = refreshToken }
        var req = URLRequest(url: URL(string: Self.codeAPI + "/token")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw QuarkTVError.badResponse("token 请求无响应")
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let snippet = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw QuarkTVError.badResponse("token 响应非 JSON: \(snippet)")
        }
        guard Self.int(root, "code") == 200 else {
            throw QuarkTVError.http(http.statusCode, Self.string(root, "message"))
        }
        let dd = root["data"] as? [String: Any] ?? [:]
        let at = Self.string(dd, "access_token")
        let rt = Self.string(dd, "refresh_token")
        guard !at.isEmpty else { throw QuarkTVError.badResponse("token 响应缺少 access_token") }
        mutateState {
            $0.accessToken = at
            if !rt.isEmpty { $0.refreshToken = rt }
        }
    }

    /// list 根目录探活，验证当前 access_token 是否有效
    func verify() async -> Bool {
        guard !(state.accessToken ?? "").isEmpty else { return false }
        return (try? await list(fid: "0")) != nil
    }

    /// 开发期一次性迁移：本地无 refresh_token 且 PoC state.json 存在时，
    /// 导入其 refresh_token（device_id 缺失时一并导入，保证可刷新）并尝试 refresh（正式版删除该逻辑）
    func importPoCTokenIfNeeded() async -> Bool {
        if let rt = state.refreshToken, !rt.isEmpty { return false }
        guard let data = FileManager.default.contents(atPath: Self.pocStatePath),
              let poc = try? JSONDecoder().decode(PoCState.self, from: data),
              let rt = poc.refresh_token, !rt.isEmpty else { return false }
        mutateState {
            $0.refreshToken = rt
            if ($0.deviceID ?? "").isEmpty { $0.deviceID = poc.device_id }
        }
        try? await refresh()
        return !(state.accessToken ?? "").isEmpty
    }

    // MARK: - 文件

    /// 目录列表（method=list&parent_fid=…&order_by=3&desc=1&page_size=100&page_index=N 循环分页）
    func list(fid: String) async throws -> [QuarkTVFile] {
        let pageSize = 100
        var pageIndex = 0
        var results: [QuarkTVFile] = []
        while true {
            let req = buildAPIRequest("GET", "/file", extraQuery: [
                "method":     "list",
                "parent_fid": fid,
                "order_by":   "3",
                "desc":       "1",
                "category":   "",
                "source":     "",
                "ex_source":  "",
                "list_all":   "0",
                "page_size":  String(pageSize),
                "page_index": String(pageIndex),
            ])
            let (_, dd) = try await tvRequest(req)
            let total = Self.int(dd, "total_count")
            let files = dd["files"] as? [[String: Any]] ?? []
            for f in files {
                let name = Self.string(f, "filename")
                let itemFid = Self.string(f, "fid")
                guard !name.isEmpty, !itemFid.isEmpty else { continue }
                let thumb = Self.string(f, "thumbnail_url")
                let bigThumb = Self.string(f, "big_thumbnail_url")
                results.append(QuarkTVFile(fid: itemFid, filename: name,
                                           isDir: Self.int(f, "isdir") == 1,
                                           size: Self.int64(f, "size"),
                                           category: Self.int(f, "category"),
                                           thumbnailURL: thumb.isEmpty ? nil : thumb,
                                           bigThumbnailURL: bigThumb.isEmpty ? nil : bigThumb))
            }
            if pageIndex * pageSize >= total { break }
            pageIndex += 1
            if pageIndex > 500 { break } // 防御性上限（PoC 同款）
        }
        return results
    }

    /// 转码流式播放档位（method=streaming），按响应顺序返回；size 为该档转码后字节数，format 含 m3u8 标记为 HLS
    func streamingURL(fid: String) async throws -> [(resolution: String, url: String, size: Int64, isHLS: Bool)] {
        let req = buildAPIRequest("GET", "/file", extraQuery: [
            "method":    "streaming",
            "group_by":  "source",
            "fid":       fid,
            "resolution": "low,normal,high,super,2k,4k",
            "support":   "dolby_vision",
        ])
        let (_, dd) = try await tvRequest(req)
        let videoInfos = dd["video_info"] as? [[String: Any]] ?? []
        guard !videoInfos.isEmpty else {
            throw QuarkTVError.badResponse("响应无 video_info（可能非视频或转码未完成）")
        }
        return videoInfos.compactMap { v -> (resolution: String, url: String, size: Int64, isHLS: Bool)? in
            let urlStr = Self.string(v, "url")
            guard !urlStr.isEmpty else { return nil }
            return (resolution: Self.string(v, "resolution"),
                    url: urlStr,
                    size: Self.int64(v, "size"),
                    isHLS: Self.string(v, "format").contains("m3u8"))
        }
    }

    /// 原文件下载直链与字节大小（method=download，非转码）。URL 自带签名，CDN 请求只需 TV UA、无需 Cookie
    static var downloadUserAgent: String { userAgent }

    func downloadOriginalURL(fid: String) async throws -> (url: String, size: Int64) {
        let req = buildAPIRequest("GET", "/file", extraQuery: [
            "method":     "download",
            "group_by":   "source",
            "fid":        fid,
            "resolution": "low,normal,high,super,2k,4k",
            "support":    "dolby_vision",
        ])
        let (_, dd) = try await tvRequest(req)
        let url = Self.string(dd, "download_url")
        let size = Self.int64(dd, "size")
        guard !url.isEmpty else {
            throw QuarkTVError.badResponse("method=download 响应缺少 download_url")
        }
        return (url, size)
    }

    // MARK: - 小工具

    private static func string(_ dict: [String: Any]?, _ key: String) -> String {
        if let s = dict?[key] as? String { return s }
        if let n = dict?[key] as? NSNumber { return n.stringValue }
        return ""
    }

    private static func int(_ dict: [String: Any], _ key: String) -> Int {
        (dict[key] as? NSNumber)?.intValue ?? 0
    }

    private static func int64(_ dict: [String: Any], _ key: String) -> Int64 {
        (dict[key] as? NSNumber)?.int64Value ?? 0
    }

    private static func md5Hex(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func qrImageData(from qrData: String) -> Data? {
        var payload = qrData.trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.lowercased().hasPrefix("data:image") {
            if let comma = payload.firstIndex(of: ",") {
                payload = String(payload[payload.index(after: comma)...])
            }
        }
        let b64 = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
        if payload.count > 100, payload.unicodeScalars.allSatisfy({ b64.contains($0) }) {
            if let bytes = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) {
                let isJPEG = bytes.count > 2 && bytes[bytes.startIndex] == 0xFF
                    && bytes[bytes.startIndex + 1] == 0xD8
                let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
                if isJPEG || Array(bytes.prefix(8)) == pngMagic { return bytes }
            }
        }
        return generateQRPNG(for: payload)
    }

    /// CoreImage CIQRCodeGenerator 生成二维码 PNG（10x 放大）
    private static func generateQRPNG(for content: String) -> Data? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(content.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage else { return nil }
        let scaled = image.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
