import Foundation
import FileProvider
import Darwin

/// 多账号元数据（accounts.json 数组元素）。
struct AccountInfo: Codable, Equatable {
    var id: String          // 首个迁移账号 = "default"；新账号 = UUID 无连字符小写 hex
    var label: String
    var domainID: String    // 旧账号 = "com.guobin.quarkpan.main"；新账号 = "com.guobin.quarkpan.acct.<id>"
    var displayName: String // 旧账号 = "夸克网盘"
    var enabled: Bool
}

/// 账号挂载映射（mountmap.json 数组元素），供宿主、扩展与 QL 按路径前缀路由账号。
struct MountMapEntry: Codable, Equatable {
    var accountID: String
    var domainID: String
    var displayName: String
    var mountPath: String
}

/// 纯 Foundation + FileProvider 实现的账号存储与挂载映射工具。
/// 注意：本文件编译进宿主、FP 扩展与 QL 扩展，禁止依赖 QuarkConfig / SharedConfig / ProviderSettings。
enum AccountStore {
    static let defaultAccountID = "default"
    static let legacyDomainID = "com.guobin.quarkpan.main"
    static let legacyDisplayName = "夸克网盘"
    static let domainIDPrefix = "com.guobin.quarkpan."
    static let fpBundleID = "com.guobin.quarkpan.fileprovider"
    static let qlBundleID = "com.guobin.quarkpan.quicklook"

    /// 与 SharedConfig.appSupportDir 相同的目录约定（独立实现以保证 QL 编译自包含）。
    static var appSupportDir: String {
        if Bundle.main.bundleIdentifier == fpBundleID {
            return NSHomeDirectory() + "/Library/Application Support/QuarkPanProvider"
        }
        return NSHomeDirectory() + "/Library/Containers/\(fpBundleID)/Data/Library/Application Support/QuarkPanProvider"
    }

    /// QL 预览扩展的 Application Support 目录（沙箱内为自身容器，宿主下为 QL 容器绝对路径）。
    static var qlSupportDir: String {
        if Bundle.main.bundleIdentifier == qlBundleID {
            return NSHomeDirectory() + "/Library/Application Support/QuarkPanProvider"
        }
        return NSHomeDirectory() + "/Library/Containers/\(qlBundleID)/Data/Library/Application Support/QuarkPanProvider"
    }

    static func accountDir(_ accountID: String) -> String {
        appSupportDir + "/accounts/" + accountID
    }

    static func accountDirURL(_ accountID: String) -> URL {
        URL(fileURLWithPath: accountDir(accountID), isDirectory: true)
    }

    static func downloadControlDir(for accountID: String) -> URL {
        accountDirURL(accountID).appendingPathComponent("DownloadControl", isDirectory: true)
    }

    static var accountsFileURL: URL {
        URL(fileURLWithPath: appSupportDir + "/accounts.json")
    }

    static var fpMountMapURL: URL {
        URL(fileURLWithPath: appSupportDir + "/mountmap.json")
    }

    static var qlMountMapURL: URL {
        URL(fileURLWithPath: qlSupportDir + "/mountmap.json")
    }

    static var isSandboxedExtension: Bool {
        let bid = Bundle.main.bundleIdentifier
        return bid == fpBundleID || bid == qlBundleID
    }

    // MARK: - accounts.json

    static func loadAccounts() -> [AccountInfo] {
        guard let data = try? Data(contentsOf: accountsFileURL) else { return [] }
        return (try? JSONDecoder().decode([AccountInfo].self, from: data)) ?? []
    }

    static func saveAccounts(_ accounts: [AccountInfo]) throws {
        try writeAtomicJSON(accounts, to: accountsFileURL, permissions: 0o644)
    }

    static func account(forDomainID domainID: String) -> AccountInfo? {
        let all = loadAccounts()
        if let exact = all.first(where: { $0.domainID == domainID }) { return exact }
        // 兜底：默认域 / 同前缀未知域优先归到 default 账号（或首个账号）
        if domainID == legacyDomainID { return all.first(where: { $0.id == defaultAccountID }) ?? all.first }
        return nil
    }

    static func account(forID id: String) -> AccountInfo? {
        loadAccounts().first(where: { $0.id == id })
    }

    // MARK: - mountmap.json

    static func decodeMountMap(_ data: Data) -> [MountMapEntry] {
        (try? JSONDecoder().decode([MountMapEntry].self, from: data)) ?? []
    }

    static func loadMountMap(from url: URL? = nil) -> [MountMapEntry] {
        let fm = FileManager.default
        if let url, let data = fm.contents(atPath: url.path) {
            return decodeMountMap(data)
        }
        if let data = fm.contents(atPath: fpMountMapURL.path), !data.isEmpty {
            return decodeMountMap(data)
        }
        if let data = fm.contents(atPath: qlMountMapURL.path), !data.isEmpty {
            return decodeMountMap(data)
        }
        return []
    }

