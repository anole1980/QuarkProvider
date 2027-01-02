import Foundation

/// 宿主与扩展共享的可配置项（对应 openspec/changes/rich-provider-settings）。
/// 全部字段提供与原先硬编码一致的默认值，旧 config.json 无 settings 键时解码为默认配置。
struct ProviderSettings: Codable, Equatable {
    var requestTimeoutSec: Int = 60
    var partialMinMB: Int = 2
    var partialMaxMB: Int = 64
    var partialTimeoutSec: Int = 30
    var uploadChunkMB: Int = 10
    var healThresholdKB: Int = 1
    var healCooldownSec: Int = 60
    var localThumbMaxMB: Int = 64
    var thumbDirCacheTTLMin: Int = 10
    var thumbQualityOrder: String = "clear"
    var moveToTrash: Bool = true
    var disambiguateEnabled: Bool = true
    var dlConcurrency: Int = 4
    var dlChunkMB: Int = 8
    var inPlacePlayback: Bool = true
    var playerOrder: String = "auto"
    var idleExitMinutes: Int = 5
    var spotlightNoMat: Bool = true
    var dirRefreshSec: Int = 60
    var manualRefreshCooldownSec: Int = 3

    static var defaults: ProviderSettings {
        var s = ProviderSettings()
        if Bundle.main.bundleIdentifier?.hasPrefix("com.guobin.quarkpan") == true {
            s.uploadChunkMB = 8
        }
        return s
    }

    private enum CodingKeys: String, CodingKey {
        case requestTimeoutSec, partialMinMB, partialMaxMB, partialTimeoutSec
        case uploadChunkMB, healThresholdKB, healCooldownSec, localThumbMaxMB
        case thumbDirCacheTTLMin, thumbQualityOrder, moveToTrash, disambiguateEnabled
        case dlConcurrency, dlChunkMB, inPlacePlayback, playerOrder
        case idleExitMinutes, spotlightNoMat, dirRefreshSec, manualRefreshCooldownSec
    }

    init() {}

    init(from decoder: Decoder) throws {
        let d = ProviderSettings.defaults
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        requestTimeoutSec = try c.decodeIfPresent(Int.self, forKey: .requestTimeoutSec) ?? d.requestTimeoutSec
        partialMinMB = try c.decodeIfPresent(Int.self, forKey: .partialMinMB) ?? d.partialMinMB
        partialMaxMB = try c.decodeIfPresent(Int.self, forKey: .partialMaxMB) ?? d.partialMaxMB
        partialTimeoutSec = try c.decodeIfPresent(Int.self, forKey: .partialTimeoutSec) ?? d.partialTimeoutSec
        uploadChunkMB = try c.decodeIfPresent(Int.self, forKey: .uploadChunkMB) ?? d.uploadChunkMB
        healThresholdKB = try c.decodeIfPresent(Int.self, forKey: .healThresholdKB) ?? d.healThresholdKB
        healCooldownSec = try c.decodeIfPresent(Int.self, forKey: .healCooldownSec) ?? d.healCooldownSec
        localThumbMaxMB = try c.decodeIfPresent(Int.self, forKey: .localThumbMaxMB) ?? d.localThumbMaxMB
        thumbDirCacheTTLMin = try c.decodeIfPresent(Int.self, forKey: .thumbDirCacheTTLMin) ?? d.thumbDirCacheTTLMin
        thumbQualityOrder = try c.decodeIfPresent(String.self, forKey: .thumbQualityOrder) ?? d.thumbQualityOrder
        moveToTrash = try c.decodeIfPresent(Bool.self, forKey: .moveToTrash) ?? d.moveToTrash
        disambiguateEnabled = try c.decodeIfPresent(Bool.self, forKey: .disambiguateEnabled) ?? d.disambiguateEnabled
        dlConcurrency = min(8, max(1, try c.decodeIfPresent(Int.self, forKey: .dlConcurrency) ?? d.dlConcurrency))
        dlChunkMB = try c.decodeIfPresent(Int.self, forKey: .dlChunkMB) ?? d.dlChunkMB
        inPlacePlayback = try c.decodeIfPresent(Bool.self, forKey: .inPlacePlayback) ?? d.inPlacePlayback
        playerOrder = try c.decodeIfPresent(String.self, forKey: .playerOrder) ?? d.playerOrder
        idleExitMinutes = try c.decodeIfPresent(Int.self, forKey: .idleExitMinutes) ?? d.idleExitMinutes
        spotlightNoMat = try c.decodeIfPresent(Bool.self, forKey: .spotlightNoMat) ?? d.spotlightNoMat
        let rawDirRefresh = try c.decodeIfPresent(Int.self, forKey: .dirRefreshSec) ?? d.dirRefreshSec
        dirRefreshSec = rawDirRefresh > 0 ? max(10, rawDirRefresh) : 0
        manualRefreshCooldownSec = max(0, try c.decodeIfPresent(Int.self, forKey: .manualRefreshCooldownSec) ?? d.manualRefreshCooldownSec)
    }
}

// MARK: - 全局设置（跨账号共享：播放器顺序 / Spotlight 免物化 / 宿主空闲退出）

