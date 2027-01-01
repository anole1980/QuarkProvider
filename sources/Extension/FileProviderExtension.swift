import AppKit
import Foundation
import FileProvider
import QuickLookThumbnailing
import UniformTypeIdentifiers
import os

@objc(FileProviderExtension)
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction, NSFileProviderServicing {
    private let cacheActionSourcesLock = NSLock()
    private var cacheActionSources: [String: CacheActionsServiceSource] = [:]
    static let log = Logger(subsystem: "com.guobin.quarkpan", category: "ext")

    private let domain: NSFileProviderDomain
    let accountID: String
    let itemID: ItemID
    private let ipc: CancelIPC
    let partialRegistry: PartialFetchRegistry
    private let sync: DomainSharedState
    private var didInvalidateInstance = false

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        AccountStore.ensureLegacyMigration()
        let all = AccountStore.loadAccounts()
        let matched = AccountStore.account(forDomainID: domain.identifier.rawValue)
            ?? (domain.identifier.rawValue.hasPrefix(AccountStore.domainIDPrefix) ? all.first(where: { $0.id == AccountStore.defaultAccountID }) ?? all.first : nil)
        let aid = matched?.id ?? AccountStore.defaultAccountID
        self.accountID = aid
        let dKey = domain.identifier.rawValue
        DomainSharedState.registryLock.lock()
        let s: DomainSharedState
        if let existing = DomainSharedState.registry[dKey] {
            s = existing
        } else {
            s = DomainSharedState(itemID: ItemID(
                directory: URL(fileURLWithPath: SharedConfig.accountDir(aid), isDirectory: true),
                legacyMirrorDirectory: aid == AccountStore.defaultAccountID ? URL(fileURLWithPath: SharedConfig.appSupportDir, isDirectory: true) : nil))
            DomainSharedState.registry[dKey] = s
        }
        s.liveCount += 1
        DomainSharedState.registryLock.unlock()
        self.sync = s
        self.itemID = s.itemID
        self.partialRegistry = s.partialRegistry
        self.ipc = CancelIPC(accountID: aid)
        super.init()
        startCancelWatcher(fromEnd: true)
        startRefreshWatcher()
        loadTrackedDirectoryRecords()
        startDirectoryAutoRefresh()
        Task { self.warmUpWorkingSet() }
    }

    func invalidate() {
        storeClient(nil)
        cancelWatchSource?.cancel()
        cancelWatchSource = nil
        refreshWatchSource?.cancel()
        refreshWatchSource = nil
        sync.lock.lock()
        if didInvalidateInstance {
            sync.lock.unlock()
            return
        }
        didInvalidateInstance = true
        sync.liveCount = max(0, sync.liveCount - 1)
        let isLast = sync.liveCount == 0
        let task = isLast ? dirRefreshTask : nil
        if isLast {
            dirRefreshTask = nil
            dirRefreshTaskID = nil
        }
        sync.lock.unlock()
        task?.cancel()
        if isLast {
            partialRegistry.cancelAll()
            inFlightLock.lock()
            let inflight = Array(inFlightDownloads.values)
            inFlightDownloads.removeAll()
            inFlightLock.unlock()
            for entry in inflight {
                entry.progress?.cancel()
                entry.task.cancel()
            }
        }
    }

    // MARK: - 状态

    private var settings: ProviderSettings { ProviderSettingsStore.settings(forAccountID: accountID) }

    /// 本账号独立的 TV Token 客户端（读取 accounts/<id>/tvstate.json；默认账号同步镜像旧根 tvstate.json）
    lazy var accountTVClient: QuarkTVClient = {
        let aid = accountID
        let legacyRootTV = SharedConfig.appSupportDir + "/tvstate.json"
        return QuarkTVClient(statePath: SharedConfig.accountDir(aid) + "/tvstate.json",
                             extraSyncPaths: aid == AccountStore.defaultAccountID ? [legacyRootTV] : [])
    }()

    lazy var partialFetcher: QuarkPartialFetcher = {
        let aid = accountID
        return QuarkPartialFetcher(
            tv: accountTVClient,
            configProvider: { SharedConfig.load(accountID: aid) },
            settingsProvider: { ProviderSettingsStore.settings(forAccountID: aid) })
    }()

    private var client: QuarkClient?
    private let clientLock = NSLock()
    private var loadedConfigModDate: Date?
    private var lastConfigMtimeCheckAt: Date = .distantPast
    private var cache: [String: QuarkEntry] = [:] // 远端路径 -> 元数据
    private var cacheLock = NSLock()

    // 在途下载跟踪：cancelRequest 按条目取消对应传输
    private struct InFlightDownload {
        let id: UUID
        let task: Task<Void, Never>
        let progress: Progress?
        let path: String?
    }
    private var inFlightDownloads: [NSFileProviderItemIdentifier: InFlightDownload] {
        get { sync.inFlightDownloads }
        set { sync.inFlightDownloads = newValue }
    }
    private var inFlightLock: NSLock { sync.inFlightLock }
    private var cancelWatchSource: DispatchSourceFileSystemObject?
    private var cancelFileOffset = 0
    private var cancelWatchIno: UInt64 = 0
    private var refreshWatchSource: DispatchSourceFileSystemObject?
    private var refreshFileOffset = 0
    private var refreshWatchIno: UInt64 = 0
    private var refreshSeenLock: NSLock { sync.refreshSeenLock }
    private var refreshSeenIDs: [String] {
        get { sync.refreshSeenIDs }
        set { sync.refreshSeenIDs = newValue }
    }
    private var dirLastRemoteCheckAt: [NSFileProviderItemIdentifier: Date] {
        get { sync.dirLastRemoteCheckAt }
        set { sync.dirLastRemoteCheckAt = newValue }
    }

    private func unregisterDownload(for identifier: NSFileProviderItemIdentifier, id: UUID) {
        inFlightLock.lock()
        if let current = inFlightDownloads[identifier], current.id == id {
            inFlightDownloads.removeValue(forKey: identifier)
        }
        inFlightLock.unlock()
        publishInflight()
    }

    /// 把在途下载清单发布到扩展容器，供宿主服务菜单匹配。
    /// 夸克单卷挂载直接映射网盘根：display 用远端路径本身（恒等）
    private func publishInflight() {
        inFlightLock.lock()
        let paths = inFlightDownloads.values.compactMap { $0.path }
        inFlightLock.unlock()
        let entries = paths.map { CancelIPC.InflightEntry(display: $0, remote: $0) }
        ipc.writeInflight(entries)
    }

    /// 远端路径 → 挂载点内相对路径：夸克挂载无改名/消歧，恒等返回
    private func displayPath(for remotePath: String) -> String? {
        remotePath
    }

    /// 监听本账号的取消指令文件；首次启动 offset 取文件末尾，绝不重放历史取消行
    private func startCancelWatcher(fromEnd: Bool = false) {
        let fm = FileManager.default
        try? fm.createDirectory(at: ipc.dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: ipc.requestsURL.path) {
            fm.createFile(atPath: ipc.requestsURL.path, contents: nil)
        }
        if let attrs = try? fm.attributesOfItem(atPath: ipc.requestsURL.path) {
            cancelWatchIno = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            cancelFileOffset = fromEnd ? ((attrs[.size] as? NSNumber)?.intValue ?? 0) : 0
        }
        let fd = open(ipc.requestsURL.path, O_RDONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename],
            queue: DispatchQueue(label: "com.guobin.quarkpan.cancelwatch"))
        src.setEventHandler { [weak self] in self?.drainCancelRequests() }
        src.setCancelHandler { close(fd) }
        src.resume()
        cancelWatchSource = src
    }

    private func drainCancelRequests() {
        // inode 校验：文件被删除重建则重挂 watcher（否则旧 fd 收不到新文件事件）
        let ino = ((try? FileManager.default.attributesOfItem(atPath: ipc.requestsURL.path))
            .map { ($0[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0 }) ?? 0
        if ino != cancelWatchIno {
            cancelWatchSource?.cancel()
            cancelWatchSource = nil
            cancelFileOffset = 0
            startCancelWatcher()
        }
        let (displays, newOffset) = ipc.readCancelRequests(offset: cancelFileOffset)
        cancelFileOffset = newOffset
        guard !displays.isEmpty else { return }
        cancelInflight(matchingDisplay: displays)
    }

    private func startRefreshWatcher() {
        let fm = FileManager.default
        try? fm.createDirectory(at: ipc.dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: ipc.refreshRequestsURL.path) {
            fm.createFile(atPath: ipc.refreshRequestsURL.path, contents: nil)
        }
        if let attrs = try? fm.attributesOfItem(atPath: ipc.refreshRequestsURL.path) {
            refreshWatchIno = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }
        refreshFileOffset = 0
        let fd = open(ipc.refreshRequestsURL.path, O_RDONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename],
            queue: DispatchQueue(label: "com.guobin.quarkpan.refreshwatch"))
        src.setEventHandler { [weak self] in self?.drainRefreshRequests() }
        src.setCancelHandler { close(fd) }
        src.resume()
        refreshWatchSource = src
        drainRefreshRequests()
    }

    private func drainRefreshRequests() {
        guard refreshWatchSource != nil else { return }
        let ino = ((try? FileManager.default.attributesOfItem(atPath: ipc.refreshRequestsURL.path))
            .map { ($0[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0 }) ?? 0
        if ino != refreshWatchIno {
            refreshWatchSource?.cancel()
            refreshWatchSource = nil
            refreshFileOffset = 0
            startRefreshWatcher()
            return
        }
        let (reqs, newOffset) = ipc.readRefreshRequests(offset: refreshFileOffset)
        refreshFileOffset = newOffset
        let now = Date().timeIntervalSince1970
        for req in reqs {
            refreshSeenLock.lock()
            let dup = refreshSeenIDs.contains(req.id)
            if !dup {
                refreshSeenIDs.append(req.id)
                if refreshSeenIDs.count > 128 { refreshSeenIDs.removeFirst(refreshSeenIDs.count - 128) }
            }
            refreshSeenLock.unlock()
            if !dup && now - req.ts <= 60 { Task { await self.handleRefreshRequest(req) } }
        }
    }

    private func handleRefreshRequest(_ req: CancelIPC.RefreshRequest) async {
        var targets: [(String, NSFileProviderItemIdentifier)] = []
        if req.target == nil || req.target?.isEmpty == true || req.target == "root" {
            targets = [("夸克根目录", .rootContainer)]
        } else if let raw = req.target {
            let rel: String
            if let range = raw.range(of: "/Library/CloudStorage/") {
                let tail = String(raw[range.upperBound...])
                let firstComp = tail.split(separator: "/", maxSplits: 1).first.map(String.init) ?? tail
                let map = AccountStore.loadMountMap()
                let myEntry = map.first(where: { $0.domainID == domain.identifier.rawValue })
                    ?? map.first(where: { $0.accountID == accountID })
                var mountFolderNames: Set<String> = [domain.displayName, "夸克网盘-" + domain.displayName, "QuarkPan-" + domain.displayName]
                if let e = myEntry {
                    let base = e.mountPath.hasSuffix("/") ? String(e.mountPath.dropLast()) : e.mountPath
                    mountFolderNames.insert(e.displayName)
                    mountFolderNames.insert("夸克网盘-" + e.displayName)
                    mountFolderNames.insert("QuarkPan-" + e.displayName)
                    mountFolderNames.insert(URL(fileURLWithPath: base).lastPathComponent)
                    if raw == base {
                        rel = ""
                    } else if raw.hasPrefix(base + "/") {
                        rel = String(raw.dropFirst(base.count + 1))
                    } else {
                        rel = tail.components(separatedBy: "/").dropFirst().joined(separator: "/")
                    }
                } else {
                    rel = tail.components(separatedBy: "/").dropFirst().joined(separator: "/")
                }
                // 若挂载目录名属于另一个已映射账号且不属于本域，忽略跨账号请求
                let otherMounts = Set(map.filter { $0.accountID != accountID }.map { URL(fileURLWithPath: $0.mountPath).lastPathComponent })
                if otherMounts.contains(firstComp) && !mountFolderNames.contains(firstComp) {
                    Self.log.info("忽略其他挂载路径的刷新请求: \(firstComp, privacy: .public)")
                    ipc.writeRefreshResponse(CancelIPC.RefreshResponse(id: req.id, ok: false, summary: "目标路径属于其他挂载，已忽略"))
                    return
                }
            } else {
                rel = raw
            }
            let remote = rel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if remote.isEmpty {
                targets = [("夸克根目录", .rootContainer)]
            } else {
                targets = [(remote, itemID.encode(remote))]
            }
        } else {
            targets = [("夸克根目录", .rootContainer)]
        }

        var okCount = 0
        var totalItems = 0
        var errors: [String] = []
        for (label, cid) in targets where cid != .trashContainer {
            do {
                let items = try await enumerate(containerID: cid)
                dirLock.lock()
                dirLastRemoteCheckAt[cid] = Date()
                dirLock.unlock()
                signalWorkingSet()
                signalDirectoryEnumerator(for: cid)
                okCount += 1
                totalItems += items.count
                Self.log.info("手动刷新目录完成 \(label, privacy: .public) \(items.count, privacy: .public) 项")
            } catch {
                errors.append("\(label): \(error.localizedDescription)")
            }
        }
        let ok = errors.isEmpty && okCount > 0
        let summary: String
        if ok {
            summary = targets.count == 1
                ? "已刷新 \(targets[0].0)（共 \(totalItems) 项）"
                : "已刷新 \(okCount) 个目录（共 \(totalItems) 项）"
        } else {
            summary = "刷新部分/全部失败（成功 \(okCount)/\(targets.count)）：" + errors.prefix(3).joined(separator: "; ")
        }
        ipc.writeRefreshResponse(CancelIPC.RefreshResponse(id: req.id, ok: ok, summary: summary))
    }

    /// enumerateChanges 增量对账前的节流远端核对
    func reconcileChangesRemotely(containerID: NSFileProviderItemIdentifier) async {
        guard containerID != .workingSet, containerID != .trashContainer,
              trashedRecord(forKey: containerID.rawValue) == nil else { return }
        let cooldown = settings.manualRefreshCooldownSec
        guard cooldown > 0 else { return }
        dirLock.lock()
        let now = Date()
        if let last = dirLastRemoteCheckAt[containerID], now.timeIntervalSince(last) < TimeInterval(cooldown) {
            dirLock.unlock()
            return
        }
        dirLastRemoteCheckAt[containerID] = now
        dirLock.unlock()
        guard let (entries, items) = try? await loadContainer(containerID: containerID) else { return }
        await ensureConnectedToWorkingSet(containerID: containerID)
        recordDirectorySnapshot(containerID: containerID, entries: entries, items: items, fromPoll: true)
    }

    /// 按远端路径取消在途下载（宿主服务菜单"取消下载"入口）
    private func cancelInflight(matchingDisplay displays: [String]) {
        inFlightLock.lock()
        let hits = inFlightDownloads.filter { entry in
            guard let p = entry.value.path else { return false }
            return displays.contains(displayPath(for: p) ?? "\u{0}")
        }
        hits.forEach { inFlightDownloads.removeValue(forKey: $0.key) }
        inFlightLock.unlock()
        for (_, entry) in hits {
            Self.log.info("服务菜单取消下载 \(entry.path ?? "?", privacy: .public)")
            entry.progress?.cancel()
            entry.task.cancel()
        }
        partialRegistry.cancelPaths(hits.compactMap { $0.value.path })
        publishInflight()
    }

    private func peekClient() -> QuarkClient? {
        clientLock.lock(); defer { clientLock.unlock() }
        return client
    }

    private func storeClient(_ c: QuarkClient?) {
        clientLock.lock(); client = c; clientLock.unlock()
    }

    private func currentConfigModDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: SharedConfig.configPath(accountID: accountID)))?[.modificationDate] as? Date
    }

    /// Cookie / settings 热加载：每 2 秒节流检查本账号 config.json mtime，变更则丢弃缓存的 QuarkClient
    private func reloadClientIfConfigChanged() {
        let now = Date()
        clientLock.lock()
        defer { clientLock.unlock() }
        if now.timeIntervalSince(lastConfigMtimeCheckAt) < 2 { return }
        lastConfigMtimeCheckAt = now
        let mtime = currentConfigModDate()
        if loadedConfigModDate == nil {
            loadedConfigModDate = mtime
            return
        }
        if mtime != loadedConfigModDate {
            loadedConfigModDate = mtime
            client = nil
            ProviderSettingsStore.invalidate()
            Self.log.info("检测到本账号 config.json 变更，下次请求自动重建 QuarkClient")
        }
    }

    private func ensureClient() async throws -> QuarkClient {
        reloadClientIfConfigChanged()
        if let client = peekClient() { return client }

        guard let config = SharedConfig.load(accountID: accountID) else {
            throw QuarkErrors.notAuthenticated()
        }
        let c = QuarkClient(config: config)
        storeClient(c)
        return c
    }

    private func withClient<T>(_ body: (QuarkClient) async throws -> T) async throws -> T {
        let c = try await ensureClient()
        do {
            return try await body(c)
        } catch let e as QuarkError where e.isSessionError {
            // Cookie 失效无法程序化续期：重置客户端，下次重新加载配置
            storeClient(nil)
            let c2 = try await ensureClient()
            return try await body(c2)
        }
    }

    // MARK: - 缓存

    func cachedItem(for identifier: NSFileProviderItemIdentifier) throws -> NSFileProviderItem {
        if identifier == .rootContainer {
            return QuarkItem(identifier: .rootContainer, remotePath: nil,
                             name: domain.displayName, parentID: .rootContainer,
                             isDirectory: true, size: 0, mtime: Date(timeIntervalSince1970: 0))
        }
        if identifier == .trashContainer {
            return QuarkItem(identifier: .trashContainer, remotePath: nil,
                             name: "回收站", parentID: .trashContainer,
                             isDirectory: true, size: 0, mtime: Date(timeIntervalSince1970: 0))
        }
        if let t = trashedRecord(forKey: identifier.rawValue) {
            let pid = t.parentID.map(NSFileProviderItemIdentifier.init(rawValue:)) ?? .trashContainer
            return QuarkItem(identifier: identifier, remotePath: t.path, name: t.name,
                             parentID: pid, isDirectory: t.isDirectory,
                             size: t.size, mtime: Date(timeIntervalSince1970: t.mtime), pinStore: itemID.pinStore)
        }
        guard let path = itemID.decode(identifier) else { throw QuarkErrors.noSuchItem() }
        let parent = ItemID.parentPath(of: path).map(itemID.encode) ?? .rootContainer
        if let e = entry(for: path) {
            return QuarkItem(entry: e, parent: parent, itemID: itemID)
        }
        return QuarkItem.placeholder(path: path, itemID: itemID)
    }

    private func entry(for path: String) -> QuarkEntry? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cache[path]
    }

    private func insert(_ e: QuarkEntry) {
        cacheLock.lock(); cache[e.path] = e; cacheLock.unlock()
    }

    private func remove(path: String) {
        cacheLock.lock(); cache.removeValue(forKey: path); cacheLock.unlock()
        workingSetRemove(path: path)
    }

    /// 枚举目录（供 enumerator 调用）
    func enumerate(containerID: NSFileProviderItemIdentifier) async throws -> [QuarkItem] {
        let (entries, items) = try await loadContainer(containerID: containerID)
        if containerID != .trashContainer && trashedRecord(forKey: containerID.rawValue) == nil {
            await ensureConnectedToWorkingSet(containerID: containerID)
            recordDirectorySnapshot(containerID: containerID, entries: entries, items: items, fromPoll: false)
        }
        return items
    }

    private static func dedupeEntries(_ entries: [QuarkEntry]) -> [QuarkEntry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.path).inserted }
    }

    private func loadContainer(containerID: NSFileProviderItemIdentifier) async throws -> ([QuarkEntry], [QuarkItem]) {
        let c = try await ensureClient()
        do {
            if containerID == .rootContainer {
                let entries = Self.dedupeEntries(try await c.list(nil))
                entries.forEach(insert)
                return (entries, entries.map { QuarkItem(entry: $0, parent: .rootContainer, itemID: itemID) })
            }
            if containerID == .trashContainer {
                // 顶层废纸篓条目由后台轮询同步进 trashed-items.json 与工作集
                let items = trashedChildren(of: NSFileProviderItemIdentifier.trashContainer.rawValue)
                let entries = items.map {
                    QuarkEntry(name: $0.name, path: $0.remotePath ?? $0.name, fid: "",
                               isDirectory: $0.isDirectory, size: $0.byteSize,
                               mtime: $0.modified, thumbnailURL: nil)
                }
                return (entries, items)
            }
            if trashedRecord(forKey: containerID.rawValue)?.isDirectory == true {
                // 废纸篓内的已删目录：原路径在网盘已不存在，直接从本地记录的子树返回子项
                let items = trashedChildren(of: containerID.rawValue)
                let entries = items.map {
                    QuarkEntry(name: $0.name, path: $0.remotePath ?? $0.name, fid: "",
                               isDirectory: $0.isDirectory, size: $0.byteSize,
                               mtime: $0.modified, thumbnailURL: nil)
                }
                return (entries, items)
            }
            guard let path = itemID.decode(containerID) else { throw QuarkErrors.noSuchItem() }
            var entries = Self.dedupeEntries(try await c.list(path))
            if entries.isEmpty {
                // 夸克对不存在的 pdir_fid 也返回 200 + 空列表；若本地此前知道它有子项，
                // 清 fid 缓存强制从父目录重新解析，区分“真空目录”与“已删除/已改名目录”
                let needsVerify: Bool
                dirLock.lock()
                let oldCount = dirStates[containerID]?.idToPath.count ?? 0
                dirLock.unlock()
                wsLock.lock()
                let wsChild = wsStore.values.contains { $0.parentItemIdentifier == containerID }
                wsLock.unlock()
                needsVerify = oldCount > 0 || wsChild
                if needsVerify {
                    c.invalidateFidCache(path)
                    entries = Self.dedupeEntries(try await c.list(path))
                }
            }
            entries.forEach(insert)
            return (entries, entries.map { QuarkItem(entry: $0, parent: containerID, itemID: itemID) })
        } catch let e as QuarkError where e.isSessionError {
            storeClient(nil)
            throw QuarkErrors.serverUnreachable(e.localizedDescription)
        } catch let e as QuarkError where e.isNotFound {
            handleMissingContainer(containerID: containerID)
            throw QuarkErrors.noSuchItem()
        }
    }

    /// 远端目录确认已不存在（或被改名）：清理本地缓存、追踪记录，并将整棵子树（含目录本身）从工作集删除
    private func handleMissingContainer(containerID: NSFileProviderItemIdentifier) {
        guard containerID != .rootContainer, containerID != .trashContainer,
              containerID != .workingSet, let path = itemID.decode(containerID) else { return }
        if trashedRecord(forKey: containerID.rawValue) != nil {
            // 目录已进废纸篓：仅退出远端目录轮询追踪，保留其在废纸篓里的子树
            dirLock.lock()
            dirStates.removeValue(forKey: containerID)
            dirLastRemoteCheckAt.removeValue(forKey: containerID)
            dirLock.unlock()
            saveTrackedDirectoryRecords()
            return
        }
        cacheLock.lock()
        let prefix = path + "/"
        for k in cache.keys where k == path || k.hasPrefix(prefix) { cache.removeValue(forKey: k) }
        cacheLock.unlock()

        dirLock.lock()
        let deadCIDs = dirStates.keys.filter { cid in
            if cid == containerID { return true }
            guard let p = itemID.decode(cid) else { return false }
            return p == path || p.hasPrefix(prefix)
        }
        for cid in deadCIDs {
            dirStates.removeValue(forKey: cid)
            dirLastRemoteCheckAt.removeValue(forKey: cid)
        }
        dirLock.unlock()
        saveTrackedDirectoryRecords()

        applyWorkingSetChanges(removingPaths: [path], upserting: [])
        Self.log.info("远端目录已不存在，清理工作集子树 \(path, privacy: .public)")
    }

    // MARK: - NSFileProviderReplicatedExtension

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier,
                    request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        return QuarkEnumerator(containerItemIdentifier: containerItemIdentifier, provider: self)
    }

    func item(for identifier: NSFileProviderItemIdentifier,
              request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress()
        Task {
            do {
                let item = try await resolveItem(identifier)
                completionHandler(item, nil)
            } catch {
                completionHandler(nil, QuarkErrors.map(error))
            }
        }
        return progress
    }

    func resolveItem(_ identifier: NSFileProviderItemIdentifier) async throws -> NSFileProviderItem {
        if identifier == .rootContainer || identifier == .trashContainer {
            return try cachedItem(for: identifier)
        }
        // 废纸篓内条目在原网盘路径已不存在，不能回退枚举旧父目录（找不到会抛 noSuchItem 被系统移出废纸篓）
        if trashedRecord(forKey: identifier.rawValue) != nil {
            return try cachedItem(for: identifier)
        }
        guard let path = itemID.decode(identifier) else { throw QuarkErrors.noSuchItem() }
        if entry(for: path) == nil {
            // 缓存未命中：通过父目录枚举刷新
            let parentPath = ItemID.parentPath(of: path)
            let c = try await ensureClient()
            if let parentPath {
                for e in (try? await c.list(parentPath)) ?? [] { self.insert(e) }
            } else {
                for e in (try? await c.list(nil)) ?? [] { self.insert(e) }
            }
            if entry(for: path) == nil { throw QuarkErrors.noSuchItem(path) }
        }
        var item = try cachedItem(for: identifier)
        // 存量被污染元数据（如历史上 modifyItem 误写入根目录 "/" 的 736 字节或 0/1 版本）自愈
        if let q = item as? QuarkItem, !q.isDirectory,
           (q.byteSize == 736 && Int(q.modified.timeIntervalSince1970) == 1796971340)
            || (q.byteSize == 0 && q.modified.timeIntervalSince1970 <= 1) {
            let c = try await ensureClient()
            if let fixed = await healStaleSize(item: q, path: path, client: c) { item = fixed }
        }
        return item
    }

    /// 元数据自愈：错误页/大小不符导致元数据钉死时，比对网盘真实属性并修正（同时写回本地缓存）。
    private func healStaleSize(item: QuarkItem, path: String, client: QuarkClient) async -> QuarkItem? {
        guard !item.isDirectory else { return nil }
        // placeholder 条目（cache 未命中兜底：size=0 + epoch 时间）也算待修复
        let isPlaceholder = item.byteSize == 0 && item.modified.timeIntervalSince1970 <= 1
        guard isPlaceholder || item.byteSize > 0 else { return nil }
        let parentPath = ItemID.parentPath(of: path)
        // parentPath 为 nil 即根目录条目，list(nil) 本身就是根枚举
        let entries = (try? await client.list(parentPath)) ?? []
        guard let truth = entries.first(where: { $0.path == path }) else { return nil }
        guard isPlaceholder || truth.size != item.byteSize else { return nil }
        Self.log.warning("元数据自愈 \(path, privacy: .public): \(item.byteSize, privacy: .public) → \(truth.size, privacy: .public)")
        let entry = QuarkEntry(name: item.name, path: path, fid: truth.fid,
                               isDirectory: false, size: truth.size, mtime: truth.mtime,
                               thumbnailURL: truth.thumbnailURL)
        insert(entry)
        return QuarkItem(identifier: item.itemIdentifier, remotePath: path,
                         name: item.name, parentID: item.parentID,
                         isDirectory: item.isDirectory, size: truth.size, mtime: truth.mtime,
                         pinStore: itemID.pinStore)
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier,
                       version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        guard let path = itemID.decode(itemIdentifier) else {
            completionHandler(nil, nil, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue))
            return Progress()
        }
        let progress = Progress(totalUnitCount: 100)
        let inflightId = UUID()
        let task = Task {
            defer { unregisterDownload(for: itemIdentifier, id: inflightId) }
            var tmpURL: URL?
            do {
                // 先解析真实元数据（cache miss 时枚举父目录），绝不向系统回传 placeholder
                let resolved = try await resolveItem(itemIdentifier)
                guard var baseItem = resolved as? QuarkItem, !baseItem.isDirectory else {
                    throw QuarkErrors.noSuchItem(path)
                }
                if let c0 = try? await ensureClient(),
                   let healed = await healStaleSize(item: baseItem, path: path, client: c0) {
                    baseItem = healed
                }
                let tmpDir = try NSFileProviderManager(for: domain)!.temporaryDirectoryURL()
                let outURL = tmpDir.appendingPathComponent(UUID().uuidString)
                tmpURL = outURL
                Self.log.info("全量下载 \(path, privacy: .public) size=\(baseItem.byteSize, privacy: .public)")
                let realSize = try await partialFetcher.fullDownload(
                    path: path, to: outURL, expectedSize: baseItem.byteSize, progress: progress)
                // 用真实大小写回 cache（保留远端 mtime），保证返回 item 与后续 cachedItem 的 itemVersion 一致
                let existing = entry(for: path)
                let mtime = (existing?.mtime.timeIntervalSince1970 ?? 0) > 0
                    ? existing!.mtime : baseItem.modified
                let healedEntry = QuarkEntry(name: baseItem.name, path: path, fid: existing?.fid ?? "",
                                             isDirectory: false, size: realSize,
                                             mtime: mtime, thumbnailURL: existing?.thumbnailURL)
                insert(healedEntry)
                tmpURL = nil // 交给系统消费
                completionHandler(outURL, QuarkItem(entry: healedEntry, parent: baseItem.parentID, itemID: itemID), nil)
            } catch {
                if let tmpURL { try? FileManager.default.removeItem(at: tmpURL) }
                // 取消类错误必须翻译成 NSUserCancelledError 回传；其余只回系统支持的 fileprovider 错误域
                if Task.isCancelled || error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    completionHandler(nil, nil, NSError(domain: NSCocoaErrorDomain,
                                                        code: NSUserCancelledError))
                    return
                }
                Self.log.error("全量下载失败 \(path, privacy: .public): \(String(describing: error), privacy: .public)")
                completionHandler(nil, nil, NSError(domain: NSFileProviderErrorDomain,
                                                    code: NSFileProviderError.serverUnreachable.rawValue))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        inFlightLock.lock(); inFlightDownloads[itemIdentifier] = InFlightDownload(id: inflightId, task: task, progress: progress, path: path); inFlightLock.unlock()
        publishInflight()
        return progress
    }

    /// 用户在 Finder 中取消物化时由系统调用，中断该条目在途的网络传输
    func cancelRequest(forItemIdentifier itemIdentifier: NSFileProviderItemIdentifier,
                       completionHandler: @escaping () -> Void) {
        inFlightLock.lock()
        let inflight = inFlightDownloads[itemIdentifier]
        inFlightDownloads.removeValue(forKey: itemIdentifier)
        inFlightLock.unlock()
        partialRegistry.cancelItem(itemIdentifier)
        guard let inflight else {
            Self.log.info("取消请求 \(itemIdentifier.rawValue, privacy: .public)：无在途下载")
            completionHandler()
            return
        }
        Self.log.info("取消下载 \(itemIdentifier.rawValue, privacy: .public)")
        // progress.cancel() 触发底层取消检查（中断下载循环）
        inflight.progress?.cancel()
        inflight.task.cancel()
        publishInflight()
        completionHandler()
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem,
                    fields: NSFileProviderItemFields,
                    contents url: URL?,
                    options: NSFileProviderCreateItemOptions,
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress()
        Task {
            do {
                let parentPath = try parentRemotePath(of: itemTemplate.parentItemIdentifier)
                let name = itemTemplate.filename
                let destPath = parentPath.isEmpty ? name : "\(parentPath)/\(name)"
                Self.log.info("createItem name=\(name, privacy: .public) fields=\(fields.rawValue, privacy: .public) opts=\(options.rawValue, privacy: .public) id=\(itemTemplate.itemIdentifier.rawValue, privacy: .public)")

                let c = try await ensureClient()
                // 同名已存在时优先幂等复用，避免系统重试（.mayAlreadyExist）重复 mkdir/上传
                let existing = (try? await c.list(parentPath.isEmpty ? nil : parentPath))?
                    .first(where: { $0.name == name })

                let isFolderCreate = fields.contains(.parentItemIdentifier) && url == nil && !fields.contains(.contents)
                if isFolderCreate {
                    if existing == nil {
                        try await c.mkdir(destPath)
                    }
                } else if let url {
                    let localAttr = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let localSize = (localAttr?[.size] as? NSNumber)?.int64Value ?? -1
                    let alreadyUploaded = existing.map { !$0.isDirectory && localSize >= 0 && $0.size == localSize } ?? false
                    if !alreadyUploaded {
                        try await c.upload(localURL: url, destPath: destPath)
                    }
                } else {
                    throw QuarkErrors.serverUnreachable("创建条目缺少内容")
                }

                let listed = (try? await c.list(parentPath.isEmpty ? nil : parentPath))?
                    .first(where: { $0.name == name })
                let attr = url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
                let entry = listed ?? QuarkEntry(name: name, path: destPath, fid: "",
                                       isDirectory: url == nil,
                                       size: url == nil ? 0 : ((attr?[.size] as? NSNumber)?.int64Value ?? 0),
                                       mtime: (attr?[.modificationDate] as? Date) ?? Date(),
                                       thumbnailURL: nil)
                insert(entry)
                let parentID = itemTemplate.parentItemIdentifier == .rootContainer
                    ? NSFileProviderItemIdentifier.rootContainer
                    : itemTemplate.parentItemIdentifier
                let newItem = QuarkItem(entry: entry, parent: parentID, itemID: itemID)
                feedWorkingSet([newItem])
                completionHandler(newItem, [], false, nil)
            } catch {
                Self.log.error("createItem 失败 \(itemTemplate.filename, privacy: .public): \(error.localizedDescription, privacy: .public)")
                completionHandler(nil, [], false, QuarkErrors.map(error))
            }
        }
        return progress
    }

    func modifyItem(_ item: NSFileProviderItem,
                    baseVersion: NSFileProviderItemVersion,
                    changedFields fields: NSFileProviderItemFields,
                    contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions,
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress()
        Task {
            do {
                if let t = trashedRecord(forKey: item.itemIdentifier.rawValue) {
                    if item.parentItemIdentifier != .trashContainer,
                       fields.contains(.parentItemIdentifier) {
                        // 从废纸篓移出（放回原处/拖到网盘目录）→ 调夸克回收站恢复接口
                        let restored = try await restoreTrashedItem(item: item, record: t)
                        completionHandler(restored, [], false, nil)
                    } else {
                        // 废纸篓内条目的原路径在网盘已不存在，纯元数据变更不触碰网盘
                        completionHandler(try cachedItem(for: item.itemIdentifier), [], false, nil)
                    }
                    return
                }
                guard let oldPath = itemID.decode(item.itemIdentifier) else {
                    throw QuarkErrors.noSuchItem()
                }
                let c = try await ensureClient()
                // 缓存未命中（如扩展刚重启后首个 modifyItem）先枚举父目录补齐真实条目，
                // 防止回退到 0 字节版本触发系统 content:snap 整文件物化
                if entry(for: oldPath) == nil {
                    let parent = (oldPath as NSString).deletingLastPathComponent
                    if let listed = try? await c.list(parent.isEmpty ? nil : parent) {
                        for e in listed { self.insert(e) }
                    }
                }
                let oldEntry = entry(for: oldPath)
                let qItem = item as? QuarkItem
                let proxySize = (item.documentSize ?? nil)?.int64Value
                let proxyMtime = item.contentModificationDate ?? nil
                let isDir = oldEntry?.isDirectory ?? qItem?.isDirectory ?? false

                // 移入废纸篓 → 网盘回收站（delete action_type=2）
                if item.parentItemIdentifier == .trashContainer {
                    let size = oldEntry?.size ?? proxySize ?? qItem?.byteSize ?? 0
                    let mtime = oldEntry?.mtime ?? proxyMtime ?? qItem?.modified ?? Date(timeIntervalSince1970: 1)
                    // 删除前先收集本地已知的整棵子树，废纸篓里打开该目录时还能看到原有内容
                    cacheLock.lock()
                    let cacheSnapshot = cache
                    cacheLock.unlock()
                    var subtree: [String: QuarkItem] = [:]
                    let childPrefix = oldPath + "/"
                    for (p, e) in cacheSnapshot where p.hasPrefix(childPrefix) {
                        let pid = ItemID.parentPath(of: p).map(itemID.encode) ?? item.itemIdentifier
                        let q = QuarkItem(identifier: itemID.encode(p), remotePath: p, name: e.name, parentID: pid,
                                          isDirectory: e.isDirectory, size: e.isDirectory ? 0 : e.size, mtime: e.mtime,
                                          pinStore: itemID.pinStore)
                        subtree[q.identifier.rawValue] = q
                    }
                    wsLock.lock()
                    let wsSnapshot = wsStore
                    wsLock.unlock()
                    for (key, q) in wsSnapshot where key != item.itemIdentifier.rawValue {
                        if let p = q.remotePath, p.hasPrefix(childPrefix) { subtree[key] = q }
                    }

                    try await c.remove([oldPath], moveToTrashbin: true)
                    let trashed = QuarkItem(identifier: item.itemIdentifier, remotePath: oldPath,
                                            name: item.filename, parentID: .trashContainer,
                                            isDirectory: isDir, size: size, mtime: mtime)
                    var records: [String: TrashedRecord] = [
                        item.itemIdentifier.rawValue: TrashedRecord(
                            path: oldPath, name: item.filename, isDirectory: isDir,
                            size: size, mtime: mtime.timeIntervalSince1970,
                            parentID: NSFileProviderItemIdentifier.trashContainer.rawValue,
                            fid: oldEntry?.fid)
                    ]
                    for (key, q) in subtree {
                        let rp = q.remotePath ?? (childPrefix + q.name)
                        let pid = ItemID.parentPath(of: rp) == oldPath ? item.itemIdentifier : q.parentID
                        let updated = QuarkItem(identifier: q.identifier, remotePath: rp, name: q.name, parentID: pid,
                                                isDirectory: q.isDirectory, size: q.byteSize, mtime: q.modified)
                        subtree[key] = updated
                        records[key] = TrashedRecord(path: rp, name: q.name, isDirectory: q.isDirectory,
                                                     size: q.isDirectory ? 0 : q.byteSize,
                                                     mtime: q.modified.timeIntervalSince1970,
                                                     parentID: pid.rawValue)
                    }
                    // macOS 废纸篓由工作集维持：顶层挂到 .trashContainer，子项 parentID 不变并保留在工作集，
                    // 不发 didDeleteItems/墓碑，子项才不会被 fileproviderd 从废纸篓内的目录中删掉
                    recordTrashed(records)
                    applyWorkingSetChanges(removingPaths: [], upserting: [trashed] + Array(subtree.values))
                    signalWorkingSet()
                    completionHandler(trashed, [], false, nil)
                    scheduleTrashBindPoll()
                    return
                }

                var newPath = oldPath

                // 重命名
                if fields.contains(.filename) && item.filename != (oldPath as NSString).lastPathComponent {
                    try await c.rename(oldPath, to: item.filename)
                    let parent = ItemID.parentPath(of: oldPath)
                    newPath = (parent.map { $0 + "/" } ?? "") + item.filename
                }
                // 移动
                if fields.contains(.parentItemIdentifier) {
                    let newParent = try parentRemotePath(of: item.parentItemIdentifier)
                    let target = newParent.isEmpty ? item.filename : "\(newParent)/\(item.filename)"
                    if target != newPath {
                        try await c.move([newPath], to: newParent)
                        newPath = target
                    }
                }
                // 路径型 ID 下通过别名映射保持原 itemIdentifier 不变，子项 ID 与父子关系均不发生变化
                if newPath != oldPath {
                    itemID.registerPathMigration(from: oldPath, to: newPath)
                    cacheLock.lock()
                    let oldPrefix = oldPath + "/"
                    for k in cache.keys where k == oldPath || k.hasPrefix(oldPrefix) {
                        cache.removeValue(forKey: k)
                    }
                    cacheLock.unlock()
                    migrateLocalPaths(from: oldPath, to: newPath)
                }

                // 内容属性：只有真正上传新内容时才更新 size/mtime；其余（如双击触发的 lastUsedDate/
                // 元数据 modifyItem）必须沿用原值，严禁 stat "/" 兜底（根目录 size=736 会污染条目）。
                var newSize = oldEntry?.size ?? proxySize ?? qItem?.byteSize ?? 0
                var newMtime = oldEntry?.mtime ?? proxyMtime ?? qItem?.modified ?? Date(timeIntervalSince1970: 1)
                var newFid = oldEntry?.fid ?? ""
                if fields.contains(.contents), let newContents {
                    try await c.upload(localURL: newContents, destPath: newPath)
                    // 上传后优先取服务端真实大小与 mtime，避免版本与后续枚举不一致
                    let parentPath = (newPath as NSString).deletingLastPathComponent
                    let fresh = (try? await c.list(parentPath.isEmpty ? nil : parentPath))?
                        .first(where: { $0.path == newPath })
                    let attr = try? FileManager.default.attributesOfItem(atPath: newContents.path)
                    newSize = fresh?.size ?? (attr?[.size] as? NSNumber)?.int64Value ?? newSize
                    newMtime = fresh?.mtime ?? (attr?[.modificationDate] as? Date) ?? newMtime
                    newFid = fresh?.fid ?? newFid
                }

                let entry = QuarkEntry(name: item.filename, path: newPath, fid: newFid,
                                       isDirectory: isDir,
                                       size: isDir ? 0 : newSize,
                                       mtime: newMtime,
                                       thumbnailURL: oldEntry?.thumbnailURL)
                if oldEntry != nil || isDir || newSize > 0 {
                    insert(entry)
                }
                let parentID = entry.path.contains("/")
                    ? itemID.encode((entry.path as NSString).deletingLastPathComponent)
                    : .rootContainer
                let updatedItem = QuarkItem(identifier: item.itemIdentifier, remotePath: newPath,
                                            name: item.filename, parentID: parentID,
                                            isDirectory: isDir, size: isDir ? 0 : newSize, mtime: newMtime)
                // 非内容/改名/移动变更不主动推 feedWorkingSet，避免无意义 diff 触发系统对账
                if fields.contains(.contents) || fields.contains(.filename) || fields.contains(.parentItemIdentifier) {
                    feedWorkingSet([updatedItem])
                }
                completionHandler(updatedItem, [], false, nil)
            } catch {
                Self.log.error("modifyItem 失败 \(item.filename, privacy: .public): \(error.localizedDescription, privacy: .public)")
                completionHandler(nil, [], false, QuarkErrors.map(error))
            }
        }
        return progress
    }

    func deleteItem(identifier itemIdentifier: NSFileProviderItemIdentifier,
                    baseVersion: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions,
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress()
        Task {
            do {
                if let t = trashedRecord(forKey: itemIdentifier.rawValue) {
                    // 废纸篓内彻底删除：调夸克回收站永久删除接口，再清理本地记录与工作集
                    let c = try await ensureClient()
                    var recordID = t.recordID
                    if recordID == nil {
                        _ = await pollServerRecycleBin()
                        recordID = trashedRecord(forKey: itemIdentifier.rawValue)?.recordID
                    }
                    if let recordID {
                        do {
                            try await c.removeFromRecycle(recordIDs: [recordID])
                        } catch {
                            // 若服务端回收站已无该记录（外部已清除），视为成功；否则抛错由系统重试
                            let remaining = try? await c.listRecycleBin()
                            if remaining == nil || remaining!.contains(where: { $0.recordID == recordID }) {
                                throw error
                            }
                        }
                    }
                    let oldPath = itemID.decode(itemIdentifier)
                    if let oldPath {
                        cacheLock.lock(); cache.removeValue(forKey: oldPath); cacheLock.unlock()
                    }
                    removeTrashedRecords(rootKeys: [itemIdentifier.rawValue])
                    removeTrashedKeysFromWorkingSet([itemIdentifier.rawValue])
                    completionHandler(nil)
                    return
                }
                guard let path = itemID.decode(itemIdentifier) else {
                    throw QuarkErrors.noSuchItem()
                }
                let c = try await ensureClient()
                // 统一移入网盘回收站（action_type=2）
                try await c.remove([path], moveToTrashbin: true)
                remove(path: path)
                signalWorkingSet()
                completionHandler(nil)
            } catch {
                Self.log.error("deleteItem 失败 id=\(itemIdentifier.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
                completionHandler(QuarkErrors.map(error))
            }
        }
        return progress
    }

    // MARK: - 工具

    private func parentRemotePath(of identifier: NSFileProviderItemIdentifier) throws -> String {
        if identifier == .rootContainer {
            return "" // 根容器：顶层条目直接位于网盘根目录
        }
        guard let p = itemID.decode(identifier) else { throw QuarkErrors.noSuchItem() }
        return p
    }

    private func signalWorkingSet() {
        guard let mgr = NSFileProviderManager(for: domain) else { return }
        mgr.signalEnumerator(for: .workingSet) { _ in }
    }

    // MARK: - 右键自定义动作（固定到本地 / 取消固定 / 释放空间）

    private static let actionPin = "com.guobin.quarkpan.action.pinItem"
    private static let actionUnpin = "com.guobin.quarkpan.action.unpinItem"
    private static let actionEvict = "com.guobin.quarkpan.action.evictCache"

    func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
                       onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping (Error?) -> Void) -> Progress {
        let targets = itemIdentifiers.filter {
            guard $0 != .rootContainer, $0 != .trashContainer, $0 != .workingSet else { return false }
            if let item = try? cachedItem(for: $0) as? QuarkItem, item.parentID == .trashContainer {
                return false
            }
            return true
        }
        let progress = Progress(totalUnitCount: Int64(max(targets.count, 1)))
        switch actionIdentifier.rawValue {
        case Self.actionPin, Self.actionUnpin:
            itemID.pinStore.setPinned(actionIdentifier.rawValue == Self.actionPin, for: targets)
            pushPinMetadataUpdates(for: targets)
            progress.completedUnitCount = progress.totalUnitCount
            completionHandler(nil)
        case Self.actionEvict:
            guard let mgr = NSFileProviderManager(for: domain) else {
                progress.completedUnitCount = progress.totalUnitCount
                completionHandler(QuarkErrors.serverUnreachable("无法访问文件提供程序管理器"))
                return progress
            }
            let lock = NSLock()
            var finished = false
            var firstError: Error?
            let group = DispatchGroup()
            progress.cancellationHandler = {
                lock.lock()
                defer { lock.unlock() }
                if !finished {
                    finished = true
                    completionHandler(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                }
            }
            for id in targets {
                group.enter()
                mgr.evictItem(identifier: id) { error in
                    lock.lock()
                    if firstError == nil, let error { firstError = error }
                    lock.unlock()
                    progress.completedUnitCount += 1
                    group.leave()
                }
            }
            DispatchQueue.global().async {
                group.wait()
                lock.lock()
                if finished {
                    lock.unlock()
                    return
                }
                finished = true
                let err = firstError
                lock.unlock()
                self.signalWorkingSet()
                completionHandler(err)
            }
        default:
            progress.completedUnitCount = progress.totalUnitCount
            completionHandler(NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
        }
        return progress
    }

    private func pushPinMetadataUpdates(for identifiers: [NSFileProviderItemIdentifier]) {
        var itemsByKey: [String: QuarkItem] = [:]
        for id in identifiers {
            if let item = try? cachedItem(for: id) as? QuarkItem {
                itemsByKey[id.rawValue] = item
            }
        }
        guard !itemsByKey.isEmpty else { return }
        wsLock.lock()
        for (key, item) in itemsByKey { wsStore[key] = item }
        wsVersion &+= 1
        wsDeltas.append((wsVersion, Set(itemsByKey.keys), []))
        if wsDeltas.count > 64 { wsDeltas.removeFirst(wsDeltas.count - 64) }
        wsLock.unlock()
        signalWorkingSet()
    }

    func supportedServiceSources(for itemIdentifier: NSFileProviderItemIdentifier,
                                 completionHandler: @escaping ([NSFileProviderServiceSource]?, Error?) -> Void) -> Progress {
        cacheActionSourcesLock.lock()
        if let existing = cacheActionSources[itemIdentifier.rawValue] {
            cacheActionSourcesLock.unlock()
            completionHandler([existing], nil)
            return Progress()
        }
        let source = CacheActionsServiceSource(itemIdentifier: itemIdentifier, provider: self)
        cacheActionSources[itemIdentifier.rawValue] = source
        cacheActionSourcesLock.unlock()
        completionHandler([source], nil)
        return Progress()
    }

    // MARK: - 目录自动刷新

    private struct DirSyncState {
        var fingerprint: String
        var anchor: String
        var idToPath: [String: String]
        var lastBrowsedAt: Date
        var tracked: Bool
    }

    /// 同一 domain 在一个进程内可能被 macOS 多次实例化扩展对象；域级同步状态按键共享，跨 domain（账号）完全隔离。
    private final class DomainSharedState {
        static let registryLock = NSLock()
        static var registry: [String: DomainSharedState] = [:]

        let itemID: ItemID
        let partialRegistry = PartialFetchRegistry()
        let lock = NSLock()
        var liveCount = 0

        let dirLock = NSLock()
        let dirAnchorEpoch = String(UUID().uuidString.prefix(8).lowercased())
        var dirAnchorSeq: UInt64 = 0
        var dirStates: [NSFileProviderItemIdentifier: DirSyncState] = [:]
        var dirRecordsLoaded = false
        var dirPollInFlight = false
        var dirRefreshTask: Task<Void, Never>?
        var dirRefreshTaskID: UUID?
        var activeEnumeratorCounts: [NSFileProviderItemIdentifier: Int] = [:]
        var dirLastAccessAt: [NSFileProviderItemIdentifier: Date] = [:]
        var dirLastRemoteCheckAt: [NSFileProviderItemIdentifier: Date] = [:]

        let wsLock = NSLock()
        var wsStore: [String: QuarkItem] = [:]
        var wsVersion: UInt64 = UInt64(Date().timeIntervalSince1970)
        var wsDeltas: [(version: UInt64, upserted: Set<String>, deleted: Set<String>)] = []
        var wsTombstones: [String: UInt64] = [:]
        var warmUpDone = false

        let trashLock = NSLock()
        var trashedItems: [String: TrashedRecord]?
        var trashPollInFlight = false

        let refreshSeenLock = NSLock()
        var refreshSeenIDs: [String] = []

        var inFlightDownloads: [NSFileProviderItemIdentifier: InFlightDownload] = [:]
        let inFlightLock = NSLock()

        init(itemID: ItemID) { self.itemID = itemID }
    }

    // 目录同步状态按 domain 共享（同域多实例共用一套锚点/工作集；不同账号不同 domain 完全隔离）
    private var dirLock: NSLock { sync.dirLock }
    private var dirAnchorEpoch: String { sync.dirAnchorEpoch }
    private var dirAnchorSeq: UInt64 {
        get { sync.dirAnchorSeq }
        set { sync.dirAnchorSeq = newValue }
    }
    private var dirStates: [NSFileProviderItemIdentifier: DirSyncState] {
        get { sync.dirStates }
        set { sync.dirStates = newValue }
    }
    private var dirRecordsLoaded: Bool {
        get { sync.dirRecordsLoaded }
        set { sync.dirRecordsLoaded = newValue }
    }
    private var dirPollInFlight: Bool {
        get { sync.dirPollInFlight }
        set { sync.dirPollInFlight = newValue }
    }
    private var dirRefreshTask: Task<Void, Never>? {
        get { sync.dirRefreshTask }
        set { sync.dirRefreshTask = newValue }
    }
    private var dirRefreshTaskID: UUID? {
        get { sync.dirRefreshTaskID }
        set { sync.dirRefreshTaskID = newValue }
    }
    private var activeEnumeratorCounts: [NSFileProviderItemIdentifier: Int] {
        get { sync.activeEnumeratorCounts }
        set { sync.activeEnumeratorCounts = newValue }
    }
    private var dirLastAccessAt: [NSFileProviderItemIdentifier: Date] {
        get { sync.dirLastAccessAt }
        set { sync.dirLastAccessAt = newValue }
    }
    private static let deepPollBudget = 100
    private static let pollConcurrency = 4
    private static let pollDirTimeoutSec: TimeInterval = 20

    private struct DirPollOutcome {
        var changed: Int = 0
        var failed: Int = 0
    }

    private func withPollTimeout<T>(_ seconds: TimeInterval, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
            }
            return first
        }
    }

    func noteEnumeratorCreated(containerItemIdentifier cid: NSFileProviderItemIdentifier) {
        dirLock.lock()
        activeEnumeratorCounts[cid, default: 0] += 1
        if cid != .workingSet { dirLastAccessAt[cid] = Date() }
        dirLock.unlock()
    }

    func noteEnumeratorInvalidated(containerItemIdentifier cid: NSFileProviderItemIdentifier) {
        dirLock.lock()
        if let n = activeEnumeratorCounts[cid] {
            if n <= 1 { activeEnumeratorCounts.removeValue(forKey: cid) }
            else { activeEnumeratorCounts[cid] = n - 1 }
        }
        dirLock.unlock()
    }

    func noteDirectoryActivity(containerItemIdentifier cid: NSFileProviderItemIdentifier) {
        guard cid != .workingSet, cid != .trashContainer else { return }
        dirLock.lock()
        dirLastAccessAt[cid] = Date()
        dirLock.unlock()
    }

    private var trackedDirsFileURL: URL {
        URL(fileURLWithPath: SharedConfig.accountDir(accountID) + "/tracked-dirs.json")
    }

    private func nextDirAnchorLocked() -> String {
        dirAnchorSeq &+= 1
        return "dir-\(dirAnchorEpoch)-\(dirAnchorSeq)"
    }

    private static func directoryFingerprint(_ entries: [QuarkEntry]) -> String {
        let rows = entries.map { e in
            "\(e.path)|\(e.fid)|\(e.name)|\(e.size)|\(Int(e.mtime.timeIntervalSince1970))|\(e.isDirectory ? 1 : 0)"
        }.sorted()
        return "\(rows.count):\(rows.joined(separator: "\n"))"
    }

    private func loadTrackedDirectoryRecords() {
        dirLock.lock()
        defer { dirLock.unlock() }
        guard !dirRecordsLoaded else { return }
        dirRecordsLoaded = true
        dirStates[.rootContainer] = DirSyncState(
            fingerprint: "", anchor: nextDirAnchorLocked(), idToPath: [:],
            lastBrowsedAt: .distantPast, tracked: true)
        if let data = try? Data(contentsOf: trackedDirsFileURL),
           let saved = try? JSONDecoder().decode([String: TimeInterval].self, from: data) {
            var shallow: [(String, TimeInterval)] = []
            var deep: [(String, TimeInterval)] = []
            for (rawID, ts) in saved {
                let cid = NSFileProviderItemIdentifier(rawValue: rawID)
                guard cid != .rootContainer, cid != .trashContainer, cid != .workingSet,
                      let path = itemID.decode(cid), !path.isEmpty else { continue }
                if path.contains("/") { deep.append((rawID, ts)) } else { shallow.append((rawID, ts)) }
            }
            for (rawID, ts) in shallow + deep.sorted(by: { $0.1 > $1.1 }).prefix(Self.deepPollBudget) {
                let cid = NSFileProviderItemIdentifier(rawValue: rawID)
                dirStates[cid] = DirSyncState(
                    fingerprint: "", anchor: nextDirAnchorLocked(), idToPath: [:],
                    lastBrowsedAt: Date(timeIntervalSince1970: ts), tracked: true)
            }
        }
    }

    private func saveTrackedDirectoryRecords() {
        dirLock.lock()
        var shallow: [(NSFileProviderItemIdentifier, DirSyncState)] = []
        var deep: [(NSFileProviderItemIdentifier, DirSyncState)] = []
        for entry in dirStates where entry.value.tracked
            && entry.key != .rootContainer && entry.key != .trashContainer {
            if (itemID.decode(entry.key) ?? "").contains("/") {
                deep.append(entry)
            } else {
                shallow.append(entry)
            }
        }
        let selected = shallow + deep.sorted { $0.1.lastBrowsedAt > $1.1.lastBrowsedAt }.prefix(Self.deepPollBudget)
        let map = Dictionary(uniqueKeysWithValues: selected.map { ($0.0.rawValue, $0.1.lastBrowsedAt.timeIntervalSince1970) })
        dirLock.unlock()
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? FileManager.default.createDirectory(at: trackedDirsFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: trackedDirsFileURL, options: .atomic)
    }

    private func startDirectoryAutoRefresh() {
        let s = sync
        dirLock.lock()
        defer { dirLock.unlock() }
        if let t = dirRefreshTask, !t.isCancelled { return }
        let taskID = UUID()
        dirRefreshTaskID = taskID
        dirRefreshTask = Task { [weak self] in
            var lastRun = Date()
            var lastTrashPoll = Date(timeIntervalSinceNow: -20)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { break }
                guard let self else { break }
                if Date().timeIntervalSince(lastTrashPoll) >= 25 {
                    lastTrashPoll = Date()
                    _ = await self.pollServerRecycleBin()
                }
                let interval = self.settings.dirRefreshSec
                guard interval > 0 else { lastRun = Date(); continue }
                guard Date().timeIntervalSince(lastRun) >= TimeInterval(interval) else { continue }
                lastRun = Date()
                await self.pollTrackedDirectories()
            }
            s.dirLock.lock()
            if s.dirRefreshTaskID == taskID {
                s.dirRefreshTask = nil
                s.dirRefreshTaskID = nil
            }
            s.dirLock.unlock()
        }
    }

    private func beginDirectoryPoll() -> Bool {
        dirLock.lock()
        defer { dirLock.unlock() }
        if dirPollInFlight { return false }
        dirPollInFlight = true
        return true
    }

    private func endDirectoryPoll() {
        dirLock.lock()
        dirPollInFlight = false
        dirLock.unlock()
    }

    private func pollOneDirectory(_ cid: NSFileProviderItemIdentifier) async -> DirPollOutcome {
        if Task.isCancelled || settings.dirRefreshSec <= 0 { return DirPollOutcome() }
        if trashedRecord(forKey: cid.rawValue) != nil { return DirPollOutcome() }
        do {
            let (entries, items) = try await withPollTimeout(Self.pollDirTimeoutSec) { [self] in
                try await self.loadContainer(containerID: cid)
            }
            if Task.isCancelled { return DirPollOutcome() }
            await ensureConnectedToWorkingSet(containerID: cid)
            let changed = recordDirectorySnapshot(containerID: cid, entries: entries, items: items, fromPoll: true)
            dirLock.lock()
            dirLastRemoteCheckAt[cid] = Date()
            dirLock.unlock()
            if changed {
                signalDirectoryEnumerator(for: cid)
            }
            return DirPollOutcome(changed: changed ? 1 : 0, failed: 0)
        } catch {
            if Task.isCancelled { return DirPollOutcome() }
            let ns = error as NSError
            if ns.domain == NSFileProviderErrorDomain && ns.code == NSFileProviderError.noSuchItem.rawValue {
                Self.log.info("轮询目录已从远端消失 \(self.itemID.decode(cid) ?? cid.rawValue, privacy: .public)")
                return DirPollOutcome()
            }
            Self.log.error("轮询目录失败 \(self.itemID.decode(cid) ?? cid.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return DirPollOutcome(changed: 0, failed: 1)
        }
    }

    private func pollTrackedDirectories() async {
        guard beginDirectoryPoll() else { return }
        defer { endDirectoryPoll() }

        let rootOutcome = await pollOneDirectory(.rootContainer)

        let (shallow, deep): ([NSFileProviderItemIdentifier], [NSFileProviderItemIdentifier]) = {
            wsLock.lock()
            var shallowSet = Set(wsStore.values.compactMap { item -> NSFileProviderItemIdentifier? in
                guard item.isDirectory, item.parentItemIdentifier == .rootContainer,
                      item.itemIdentifier != .trashContainer else { return nil }
                return item.itemIdentifier
            })
            wsLock.unlock()
            dirLock.lock()
            defer { dirLock.unlock() }
            var deepScored: [(NSFileProviderItemIdentifier, Int, Date)] = []
            for entry in dirStates where entry.value.tracked
                && entry.key != .rootContainer && entry.key != .trashContainer {
                let cid = entry.key
                let path = itemID.decode(cid) ?? ""
                if !path.isEmpty && !path.contains("/") {
                    shallowSet.insert(cid)
                } else {
                    let heat = max(entry.value.lastBrowsedAt, dirLastAccessAt[cid] ?? .distantPast)
                    let active = activeEnumeratorCounts[cid] ?? 0
                    deepScored.append((cid, active, heat))
                }
            }
            let deepSorted = deepScored
                .sorted { lhs, rhs in
                    if (lhs.1 > 0) != (rhs.1 > 0) { return lhs.1 > 0 }
                    if lhs.2 != rhs.2 { return lhs.2 > rhs.2 }
                    return lhs.0.rawValue < rhs.0.rawValue
                }
                .prefix(Self.deepPollBudget)
                .map { $0.0 }
            let shallowSorted = shallowSet.sorted { $0.rawValue < $1.rawValue }
            return (shallowSorted, deepSorted)
        }()

        let total = 1 + shallow.count + deep.count
        var changed = rootOutcome.changed
        var failed = rootOutcome.failed

        let rest = shallow + deep
        var start = 0
        while start < rest.count {
            if Task.isCancelled || settings.dirRefreshSec <= 0 { return }
            let end = min(start + Self.pollConcurrency, rest.count)
            let batch = Array(rest[start..<end])
            let batchResults: [DirPollOutcome] = await withTaskGroup(of: DirPollOutcome.self) { group in
                for cid in batch {
                    group.addTask { [self] in await self.pollOneDirectory(cid) }
                }
                var out: [DirPollOutcome] = []
                for await r in group { out.append(r) }
                return out
            }
            for r in batchResults {
                changed += r.changed
                failed += r.failed
            }
            start = end
        }

        Self.log.info("目录轮询完成：候选 \(total, privacy: .public) 个（一级 \(shallow.count, privacy: .public) 个），变化 \(changed, privacy: .public) 个，失败 \(failed, privacy: .public) 个")
    }

    private func signalDirectoryEnumerator(for containerID: NSFileProviderItemIdentifier) {
        guard containerID != .workingSet, containerID != .trashContainer,
              let mgr = NSFileProviderManager(for: domain) else { return }
        mgr.signalEnumerator(for: containerID) { _ in }
    }

    @discardableResult
    private func recordDirectorySnapshot(containerID: NSFileProviderItemIdentifier,
                                         entries: [QuarkEntry], items: [QuarkItem], fromPoll: Bool) -> Bool {
        let fp = Self.directoryFingerprint(entries)
        var pathsToRemove = Set<String>()
        var persist = false

        dirLock.lock()
        let old = dirStates[containerID]
        dirLock.unlock()
        if let old, old.fingerprint == fp {
            wsLock.lock()
            let hasAllChildren = items.allSatisfy { wsStore[$0.identifier.rawValue] != nil }
            wsLock.unlock()
            if hasAllChildren {
                dirLock.lock()
                var cur = dirStates[containerID] ?? old
                if !fromPoll {
                    cur.lastBrowsedAt = Date()
                    if !cur.tracked { cur.tracked = true; persist = true }
                }
                dirStates[containerID] = cur
                dirLock.unlock()
                applyWorkingSetChanges(removingPaths: [], upserting: items, preserveSnapshotFor: containerID)
                if persist { saveTrackedDirectoryRecords() }
                return false
            }
            // 云端指纹未变但工作集里子项缺失（如被并发工作集清理误删）：
            // 不能走“无变化”分支沿用旧锚点，落到下方推进锚点并补齐子项，强制系统全量重枚举
            Self.log.info("目录指纹未变但工作集缺少子项，推进锚点并补齐 cid=\(containerID.rawValue, privacy: .public) items=\(items.count, privacy: .public)")
        }
        let isBaseline = old?.fingerprint.isEmpty ?? true
        let idToPath = Dictionary(entries.map { (itemID.encode($0.path).rawValue, $0.path) }, uniquingKeysWith: { _, new in new })
        let tracked = fromPoll ? (old?.tracked ?? (containerID == .rootContainer)) : true
        let lastBrowsed = fromPoll ? (old?.lastBrowsedAt ?? .distantPast) : Date()
        dirLock.lock()
        let anchor = nextDirAnchorLocked()
        dirStates[containerID] = DirSyncState(
            fingerprint: fp, anchor: anchor, idToPath: idToPath,
            lastBrowsedAt: lastBrowsed, tracked: tracked)
        dirLock.unlock()
        if !fromPoll && old?.tracked != true { persist = true }
        let newIDs = Set(idToPath.keys)
        if let old {
            for (id, path) in old.idToPath where !newIDs.contains(id) {
                pathsToRemove.insert(path)
            }
        }

        wsLock.lock()
        for (key, item) in wsStore where item.parentItemIdentifier == containerID && !newIDs.contains(key) {
            if let p = item.remotePath { pathsToRemove.insert(p) }
        }
        wsLock.unlock()
        if !pathsToRemove.isEmpty {
            cacheLock.lock()
            for path in pathsToRemove {
                let prefix = path + "/"
                for k in cache.keys where k == path || k.hasPrefix(prefix) { cache.removeValue(forKey: k) }
            }
            cacheLock.unlock()
        }
        applyWorkingSetChanges(removingPaths: pathsToRemove, upserting: items, preserveSnapshotFor: containerID)
        if persist { saveTrackedDirectoryRecords() }
        return !isBaseline
    }

    func directorySyncAnchor(for containerID: NSFileProviderItemIdentifier) -> NSFileProviderSyncAnchor {
        dirLock.lock()
        defer { dirLock.unlock() }
        if let s = dirStates[containerID], !s.fingerprint.isEmpty {
            return NSFileProviderSyncAnchor(rawValue: Data(s.anchor.utf8))
        }
        // 无本进程真实快照时返回一次性占位锚点且不登记为当前锚点：
        // 迫使随后的 enumerateChanges 报 syncAnchorExpired 走全量 enumerateItems，
        // 否则空快照被误判“无变化”，目录既不刷新也不进入追踪。
        return NSFileProviderSyncAnchor(rawValue: Data("init-\(UUID().uuidString)".utf8))
    }

    func isDirectoryAnchorCurrent(_ containerID: NSFileProviderItemIdentifier,
                                  anchor: NSFileProviderSyncAnchor) -> Bool {
        dirLock.lock()
        defer { dirLock.unlock() }
        guard let s = dirStates[containerID], !s.fingerprint.isEmpty else { return false }
        return s.anchor == String(data: anchor.rawValue, encoding: .utf8)
    }

    // MARK: - 工作集（Spotlight / 最近的文件 / 目录 UI 增量传播数据源）

    private var wsLock: NSLock { sync.wsLock }
    private var wsStore: [String: QuarkItem] {
        get { sync.wsStore }
        set { sync.wsStore = newValue }
    }
    private var wsVersion: UInt64 {
        get { sync.wsVersion }
        set { sync.wsVersion = newValue }
    }
    private var wsDeltas: [(version: UInt64, upserted: Set<String>, deleted: Set<String>)] {
        get { sync.wsDeltas }
        set { sync.wsDeltas = newValue }
    }
    private var wsTombstones: [String: UInt64] {
        get { sync.wsTombstones }
        set { sync.wsTombstones = newValue }
    }
    private var warmUpDone: Bool {
        get { sync.warmUpDone }
        set { sync.warmUpDone = newValue }
    }

    private func wsAnchorData(_ v: UInt64) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(rawValue: Data("ws-\(v)".utf8))
    }

    func workingSetAnchor() -> NSFileProviderSyncAnchor {
        wsLock.lock(); defer { wsLock.unlock() }
        return wsAnchorData(wsVersion)
    }

    func workingSetItems() -> [QuarkItem] {
        wsLock.lock(); defer { wsLock.unlock() }
        return Array(wsStore.values)
    }

    /// 计算 store 中父链无法一路追溯到 rootContainer 的孤儿 key（例如父目录不在工作集里）
    private static func disconnectedKeys(in store: [String: QuarkItem]) -> Set<String> {
        var bad = Set<String>()
        while true {
            var step = Set<String>()
            for (k, item) in store where !bad.contains(k) {
                let pid = item.parentItemIdentifier
                if pid == .rootContainer || pid == .trashContainer || pid.rawValue == k { continue }
                if store[pid.rawValue] == nil || bad.contains(pid.rawValue) {
                    step.insert(k)
                }
            }
            if step.isEmpty { break }
            bad.formUnion(step)
        }
        return bad
    }

    /// 确保目录本身及其全部祖先目录都在工作集中（闭合父子链），避免子项成为 fileproviderd 的 ⧗parentCreation 孤儿
    private func ensureConnectedToWorkingSet(containerID: NSFileProviderItemIdentifier) async {
        guard containerID != .rootContainer, containerID != .trashContainer,
              containerID != .workingSet, let path = itemID.decode(containerID) else { return }
        let segments = path.split(separator: "/").map(String.init)
        guard !segments.isEmpty else { return }
        let prefixPaths = (1...segments.count).map { segments.prefix($0).joined(separator: "/") }

        wsLock.lock()
        let missing = prefixPaths.filter { wsStore[itemID.encode($0).rawValue] == nil }
        wsLock.unlock()
        guard !missing.isEmpty else { return }

        guard let c = try? await ensureClient() else { return }
        var chain: [QuarkItem] = []
        for prefixPath in missing {
            let pid = ItemID.parentPath(of: prefixPath).map(itemID.encode) ?? .rootContainer
            let name = (prefixPath as NSString).lastPathComponent
            var e = entry(for: prefixPath)
            if e == nil || e?.isDirectory == false {
                let parentPath = ItemID.parentPath(of: prefixPath)
                if let listed = try? await c.list(parentPath) {
                    for item in listed { insert(item) }
                    e = listed.first { $0.name == name && $0.isDirectory }
                }
            }
            guard let valid = e, valid.isDirectory else { return }
            chain.append(QuarkItem(entry: valid, parent: pid, itemID: itemID))
        }
        if !chain.isEmpty {
            applyWorkingSetChanges(removingPaths: [], upserting: chain)
        }
    }

    /// 将枚举结果纳入工作集；内容无变化时不推进锚点
    func feedWorkingSet(_ items: [QuarkItem]) {
        applyWorkingSetChanges(removingPaths: [], upserting: items)
    }

    /// 改名/移动后同步改写工作集与目录快照表里的远端路径字符串（不改 itemVersion、不推进工作集版本）。
    /// 否则并发轮询旧父目录快照时，pathsToRemove 里的旧路径前缀仍能把刚移走的子树按 remotePath 匹配抹掉。
    private func migrateLocalPaths(from oldPath: String, to newPath: String) {
        let oldPrefix = oldPath + "/"
        func rewrite(_ path: String) -> String? {
            if path == oldPath { return newPath }
            if path.hasPrefix(oldPrefix) { return newPath + String(path.dropFirst(oldPrefix.count)) }
            return nil
        }

        let protectedTrashedKeys = trashedKeySet()
        wsLock.lock()
        for (key, item) in wsStore where item.parentID != .trashContainer && !protectedTrashedKeys.contains(key) {
            guard let rp = item.remotePath, let np = rewrite(rp) else { continue }
            wsStore[key] = QuarkItem(identifier: item.identifier, remotePath: np, name: item.name,
                                          parentID: item.parentID, isDirectory: item.isDirectory,
                                          size: item.byteSize, mtime: item.modified, pinStore: itemID.pinStore)
        }
        wsLock.unlock()

        dirLock.lock()
        for cid in dirStates.keys {
            guard var paths = dirStates[cid]?.idToPath else { continue }
            var updated = false
            for (id, path) in paths {
                if let np = rewrite(path) { paths[id] = np; updated = true }
            }
            if updated { dirStates[cid]!.idToPath = paths }
        }
        dirLock.unlock()
    }

    private func applyWorkingSetChanges(removingPaths paths: Set<String>,
                                        upserting items: [QuarkItem],
                                        preserveSnapshotFor preservedDir: NSFileProviderItemIdentifier? = nil) {
        var changed = false
        let protectedTrashedKeys = trashedKeySet()
        wsLock.lock()
        var deleted = Set<String>()
        var tombstones = Set<String>()
        var affectedParentDirs = Set<NSFileProviderItemIdentifier>()
        func removeFromStore(_ key: String) -> Bool {
            guard let removed = wsStore.removeValue(forKey: key) else { return false }
            if removed.parentID != .trashContainer { affectedParentDirs.insert(removed.parentID) }
            return true
        }
        if !paths.isEmpty {
            // 废纸篓条目（含已删目录子树）remotePath 仍是原网盘路径（该路径在网盘已消失），按旧父目录快照对账的
            // pathsToRemove 不能按路径前缀把它们从工作集抹掉，否则会在下一轮目录轮询后被 didDeleteItems 删除
            let keys = wsStore.filter { key, item in
                guard item.parentID != .trashContainer, !protectedTrashedKeys.contains(key),
                      let p = item.remotePath else { return false }
                return paths.contains { p == $0 || p.hasPrefix($0 + "/") }
            }.map { $0.key }
            for key in keys where removeFromStore(key) {
                deleted.insert(key)
                tombstones.insert(key)
                changed = true
            }
        }
        for i in items {
            let key = i.identifier.rawValue
            if let old = wsStore[key],
               old.name == i.name,
               old.parentID == i.parentID,
               old.remotePath == i.remotePath,
               old.itemVersion.contentVersion == i.itemVersion.contentVersion,
               old.itemVersion.metadataVersion == i.itemVersion.metadataVersion {
                deleted.remove(key)
                tombstones.remove(key)
                wsTombstones.removeValue(forKey: key)
                continue
            }
            wsStore[key] = i
            // 同一批次先删后插（如移入废纸篓）时，增量下发自条目的 key 绝不能同时出现在 deleted 里
            deleted.remove(key)
            tombstones.remove(key)
            wsTombstones.removeValue(forKey: key)
            changed = true
        }
        // 保持工作集父子闭包：任何失去根连接的条目都不留在工作集内，统一作为删除下发
        let orphans = Self.disconnectedKeys(in: wsStore)
        for key in orphans {
            if removeFromStore(key) {
                deleted.insert(key)
                tombstones.insert(key)
                changed = true
            }
        }
        let upserted = Set(items.map { $0.identifier.rawValue }).filter { wsStore[$0] != nil && !deleted.contains($0) }
        if changed {
            wsVersion &+= 1
            for id in tombstones {
                wsTombstones[id] = wsVersion
                deleted.insert(id)
            }
            wsDeltas.append((wsVersion, upserted, deleted))
            if wsDeltas.count > 512 { wsDeltas.removeFirst(wsDeltas.count - 512) }
            if wsTombstones.count > 20000 {
                let cutoff = wsVersion &- 100000
                wsTombstones = wsTombstones.filter { $0.value >= cutoff }
                if wsTombstones.count > 20000 {
                    let sorted = wsTombstones.sorted { $0.value > $1.value }.prefix(20000)
                    wsTombstones = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
                }
            }
            Self.log.info("工作集变更 upsert=\(upserted.count, privacy: .public) delete=\(deleted.count, privacy: .public) v=\(self.wsVersion, privacy: .public)")
        }
        wsLock.unlock()
        if !affectedParentDirs.isEmpty {
            // 子项被工作集删除后，对应父目录在 dirStates 里的快照指纹已不再代表工作集实际内容，
            // 必须作废其指纹/锚点，防止随后 enumerateChanges 因指纹未变误报“无变化”而不重新全量枚举
            dirLock.lock()
            for pid in affectedParentDirs where pid != .trashContainer && pid != preservedDir {
                guard dirStates[pid] != nil else { continue }
                dirStates[pid]!.fingerprint = ""
                dirStates[pid]!.anchor = nextDirAnchorLocked()
            }
            dirLock.unlock()
        }
        if changed { signalWorkingSet() }
    }

    func workingSetRemove(path: String) {
        applyWorkingSetChanges(removingPaths: [path], upserting: [])
    }

    struct TrashedRecord: Codable {
        let path: String
        let name: String
        let isDirectory: Bool
        let size: Int64
        let mtime: TimeInterval
        let parentID: String?
        var recordID: String? = nil
        var fid: String? = nil
        var pdirFid: String? = nil
    }

    private var trashLock: NSLock { sync.trashLock }
    private var trashedItems: [String: TrashedRecord]? {
        get { sync.trashedItems }
        set { sync.trashedItems = newValue }
    }

    private var trashedItemsFileURL: URL {
        URL(fileURLWithPath: SharedConfig.accountDir(accountID) + "/trashed-items.json")
    }

    private func loadTrashedLocked() {
        guard trashedItems == nil else { return }
        if let data = try? Data(contentsOf: trashedItemsFileURL),
           let decoded = try? JSONDecoder().decode([String: TrashedRecord].self, from: data) {
            trashedItems = decoded
        } else {
            trashedItems = [:]
        }
    }

    private func saveTrashedLocked() {
        guard let trashedItems else { return }
        let url = trashedItemsFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(trashedItems) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func trashedRecord(forKey key: String) -> TrashedRecord? {
        trashLock.lock(); defer { trashLock.unlock() }
        loadTrashedLocked()
        return trashedItems?[key]
    }

    private func recordTrashed(_ records: [String: TrashedRecord]) {
        guard !records.isEmpty else { return }
        trashLock.lock()
        loadTrashedLocked()
        var map = trashedItems ?? [:]
        for (k, v) in records { map[k] = v }
        // 上限保护：超出时按 mtime 淘汰最旧记录
        let maxRecords = 20000
        if map.count > maxRecords {
            let sortedTimes = map.values.map { $0.mtime }.sorted()
            let cutoff = sortedTimes[map.count - maxRecords]
            map = map.filter { $0.value.mtime >= cutoff }
            for (k, v) in records { map[k] = v }
        }
        trashedItems = map
        saveTrashedLocked()
        trashLock.unlock()
    }

    private func trashedKeySet() -> Set<String> {
        trashLock.lock()
        loadTrashedLocked()
        let keys = Set((trashedItems ?? [:]).keys)
        trashLock.unlock()
        return keys
    }

    func trashedChildren(of parentKey: String) -> [QuarkItem] {
        trashLock.lock()
        loadTrashedLocked()
        let pairs = (trashedItems ?? [:]).filter { (_, r) in
            (r.parentID ?? NSFileProviderItemIdentifier.trashContainer.rawValue) == parentKey
        }
        trashLock.unlock()
        return pairs.map { key, r in trashedItem(key: key, record: r) }
    }

    private func trashedItem(key: String, record r: TrashedRecord) -> QuarkItem {
        let pid = r.parentID.map(NSFileProviderItemIdentifier.init(rawValue:)) ?? .trashContainer
        return QuarkItem(identifier: NSFileProviderItemIdentifier(rawValue: key),
                         remotePath: r.path, name: r.name, parentID: pid,
                         isDirectory: r.isDirectory, size: r.size,
                         mtime: Date(timeIntervalSince1970: r.mtime))
    }

    private func trashedWorkingSetItems() -> [QuarkItem] {
        trashLock.lock()
        loadTrashedLocked()
        let map = trashedItems ?? [:]
        trashLock.unlock()
        return map.map { key, r in trashedItem(key: key, record: r) }
    }

    // MARK: - 服务端回收站同步与恢复

    private var trashPollInFlight: Bool {
        get { sync.trashPollInFlight }
        set { sync.trashPollInFlight = newValue }
    }
    private static let serverTrashedPathPrefix = "recycle://"

    private func snapshotTrashedRecords() -> [String: TrashedRecord] {
        trashLock.lock(); defer { trashLock.unlock() }
        loadTrashedLocked()
        return trashedItems ?? [:]
    }

    /// 按 trashed-items.json 内的 parentID 父子链找出 rootKeys 的全部后代 key
    private static func trashedDescendantKeys(in map: [String: TrashedRecord], rootKeys: Set<String>) -> Set<String> {
        var all = rootKeys
        var frontier = rootKeys
        while !frontier.isEmpty {
            let next = Set(map.compactMap { k, r -> String? in
                guard !all.contains(k), let p = r.parentID, frontier.contains(p) else { return nil }
                return k
            })
            all.formUnion(next)
            frontier = next
        }
        return all
    }

    private func applyTrashedMerge(updates: [String: TrashedRecord], removeRootKeys: Set<String>) {
        trashLock.lock()
        loadTrashedLocked()
        var map = trashedItems ?? [:]
        let allRemoved = Self.trashedDescendantKeys(in: map, rootKeys: removeRootKeys)
        for k in allRemoved { map.removeValue(forKey: k) }
        for (k, v) in updates { map[k] = v }
        trashedItems = map
        saveTrashedLocked()
        trashLock.unlock()
    }

    private func removeTrashedRecords(rootKeys: [String]) {
        applyTrashedMerge(updates: [:], removeRootKeys: Set(rootKeys))
    }

    /// 从工作集按 parentItemIdentifier 父子链移除若干根条目（含子项）并下发墓碑
    private func removeTrashedKeysFromWorkingSet(_ rootKeys: Set<String>) {
        guard !rootKeys.isEmpty else { return }
        wsLock.lock()
        var keys = rootKeys
        var frontier = rootKeys
        while !frontier.isEmpty {
            let next = Set(wsStore.compactMap { k, item -> String? in
                guard !keys.contains(k), frontier.contains(item.parentItemIdentifier.rawValue) else { return nil }
                return k
            })
            keys.formUnion(next)
            frontier = next
        }
        var removed = Set<String>()
        for k in keys where wsStore.removeValue(forKey: k) != nil { removed.insert(k) }
        guard !removed.isEmpty else { wsLock.unlock(); return }
        wsVersion &+= 1
        for k in removed { wsTombstones[k] = wsVersion }
        wsDeltas.append((wsVersion, [], removed))
        if wsDeltas.count > 512 { wsDeltas.removeFirst(wsDeltas.count - 512) }
        wsLock.unlock()
        signalWorkingSet()
    }

    private func scheduleTrashBindPoll() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self else { return }
            _ = await self.pollServerRecycleBin()
        }
    }

    /// 拉取夸克服务端回收站并与本地 trashed-items.json 合并。
    /// 本地刚删但服务端尚未索引到的未绑定记录不做对账删除；已绑定服务端 record_id 的条目一旦从
    /// 服务端列表消失（外部恢复/过期清理）才从 macOS 废纸篓移除。
    @discardableResult
    private func pollServerRecycleBin() async -> Bool {
        trashLock.lock()
        if trashPollInFlight { trashLock.unlock(); return false }
        trashPollInFlight = true
        trashLock.unlock()
        defer {
            trashLock.lock()
            trashPollInFlight = false
            trashLock.unlock()
        }
        do {
            let serverItems = try await withClient { try await $0.listRecycleBin() }
            mergeServerRecycleItems(serverItems)
            return true
        } catch {
            Self.log.info("夸克服务端回收站同步跳过: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func mergeServerRecycleItems(_ serverItems: [QuarkRecycleItem]) {
        let trashRaw = NSFileProviderItemIdentifier.trashContainer.rawValue
        let existing = snapshotTrashedRecords()
        var serverByID: [String: QuarkRecycleItem] = [:]
        for s in serverItems where serverByID[s.recordID] == nil { serverByID[s.recordID] = s }

        var updates: [String: TrashedRecord] = [:]
        var itemsToUpsert: [QuarkItem] = []
        var removeKeys = Set<String>()
        var boundServerIDs = Set<String>()
        var usedExistingKeys = Set<String>()

        // 1) 已绑定 recordID 的记录：仍在列表则保留；已不在列表则说明在别处被恢复/清除，移除出废纸篓
        for (key, r) in existing {
            guard let rid = r.recordID else { continue }
            usedExistingKeys.insert(key)
            if let s = serverByID[rid] {
                boundServerIDs.insert(rid)
                var merged = r
                if merged.fid == nil, !s.fid.isEmpty {
                    merged = TrashedRecord(path: r.path, name: r.name, isDirectory: r.isDirectory,
                                           size: r.size, mtime: r.mtime, parentID: r.parentID ?? trashRaw,
                                           recordID: rid, fid: s.fid, pdirFid: s.pdirFid)
                    updates[key] = merged
                }
                itemsToUpsert.append(trashedItem(key: key, record: merged))
            } else {
                removeKeys.insert(key)
            }
        }

        // 2) 未绑定的服务端条目：优先按 fid、其次唯一同名同类型匹配本机刚删的未绑定记录，复用其原 identifier
        for s in serverItems where !boundServerIDs.contains(s.recordID) {
            boundServerIDs.insert(s.recordID)
            let candidates = existing.filter { key, r in
                !usedExistingKeys.contains(key) && r.recordID == nil
                    && (r.parentID ?? trashRaw) == trashRaw
                    && r.name == s.name && r.isDirectory == s.isDirectory
                    && (s.isDirectory || r.size == 0 || s.size == 0 || r.size == s.size)
            }
            let fidMatches = candidates.filter { _, r in s.fid.isEmpty || r.fid == s.fid }
            let chosenKey: String? = !fidMatches.isEmpty
                ? fidMatches.keys.sorted().first
                : (candidates.count == 1 ? candidates.keys.first : nil)

            if let key = chosenKey, let r = existing[key] {
                usedExistingKeys.insert(key)
                let merged = TrashedRecord(
                    path: r.path, name: r.name, isDirectory: r.isDirectory, size: r.size, mtime: r.mtime,
                    parentID: trashRaw, recordID: s.recordID,
                    fid: r.fid ?? (s.fid.isEmpty ? nil : s.fid), pdirFid: s.pdirFid)
                updates[key] = merged
                itemsToUpsert.append(trashedItem(key: key, record: merged))
            } else {
                let key = "t" + s.recordID
                let rec = TrashedRecord(
                    path: Self.serverTrashedPathPrefix + s.recordID, name: s.name,
                    isDirectory: s.isDirectory, size: s.size,
                    mtime: s.mtime.timeIntervalSince1970, parentID: trashRaw,
                    recordID: s.recordID, fid: s.fid.isEmpty ? nil : s.fid, pdirFid: s.pdirFid)
                updates[key] = rec
                itemsToUpsert.append(trashedItem(key: key, record: rec))
            }
        }

        applyTrashedMerge(updates: updates, removeRootKeys: removeKeys)
        if !removeKeys.isEmpty { removeTrashedKeysFromWorkingSet(removeKeys) }
        if !itemsToUpsert.isEmpty { applyWorkingSetChanges(removingPaths: [], upserting: itemsToUpsert) }
        if !removeKeys.isEmpty || !updates.isEmpty {
            Self.log.info("夸克回收站同步: 服务端 \(serverItems.count, privacy: .public) 条, 更新 \(updates.count, privacy: .public), 移除 \(removeKeys.count, privacy: .public)")
        }
    }

    /// 将废纸篓条目恢复到夸克网盘：调 recycle/recover 异步恢复接口（服务端恢复到原父目录），再更新本地工作集
    private func restoreTrashedItem(item: NSFileProviderItem, record t: TrashedRecord) async throws -> QuarkItem {
        let key = item.itemIdentifier.rawValue
        var recordID = t.recordID
        if recordID == nil {
            _ = await pollServerRecycleBin()
            recordID = trashedRecord(forKey: key)?.recordID
        }
        let latest = trashedRecord(forKey: key) ?? t
        guard let recordID else {
            throw QuarkErrors.serverUnreachable("未在夸克回收站找到该条目记录，无法恢复")
        }
        do {
            try await withClient { try await $0.recoverFromRecycle(recordIDs: [recordID]) }
        } catch {
            // 大目录恢复任务可能轮询超时；若服务端回收站已无该记录说明恢复已完成
            let remaining = try? await withClient { try await $0.listRecycleBin() }
            if remaining == nil || remaining!.contains(where: { $0.recordID == recordID }) {
                throw error
            }
        }

        let c = try await ensureClient()
        let decodedOriginal = itemID.decode(item.itemIdentifier)
        let originalPath = decodedOriginal ?? (latest.path.hasPrefix(Self.serverTrashedPathPrefix) ? nil : latest.path)
        let originalParentPath = originalPath.map { ItemID.parentPath(of: $0) ?? "" }
        var restoredPath: String? = nil
        if let parentPath = originalParentPath {
            let listed = (try? await c.list(parentPath.isEmpty ? nil : parentPath)) ?? []
            if let found = listed.first(where: { latest.fid != nil && $0.fid == latest.fid })
                ?? listed.first(where: { $0.name == latest.name && $0.isDirectory == latest.isDirectory }) {
                restoredPath = found.path
                insert(found)
            }
        }
        if restoredPath == nil, let parentPath = originalParentPath, !parentPath.isEmpty {
            let rootListed = (try? await c.list(nil)) ?? []
            if let found = rootListed.first(where: { latest.fid != nil && $0.fid == latest.fid })
                ?? rootListed.first(where: { $0.name == latest.name && $0.isDirectory == latest.isDirectory }) {
                restoredPath = found.path
                insert(found)
            }
        }
        let finalPath = restoredPath ?? originalPath ?? latest.name
        let finalName = (finalPath as NSString).lastPathComponent
        let displayName = finalName.isEmpty ? latest.name : finalName
        let pid = ItemID.parentPath(of: finalPath).map(itemID.encode) ?? .rootContainer
        let canonicalID = itemID.encode(finalPath)
        let targetID = (item.itemIdentifier.rawValue.hasPrefix("t") && canonicalID.rawValue != key)
            ? canonicalID : item.itemIdentifier
        let targetKey = targetID.rawValue
        let restoredItem = QuarkItem(
            identifier: targetID, remotePath: finalPath, name: displayName, parentID: pid,
            isDirectory: latest.isDirectory, size: latest.isDirectory ? 0 : latest.size,
            mtime: Date(timeIntervalSince1970: latest.mtime))

        removeTrashedRecords(rootKeys: [key])
        if pid != .rootContainer {
            await ensureConnectedToWorkingSet(containerID: pid)
        }
        if targetKey != key {
            // 改挂规范路径 ID：先把 wsStore 内直接子项改挂到新父 ID，再移除旧废纸篓 key（含旧 key 残留墓碑清理）
            wsLock.lock()
            let childKeys = wsStore.filter { $0.value.parentItemIdentifier.rawValue == key }.map { $0.key }
            for ck in childKeys {
                guard let old = wsStore[ck] else { continue }
                wsStore[ck] = QuarkItem(identifier: old.identifier, remotePath: old.remotePath,
                                             name: old.name, parentID: targetID,
                                             isDirectory: old.isDirectory, size: old.byteSize, mtime: old.modified)
            }
            wsStore.removeValue(forKey: key)
            wsVersion &+= 1
            wsTombstones[key] = wsVersion
            wsDeltas.append((wsVersion, [], [key]))
            wsLock.unlock()
            signalWorkingSet()
        }
        applyWorkingSetChanges(removingPaths: [], upserting: [restoredItem])
        Self.log.info("已从夸克回收站恢复 \(displayName, privacy: .public) → \(finalPath, privacy: .public)")
        return restoredItem
    }

    /// 返回工作集精确增量。增量链断裂（或进程重启）时回退下发当前全量 + 已知墓碑删除推进锚点收敛，
    /// 绝不抛 syncAnchorExpired——否则 fileproviderd 会陷入 streamReset，卡死所有子目录物化。
    func workingSetChanges(from anchor: NSFileProviderSyncAnchor)
        -> Result<(updates: [QuarkItem], deletions: [NSFileProviderItemIdentifier],
                   newAnchor: NSFileProviderSyncAnchor), Error> {
        wsLock.lock(); defer { wsLock.unlock() }
        let v = String(data: anchor.rawValue, encoding: .utf8)
            .flatMap { $0.hasPrefix("ws-") ? UInt64($0.dropFirst(3)) : nil }
        if let v, v == wsVersion {
            return .success(([], [], wsAnchorData(wsVersion)))
        }
        if let v, v > 0, v < wsVersion {
            let diff = wsVersion - v
            let applicable = wsDeltas.filter { d in d.version > v && d.version <= wsVersion }
                .sorted { $0.version < $1.version }
            if UInt64(applicable.count) == diff,
               applicable.first?.version == v + 1,
               applicable.last?.version == wsVersion {
                var upserts = Set<String>()
                var deletes = Set<String>()
                for d in applicable {
                    for u in d.upserted { deletes.remove(u); upserts.insert(u) }
                    for del in d.deleted { upserts.remove(del); deletes.insert(del) }
                }
                let updates = upserts.compactMap { wsStore[$0] }
                let delIDs = deletes.compactMap { wsStore[$0] == nil ? NSFileProviderItemIdentifier(rawValue: $0) : nil }
                return .success((updates, delIDs, wsAnchorData(wsVersion)))
            }
        }
        // 回退全量同步：附带自客户端锚点以来的墓碑删除，防止 fileproviderd 残留已删除条目
        let deadIDs: Set<String>
        if let v, v > 0 {
            deadIDs = Set(wsTombstones.filter { $0.value > v && wsStore[$0.key] == nil }.map { $0.key })
        } else {
            deadIDs = Set(wsTombstones.keys.filter { wsStore[$0] == nil })
        }
        return .success((Array(wsStore.values), deadIDs.map { NSFileProviderItemIdentifier(rawValue: $0) }, wsAnchorData(wsVersion)))
    }

    /// 扩展启动时做两级浅遍历，预填工作集（Spotlight 可见性）
    private func warmUpWorkingSet() {
        wsLock.lock()
        if warmUpDone { wsLock.unlock(); return }
        warmUpDone = true
        wsLock.unlock()
        Task {
            guard let c = try? await ensureClient() else { return }
            var all: [QuarkItem] = []
            do {
                let entries = try await c.list(nil)
                entries.forEach(insert)
                all.append(contentsOf: entries.map { QuarkItem(entry: $0, parent: .rootContainer, itemID: itemID) })
            } catch { return }
            var pending = all.filter { $0.isDirectory }.compactMap { $0.remotePath }
            var budget = 3000
            for _ in 0..<2 {
                guard budget > 0 else { break }
                var next: [String] = []
                for p in pending {
                    guard budget > 0 else { break }
                    guard let entries = try? await c.list(p) else { continue }
                    for e in entries {
                        budget -= 1
                        all.append(QuarkItem(entry: e, parent: itemID.encode(p), itemID: itemID))
                        if e.isDirectory { next.append(e.path) }
                        if budget <= 0 { break }
                    }
                }
                pending = next
            }
            all.append(contentsOf: trashedWorkingSetItems())
            if wsHasContent() {
                feedWorkingSet(all) // 合并浏览中已积累的条目
            } else {
                wsPrime(all) // 首次填充：直接写入并推进锚点
            }
        }
    }

    private func wsHasContent() -> Bool {
        wsLock.lock(); defer { wsLock.unlock() }
        return !wsStore.isEmpty
    }

    private func wsPrime(_ items: [QuarkItem]) {
        wsLock.lock()
        for i in items { wsStore[i.identifier.rawValue] = i }
        let orphans = Self.disconnectedKeys(in: wsStore)
        for k in orphans { wsStore.removeValue(forKey: k) }
        wsVersion &+= 1
        wsDeltas.append((wsVersion, Set(items.map { $0.identifier.rawValue }), []))
        if wsDeltas.count > 64 { wsDeltas.removeFirst(wsDeltas.count - 64) }
        wsLock.unlock()
        signalWorkingSet()
    }

    // MARK: - 缩略图
}

extension FileProviderExtension: NSFileProviderThumbnailing {
    func fetchThumbnails(for itemIdentifiers: [NSFileProviderItemIdentifier],
                         requestedSize size: CGSize,
                         perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
                         completionHandler: @escaping (Error?) -> Void) -> Progress {
        Self.log.info("fetchThumbnails \(itemIdentifiers.count, privacy: .public) 项 size=\(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)")
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        Task {
            do {
                let c = try await ensureClient()
                var okCount = 0
                // 分批并发拉取（每批 6 项），避免整目录串行等待 RTT
                for start in stride(from: 0, to: itemIdentifiers.count, by: 6) {
                    if progress.isCancelled { break }
                    let batch = Array(itemIdentifiers[start..<min(start + 6, itemIdentifiers.count)])
                    await withTaskGroup(of: (NSFileProviderItemIdentifier, Data?).self) { group in
                        for id in batch {
                            group.addTask { [self] in
                                var data: Data? = nil
                                if let path = itemID.decode(id) {
                                    // 图片/视频等：统一走 TV 列表内嵌 CDN 缩略图（自带签名，不依赖网页 Cookie）
                                    data = try? await partialFetcher.remoteThumbnail(path: path)
                                    let ext = (path as NSString).pathExtension.lowercased()
                                    if data == nil, Self.imageThumbExtensions.contains(ext) {
                                        // TV 缩略图缺失/失效时，补试网页列表接口的缩略图字段（只拉图不拉原文件）
                                        data = await self.fetchWebThumbnail(c, path: path)
                                    }
                                    if data == nil {
                                        if Self.localThumbExtensions.contains(ext) || Self.imageThumbExtensions.contains(ext) {
                                            data = await self.generateLocalThumbnail(
                                                c, path: path, requestedLongest: max(size.width, size.height))
                                        }
                                    }
                                }
                                return (id, data)
                            }
                        }
                        for await (id, data) in group {
                            if let data {
                                okCount += 1
                                perThumbnailCompletionHandler(id, data, nil)
                            } else if progress.isCancelled {
                                perThumbnailCompletionHandler(id, nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                            } else {
                                // 回传错误而非 (nil, nil)，避免系统把临时失败当"服务端无缩略图"写入负缓存
                                perThumbnailCompletionHandler(id, nil, QuarkErrors.serverUnreachable("缩略图暂时获取失败"))
                            }
                            progress.completedUnitCount += 1
                        }
                    }
                }
                Self.log.info("fetchThumbnails 完成 \(okCount, privacy: .public)/\(itemIdentifiers.count, privacy: .public)")
                completionHandler(nil)
            } catch {
                Self.log.error("fetchThumbnails 失败: \(String(describing: error), privacy: .public)")
                completionHandler(QuarkErrors.map(error))
            }
        }
        return progress
    }

    private static let imageThumbExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "webp", "heic", "heif", "tiff", "tif",
    ]

    /// 网盘不提供缩略图、需下载后本地生成的文档类型
    private static let localThumbExtensions: Set<String> = [
        "pdf", "doc", "docx", "ppt", "pptx", "xls", "xlsx",
        "pages", "numbers", "key", "rtf", "txt",
    ]

    /// 本地生成缩略图的下载大小上限：超过则放弃（避免为图标拖全量下载）
    private static let localThumbMaxSize: Int64 = 64 * 1024 * 1024

    /// 下载文件到临时目录后用 QuickLook 生成缩略图。仅在 Finder 请求可见条目时触发，
    /// 且系统按 contentVersion 缓存结果，同一文件不会反复生成。
    private func generateLocalThumbnail(_ c: QuarkClient, path: String, requestedLongest: CGFloat) async -> Data? {
        let maxLocalMB = settings.localThumbMaxMB
        guard maxLocalMB > 0 else {
            Self.log.info("本地缩略图跳过（配置已关闭）path=\(path, privacy: .public)")
            return nil
        }
        var isDir = entry(for: path)?.isDirectory ?? false
        var size = entry(for: path)?.size ?? 0
        if entry(for: path) == nil || size <= 0 {
            let parent = (path as NSString).deletingLastPathComponent
            if let listed = try? await c.list(parent.isEmpty ? nil : parent),
               let hit = listed.first(where: { $0.path == path || $0.name == (path as NSString).lastPathComponent }) {
                insert(hit)
                isDir = hit.isDirectory
                size = hit.size
            }
        }
        let maxBytes = Int64(maxLocalMB) * 1024 * 1024
        guard !isDir, size > 0, size <= maxBytes else {
            Self.log.info("本地缩略图跳过 \(path, privacy: .public): isDir=\(isDir, privacy: .public) size=\(size, privacy: .public)")
            return nil
        }
        do {
            let tmpDir = try NSFileProviderManager(for: domain)!.temporaryDirectoryURL()
            let ext = (path as NSString).pathExtension
            let extLower = ext.lowercased()
            let tmpURL = tmpDir.appendingPathComponent(UUID().uuidString + (ext.isEmpty ? "" : ".\(ext)"))
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            Self.log.info("本地缩略图开始下载生成 \(path, privacy: .public) size=\(size, privacy: .public)")
            try await c.download(to: tmpURL, remotePath: path, expectedSize: size)

            if Self.imageThumbExtensions.contains(extLower) {
                if let jpg = Self.renderImageJPEG(tmpURL: tmpURL, maxPixel: min(max(requestedLongest, 512), 2048)),
                   jpg.count > 100 {
                    return jpg
                }
                let head = (try? Data(contentsOf: tmpURL))?.prefix(16).map { String(format: "%02x", $0) }.joined() ?? "nil"
                Self.log.info("图片直接解码转 JPEG 失败，尝试 QL path=\(path, privacy: .public) head16=\(head, privacy: .public)")
            }

            let side = min(max(requestedLongest, 256), 2048)
            let req = QLThumbnailGenerator.Request(fileAt: tmpURL,
                                                   size: CGSize(width: side, height: side),
                                                   scale: 1,
                                                   representationTypes: [.thumbnail])
            let outURL = tmpDir.appendingPathComponent(UUID().uuidString + ".jpg")
            defer { try? FileManager.default.removeItem(at: outURL) }
            try await QLThumbnailGenerator.shared.saveBestRepresentation(for: req, to: outURL, as: .jpeg)
            let data = try Data(contentsOf: outURL)
            if data.count <= 100 {
                Self.log.info("本地缩略图产物过小 \(path, privacy: .public) bytes=\(data.count, privacy: .public)")
                return nil
            }
            return data
        } catch {
            Self.log.info("本地缩略图生成失败 \(path, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func fetchWebThumbnail(_ c: QuarkClient, path: String) async -> Data? {
        let parent = (path as NSString).deletingLastPathComponent
        guard let list = try? await c.list(parent.isEmpty ? nil : parent),
              let hit = list.first(where: { $0.path == path || $0.name == (path as NSString).lastPathComponent }) else {
            return nil
        }
        insert(hit)
        guard hit.thumbnailURL != nil else {
            Self.log.info("网页列表无缩略图URL path=\(path, privacy: .public)")
            return nil
        }
        if let data = try? await c.thumbnailData(for: hit) {
            return data
        }
        Self.log.info("网页列表缩略图拉取失败 path=\(path, privacy: .public)")
        return nil
    }

    static func renderImageJPEG(tmpURL: URL, maxPixel: CGFloat) -> Data? {
        guard let image = NSImage(contentsOf: tmpURL),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width > 0, cg.height > 0 else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let s = min(1, maxPixel / max(w, h))
        let tw = max(1, Int((w * s).rounded())), th = max(1, Int((h * s).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: tw, pixelsHigh: th,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: tw, height: th),
                   from: NSRect(x: 0, y: 0, width: w, height: h), operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}

// MARK: - 按需分片拉取（TV method=download 原文件链支持 Range 206，见 PROTOCOL.md 9.1）

private enum PartialFetchError: LocalizedError {
    case badStatus(Int)
    case badContentRange(String)
    case badLength(got: Int, expected: Int)
    case staleLink(Int)

    var errorDescription: String? {
        switch self {
        case .badStatus(let s): return "夸克分片请求返回非 206 状态: HTTP \(s)"
        case .badContentRange(let cr): return "夸克分片 Content-Range 不匹配: \(cr)"
        case .badLength(let g, let e): return "夸克分片长度不符: 收到 \(g) 期望 \(e)"
        case .staleLink(let s): return "夸克原文件下载链接已失效 (HTTP \(s))"
        }
    }
}

/// 跟踪在途分片 Task（一个条目可能有多路并发分片，不占用单值 inFlightDownloads）
final class PartialFetchRegistry {
    private let lock = NSLock()
    private var tasks: [UUID: (item: NSFileProviderItemIdentifier, path: String, task: Task<Void, Never>)] = [:]

    func register(id: UUID, item: NSFileProviderItemIdentifier, path: String, task: Task<Void, Never>) {
        lock.lock(); tasks[id] = (item, path, task); lock.unlock()
    }

    func unregister(id: UUID) {
        lock.lock(); tasks.removeValue(forKey: id); lock.unlock()
    }

    func cancelItem(_ item: NSFileProviderItemIdentifier) {
        lock.lock()
        let keys = tasks.keys.filter { tasks[$0]?.item == item }
        let hits = keys.compactMap { tasks[$0] }
        for k in keys { tasks.removeValue(forKey: k) }
        lock.unlock()
        for h in hits { h.task.cancel() }
    }

    func cancelPaths(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        lock.lock()
        let keys = tasks.keys.filter { tasks[$0].map { paths.contains($0.path) } ?? false }
        let hits = keys.compactMap { tasks[$0] }
        for k in keys { tasks.removeValue(forKey: k) }
        lock.unlock()
        for h in hits { h.task.cancel() }
    }

    func cancelAll() {
        lock.lock()
        let all = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        for t in all { t.task.cancel() }
    }
}

/// 单个分片请求的状态与一次性 continuation（取消先于 task 赋值到达也不会漏取消）
private final class RangeTaskHandler {
    private let lock = NSLock()
    private let start: Int64
    private let endExclusive: Int64
    private let expectedCount: Int
    private let expectedContentRange: String
    private let totalSize: Int64
    private let progress: Progress
    private let onProgress: ((Int64) -> Void)?
    private let timeoutSec: TimeInterval
    private var buffer = Data()
    private var done = false
    private var cancelled = false
    private var dataTask: URLSessionDataTask?
    private var continuation: CheckedContinuation<Data, Error>?

    init(start: Int64, endExclusive: Int64, totalSize: Int64, progress: Progress,
         onProgress: ((Int64) -> Void)? = nil, timeoutSec: TimeInterval = 30) {
        self.timeoutSec = timeoutSec
        self.start = start
        self.endExclusive = endExclusive
        self.expectedCount = Int(endExclusive - start)
        self.totalSize = totalSize
        self.expectedContentRange = "bytes\(start)-\(endExclusive - 1)/\(totalSize)"
        self.progress = progress
        self.onProgress = onProgress
        self.buffer.reserveCapacity(self.expectedCount)
    }

    func run(url: URL, session: URLSession, delegate: RangeSessionDelegate) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpShouldHandleCookies = false
        req.setValue("bytes=\(start)-\(endExclusive - 1)", forHTTPHeaderField: "Range")
        req.setValue(QuarkTVClient.downloadUserAgent, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = timeoutSec
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
                let task = session.dataTask(with: req)
                lock.lock()
                if done {
                    lock.unlock()
                    task.cancel()
                    return
                }
                continuation = c
                dataTask = task
                delegate.register(self, for: task.taskIdentifier)
                let shouldCancel = cancelled
                lock.unlock()
                if shouldCancel { task.cancel(); return }
                progress.totalUnitCount = Int64(expectedCount)
                progress.completedUnitCount = 0
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = dataTask
        lock.unlock()
        t?.cancel()
    }

    func handleResponse(_ h: HTTPURLResponse) -> URLSession.ResponseDisposition {
        let s = h.statusCode
        if s == 401 || s == 403 || s == 412 {
            finish(.failure(PartialFetchError.staleLink(s)))
            return .cancel
        }
        guard s == 206 else {
            // 绝不接受 200 全量流当分片（夸克 Web 链若混入会整文件回传）
            finish(.failure(PartialFetchError.badStatus(s)))
            return .cancel
        }
        let rawCR = (h.value(forHTTPHeaderField: "Content-Range") ?? "")
            .replacingOccurrences(of: " ", with: "")
        guard rawCR == expectedContentRange else {
            finish(.failure(PartialFetchError.badContentRange(h.value(forHTTPHeaderField: "Content-Range") ?? "nil")))
            return .cancel
        }
        return .allow
    }

    /// 返回 false 表示字节越界需中止传输
    func handleData(_ data: Data) -> Bool {
        lock.lock()
        let overflow = buffer.count + data.count > expectedCount
        if !overflow { buffer.append(data) }
        let completed = buffer.count
        lock.unlock()
        if overflow {
            finish(.failure(PartialFetchError.badLength(got: completed, expected: expectedCount)))
            return false
        }
        progress.completedUnitCount = Int64(completed)
        onProgress?(Int64(completed))
        return true
    }

    func complete(error: Error?) {
        lock.lock()
        if done { lock.unlock(); return }
        let snap = buffer
        lock.unlock()
        if let error { finish(.failure(error)); return }
        guard snap.count == expectedCount else {
            finish(.failure(PartialFetchError.badLength(got: snap.count, expected: expectedCount)))
            return
        }
        progress.completedUnitCount = Int64(expectedCount)
        onProgress?(Int64(expectedCount))
        finish(.success(snap))
    }

    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let c = continuation
        continuation = nil
        lock.unlock()
        switch result {
        case .success(let d): c?.resume(returning: d)
        case .failure(let e): c?.resume(throwing: e)
        }
    }

    // MARK: Session 回调的惰性注册管理（由 RangeSessionDelegate 调用）

    func isFinished() -> Bool { lock.lock(); defer { lock.unlock() }; return done }
}

private final class RangeSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [Int: RangeTaskHandler] = [:]

    func register(_ h: RangeTaskHandler, for taskID: Int) {
        lock.lock(); handlers[taskID] = h; lock.unlock()
    }

    private func lookup(_ taskID: Int) -> RangeTaskHandler? {
        lock.lock(); defer { lock.unlock() }
        return handlers[taskID]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // 保留 Range 与 UA 跟随重定向
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let h = lookup(dataTask.taskIdentifier), let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); return
        }
        let disp = h.handleResponse(http)
        if disp != .allow { dataTask.cancel() }
        completionHandler(disp)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let h = lookup(dataTask.taskIdentifier) else { return }
        if !h.handleData(data) { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let h = lookup(task.taskIdentifier) else { return }
        lock.lock(); handlers.removeValue(forKey: task.taskIdentifier); lock.unlock()
        h.complete(error: error)
    }
}

/// 整文件分块下载的共享状态：分块派发、稀疏偏移写入、累计进度与当前直链（@unchecked Sendable 由 NSLock 保护）
private final class FullDownloadState: @unchecked Sendable {
    private let lock = NSLock()
    private let totalSize: Int64
    private let chunkCount: Int
    private let chunkSize: Int64
    private let progress: Progress
    private var nextIndex = 0
    private var perChunkBytes: [Int: Int64] = [:]
    private var completedTotal: Int64 = 0
    private var currentURL: String
    private let fh: FileHandle
    private let destURL: URL
    private var closed = false

    init(url: String, totalSize: Int64, chunkSize: Int64, fh: FileHandle, destURL: URL, progress: Progress) {
        self.currentURL = url
        self.totalSize = totalSize
        self.chunkSize = chunkSize
        self.chunkCount = Int((totalSize + chunkSize - 1) / chunkSize)
        self.fh = fh
        self.destURL = destURL
        self.progress = progress
    }

    func nextChunk() -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard nextIndex < chunkCount else { return nil }
        let idx = nextIndex
        nextIndex += 1
        return idx
    }

    func url() -> String {
        lock.lock(); defer { lock.unlock() }
        return currentURL
    }

    func setURL(_ u: String) {
        lock.lock(); currentURL = u; lock.unlock()
    }

    func recordProgress(chunk: Int, bytes: Int64) {
        lock.lock()
        let old = perChunkBytes[chunk] ?? 0
        if bytes > old {
            perChunkBytes[chunk] = bytes
            completedTotal += bytes - old
            progress.completedUnitCount = completedTotal
        }
        lock.unlock()
    }

    func write(_ data: Data, at offset: Int64) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw CancellationError() }
        try fh.seek(toOffset: UInt64(offset))
        try fh.write(contentsOf: data)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? fh.synchronize()
        try? fh.close()
    }

    func closeAndRemove() {
        close()
        try? FileManager.default.removeItem(at: destURL)
    }
}

