import Foundation
import os.log
import AppKit
import CoreServices
import UniformTypeIdentifiers
import AVKit
import FileProvider

// MARK: - CLI

private let domainIDPrefix = AccountStore.domainIDPrefix

private func domainFor(account: AccountInfo) -> NSFileProviderDomain {
    NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: account.domainID),
                         displayName: account.displayName)
}

private func domainFor() -> NSFileProviderDomain {
    let acct = AccountOperations.resolveAccount(nil)
    if let acct { return domainFor(account: acct) }
    return NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: AccountStore.legacyDomainID),
                                displayName: AccountStore.legacyDisplayName)
}

private func printUsage() {
    print("""
    QuarkPan File Provider 宿主
      用法:
        QuarkPan                                   打开配置窗口
        QuarkPan --configure '<完整cookie串>' [--account <id或备注>]  保存 Cookie 配置（默认 default/首个账号）
        QuarkPan --enable [--account <id或备注>]    验证 Cookie 并为该账号注册 Finder 域
        QuarkPan --disable [--account <id或备注>]   仅移除该账号的 Finder 域
        QuarkPan --status                          查看全部账号与已注册域状态
        QuarkPan --test-list [path] [--account <id或备注>]   列出远端目录（诊断）
        QuarkPan --reimport [containerID] [--account <id或备注>]  请求系统重新导入指定域目录条目
        QuarkPan --signal [containerID] [--account <id或备注>]    通知指定域枚举器检查更新
        QuarkPan --refresh [path] [--account <id或备注>]  立即拉取该账号目录刷新并通知 Finder
        QuarkPan --evict <远端路径> [--account <id或备注>]   取消并移除指定域本地物化
        QuarkPan --test-thumb <远端图片路径> [--account <id或备注>]
        QuarkPan --play <fid> [--account <id或备注>]          视频预览：TV 通道播放指定 fid 的转码流
      通用选项: --account <id或备注> 指定目标账号（不传默认 default 或首个账号）
    """)
}

/// --play 携带的 fid 与目标账号：runCLI 中记录后返回，由 GUI 启动播放器窗口接管
private var cliPlayFID: String?
private var cliPlayAccountID: String?

enum AccountOperations {
    enum OpError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let m): return m }
        }
    }

    static func resolveAccount(_ key: String?) -> AccountInfo? {
        AccountStore.ensureLegacyMigration()
        let all = AccountStore.loadAccounts()
        if let key, !key.isEmpty {
            return all.first(where: { $0.id == key })
                ?? all.first(where: { $0.label == key })
                ?? all.first(where: { $0.domainID == key })
        }
        return all.first(where: { $0.id == AccountStore.defaultAccountID }) ?? all.first
    }

    /// 目标账号的域（仅在已注册域里按精确 domainID 匹配；绝不误操作其他账号的域）
    static func liveDomain(for account: AccountInfo, live: [NSFileProviderDomain]? = nil) -> NSFileProviderDomain? {
        let domains = live ?? AccountStore.liveDomains(timeout: 3)
        return domains.first(where: { $0.identifier.rawValue == account.domainID })
    }

    static func validateDisplayName(_ raw: String, excludingAccountID: String? = nil) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw OpError.message("域显示名不能为空") }
        guard !name.contains("/") && !name.contains(":") else { throw OpError.message("域显示名不能包含 / 或 :") }
        guard name != ".", name != ".." else { throw OpError.message("域显示名非法") }
        let others = AccountStore.loadAccounts().filter { $0.id != excludingAccountID }
        if others.contains(where: { $0.displayName == name }) {
            throw OpError.message("域显示名「\(name)」已被其他账号使用，请保持唯一")
        }
        return name
    }

    private static func removeDomainAsync(_ domain: NSFileProviderDomain) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            NSFileProviderManager.remove(domain) { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
    }

    private static func removeTargetDomainIfPresent(_ account: AccountInfo) async throws -> Bool {
        let live = AccountStore.liveDomains(timeout: 3)
        guard let d = liveDomain(for: account, live: live) else { return false }
        try await removeDomainAsync(d)
        return true
    }

    private static func setAccountEnabled(_ accountID: String, _ enabled: Bool) {
        var list = AccountStore.loadAccounts()
        if let idx = list.firstIndex(where: { $0.id == accountID }) {
            list[idx].enabled = enabled
            try? AccountStore.saveAccounts(list)
        }
    }

    private static func refreshMountSync() async {
        _ = await Task.detached(priority: .utility) {
            AccountStore.refreshMountMapAndTVSync()
        }.value
    }

    @discardableResult
    static func enableAccount(_ account: AccountInfo) async throws -> Int {
        guard let cfg = SharedConfig.load(accountID: account.id), !cfg.cookie.isEmpty else {
            throw OpError.message("账号「\(account.label)」尚未配置 Cookie")
        }
        let entries = try await QuarkClient(config: cfg).list(nil)
        try await NSFileProviderManager.add(domainFor(account: account))
        setAccountEnabled(account.id, true)
        await refreshMountSync()
        return entries.count
    }

    @discardableResult
    static func disableAccount(_ account: AccountInfo) async throws -> Bool {
        let removed = try await removeTargetDomainIfPresent(account)
        setAccountEnabled(account.id, false)
        await refreshMountSync()
        return removed
    }

    /// 移除账号：仅移除目标 domain；accounts/<id> 目录移动到 RemovedAccounts 备份（可逆）
    @discardableResult
    static func removeAccount(_ account: AccountInfo) async throws -> String {
        _ = try? await removeTargetDomainIfPresent(account)
        let fm = FileManager.default
        let src = AccountStore.accountDirURL(account.id)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = df.string(from: Date())
        let dstDir = URL(fileURLWithPath: SharedConfig.appSupportDir + "/RemovedAccounts", isDirectory: true)
            .appendingPathComponent("\(account.id)-\(stamp)", isDirectory: true)
        try fm.createDirectory(at: dstDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: src.path) {
            try fm.moveItem(at: src, to: dstDir)
        }
        let remaining = AccountStore.loadAccounts().filter { $0.id != account.id }
        try AccountStore.saveAccounts(remaining)
        AccountStore.removeQLOwnedTVCopy(for: account.id)
        await refreshMountSync()
        return dstDir.path
    }

    /// 保存 Cookie 并启用/挂载指定账号；displayName 变更通过同 domainID 重复 add 原地更新属性，不卸载重建域
    static func connectAccount(_ account: AccountInfo, cookie: String, label: String? = nil, displayName: String? = nil) async throws -> (count: Int, displayChanged: Bool) {
        let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCookie.isEmpty else { throw OpError.message("Cookie 不能为空") }
        let newDisplay = try validateDisplayName(displayName ?? account.displayName, excludingAccountID: account.id)
        let newLabel = (label?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? account.label
        var cfg = QuarkConfig(cookie: trimmedCookie)
        cfg.settings = SharedConfig.load(accountID: account.id)?.settings ?? SharedConfig.load()?.settings
        try SharedConfig.save(cfg, accountID: account.id)

        let entries = try await QuarkClient(config: cfg).list(nil)
        let updated = AccountInfo(id: account.id, label: newLabel, domainID: account.domainID,
                                  displayName: newDisplay, enabled: true)
        let live = AccountStore.liveDomains(timeout: 3)
        let existingLive = liveDomain(for: updated, live: live)
        let displayChanged = existingLive.map { $0.displayName != newDisplay } ?? (newDisplay != account.displayName)
        try await NSFileProviderManager.add(domainFor(account: updated))
        var list = AccountStore.loadAccounts()
        if let idx = list.firstIndex(where: { $0.id == account.id }) {
            list[idx] = updated
        } else {
            list.append(updated)
        }
        try AccountStore.saveAccounts(list)
        await refreshMountSync()
        return (entries.count, displayChanged)
    }

    static func signalWorkingSet(for account: AccountInfo) async {
        guard let d = liveDomain(for: account) else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            guard let mgr = NSFileProviderManager(for: d) else { cont.resume(); return }
            mgr.signalEnumerator(for: .workingSet) { _ in cont.resume() }
        }
    }
}

