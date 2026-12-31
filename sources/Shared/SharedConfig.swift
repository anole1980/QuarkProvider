import Foundation

/// 宿主 App 与扩展共享的配置存取。
/// 扩展（沙箱）NSHomeDirectory() 即自己的容器 Data 目录；
/// 宿主（非沙箱）直接读写扩展容器内的固定路径。
enum SharedConfig {
    static let appexBundleID = "com.guobin.quarkpan.fileprovider"

    /// 宿主与扩展共享的 Application Support 目录
    /// 扩展（沙箱）NSHomeDirectory() 即自己的容器 Data 目录；宿主（非沙箱）直接写扩展容器内固定路径
    static var appSupportDir: String {
        if Bundle.main.bundleIdentifier == appexBundleID {
            // 扩展进程：直接写自己容器的 Application Support
            return NSHomeDirectory() + "/Library/Application Support/QuarkPanProvider"
        }
        // 宿主进程：写扩展容器的 Application Support
        return NSHomeDirectory() + "/Library/Containers/\(appexBundleID)/Data/Library/Application Support/QuarkPanProvider"
    }

    static var filePath: String {
        appSupportDir + "/config.json"
    }

    static func load() -> QuarkConfig? {
        guard let data = FileManager.default.contents(atPath: filePath) else { return nil }
        return try? JSONDecoder().decode(QuarkConfig.self, from: data)
    }

    static func save(_ config: QuarkConfig) throws {
        try write(config, toPath: filePath)
    }

    // MARK: - 多账号配置（accounts/<accountID>/config.json）

    static func accountDir(_ accountID: String) -> String {
        appSupportDir + "/accounts/" + accountID
    }

    static func configPath(accountID: String) -> String {
        accountDir(accountID) + "/config.json"
    }

    static func load(accountID: String) -> QuarkConfig? {
        if let data = FileManager.default.contents(atPath: configPath(accountID: accountID)),
           let cfg = try? JSONDecoder().decode(QuarkConfig.self, from: data) {
            return cfg
        }
        // default 账号在迁移完成前可回退旧根 config.json
        if accountID == "default" { return load() }
        return nil
    }

    static func save(_ config: QuarkConfig, accountID: String) throws {
        try write(config, toPath: configPath(accountID: accountID))
        if accountID == "default" {
            // 默认账号同步镜像到旧根 config.json（0600），保持旧工具/兼容读取可用
            try? write(config, toPath: filePath)
        }
    }

    private static func write(_ config: QuarkConfig, toPath path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(config)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }
}