actor QuarkPartialFetcher {
    private let tv: QuarkTVClient
    private let configProvider: () -> QuarkConfig?
    private let settingsProvider: () -> ProviderSettings
    private let rangeDelegate = RangeSessionDelegate()
    private let rangeSession: URLSession

    private var dirCache: [String: (entries: [QuarkTVFile], at: Date)] = [:]
    private var fidCache: [String: String] = [:]
    private var linkCache: [String: (url: String, size: Int64, at: Date)] = [:]
    private var linkRefreshTask: Task<(url: String, size: Int64), Error>?
    private var tokenRefreshTask: Task<Bool, Never>?

    private var thumbDirCache: [String: (entries: [QuarkTVFile], at: Date)] = [:]
    private let thumbDataCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.countLimit = 1000
        return c
    }()
    private let thumbSession: URLSession

    init(tv: QuarkTVClient,
         configProvider: @escaping () -> QuarkConfig? = { SharedConfig.load(accountID: AccountStore.defaultAccountID) },
         settingsProvider: @escaping () -> ProviderSettings = { ProviderSettingsStore.settings(forAccountID: AccountStore.defaultAccountID) }) {
        self.tv = tv
        self.configProvider = configProvider
        self.settingsProvider = settingsProvider
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 90
        self.rangeSession = URLSession(configuration: cfg, delegate: rangeDelegate, delegateQueue: nil)
        let tcfg = URLSessionConfiguration.ephemeral
        tcfg.httpCookieStorage = nil
        tcfg.httpCookieAcceptPolicy = .never
        tcfg.urlCache = nil
        tcfg.timeoutIntervalForRequest = 20
        tcfg.timeoutIntervalForResource = 30
        self.thumbSession = URLSession(configuration: tcfg)
    }

    /// 拉取远端缩略图：走 TV method=list 返回的 thumbnail_url / big_thumbnail_url（自带 auth_key 签名，
    /// 约 3 小时有效），CDN 直连无需网页 Cookie；URL 过期（401/403）时重列目录刷新 URL 重试一次。
    func remoteThumbnail(path: String) async throws -> Data? {
        if let cached = thumbDataCache.object(forKey: path as NSString) {
            return cached as Data
        }
        let parentPath = (path as NSString).deletingLastPathComponent
        let parentFid = parentPath.isEmpty ? "0" : try await resolveFID(path: parentPath)
        let fileName = (path as NSString).lastPathComponent

        for attempt in 0..<2 {
            let entries: [QuarkTVFile]
            if attempt == 0, let c = thumbDirCache[parentFid], Date().timeIntervalSince(c.at) < TimeInterval(settingsProvider().thumbDirCacheTTLMin * 60) {
                entries = c.entries
            } else {
                entries = try await tvList(fid: parentFid)
                thumbDirCache[parentFid] = (entries, Date())
            }
            guard let hit = entries.first(where: { $0.filename == fileName }), !hit.isDir else {
                FileProviderExtension.log.info("远端缩略图未匹配到条目 path=\(path, privacy: .public)")
                return nil
            }
            let candidates = [hit.thumbnailURL, hit.bigThumbnailURL].compactMap { $0 }
            for urlStr in candidates {
                if let data = await fetchThumbImage(urlStr) {
                    thumbDataCache.setObject(data as NSData, forKey: path as NSString)
                    return data
                }
            }
            if candidates.isEmpty {
                FileProviderExtension.log.info("远端缩略图无候选URL path=\(path, privacy: .public)")
                return nil
            }
            FileProviderExtension.log.info("远端缩略图候选URL均不可用 path=\(path, privacy: .public)")
        }
        return nil
    }

    private func fetchThumbImage(_ urlStr: String) async -> Data? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.httpShouldHandleCookies = false
        req.setValue(QuarkTVClient.downloadUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await thumbSession.data(for: req) else {
            FileProviderExtension.log.info("远端缩略图网络请求失败 url=\(url.host ?? "", privacy: .public)")
            return nil
        }
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            FileProviderExtension.log.info("远端缩略图 HTTP \( (resp as? HTTPURLResponse)?.statusCode ?? -1, privacy: .public)")
            return nil
        }
        guard QuarkClient.isImageMagic(data) else {
            FileProviderExtension.log.info("远端缩略图非支持图片魔数 bytes=\(data.count, privacy: .public)")
            return nil
        }
        return data
    }

    /// token 刷新单飞：并发分片同时发现 token 失效时只刷新一次，避免互相覆盖 refresh_token
    private func ensureToken(forceRefresh: Bool) async throws {
        if !forceRefresh, await tv.verify() { return }
        if tokenRefreshTask == nil {
            let tvRef = tv
            tokenRefreshTask = Task<Bool, Never> {
                do {
                    try await tvRef.refresh()
                    return await tvRef.verify()
                } catch { return false }
            }
        }
        let ok = await tokenRefreshTask?.value ?? false
        tokenRefreshTask = nil
        guard ok else {
            throw QuarkTVError.badResponse("TV token 失效且自动刷新失败，请在 QuarkPan 中扫码登录")
        }
    }

    private func tvList(fid: String) async throws -> [QuarkTVFile] {
        do {
            return try await tv.list(fid: fid)
        } catch {
            if !(await tv.verify()) {
                try await ensureToken(forceRefresh: true)
                return try await tv.list(fid: fid)
            }
            throw error
        }
    }

    private func tvDownloadURL(fid: String) async throws -> (url: String, size: Int64) {
        do {
            return try await tv.downloadOriginalURL(fid: fid)
        } catch {
            if !(await tv.verify()) {
                try await ensureToken(forceRefresh: true)
                return try await tv.downloadOriginalURL(fid: fid)
            }
            throw error
        }
    }

    private func resolveFID(path: String) async throws -> String {
        if let f = fidCache[path] { return f }
        var cur = "0"
        let segments = path.split(separator: "/").map(String.init)
        for (idx, seg) in segments.enumerated() {
            let entries: [QuarkTVFile]
            if let c = dirCache[cur], Date().timeIntervalSince(c.at) < 60 {
                entries = c.entries
            } else {
                entries = try await tvList(fid: cur)
                dirCache[cur] = (entries, Date())
            }
            guard let hit = entries.first(where: { $0.filename == seg }) else {
                throw QuarkTVError.badResponse("TV 目录未找到路径段: \(seg)")
            }
            // 中间段应为目录
            if idx < segments.count - 1 && !hit.isDir {
                throw QuarkTVError.badResponse("路径段不是目录: \(seg)")
            }
            cur = hit.fid
        }
        fidCache[path] = cur
        return cur
    }

    private func linkForFID(_ fid: String, forceRefresh: Bool) async throws -> (url: String, size: Int64) {
        if !forceRefresh, let c = linkCache[fid], Date().timeIntervalSince(c.at) < 240 {
            return (c.url, c.size)
        }
        let link = try await tvDownloadURL(fid: fid)
        linkCache[fid] = (link.url, link.size, Date())
        return link
    }

    func linkInfo(path: String, forceRefresh: Bool = false) async throws -> (fid: String, url: String, size: Int64) {
        let fid = try await resolveFID(path: path)
        let link = try await linkForFID(fid, forceRefresh: forceRefresh)
        return (fid, link.url, link.size)
    }

    private func runRange(url: String, start: Int64, endExclusive: Int64, totalSize: Int64, progress: Progress,
                          onProgress: ((Int64) -> Void)? = nil) async throws -> Data {
        guard let u = URL(string: url) else {
            throw QuarkTVError.badResponse("download_url 非法")
        }
        let h = RangeTaskHandler(start: start, endExclusive: endExclusive, totalSize: totalSize,
                                 progress: progress, onProgress: onProgress,
                                 timeoutSec: TimeInterval(settingsProvider().partialTimeoutSec))
        return try await h.run(url: u, session: rangeSession, delegate: rangeDelegate)
    }

    /// 链接刷新单飞：多个并发分块同时遇到 401/403/412 时只取一次新直链
    private func refreshLinkSingleFlight(fid: String) async throws -> (url: String, size: Int64) {
        if let t = linkRefreshTask { return try await t.value }
        let t = Task<(url: String, size: Int64), Error> { [self] in
            try await self.tvDownloadURL(fid: fid)
        }
        linkRefreshTask = t
        defer { linkRefreshTask = nil }
        let link = try await t.value
        linkCache[fid] = (link.url, link.size, Date())
        return link
    }

    /// 整文件分块下载（TV method=download 原文件直链 + Range 206，4 并发 × 8 MB 稀疏写入）。
    /// 不使用裸 GET：TV CDN 对不带 Range 的 GET 全量流严重限速；每块严格校验 206 与 Content-Range。
    func fullDownload(path: String, to destURL: URL, expectedSize: Int64, progress: Progress) async throws -> Int64 {
        let info = try await linkInfo(path: path)
        let totalSize = info.size > 0 ? info.size : expectedSize
        guard totalSize > 0 else {
            throw PartialFetchError.badLength(got: 0, expected: Int(expectedSize))
        }
        progress.totalUnitCount = totalSize
        progress.completedUnitCount = 0

        let fm = FileManager.default
        if fm.fileExists(atPath: destURL.path) { try fm.removeItem(at: destURL) }
        guard fm.createFile(atPath: destURL.path, contents: nil) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError)
        }
        let fh = try FileHandle(forWritingTo: destURL)
        do {
            try fh.truncate(atOffset: UInt64(totalSize))
        } catch {
            try? fh.close()
            try? fm.removeItem(at: destURL)
            throw error
        }

        let dls = settingsProvider()
        let chunkSize: Int64 = Int64(max(4, dls.dlChunkMB)) * 1024 * 1024
        let state = FullDownloadState(url: info.url, totalSize: totalSize, chunkSize: chunkSize,
                                      fh: fh, destURL: destURL, progress: progress)
        do {
            let workers = min(max(1, dls.dlConcurrency), max(1, Int((totalSize + chunkSize - 1) / chunkSize)))
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<workers {
                    group.addTask { [self] in
                        while let idx = state.nextChunk() {
                            try Task.checkCancellation()
                            if progress.isCancelled { throw CancellationError() }
                            let start = Int64(idx) * chunkSize
                            let end = min(start + chunkSize, totalSize)
                            var attempt = 0
                            while true {
                                if Task.isCancelled || progress.isCancelled { throw CancellationError() }
                                do {
                                    let data = try await self.runRange(
                                        url: state.url(), start: start, endExclusive: end,
                                        totalSize: totalSize, progress: Progress(),
                                        onProgress: { bytes in state.recordProgress(chunk: idx, bytes: bytes) })
                                    try state.write(data, at: start)
                                    state.recordProgress(chunk: idx, bytes: end - start)
                                    break
                                } catch {
                                    if Task.isCancelled || progress.isCancelled || error is CancellationError
                                        || (error as NSError).code == NSURLErrorCancelled {
                                        throw CancellationError()
                                    }
                                    attempt += 1
                                    if attempt > 4 { throw error }
                                    if let pe = error as? PartialFetchError, case .staleLink = pe {
                                        let fresh = try await self.refreshLinkSingleFlight(fid: info.fid)
                                        state.setURL(fresh.url)
                                    } else {
                                        try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                                    }
                                }
                            }
                        }
                    }
                }
                try await group.waitForAll()
            }
            state.close()

            let attrs = try fm.attributesOfItem(atPath: destURL.path)
            let got = (attrs[.size] as? NSNumber)?.int64Value ?? -1
            guard got == totalSize else {
                throw PartialFetchError.badLength(got: Int(got), expected: Int(totalSize))
            }
            // 首 64 字节内容嗅探：拒绝混入的 JSON 错误体 / HTML 错误页
            if let rfh = try? FileHandle(forReadingFrom: destURL) {
                let head = try? rfh.read(upToCount: 64)
                try? rfh.close()
                if let head = head, let s = String(data: head, encoding: .utf8)?.lowercased(),
                   s.contains("errno") || s.contains("<html") {
                    throw PartialFetchError.badStatus(200)
                }
            }
            progress.completedUnitCount = totalSize
            return totalSize
        } catch {
            state.closeAndRemove()
            if Task.isCancelled || progress.isCancelled || error is CancellationError
                || (error as NSError).code == NSURLErrorCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    func fetchRange(fid: String, url: String, size: Int64, start: Int64, endExclusive: Int64, progress: Progress) async throws -> Data {
        do {
            return try await runRange(url: url, start: start, endExclusive: endExclusive, totalSize: size, progress: progress)
        } catch let e as PartialFetchError {
            if case .staleLink = e {
                // 链接过期或被限流：强制换新原文件链接后重试一次
                let fresh = try await linkForFID(fid, forceRefresh: true)
                progress.completedUnitCount = 0
                return try await runRange(url: fresh.url, start: start, endExclusive: endExclusive, totalSize: size, progress: progress)
            }
            throw e
        }
    }
}