private func extractAccountOption(_ args: [String]) -> (key: String?, rest: [String]) {
    var rest: [String] = []
    var key: String? = nil
    var i = 0
    while i < args.count {
        if args[i] == "--account", i + 1 < args.count {
            key = args[i + 1]
            i += 2
        } else {
            rest.append(args[i])
            i += 1
        }
    }
    return (key, rest)
}

func wakeFileProviderExtensionForRefresh(accountID: String) {
    let targetDomainID = AccountStore.account(forID: accountID)?.domainID
    let sem = DispatchSemaphore(value: 0)
    NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
        let mine = domains.filter { d in
            if let targetDomainID { return d.identifier.rawValue == targetDomainID }
            return d.identifier.rawValue.hasPrefix(domainIDPrefix)
        }
        let group = DispatchGroup()
        for d in mine {
            if let mgr = NSFileProviderManager(for: d) {
                group.enter()
                mgr.signalEnumerator(for: .workingSet) { _ in group.leave() }
            }
        }
        group.notify(queue: .global()) { sem.signal() }
    }
    _ = sem.wait(timeout: .now() + 8)
}

func performRemoteRefresh(target: String?, accountID: String = AccountStore.defaultAccountID, timeoutPerAttempt: TimeInterval = 15) -> CancelIPC.RefreshResponse? {
    let ipc = CancelIPC(accountID: accountID)
    let id = ipc.enqueueRefreshRequest(target: target)
    for attempt in 0..<3 {
        wakeFileProviderExtensionForRefresh(accountID: accountID)
        if let resp = ipc.waitRefreshResponse(id: id, timeout: timeoutPerAttempt) { return resp }
        if attempt == 2 { break }
    }
    return nil
}

private func runCLI(_ args: [String]) {
    let (accountKey, argv) = extractAccountOption(args)
    guard argv.count > 1 else { printUsage(); exit(2) }
    let cmd = argv[1]
    let pos = Array(argv.dropFirst(2)).filter { !$0.hasPrefix("--") }

    if cmd != "--status" {
        AccountStore.ensureLegacyMigration()
    }
    let account = AccountOperations.resolveAccount(accountKey)
    if accountKey != nil, account == nil {
        print("❌ 未找到账号: \(accountKey ?? "")（先用设置界面添加账号，或省略 --account 使用默认账号）")
        exit(1)
    }
    let aid = account?.id ?? AccountStore.defaultAccountID

    switch cmd {
    case "--configure":
        guard let cookieArg = pos.first else { printUsage(); exit(2) }
        var cfg = QuarkConfig(cookie: cookieArg.trimmingCharacters(in: .whitespacesAndNewlines))
        cfg.settings = SharedConfig.load(accountID: aid)?.settings
        do {
            try SharedConfig.save(cfg, accountID: aid)
            if account == nil, aid != AccountStore.defaultAccountID {
                var list = AccountStore.loadAccounts()
                list.append(AccountInfo(id: aid, label: accountKey ?? aid, domainID: domainIDPrefix + "acct." + aid,
                                        displayName: "夸克网盘-" + aid.prefix(6), enabled: false))
                try? AccountStore.saveAccounts(list)
            }
            print("✅ 配置已保存到账号 \(aid)（Cookie \(cfg.cookie.count) 字符）")
        } catch {
            print("❌ 保存配置失败: \(error.localizedDescription)")
            exit(1)
        }

    case "--enable":
        guard let account else { print("❌ 未找到目标账号（请先在设置中添加账号）"); exit(1) }
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let count = try await AccountOperations.enableAccount(account)
                print("✅ 验证成功（根目录 \(count) 项），账号「\(account.label)」已启用")
            } catch {
                print("❌ \(error.localizedDescription)")
            }
            sem.signal()
        }
        sem.wait()

    case "--disable":
        guard let account else { print("❌ 未找到目标账号"); exit(1) }
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let removed = try await AccountOperations.disableAccount(account)
                print(removed ? "✅ 已移除账号「\(account.label)」的 Finder 域（\(account.domainID)）" : "（该账号无已注册域）")
            } catch {
                print("❌ \(error.localizedDescription)")
            }
            sem.signal()
        }
        sem.wait()

    case "--status":
        AccountStore.ensureLegacyMigration()
        let accounts = AccountStore.loadAccounts()
        let map = AccountStore.loadMountMap()
        if accounts.isEmpty { print("（尚未配置账号）") }
        for a in accounts {
            let mp = map.first(where: { $0.accountID == a.id })?.mountPath ?? AccountStore.fallbackCloudStoragePath(displayName: a.displayName)
            print("账号: id=\(a.id) 备注=\(a.label) 启用=\(a.enabled) domain=\(a.domainID) 显示名=\(a.displayName) 挂载目录=\(mp)")
        }
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            let mine = domains.filter { $0.identifier.rawValue.hasPrefix(domainIDPrefix) }
            if mine.isEmpty { print("已注册 domains: （无）") }
            for d in mine { print("已注册 domain: \(d.identifier.rawValue) «\(d.displayName)»") }
            exit(0)
        }
        RunLoop.main.run()

    case "--test-list":
        guard let cfg = SharedConfig.load(accountID: aid) else { print("❌ 账号 \(aid) 未配置"); exit(1) }
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let c = QuarkClient(config: cfg)
                let entries = try await c.list(pos.first)
                for e in entries {
                    print("\(e.isDirectory ? "d" : "-") \(String(format: "%10lld", e.size))  \(e.name)  [\(e.path)]")
                }
                print("共 \(entries.count) 项")
            } catch {
                print("❌ \(error.localizedDescription)")
            }
            sem.signal()
        }
        sem.wait()

    case "--reset":
        // 移除指定账号 domain，清空该域系统同步数据库（仅限目标域，不影响其他账号）
        let domain = account.map { domainFor(account: $0) } ?? domainFor()
        let sem = DispatchSemaphore(value: 0)
        NSFileProviderManager.remove(domain) { err in
            if let err { print("移除 domain: \(err.localizedDescription)") } else { print("domain 已移除") }
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
                print("剩余 domains: \(domains.map { $0.displayName })")
                sem.signal()
            }
        }
        sem.wait()
        print("请重新打开 QuarkPan.app 对该账号点击「连接并启用」")

    case "--reimport":
        guard let account else { print("❌ 未找到目标账号"); exit(1) }
        let belowRaw = pos.first ?? NSFileProviderItemIdentifier.rootContainer.rawValue
        let below = NSFileProviderItemIdentifier(rawValue: belowRaw)
        let sem = DispatchSemaphore(value: 0)
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, err in
            if let err { print("getDomains 失败: \(err.localizedDescription)") }
            let mine = domains.filter { $0.identifier.rawValue == account.domainID }
            if mine.isEmpty { sem.signal() }
            for d in mine {
                NSFileProviderManager(for: d)?.reimportItems(below: below) { e in
                    print("reimport below \(belowRaw.prefix(16)): \(e.map { $0.localizedDescription } ?? "ok")")
                    sem.signal()
                }
            }
        }
        sem.wait()

    case "--signal":
        guard let account else { print("❌ 未找到目标账号"); exit(1) }
        let raw = pos.first ?? NSFileProviderItemIdentifier.rootContainer.rawValue
        let cid = NSFileProviderItemIdentifier(rawValue: raw)
        let sem = DispatchSemaphore(value: 0)
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, err in
            if let err { print("getDomains 失败: \(err.localizedDescription)") }
            let mine = domains.filter { $0.identifier.rawValue == account.domainID }
            if mine.isEmpty { sem.signal() }
            for d in mine {
                NSFileProviderManager(for: d)?.signalEnumerator(for: cid) { e in
                    print("signal \(raw.prefix(16)): \(e.map { $0.localizedDescription } ?? "ok")")
                    sem.signal()
                }
            }
        }
        sem.wait()

    case "--evict":
        guard let path = pos.first else { print("用法: QuarkPan --evict <远端路径> [--account <id或备注>]"); exit(2) }
        let b64 = Data(path.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let itemID = NSFileProviderItemIdentifier(rawValue: "f\(b64)")
        guard let account, let mgr = NSFileProviderManager(for: domainFor(account: account)) else {
            print("❌ 无法获取 NSFileProviderManager（目标域未挂载？）"); exit(1)
        }
        let sem = DispatchSemaphore(value: 0)
        mgr.evictItem(identifier: itemID) { err in
            if let err { print("evict 返回: \(err.localizedDescription)") } else { print("✅ 已驱逐/取消下载: \(path)") }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 30)

    case "--test-thumb":
        guard let cfg = SharedConfig.load(accountID: aid) else { print("❌ 账号 \(aid) 未配置"); exit(1) }
        guard let path = pos.first else { print("用法: QuarkPan --test-thumb <远端图片路径>"); exit(2) }
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let c = QuarkClient(config: cfg)
                let parent = (path as NSString).deletingLastPathComponent
                let name = (path as NSString).lastPathComponent
                let entries = try await c.list(parent.isEmpty ? nil : parent)
                guard let entry = entries.first(where: { $0.name == name }) else {
                    print("❌ 未找到条目: \(path)")
                    sem.signal(); return
                }
                guard entry.thumbnailURL != nil else {
                    print("❌ 该条目无缩略图 URL（仅图片/视频有）")
                    sem.signal(); return
                }
                let data = try await c.thumbnailData(for: entry)
                let magic = data.prefix(4).map { String(format: "%02x", $0) }.joined()
                print("✅ \(data.count) bytes, magic=\(magic), png=\(data.starts(with: [0x89, 0x50]))")
            } catch {
                print("❌ \(error.localizedDescription)")
            }
            sem.signal()
        }
        sem.wait()

    case "--play":
        guard let fid = pos.first else { printUsage(); exit(2) }
        cliPlayFID = fid
        cliPlayAccountID = aid
        return

    case "--refresh":
        guard account != nil else { print("❌ 未找到目标账号"); exit(1) }
        guard let resp = performRemoteRefresh(target: pos.first, accountID: aid) else {
            print("❌ 刷新请求超时（请确认该账号已在系统中启用夸克 Finder 集成）")
            exit(1)
        }
        print("\(resp.ok ? "✅" : "❌") \(resp.summary)")
        exit(resp.ok ? 0 : 1)

    default:
        printUsage(); exit(2)
    }
    exit(0)
}

