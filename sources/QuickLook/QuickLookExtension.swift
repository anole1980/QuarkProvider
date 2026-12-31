// Quick Look 预览扩展：Finder 空格预览挂载内的视频时，
// 播放 TV 通道转码流（PROTOCOL.md 第 9 节），不下载文件本体。
//
// 沙箱约束：QL 扩展只读自身容器 Application Support（QLSupport）中的 mountmap.json 与
// tvstate-<accountID>.json（由宿主同步），绝不 stat / 物化传入的 CloudStorage 文件 URL。

import AppKit
import AVKit
import QuickLookUI
import os

@objc(QuickLookExtension)
final class QuickLookExtension: NSViewController, QLPreviewingController {

    private static let log = Logger(subsystem: "com.guobin.quarkpan.quicklook", category: "preview")
    private static let cloudStorageRoot = "/Library/CloudStorage/"
    private static let legacyCloudStorageMarker = "/Library/CloudStorage/夸克网盘/"
    private static let videoExtensions: Set<String> =
        ["mp4", "mkv", "mov", "avi", "webm", "m4v", "wmv", "flv", "ts"]

    private enum PreviewError: LocalizedError {
        case skip
        case noTVToken
        case resolveFailed(String)

        var errorDescription: String? {
            switch self {
            case .skip: return "非夸克网盘视频"
            case .noTVToken: return "TV 通道未登录"
            case .resolveFailed(let msg): return msg
            }
        }
    }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 405))
    }

    func preparePreviewOfFile(at url: URL,
                              completionHandler handler: @escaping @Sendable ((any Error)?) -> Void) {
        Self.log.info("preparePreviewOfFile: \(url.path, privacy: .public)")
        Task {
            do {
                let remoteURL = try await Self.resolveStreamURL(for: url)
                await MainActor.run { self.embedPlayer(remoteURL: remoteURL) }
                Self.log.info("开始播放 TV 转码流: \(remoteURL.host ?? "-", privacy: .public)")
                DispatchQueue.main.async { handler(nil) }
            } catch {
                Self.log.notice("回退系统默认预览: \(String(describing: error), privacy: .public)")
                DispatchQueue.main.async { handler(error) }
            }
        }
    }

    private static var qlSupportDir: String {
        NSHomeDirectory() + "/Library/Application Support/QuarkPanProvider"
    }

    /// 返回 (远端相对路径, 对应 TV client)；仅做字符串解析，不触碰挂载文件本身
    private static func resolveRemoteAndTV(for url: URL) -> (remotePath: String, tv: QuarkTVClient)? {
        guard videoExtensions.contains(url.pathExtension.lowercased()) else { return nil }
        let path = url.path
        let support = qlSupportDir
        let mapURL = URL(fileURLWithPath: support + "/mountmap.json")
        let entries = AccountStore.loadMountMap(from: mapURL)
            .filter { !$0.mountPath.isEmpty }

        // 1) mountmap 最长 mountPath 前缀匹配
        let matched = entries
            .filter { path == $0.mountPath || path.hasPrefix($0.mountPath + "/") }
            .max { $0.mountPath.count < $1.mountPath.count }
        if let entry = matched {
            let base = entry.mountPath.hasSuffix("/") ? String(entry.mountPath.dropLast()) : entry.mountPath
            guard path.hasPrefix(base + "/") else { return nil }
            let remote = String(path.dropFirst(base.count + 1))
            guard !remote.isEmpty else { return nil }
            var tvPath = support + "/tvstate-\(entry.accountID).json"
            let fm = FileManager.default
            if !fm.fileExists(atPath: tvPath),
               (entry.accountID == AccountStore.defaultAccountID || entries.first?.accountID == entry.accountID) {
                tvPath = support + "/tvstate.json"
            }
            return (remote, QuarkTVClient(statePath: tvPath))
        }

        // 2) 兜底：无 mountmap 命中时兼容旧硬编码标记与 QuarkPan- 前缀目录
        if let range = path.range(of: legacyCloudStorageMarker) {
            let remote = String(path[range.upperBound...])
            return remote.isEmpty ? nil : (remote, QuarkTVClient(statePath: support + "/tvstate.json"))
        }
        guard path.hasPrefix(cloudStorageRoot) else { return nil }
        let tail = String(path.dropFirst(cloudStorageRoot.count))
        let parts = tail.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let firstComp = parts[0]
        let looksLikeQuarkMount = firstComp.hasPrefix("夸克网盘-") || firstComp.hasPrefix("QuarkPan-") || firstComp == "夸克网盘"
            || entries.contains { ($0.displayName == firstComp || $0.mountPath.hasSuffix("/" + firstComp)) }
        guard looksLikeQuarkMount else { return nil }
        return (parts[1], QuarkTVClient(statePath: support + "/tvstate.json"))
    }

    private static func resolveStreamURL(for url: URL) async throws -> URL {
        guard let (remotePath, tv) = resolveRemoteAndTV(for: url) else { throw PreviewError.skip }
        let segments = remotePath.split(separator: "/").map(String.init)
        guard !segments.isEmpty else { throw PreviewError.skip }

        guard !(tv.state.accessToken ?? "").isEmpty else { throw PreviewError.noTVToken }

        // 从根 fid="0" 起逐段按文件名匹配；最后一段为视频文件
        var fid = "0"
        for (i, seg) in segments.enumerated() {
            let entries: [QuarkTVFile]
            do {
                entries = try await tv.list(fid: fid)
            } catch {
                throw PreviewError.resolveFailed("list「\(seg)」失败: \(error.localizedDescription)")
            }
            guard let hit = entries.first(where: { $0.filename == seg }) else {
                throw PreviewError.resolveFailed("未在网盘中找到「\(seg)」")
            }
            if i < segments.count - 1, !hit.isDir {
                throw PreviewError.resolveFailed("「\(seg)」不是目录")
            }
            fid = hit.fid
        }

        let streams = try await tv.streamingURL(fid: fid)
        guard let picked = streams.first(where: { !$0.isHLS }) ?? streams.first,
              let remoteURL = URL(string: picked.url) else {
            throw PreviewError.resolveFailed("响应无可用转码档")
        }
        return remoteURL
    }

    private func embedPlayer(remoteURL: URL) {
        let playerView = AVPlayerView(frame: view.bounds)
        playerView.player = AVPlayer(url: remoteURL)
        playerView.autoresizingMask = [.width, .height]
        view.addSubview(playerView)
        playerView.player?.play()
    }
}