extension FileProviderExtension: NSFileProviderPartialContentFetching {
    func fetchPartialContents(for itemIdentifier: NSFileProviderItemIdentifier,
                              version requestedVersion: NSFileProviderItemVersion,
                              request: NSFileProviderRequest,
                              minimalRange requestedRange: NSRange,
                              aligningTo alignment: Int,
                              options: NSFileProviderFetchContentsOptions,
                              completionHandler: @escaping (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let fetchID = UUID()
        guard let path = itemID.decode(itemIdentifier), !itemIdentifier.rawValue.isEmpty else {
            completionHandler(nil, nil, NSRange(location: 0, length: 0), [],
                              NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue))
            return progress
        }
        let task = Task {
            defer { partialRegistry.unregister(id: fetchID) }
            var tmpURL: URL?
            do {
                let align = Int64(max(alignment, 1))
                let start = Int64(requestedRange.location)
                let minLen = Int64(max(requestedRange.length, 1))
                let alignedStart = start - (start % align)

                let info = try await partialFetcher.linkInfo(path: path)
                var item: NSFileProviderItem = try await resolveItem(itemIdentifier)
                if let it = item as? QuarkItem, !it.isDirectory {
                    let placeholder = it.byteSize == 0 && it.modified.timeIntervalSince1970 <= 1
                    if placeholder || start + minLen > it.byteSize {
                        if let c0 = try? await ensureClient(),
                           let fixed = await healStaleSize(item: it, path: path, client: c0) {
                            item = fixed
                        }
                    }
                }
                // Range 的 Content-Range 总长度以 TV 原文件真值 info.size 为准；尺寸修正后必须同步写回 cache 和回传 item
                let fileSize: Int64 = info.size > 0 ? info.size : (item as? QuarkItem)?.byteSize ?? 0
                if let it = item as? QuarkItem, !it.isDirectory, fileSize != it.byteSize {
                    let mtime = it.modified.timeIntervalSince1970 > 0 ? it.modified : Date(timeIntervalSince1970: 1)
                    insert(QuarkEntry(name: it.name, path: path, fid: info.fid, isDirectory: false,
                                      size: fileSize, mtime: mtime, thumbnailURL: entry(for: path)?.thumbnailURL))
                    item = QuarkItem(identifier: it.identifier, remotePath: it.remotePath, name: it.name,
                                     parentID: it.parentID, isDirectory: false, size: fileSize, mtime: mtime,
                                     pinStore: itemID.pinStore)
                }

                let ps = settings
                var end = start + max(minLen, Int64(max(1, ps.partialMinMB)) * 1024 * 1024)
                end = min(end, fileSize)
                // 不覆盖到文件尾时，末端向下对齐到 alignment 倍数，防系统判非法重试
                if end < fileSize { end = max((end / align) * align, alignedStart + align) }
                end = min(end, max(alignedStart + Int64(max(16, ps.partialMaxMB)) * 1024 * 1024, start + minLen))
                if end < fileSize { end = max((end / align) * align, alignedStart + align) }
                let fetchLen = end - alignedStart
                guard fetchLen > 0, alignedStart < fileSize else {
                    throw PartialFetchError.badLength(got: Int(alignedStart), expected: Int(fileSize))
                }
                progress.totalUnitCount = fetchLen

                Self.log.info("分片拉取 \(path, privacy: .public) offset=\(alignedStart, privacy: .public) len=\(fetchLen, privacy: .public)")
                let data = try await partialFetcher.fetchRange(
                    fid: info.fid, url: info.url, size: fileSize,
                    start: alignedStart, endExclusive: end, progress: progress)
                if Task.isCancelled { throw CancellationError() }
                guard data.count == Int(fetchLen) else {
                    throw PartialFetchError.badLength(got: data.count, expected: Int(fetchLen))
                }

                let tmpDir = try NSFileProviderManager(for: domain)!.temporaryDirectoryURL()
                let outURL = tmpDir.appendingPathComponent(UUID().uuidString)
                tmpURL = outURL
                // 临时文件是原文件的稀疏镜像：数据必须写在绝对偏移 alignedStart 处，系统按 range 偏移拷贝
                FileManager.default.createFile(atPath: outURL.path, contents: nil)
                let fh = try FileHandle(forWritingTo: outURL)
                try fh.seek(toOffset: UInt64(alignedStart))
                try fh.write(contentsOf: data)
                try fh.close()
                tmpURL = nil // 交给系统消费
                progress.completedUnitCount = fetchLen
                // 尺寸与系统请求版本一致时沿用 requestedVersion，避免服务端 mtime 元数据微变被判远端内容更新而升级整文件快照
                if let qi = item as? QuarkItem,
                   let verStr = String(data: requestedVersion.contentVersion, encoding: .utf8),
                   let verSize = Int64(verStr.split(separator: "-").last ?? ""),
                   verSize == qi.byteSize {
                    qi.versionOverride = requestedVersion
                }
                completionHandler(outURL, item, NSRange(location: Int(alignedStart), length: data.count), [], nil)
            } catch {
                if let tmpURL { try? FileManager.default.removeItem(at: tmpURL) }
                // 取消类错误翻译成 NSUserCancelledError，避免 fileproviderd 弹"无法与帮助程序通信"
                if Task.isCancelled || error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    completionHandler(nil, nil, NSRange(location: 0, length: 0), [],
                                      NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                    return
                }
                Self.log.error("分片拉取失败 \(path, privacy: .public): \(String(describing: error), privacy: .public)")
                // fileproviderd 只接受 NSCocoaErrorDomain / NSFileProviderErrorDomain，自定义错误域会被判为
                // unsupported (CRIT) 并停摆该条目的分片通道；通用拉取失败回 serverUnreachable 供系统重试
                let nsErr = NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue)
                completionHandler(nil, nil, NSRange(location: 0, length: 0), [], nsErr)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        partialRegistry.register(id: fetchID, item: itemIdentifier, path: path, task: task)
        return progress
    }
}

@objc(RFCacheActionsProtocol)
protocol RFCacheActionsProtocol {
    func performCacheAction(_ action: String, reply: @escaping (Bool, String?) -> Void)
    func queryPinned(_ reply: @escaping (Bool) -> Void)
}

extension FileProviderExtension {
    func isPinnedForCacheService(_ itemIdentifier: NSFileProviderItemIdentifier) -> Bool {
        itemID.pinStore.isPinned(itemIdentifier)
    }
}

private final class CacheActionsServiceSource: NSObject, NSFileProviderServiceSource {
    let serviceName = NSFileProviderServiceName(rawValue: "com.guobin.fileprovider.cache-actions")
    private let handler: CacheActionsXPCHandler