/// 按 mountmap 最长 mountPath 前缀匹配本地路径所属账号（纯字符串运算，不访问挂载卷文件属性）
private func bestMountEntry(forPath path: String, mountmap: [MountMapEntry]) -> MountMapEntry? {
    var best: MountMapEntry?
    var bestLen = -1
    for entry in mountmap {
        var mp = entry.mountPath
        while mp.count > 1, mp.hasSuffix("/") { mp.removeLast() }
        guard !mp.isEmpty else { continue }
        if path == mp || path.hasPrefix(mp + "/") {
            if mp.count > bestLen { best = entry; bestLen = mp.count }
        }
    }
    return best
}

private func relativePath(in entry: MountMapEntry, fullPath: String) -> String {
    var mp = entry.mountPath
    while mp.count > 1, mp.hasSuffix("/") { mp.removeLast() }
    guard fullPath.hasPrefix(mp) else { return "" }
    var rel = String(fullPath.dropFirst(mp.count))
    while rel.hasPrefix("/") { rel.removeFirst() }
    return rel
}

func makeAccountTVClient(for accountID: String) -> QuarkTVClient {
    QuarkTVClient(statePath: SharedConfig.accountDir(accountID) + "/tvstate.json",
                  extraSyncPaths: AccountStore.qlExtraSyncPaths(for: accountID))
}

// MARK: - 服务（右键 → 服务 → QuarkPan：取消下载 / QuarkPan：预览播放）
// 注意：新增/修改 NSServices 后需执行 `pbs -flush` 刷新 Finder 服务菜单注册

@MainActor
final class ServiceProvider: NSObject {
    /// 预览播放支持的视频扩展名
    private static let videoExtensions: Set<String> = [
        "mp4", "mkv", "mov", "avi", "webm", "m4v", "wmv", "flv", "ts",
    ]

    @objc func cancelDownload(_ pboard: NSPasteboard, userData: String, error: NSErrorPointer) {
        let urls = Self.readSelection(pboard)
        guard !urls.isEmpty else { return }
        let mountmap = AccountStore.loadMountMap()
        var grouped: [String: [String]] = [:]
        for url in urls {
            if let entry = bestMountEntry(forPath: url.path, mountmap: mountmap) {
                let rel = relativePath(in: entry, fullPath: url.path)
                if !rel.isEmpty { grouped[entry.accountID, default: []].append(rel) }
            } else if let display = CancelIPC.displayPath(of: url) {
                grouped[AccountStore.defaultAccountID, default: []].append(display)
            }
        }
        var cancelled = 0
        for (aid, displays) in grouped {
            let ipc = CancelIPC(accountID: aid)
            let inflight = ipc.readInflight()
            let targets = displays.filter { d in inflight.contains { $0.display == d } }
            if !targets.isEmpty {
                ipc.appendCancelRequests(targets)
                cancelled += targets.count
            }
        }
        guard cancelled > 0 else { return }
        // 窗口未建 = 进程被服务静默拉起：保持后台常驻（空闲定时器会退出）
        if !(AppDelegate.shared?.windowCreated ?? false) {
            AppDelegate.serviceHandled = true
            AppDelegate.shared?.resetIdleExitTimer()
            return
        }
        AppDelegate.shared?.setStatus("已请求取消下载 \(cancelled) 项", .systemOrange)
    }

    /// 预览播放依赖 TV token：失效时服务入口只提示去 App 完成授权，不在服务流程里做扫码
    @objc func previewPlay(_ pboard: NSPasteboard, userData: String, error: NSErrorPointer) {
        let urls = Self.readSelection(pboard)
        guard !urls.isEmpty else { return }
        // 服务静默拉起进程：先标记已处理，防止 0.8s 后误弹配置窗口（与 cancelDownload 一致）
        if !(AppDelegate.shared?.windowCreated ?? false) {
            AppDelegate.serviceHandled = true
            AppDelegate.shared?.resetIdleExitTimer()
        }
        guard let url = urls.first(where: { Self.videoExtensions.contains($0.pathExtension.lowercased()) }) else { return }
        let mountmap = AccountStore.loadMountMap()
        let aid: String
        let remote: String
        if let entry = bestMountEntry(forPath: url.path, mountmap: mountmap) {
            aid = entry.accountID
            remote = relativePath(in: entry, fullPath: url.path)
        } else if let legacy = CancelIPC.displayPath(of: url) {
            aid = AccountStore.defaultAccountID
            remote = legacy
        } else { return }
        guard !remote.isEmpty else { return }
        Task { await self.runPreviewPlay(remote: remote, accountID: aid) }
    }

