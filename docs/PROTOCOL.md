# 夸克网盘 Web 协议文档（逆向 + 实测）

> 依据：niuhuan/quarkpan-rs（GPL，仅参考端点，未复制代码）+ 本机 curl 实测（2026-12-21）。
> 认证方式：浏览器 Cookie（从 pan.quark.cn 登录态复制），夸克官方开放平台 API 需开发者审核，未采用。

## 1. 基础约定

- API 基址：`https://drive.quark.cn`（rename 例外：`https://drive-pc.quark.cn`）
- 必带请求头：
  - `User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch`
  - `Origin: https://pan.quark.cn`
  - `Referer: https://pan.quark.cn/`
  - `Cookie: <登录态>`（关键键：`__pus`/`__puus`/`__kp`/`__kps`/`__ktd`/`__uid`）
- 响应结构：`{"status":200,"code":0,"message":"","data":...,"metadata":...}`，`status==200` 即成功
- `fr=pc` 参数：PC 通道；`fr=h5` 返回 403 h5 forbidden（实测）
- Cookie 子集：仅 `__puus` + UA 也能访问直链/接口（实测）

## 2. 目录枚举

```
GET /1/clouddrive/file/sort?pr=ucpro&fr=pc&pdir_fid={fid}&_page={page}&_size={n}&_fetch_total=1&_fetch_sub_dirs=0&_sort=file_type:asc,updated_at:desc,
```

- 根目录 `pdir_fid="0"`
- 实测条目字段（完整 JSON）：`fid, file_name, pdir_fid, category, file_type, size, format_type, status, dir, file, created_at, updated_at, l_created_at, l_updated_at, include_items(文件夹子项数), duration, fps, thumbnail, big_thumbnail, cover_face_boundary, obj_key, ...`
- **视频/图片文件返回 `thumbnail`/`big_thumbnail` URL 字段**（文件夹/文档无）：
  - 视频：`/1/clouddrive/file/video/thumbnail?fid=` + `/1/clouddrive/file/video/quick?fid=`
  - 图片：`/1/clouddrive/file/thumbnail?fid=` + `/1/clouddrive/file/quick?fid=`
- 分页：`_page` 从 1 开始，`metadata.total` 为总数

## 3. 下载

### 3.1 换取直链

```
POST /1/clouddrive/file/download?pr=ucpro&fr=pc
Content-Type: application/json
{"fids": ["<fid>"]}
```

响应 `data[0]`：`fid, download_url, md5`。

### 3.2 直链下载（实测结论）

- 直链形如 `https://dl-pc-zb.drive.quark.cn/<path>?auth_key=...&sp=100&token=...&ork=...&ud=...&dfi=...&filename=...`
- **必须带 Cookie**（无 Cookie 返回 412）；至少带 `__puus`
- **不支持 Range**：`accept-ranges: bytes` 是幌子，任何 Range 请求（前缀/中段/后缀、HTTP1.1/2、有无 Referer/Origin、Chrome/Electron UA、原文件/转码/HLS 分片）均返回 `200 + 全量内容`
- 全量下载速度实测 ~10MB/s
- `ETag` 存在（`"<MD5大写>-1"` 形式）
- 直链有时效（auth_key 内含过期时间，实测数小时内有效），失效后需重新 POST 换链

### 3.3 转码流（视频预览，非原文件字节）

```
POST /1/clouddrive/file/download?pr=ucpro&fr=pc
{"fids": ["<fid>"], "resolution": "super"}
```

- 带 `resolution` 参数时服务端切到转码 bucket，返回转码后的 mp4（如 21GB 原片 → super 档 1.59GB）
- **转码内容 ≠ 原文件字节**，不能用于 File Provider 文件物化，仅可用于播放器预览类场景
- `resolution=low` 可能返回 14006 "no host for bucket ...video-preview"（该档位无转码）
- 转码直链同样不支持 Range（实测 200 全量）

### 3.4 转码档位（实测扫描）

对 21GB mkv 实测 `resolution` 档位：

| 档位 | 结果 |
|---|---|
| `high` | ✅ 转码 1.07GB |
| `super` | ✅ 转码 1.59GB |
| `low` | ❌ 400（该文件无此档转码） |
| `normal`/`2k`/`4k`/`1080p`/`720p`/`origin`/`original`/`source` | 返回原文件大小（未知档位回退原文件） |

