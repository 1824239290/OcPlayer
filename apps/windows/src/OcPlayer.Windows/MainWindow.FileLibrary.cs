using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;
using static OcPlayer.Windows.Controls.DemoUi;

namespace OcPlayer.Windows;

public sealed partial class MainWindow
{
    private DateTime _lastFilePoll;
    private bool _filePollBusy;
    private string? _fileSnapshot;
    private DateTime _lastFileRefresh;
    private CancellationTokenSource? _fileOnline;
    private async void PollFileLibrary()
    {
        if (_filePollBusy || _closing || _player is not null || _model.Route is not ("home" or "library")
            || App.Core?.FileLibrary is not { ActiveId: { } id } files || DateTime.UtcNow - _lastFilePoll < TimeSpan.FromSeconds(3)) return;
        _lastFilePoll = DateTime.UtcNow; _filePollBusy = true;
        var generation = _loadGeneration;
        try
        {
            await files.Setup();
            var jobsTask = files.Sdk.JobsAsync(id); var scrapesTask = files.Sdk.ScrapesAsync(id);
            await Task.WhenAll(jobsTask, scrapesTask);
            var jobs = await jobsTask; var scrapes = await scrapesTask;
            // Ignore directory counters, retry timers and diagnostics. Only
            // catalog changes or a task transition require refreshing cards.
            var snapshot = id + System.Text.Json.JsonSerializer.Serialize(new {
                jobs = jobs.OrderBy(x => x.JobId).Select(x => new { x.JobId, x.Generation, x.Status, x.FilesFound }),
                scrapes = scrapes.OrderBy(x => x.RunId).Select(x => new { x.RunId, x.Status, x.Completed, x.Unmatched }) });
            if (files.ActiveId != id || generation != _loadGeneration || _closing || _player is not null || _model.HomeLoading || _model.LibraryLoading) return;
            if (snapshot != _fileSnapshot)
            {
                var running = jobs.Any(x => x.Status is "running" or "queued") || scrapes.Any(x => x.Status is "running" or "queued");
                if (running && _fileSnapshot is not null && DateTime.UtcNow - _lastFileRefresh < TimeSpan.FromSeconds(10)) return;
                _fileSnapshot = snapshot;
                _lastFileRefresh = DateTime.UtcNow;
                if (_model.Route == "home") await LoadFileHome();
                else if (_model.Route == "library") await LoadFileLibrary(false, false);
            }
        }
        catch (Exception ex) { AppDiagnostics.Write("warning", "文件媒体库任务读取失败：" + ex.Message); }
        finally { _filePollBusy = false; }
    }
    private void MediaSources_Click(object sender, RoutedEventArgs e) => Navigate("settings:媒体来源");
    private async void RestoreFileSource()
    {
        if (App.Core?.FileLibrary is not { ActiveId: { } id } files) return;
        try { await files.Setup(); await ActivateFileSource(id); }
        catch (Exception ex) { Navigate("settings:媒体来源"); Notify(ex.Message); }
    }
    private async Task ActivateFileSource(string id)
    {
        var core = App.EnsureCore(); await core.FileLibrary.Setup();
        _switchServer?.Cancel(); _networkDebounce?.Cancel(); _load?.Cancel(); ++_loadGeneration; DismissPlayer(false);
        _fileOnline?.Cancel(); _fileOnline?.Dispose(); _fileOnline = new CancellationTokenSource();
        var onlineToken = _fileOnline.Token;
        await core.FinishReports();
        onlineToken.ThrowIfCancellationRequested(); if (_closing) return;
        core.FileLibrary.Changed -= FileLibraryChanged; core.FileLibrary.Changed += FileLibraryChanged;
        _fileSnapshot = null; Title = "OcPlayer";
        core.FileLibrary.Select(id); core.DisconnectServer(); App.LeaveDemo();
        _model.LibraryId = null; _model.LibraryName = "全部媒体库"; _model.ServerItems = [];
        _model.Query = ""; GlobalSearch.Text = ""; _model.Watched.Clear(); _model.SeasonSelection.Clear();
        _cachedPages.Clear(); ClearDetailPages(); _libraryQueryKey = null;
        if (!_coreEvents.IsEnabled && _player is null) _coreEvents.Start();
        UpdateServerLabel(); Navigate("home"); await LoadFileHome();
        if (_closing || onlineToken.IsCancellationRequested) return;
        try { await core.FileLibrary.ResumeOnlineWork(id, onlineToken); }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (core.FileLibrary.ActiveId == id) Notify("在线刮削暂未恢复，可在分类管理中重试：" + ex.Message); }
    }
    private async Task LoadFileHome()
    {
        if (App.Core?.FileLibrary is not { ActiveId: { } id } files) return;
        var (token, generation) = BeginLoad();
        _model.HomeLoading = true; RefreshHomePage();
        try
        {
            await files.RefreshHome(id, token);
            if (generation != _loadGeneration) return;
            _model.ServerItems = files.Latest; _cachedPages.Clear(); UpdateServerLabel(); _ambient.Update(true);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (generation == _loadGeneration) Notify("文件媒体库加载失败：" + ex.Message); }
        finally { if (generation == _loadGeneration) { _model.HomeLoading = false; RefreshHomePage(); _launchExperience.HomeReady(); } }
    }
    private async Task LoadFileLibrary(bool append, bool debounce)
    {
        if (App.Core?.FileLibrary is not { ActiveId: { } id } files) return;
        if (append && (_model.LibraryLoading || !_model.LibraryHasMore)) return;
        var library = _model.LibraryId; var query = _model.Query; var sort = _model.LibrarySort;
        var key = id + ":" + library + ":" + query + ":" + sort;
        if (append && key != _libraryQueryKey) return;
        var (token, generation) = BeginLoad();
        var retainedCount = !append && key == _libraryQueryKey ? _model.ServerItems?.Count ?? 0 : 0;
        if (!append && key != _libraryQueryKey)
        { _libraryQueryKey = key; _model.ServerItems = []; _model.LibraryNextIndex = 0; _model.LibraryHasMore = false; _model.LibraryTotalCount = null; }
        _model.LibraryCacheNotice = null; _model.LibraryLoading = true; _model.LibraryError = null; RenderLibrary();
        try
        {
            if (debounce) await Task.Delay(350, token);
            var start = append ? _model.LibraryNextIndex : 0;
            var target = append ? start + 60 : Math.Max(60, retainedCount);
            var refreshed = new List<DemoMedia>();
            BrowserPage page;
            do
            {
                page = await files.Browse(id, library, query, sort, start, token, Math.Min(500, target - start));
                refreshed.AddRange(page.Items); start = page.NextIndex;
            } while (page.HasMore && page.Items.Length > 0 && start < target);
            if (generation != _loadGeneration || _model.Route != "library") return;
            _model.ServerItems = (append ? (_model.ServerItems ?? []).Concat(refreshed) : refreshed).DistinctBy(x => x.Id).ToArray();
            _model.LibraryNextIndex = page.NextIndex; _model.LibraryHasMore = page.HasMore; _model.LibraryTotalCount = page.TotalCount;
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (generation == _loadGeneration) _model.LibraryError = ex.Message; }
        finally { if (generation == _loadGeneration) { _model.LibraryLoading = false; RenderLibrary(); } }
    }
    private async Task OpenFileDetail(DemoMedia media, string? seasonId = null)
    {
        var (token, generation) = BeginLoad();
        try
        {
            var detail = await App.Core!.FileLibrary.Detail(media, token, seasonId);
            if (generation != _loadGeneration || _closing) return;
            _model.SelectedMedia = detail; _model.SelectedEpisode = detail.InitialEpisodeNumber;
            ClearDetailPages(); Navigate(seasonId is null ? "detail" : _model.Route);
            if (detail.Kind == "movie" && detail.CollectionId is not null)
            {
                // Navigate cancels the load token used for Detail above; start
                // the background collection lookup under the new detail page.
                (token, generation) = BeginLoad();
                var enriched = await AttachMovieCollection(detail, server: null, token);
                if (generation != _loadGeneration || _closing || _model.SelectedMedia.Id != detail.Id) return;
                if (!ReferenceEquals(enriched, detail)) UpdateDetail(enriched);
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { Notify("无法加载文件详情：" + ex.Message); }
    }
    private async Task MarkFileEpisode(DemoMedia media, DemoEpisode episode, bool watched)
    {
        if (episode.MediaId is null) return;
        var (token, generation) = BeginLoad();
        try
        {
            await App.Core!.FileLibrary.Sdk.MarkPlayedAsync(media.FileSourceId!, episode.MediaId, watched, cancellation: token);
            if (generation != _loadGeneration) return;
            _model.SelectedMedia = media with { Episodes = media.Episodes?.Select(x => x.MediaId == episode.MediaId ? x with { Played = watched, Progress = watched ? 100 : 0 } : x).ToArray() };
            RefreshPlaybackPage(_model.Route);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { Notify("无法更新观看状态：" + ex.Message); RefreshPlaybackPage(_model.Route); }
    }
    private async Task RefreshFilePlaybackPage()
    {
        if (_model.Route == "home") { await LoadFileHome(); return; }
        if (_model.Route == "library") { await LoadFileLibrary(false, false); return; }
        if (_model.Route is not ("detail" or "detail-info")) return;
        var episode = _model.SelectedEpisode;
        await OpenFileDetail(_model.SelectedMedia, _model.SelectedMedia.SelectedSeasonId);
        if (_model.SelectedMedia.Episodes?.Any(x => x.Number == episode) == true) _model.SelectedEpisode = episode;
        RefreshPlaybackPage(_model.Route);
    }
    private async Task PrepareFilePlayback(DemoMedia media, int episode, bool retry = false, double? startOverride = null, PlaybackLaunchOrigin? launchOrigin = null, long? launchTimestamp = null)
    {
        _afterPlayback?.Cancel();
        var startedAt = launchTimestamp ?? Stopwatch.GetTimestamp();
        var wasPlaying = _player is not null;
        var resume = retry ? _player?.PositionSeconds ?? 0 : 0;
        // A fresh native presenter lets us retire the old bridge only after destroy.
        DismissPlayer(false, restoreWindow: false);
        _playPrepare = new CancellationTokenSource(); var token = _playPrepare.Token;
        PresentPlayer(media, launchOrigin: (wasPlaying || retry) ? null : launchOrigin, launchTimestamp: startedAt); var observed = _player; _playingMedia = media; _playingEpisode = episode; _nextEpisode = null;
        PlaybackSource? source = null;
        try
        {
            var files = App.Core!.FileLibrary;
            if (media.Kind is "episode" or "season" || media.Kind == "series" && media.Episodes is null)
            { media = await files.Detail(media, token); episode = media.InitialEpisodeNumber; }
            var itemId = media.Kind == "series" ? media.Episodes?.FirstOrDefault(x => x.Number == episode && x.Available)?.MediaId : media.Id;
            if (itemId is null) throw new InvalidOperationException("当前没有可播放的剧集。");
            var assets = (await files.Sdk.DetailAsync(media.FileSourceId!, itemId, token)).Assets.Where(x => x.Available).ToArray();
            string? assetId = null;
            if (assets.Length > 1)
            {
                var versions = new ComboBox { Header = "视频文件", ItemsSource = assets.Select(x => x.RelativePath + $" · {x.Size / 1048576d:0.#} MB").ToArray(), SelectedIndex = 0, HorizontalAlignment = HorizontalAlignment.Stretch };
                var dialog = new ContentDialog { XamlRoot = Root.XamlRoot, Title = "选择播放版本", Content = versions, PrimaryButtonText = "播放", CloseButtonText = "取消" };
                using var registration = token.Register(() => DispatcherQueue.TryEnqueue(dialog.Hide));
                if (await ShowDialogAsync(dialog) != ContentDialogResult.Primary)
                { if (_player == observed) DismissPlayer(false); return; }
                token.ThrowIfCancellationRequested(); assetId = assets[versions.SelectedIndex].AssetId;
            }
            source = await files.Resolve(media, episode, assetId, token);
            token.ThrowIfCancellationRequested(); if (_player != observed || _closing) return;
            if (startOverride is { } start) source = source with { ResumeSeconds = start };
            else if (retry && resume > 0) source = source with { ResumeSeconds = resume };
            if (media.Episodes?.FirstOrDefault(x => x.Number == episode) is { } selected)
                media = media with { EpisodeLabel = $"S{selected.SeasonNumber}E{episode}", EpisodeNumber = episode, SeasonNumber = selected.SeasonNumber, DurationSeconds = selected.DurationSeconds };
            _playingMedia = media; _playingEpisode = episode; _playingSource = source;
            _launchCurtain.UpdateTitle(media.Title);
            _player!.SetMedia(media, source); source = null; // PlayerView owns the lease through native destruction.
            _nextEpisode = PrefetchFileNext(files, media, episode, token);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (_player == observed && !token.IsCancellationRequested) _player?.ShowPreparationFailure(ex.Message); }
        finally { source?.ResourceLease?.Dispose(); }
    }
    private static async Task<NextEpisodeResult> PrefetchFileNext(FileLibraryService files, DemoMedia media, int episode, CancellationToken token)
    {
        try { return new(await files.NextEpisode(media, episode, token)); }
        catch (OperationCanceledException) { return new(null, true); }
        catch (Exception ex) { AppDiagnostics.Write("warning", "文件库下一集查询失败：" + ex.Message); return new(null, true); }
    }

    private UIElement MediaSourcesPage()
    {
        var page = Stack(20); var body = Stack(16); var status = Muted("正在读取媒体来源…");
        page.Children.Add(Text("媒体来源", 24, true));
        page.Children.Add(Muted("一次浏览一个来源；切换后首页、搜索、详情和观看记录使用选中的来源。"));
        page.Children.Add(body); page.Children.Add(status);
        var lifetime = new CancellationTokenSource(); page.Unloaded += (_, _) => lifetime.Cancel();
        var token = lifetime.Token;
        Button Action(string text, Func<Task> action) => FileAction(text, action, status, token);
        async Task Load()
        {
            try
            {
                var core = App.EnsureCore(); var files = core.FileLibrary; await files.Setup(token); await files.RefreshSources(token);
                token.ThrowIfCancellationRequested(); body.Children.Clear(); status.Text = "";
                foreach (var source in files.Sources)
                {
                    var card = Stack(10); card.Children.Add(Text(source.DisplayName + (source.SourceId == files.ActiveId ? " · 使用中" : ""), 18, true));
                    card.Children.Add(Muted(FileLibraryService.SourceLabel(source.Kind) + (source.Kind == "localFolder" ? " · 可添加多个磁盘的文件夹" : " · " + source.RootPath)));
                    var actions = Row(8);
                    actions.Children.Add(Action("切换", () => ActivateFileSource(source.SourceId)));
                    actions.Children.Add(Action("管理分类与任务", () => { Navigate("settings:文件媒体库:" + source.SourceId); return Task.CompletedTask; }));
                    if (source.Kind != "localFolder") actions.Children.Add(Action("更新连接", async () => { await ShowAddFileLibrary(source, connectionOnly: true); }));
                    actions.Children.Add(Action("删除来源", async () =>
                    {
                        if (!await Confirm("删除媒体来源", $"移除「{source.DisplayName}」的所有分类索引和观看记录？视频文件不会删除。")) return;
                        var wasActive = files.ActiveId == source.SourceId;
                        if (wasActive) { _fileOnline?.Cancel(); DismissPlayer(false); }
                        await core.FinishReports(); await files.DeleteSource(source.SourceId, token);
                        core.ViewingHistory.RemoveFileItems("file-library:" + source.SourceId);
                        if (wasActive) { _model.ServerItems = null; _model.LibraryId = null; _cachedPages.Clear(); ClearDetailPages(); UpdateServerLabel(); }
                        await Load();
                    }));
                    card.Children.Add(actions); body.Children.Add(Panel(card));
                }
                var add = Row(8);
                add.Children.Add(Action(files.LocalSource is null ? "设置本地媒体库…" : "添加本地分类…", async () => { await ShowAddFileLibrary(files.LocalSource); await Load(); }));
                if (files.Capabilities?.RemoteProviders == true) add.Children.Add(Action("添加 WebDAV / SMB…", async () => { await ShowAddFileLibrary(remote: true); await Load(); }));
                body.Children.Add(add);
                body.Children.Add(Button("Jellyfin / Emby / 飞牛影视服务器…", () => Navigate("settings:服务器管理")));
                body.Children.Add(Button("连接新服务器…", ConnectServer));
                body.Children.Add(Button("TMDB 设置…", () => Navigate("settings:TMDB 元数据补全")));
                if (files.ActiveId is not null && files.ActiveSource is null) status.Text = "上次选择的文件来源已不存在，请重新选择。";
            }
            catch (OperationCanceledException) { }
            catch (Exception ex) { status.Text = ex.Message; }
        }
        page.Loaded += async (_, _) => await Load();
        return _pageLayout.Scroll(page, new Thickness(52, 24, 52, 36));
    }
    private static Button FileAction(string text, Func<Task> action, TextBlock status, CancellationToken token)
    {
        var button = new Button { Content = text };
        button.Click += async (_, _) =>
        {
            button.IsEnabled = false; status.Text = "";
            try { token.ThrowIfCancellationRequested(); await action(); }
            catch (OperationCanceledException) { }
            catch (Exception ex) { if (!token.IsCancellationRequested) status.Text = ex.Message; }
            finally { button.IsEnabled = true; }
        };
        return button;
    }
    private UIElement FileLibraryManagementPage(string sourceId)
    {
        var files = App.Core!.FileLibrary; var source = files.Sources.First(x => x.SourceId == sourceId);
        var page = Stack(18); var body = Stack(14); var status = Muted("");
        page.Children.Add(Text(source.DisplayName, 24, true)); page.Children.Add(Muted("分类、扫描与 TMDB 刮削任务"));
        page.Children.Add(body); page.Children.Add(status);
        var lifetime = new CancellationTokenSource(); var token = lifetime.Token; var busy = false; var loaded = false; var actionRunning = false;
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) }; string? signature = null;
        Button Action(string text, Func<Task> action) => FileAction(text, async () =>
        {
            if (actionRunning) return;
            actionRunning = true;
            try { await action(); files.NotifyChanged(); signature = null; await Load(); }
            finally { actionRunning = false; }
        }, status, token);
        async Task Load()
        {
            if (busy || token.IsCancellationRequested) return; busy = true;
            try
            {
                var libraries = await files.Sdk.LibrariesAsync(sourceId, token);
                var jobs = await files.Sdk.JobsAsync(sourceId, token); var scrapes = await files.Sdk.ScrapesAsync(sourceId, token);
                var nextSignature = System.Text.Json.JsonSerializer.Serialize(new { libraries, jobs, scrapes });
                if (nextSignature == signature) return; signature = nextSignature;
                body.Children.Clear();
                body.Children.Add(Action("添加分类…", () => ShowAddFileLibrary(source)));
                foreach (var library in libraries)
                {
                    var card = Stack(10); card.Children.Add(Text(library.Name + " · " + (library.Type == "movies" ? "电影" : "电视剧"), 18, true));
                    var actions = Row(8);
                    actions.Children.Add(Action("打开", async () => { if (files.ActiveId != sourceId) await ActivateFileSource(sourceId); _model.LibraryId = library.LibraryId; _model.LibraryName = library.Name; _model.Query = ""; Navigate("library"); }));
                    actions.Children.Add(Action("添加文件夹…", () => ShowAddFileLibrary(source, library)));
                    actions.Children.Add(Action("重命名", async () =>
                    {
                        var name = new TextBox { Text = library.Name };
                        if (await ShowDialogAsync(new ContentDialog { XamlRoot = Root.XamlRoot, Title = "分类名称", Content = name, PrimaryButtonText = "保存", CloseButtonText = "取消" }) == ContentDialogResult.Primary)
                            await files.Sdk.RenameLibraryAsync(sourceId, library.LibraryId, name.Text.Trim(), token);
                    }));
                    actions.Children.Add(Action("删除分类", async () =>
                    {
                        if (!await Confirm("删除分类", $"移除「{library.Name}」的索引和观看记录？视频文件不会删除。")) return;
                        var ids = (await files.LeafItems(sourceId, library.LibraryId, token)).Select(x => x.ItemId).ToHashSet();
                        await files.Sdk.DeleteLibraryAsync(sourceId, library.LibraryId, token);
                        ids.ExceptWith((await files.LeafItems(sourceId, null, token)).Select(x => x.ItemId));
                        App.Core!.ViewingHistory.RemoveFileItems("file-library:" + sourceId, ids);
                    }));
                    card.Children.Add(actions);
                    var roots = library.Roots ?? [new("", library.RootPath)];
                    foreach (var root in roots)
                    {
                        card.Children.Add(Muted(root.RootPath));
                        if (roots.Length > 1) card.Children.Add(Action("移除此文件夹", async () =>
                        {
                            if (!await Confirm("移除文件夹", "移除此目录的索引和观看记录？视频文件不会删除。")) return;
                            var before = (await files.LeafItems(sourceId, library.LibraryId, token)).Select(x => x.ItemId).ToHashSet();
                            await files.Sdk.RemoveRootAsync(sourceId, library.LibraryId, root.RootId, token);
                            before.ExceptWith((await files.LeafItems(sourceId, null, token)).Select(x => x.ItemId));
                            App.Core!.ViewingHistory.RemoveFileItems("file-library:" + sourceId, before);
                        }));
                    }
                    var job = jobs.FirstOrDefault(x => x.LibraryId == library.LibraryId);
                    card.Children.Add(Muted(job is null ? "尚未扫描" : $"扫描：{FileTaskStatus(job.Status)} · {job.FilesFound} 个文件 · {job.ErrorCount} 个错误"));
                    if (job?.LastError is { Length: > 0 } scanError) card.Children.Add(Muted(scanError));
                    var scans = Row(8);
                    scans.Children.Add(Action("重新扫描", async () => { await files.RestoreAccess(sourceId, token); await files.Sdk.ScanAsync(sourceId, library.LibraryId, token); }));
                    if (job is not null)
                    {
                        if (job.Status is "running" or "queued") scans.Children.Add(Action("暂停扫描", async () => { await files.Sdk.ControlScanAsync(sourceId, job.JobId, OcpFileLibrary.ScanAction.Pause, token); }));
                        if (job.Status is "paused" or "interrupted" or "waitingPermission" or "waitingCredentials" or "waitingNetwork") scans.Children.Add(Action("继续扫描", async () => { await files.RestoreAccess(sourceId, token); await files.Sdk.ControlScanAsync(sourceId, job.JobId, OcpFileLibrary.ScanAction.Resume, token); }));
                        if (job.Status is not ("completed" or "cancelled" or "failed")) scans.Children.Add(Action("取消扫描", async () => { await files.Sdk.ControlScanAsync(sourceId, job.JobId, OcpFileLibrary.ScanAction.Cancel, token); }));
                    }
                    card.Children.Add(scans);
                    var run = scrapes.FirstOrDefault(x => x.LibraryId == library.LibraryId);
                    card.Children.Add(Muted(run is null ? "尚未刮削" : $"TMDB：{FileTaskStatus(run.Status)} · {run.Completed}/{run.Total} · 未匹配 {run.Unmatched} · 失败 {run.Failed}"));
                    if (run?.LastError is { Length: > 0 } scrapeError) card.Children.Add(Muted(scrapeError));
                    var online = Row(8);
                    online.Children.Add(Action("刷新元数据", async () => { await files.EnsureOnline(token); await files.Sdk.ScrapeAsync(sourceId, library.LibraryId, true, token); }));
                    if (run is not null)
                        foreach (var (label, command) in new[] { ("暂停刮削", OcpFileLibrary.ScrapeAction.Pause), ("继续刮削", OcpFileLibrary.ScrapeAction.Resume), ("重试失败项", OcpFileLibrary.ScrapeAction.Retry), ("取消刮削", OcpFileLibrary.ScrapeAction.Cancel) })
                        {
                            if (command == OcpFileLibrary.ScrapeAction.Pause && run.Status is not ("running" or "queued")
                                || command == OcpFileLibrary.ScrapeAction.Resume && run.Status is not ("paused" or "interrupted" or "waitingCredentials" or "waitingNetwork")
                                || command == OcpFileLibrary.ScrapeAction.Retry && run.Failed == 0
                                || command == OcpFileLibrary.ScrapeAction.Cancel && run.Status is "completed" or "cancelled") continue;
                            online.Children.Add(Action(label, async () => { if (command is OcpFileLibrary.ScrapeAction.Resume or OcpFileLibrary.ScrapeAction.Retry) await files.EnsureOnline(token); await files.Sdk.ControlScrapeAsync(sourceId, run.RunId, command, token); }));
                        }
                    card.Children.Add(online); body.Children.Add(Panel(card));
                }
                body.Children.Add(Action("查看未匹配作品…", async () =>
                {
                    var items = await files.All(new(sourceId), token);
                    var list = Stack(8); DemoMedia? selected = null;
                    var dialog = new ContentDialog { XamlRoot = Root.XamlRoot, Title = "未匹配作品", CloseButtonText = "关闭", Content = new ScrollViewer { Content = list, MaxHeight = 480 } };
                    foreach (var item in items.Where(x => x.Kind is "movie" or "series" && x.MatchStatus != "matched"))
                        list.Children.Add(Button(item.Title, () => { selected = files.Project(item); dialog.Hide(); }));
                    if (list.Children.Count == 0) list.Children.Add(Muted("没有待匹配的作品。"));
                    await ShowDialogAsync(dialog);
                    if (selected is not null) MatchFileMedia(selected);
                }));
            }
            catch (OperationCanceledException) { }
            catch (Exception ex) { status.Text = ex.Message; }
            finally { busy = false; }
        }
        timer.Tick += async (_, _) => { if (!actionRunning) await Load(); };
        page.Loaded += async (_, _) => { if (loaded) return; loaded = true; await Load(); timer.Start(); };
        page.Unloaded += (_, _) => { timer.Stop(); lifetime.Cancel(); };
        return _pageLayout.Scroll(page, new Thickness(52, 24, 52, 36));
    }
    private static string FileTaskStatus(string value) => value switch
    {
        "queued" => "等待中", "running" => "进行中", "paused" => "已暂停", "interrupted" => "等待恢复", "waitingPermission" => "目录不可访问",
        "waitingCredentials" => "等待凭据", "waitingNetwork" => "等待网络", "completed" => "已完成", "needsMatch" => "需要手动匹配",
        "partialFailure" => "部分失败", "cancelled" => "已取消", "failed" => "失败", _ => value
    };
    private async void MatchFileMedia(DemoMedia media)
    {
        if (media.FileSourceId is null || App.Core is null) return;
        var files = App.Core.FileLibrary; var lifetime = new CancellationTokenSource(); var token = lifetime.Token;
        var query = new TextBox { Header = "电影或剧集名称", Text = media.Title }; var status = Muted(""); var results = Stack(8); var body = Stack(14);
        var dialog = new ContentDialog { XamlRoot = Root.XamlRoot, Title = "匹配 TMDB", CloseButtonText = "关闭" };
        body.Children.Add(query);
        body.Children.Add(FileAction("搜索", async () =>
        {
            await files.EnsureOnline(token); var found = await files.Sdk.CandidatesAsync(media.FileSourceId, media.Id, query.Text.Trim(), token);
            results.Children.Clear();
            foreach (var candidate in found.Candidates)
                results.Children.Add(FileAction($"{candidate.Title ?? candidate.OriginalTitle} ({candidate.Year}) · {candidate.Id}", async () =>
                {
                    await files.Sdk.BindAsync(media.FileSourceId, media.Id, found.InputVersion, candidate.Id, token);
                    files.NotifyChanged();
                    try { await files.Sdk.ScrapeAsync(media.FileSourceId, media.FileLibraryId!, cancellation: token); dialog.Hide(); }
                    catch (Exception ex) when (ex is not OperationCanceledException) { status.Text = "匹配已保存，元数据刷新暂未启动，可在分类管理中重试：" + ex.Message; }
                }, status, token));
            if (found.Candidates.Length == 0) status.Text = "没有找到匹配结果，请修改名称重试。";
        }, status, token));
        body.Children.Add(results);
        body.Children.Add(FileAction("解除当前匹配", async () => { await files.Sdk.UnbindAsync(media.FileSourceId, media.Id, token); files.NotifyChanged(); dialog.Hide(); }, status, token));
        body.Children.Add(status); dialog.Content = new ScrollViewer { Content = body, MaxHeight = 480 };
        try { await ShowDialogAsync(dialog); }
        finally { lifetime.Cancel(); }
        if (_model.Route is "detail" or "detail-info") await OpenFileDetail(media);
    }
}