    /// 兼容两种 pasteboard 类型：public.file-url / NSFilenamesPboardType
    private static func readSelection(_ pboard: NSPasteboard) -> [URL] {
        (pboard.readObjects(forClasses: [NSURL.self],
                            options: [.urlReadingFileURLsOnly: true]) as? [URL])
            ?? (pboard.string(forType: .fileURL) ?? pboard.string(forType: .init("NSFilenamesPboardType")))
                .map { $0.split(separator: "\n").map { URL(fileURLWithPath: String($0)) } } ?? []
    }

    // MARK: 预览播放链路

    private func runPreviewPlay(remote: String, accountID: String) async {
        let tv = makeAccountTVClient(for: accountID)
        // TV token 探活：失效先 refresh；仍失败只提示去 App 完成授权（不扫码）
        if !(await tv.verify()) {
            if !(tv.state.refreshToken ?? "").isEmpty {
                try? await tv.refresh()
            }
            if !(await tv.verify()) {
                Self.runAlert("请先打开 QuarkPan.app 完成视频预览授权", style: .informational)
                return
            }
        }
        guard let fid = await resolveFid(tv, remote) else {
            Self.runAlert("未在网盘中找到「\(remote)」")
            return
        }
        do {
            let streams = try await tv.streamingURL(fid: fid)
            guard let idx = pickQuality(streams) else { return } // 用户取消
            guard let url = URL(string: streams[idx].url) else {
                Self.runAlert("播放链接无效")
                return
            }
            AppDelegate.shared?.presentDirectPlayback(
                url: url, title: (remote as NSString).lastPathComponent, tvClient: tv)
        } catch {
            Self.runAlert("获取播放链接失败: \(error.localizedDescription)")
        }
    }

    /// 远端路径 → fid：从根开始用 tvClient.list 逐段匹配文件名（路径段即文件名）
    private func resolveFid(_ tv: QuarkTVClient, _ path: String) async -> String? {
        let segments = path.split(separator: "/").map(String.init)
        guard !segments.isEmpty else { return nil }
        var fid = "0"
        for (i, seg) in segments.enumerated() {
            guard let entries = try? await tv.list(fid: fid),
                  let hit = entries.first(where: { $0.filename == seg }) else { return nil }
            if i < segments.count - 1, !hit.isDir { return nil }
            fid = hit.fid
        }
        return fid
    }

    /// 清晰度选择弹窗：用原生 NSAlert 按钮列表展示「4k (6.4 GB)」等档位（HLS 标注 (m3u8)），
    /// 避免自定义 accessoryView + NSStackView 高度塌陷导致列表空白；点选返回下标，取消返回 nil
    private func pickQuality(_ streams: [(resolution: String, url: String, size: Int64, isHLS: Bool)]) -> Int? {
        // 被其他 App 通过 NSPerformService 拉起时是后台 accessory 模式，弹窗前必须先激活前台，
        // 否则清晰度选择框会藏在调用方窗口后面，看起来像没反应
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "选择播放清晰度"
        alert.alertStyle = .informational

        for s in streams {
            var title = s.resolution.isEmpty ? "默认" : s.resolution
            if s.size > 0 {
                title += " (\(ByteCountFormatter.string(fromByteCount: s.size, countStyle: .file)))"
            }
            if s.isHLS { title += " (m3u8)" }
            alert.addButton(withTitle: title)
        }
        alert.addButton(withTitle: "取消")
        alert.buttons.last?.keyEquivalent = "\u{1b}"

        let resp = alert.runModal()
        let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let idx = Int(resp.rawValue - first)
        return streams.indices.contains(idx) ? idx : nil
    }

    private static func runAlert(_ text: String, style: NSAlert.Style = .warning) {
        let alert = NSAlert()
        alert.messageText = text
        alert.alertStyle = style
        alert.runModal()
    }
}