档位是否可用取决于服务端是否已完成对应转码。

### 3.5 HLS 播放通道（网页播放器实际链路，抓包确认）

网页播放器**不用 Range**，走标准 HLS：

- 域名：`video-play-h-zb.drive.quark.cn`
- 结构：`/qv/<sha1路径>/media.m3u8`（播放列表）→ `media-<hash>-<N>.ts`（按序号分片）
- 鉴权：URL 参数（`auth_key` + `token` + `ct`）为主，请求携带 drive Cookie + 播放会话派生的 `Video-Auth` Cookie
- 实测：`.ts` 分片用 drive Cookie 即可 GET（200，`video/MP2T`，MPEG-TS 魔数 `0x47`）；分片 URL 内含 auth，无需 Range
- seek = 请求不同序号的分片，与 Range 无关
- **m3u8 播放列表 URL 无法用分片 URL 的参数复刻**（403），列表签名单独生成——如需复刻播放链路需抓播放器初始化请求逆向
- 分片的 Range 同样被忽略（200 全量）

### 3.6 对 File Provider 的含义

- 无 Range → **无法实现 NSFileProviderPartialContentFetching 的按需分片读取**，大文件只能整文件物化
- 不实现 partial fetch 协议时 macOS 要求完全下载后才能打开——与飞牛 Provider 早期行为一致，可接受

## 4. 缩略图（实测）

### 4.1 Web 列表内嵌端点（已弃用，Cookie 过期即 401）

- 端点：Web 列表返回的 `thumbnail`（如 `/1/clouddrive/file/video/thumbnail?fid=...`）/`big_thumbnail`（`/video/quick?fid=`）URL
- 无 Cookie 或 Cookie 过期返回 **401 `{"status":401,"code":31001,"message":"require login [auth expired]"}`**（实测 2026-12-25：Cookie 4 天后 `__pus` 失效，即使 `list` 仍 200，thumbnail / video/preview / video/thumbnail / big_thumbnail 全部 401；加 `pr=ucpro&fr=pc` 或替换 `__puus` 均无效）
- 带有效 Cookie 访问返回 **302 → CDN 图床 URL**，需跟随重定向取图
- 结论：Web 缩略图与 Web 下载链一样依赖人工换 Cookie，不可作为 File Provider 缩略图主通道

### 4.2 TV 列表内嵌 CDN 缩略图直链（2026-12-25 起扩展采用）

- 端点：`GET https://open-api-drive.quark.cn/file?method=list&parent_fid=<fid>&page_size=100&page_index=N`（完整 TV 签名头 + `access_token`，见第 9 节）
- TV 列表每项 `files[]` 内嵌字段：
  - `thumbnail_url`：`https://dl-c-zb-u.drive.quark.cn/.../preview?auth_key=<过期时间戳-...>&sp=100&token=...`（实测视频封面 WEBP 约 640×480）
  - `big_thumbnail_url`：`.../quick?auth_key=...`（实测约 400×300 WEBP，尺寸不一定大于 thumbnail_url）
  - 视频（TV `category=1`）和图片（TV `category=3`，音频 `category=2`）绝大多数有这两个字段；文件夹/文档/音频无
- **下载鉴权**：URL 自带签名（`auth_key` 有效期约 10800s = 3 小时），**无需任何 Cookie**，带 TV UA 或普通 UA 均返回 200 `image/webp`（也可直接不带查询参数外的特殊头直连）
- **过期处理**：超过 `auth_key` 有效期或链接被拒（401/403）时重新 `method=list` 取新 URL 重试；扩展内 `thumbDirCache` 缓存父目录列表 10 分钟（`QuarkPartialFetcher.remoteThumbnail`）
- **取图校验**：必须用图片魔数（PNG/JPEG/GIF/WebP RIFF）校验响应体，拒绝非图片错误体；扩展优先取 `thumbnail_url`、回退 `big_thumbnail_url`，失败再对文档类走本地 QuickLook 生成
- `GET /1/clouddrive/file/video/preview?fid=` 返回的也是 302 → 视频封面 WEBP，非视频流

## 5. 写操作（端点来自 quarkpan-rs，删除/重命名未逐一实测）

### 5.1 创建文件夹

```
POST /1/clouddrive/file?pr=ucpro&fr=pc
{"pdir_fid":"0","file_name":"xxx","dir_path":"","dir_init_lock":false}
→ data.fid
```

