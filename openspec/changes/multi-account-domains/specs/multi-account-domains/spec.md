## ADDED Requirements

### Requirement: 每账号独立域与配置隔离
系统 SHALL 为每个已配置夸克账号维护独立的 `NSFileProviderDomain`（独立 `domainID`）与独立的 `accounts/<accountID>/` 配置目录，并在所有挂载、卸载、刷新与取消操作里仅作用于目标账号的域。

#### Scenario: 仅禁用指定账号挂载
- **WHEN** 用户对账号 B 执行禁用或「卸载本账号挂载」
- **THEN** 系统只移除账号 B 的 `domainID` 对应的已注册域，账号 A 的域、配置与在途传输保持不变

### Requirement: 旧默认域无损平滑迁移
系统 SHALL 使用跨进程 `flock` 与锁内幂等检查将旧根 `config.json` 等状态只复制迁移到 `accounts/default/`，保留原 `com.guobin.quarkpan.main` 域与 `config.json`/`tvstate.json` 镜像，绝不重放旧取消/刷新队列。

#### Scenario: 已存在 accounts.json 时不重复迁移
- **WHEN** `accounts.json` 已存在（包括用户移除默认账号后写入的空数组 `[]`）
- **THEN** 迁移直接返回，不重新生成 `default` 账号，也不覆盖 `accounts/default/` 中已有文件

### Requirement: 同进程多域实例隔离与热重载
扩展 SHALL 在每个 `init(domain:)` 实例内独立持有目录缓存、路径映射、分片下载器、部分拉取注册表、TV Token 客户端与取消/刷新监听状态，并在配置 mtime 或 TV Token mtime 变化后约 2 秒内热重载，不使用 `pkill`。

#### Scenario: 同进程内一个域配置更新不影响另一域
- **WHEN** 宿主只改写账号 B 的 `config.json` 并发送本域 workingSet signal
- **THEN** 账号 B 对应域实例在约 2 秒内重建其 `QuarkClient`，账号 A 的实例 client 与在途下载任务不受影响

### Requirement: QuickLook 按挂载前缀路由 TV Token
QL 扩展 SHALL 仅通过字符串最长 `mountPath` 前缀匹配（不访问 CloudStorage 文件元数据）确定请求所属账号，并读取 `<QLSupport>/tvstate-<accountID>.json` 获取该账号 TV Token 播放流。

#### Scenario: 第二个账号挂载中的视频快速预览
- **WHEN** 用户预览第二个账号挂载目录内的一个视频文件
- **THEN** QL 扩展根据该文件所在 `mountPath` 匹配到第二个账号并读取其专属 TV Token 副本请求转码流

### Requirement: 安全离屏快照模式
宿主在 `--snapshot-settings <dir>` 模式下 SHALL 仅执行本地迁移与界面渲染并自行退出，不得触发网络请求、域注册/移除、模态循环或任何进程结束命令。

#### Scenario: 命令行执行快照
- **WHEN** 运行 `QuarkPan --snapshot-settings /tmp/xxx`
- **THEN** 60 秒内生成非空 `tab0.png`..`tab4.png`、`accounts-manage.png` 与 `global.png` 并以退出码 0 自行退出
