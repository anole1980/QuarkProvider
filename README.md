# QuarkProvider — 夸克网盘 macOS Finder 集成

通过 macOS File Provider 扩展把夸克网盘挂载到 Finder，像本地文件夹一样按需浏览、下载、上传与预览视频。宿主 App 名为 `QuarkPan`，另附带 QuickLook 视频预览扩展。

## 工作原理：双通道凭证

夸克网页接口与 TV 接口各有侧重，因此项目同时使用两条通道：

| 通道 | 凭证 | 用途 |
| --- | --- | --- |
| Web 通道 | 浏览器 Cookie（`pan.quark.cn`，含 `__pus` / `__puus`） | 目录列表、上传（秒传 / OSS 分片）、网页转码预览 |
| TV 通道 | 手机夸克 App 扫码授权（`refresh_token` 自动续期） | 原画原文件下载（支持 HTTP Range）、缩略图 CDN 直链、QuickLook / 预览播放 |

- 网页 Cookie 中的 `__pus` 通常约 4 天过期；过期主要影响 Web 列表与上传，TV 原画分片、缩略图与视频预览不依赖网页 Cookie。
- TV Token 保存在扩展/QuickLook 容器中，与 Web Cookie 相互独立。协议与实测记录见 [docs/PROTOCOL.md](docs/PROTOCOL.md)。

## 已支持功能

- 按需下载（物化时拉取，TV 原画链路支持 HTTP Range 分片与断点续传）
- 上传（Finder 拷贝/保存到挂载目录 → 预上传 hash 判定 + OSS 分片上传）
- 新建文件夹、重命名、移动、删除
- 目录枚举、增量同步锚点与 `signalEnumerator` 主动刷新、工作集（workingSet）同步
- 缩略图：优先使用 TV 列表内嵌 CDN 缩略图（自带签名，不依赖网页 Cookie）
- 废纸篓：对接夸克服务端回收站列表、删除进回收站、彻底删除与「放回原处」
- 多账号：每个账号独立 Finder 域、独立 Cookie 与 TV Token；移除账号时备份配置目录便于恢复
- Finder 右键服务：「QuarkPan：取消下载」（按挂载路径路由到对应账号队列）、「QuarkPan：预览播放」
- QuickLook 视频预览扩展 + 宿主内置转码流播放窗口 + 本地回环流服务（可直接用支持本地文件的播放器打开）
- 系统设置风格的原生 AppKit 设置中心：分组管理连接、挂载、传输/流式、缩略图/预览与高级维护参数，参数热同步到扩展

## 构建与安装

依赖：macOS（`Info.plist` 最低版本 12.0）+ Xcode Command Line Tools（`swiftc`）。无需 Xcode 工程或第三方依赖包。

```bash
./build.sh                 # 构建 → build/QuarkPan.app（宿主 + FP 扩展 + QuickLook，ad-hoc 签名）
cp -R build/QuarkPan.app /Applications/
open -gj /Applications/QuarkPan.app   # 启动宿主一次；ad-hoc 签名请勿用 lsregister 强注册（会导致扩展被 launch-disabled）
pluginkit -a /Applications/QuarkPan.app/Contents/PlugIns/QuarkPanFileProvider.appex
pluginkit -a /Applications/QuarkPan.app/Contents/PlugIns/QuarkPanQuickLook.appex
```

也可以在系统「系统设置 → 通用 → 登录项与扩展 → 文件提供程序」中确认扩展已启用。

### 配置与挂载（GUI 或 CLI）

最简单的方式是直接打开 `QuarkPan.app`，在「账户与连接」中粘贴 Cookie 并扫码绑定 TV Token。也可以用命令行：

```bash
BIN=/Applications/QuarkPan.app/Contents/MacOS/QuarkPan

"$BIN" --configure '<完整cookie串>'        # 保存默认账号 Cookie（0600）
"$BIN" --enable                           # 验证 Cookie 并注册 Finder 域
"$BIN" --status                           # 查看账号与域状态
"$BIN" --disable                          # 移除 Finder 域（不删除远端文件）
"$BIN" --test-list [path]                 # 诊断：直连列出远端目录
```

多账号：追加 `--account <id或备注>` 指定目标账号，例如：

```bash
"$BIN" --configure '<cookie2>' --account work
"$BIN" --enable --account work
```