### 5.2 重命名（注意域名为 drive-pc）

```
POST https://drive-pc.quark.cn/1/clouddrive/file/rename?pr=ucpro&fr=pc&uc_param_str=
{"fid":"<fid>","file_name":"新名字"}
```

### 5.3 删除（进回收站）

```
POST /1/clouddrive/file/delete?pr=ucpro&fr=pc
{"action_type":2,"exclude_fids":[],"filelist":["<fid1>","<fid2>"]}
```

### 5.4 移动（quarkpan-rs 未含 move；官方 CLI 有 move 命令）

待实测：推测为 `POST /1/clouddrive/file/move`，body 含 `fids/action_type/to_pdir_fid`（参照官方 CLI move type=1 同步模式）。

### 5.5 回收站（2026-12-30 实测确认）

**列表（只读）**：
```
GET https://drive.quark.cn/1/clouddrive/file/recycle/list?pr=ucpro&fr=pc&uc_param_str=&_page={1}&_size={50}&_fetch_total=1
```
- 只支持 GET（POST 返回 405）；`/file/recycle`、`/file/trash` 返回 404。
- 响应 `data.list` 数组，`data.total` 为顶层记录总数（另有 `deep_recycle_stat.deep_recycle_count` 为深层回收计数）；`metadata._count` 只是当前页条数，分页须看 `data.total`。
- 条目关键字段：`record_id`（每次删除记录的唯一 ID，恢复/彻底删除都用它，不是 `fid`）、`fid`、`file_name`、`file_type`（**0 表示目录**，此时 `include_items` 存在；文件 `file_type>=1` 且无 `include_items`，全量 69 条实测零误差）、`size`（目录为 0）、`updated_at`/`move_recycle_at`（毫秒时间戳）、`pdir_fid`（原父目录 fid，`"0"` 为根目录）、`move_deep_recycle_at`/`invisible_remain`（进入深度回收期限）。无 `dir` 布尔字段。
- 回收站目录内部子项：`file/sort?pdir_fid=<回收站目录fid>` 返回 200 空列表，无法通过该接口列举已删目录内部内容；已删条目的 `fid` 调 `/file/download` 返回 `404 code=21001 file not found`（废纸篓内文件不支持直接下载）。

**恢复（放回夸克网盘）**：
```
POST https://drive.quark.cn/1/clouddrive/file/recycle/recover?pr=ucpro&fr=pc&uc_param_str=
{"select_mode": 2, "record_list": ["<record_id>", ...]}
```
- 异步任务：`data.task_id` → 轮询 `GET /1/clouddrive/task?pr=ucpro&fr=pc&task_id=<id>&retry_index=0`，`data.status==2` 完成、`3` 失败（500ms 间隔）。服务端恢复到原父目录（原父目录不存在时由服务端兜底恢复，官方说明为恢复到根目录等位置）。
- **危险约束**：`select_mode` 必须为 `2` 且 `record_list` 为非空字符串数组（元素是 `record_id` 不是 `fid`）；`select_mode: 1` 是“全部”语义（空 `record_list` 会恢复整个回收站），严禁使用。

**彻底删除（清倒回收站单项）**：
```
POST https://drive.quark.cn/1/clouddrive/file/recycle/remove?pr=ucpro&fr=pc&uc_param_str=
{"select_mode": 2, "record_list": ["<record_id>", ...]}
```
- 通常同步完成（`data.finish=true`），若返回 `task_id` 且未完成同样轮询 `/file/task` 的 `/clouddrive/task`。同样严禁 `select_mode != 2` 或空 `record_list`。