// MARK: - GUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, @unchecked Sendable {
    static weak var shared: AppDelegate?
    /// 本次进程生命周期内服务请求是否已处理（服务静默启动场景下用于跳过建窗）
    static var serviceHandled = false
    var window: NSWindow!
    var windowCreated = false
    private var idleTimer: Timer?
    private var mountSyncTimer: Timer?
    var cookieField: NSSecureTextField!
    var statusLabel: NSTextField!
    var playerController: PlayerWindowController?
    var settingsWC: SettingsWindowController?
    var localPlayers: [PlayerWindowController] = []
    private var localVideoMode = false
    private var lastLocalVideoOpenAt = Date.distantPast
    private var reopenWindowWorkItem: DispatchWorkItem?
    private var didActivateAtStartup = false

    func applicationDidBecomeActive(_ notification: Notification) {
        didActivateAtStartup = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSApp.servicesProvider = ServiceProvider()
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        // 平滑迁移旧默认域（copy-only、幂等、flock 互斥）
        AccountStore.ensureLegacyMigration()
        if CommandLine.arguments.contains("--snapshot-settings") {
            // 快照模式：仅本地 UI 渲染，绝不启动定时器/网络/挂载注册，完成即自行退出
            NSApp.setActivationPolicy(.regular)
            createWindow(offscreen: true)
            if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-settings"), CommandLine.arguments.count > idx + 1 {
                settingsWC?.snapshotAllTabs(to: CommandLine.arguments[idx + 1])
            }
            exit(0)
        }
        // 宿主启动后每 10s 刷新 mountmap（FP/QL 双写）与 QL TV Token 副本；不影响空闲退出计时
        DispatchQueue.global(qos: .utility).async { AccountStore.refreshMountMapAndTVSync() }
        mountSyncTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            DispatchQueue.global(qos: .utility).async { AccountStore.refreshMountMapAndTVSync() }
        }
        // --play <fid>：跳过配置窗口，直接走播放流程（登录→streamingURL→播放窗口）
        if let fid = cliPlayFID {
            NSApp.setActivationPolicy(.regular)
            let pc = PlayerWindowController(tvClient: cliPlayAccountID.map { makeAccountTVClient(for: $0) })
            playerController = pc
            pc.showWindow(nil)
            pc.playDirect(fid: fid)
            return
        }
        // 服务（右键取消下载/预览播放）会静默拉起本进程：0.8s 内收到服务请求则转后台常驻
        // （无窗口无 Dock，空闲自动退出）；否则按用户主动启动弹配置窗口
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            if AppDelegate.serviceHandled {
                NSApp.setActivationPolicy(.accessory)
                // 预览播放已在进行则不重挂空闲退出（presentDirectPlayback 已取消）
                if playerController == nil { resetIdleExitTimer() }
            } else if localPlayers.isEmpty && !localVideoMode && didActivateAtStartup {
                createWindow()
                if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-settings"), CommandLine.arguments.count > idx + 1 {
                    self.settingsWC?.snapshotAllTabs(to: CommandLine.arguments[idx + 1])
                    exit(0)
                }
            }
        }
    }

    /// 后台常驻模式下空闲自动退出，避免进程永久滞留
    func resetIdleExitTimer() {
        idleTimer?.invalidate()
        let mins = GlobalSettingsStore.current.idleExitMinutes
        guard mins > 0 else { idleTimer = nil; return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(mins * 60), repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
    }

    /// 服务预览播放进行中：暂停空闲退出，避免长视频被定时退出杀死
    func cancelIdleExitTimer() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    /// 常驻模式下 reopen（双击 QuarkPan.app 或视频双击附带的 reopen）统一延迟判定：
    /// 只有距上次视频打开超过 3s 且未被 openInPlaceLocalVideos 取消才建配置窗口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reopenWindowWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard Date().timeIntervalSince(self.lastLocalVideoOpenAt) > 3.0 else { return }
            self.idleTimer?.invalidate()
            self.createWindow()
        }
        reopenWindowWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        return false
    }

    /// 服务「预览播放」：TV 登录校验与清晰度选择已在服务侧完成，这里直接起播放器窗口
    func presentDirectPlayback(url: URL, title: String, tvClient: QuarkTVClient? = nil) {
        cancelIdleExitTimer()
        let pc = PlayerWindowController(tvClient: tvClient)
        playerController = pc
        pc.showWindow(nil)
        pc.playDirect(url: url, title: title)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: 原地打开本地挂载视频（LSSupportsOpeningFilesInPlace 入口）

    /// 接收 Finder「打开方式」或双击（设为默认时）传入的文件 URL。
    /// 不能走 NSWorkspace.open / open -a 拉起其他播放器：第三方播放器无 LSSupportsOpeningFilesInPlace，
    /// LaunchServices 会先触发 fetchContents 整文件快照物化。mp4/mov 直接由本进程 AVPlayer pread，
    /// mkv 等直接 argv 拉起 IINA/VLC 二进制（绕过 LaunchServices 预物化），均走 fetchPartialContents。
    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        openInPlaceLocalVideos([URL(fileURLWithPath: filename)])
        return true
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        openInPlaceLocalVideos(filenames.map { URL(fileURLWithPath: $0) })
        NSApp.reply(toOpenOrPrint: .success)
    }

    private func openInPlaceLocalVideos(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let logger = Logger(subsystem: "com.guobin.quarkpan", category: "open-in-place")
        logger.info("宿主收到打开请求 count=\(urls.count) first=\(urls[0].lastPathComponent, privacy: .public) mode=\(GlobalSettingsStore.current.videoOpenMode, privacy: .public)")
        let mountmap = AccountStore.loadMountMap()
        localVideoMode = true
        lastLocalVideoOpenAt = Date()
        reopenWindowWorkItem?.cancel()
        cancelIdleExitTimer()
        // 宿主只负责后台回环流转发（飞牛/夸克通用），保持 accessory 不显示 Dock 图标
        NSApp.setActivationPolicy(.accessory)
        let localPlayersBefore = localPlayers.count
        for u in urls {
            let inPlace: Bool
            if let entry = bestMountEntry(forPath: u.path, mountmap: mountmap) {
                inPlace = ProviderSettingsStore.settings(forAccountID: entry.accountID).inPlacePlayback
            } else {
                inPlace = ProviderSettings.effective(SharedConfig.load(accountID: AccountStore.defaultAccountID)?.settings).inPlacePlayback
            }
            if inPlace {
                if GlobalSettingsStore.current.videoOpenMode == "streamCache" {
                    // 边下边存：优先连扩展会话下载器；扩展不支持或失败时回退纯分片回环
                    StreamPlaybackCoordinator.shared.makeSource(for: u) { source in
                        DispatchQueue.main.async {
                            let streamURL: URL
                            if let source {
                                streamURL = LoopbackStreamServer.shared.url(for: u, source: source)
                            } else {
                                streamURL = LoopbackStreamServer.shared.url(for: u)
                            }
                            logger.info("回环流地址就绪 useSession=\(source != nil) url=\(streamURL.absoluteString, privacy: .public)")
                            self.openDirectExternalPlayer(streamURL, originalFileURL: u)
                        }
                    }
                } else {
                    // 本地回环 HTTP URL → 播放器 Range 拉流 → POSIX pread → 对应域扩展 fetchPartialContents（飞牛/夸克通用）
                    let streamURL = LoopbackStreamServer.shared.url(for: u)
                    openDirectExternalPlayer(streamURL, originalFileURL: u)
                }
            } else {
                // 关闭原地接管时也走指定播放器，避免 NSWorkspace.open 回跳到作为默认 handler 的本进程形成死循环
                openDirectExternalPlayer(u, originalFileURL: u)
            }
        }
        // 仅内置 AVPlayer 窗口需要激活宿主；外部播放器由 open 激活，避免焦点被拉回后台宿主
        if localPlayers.count > localPlayersBefore {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func playLocalAVPlayer(_ url: URL, title: String) {
        let pc = PlayerWindowController()
        localPlayers.append(pc)
        pc.showWindow(nil)
        pc.playDirect(url: url, title: title)
    }

    /// 统一经 LaunchServices 打开外部播放器（单实例复用，绝不直跑 MacOS/<App> 二进制产生多个 Dock 图标）。
    private func openDirectExternalPlayer(_ playbackURL: URL, originalFileURL: URL) {
        let mode = GlobalSettingsStore.current.playerOrder
        let avOK = !["mkv", "avi", "wmv", "flv", "rmvb", "rm"].contains(originalFileURL.pathExtension.lowercased())

        // 1. 内置 AVPlayer 模式（MP4/MOV/M4V 可直接播）
        if mode == "builtin", avOK {
            playLocalAVPlayer(playbackURL, title: originalFileURL.lastPathComponent)
            return
        }

        // 2. 组装有序候选 bundleID 列表
        var candidates: [String] = []
        if mode == "iina" {
            candidates = ["com.colliderli.iina", "org.videolan.vlc"]
        } else if mode == "vlc" {
            candidates = ["org.videolan.vlc", "com.colliderli.iina"]
        } else if mode == "quicktime" {
            if avOK { candidates.append("com.apple.QuickTimePlayerX") }
            candidates += ["com.colliderli.iina", "org.videolan.vlc"]
        } else {
            // mode == "auto"：跟随系统「打开方式」默认播放器（排除本宿主、官方转发壳和浏览器防自循环/下载）
            if let defBid = resolveSystemDefaultPlayerBundleID(for: originalFileURL), defBid != "com.apple.QuickTimePlayerX" || avOK {
                candidates.append(defBid)
            }
            candidates += ["com.colliderli.iina", "org.videolan.vlc"]
            if avOK { candidates.append("com.apple.QuickTimePlayerX") }
        }

        var seen = Set<String>()
        for bid in candidates {
            guard seen.insert(bid).inserted else { continue }
            // 先校验该 App 已被 LaunchServices 安装注册，避免 open -b 弹系统报错窗
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) != nil else { continue }
            let launched = launchViaLaunchServices(bundleID: bid, url: playbackURL)
            Logger(subsystem: "com.guobin.quarkpan", category: "open-in-place").info("拉起外部播放器 bid=\(bid, privacy: .public) ok=\(launched)")
            if launched { return }
        }
        Logger(subsystem: "com.guobin.quarkpan", category: "open-in-place").info("无可用外部播放器，回退内置 AVPlayer")
        playLocalAVPlayer(playbackURL, title: originalFileURL.lastPathComponent)
    }

    private func launchViaLaunchServices(bundleID: String, url: URL) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-b", bundleID, url.absoluteString]
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func resolveSystemDefaultPlayerBundleID(for fileURL: URL) -> String? {
        let ext = fileURL.pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        guard let uti = UTType(filenameExtension: ext)?.identifier ?? NSFileProviderContentTypeForExt(ext) else { return nil }
        guard let unmanaged = LSCopyDefaultApplicationURLForContentType(uti as CFString, .viewer, nil) else { return nil }
        let appURL = unmanaged.takeRetainedValue() as URL
        guard let bid = Bundle(url: appURL)?.bundleIdentifier else { return nil }
        // 排除自身宿主（防自循环）与官方夸克转发壳（避免再交给它物化下载）以及浏览器
        if bid == "com.guobin.quarkpan" || bid == "com.guobin.fnnas" { return nil }
        if appURL.path.contains("QuarkFile.app") || appURL.path.contains("/Quark.app/Contents/") { return nil }
        if ["com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac", "org.mozilla.firefox", "com.brave.Browser"].contains(bid) { return nil }
        return bid
    }

    private func NSFileProviderContentTypeForExt(_ ext: String) -> String? {
        switch ext {
        case "mkv": return "org.matroska.mkv"
        case "mp4": return "public.mpeg-4"
        case "mov": return "com.apple.quicktime-movie"
        case "avi": return "public.avi"
        default: return nil
        }
    }

    private func createWindow(offscreen: Bool = false) {
        // 用户主动打开设置窗口时恢复常规应用形态（Dock 图标与菜单栏）
        if !offscreen { NSApp.setActivationPolicy(.regular) }
        if let wc = settingsWC {
            windowCreated = true
            if !offscreen { wc.show() }
            return
        }
        let wc = SettingsWindowController(app: self)
        settingsWC = wc
        window = wc.window
        windowCreated = true
        if !offscreen { wc.show() }
    }

    @objc func connect(_ sender: Any?) {
        if let settingsWC { settingsWC.connectSelectedAccountUI(); return }
        guard let account = AccountOperations.resolveAccount(nil) else { return }
        let cookie = cookieField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? SharedConfig.load(accountID: account.id)?.cookie ?? ""
        Task {
            do {
                _ = try await AccountOperations.connectAccount(account, cookie: cookie)
                await MainActor.run { self.setStatus("✅ 账号「\(account.label)」已启用", .systemGreen) }
            } catch {
                await MainActor.run { self.setStatus("连接失败: \(error.localizedDescription)", .red) }
            }
        }
    }

    @objc func disconnect(_ sender: Any?) {
        if let settingsWC { settingsWC.disableSelectedAccountUI(); return }
        guard let account = AccountOperations.resolveAccount(nil) else { return }
        Task {
            _ = try? await AccountOperations.disableAccount(account)
            await MainActor.run { self.setStatus("已移除账号「\(account.label)」的挂载", .secondaryLabelColor) }
        }
    }

    @objc func openVideoPreview(_ sender: Any?) {
        if let pc = playerController, pc.window?.isVisible == true {
            pc.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let pc = PlayerWindowController()
        playerController = pc
        pc.showWindow(nil)
        pc.start()
    }

    func setStatus(_ text: String, _ color: NSColor) {
        statusLabel?.stringValue = text
        statusLabel?.textColor = color
    }
}

// MARK: - 视频预览播放器（TV 通道，见 PROTOCOL.md 第 9 节）

@MainActor
final class PlayerWindowController: NSWindowController, NSWindowDelegate {
    private let tvClient: QuarkTVClient
    /// fid 栈（根目录为 "0"）与展示名栈
    private var fidStack: [String] = ["0"]
    private var nameStack: [String] = ["根目录"]
    private var entries: [QuarkTVFile] = []
    private var tableView: NSTableView?
    private var pathLabel: NSTextField?
    private var player: AVPlayer?

    /// category==1（视频）之外的兜底扩展名判断
    private static let videoExtensions: Set<String> = [
        "mp4", "mkv", "avi", "mov", "wmv", "flv", "webm", "m4v",
        "ts", "mpg", "mpeg", "rm", "rmvb", "3gp", "m2ts", "vob",
    ]
    private static let byteFormatter = ByteCountFormatter() // 默认 countStyle 即 .file

    init(tvClient: QuarkTVClient? = nil) {
        self.tvClient = tvClient ?? QuarkTVClient()
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                           styleMask: [.titled, .closable, .resizable],
                           backing: .buffered, defer: false)
        win.title = "夸克网盘 — 视频预览"
        win.center()
        super.init(window: win)
        win.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("不支持 xib/storyboard 初始化") }

    /// GUI 入口：登录（必要时弹二维码）→ 浏览视图
    func start() {
        Task {
            if await ensureTVLogin() { showBrowser() }
        }
    }

    /// CLI --play 入口：登录（必要时弹二维码）→ 直接播放指定 fid
    func playDirect(fid: String) {
        Task {
            guard await ensureTVLogin() else { return }
            playVideo(fid: fid, title: "视频预览")
        }
    }

    /// 服务「预览播放」入口：跳过登录与浏览流程，直接播放 TV 转码直链（token 已在服务侧校验）
    func playDirect(url: URL, title: String) {
        presentPlayer(url: url, title: title)
    }

    // MARK: 登录编排

    /// 确保可用：list 探活 → refresh 重试 → PoC 迁移 → 扫码登录；成功返回 true
    private func ensureTVLogin() async -> Bool {
        if await tvClient.verify() { return true }
        if let rt = tvClient.state.refreshToken, !rt.isEmpty {
            try? await tvClient.refresh()
            if await tvClient.verify() { return true }
        }
        _ = await tvClient.importPoCTokenIfNeeded()
        if await tvClient.verify() { return true }
        return await loginViaQRSheet()
    }

    /// 二维码登录小窗（sheet）：loginQR → 展示 → pollCode 成功后自动收起并继续
    private func loginViaQRSheet() async -> Bool {
        guard let win = window else { return false }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 400),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = "扫码登录夸克"
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 400))

        let hint = NSTextField(wrappingLabelWithString: "请用夸克手机 App 扫描二维码并确认登录")
        hint.frame = NSRect(x: 16, y: 360, width: 288, height: 32)
        v.addSubview(hint)

        let qrView = NSImageView(frame: NSRect(x: 40, y: 96, width: 240, height: 240))
        qrView.imageScaling = .scaleProportionallyUpOrDown
        v.addSubview(qrView)

        let status = NSTextField(wrappingLabelWithString: "获取二维码中…")
        status.frame = NSRect(x: 16, y: 48, width: 288, height: 32)
        status.textColor = .secondaryLabelColor
        v.addSubview(status)

        sheet.contentView = v
        win.beginSheet(sheet, completionHandler: nil)
        defer { win.endSheet(sheet) }
        do {
            let (qrData, queryToken) = try await tvClient.loginQR()
            qrView.image = NSImage(data: qrData)
            status.stringValue = "等待扫码确认…"
            _ = try await tvClient.pollCode(queryToken: queryToken)
            return true
        } catch {
            showAlert("登录失败: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: 浏览视图

    private var currentFID: String { fidStack.last ?? "0" }

    private func showBrowser() {
        let bounds = window?.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 760, height: 480)
        let v = NSView(frame: bounds)

        let back = NSButton(title: "← 返回上级", target: self, action: #selector(goBack(_:)))
        back.frame = NSRect(x: 12, y: bounds.height - 36, width: 110, height: 26)
        v.addSubview(back)

        let path = NSTextField(labelWithString: "")
        path.frame = NSRect(x: 132, y: bounds.height - 34, width: bounds.width - 144, height: 22)
        path.autoresizingMask = .width
        path.textColor = .secondaryLabelColor
        path.lineBreakMode = .byTruncatingHead
        v.addSubview(path)
        pathLabel = path

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - 44))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - 44))
        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameCol.title = "名称"
        nameCol.width = bounds.width - 150
        nameCol.resizingMask = .autoresizingMask
        let sizeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
        sizeCol.title = "大小"
        sizeCol.width = 130
        sizeCol.resizingMask = .userResizingMask
        table.addTableColumn(nameCol)
        table.addTableColumn(sizeCol)
        table.headerView = NSTableHeaderView()
        table.rowHeight = 24
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(rowDoubleClicked(_:))
        scroll.documentView = table
        v.addSubview(scroll)
        tableView = table

        window?.contentView = v
        window?.title = "夸克网盘 — 视频预览"
        reload()
    }

    private func reload() {
        pathLabel?.stringValue = nameStack.joined(separator: " / ")
        let fid = currentFID
        Task {
            do {
                entries = try await tvClient.list(fid: fid)
            } catch {
                entries = []
                showAlert("列目录失败: \(error.localizedDescription)")
            }
            tableView?.reloadData()
        }
    }

    @objc private func goBack(_ sender: Any?) {
        guard fidStack.count > 1 else { return }
        fidStack.removeLast()
        nameStack.removeLast()
        reload()
    }

    @objc private func rowDoubleClicked(_ sender: Any?) {
        let row = tableView?.clickedRow ?? -1
        guard row >= 0, row < entries.count else { return }
        openEntry(entries[row])
    }

    private func openEntry(_ f: QuarkTVFile) {
        if f.isDir {
            fidStack.append(f.fid)
            nameStack.append(f.filename)
            reload()
        } else if Self.isVideo(f) {
            playVideo(fid: f.fid, title: f.filename)
        } else {
            showAlert("「\(f.filename)」不是视频文件")
        }
    }

    private static func isVideo(_ f: QuarkTVFile) -> Bool {
        if f.category == 1 { return true }
        let ext = (f.filename as NSString).pathExtension.lowercased()
        return videoExtensions.contains(ext)
    }

    // MARK: 播放视图

    /// 拉转码档位并播放：响应序中第一个非 HLS（mp4，支持 seek，实测序 4k→super→high→…），全部无 mp4 则回退 m3u8
    private func playVideo(fid: String, title: String) {
        Task {
            do {
                let streams = try await tvClient.streamingURL(fid: fid)
                guard let chosen = streams.first(where: { !$0.isHLS }) ?? streams.first else {
                    throw QuarkTVError.badResponse("无可用播放档位")
                }
                guard let url = URL(string: chosen.url) else {
                    showAlert("播放链接无效")
                    return
                }
                presentPlayer(url: url, title: title)
            } catch {
                showAlert("获取播放链接失败: \(error.localizedDescription)")
            }
        }
    }

    private func presentPlayer(url: URL, title: String) {
        let bounds = window?.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 960, height: 540)
        let pv = AVPlayerView(frame: bounds)
        pv.autoresizingMask = [.width, .height]
        pv.controlsStyle = .floating
        let p = AVPlayer(url: url)
        pv.player = p
        window?.contentView = pv
        window?.title = title
        player = p
        p.play()
    }

    // MARK: 其他

    private func showAlert(_ text: String) {
        guard let win = window else { return }
        let alert = NSAlert()
        alert.messageText = text
        alert.alertStyle = .warning
        if win.isVisible {
            alert.beginSheetModal(for: win, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }

    /// 服务预览播放 terminate 期间窗口会再次收到 willClose，以此去重
    private var exitingForService = false

    func windowWillClose(_ notification: Notification) {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        // 服务拉起的预览播放：窗口关闭即退出常驻进程（CLI --play 与 GUI 流程保持原行为）
        if AppDelegate.serviceHandled, AppDelegate.shared?.windowCreated != true,
           !exitingForService {
            exitingForService = true
            NSApp.terminate(nil)
        }
    }
}

extension PlayerWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < entries.count else { return nil }
        let f = entries[row]
        let colID = tableColumn?.identifier.rawValue ?? ""
        let text: String
        if colID == "size" {
            text = f.isDir ? "目录" : Self.byteFormatter.string(fromByteCount: f.size)
        } else {
            text = f.filename
        }
        let cellID = NSUserInterfaceItemIdentifier("cell-\(colID)")
        let field: NSTextField
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTextField {
            field = reused
        } else {
            field = NSTextField(labelWithString: "")
            field.identifier = cellID
            field.lineBreakMode = .byTruncatingTail
        }
        field.stringValue = text
        return field
    }
}