默认域侧边栏显示为「夸克网盘」，对应本地挂载目录为 `~/Library/CloudStorage/QuarkPan-夸克网盘`（自定义显示名的账号目录名以实际域名为准）。

全部 CLI 参数可执行 `"$BIN" --help` 查看（打印用法后以退出码 2 结束）：

```
QuarkPan --configure '<cookie>' [--account <id或备注>]
QuarkPan --enable / --disable / --status
QuarkPan --test-list [path] [--account ...]
QuarkPan --reimport [containerID] / --signal [containerID] / --refresh [path]
QuarkPan --evict <远端路径> [--account ...]
QuarkPan --test-thumb <远端图片路径>
QuarkPan --play <fid> [--account ...]
```

## 实现结构

```
sources/
  Shared/
    QuarkClient.swift          # Web 接口客户端（Cookie、列表、上传、回收站等）
    QuarkTVClient.swift        # TV 接口客户端（扫码登录、Token 刷新、签名、原画/转码直链、缩略图）
    SharedConfig.swift         # 配置持久化与热加载
    AccountStore.swift         # 多账号元数据、域映射 mountmap、QL Token 副本同步
    ProviderSettings.swift     # 可调参数定义与读写
    CancelIPC.swift            # 宿主与扩展之间的下载取消 IPC
  Host/
    main.swift                 # 宿主入口（AppKit GUI、CLI、右键 Services、回环流服务器、播放器）
    SettingsUI.swift           # 分组设置界面
    AppIcon.icns
  Extension/
    FileProviderExtension.swift # NSFileProviderReplicatedExtension 主实现
    QuarkEnumerator.swift      # 目录 / 工作集 / 回收站枚举器
    QuarkItem.swift            # NSFileProviderItem 映射
  QuickLook/
    QuickLookExtension.swift   # QuickLook 视频预览扩展（TV 转码流 + 回环服务）
entitlements/                  # 各 Target 的 entitlements
build.sh                       # swiftc 直编 + 组装 .app/.appex + ad-hoc 签名
docs/PROTOCOL.md               # 夸克 Web / TV 协议调研与实测笔记
```

## 已知限制与注意事项

- **非官方接口风险**：Web Cookie 鉴权与 TV 客户端参数均来自客户端/公开驱动行为分析，夸克服务端策略调整可能导致接口报错或 Cookie 更快失效。
- **Cookie 需要人工更新**：网页 Cookie 无程序化刷新通道，`__pus` 过期后需在设置界面重新粘贴；TV Token 可自动刷新。
- **部分第三方工具链依赖**：TV 扫码换 Token 使用 `api.extscreen.com` 中转接口，且该请求为 HTTP 明文（`Info.plist` 中放行了 ATS），介意者可自行搭建或替换 `QuarkTVClient.codeAPI`。
- **凭证存储**：Cookie 与 TV Token 明文保存在本机配置文件中（权限 0600），请只在个人可信 Mac 上使用。
- **Bundle ID / 签名**：默认 Bundle ID 为 `com.guobin.quarkpan*`，宿主非沙箱（便于写 QL 扩展容器与调用本地播放），两个扩展为沙箱。若自行修改 Bundle ID，请同步修改 `AccountStore`、`QuarkTVClient` 与 `Info.plist` 中的引用。`--reimport` 会请求系统重建索引，非诊断需要请勿随意调用。
- **构建脚本**：`build.sh` 每次会清理并重建 `build/QuarkPan.app`；`sources/Host/AppIcon.icns` 会被复制进 App，若 `build/AppIcon.icns` 存在也会一并覆盖更新。

## 参考与致谢

- 协议行为参考了 OpenList `quark_uc_tv` 驱动、[tvbox-silicon QuarkTV.swift](https://github.com/jo32/tvbox-silicon/blob/main/Sources/TVCore/QuarkTV.swift) 等公开实现与抓包分析。
- macOS File Provider 入口与签名踩坑经验与飞牛版本（FnNASProvider）共通，两者各自独立仓库维护。

## 免责声明与许可证

本项目为非官方第三方工具，与夸克 / UC 官方无关。使用非公开接口可能触发服务端限流、账号风控或协议变更失效，请自行评估并遵守服务条款，重要数据请保留独立备份。

基于 [MIT License](LICENSE) 开源。