**macOS 废纸篓同步架构（2026-12-30 上线）**：
- 复制式扩展的 macOS 废纸篓内容由工作集（`.workingSet` 事件流）中 `parentItemIdentifier == .trashContainer` 的条目维持，fileproviderd 不会响应 `signalEnumerator(for: .trashContainer)` 全量枚举 `.trashContainer`。
- 本机删除：`modifyItem` trash 分支调 `file/delete` 后，顶层 `parentID` 改 `.trashContainer` upsert 进工作集，**整棵已知子树保留在工作集**（子项 `parentID` 不变，绝不发 `didDeleteItems`/墓碑，否则 `itemReadyToDelete` 会把废纸篓内目录的子项抹成空壳）；元数据持久化到 `trashed-items.json`（`TrashedRecord` 含 `path/name/isDirectory/size/mtime/parentID` 及可选 `recordID/fid/pdirFid`）。`cachedItem`/`resolveItem`/`loadContainer` 优先命中 `trashed-items.json`，不回旧父目录枚举。
- 服务端历史回收站：扩展启动后约 5s 首轮、之后每 25s 调 `recycle/list` 全量分页拉取并合并进 `trashed-items.json` 与工作集（`parentID = .trashContainer`）。服务端独有条目 `itemIdentifier` 为 `"t" + record_id`（非路径型，`ItemID.decode` 返回 nil，`cachedItem` 须先查 `trashedRecord` 再 `ItemID.decode`），`path` 存 `recycle://<record_id>` 哨兵避免与真实路径前缀冲突。本机刚删记录先以 `"f<路径>"` 为 key，后续轮询按 `fid` 优先、唯一同名同类型次之匹配绑定服务端 `recordID` 并**保留原 identifier 不闪烁**；仅对已绑定 `recordID` 的记录做“从服务端列表消失即移出废纸篓”对账，未绑定本地记录绝不因列表暂未出现而被误删。所有 `recycle/list` 记录均平铺为 `.trashContainer` 直接子项（即使其 `pdir_fid` 恰好也是回收站内某目录的 `fid`，也与夸克网页回收站列表一致）。
- “放回原处/移出废纸篓”：`modifyItem` 命中 `trashedRecord` 且 `parentItemIdentifier != .trashContainer` 时调 `recycle/recover` 并等待任务完成，再核验落点路径、清除 `trashed-items.json` 对应子树记录并保留 `wsStore` 子树把根条目 `parentID` 改回原父目录 upsert。“清倒废纸篓/立即删除”：`deleteItem` 命中 `trashedRecord` 时先确保绑定 `recordID`（无则立即同步一次列表），调 `recycle/remove` 成功（或服务端已无该记录）后按 `parentID` 链清理 `trashed-items.json` 与 `wsStore` 子树并发墓碑。

## 6. 上传（端点来自 quarkpan-rs，未实测）

流程：pre → 本地算 md5+sha1 → hash（秒传判定）→ 分片 OSS PUT（每片带 Authorization=auth_key）→ finish。

1. `POST /file/upload/pre?pr=ucpro&fr=pc`
   `{"file_name","size","pdir_fid","format_type"(MIME),"ccp_hash_update":true,"l_created_at","l_updated_at","dir_name":"","parallel_upload":false}`
   → `data`: `task_id, upload_id, auth_info, upload_url, obj_key, fid, bucket, callback`；`metadata`: `part_size, part_thread`
2. `POST /file/update/hash?pr=ucpro&fr=pc` `{"md5","sha1","task_id"}` → `data.finish`（true=秒传完成）
3. 分片：`PUT https://{bucket}.{upload_url}/{obj_key}?partNumber={n}&uploadId={id}`，头：
   - `Authorization: {auth_key}`（auth_key 由 `POST /file/upload/auth` 对 auth_meta 签名得到）
   - `Content-Type: <mime>`, `x-oss-date: <GMT>`, `x-oss-user-agent: aliyun-sdk-js/6.6.1 Chrome 98.0.4758.80 on Windows 10 64-bit`
   - auth_meta 格式：`PUT\n\n{mime}\n{utc_time}\nx-oss-date:{utc_time}\nx-oss-user-agent:...\n/{bucket}/{obj_key}?partNumber={n}&uploadId={id}`
4. 完成：`POST /file/upload/auth` 拿 commit 的 auth_key（auth_meta 用 POST + Content-MD5 + x-oss-callback 构造），再 `POST https://{bucket}.{upload_url}/{obj_key}?uploadId={id}` body 为 `CompleteMultipartUpload` XML（各片 ETag），头带 `Content-MD5`(XML 的 md5 base64) + `x-oss-callback`(callback JSON 的 base64)
5. `POST /file/upload/finish?pr=ucpro&fr=pc` `{"obj_key","task_id"}`

## 7. 会话维持

- `__puus` 会被服务端通过响应 `Set-Cookie` 轮换（quarkpan-rs 在每次响应后检查并回写）；本地需持久化最新值。实测下载直链未观察到 set-cookie，枚举接口待进一步确认
- Cookie 失效表现：接口返回 401/412 或业务 errno（如 31001 invalid token）；需引导用户重新提供 Cookie（无程序化刷新通道）

