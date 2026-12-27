# Windows 文件媒体库

Windows 客户端通过共享 Core 的 `OcpFileLibrary` 接入本地文件夹、WebDAV 和 SMB。
入口为「设置 → 媒体来源」、首页来源名称，以及「打开文件」下拉菜单。

## 使用

1. 在「TMDB 元数据补全」中保存 API Key 或 Read Access Token；需要时配置 API / 图片镜像。
2. 进入「媒体来源」，添加本地分类或 WebDAV / SMB 来源。在添加窗口验证 TMDB，并选择电影或电视剧分类。
3. 本地分类通过 Windows 文件夹选择器添加目录，可以多次添加不同磁盘的文件夹。整个应用复用一个本地来源，各分类可以有多个根目录。
4. 远程来源先验证连接，再逐级浏览并选择目录。WebDAV 支持 Basic、Bearer 和匿名访问；SMB 支持账号密码、域、访客，以及签名 / SMB3 加密选项。
5. 创建后自动扫描并切换到该来源。分类管理提供目录增删、重命名、扫描与刮削的暂停 / 恢复 / 取消、失败重试、未匹配作品与手动 TMDB 匹配。

首页、分页搜索、排序、已看筛选、作品详情、季 / 集选择、特别篇、下一集、播放版本选择、续播、观影记录复用 Windows 的现有页面和播放器。
一次浏览一个来源；Jellyfin / Emby / 飞牛影视和每个文件来源的查询、进度与观看统计相互独立。
删除来源、分类或根目录只移除相应索引和记录，不删除原始视频。

## 数据与生命周期

- `FileLibraryService` 管理能力检测、目录、播放解析、TMDB 验证和远程凭据恢复。
- 永久索引、匹配和播放状态使用 Core 的 `Library.sqlite`，不进入可清除的服务器浏览缓存。
- 完整扫描确认文件已删除后，Core 仍保留其索引与观影进度（详情可解析），但浏览查询（`library.query.page`）会隐藏整棵子树内已无可用资产的条目；`FileLibraryService.Project` 同时透传 Core 的 `browsable`/`playable` 到 `DemoMedia.Playable`，不可用条目在卡片上压暗并标记「不可用」、详情主播放按钮置灰显示「文件不可用」。
- 当前来源保存在 `file-library-selection.json`；远程密码 / Token 保存到 Windows PasswordVault，按 `accessRef` 标识，启动后按需恢复。
- 本地播放使用 Windows 路径。远程播放使用 Core 的回环租约地址；地址不进入观看记录或分享链接。`PlayerView` 在销毁原生 presenter 后释放租约，文件源切换与重试使用新的 presenter。
- `PlaybackSession` 将文件进度写入 `library.progress.record`，采用来源与叶子条目 ID、单调递增时间戳。文件播放不向媒体服务器发送播放报告。
- TMDB 配置变化立即使旧验证失效。新建分类、搜索候选和刮削需要在线验证；已有索引、观看状态和播放不依赖 TMDB Key。
- 数据迁移包含 `Library.sqlite` 的一致性备份和来源选择；数据库不保存远程明文凭据。

共享协议见 [`../../../core/docs/file-library-contract.md`](../../../core/docs/file-library-contract.md)。

## 验证

以下命令从仓库根执行，需 Windows x64、.NET 10 SDK、Python 3 及已暂存的 Core / Erika DLL。每次使用新的输出目录。

```powershell
dotnet build apps/windows/OcPlayer.sln -c Debug -p:Platform=x64
dotnet build apps/windows/OcPlayer.sln -c Release -p:Platform=x64
dotnet build apps/windows/tests/OcPlayer.Integration/OcPlayer.Integration.csproj -c Debug -p:Platform=x64

# 可选：设置长度至少 60 秒、含音视频轨的本地测试视频，启用真实解码 / 拖动验证。
$env:OCP_TEST_FILE_LIBRARY_MEDIA = 'D:\fixtures\sample.mkv'
dotnet apps/windows/tests/OcPlayer.Integration/bin/x64/Debug/net10.0-windows10.0.26100.0/OcPlayer.Integration.dll `
  --file-library-only D:\verification\file-library

# 沿用上一命令生成的隔离目录。Debug UI 验证自动退出，并输出结果与截图。
$env:OCP_DATA_DIRECTORY = 'D:\verification\file-library\data'
& apps/windows/src/OcPlayer.Windows/bin/x64/Debug/net10.0-windows10.0.26100.0/OcPlayer.Windows.exe `
  --verify-file-library=D:\verification\file-library-ui

dotnet apps/windows/tests/OcPlayer.Integration/bin/x64/Debug/net10.0-windows10.0.26100.0/OcPlayer.Integration.dll `
  --storage-only D:\verification\file-library-storage
```

`--file-library-only` 使用真实 Core、Windows 凭据库和仓库内的回环 WebDAV / TMDB 协议服务，覆盖多目录、本地来源复用、中文与特殊字符路径、S0、下一集、永久进度、过期检查点、手动匹配、凭据更新与重启恢复、来源隔离和观看统计。设置测试视频时，额外验证本地及 WebDAV 原生解码、拖动、暂停和进度保存。

UI 验证覆盖来源 / 分类管理、TMDB 创建门槛、SMB 签名默认值、明暗主题，以及真实 WinUI 播放入口和关闭后的进度保存。截图等待页面过渡结束后采集。

本次验证环境为 Windows x64。SMB 的前端配置、目录浏览、凭据恢复与播放链路已接入共享 SDK，但本机未完成 SMB 协议服务 / 真实 NAS 联调；SMB 服务器兼容性与 Windows ARM64 尚需在对应环境验收。
