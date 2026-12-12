# 播放返回后的状态同步

Windows 与 macOS 的播放收尾使用相同规则：最后播放位置写入共享 Core 的
`cache.recordPlaybackProgress`；服务器浏览响应通过 `cache.saveItems` 合并本地进度。
服务端尚未确认时，旧详情、分集、首页和媒体库响应不能覆盖本地最后位置。
确认后允许服务端的新重播位置生效。服务器与账号共同组成进度租户。

返回时先把本地进度应用到当前详情、分集和已保留的媒体库页面，再等待停止上报、
刷新首页和详情。页面更新保留选集、页面实例和列表位置。不同入口的旧详情 JSON
读取时都会合并同一份 Core 进度；请求失败使用缓存也遵守这条规则。

播放上报维持开始、进度、停止的顺序。单次请求超过五秒后允许队列继续，原请求
保留至返回；迟到请求完成后补发最后停止位置，再同步页面。快速重播同一条目时，
旧补报受到会话代次保护，已经发出的补报也纳入新会话最终位置的修复屏障。
上报失败、超时和详情回退缓存会记录到诊断日志。

文件媒体库继续使用 `library.progress.record`，退出后更新文件首页及当前页面。
本地文件和直连播放继续使用独立的 `progress.save`。

从仓库根目录运行回归：

```powershell
dotnet build apps/windows/OcPlayer.sln -c Debug -p:Platform=x64
dotnet build apps/windows/tests/OcPlayer.Integration/OcPlayer.Integration.csproj -c Debug -p:Platform=x64
dotnet apps/windows/tests/OcPlayer.Integration/bin/x64/Debug/net10.0-windows10.0.26100.0/OcPlayer.Integration.dll --playback-progress-only artifacts/playback-progress
```

该专项通过真实 Core、本地 HTTP fixture 和原生解码验证旧响应保护、详情缓存入口、
继续观看、完成确认、重播、账号隔离、迟到上报修复，以及实际暂停和 EOF 保存。
Debug UI 的 `--demo-verify-browser=<输出文件>` 还验证返回后同步首页请求、详情和
保留的媒体库页面，不重置选集或替换媒体库视口。