## 8. 与飞牛 Provider 的差异要点

| 维度 | 飞牛 fnOS | 夸克 |
|---|---|---|
| 认证 | RSA+AES 登录 + HMAC 签名 + token 过期自动重登 | 浏览器 Cookie，无程序化刷新，失效需人工换 Cookie |
| 下载 | HTTP Range 完整支持（206） | **不支持 Range**，只能全量 |
| 上传 | 临时路径首块 + Trim-From 续传 | OSS 分片 + 秒传（md5+sha1） |
| 标识 | base64url(远端路径) | 服务端 fid（不可由路径推导，需维护路径↔fid 映射） |
| 多卷 | vol1/3/4 跨卷合并 + 重名消歧 | 单一网盘空间，无此问题 |
| 缩略图 | /thumb/getIcon 直接返回图 + 档位回退 | TV 列表内嵌 thumbnail_url CDN 直链（无 Cookie 依赖，见 4.2） |
| 回收站 | 服务端回收站路径可见可枚举 | delete 进回收站，但回收站枚举端点待查 |

## 9. TV 端 API（独立预览播放器通道，PoC 实测通过）

来源：OpenList `quark_uc_tv` 驱动逆向 + 本机 PoC 实测（/tmp/qtv_poc，2026-12-21）。

- API：`https://open-api-drive.quark.cn`；clientID `d3194e61504e493eb6222857bccfed94`；signKey `kw2dvtd7p4t3pjl2d9ed9yc8yej8kw2d`；app_ver `1.8.2.2`；channel `GENERAL`
- 签名（极简）：`x_pan_token = sha256("{METHOD}&{pathname}&{timestamp13}&{signKey}")` hex；`req_id = md5(deviceID + timestamp)`；头 `x-pan-tm/x-pan-token/x-pan-client-id`；设备伪装 Xiaomi M2004J7AC + TV UA
- 登录：GET `/oauth/authorize`（qrcode=1）→ 二维码 → 夸克 App 扫码 → GET `/oauth/code?query_token` 轮询拿 code → POST `http://api.extscreen.com/quarkdrive/token`（code 换 access_token/refresh_token）
- 列表：GET `/file?method=list&parent_fid=0&order_by=3&desc=1&page_size=100&page_index=0`
- 转码流：GET `/file?method=streaming&group_by=source&fid=…&resolution=low,normal,high,super,2k,4k&support=dolby_vision` → `data.video_info[]`（resolution/size/format/url）

实测（21GB mkv）：

| 档位 | 格式 | 大小 | Range | AVURLAsset |
|---|---|---|---|---|
| 4k | mp4 (video-play-p-zb) | 6.4GB | ✅ 206 | ✅ 可播 8596s |
| super | mp4 | 1.59GB | ✅ 206 | ✅ |
| high | mp4 | 1.07GB | ✅ 206 | ✅ |
| low | HLS m3u8 (video-play-hp-zb) | — | ❌（分片流本身不需要） | ✅ |

**关键结论**：TV 通道转码直链（video-play-p-zb 域）支持 Range/206，与 Web 下载通道（dl-pc，无 Range）不同；且档位更多（4k 存在）。转码字节仍 ≠ 原文件字节，**不能用于 File Provider 文件物化**，但独立预览播放器全链路可行：扫码登录 → streaming API → AVPlayer 直接播放（mp4 档支持 seek）。

### 9.1 TV `method=download` 原文件下载链（2026-12-25 实测支持 Range 206，可用于原文件分片读取）

> **重要修正**：此前“夸克原文件全线不支持 Range”的结论**仅对 Web 网页 Cookie 换链通道成立**（`POST drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc` + `__pus` Cookie 换出的 `dl-pc-zb` 链接，Range 均回 200 全量）。TV 接口的 `method=download`（注意不是 `method=streaming` 转码）返回的**原文件下载链接实测完整支持 HTTP Range**。

- 请求（复用 `QuarkTVClient` 的 TV 签名头 `x-pan-token`/`x-pan-tm`/`x-pan-client-id` 与 `access_token` 参数）：
  `GET https://open-api-drive.quark.cn/file?method=download&group_by=source&fid=<fid>&resolution=low,normal,high,super,2k,4k&support=dolby_vision`