    static func saveMountMap(_ entries: [MountMapEntry]) throws {
        try writeAtomicJSON(entries, to: fpMountMapURL, permissions: 0o644)
        if !isSandboxedExtension {
            try? writeAtomicJSON(entries, to: qlMountMapURL, permissions: 0o644)
        }
    }

    // MARK: - 工具

    static func writeAtomicJSON<T: Encodable>(_ value: T, to url: URL, permissions: Int) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(value)
        try data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    static func writeDataAtomic(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func copyIfNeeded(src: URL, dst: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: dst.path), fm.fileExists(atPath: src.path) else { return }
        try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? fm.copyItem(at: src, to: dst)) != nil {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        }
    }

    private static func fileModDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    // MARK: - 旧单账号平滑迁移（copy-only、幂等、flock 跨进程互斥）

    static func ensureLegacyMigration() {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: appSupportDir, withIntermediateDirectories: true)
        let lockPath = appSupportDir + "/.migration.lock"
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return }
        defer { flock(fd, LOCK_UN); close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return }

        // 已存在 accounts.json（含显式空数组 []，避免用户删除默认账号后又被旧根 config.json 复活）
        if fm.fileExists(atPath: accountsFileURL.path),
           let data = try? Data(contentsOf: accountsFileURL),
           (try? JSONDecoder().decode([AccountInfo].self, from: data)) != nil {
            return
        }

        let base = URL(fileURLWithPath: appSupportDir, isDirectory: true)
        let legacyCfgURL = base.appendingPathComponent("config.json")
        guard let cfgData = try? Data(contentsOf: legacyCfgURL),
              let obj = (try? JSONSerialization.jsonObject(with: cfgData)) as? [String: Any],
              obj.keys.contains("cookie") else {
            try? saveAccounts([])
            return
        }

        // 查找已存在的旧版默认域（沙箱内失败/超时则回退默认标识与挂载名）
        var actualDomainID = legacyDomainID
        var actualDisplayName = legacyDisplayName
        let sem = DispatchSemaphore(value: 0)
        let resultBox = DomainLookupBox()
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            resultBox.set(domains)
            sem.signal()
        }
        if sem.wait(timeout: .now() + 2.0) == .success, let domains = resultBox.get() {
            let mine = domains.filter { $0.identifier.rawValue.hasPrefix(domainIDPrefix) }
            if let exact = mine.first(where: { $0.identifier.rawValue == legacyDomainID }) ?? mine.first {
                actualDomainID = exact.identifier.rawValue
                actualDisplayName = exact.displayName
            }
        }

        let acctBase = base.appendingPathComponent("accounts/\(defaultAccountID)", isDirectory: true)
        try? fm.createDirectory(at: acctBase, withIntermediateDirectories: true)
        for name in ["config.json", "tvstate.json", "tracked-dirs.json", "trashed-items.json", "path-aliases.json"] {
            copyIfNeeded(src: base.appendingPathComponent(name), dst: acctBase.appendingPathComponent(name))
        }
        let dcDir = acctBase.appendingPathComponent("DownloadControl", isDirectory: true)
        try? fm.createDirectory(at: dcDir, withIntermediateDirectories: true)
        // 不复制旧取消/刷新指令，避免重放；仅确保空文件存在
        for name in ["cancel-requests.jsonl", "refresh-requests.jsonl"] {
            let p = dcDir.appendingPathComponent(name).path
            if !fm.fileExists(atPath: p) { fm.createFile(atPath: p, contents: nil) }
        }

        let info = AccountInfo(id: defaultAccountID, label: "主号", domainID: actualDomainID,
                               displayName: actualDisplayName, enabled: true)
        try? saveAccounts([info])
    }

    private final class DomainLookupBox: @unchecked Sendable {
        private let lock = NSLock()
        private var domains: [NSFileProviderDomain]?
        func set(_ d: [NSFileProviderDomain]) { lock.lock(); domains = d; lock.unlock() }
        func get() -> [NSFileProviderDomain]? { lock.lock(); defer { lock.unlock() }; return domains }
    }

    // MARK: - 挂载路径解析与 QL TV Token 同步（宿主侧调用）

    static func liveDomains(timeout: TimeInterval = 3.0) -> [NSFileProviderDomain] {
        let sem = DispatchSemaphore(value: 0)
        let box = DomainLookupBox()
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            box.set(domains)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout)
        return box.get() ?? []
    }

    private static func domainRootURL(for domain: NSFileProviderDomain, timeout: TimeInterval = 3.0) -> URL? {
        guard let mgr = NSFileProviderManager(for: domain) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        final class URLBox: @unchecked Sendable { var url: URL? }
        let box = URLBox()
        mgr.getUserVisibleURL(for: .rootContainer) { url, _ in
            box.url = url
            sem.signal()
        }
        guard sem.wait(timeout: .now() + timeout) == .success else { return nil }
        return box.url
    }

    static func fallbackCloudStoragePath(displayName: String) -> String {
        let root = NSHomeDirectory() + "/Library/CloudStorage"
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        func norm(_ s: String) -> String { s.replacingOccurrences(of: " ", with: "") }
        let match = contents.first { name in
            name == displayName || name == "夸克网盘-" + displayName || name == "QuarkPan-" + displayName || name.hasSuffix("-" + displayName)
        } ?? contents.first { name in
            let n = norm(name)
            return n == norm(displayName) || n == norm("夸克网盘-" + displayName) || n == norm("QuarkPan-" + displayName) || n.hasSuffix("-" + norm(displayName))
        }
        return root + "/" + (match ?? ("夸克网盘-" + displayName))
    }

    static func computeMountMap(accounts: [AccountInfo] = loadAccounts()) -> [MountMapEntry] {
        let domains = liveDomains(timeout: 3.0)
        var entries: [MountMapEntry] = []
        for acct in accounts {
            let live = domains.first(where: { $0.identifier.rawValue == acct.domainID })
                ?? (acct.id == defaultAccountID ? domains.first(where: { $0.identifier.rawValue.hasPrefix(domainIDPrefix) }) : nil)
            var path: String? = nil
            if let live, let url = domainRootURL(for: live, timeout: 3.0) {
                path = url.path
            }
            if path == nil || path?.isEmpty == true {
                path = fallbackCloudStoragePath(displayName: acct.displayName)
            }
            entries.append(MountMapEntry(accountID: acct.id, domainID: acct.domainID,
                                         displayName: acct.displayName, mountPath: path!))
        }
        return entries
    }

    /// QL 侧某账号的额外 TV Token 同步目标路径（宿主写账号 tvstate 时一并写入）。
    static func qlExtraSyncPaths(for accountID: String) -> [String] {
        var paths = [qlSupportDir + "/tvstate-\(accountID).json"]
        if accountID == defaultAccountID {
            paths.append(qlSupportDir + "/tvstate.json")
            paths.append(appSupportDir + "/tvstate.json")
        }
        return paths
    }

    private static let tvSyncLock = NSLock()
    private static var lastTVSyncMtime: [String: Date] = [:]

    /// 宿主定期/事件触发：刷新 mountmap（FP + QL 双写）并同步各账号 TV Token 副本到 QL 容器。
    @discardableResult
    static func refreshMountMapAndTVSync(accounts: [AccountInfo]? = nil) -> [MountMapEntry] {
        guard !isSandboxedExtension else { return loadMountMap() }
        let list = accounts ?? loadAccounts()
        let map = computeMountMap(accounts: list)
        try? saveMountMap(map)

        let fm = FileManager.default
        for acct in list {
            let acctTVPath = accountDir(acct.id) + "/tvstate.json"
            if acct.id == defaultAccountID {
                // 宿主默认 QuarkTVClient() 仍写旧 FP 根 tvstate.json：若比账号文件新则回灌账号目录
                let legacyFPTV = appSupportDir + "/tvstate.json"
                let legacyM = fileModDate(legacyFPTV) ?? .distantPast
                let acctM = fileModDate(acctTVPath) ?? .distantPast
                if fm.fileExists(atPath: legacyFPTV), legacyM > acctM, legacyFPTV != acctTVPath {
                    if let data = fm.contents(atPath: legacyFPTV) {
                        try? writeDataAtomic(data, to: URL(fileURLWithPath: acctTVPath))
                    }
                }
            }
            guard let mtime = fileModDate(acctTVPath) else { continue }
            let qlAcctPath = qlSupportDir + "/tvstate-\(acct.id).json"
            let qlLegacyPath = qlSupportDir + "/tvstate.json"
            tvSyncLock.lock()
            let last = lastTVSyncMtime[acctTVPath]
            let upToDate = last == mtime && fm.fileExists(atPath: qlAcctPath)
                && (acct.id != defaultAccountID || fm.fileExists(atPath: qlLegacyPath))
            tvSyncLock.unlock()
            if upToDate { continue }

            if let data = fm.contents(atPath: acctTVPath) {
                try? writeDataAtomic(data, to: URL(fileURLWithPath: qlAcctPath))
                if acct.id == defaultAccountID {
                    try? writeDataAtomic(data, to: URL(fileURLWithPath: qlLegacyPath))
                    let legacyFPTV = appSupportDir + "/tvstate.json"
                    if legacyFPTV != acctTVPath, !fm.fileExists(atPath: legacyFPTV) {
                        try? writeDataAtomic(data, to: URL(fileURLWithPath: legacyFPTV))
                    }
                }
                tvSyncLock.lock()
                lastTVSyncMtime[acctTVPath] = mtime
                tvSyncLock.unlock()
            }
        }
        return map
    }

    /// 移除账号后清理 QL 侧该账号专属的 tvstate 副本（非破坏性本地清理，仅限 QL 容器 tvstate-<id>.json）。
    static func removeQLOwnedTVCopy(for accountID: String) {
        guard accountID != defaultAccountID, !isSandboxedExtension else { return }
        try? FileManager.default.removeItem(atPath: qlSupportDir + "/tvstate-\(accountID).json")
    }
}
