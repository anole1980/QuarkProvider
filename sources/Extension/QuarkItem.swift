import Foundation
import FileProvider
import UniformTypeIdentifiers

/// identifier 编码：base64url(远端路径)；根容器为系统 rootContainer。
/// 每个域实例持有独立 ItemID（对应 accounts/<accountID>/path-aliases.json），跨账号别名互不污染。
final class ItemID {
    private var aliases: [String: String]?
    private let aliasLock = NSLock()
    private let aliasFileURL: URL
    private let legacyMirrorURL: URL?
    let pinStore: PinStore

    init(directory: URL, legacyMirrorDirectory: URL? = nil) {
        self.aliasFileURL = directory.appendingPathComponent("path-aliases.json")
        self.legacyMirrorURL = legacyMirrorDirectory?.appendingPathComponent("path-aliases.json")
        self.pinStore = PinStore(fileURL: directory.appendingPathComponent("pinned-items.json"))
    }

    private func clean(_ p: String) -> String {
        var s = p
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private func loadAliasesLocked() {
        if aliases != nil { return }
        if let data = try? Data(contentsOf: aliasFileURL),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            aliases = map
        } else {
            aliases = [:]
        }
    }

    private func saveAliasesLocked() {
        guard let aliases else { return }
        let url = aliasFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(aliases) {
            try? data.write(to: url, options: .atomic)
            if let legacy = legacyMirrorURL {
                try? data.write(to: legacy, options: .atomic)
            }
        }
    }

    private func idPathLocked(forCurrentPath current: String) -> String {
        let c = clean(current)
        var bestKey: String?
        var bestLen = -1
        for (k, v) in aliases ?? [:] where !v.isEmpty {
            if c == v || c.hasPrefix(v + "/") {
                if v.count > bestLen { bestLen = v.count; bestKey = k }
            }
        }
        guard let k = bestKey else { return c }
        let suffix = c.dropFirst(bestLen)
        return suffix.isEmpty ? k : k + String(suffix)
    }

    private func currentPathLocked(forIDPath canonical: String) -> String {
        let c = clean(canonical)
        var bestVal: String?
        var bestLen = -1
        for (k, v) in aliases ?? [:] {
            if c == k || c.hasPrefix(k + "/") {
                if k.count > bestLen { bestLen = k.count; bestVal = v }
            }
        }
        guard let v = bestVal else { return c }
        let suffix = c.dropFirst(bestLen)
        return suffix.isEmpty ? v : v + String(suffix)
    }

    /// 登记远端路径迁移（重命名或移动），保持该条目及其已存在子项的规范 itemIdentifier 不变
    func registerPathMigration(from oldCurrentPath: String, to newCurrentPath: String) {
        let old = clean(oldCurrentPath)
        let new = clean(newCurrentPath)
        guard !old.isEmpty, !new.isEmpty, old != new else { return }
        aliasLock.lock()
        loadAliasesLocked()
        let canonical = idPathLocked(forCurrentPath: old)
        var map = aliases ?? [:]
        if canonical == new {
            map.removeValue(forKey: canonical)
        } else {
            map[canonical] = new
        }
        let oldPrefix = old + "/"
        for (k, v) in map where k != canonical && v.hasPrefix(oldPrefix) {
            map[k] = new + "/" + String(v.dropFirst(oldPrefix.count))
        }
        aliases = map
        saveAliasesLocked()
        aliasLock.unlock()
    }

    func encode(_ path: String) -> NSFileProviderItemIdentifier {
        aliasLock.lock()
        loadAliasesLocked()
        let idPath = idPathLocked(forCurrentPath: path)
        aliasLock.unlock()
        let d = Data(idPath.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return NSFileProviderItemIdentifier(rawValue: "f" + d)
    }

    func decode(_ id: NSFileProviderItemIdentifier) -> String? {
        guard id != .rootContainer else { return nil }
        var raw = id.rawValue
        guard raw.hasPrefix("f") else { return nil }
        raw.removeFirst()
        var b64 = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let d = Data(base64Encoded: b64), let decoded = String(data: d, encoding: .utf8) else { return nil }
        aliasLock.lock()
        loadAliasesLocked()
        let current = currentPathLocked(forIDPath: decoded)
        aliasLock.unlock()
        return current
    }

    static func parentPath(of path: String) -> String? {
        guard path.contains("/") else { return nil }
        return (path as NSString).deletingLastPathComponent
    }
}

final class QuarkItem: NSObject, NSFileProviderItem {
    let identifier: NSFileProviderItemIdentifier
    let remotePath: String?
    let name: String
    let parentID: NSFileProviderItemIdentifier
    let isDirectory: Bool
    let byteSize: Int64
    let modified: Date
    var pinStore: PinStore?