struct GlobalSettings: Codable, Equatable {
    var playerOrder: String = "auto"
    var spotlightNoMat: Bool = true
    var idleExitMinutes: Int = 5
    var videoOpenMode: String = "partial"
    var streamCloseAction: String = "pause"

    init(playerOrder: String = "auto", spotlightNoMat: Bool = true, idleExitMinutes: Int = 5,
         videoOpenMode: String = "partial", streamCloseAction: String = "pause") {
        self.playerOrder = playerOrder
        self.spotlightNoMat = spotlightNoMat
        self.idleExitMinutes = idleExitMinutes
        self.videoOpenMode = videoOpenMode
        self.streamCloseAction = streamCloseAction
    }

    private enum CodingKeys: String, CodingKey {
        case playerOrder, spotlightNoMat, idleExitMinutes, videoOpenMode, streamCloseAction
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        playerOrder = try c.decodeIfPresent(String.self, forKey: .playerOrder) ?? "auto"
        spotlightNoMat = try c.decodeIfPresent(Bool.self, forKey: .spotlightNoMat) ?? true
        idleExitMinutes = try c.decodeIfPresent(Int.self, forKey: .idleExitMinutes) ?? 5
        videoOpenMode = try c.decodeIfPresent(String.self, forKey: .videoOpenMode) ?? "partial"
        streamCloseAction = try c.decodeIfPresent(String.self, forKey: .streamCloseAction) ?? "pause"
    }
}

enum GlobalSettingsStore {
    private static let lock = NSLock()
    private static var cached: GlobalSettings?
    private static var cachedAt: Date = .distantPast

    static var filePath: String { SharedConfig.appSupportDir + "/global-settings.json" }

    static var current: GlobalSettings {
        lock.lock(); defer { lock.unlock() }
        if let c = cached, Date().timeIntervalSince(cachedAt) < 2 { return c }
        let g: GlobalSettings
        if let data = FileManager.default.contents(atPath: filePath),
           let decoded = try? JSONDecoder().decode(GlobalSettings.self, from: data) {
            g = decoded
        } else {
            // 首次未生成 global-settings.json 时继承默认账号已有参数（平滑迁移）
            let legacy = SharedConfig.load(accountID: "default")?.settings
            g = GlobalSettings(playerOrder: legacy?.playerOrder ?? "auto",
                               spotlightNoMat: legacy?.spotlightNoMat ?? true,
                               idleExitMinutes: legacy?.idleExitMinutes ?? 5)
        }
        cached = g
        cachedAt = Date()
        return g
    }

    static func save(_ settings: GlobalSettings) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: (filePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(settings)
        try data.write(to: URL(fileURLWithPath: filePath), options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: filePath)
        lock.lock()
        cached = settings
        cachedAt = Date()
        lock.unlock()
    }

    static func update(_ body: (inout GlobalSettings) -> Void) {
        var g = current
        body(&g)
        try? save(g)
    }

    static func invalidate() {
        lock.lock(); cached = nil; cachedAt = .distantPast; lock.unlock()
    }
}

/// 扩展侧热读取入口（2 秒内存缓存，避免分片拉取/缩略图热循环频繁读盘解析 JSON）。
enum ProviderSettingsStore {
    private static let lock = NSLock()
    private static var cached: ProviderSettings?
    private static var cachedAt: Date = .distantPast
    private static var accountCache: [String: (value: ProviderSettings, at: Date)] = [:]

    static var current: ProviderSettings {
        lock.lock()
        defer { lock.unlock() }
        if let c = cached, Date().timeIntervalSince(cachedAt) < 2 { return c }
        let raw = SharedConfig.load(accountID: "default")?.settings ?? SharedConfig.load()?.settings
        let s = ProviderSettings.effective(raw)
        cached = s
        cachedAt = Date()
        return s
    }

    /// 指定账号的生效参数（账号 settings + 全局字段覆盖），2 秒按账号缓存。
    static func settings(forAccountID accountID: String) -> ProviderSettings {
        lock.lock()
        if let hit = accountCache[accountID], Date().timeIntervalSince(hit.at) < 2 {
            lock.unlock()
            return hit.value
        }
        lock.unlock()
        let raw = SharedConfig.load(accountID: accountID)?.settings
        let value = ProviderSettings.effective(raw)
        lock.lock()
        accountCache[accountID] = (value, Date())
        lock.unlock()
        return value
    }

    static func invalidate() {
        lock.lock()
        cached = nil
        cachedAt = .distantPast
        accountCache.removeAll()
        lock.unlock()
    }
}

extension ProviderSettings {
    static var current: ProviderSettings { ProviderSettingsStore.current }

    /// 将账号级 settings 与全局设置合并（playerOrder / spotlightNoMat / idleExitMinutes 归全局）。
    static func effective(_ accountSettings: ProviderSettings?, global: GlobalSettings = GlobalSettingsStore.current) -> ProviderSettings {
        var s = accountSettings ?? .defaults
        s.playerOrder = global.playerOrder
        s.spotlightNoMat = global.spotlightNoMat
        s.idleExitMinutes = global.idleExitMinutes
        return s
    }
}
