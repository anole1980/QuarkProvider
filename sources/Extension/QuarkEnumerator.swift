import Foundation
import FileProvider

final class QuarkEnumerator: NSObject, NSFileProviderEnumerator {
    private let containerID: NSFileProviderItemIdentifier
    private let provider: FileProviderExtension
    private let stateLock = NSLock()
    private var didInvalidate = false

    init(containerItemIdentifier: NSFileProviderItemIdentifier, provider: FileProviderExtension) {
        self.containerID = containerItemIdentifier
        self.provider = provider
        super.init()
        provider.noteEnumeratorCreated(containerItemIdentifier: containerItemIdentifier)
    }

    func invalidate() {
        stateLock.lock()
        let shouldNotify = !didInvalidate
        didInvalidate = true
        stateLock.unlock()
        if shouldNotify {
            provider.noteEnumeratorInvalidated(containerItemIdentifier: containerID)
        }
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        provider.noteDirectoryActivity(containerItemIdentifier: containerID)
        if containerID == .workingSet {
            let current = provider.workingSetItems()
            if !current.isEmpty {
                observer.didEnumerate(current)
                observer.finishEnumerating(upTo: nil)
            } else {
                // 新扩展进程首轮工作集枚举先拉一次根目录填充，避免向系统上报空工作集引发重置
                Task {
                    _ = try? await provider.enumerate(containerID: .rootContainer)
                    observer.didEnumerate(provider.workingSetItems())
                    observer.finishEnumerating(upTo: nil)
                }
            }
            return
        }
        Task {
            do {
                let items = try await provider.enumerate(containerID: containerID)
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
            } catch {
                FileProviderExtension.log.error("enumerateItems failed cid=\(self.containerID.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        provider.noteDirectoryActivity(containerItemIdentifier: containerID)
        if containerID == .workingSet {
            switch provider.workingSetChanges(from: anchor) {
            case .success(let (updates, deletions, newAnchor)):
                observer.didUpdate(updates)
                if !deletions.isEmpty {
                    observer.didDeleteItems(withIdentifiers: deletions)
                }
                observer.finishEnumeratingChanges(upTo: newAnchor, moreComing: false)
            case .failure(let error):
                observer.finishEnumeratingWithError(error)
            }
            return
        }
        Task {
            await provider.reconcileChangesRemotely(containerID: containerID)
            if provider.isDirectoryAnchorCurrent(containerID, anchor: anchor) {
                observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
            } else {
                observer.finishEnumeratingWithError(NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.syncAnchorExpired.rawValue))
            }
        }
    }

    func item(for identifier: NSFileProviderItemIdentifier,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) {
        let provider = self.provider
        Task {
            do {
                completionHandler(try await provider.resolveItem(identifier), nil)
            } catch {
                completionHandler(nil, error)
            }
        }
    }

    // 注意：协议 completion 参数为可选 NSFileProviderSyncAnchor?。若写成非可选会"nearly matches"失败，
    // 导致 currentSyncAnchorWithCompletionHandler: 对 ObjC 不可见，系统 read sync anchor 失败而反复重置数据库、取消在途分片。
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        if containerID == .workingSet {
            completionHandler(provider.workingSetAnchor())
        } else {
            completionHandler(provider.directorySyncAnchor(for: containerID))
        }
    }
}

enum QuarkErrors {
    static let invalidState = NSError(domain: NSFileProviderErrorDomain,
                                      code: NSFileProviderError.noSuchItem.rawValue,
                                      userInfo: [NSLocalizedDescriptionKey: "Provider 状态异常"])
    static func noSuchItem(_ msg: String? = nil) -> NSError {
        NSError(domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.noSuchItem.rawValue,
                userInfo: [NSLocalizedDescriptionKey: msg ?? "条目不存在"])
    }
    static func notAuthenticated() -> NSError {
        NSError(domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.notAuthenticated.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "未登录，请在 QuarkPan 应用中重新配置 Cookie"])
    }
    static func serverUnreachable(_ msg: String) -> NSError {
        NSError(domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.serverUnreachable.rawValue,
                userInfo: [NSLocalizedDescriptionKey: msg])
    }
    static func filenameCollision(_ msg: String = "同名条目已存在") -> NSError {
        NSError(domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.filenameCollision.rawValue,
                userInfo: [NSLocalizedDescriptionKey: msg])
    }

    /// fileproviderd 只接受 NSFileProviderErrorDomain 等标准错误域；裸 QuarkError / NSURLErrorDomain
    /// 会被判为 unsupported error（Cocoa 4101）并触发无限退避重试。
    static func map(_ error: Error) -> Error {
        let ns = error as NSError
        if error is CancellationError || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) {
            return NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError,
                           userInfo: [NSLocalizedDescriptionKey: "操作已取消"])
        }
        if ns.domain == NSFileProviderErrorDomain || ns.domain == NSCocoaErrorDomain {
            return error
        }
        if ns.domain == NSURLErrorDomain {
            return serverUnreachable("网络请求失败: \(ns.localizedDescription)")
        }
        if let q = error as? QuarkError {
            if q.isSessionError { return notAuthenticated() }
            if q.isNotFound { return noSuchItem("远端条目不存在") }
            if case .http(let code, let msg) = q {
                let lower = msg.lowercased()
                if code == 409 || msg.contains("同名") || msg.contains("已存在")
                    || lower.contains("duplicate") || lower.contains("already exist") {
                    return filenameCollision(msg.isEmpty ? "同名条目已存在" : String(msg.prefix(120)))
                }
                return serverUnreachable("夸克接口返回 \(code)\(msg.isEmpty ? "" : ": " + String(msg.prefix(120)))")
            }
            return serverUnreachable(error.localizedDescription)
        }
        return serverUnreachable(error.localizedDescription)
    }
}