    init(identifier: NSFileProviderItemIdentifier, remotePath: String?, name: String,
         parentID: NSFileProviderItemIdentifier, isDirectory: Bool, size: Int64, mtime: Date,
         pinStore: PinStore? = nil) {
        self.identifier = identifier
        self.remotePath = remotePath
        self.name = name
        self.parentID = parentID
        self.isDirectory = isDirectory
        self.byteSize = size
        self.modified = mtime
        self.pinStore = pinStore
    }

    convenience init(entry: QuarkEntry, parent: NSFileProviderItemIdentifier, itemID: ItemID) {
        self.init(identifier: itemID.encode(entry.path), remotePath: entry.path,
                  name: entry.name, parentID: parent,
                  isDirectory: entry.isDirectory, size: entry.size, mtime: entry.mtime,
                  pinStore: itemID.pinStore)
    }

    /// 从路径推导的最小信息（缓存未命中时兜底）
    static func placeholder(path: String, itemID: ItemID) -> QuarkItem {
        let name = (path as NSString).lastPathComponent
        let parentPath = ItemID.parentPath(of: path)
        return QuarkItem(
            identifier: itemID.encode(path), remotePath: path, name: name,
            parentID: parentPath.map(itemID.encode) ?? .rootContainer,
            isDirectory: false, size: 0, mtime: Date(timeIntervalSince1970: 0),
            pinStore: itemID.pinStore)
    }

    // MARK: NSFileProviderItem
    var itemIdentifier: NSFileProviderItemIdentifier { identifier }
    var parentItemIdentifier: NSFileProviderItemIdentifier { parentID }
    var filename: String { name }
    var isFolder: Bool { isDirectory }
    var isDocument: Bool { !isDirectory }
    var documentSize: NSNumber? { isDirectory ? nil : NSNumber(value: byteSize) }
    var contentModificationDate: Date? { modified }
    var creationDate: Date? { modified }

    private static let thumbGen = "g5"
    private static let metaGen = "m3"
    /// 分片回传时若远端尺寸与系统请求版本一致，强制沿用 requestedVersion，避免服务端 mtime 元数据微变被判 itemChangedRemotely 升级整文件快照
    var versionOverride: NSFileProviderItemVersion?

    var itemVersion: NSFileProviderItemVersion {
        if let versionOverride { return versionOverride }
        return NSFileProviderItemVersion(
            contentVersion: Data("\(Self.thumbGen)-\(Int(modified.timeIntervalSince1970))-\(byteSize)".utf8),
            metadataVersion: Data("\(Self.metaGen)-\(Int(modified.timeIntervalSince1970))-\(byteSize)-\(parentID.rawValue)-\(name)-pin\(isPinnedByUser ? 1 : 0)".utf8))
    }

    var isPinnedByUser: Bool { pinStore?.isPinned(identifier) ?? false }

    var userInfo: [AnyHashable: Any]? {
        let pinnable = identifier != .rootContainer && identifier != .trashContainer
            && identifier != .workingSet && parentID != .trashContainer
        return ["pinned": pinnable ? isPinnedByUser : false, "pinnable": pinnable]
    }

    var contentPolicy: NSFileProviderContentPolicy {
        isPinnedByUser ? .downloadEagerlyAndKeepDownloaded : .inherited
    }
    var isUploaded: Bool { true }
    var isShared: Bool { false }
    var contentType: UTType {
        if isDirectory { return UTType.folder }
        let ext = (name as NSString).pathExtension
        return UTType(filenameExtension: ext) ?? UTType.data
    }

    var capabilities: NSFileProviderItemCapabilities {
        if identifier == .rootContainer || identifier == .trashContainer {
            return [.allowsReading, .allowsWriting]
        }
        return [.allowsReading, .allowsWriting, .allowsReparenting,
                .allowsRenaming, .allowsTrashing, .allowsDeleting]
    }
}

/// 按账号持久化「固定到本地」的 itemIdentifier 集合
final class PinStore {
    private let lock = NSLock()
    private var pinnedIDs: Set<String>
    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([String].self, from: data) {
            self.pinnedIDs = Set(list)
        } else {
            self.pinnedIDs = []
        }
    }

    func isPinned(_ identifier: NSFileProviderItemIdentifier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pinnedIDs.contains(identifier.rawValue)
    }

    func setPinned(_ pinned: Bool, for identifiers: [NSFileProviderItemIdentifier]) {
        lock.lock()
        defer { lock.unlock() }
        for id in identifiers {
            if pinned {
                pinnedIDs.insert(id.rawValue)
            } else {
                pinnedIDs.remove(id.rawValue)
            }
        }
        guard let data = try? JSONEncoder().encode(pinnedIDs.sorted()) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