- 响应：`data.download_url`（原文件链接）、`data.size`（原文件字节大小）。返回 `errno == 0`。
- 直链下载鉴权：**URL 自带签名，无需任何 Cookie**，只需带 TV 的 User-Agent（与 QuarkTV.swift / OpenList QuarkTV 驱动的 302 直连方式一致）。直链与 `access_token` 的有效期及是否绑定 `access_token` 过期时间待进一步实测，File Provider 使用时应每次（或缓存短时）经 `method=download` 重新取链并在 401/403 时重取。
- **真机实测**（2026-12-25，文件 `Stranger.Things.S04E01...mkv`，`data.size = 3312676845` 与挂载原大小一致；仅 TV UA、无 Cookie、收响应头即取消未下 body）：
  - `download_url` 域名：`dl-c-sz-u.drive.quark.cn`（`Server: Tengine`），无 302 跳转，直连即可；
  - `Range: bytes=0-0` → `206`，`Content-Length: 1`，`Content-Range: bytes 0-0/3312676845`；
  - `Range: bytes=0-1048575` → `206`，`Content-Length: 1048576`，`Content-Range: bytes 0-1048575/3312676845`；
  - `Range: bytes=100000000-100001023` → `206`，`Content-Length: 1024`，`Content-Range: bytes 100000000-100001023/3312676845`（任意偏移精确切片）。
