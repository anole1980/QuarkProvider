# Tasks: multi-account-domains

- [x] 1. 新增 `sources/Shared/AccountStore.swift`（`AccountInfo`/`MountMapEntry`/`accounts.json`/`mountmap.json`/flock 只复制迁移/mountmap 计算/QL TV 副本同步）
- [x] 2. `SharedConfig.swift` 增加按账号读写接口（原子 0600，default 镜像旧根 `config.json`）
- [x] 3. `ProviderSettings.swift` 增加 `GlobalSettings`、`GlobalSettingsStore`、`settings(forAccountID:)` 与 `effective` 合并
- [x] 4. `CancelIPC` 改为按账号 `DownloadControl` 实例（保留类型嵌套与静态 `displayPath`）
- [x] 5. `QuarkTVClient` 支持显式 `statePath` / `extraSyncPaths` 与 2s mtime 热重载
- [x] 6. 扩展实例隔离：`ItemID` 实例化、`QuarkPartialFetcher` 与 `PartialFetchRegistry` 去单例、可变 static 状态实例化、`invalidate` 取消本实例刷新任务、按域热重载与 mountmap 刷新请求路由
- [x] 7. QL 扩展按 `mountmap.json` 最长前缀路由 `tvstate-<accountID>.json` 并保持字符串级路径解析
- [x] 8. 宿主 `main.swift`：账号域生命周期操作、CLI `--account`/`--status`、按账号唤醒/远端刷新、右键取消/预览播放按 mount 路由、10s mountmap/QL 同步定时器、启动迁移与快照模式隔离
- [x] 9. `SettingsUI.swift` 多账号侧边栏、5 个账号 Tab、账号管理页与添加账号 sheet、通用设置页与跨账号参数同步、去 `pkill`/去 `reimportItems`、多页面离屏快照
- [x] 10. `build.sh` 将 `AccountStore.swift` 加入宿主、FP 扩展与 QL 扩展编译列表
- [ ] 11. 实机双账号验证（主 agent 在隔离环境执行）：两个账号同时挂载、各自扫码 TV 原画、跨账号取消下载隔离、移除单账号不影响另一账号、QL 双账号预览
