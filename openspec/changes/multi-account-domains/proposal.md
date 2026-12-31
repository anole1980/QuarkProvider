# Change: multi-account-domains（多账号独立域与进程内隔离）

## 背景与目标
`rich-provider-settings/proposal.md`「范围与边界（v1）」第 4 条明确将「多账号域拆分与单例隔离（`ItemPathMap`/`QuarkPartialFetcher`/`tvstate.json` 按域隔离）、跨账号挂载」延后到后续独立 openspec 提案。本提案即承接该延后项，支持同时登录并挂载多个夸克网盘账号，每个账号拥有独立的 Finder 域、凭证、TV Token 与扩展运行状态，且允许多个域共存于同一个扩展进程而互不串数据、互不误删挂载。

## 范围与边界
1. 共享契约：`sources/Shared/AccountStore.swift` 编译进宿主、FileProvider 扩展与 QuickLook（QL）扩展。`AccountInfo(id, label, domainID, displayName, enabled)` 存于 `appSupportDir/accounts.json`；`MountMapEntry(accountID, domainID, displayName, mountPath)` 由宿主写入 FP 与 QL 容器的 `mountmap.json`。`AccountStore.swift` 不引用 `QuarkConfig` / `SharedConfig` / `ProviderSettings`，保证 QL 扩展自包含编译。
2. 配置与设置：`SharedConfig` 增加 `accountDir(_:)`、`configPath(accountID:)`、`load(accountID:)`、`save(_:accountID:)`（0600 原子写，default 账号镜像根 `config.json`）；新增 `GlobalSettings`（`playerOrder`、`spotlightNoMat`、`idleExitMinutes`）与 `GlobalSettingsStore`（`global-settings.json`，2 秒缓存），`ProviderSettings.effective` 合并全局覆盖，`ProviderSettingsStore.settings(forAccountID:)` 提供 2 秒按账号缓存。
3. 平滑迁移：`AccountStore.ensureLegacyMigration()` 采用 `flock` 跨进程互斥 + 锁内复查 `accounts.json`（含空数组，防删除后复活）+ 只复制（`config.json`/`tvstate.json`/`tracked-dirs.json`/`trashed-items.json`/`path-aliases.json` 仅目标缺失时复制）+ 新建空 `DownloadControl` 队列（不重放旧取消/刷新行）。default 账号沿用原 `com.guobin.quarkpan.main` 域与显示名。
4. 扩展按域实例隔离：`init(domain:)` 先解析 `accountID` 再初始化状态；`QuarkClient` 按 config mtime（≤2s）热重载；`ItemID`、`QuarkPartialFetcher`、`PartialFetchRegistry`、`accountTVClient`、目录自动刷新任务、轮询/工作集/回收站缓存、取消与刷新监听偏移量全部改为实例成员，`invalidate()` 取消本实例任务，不使用 `pkill`。取消/刷新 IPC 目录隔离在 `accounts/<id>/DownloadControl/`。刷新请求若指向挂载内路径则按 `mountmap.json` 校验是否属于本域挂载，跨挂载路径忽略，远端裸路径仍支持。
5. TV Token 隔离与 QL 路由：`QuarkTVClient` 支持显式 `statePath` 与 `extraSyncPaths` 及 mtime 热重载；宿主扫码/刷新时写入账号 `tvstate.json` 并同步 QL `tvstate-<accountID>.json`（default 额外同步 QL/FP 旧 `tvstate.json`）。QL 扩展按本地路径在 `mountmap.json` 中最长 `mountPath` 前缀匹配账号并读取对应 TV Token 副本（仅字符串匹配，不 stat CloudStorage 文件）。宿主每 10 秒定时刷新 mountmap 与 QL TV 副本，不影响宿主空闲自动退出。
6. 宿主与右键服务：`domainFor(account:)` 精确绑定账号域；启用/禁用/移除/改名只增删或重注册目标账号域；移除账号把 `accounts/<id>` 移至 `RemovedAccounts/<id>-<时间戳>` 可逆备份。CLI 增加 `--account <id或备注>`；`--status` 汇总全部账号与已注册域。右键「取消下载」按 mountmap 前缀分组到各账号 `inflight.json` 与 cancel jsonl；「预览播放」按挂载根解析相对路径并使用该账号 TV Token。
7. 设置界面：约 1040×700 原生多账号窗口，侧边栏含「账号」「当前账号设置（当前账号：label）」「管理」三组与底部「＋ 添加账号」。提供 5 个账号级标签页（移除 `reimportItems` 与 `pkill`，改为 `signalEnumerator(.workingSet)` 与配置 mtime 热重载）、「账号管理」页（含添加账号 sheet、只读全部测试连接、启用开关、移除确认）与「通用设置」页（全局三项 + 跨账号传输/缩略图参数同步）。`--snapshot-settings <dir>` 仅做本地迁移与离屏渲染输出 PNG 后自行退出，绝不触发网络、域增删或模态框。

## 风险与降级
- default 账号保留 `com.guobin.quarkpan.main` 与根 `config.json`/`tvstate.json` 镜像，未升级旧逻辑外部工具仍可读取；删除 `accounts.json`（先备份）可回退重新迁移。
- 多账号共享一个扩展进程时，任一账号配置变化只重建该域实例 `client`；`invalidate(domain:)` 只取消本实例任务与下载，不影响其他域在途传输。
- 新账号必须先只读验证 Cookie 再注册域，注册失败清理新建目录并回滚域，避免半注册状态；新账号不复制旧 TV Token，需在界面引导扫码绑定。