// MARK: - 本地回环流式代理（HTTP Range → POSIX pread 挂载文件）

/// 仅监听 127.0.0.1 固定端口（记忆上次端口，冲突时顺延少量端口）；每个连接独立 open/fstat/pread/close，
/// 512KB 分块发送 + SO_NOSIGPIPE + Connection: close。URL 对同一文件路径保持稳定，
/// 使外部播放器（如 IINA/mpv 按 URL MD5 索引 watch_later）能命中自己的续播进度。
final class LoopbackStreamServer {
    static let shared = LoopbackStreamServer()

    private static let defaultPreferredPort: UInt16 = 38127
    private static let preferredPortKey = "loopbackStreamPreferredPort"
    private let lock = NSLock()
    private var routes: [String: Any] = [:]
    private var serverFD: Int32 = -1
    private(set) var port: UInt16 = 0
    private let ioQueue = DispatchQueue(label: "com.guobin.quarkpan.streamserver.io", qos: .userInitiated, attributes: .concurrent)

    func url(for fileURL: URL) -> URL {
        lock.lock()
        defer { lock.unlock() }
        if serverFD < 0 { startLocked() }
        let token = Self.stableKey(for: fileURL.path)
        routes[token] = fileURL.path
        let name = fileURL.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video"
        return URL(string: "http://127.0.0.1:\(port)/\(token)/\(name)")!
    }

