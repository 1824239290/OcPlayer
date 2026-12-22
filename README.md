# OcPlayer · 橘猫播放器

<p align="center">
  <img src="apps/apple/Docs/images/home.jpg" alt="OcPlayer 首页：媒体库、继续观看与海报氛围背景" width="880">
</p>

为 Jellyfin / Emby / 飞牛影视打造的原生播放器，也可以把**本地文件夹、WebDAV 与 SMB 共享**直接添加为媒体来源（TMDB 自动刮削）。支持 **macOS** 与 **iOS / iPadOS**（SwiftUI）和 Windows 客户端（WinUI 3 + .NET 10），并维护跨平台共享 Rust Core。播放内核基于 Rust 编写的 [liberika](https://github.com/AimesSoft/liberika)（原名 Erika，内置 FFmpeg 解码 + libass 字幕渲染），弹幕接入弹弹play，另集成观影统计、Bangumi 追番与 MoviePilot 找片 / 下载 / 订阅。

<table>
  <tr>
    <td width="50%" align="center">
      <img src="apps/apple/Docs/images/player.jpg" alt="详情页：背景海报、简介与选集" width="100%">
    </td>
    <td width="50%" align="center">
      <img src="apps/apple/Docs/images/detail.jpg" alt="播放器：原生 HUD、进度条与控制栏" width="100%">
    </td>
  </tr>
</table>

## 功能

- **媒体库** —— 自动识别 Jellyfin / Emby / 飞牛影视，多台服务器记住并可一键切换；一台服务器可配多条地址（局域网 / Tailscale / 反代域名），自动挑最快可达的那条、不通时自动切换；库内排序、观看状态筛选与多源搜索（媒体库 / Bangumi / MoviePilot）；首页继续观看 / 最近添加 / 媒体库 / 接下来看；详情页带完整媒体信息（分辨率、编码、码率，音轨与字幕逐轨列出）与海报氛围背景
- **文件媒体库（本地 / WebDAV / SMB）** —— 把本地文件夹、WebDAV 或 SMB 共享添加为媒体来源：本地库全局唯一，支持跨磁盘、跨目录追加多个文件夹并合并进同一分类；后台扫描后自动刮削 TMDB 海报与简介，未匹配的条目可手动绑定并锁定；与服务器档案共存，一次只显示一个来源，随时在「媒体来源」里切换
- **播放** —— 硬件解码，ArtCNN 画质增强（可选，对亮度做 2 倍重建），HDR / 杜比视界按屏幕能力输出；倍速、音轨与字幕切换、外挂字幕、字幕外观与字号调整、章节跳转、续播、自动连播与画面截图；进度上报服务器，换设备接着看；片头片尾自动识别 + 悬浮「跳过」按钮（社区标注 / 弹幕报点 / 章节等多来源互补）；原生播放器 HUD 与键盘快捷键
- **弹幕** —— 开箱即用：内置公共网关，连上就能用；没匹配上可手动搜索选集、导入本地弹幕或调时间偏移，不透明度 / 显示区域 / 字号 / 类型与过滤规则随时调
- **观影空间（Bangumi 追番 & MoviePilot 找片）** —— 汇总观看时长、活跃度热力图与历史记录；登录 Bangumi 同步收藏、在看进度与每日放送日历，看完自动标记；接入 MoviePilot 按标题搜站点资源、发起下载、管理订阅，下载完自动进媒体库
- **配置备份与多端同步** —— 把 TMDB Key、播放偏好、弹幕设置导出成一个 JSON 文件，跨设备一键恢复；服务器密码等凭据不入备份
- **本地播放** —— 直接打开本地媒体文件或 HTTP(S) 直连链接（macOS 快捷键 `⌘O`）

Bangumi / MoviePilot 不用可在设置里停用，相关入口会自动隐藏。

## 系统要求

- **macOS**：macOS 26 及以上（Apple Silicon）
- **iOS / iPadOS**：iOS 26 及以上（iPhone / iPad）
- **Windows**：Windows 11（最低 Windows 10 1809，x64）
- **服务器**：Jellyfin 10.x / 12.x、Emby 4.x、飞牛影视（fnOS TrimMedia，v1.2.1102 实机验证）；也可以只用本地 / WebDAV / SMB 文件媒体库

## 下载

预编译版本见 [GitHub Releases](https://github.com/1824239290/OcPlayer/releases)（统一 `v*` 标签构建 macOS、iOS 与 Windows；Windows-only 更新可使用 `windows/v*` 标签）：

- **macOS**：`OcPlayer-<版本>-macOS-arm64.dmg`（附 SHA256 校验文件），打开把 App 拖进「应用程序」
- **iOS / iPadOS**：`OcPlayer-<版本>-ios-unsigned.ipa`（附 SHA256 校验文件），未签名，用 [AltStore](https://altstore.io/) / [Sideloadly](https://sideloadly.io/) / TrollStore 等工具重签安装
- **Windows**：`OcPlayer-<版本>-x64(<构建号>)-Setup.exe`（自包含安装程序，附 `SHA256SUMS-windows.txt`）

在「设置 → 关于 → 更新通道」可选择「正式版」或「Preview」。默认接收正式版，Preview 通道同时接收预发布版和正式版的较新更新。

> [!NOTE]
> 产物未经 Apple 公证。macOS 首次打开若遇 Gatekeeper 提示，进入「系统设置 → 隐私与安全性」在安全性分区找到 App 点「仍要打开」即可；iOS 的签名与证书问题请参考所选侧载工具的说明。
>
> macOS 版内置应用内更新：在「设置 → 关于 → 检查更新」或新版本弹窗里点「下载并更新」，下载并校验完成后点「重启并更新」即可。应用自己下载的更新包不带浏览器的隔离标记；首次从浏览器安装仍需按上面的 Gatekeeper 步骤放行一次。
>
> Windows 版同样内置应用内更新：下载校验后点「重启并更新」，应用会退出并由安装助手静默运行安装包，再重新打开新版本。按现有的安装范围运行，按机器安装时可能出现一次 UAC 提示。

## 快速上手

1. **连接服务器**：首次启动输入 Jellyfin / Emby / 飞牛影视的地址与账号密码（Jellyfin 也可用 Quick Connect；Emby 与飞牛影视使用账号密码）。多台服务器都会记住，可在设置里切换或指定启动默认。
   同一台服务器可以有多条地址（比如家里的局域网 IP + Tailscale 的 `100.x` 地址）：换地址再登一次会自动并进同一个服务器（不会多出一条），之后 App 自动挑最快可达的那条用；也可以在「设置 → 管理服务器」里增删地址或固定某条地址。
2. **开始播放**：点海报直接看。看到一半退出，下次从「继续观看」接着放。
3. **弹幕**：无需配置，播放时自动匹配；没对上就在播放器里手动搜索、调偏移。想自建网关见 [apps/apple/Docs/DEVELOPMENT.md](apps/apple/Docs/DEVELOPMENT.md)。
4. **追番 / 找片（可选）**：设置里登录 Bangumi、填入 MoviePilot 地址即可。
5. **文件媒体库（可选）**：没有媒体服务器也能用。登录页选「文件媒体库与媒体来源…」（或设置 → 管理服务器 → 媒体来源），添加本地文件夹、WebDAV 或 SMB 共享即可；首次添加前需要先在设置里配置并验证 TMDB 凭据。

## 遇到问题？

先到「设置 → 维护 → 导出诊断包…」导出诊断文件（含版本、设备与日志），报障时附上；需要更细的记录可在同一页打开「详细日志」。排查思路见 [排障手册](apps/apple/Docs/TROUBLESHOOTING.md)。

## 仓库结构

本项目采用多端单仓库（monorepo）维护，只需克隆一次即可同时获取共享 Core 与各端客户端源码：

| 目录 | 说明 | 开发状态 | 组件文档 |
| --- | --- | --- | --- |
| `apps/apple/` | macOS / iOS / iPadOS 客户端（SwiftUI、Xcode、SwiftPM） | 积极维护 | [Apple README](apps/apple/README.md) |
| `apps/windows/` | Windows 桌面客户端（WinUI 3、.NET 10、C#） | 随统一版本发版 | [Windows README](apps/windows/README.md) |
| `core/` | 跨平台共享核心（Rust、C ABI、Swift / C# 绑定） | 维护中 | [Core README](core/README.md) |
| `docs/` | 仓库级统一开发文档与架构说明 | — | [开发与构建](docs/DEVELOPMENT.md) · [架构与平台边界](docs/ARCHITECTURE.md) |

> `liberika` 播放内核仍是外部依赖，不随仓库源码提交；Apple 与 Windows 各自维护已验证的版本钉点，构建脚本会自动拉取或准备。

## 从源码构建

完整的工具链版本、测试入口、CI 门禁与发版流程见 [统一开发与构建文档](docs/DEVELOPMENT.md)。

### macOS / iOS

需要 Xcode 26+ 与 macOS 26 SDK（Apple Silicon）：

```bash
git clone https://github.com/1824239290/OcPlayer.git
cd OcPlayer
./apps/apple/Scripts/bootstrap.sh   # 可选：生成本地 Secrets.xcconfig 模板（不覆盖已有文件）
./scripts/build-macos.sh debug      # 自动拉取 liberika 内核并构建 macOS Debug；传入 release 构建 Release
```

打包分别使用 `./scripts/package-macos.sh` 和 `./scripts/package-ios.sh`，更多细节见 [apps/apple/README.md](apps/apple/README.md)。

### Windows

Windows 客户端支持统一版本发布，以下内容介绍本地构建与打包流程。

需要 .NET 10 SDK、Visual Studio C++ 工具链（x64）、Rust/MSVC、Python、含 `libclang.dll` 的 LLVM，以及构建内核所需的 CMake 与 Ninja。Windows 克隆需开启长路径支持：

```powershell
git clone -c core.longpaths=true https://github.com/1824239290/OcPlayer.git
cd OcPlayer
.\scripts\prepare-kernel.ps1
.\scripts\build-windows.ps1 -LibClangPath 'C:\path\to\LLVM\bin'
.\scripts\start-windows.ps1
```

打包 Inno Setup 安装程序使用 `.\scripts\package-windows.ps1`，更多细节见 [apps/windows/docs/development.md](apps/windows/docs/development.md) 与 [apps/windows/docs/release-windows.md](apps/windows/docs/release-windows.md)。

### 共享 Rust Core

```bash
cargo test --manifest-path core/Cargo.toml --workspace --locked
```

## 文档

- **统一文档**：[开发与构建](docs/DEVELOPMENT.md) · [架构与平台边界](docs/ARCHITECTURE.md)
- **Apple 客户端**：[更新日志](apps/apple/CHANGELOG.md) · [排障手册](apps/apple/Docs/TROUBLESHOOTING.md) · [日志与诊断](apps/apple/Docs/LOGGING.md) · [开发者文档](apps/apple/Docs/DEVELOPMENT.md)
- **Windows 客户端**：[开发指南](apps/windows/docs/development.md) · [打包与发行](apps/windows/docs/release-windows.md) · [UI 对齐说明](apps/windows/docs/UI-PARITY.md)
- **共享 Core**：[Core README](core/README.md)

## 许可证

本项目源代码以 [GPL-3.0](LICENSE)（GPL-3.0-only）发布。发布产物聚合的第三方许可见应用内「设置 → 关于」或各组件目录；FFmpeg、libass 等 LGPL 组件满足 notices 与可重链要求。

## 致谢

- [liberika](https://github.com/AimesSoft/liberika) —— Rust 播放内核（FFmpeg / libass，原名 Erika）
- [DanmakuKit](https://github.com/qyz777/DanmakuKit)（vendored 为 DanmakuRenderKit）—— Apple 端弹幕渲染
- [弹弹play](https://www.dandanplay.com/) —— 弹幕数据
- [Bangumi](https://bgm.tv/) / [MoviePilot](https://github.com/jxxghp/MoviePilot) —— 追番与找片
- [Jellyfin](https://jellyfin.org/) / [Emby](https://emby.media/) / [jellyfin-sdk-swift](https://github.com/jellyfin/jellyfin-sdk-swift)
- [GRDB.swift](https://github.com/groue/GRDB.swift) / [Get](https://github.com/kean/Get) / [WinUI 3](https://github.com/microsoft/microsoft-ui-xaml) / [Win2D](https://github.com/microsoft/Win2D)
- [AniSkip](https://api.aniskip.com/) / [AniList](https://anilist.co/)

完整清单见应用内「设置 → 关于 → 开源许可证」。