- **意义**：夸克原文件可实现 `NSFileProviderPartialContentFetching.fetchPartialContents`（用 `QuarkTVClient` `method=download` 取原文件链发 Range），也可供播放器原画质流式播放，不必走 TV 转码降画质。
- **FP 实现（2026-12-25 落地，`FileProviderExtension.swift`）**：扩展遵循 `NSFileProviderPartialContentFetching`（`minimalRange` 版接口）；内部 `QuarkPartialFetcher`（actor）负责 TV 目录缓存解析 fid（60s TTL）、`method=download` 链接缓存（240s TTL）、token 失效单飞刷新（防并发刷掉 refresh_token）以及链接 401/403/412 失效强制重取重试一次。分片 HTTP 请求使用独立 ephemeral `URLSession`（禁用 Cookie，仅 TV UA），严格校验 `206` + `Content-Range` 精确匹配 + 字节数相等，响应非 206 立即在响应头阶段取消。`fetchContents` 整文件下载亦走 TV `method=download` 原文件链（不依赖网页 Cookie；实测 Web 链下载回调已报 `403 RequestDeniedByCallback: require login [auth expired]`），且内部采用 **4 并发 × 8 MB Range 分块稀疏写入**（复用 `RangeTaskHandler` 严格校验 206 + `Content-Range`、4 次分块重试、401/403/412 单飞刷新直链、首 64 字节错误页嗅探、`progress.cancellationHandler` 取消立即中断底层 URLSessionDataTask）。注意 TV CDN 对**不带 Range 的普通 GET** 会严重限速（实测约 87 KB/s，远低于 Range 分片速率），因此禁止退回裸 GET 单流下载。`fetchContents`/`fetchPartialContents`/`QuarkEnumerator.item` 回传前必须经 `resolveItem`/`healStaleSize` 拿到真实元数据并同步写回 `cache`，**绝不回传 size=0/epoch 的 placeholder**，避免版本号震荡触发 `itemChangedRemotely` 循环全量重拉。TV `tvstate.json` 存于 FP 沙箱自身容器 `Application Support/QuarkPanProvider/tvstate.json`（0600，宿主非沙箱写状态时同步一份到 FP 容器）。
- **实测踩坑与铁律（2026-12-25 真机验收通过）**：
  - 交付给 `completionHandler` 的临时文件**必须 `seek(alignedStart)` 后以稀疏镜像方式写入 `data`**（文件内偏移 == 原文件绝对偏移），`range` 参数传 `(Int(alignedStart), data.count)`；若直接从临时文件偏移 0 写数据，非 0 偏移区间系统按 `range.location` 读取越界报 `EINVAL (libfssync.VFSFileError 33 cannotMaterialize)`。
  - 返回的 `item` 的 `itemVersion`（`g3-<int(mtime)>-<size>`，`g3` 代际于 2026-12-25 切换 TV 缩略图通道时递增）必须与 fileproviderd 数据库一致：缓存尺寸与真值不符时用 `healStaleSize` 保留真实 `mtime` 修正并写回 `cache`，否则系统判 `itemChangedRemotely` 转去整文件 `fetch-content`。占位 `item`（size=0/epoch）不可回传；分片接口**不要抛 `.versionNoLongerAvailable`**（缓存未命中占位版本会误抛并破坏分片通道）。
  - `completionHandler` 的 `error` **只能用 `NSCocoaErrorDomain` 或 `NSFileProviderErrorDomain`**：自定义 domain（如 `QuarkError`、`QuarkPartialFetch`）会被判 `Cocoa 4101 Provider returned unsupported error`，多次失败后 fileproviderd 对该条目任务节流退避；取消错误统一翻译为 `NSUserCancelledError`。
  - `modifyItem`/`createItem` **严禁在 `newContents`/`url` 为 nil 时用 `"/"` 兜底调 `attributesOfItem`**（实测 2026-12-25 根目录 `/` 恰为 `size=736`、`birth/mtime=1796971340`）：非内容修改（双击视频触发的 `lastUsedDate` 等系统元数据 `modifyItem`）一旦取 `"/"` 属性回传，会把条目 `documentSize` 覆盖成 736 并改写 `itemVersion`，触发系统 `itemChangedRemotely` 整文件快照 `fetch-content` 循环导致播放器卡死。非 `.contents` 变更必须沿用 `oldEntry.size`/`oldEntry.mtime`（不得用 `Date()` 刷 mtime）；`modifyItem` 收到的 `item` 是 fileproviderd 代理对象（`item as? QuarkItem` 为 nil），缓存未命中须先枚举父目录补 `cache`，兜底读取代理属性需写成 `(item.documentSize ?? nil)?.int64Value` 与 `item.contentModificationDate ?? nil`（协议属性为双层可选 `NSNumber??`/`Date??`），严禁回退成 `size=0/mtime=1`（版本跳变为 0 同样触发 `content:snap` 整文件物化）；非内容/改名/移动变更不主动调 `feedWorkingSet`；内容上传后优先用服务端 `list` 真值回传；`resolveItem`/`fetchContents` 对该污染特征（`size=736 且 mtime=1796971340` 或 `size=0 且 mtime<=1`）自动 `healStaleSize` 自愈。
  - **`currentSyncAnchor(completionHandler:)` ObjC 签名铁律（2026-12-25 实测踩坑）**：头文件回调参数为 `_Nullable NSFileProviderSyncAnchor`，Swift 签名必须写 `completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void` 并放在 `QuarkEnumerator` 主类体内。若写成非可选 `NSFileProviderSyncAnchor`，Swift 只报 `nearly matches optional requirement` 警告，编译产物**没有 `currentSyncAnchorWithCompletionHandler:` ObjC 方法（`responds(to:)` 为 false）**——导致 `fileproviderd` 的 `loadSyncEngine → read sync anchor` 读不到锚点、`fetch-event-stream` 周期性报 `Cocoa 3328`、并每隔 20~40s 反复 `invalidating database`/`invalidating fpfs` 取消所有在途 `fetchPartialContents`（Cocoa 4099 / `NSFileProviderInternalErrorDomain 12`），把视频分片播放升级成 `全量下载` 快照任务卡死播放器。改为 `NSFileProviderSyncAnchor?` 后 `responds` 为 true、`fetch-event-stream` 3328 归零。
  - **Finder 双击视频流式播放架构（2026-12-25 落地）**：QuickTime/IINA/VLC/QuarkFile 均未声明 `LSSupportsOpeningFilesInPlace`，`NSWorkspace.open` / `open -a` 双击会被 LaunchServices 强制先整文件 `fetchContents` 快照物化再拉起播放器，而夸克 TV `method=download` CDN Range 总带宽实测封顶约 **4.7 MB/s**（4/8/16 并发都一样），几 GB~20GB 视频整下需 15~70 分钟导致播放器卡死。QuarkPan 方案：
    - 宿主 `Info.plist` 声明 `LSSupportsOpeningFilesInPlace=true` 和 `CFBundleDocumentTypes`（`CFBundleTypeRole=Viewer`、`LSHandlerRank=Default`；扩展名单独逐项用 `CFBundleTypeExtensions` 声明，**不要同项混写 `LSItemContentTypes=[public.movie]`**，否则 LaunchServices 只绑定 `public.movie` 丢弃扩展名绑定）；再通过 `LSSetDefaultRoleHandlerForContentType` 将 mp4/mkv/mov/avi 等 UTI 默认 handler 设为 `com.guobin.quarkpan`。
    - 宿主 `AppDelegate.application(_:openFile:)`/`openFiles` 统一走 `LoopbackStreamServer`（`127.0.0.1` 随机端口 + token UUID 路由，每连接独立 `open/fstat/pread/close`，512KB 块 + `SO_NOSIGPIPE` + `SO_SNDTIMEO=30s` + `Connection: close`，**连接处理必须并发队列**——串行 DispatchQueue 会被播放器并发第二条 Range 连接饿死）做 `pread` 流式代理，将 `http://127.0.0.1:<port>/...` URL 直接以 `Process` argv 传给 **IINA**（回退 VLC，再回退内置 AVPlayer），绕过 LaunchServices 预物化与 `file://` `NSFileCoordinator` 快照路径。实测 MKV 与 4K MP4 均纯 `fetchPartialContents` 2MB 分片推进（30s 45 次/0 整文件、20s 31 次/0 整文件），文件保持 dataless 且 `stat` 大小为真值。
    - 早期 `open -a` 失败遗留的 `⧗persisted` `fetch-content` 任务会在扩展重启后重放抢占带宽，可用宿主 CLI `QuarkPan --evict <远端路径>`（内部调 `NSFileProviderManager.evictItem`）取消并清理。
  - 早期错误迭代产生的持久化失败任务（日志标 `⧗persisted`）与 `captured` 引用存于 fileproviderd SQLite，**重启 `fileproviderd` 不会清除**；测试或联调早期失败过的个例会因此重放失败并周期性节流，而从未触碰过的正常条目分片与流式播放完全正常。验收结果：全新 MP4 经 AVPlayer 实时推进播放、MKV 经 IINA 顺序 2MB 分片流式播放，文件全程保持 dataless、零全量下载。