    init(itemIdentifier: NSFileProviderItemIdentifier, provider: FileProviderExtension) {
        self.handler = CacheActionsXPCHandler(itemIdentifier: itemIdentifier, provider: provider)
        super.init()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        handler.listener.endpoint
    }
}

private final class CacheActionsXPCHandler: NSObject, RFCacheActionsProtocol, NSXPCListenerDelegate {
    let listener: NSXPCListener
    private let itemIdentifier: NSFileProviderItemIdentifier
    private weak var provider: FileProviderExtension?

    init(itemIdentifier: NSFileProviderItemIdentifier, provider: FileProviderExtension) {
        self.itemIdentifier = itemIdentifier
        self.provider = provider
        self.listener = NSXPCListener.anonymous()
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func performCacheAction(_ action: String, reply: @escaping (Bool, String?) -> Void) {
        guard let provider else {
            reply(false, "File Provider 扩展已停止")
            return
        }
        let actionID: NSFileProviderExtensionActionIdentifier
        switch action {
        case "pin": actionID = NSFileProviderExtensionActionIdentifier(rawValue: "com.guobin.quarkpan.action.pinItem")
        case "unpin": actionID = NSFileProviderExtensionActionIdentifier(rawValue: "com.guobin.quarkpan.action.unpinItem")
        case "evict": actionID = NSFileProviderExtensionActionIdentifier(rawValue: "com.guobin.quarkpan.action.evictCache")
        default:
            reply(false, "不支持的操作: \(action)")
            return
        }
        _ = provider.performAction(identifier: actionID, onItemsWithIdentifiers: [itemIdentifier]) { error in
            reply(error == nil, error?.localizedDescription)
        }
    }

    func queryPinned(_ reply: @escaping (Bool) -> Void) {
        reply(provider?.isPinnedForCacheService(itemIdentifier) ?? false)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: RFCacheActionsProtocol.self)
        newConnection.exportedObject = self
        newConnection.resume()
        return true
    }
}
