# 飞牛影视（fnOS TrimMedia）原生私有协议规范与 OcPlayer 接入说明

本文档记录经 fnOS v1.2.1102（飞牛影视前端 `0.9.8` / `mediasrv 0.8.45`）实机验证的原生私有 REST 协议，以及在 OcPlayer 中的跨平台架构实现。

---

## 1. 协议概览与地址规范

- **应用根路径**：飞牛影视服务挂载在 `/v` 下（支持 HTTP/HTTPS 及反向代理前缀，例如 `http://<host>:5666/v`、`http://<host>:8005/v`、`https://<domain>/<prefix>/v`）。
- **API v1 路径前缀**：`{apiBase}/api/v1/...`（其中 `{apiBase}` 为规范化后以 `/v` 结尾的根 URL）。
- **响应信封**：业务 JSON 接口统一返回 `{"code": 0, "msg": "", "data": ...}`，`code == 0` 表示成功。

---

## 2. `authx` 请求签名算法

业务 JSON 接口需在 HTTP Header 中携带 `authx`：

```text
authx: nonce=<6位随机整数>&timestamp=<Unix毫秒>&sign=<32位小写MD5>
```

### 计算步骤
1. **`data_hash`**（32 位小写 MD5）：
   - `GET`：将 query 参数按 key 字典序升序排列，拼为 `k=v&...`（`decodeURIComponent` 后原样拼接，无参数时为空字符串 `""`），取 MD5。
   - `POST` / `PUT` / `DELETE`：对紧凑 JSON body 字符串（无 body 时为 `""`）取 MD5。
2. **最终签名 `sign`**：
   ```text
   payload = "<SALT>_<pathname>_<nonce>_<timestamp>_<data_hash>_<WEB_API_KEY>"
   sign    = MD5(payload)
   ```
   - `pathname` 为完整 HTTP 请求路径（含 `/v/api/v1/...` 前缀）。
   - 常量定义在 [core/crates/ocp-fnos/src/authx.rs](../core/crates/ocp-fnos/src/authx.rs)。
3. **免签名白名单**：
   - `GET /v/api/v1/sys/img/*`
   - `GET /v/api/v1/media/*`
   - `POST /v/api/v1/play/record`
   - `GET /v/api/v1/task/running`

---

## 3. 认证与媒体直连

- **登录**：`POST /v/api/v1/login`
  ```json
  { "username": "<user>", "password": "<pass>", "app_name": "trimemedia-web" }
  ```
  返回 `data.token`（32 位十六进制字符串）。随后调用 `GET /v/api/v1/user/info` 获取 `guid` 与 `username`。
- **请求鉴权头**：所有需认证的业务接口、图片接口及视频流接口均使用裸 token：
  ```http
  Authorization: <token>
  ```
  > 注意：不接受 Jellyfin/Emby 的 `MediaBrowser Token="..."` 前缀，也不接受 `?token=` URL 查询参数（未带 `Authorization` 或 `Cookie: Trim-MC-token=<token>` 会返回 `{"msg":"Auth Failed"}`）。
- **图片直连与服务端缩放**：
  `GET /v/api/v1/sys/img/{relative_path}?w={maxWidth}` + `Authorization: <token>`（无需 `authx`）。
- **原画视频直连流**：
  `GET /v/api/v1/media/range/{media_guid}` + `Authorization: <token>` + `Range: bytes=...`（无需 `authx`，返回 `HTTP 206 Partial Content` 原始容器字节流）。
- **外挂字幕下载**：
  `GET /v/api/v1/subtitle/dl/{subtitle_guid}` + `Authorization: <token>`（仅适用于 `is_external == 1` 的外挂字幕；内封字幕由播放器内核直接从容器流中解复用）。

---

## 4. 核心端点与 OcPlayer 映射