- **参考与社区佐证**：
  - OpenList `drivers/quark_uc_tv`：`VideoLinkMethod` 默认 `download`（注释“download(可获取源视频) or streaming(获取转码后的视频)”），`getDownloadLink` 调 `/file` `method=download`，支持 302，`Concurrency: 3, PartSize: 10MB`；而 Web 驱动被强制 `WebProxy=true, WebdavPolicy="native_proxy"`（[OpenList 文档](https://doc.oplist.org/guide/drivers/quark)）。
  - [tvbox-silicon QuarkTV.swift](https://github.com/jo32/tvbox-silicon/blob/main/Sources/TVCore/QuarkTV.swift)：`/file?method=download` 取原文件、`cdnHeaders` 只含 TV UA（无 Cookie）、`Range: bytes=0-0` + `Content-Range` 探长。
  - Web 通道不认 Range 的旁证：[quarkpan-rs](https://github.com/niuhuan/quarkpan-rs) `api.rs` 对 `pr=ucpro&fr=pc` 链接续传时检查非 206 并报 `server did not honor range request for resume download`。
  - 另一条官方 OAuth 开放接口通道 `POST /open/v1/file/get_download_url`（Bearer token）也支持 Range 续传（`.quarkpart`），但 CDN 请求需带 `Cookie: x_pan_client_id=<client_id>; x_pan_access_token=<access_token>`（缺失返回 412）——见 [quark-skill-driver](https://pkg.go.dev/cnb.cool/tanlisheng/quark-skill-driver)（该通道需 OAuth AppID/SignKey，TV 通道则无需此申请）。

## 10. 实测记录（续）

- 2026-12-21（TV PoC）：QR 扫码登录成功（extscreen 中转换 token）；list/streaming 全通；4k/super/high mp4 直链 206 + AVURLAsset 可播；low 档 m3u8 可播

- 2026-12-21：枚举(200)/直链(200)/Range(不支持)/转码(resolution=super 生效)/缩略图(302+Cookie)/无Cookie直链(412)/无Cookie缩略图(401)，详见当日会话
- 2026-12-21（HLS 定论）：用户抓包网页播放器确认为 HLS（media.m3u8 + media-N.ts）；.ts 分片带 drive Cookie 可直接 GET（200 video/MP2T）；分片 Range 亦不支持；m3u8 参数复刻 403；resolution 档位扫描（high/super 转码生效，low 400，未知档位回退原文件）