    func url(for fileURL: URL, source: LoopbackStreamSource) -> URL {
        lock.lock()
        defer { lock.unlock() }
        if serverFD < 0 { startLocked() }
        let token = Self.stableKey(for: fileURL.path)
        routes[token] = source
        let name = fileURL.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video"
        return URL(string: "http://127.0.0.1:\(port)/\(token)/\(name)")!
    }

    private static func stableKey(for path: String) -> String {
        let bytes = Array(path.utf8)
        func fnv1a(_ seed: UInt64) -> UInt64 {
            var h = seed
            for b in bytes {
                h ^= UInt64(b)
                h &*= 1099511628211
            }
            return h
        }
        let a = fnv1a(14695981039346656037)
        let b = fnv1a(1099511628211 ^ 0x9E3779B97F4A7C15)
        return String(format: "%016llX%016llX", CUnsignedLongLong(a), CUnsignedLongLong(b))
    }

    private func startLocked() {
        let saved = UserDefaults.standard.integer(forKey: Self.preferredPortKey)
        let preferred = (saved >= 1024 && saved < 65535) ? saved : Int(Self.defaultPreferredPort)

        var fd: Int32 = -1
        var boundPort: UInt16 = 0
        for offset in 0..<20 {
            let raw = preferred + offset
            guard raw < 65535, let candidate = UInt16(exactly: raw) else { continue }
            let s = socket(AF_INET, SOCK_STREAM, 0)
            guard s >= 0 else { continue }
            var yes: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = candidate.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult == 0 {
                fd = s
                boundPort = candidate
                break
            }
            close(s)
        }
        guard fd >= 0, listen(fd, 64) == 0 else {
            if fd >= 0 { close(fd) }
            return
        }
        port = boundPort
        UserDefaults.standard.set(Int(port), forKey: Self.preferredPortKey)
        serverFD = fd
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    private func acceptLoop() {
        while true {
            lock.lock(); let fd = serverFD; lock.unlock()
            guard fd >= 0 else { return }
            let client = accept(fd, nil, nil)
            if client < 0 {
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            var yes: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            ioQueue.async { self.serve(client) }
        }
    }

    private func routeForRequest(target: String) -> Any? {
        let comps = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .split(separator: "/").map(String.init)
        guard let token = comps.first else { return nil }
        lock.lock(); defer { lock.unlock() }
        return routes[token]
    }

    private func parseByteRange(lines: [String], size: Int64) -> (start: Int64, end: Int64, isRange: Bool)? {
        var start: Int64 = 0
        var end: Int64 = max(size - 1, 0)
        var isRange = false
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            guard kv.count == 2, kv[0].lowercased() == "range" else { continue }
            let val = kv[1].trimmingCharacters(in: .whitespaces)
            guard val.hasPrefix("bytes=") else { continue }
            let nums = val.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard let s = nums.first.flatMap({ Int64($0) }), s >= 0 else { continue }
            start = s
            if nums.count > 1, let e = Int64(nums[1]) { end = e }
            isRange = true
        }
        guard size > 0, start < size, end >= start else { return nil }
        return (start, min(end, size - 1), isRange)
    }

    private func sendRangeHeader(_ client: Int32, size: Int64, range: (start: Int64, end: Int64, isRange: Bool),
                                 ext: String, isHead: Bool) -> Bool {
        let length = range.end - range.start + 1
        let mime = ["mp4", "m4v", "mov"].contains(ext) ? "video/mp4" : "video/x-matroska"
        var header = "HTTP/1.1 \(range.isRange ? 206 : 200) \(range.isRange ? "Partial Content" : "OK")\r\n"
        header += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\n"
        if range.isRange { header += "Content-Range: bytes \(range.start)-\(range.end)/\(size)\r\n" }
        header += "Connection: close\r\n\r\n"
        guard sendAll(client, Array(header.utf8)) else { return false }
        return !isHead
    }

    // 播放器暂停期间 HTTP 连接断开后，10s 空闲关闭会把旧通道 retire；
    // 稳定 URL 再次收到请求时必须按 fileURL 重建/复用存活通道，不能一直用死路由。
    private func rebuildSessionSource(for fileURL: URL, replacing oldSource: LoopbackStreamSource) -> LoopbackStreamSource? {
        let sem = DispatchSemaphore(value: 0)
        var result: LoopbackStreamSource?
        StreamPlaybackCoordinator.shared.makeSource(for: fileURL) { source in
            result = source
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 35) == .success, let source = result else {
            StreamPlaybackCoordinator.logger.error("边下边存重建会话源失败或超时: \(fileURL.lastPathComponent, privacy: .public)")
            return nil
        }
        let token = Self.stableKey(for: fileURL.path)
        lock.lock()
        if (routes[token] as? LoopbackStreamSource) === oldSource {
            routes[token] = source
        }
        lock.unlock()
        StreamPlaybackCoordinator.logger.info("边下边存已按请求重建会话源: \(fileURL.lastPathComponent, privacy: .public)")
        return source
    }

    private func serveSource(_ client: Int32, source: LoopbackStreamSource, lines: [String], isHead: Bool) {
        let size = source.streamSize
        guard let range = parseByteRange(lines: lines, size: size) else {
            let h = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = sendAll(client, Array(h.utf8))
            return
        }
        guard sendRangeHeader(client, size: size, range: range,
                              ext: source.sourcePathExtension.lowercased(), isHead: isHead) else { return }

        var current = source
        current.connectionOpened()
        defer { current.connectionClosed() }

        var offset = range.start
        var remaining = range.end - range.start + 1
        let chunkSize: Int64 = 512 * 1024
        let token = Self.stableKey(for: current.fileURL.path)
        var retries = 0
        while remaining > 0 {
            if clientDisconnected(client) { break }
            let want = min(chunkSize, remaining)
            do {
                let data = try current.readChunk(start: offset, length: want)
                guard !data.isEmpty else {
                    throw NSError(domain: "LoopbackStream", code: -4,
                                  userInfo: [NSLocalizedDescriptionKey: "返回空数据"])
                }
                if clientDisconnected(client) { break }
                let ok = data.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    return sendRaw(client, base, data.count)
                }
                guard ok else { break }
                offset += Int64(data.count)
                remaining -= Int64(data.count)
                retries = 0
            } catch {
                retries += 1
                StreamPlaybackCoordinator.logger.error("边下边存流读取失败（第\(retries, privacy: .public)次）: \(error.localizedDescription, privacy: .public)")
                guard retries <= 4, !clientDisconnected(client) else { break }
                Thread.sleep(forTimeInterval: Double(retries) * 0.5)
                if current.isChannelRetired,
                   let rebuilt = rebuildSessionSource(for: current.fileURL, replacing: current) {
                    let old = current
                    current = rebuilt
                    old.connectionClosed()
                    current.connectionOpened()
                    lock.lock()
                    if (routes[token] as? LoopbackStreamSource) === old {
                        routes[token] = rebuilt
                    }
                    lock.unlock()
                }
            }
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var headerData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while headerData.count < 16384 {
            let n = recv(client, &buf, buf.count, 0)
            if n <= 0 { return }
            headerData.append(buf, count: n)
            if headerData.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        guard let req = String(data: headerData, encoding: .utf8) else { return }
        let lines = req.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return }
        let isHead = parts[0].uppercased() == "HEAD"
        guard let route = routeForRequest(target: String(parts[1])) else {
            _ = sendAll(client, Array("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }

        let filePath: String
        if let source = route as? LoopbackStreamSource {
            var effective = source
            if effective.isChannelRetired,
               let rebuilt = rebuildSessionSource(for: effective.fileURL, replacing: effective) {
                effective = rebuilt
            }
            if !effective.isChannelRetired {
                serveSource(client, source: effective, lines: lines, isHead: isHead)
                return
            }
            filePath = effective.fileURL.path
        } else {
            guard let path = route as? String else { return }
            filePath = path
        }
        let path = filePath

        let fd = open(path, O_RDONLY)
        guard fd >= 0 else {
            _ = sendAll(client, Array("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return }
        let size = Int64(st.st_size)

        var start: Int64 = 0
        var end: Int64 = max(size - 1, 0)
        var isRange = false
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            guard kv.count == 2, kv[0].lowercased() == "range" else { continue }
            let val = kv[1].trimmingCharacters(in: .whitespaces)
            guard val.hasPrefix("bytes=") else { continue }
            let nums = val.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard let s = nums.first.flatMap({ Int64($0) }), s >= 0 else { continue }
            start = s
            if nums.count > 1, let e = Int64(nums[1]) { end = e }
            isRange = true
        }
        if start >= size || end < start {
            let h = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = sendAll(client, Array(h.utf8))
            return
        }
        end = min(end, size - 1)
        let length = end - start + 1
        let ext = (path as NSString).pathExtension.lowercased()
        let mime = ["mp4", "m4v", "mov"].contains(ext) ? "video/mp4" : "video/x-matroska"
        var header = "HTTP/1.1 \(isRange ? 206 : 200) \(isRange ? "Partial Content" : "OK")\r\n"
        header += "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\n"
        if isRange { header += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        header += "Connection: close\r\n\r\n"
        guard sendAll(client, Array(header.utf8)) else { return }
        if isHead { return }

        var offset = start
        var remaining = length
        let chunkSize = 512 * 1024
        let readBuf = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 1)
        defer { readBuf.deallocate() }
        while remaining > 0 {
            let want = Int(min(Int64(chunkSize), remaining))
            let n = pread(fd, readBuf, want, offset)
            guard n > 0 else { break }
            guard sendRaw(client, readBuf, n) else { break }
            offset += Int64(n)
            remaining -= Int64(n)
        }
    }

    private func clientDisconnected(_ client: Int32) -> Bool {
        var pfd = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
        let r = poll(&pfd, 1, 0)
        if r <= 0 { return false }
        guard pfd.revents & (Int16(POLLIN) | Int16(POLLHUP) | Int16(POLLERR)) != 0 else { return false }
        var byte: UInt8 = 0
        let n = recv(client, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT))
        if n == 0 { return true }
        if n < 0 {
            let e = errno
            return !(e == EAGAIN || e == EWOULDBLOCK)
        }
        return false
    }

    private func sendRaw(_ client: Int32, _ base: UnsafeRawPointer, _ count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let n = send(client, base.advanced(by: sent), count - sent, 0)
            if n <= 0 { return false }
            sent += n
        }
        return true
    }

    private func sendAll(_ client: Int32, _ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return sendRaw(client, base, raw.count)
        }
    }
}

// MARK: - 入口

UserDefaults.standard.set(true, forKey: "ApplePersistenceIgnoreState")

if CommandLine.arguments.count > 1, !CommandLine.arguments.contains("--snapshot-settings") {
    runCLI(CommandLine.arguments)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