| OcPlayer Core 命令 | 飞牛影视端点 | 说明 |
|---|---|---|
| `server.probe` / `endpoint.probe` | `GET /v/api/v1/sys/config` + `GET /v/api/v1/sys/version` | 探活 `/System/Info/Public` 失败时自动回退探测 fnOS，返回 `productName: "fnOS TrimMedia"` |
| `server.login` | `POST /v/api/v1/login` + `GET /v/api/v1/user/info` | 无 Quick Connect（`server.quickConnect.*` 返回错误码 `2401`） |
| `server.libraries` | `GET /v/api/v1/mediadb/list` | `Movie -> movies`、`TV -> tvshows`、`Mix/Others -> homevideos`；仅显式设置了自定义封面 `mdb.poster` 时才写入 `primaryImageTag`，否则留空 `null` 由客户端统一使用 2×2 海报拼图兜底 |
| `browse.latest` / `browse.random` | `POST /v/api/v1/item/list` + 并发 `GET /v/api/v1/item/{guid}` + `/tag/genres` | 传 `exclude_grouped_video: 1` 与 `tags: {"type": [...]}`，并并发拉取单条详情补全列表接口缺失的 `backdrops`、`logos` 与 `genres` |
| `browse.resume` / `browse.nextUp` | `GET /v/api/v1/play/list` + 季/剧集反查 `GET /v/api/v1/item/{guid}` | 按 `ts > 0`（继续观看）与 `ts == 0` 分集（接下来看）区分，并通过分集 `parent_guid`（季）→ 剧集 GUID 反查 `seriesID` 与剧集横版背景/主海报 |
| `browse.library`（浏览/分页/筛选） | `POST /v/api/v1/item/list` | 支持 `ancestor_guid`、`tags.type`、`sort_column` / `sort_type` 与观看状态过滤；`sort=random` 无筛选条件时复用 `random_items` |
| `browse.library`（搜索） | `GET /v/api/v1/search/list?q=<term>` | 搜索查询参数名固定为 `q` |
| `browse.detail` | `GET /v/api/v1/item/{guid}` + `POST /v/api/v1/person/list/{guid}` + `GET /v/api/v1/tag/genres` | 并发拉取详情、演职员表与流派字典；`trim_id`（`tm`/`tt` 前缀）提取为 `tmdbID` |
| `browse.seasons` | `GET /v/api/v1/season/list/{tv_guid}` | 保留 `season_number: 0`（Specials） |
| `browse.episodes` | `GET /v/api/v1/episode/list/{season_guid}` | 支持单季或跨季拉取与连播切片（`startItemId` / `limit`） |
| `playback.info` / `media.fileInfo` / `media.subtitles` | `POST /v/api/v1/play/info` + `GET /v/api/v1/stream/list/{guid}` | 将 `files` / `video_streams` / `audio_streams` / `subtitle_streams` 投影为统一 `PlaybackInfo`、`fileInfo` 与外挂字幕清单 |
| `server.imageURL` | `/v/api/v1/sys/img/{tag}?w={maxWidth}` | 无状态构造，直接使用条目/库的 `tag` 相对路径 |
| `server.streamURL` | `/v/api/v1/media/range/{media_guid}` | 原画 Range 直连 |
| `report.start` / `report.progress` / `report.stopped` | `POST /v/api/v1/play/record` | 上报 `item_guid`、`media_guid` 与播放秒数 `ts` |
| `server.markPlayed` / `server.markUnplayed` | `POST` / `DELETE /v/api/v1/item/watched` | 标记已看 / 未看 |

---

## 5. 代码分布

- **Rust Core**：
  - `core/crates/ocp-fnos/`：`authx` 签名、URL 构造、DTO 与规范投影、`FnOsClient` 及 mock/实机契约测试
  - `core/crates/ocp-jellyfin/src/lib.rs`：`ServerKind::FnOs`（序列化 `"fnos"`）
  - `core/crates/ocp-core/src/lib.rs` & `core/crates/ocp-core/src/probe.rs`：fnOS 命令分发与自动探活回退
- **Apple（macOS / iOS）**：
  - `apps/apple/Packages/JellyfinKit/Sources/JellyfinKit/`：`ServerKind.fnos`、`FnOsServer.swift`、`FnOsLoginSession.swift`、`MediaServerLogin.swift`、`MediaServerFactory.swift`、`RustCoreMediaServer.swift`、`ExternalSubtitles.swift`、`ServerProfile+ImageURL.swift`
  - `apps/apple/App/Shared/`：`AppModel+Endpoints.swift`、`OnboardingView.swift`、`OnboardingWelcomeView.swift`、`ServersView.swift`
- **Windows**：
  - `apps/windows/src/OcPlayer.Windows/Services/`：`MediaServer.cs`、`ImageDiskCache.cs`（按 origin 注入 `Authorization` 头）、`ServerSubtitleService.cs`
  - `apps/windows/src/OcPlayer.Windows/Features/`：`ServerConnectionView.xaml` & `ServerConnectionView.xaml.cs`

---

## 6. 实机集成测试方式

仓库内不保存任何测试服务器地址或凭据。`ocp-http` 与 `ocp-core::network::NetworkService` 会自动识别内网/回环/私网 CIDR（RFC 1918 / 链路本地 / `100.64.0.0/10` / `.local` 等）并改走 `.no_proxy()` 直连，避免系统 HTTP 代理误拦局域网或虚拟机地址。需要针对真实 fnOS 实例运行集成测试时，通过环境变量注入即可：

```bash
cd core
FNOS_TEST_URL=http://<fnos_host>:5666 \
FNOS_TEST_USER=<username> \
FNOS_TEST_PASS=<password> \
cargo test -p ocp-fnos -p ocp-core -- --ignored --nocapture
```
