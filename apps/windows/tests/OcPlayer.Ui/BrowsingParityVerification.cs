#if DEBUG
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Features;
using OcPlayer.Windows.Services;

namespace OcPlayer.Windows;

public sealed partial class MainWindow
{
    private void AttachBrowsingVerification()
    {
        var output = Environment.GetCommandLineArgs().FirstOrDefault(x => x.StartsWith("--demo-verify-browser="))?.Split('=', 2)[1];
        if (output is null) return;
        WindowRoot.Loaded += async (_, _) =>
        {
            var assertions = new List<string>();
            void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); assertions.Add(message); }
            static IEnumerable<DependencyObject> Walk(DependencyObject root)
            { yield return root; for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++) foreach (var item in Walk(VisualTreeHelper.GetChild(root, i))) yield return item; }
            string[] Texts() => Walk(PageHost).OfType<TextBlock>().Select(x => x.Text).ToArray();
            async Task Settle() { for (var i = 0; i < 50 && _transitions.IsTransitioning; i++) await Task.Delay(50); PageHost.UpdateLayout(); Check(!_transitions.IsTransitioning, "route transition finishes before inspecting controls"); }
            async Task Refresh(string route) { Navigate(route); await Task.Delay(120); await Settle(); }
            void Invoke(Button button) => ((IInvokeProvider)new ButtonAutomationPeer(button).GetPattern(PatternInterface.Invoke)).Invoke();
            static bool IsTransparentBrush(Brush? brush) => brush is SolidColorBrush solid && solid.Color.A == 0;
            bool HasTransparentCardHover(Button button)
            {
                var presenter = Walk(button).OfType<ContentPresenter>().FirstOrDefault();
                if (presenter is null) return false;
                var hover = VisualStateManager.GoToState(button, "PointerOver", false) && IsTransparentBrush(presenter.Background);
                var pressed = VisualStateManager.GoToState(button, "Pressed", false) && IsTransparentBrush(presenter.Background);
                VisualStateManager.GoToState(button, "Normal", false);
                return hover && pressed;
            }
            bool HasTransparentGridHover(GridViewItem item)
            {
                var presenter = Walk(item).OfType<Microsoft.UI.Xaml.Controls.Primitives.ListViewItemPresenter>().FirstOrDefault();
                return presenter is not null
                    && IsTransparentBrush(presenter.PointerOverBackground)
                    && IsTransparentBrush(presenter.PressedBackground)
                    && IsTransparentBrush(presenter.PointerOverBorderBrush);
            }
            try
            {
                _transitions.SetAnimationsEnabled(false);
                _model.HiddenSections.UnionWith(_model.HomeSections); await Refresh("home");
                Check(Texts().Contains("首页栏目都已关闭") && Walk(PageHost).OfType<Button>().Any(x => Equals(x.Content, "去设置")), "all-disabled home explains state and exposes settings action");
                _model.HiddenSections.Clear(); _model.HomeLoading = true; await Refresh("home");
                Check(Walk(PageHost).OfType<ProgressBar>().Any(x => x.IsIndeterminate), "home refresh exposes a busy indicator"); _model.HomeLoading = false;
                var homeBeforeRefresh = _transitions.Content;
                var homeImages = Walk(PageHost).OfType<Image>().ToArray();
                var homeLibraryCard = Walk(PageHost).OfType<Controls.LibraryCard>().First();
                var homeStillCard = Walk(PageHost).OfType<Button>().First(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(x).EndsWith("，查看详情"));
                Check(HasTransparentCardHover(homeLibraryCard) && HasTransparentCardHover(homeStillCard),
                    "home library and still cards keep hover and pressed backgrounds transparent");
                RefreshHomePage(); await Task.Delay(80);
                Check(ReferenceEquals(homeBeforeRefresh, _transitions.Content)
                    && homeImages.SequenceEqual(Walk(PageHost).OfType<Image>()), "home busy-state refresh preserves the page and its image controls");
                await Refresh("settings"); await Refresh("home");
                Check(ReferenceEquals(homeBeforeRefresh, _transitions.Content), "returning home reuses the existing viewport and cards");
                var catalog = Enumerable.Range(0, 180).Select(i => new DemoMedia("perf-" + i, "Movie " + i, "", "2026", "", "", "")).ToArray();
                var grid = new Controls.MediaLibraryGrid(catalog, _ => { });
                _transitions.Show(grid, PageTransitionKind.None); await Task.Delay(100); PageHost.UpdateLayout();
                var gridScroll = Walk(grid).OfType<ScrollViewer>().First();
                gridScroll.ChangeView(null, 500, null, true); await Task.Delay(100);
                var offset = gridScroll.VerticalOffset;
                var visible = Walk(grid).OfType<GridViewItem>().First(x => x.ActualHeight > 0);
                Check(HasTransparentGridHover(visible), "media library grid cards keep hover and pressed backgrounds and border transparent");
                grid.SyncItems(catalog.Select(x => x with { }).ToArray()); PageHost.UpdateLayout();
                Check(grid.Items.Count == 180 && Math.Abs(gridScroll.VerticalOffset - offset) < 1
                    && Walk(grid).Contains(visible), "equivalent library refresh preserves realized containers and the scroll offset");
                var changed = catalog.Where(x => x.Id != "perf-0").Append(catalog[0] with { Title = "Updated" }).ToArray();
                grid.SyncItems(changed); PageHost.UpdateLayout();
                Check(grid.Items.Count == 180 && ((DemoMedia)grid.Items[179]).Title == "Updated", "library reconciliation handles moved and changed entries without dropping pages");
                await Refresh("home");
                var media = DemoCatalog.All[4] with { Id = "parity-long", Description = new string('长', 2000), CommunityRating = 8.8, OfficialRating = "TV-14", SeasonNumber = 1,
                    SelectedSeasonId = "s1", Seasons = [new("s1", "第1季", 1)], EpisodeNumber = 65, EpisodeLabel = "S1E65",
                    Episodes = Enumerable.Range(1, 70).Select(n => new DemoEpisode(n, "标题" + n, "", MediaId: "e" + n, Overview: "简介" + n)).ToArray() };
                _model.SelectedMedia = media; _model.SelectedEpisode = 65; await Refresh("detail");
                var ranges = Walk(PageHost).OfType<ComboBox>().Single(x => Equals(x.Header, "分集范围"));
                Check(ranges.Items.Count == 3 && ranges.SelectedIndex == 2, "seventy episodes divide into thirty-entry ranges and reveal selected episode");
                Check(Texts().Contains("TV-14") && Texts().Any(x => x.Contains("8.8")), "real rating and official rating are visible in detail header");
                var expand = Walk(PageHost).OfType<Button>().Single(x => Equals(x.Content, "展开全文")); Invoke(expand); await Task.Delay(300);
                var synopsisDialog = VisualTreeHelper.GetOpenPopupsForXamlRoot(WindowRoot.XamlRoot).SelectMany(x => Walk(x.Child)).OfType<ContentDialog>().Single();
                Check(synopsisDialog.Content is ScrollViewer { Content: TextBlock { MaxLines: 0, IsTextSelectionEnabled: true } fullSynopsis }
                    && fullSynopsis.Text == media.Description, "expand synopsis opens a dialog with complete selectable text");
                Check(Equals(expand.Content, "展开全文") && Walk(PageHost).OfType<TextBlock>().Any(x => x.Text == media.Description && x.MaxLines is 2 or 3), "opening synopsis keeps the detail preview at two or three lines");
                var synopsisScroll = (ScrollViewer)synopsisDialog.Content;
                Check(synopsisScroll.ScrollableHeight > 0, "long synopsis scrolls within the dialog");
                synopsisScroll.ChangeView(null, synopsisScroll.ScrollableHeight, null, true); await Task.Delay(60);
                Check(_model.Route == "detail", "scrolling the synopsis dialog keeps the current detail page");
                Invoke(Walk(synopsisDialog).OfType<Button>().Single(x => Equals(x.Content, "关闭"))); await Task.Delay(300);
                Check(expand.IsEnabled && _model.Route == "detail", "closing the synopsis dialog restores the detail page");
                var reverse = Walk(PageHost).OfType<Button>().Single(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(x) == "分集排序：正序"); Invoke(reverse); await Task.Delay(150); await Settle();
                Check(_model.EpisodesDescending, "episode direction action changes saved ordering");
                Check(Walk(PageHost).OfType<Button>().Any(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(x) == "分集排序：倒序"), "episode direction toggle renders descending control");
                await Refresh("detail-info");
                Check(Texts().Contains("简介65"), "second detail page uses selected episode overview");
                var mediaInfoCard = Walk(PageHost).OfType<Border>().Single(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetAutomationId(x) == "MediaInfoCard");
                PageHost.UpdateLayout();
                var mediaInfoTexts = Walk(mediaInfoCard).OfType<TextBlock>().Select(x => x.Text).ToArray();
                Check(Texts().Contains("媒体信息") && new[] { "视频", "音频", "文件" }.All(mediaInfoTexts.Contains) && !mediaInfoTexts.Contains("字幕"),
                    "detail media information shows only the groups supplied by the source");
                Check(new[] { "分辨率", "1920×1080 · 16:9", "编码", "H264 · High", "码率", "1.7 Mbps", "帧率", "23.976 fps", "动态范围", "SDR", "位深", "8 bit",
                        "音轨", "日语 · AAC · stereo (2ch) · 48 kHz", "容器", "MP4", "大小", "364.8 MB", "时长", "23 分钟" }.All(mediaInfoTexts.Contains),
                    "detail media information uses the macOS label/value formatting");
                var infoRows = Walk(mediaInfoCard).OfType<Grid>()
                    .Where(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetAutomationId(x) == "MediaInfoRow").ToArray();
                Check(infoRows.Length == 10, "detail media information renders one compact row per value");
                var rowLabels = infoRows.Select(row => Walk(row).OfType<TextBlock>().First()).ToArray();
                static double RowPosition(UIElement element, UIElement relativeTo, bool vertical)
                {
                    var point = element.TransformToVisual(relativeTo).TransformPoint(new global::Windows.Foundation.Point());
                    return Math.Round(vertical ? point.Y : point.X);
                }
                var infoColumns = rowLabels.Select(label => RowPosition(label, mediaInfoCard, false)).Distinct().Count();
                var infoLines = rowLabels.Select(label => RowPosition(label, mediaInfoCard, true)).Distinct().Count();
                var infoWideEnough = mediaInfoCard.ActualWidth >= 2 * 280 + 8 + 12 * 2 + 2;
                Check(infoColumns >= (infoWideEnough ? 2 : 1) && (!infoWideEnough || infoLines < infoRows.Length), $"detail media information flows into {infoColumns} columns across {infoLines} lines");
                var infoMaxHeight = infoWideEnough ? 360 : 420;
                Check(mediaInfoCard.ActualHeight is > 0 && mediaInfoCard.ActualHeight < infoMaxHeight, $"detail media information card stays compact ({mediaInfoCard.ActualHeight:0} DIP)");
                Check(MediaInfoLabel.Bitrate(24_500_000) == "24.5 Mbps" && MediaInfoLabel.Bitrate(1_000_000) == "1.0 Mbps"
                    && MediaInfoLabel.Bitrate(800_000) == "800 kbps" && MediaInfoLabel.Bitrate(0) is null && MediaInfoLabel.Bitrate(-1) is null
                    && MediaInfoLabel.Size(12_345_678_900) == "12.35 GB" && MediaInfoLabel.Size(1_073_741_824) == "1.07 GB" && MediaInfoLabel.Size(0) is null
                    && MediaInfoLabel.FrameRate(23.976) == "23.976 fps" && MediaInfoLabel.FrameRate(25) == "25 fps" && MediaInfoLabel.FrameRate(29.97) == "29.970 fps" && MediaInfoLabel.FrameRate(0) is null
                    && MediaInfoLabel.Resolution(3840, 2160) == "3840×2160 · 16:9" && MediaInfoLabel.Resolution(854, 480) == "854×480 · 1.78:1" && MediaInfoLabel.Resolution(0, 1080) is null,
                    "media info label matches macOS bitrate, size, frame-rate and resolution formatting");
                Check(MediaInfoLabel.Channels(8, "7.1") == "7.1 (8ch)" && MediaInfoLabel.Channels(null, "stereo") == "stereo"
                    && MediaInfoLabel.Channels(2, null) == "2ch" && MediaInfoLabel.Channels(2, "  ") == "2ch" && MediaInfoLabel.Channels(null, null) is null
                    && MediaInfoLabel.SampleRate(48_000) == "48 kHz" && MediaInfoLabel.SampleRate(44_100) == "44.1 kHz" && MediaInfoLabel.SampleRate(0) is null
                    && MediaInfoLabel.DynamicRange("DOVIWithEL") == "杜比视界" && MediaInfoLabel.DynamicRange("HDR10Plus") == "HDR10+"
                    && MediaInfoLabel.DynamicRange("Unknown") is null && MediaInfoLabel.DynamicRange("  ") is null
                    && MediaInfoLabel.ColorPrimaries("bt2020nc") == "BT.2020" && MediaInfoLabel.ColorTransfer("smpte2084") == "PQ"
                    && MediaInfoLabel.ColorPrimaries("future-space") == "future-space",
                    "media info label matches macOS channels, sample-rate, HDR and colour formatting");
                Check(MediaInfoLabel.Codec("hevc") == "HEVC" && MediaInfoLabel.Container("mkv") == "MKV"
                    && MediaInfoLabel.Codec("  ") is null && MediaInfoLabel.Language("  ") is null && MediaInfoLabel.Language("zzz") == "zzz"
                    && MediaInfoLabel.Duration(1_450) == "24 分钟" && MediaInfoLabel.Duration(5_400) == "1 小时 30 分" && MediaInfoLabel.Duration(0) is null,
                    "media info label handles blank/unknown input and duration formatting");
                var recommendationCard = Walk(PageHost).OfType<Button>().First(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(x).EndsWith("，查看详情"));
                Check(HasTransparentCardHover(recommendationCard), "detail recommendation media cards keep hover and pressed backgrounds transparent");
                var restored = new ViewModels.DemoViewModel(); Check(restored.EpisodesDescending, "new view-model restores episode order");
                _model.ThemeMode = "light"; SetTheme(false); await Task.Delay(150); Check(Root.RequestedTheme == ElementTheme.Light, "manual light theme is applied");
                await Refresh("home");
                var whiteHomeTexts = Walk(PageHost).OfType<TextBlock>()
                    .Where(x => x.Foreground is SolidColorBrush b && b.Color.R + b.Color.G + b.Color.B > 500 && x.ActualWidth > 0 && x.Text.Length > 0)
                    .Select(x => x.Text).ToArray();
                Check(whiteHomeTexts.Length == 0, "light theme home contains no white foreground text: " + string.Join(", ", whiteHomeTexts));
                await Refresh("library");
                var lightLibraryCard = Walk(PageHost).OfType<GridViewItem>().First(x => x.ActualHeight > 0);
                Check(HasTransparentGridHover(lightLibraryCard), "light theme media library cards keep hover and pressed backgrounds and border transparent");
                await Refresh("detail");
                var whiteDetailTexts = Walk(PageHost).OfType<TextBlock>()
                    .Where(x => x.Foreground is SolidColorBrush b && b.Color.R + b.Color.G + b.Color.B > 500 && x.ActualWidth > 0 && x.Text.Length > 0)
                    .Select(x => x.Text).ToArray();
                Check(whiteDetailTexts.Length == 0, "light theme detail contains no white foreground text: " + string.Join(", ", whiteDetailTexts));
                await Refresh("detail-info");
                var lightInfoCard = Walk(PageHost).OfType<Border>().Single(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetAutomationId(x) == "MediaInfoCard");
                var whiteInfoTexts = Walk(lightInfoCard).OfType<TextBlock>()
                    .Where(x => x.Foreground is SolidColorBrush b && b.Color.R + b.Color.G + b.Color.B > 500 && x.ActualWidth > 0 && x.Text.Length > 0)
                    .Select(x => x.Text).ToArray();
                Check(whiteInfoTexts.Length == 0 && Walk(lightInfoCard).OfType<TextBlock>().Any(x => x.Text == "1920×1080 · 16:9"),
                    "light theme detail media information card stays readable: " + string.Join(", ", whiteInfoTexts));
                _model.ThemeMode = "dark"; SetTheme(false); await Task.Delay(100);
                var movie = DemoCatalog.All.First(x => x.Kind == "movie") with { Played = true, Progress = 100 };
                _model.SelectedMedia = movie; await Refresh("detail");
                var moviePlay = Walk(PageHost).OfType<Controls.PlaybackProgressButton>().Single();
                var movieCard = Walk(PageHost).OfType<ListView>()
                    .Single(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(x) == "正片")
                    .Items.OfType<ListViewItem>().Single();
                var movieCaption = Walk(PageHost).OfType<TextBlock>().Single(x => x.Text == "正片 · " + movie.Title);
                var playPos = moviePlay.TransformToVisual(PageHost).TransformPoint(new global::Windows.Foundation.Point());
                var cardPos = movieCard.TransformToVisual(PageHost).TransformPoint(new global::Windows.Foundation.Point());
                var captionPos = movieCaption.TransformToVisual(PageHost).TransformPoint(new global::Windows.Foundation.Point());
                Check(movieCard.IsSelected && Texts().Contains("选集"), "movie detail renders a selected feature-film episode picker");
                Check(Math.Abs(cardPos.X - captionPos.X) <= 8 && Math.Abs(cardPos.X - playPos.X) <= 24 && cardPos.Y < captionPos.Y,
                    $"movie episode card aligns on the left directly above its caption (play={playPos.X:0.0}, card={cardPos.X:0.0},{cardPos.Y:0.0}, caption={captionPos.X:0.0},{captionPos.Y:0.0})");
                var collectionBase = movie with
                {
                    Id = "parity-collection-movie", Title = "Parity Collection One", TmdbId = 9001,
                    CollectionId = 9000, CollectionTitle = "Parity Series",
                    Stills = ["https://example.invalid/still-a.jpg", "https://example.invalid/still-b.jpg"]
                };
                var collectionMovie = collectionBase with
                {
                    MovieCollection =
                    [
                        new DemoMovieCollectionEntry(9001, "Parity Collection One", "Overview one", 2020, "", collectionBase),
                        new DemoMovieCollectionEntry(9002, "Parity Collection Two", "Overview two", 2021, "", null)
                    ]
                };
                _model.SelectedMedia = collectionMovie; await Refresh("detail");
                Check(Texts().Contains("Parity Series") && Texts().Contains("共 2 部"),
                    "movie detail replaces the single feature card with the TMDB collection rail title and count");
                Check(Walk(PageHost).OfType<Button>().Any(x => !x.IsEnabled
                    && Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(x).Contains("未入库", StringComparison.Ordinal)),
                    "movie collection keeps an unowned member as a disabled unowned placeholder card");
                await Refresh("detail-info");
                Check(Texts().Contains("剧照")
                    && Walk(PageHost).OfType<Border>().Count(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(x) == "剧照") == 2,
                    "movie detail second page renders every landscape still in the stills rail");
                Check(Walk(PageHost).OfType<Button>().Any(x => !x.IsEnabled
                    && Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(x).Contains("未入库", StringComparison.Ordinal)),
                    "movie detail second page also renders the collection rail with its placeholder");
                _model.SelectedMedia = movie; await Refresh("detail");
                _model.ThemeMode = "system"; SetTheme(false); await Task.Delay(100); Check(Root.RequestedTheme == ElementTheme.Default, "follow-system theme returns to platform default");
                var settings = new StackPanel(); new RuntimeSettingsPages(_model, Navigate, SetTheme).Build("播放", settings);
                Check(settings.Children.Count > 4, "real playback settings page builds all sections without an account");
                Check(WindowRoot.KeyboardAccelerators.Count(x => x.Key == global::Windows.System.VirtualKey.O) == 2, "file and link shortcuts stay registered above the player overlay");
                await VerifySilentDetailCache(Check, Path.GetDirectoryName(Path.GetFullPath(output))!);
                Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(output))!);
                File.WriteAllText(output, JsonSerializer.Serialize(new { passed = true, assertions }, new JsonSerializerOptions { WriteIndented = true }));
            }
            catch (Exception ex) { Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(output))!); File.WriteAllText(output, JsonSerializer.Serialize(new { passed = false, error = ex.ToString(), assertions })); }
            finally { Close(); }
        };
    }
    private async Task VerifySilentDetailCache(Action<bool, string> check, string outputDirectory)
    {
        static IEnumerable<DependencyObject> Walk(DependencyObject root)
        { yield return root; for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++) foreach (var child in Walk(VisualTreeHelper.GetChild(root, i))) yield return child; }
        async Task WaitFor(Func<bool> condition)
        {
            for (var i = 0; i < 100 && !condition(); i++) await Task.Delay(50);
            if (!condition()) throw new InvalidOperationException($"Detail refresh timed out (route={_model.Route}, title={_model.SelectedMedia.Title}, generation={_loadGeneration}, cancelled={_load?.IsCancellationRequested}).");
            check(condition(), "detail refresh reaches the expected completion state");
        }
        void CheckQuiet(string stage)
        {
            PageHost.UpdateLayout();
            check(_model.SelectedMedia.DetailWarning is null && !Notice.IsOpen, stage + " keeps refresh warnings out of the foreground");
            check(!Walk(PageHost).OfType<Button>().Any(x => Equals(x.Content, "重试"))
                && !Walk(PageHost).OfType<TextBlock>().Any(x => x.Text.Contains("缓存详情") || x.Text.Contains("更新失败")),
                stage + " renders no cache-update text or retry action");
        }
        ListView EpisodeNumbers()
        {
            PageHost.UpdateLayout();
            return Walk(_transitions.Content!).OfType<ListView>()
                .Single(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(x) == "集号");
        }
        ScrollViewer DetailInfoScroll() => Walk(_transitions.Content!).OfType<ScrollViewer>()
            .Single(x => x.VerticalScrollMode != ScrollMode.Disabled && x.Content is DependencyObject body
                && Walk(body).OfType<TextBlock>().Any(text => text.Text == "媒体信息"));
        async Task Capture(string name)
        {
            await WaitFor(() => !_transitions.IsTransitioning);
            Directory.CreateDirectory(outputDirectory); await Task.Delay(150); PageHost.UpdateLayout();
            var bitmap = new Microsoft.UI.Xaml.Media.Imaging.RenderTargetBitmap();
            await bitmap.RenderAsync(WindowRoot); var pixels = await bitmap.GetPixelsAsync();
            using var file = File.Create(Path.Combine(outputDirectory, name + ".png")); using var stream = file.AsRandomAccessStream();
            var encoder = await global::Windows.Graphics.Imaging.BitmapEncoder.CreateAsync(global::Windows.Graphics.Imaging.BitmapEncoder.PngEncoderId, stream);
            encoder.SetPixelData(global::Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8, global::Windows.Graphics.Imaging.BitmapAlphaMode.Premultiplied,
                (uint)bitmap.PixelWidth, (uint)bitmap.PixelHeight, 96, 96, pixels.ToArray());
            await encoder.FlushAsync();
        }
        using var fixture = new DetailCacheFixture();
        var resource = "OcPlayer.UiDetailCache." + Guid.NewGuid().ToString("N");
        var core = App.EnsureCore(resource);
        var profile = new ServerProfile("ui-detail-cache", "jellyfin", fixture.Url, "user", "fixture-only");
        var server = new MediaServer(core.Client, profile);
        var input = new DemoMedia("series", "Series", "", "", "", "", "", Kind: "series");
        var seed = await server.Detail(input, default);
        new BrowserCache(profile).Save("detail:series:", seed with { DetailWarning = "old optional metadata warning" });
        App.LeaveDemo(); core.SetServer(server); _model.EpisodesDescending = false; Notice.IsOpen = false;
        _transitions.SetAnimationsEnabled(false);
        try
        {
            fixture.PauseDetails(); fixture.DetailName = "Refreshed series";
            OpenDetail(input); await fixture.DetailStarted.WaitAsync(TimeSpan.FromSeconds(5));
            await WaitFor(() => !_transitions.IsTransitioning); PageHost.UpdateLayout();
            check(_model.Route == "detail" && _model.SelectedMedia.Title == seed.Title,
                "cached detail is visible while the real server response remains pending");
            check(_transitions.Content is { Opacity: 1, IsHitTestVisible: true }
                && Walk(_transitions.Content!).OfType<TextBlock>().Any(x => x.Text == seed.Title),
                "cached foreground finishes appearing and accepting input before the refresh completes");
            CheckQuiet("pending background refresh");
            check(Walk(PageHost).OfType<Controls.PlaybackProgressButton>().Single().IsEnabled,
                "cached episodes remain playable during a background refresh");
            check(!Walk(_transitions.Content!).OfType<ProgressBar>().Any(x => x.IsIndeterminate),
                "background detail refresh adds no busy indicator to cached content");
            EpisodeNumbers().SelectedIndex = 0;
            check(_model.SelectedEpisode == 1, "episode selection remains interactive during a background refresh");
            check(!Walk(_transitions.Content!).OfType<ScrollViewer>().Any(x => x.Content is DependencyObject body && Walk(body).OfType<Controls.PlaybackProgressButton>().Any()),
                "detail hero page stays non-scrolling during a background refresh");
            await Capture("detail-cache-pending");
            Navigate("detail-info");
            await WaitFor(() => !_transitions.IsTransitioning); PageHost.UpdateLayout();
            var scroll = DetailInfoScroll();
            var bodyPage = (FrameworkElement)_transitions.Content!;
            var bodyUnloads = 0;
            bodyPage.Unloaded += (_, _) => bodyUnloads++;
            var bodyImages = Walk(bodyPage).OfType<Image>().ToArray();
            check(bodyImages.Length > 0, "detail refresh fixture includes actual episode and recommendation image controls");
            await WaitFor(() => bodyImages.All(x => x.Source is not null));
            var bodySources = bodyImages.Select(x => x.Source).ToArray();
            await WaitFor(() => Walk(bodyPage).OfType<TextBlock>().Any(x => x.Text == "共 2 个版本"));
            var infoTexts = Walk(bodyPage).OfType<TextBlock>().Select(x => x.Text).ToArray();
            check(infoTexts.Contains("媒体信息") && new[] { "视频", "音频", "字幕", "文件" }.All(infoTexts.Contains),
                "real media info renders the macOS group order from the core projection");
            check(new[] { "1920×1080 · 16:9", "HEVC · Main 10", "24.5 Mbps", "23.976 fps", "HDR10", "BT.2020 · PQ", "10 bit", "MKV", "12.35 GB", "1 小时 30 分", "Show.S01E01.1080p.mkv" }.All(infoTexts.Contains),
                "real media info formats video and file values like macOS MediaInfoLabel");
            var japanese = MediaInfoLabel.Language("jpn"); var english = MediaInfoLabel.Language("eng"); var chinese = MediaInfoLabel.Language("zho");
            check(japanese is not null && english is not null && chinese is not null
                && infoTexts.Contains("日语") && infoTexts.Contains("音轨 2") && infoTexts.Contains("简中")
                && infoTexts.Contains($"{japanese} · AAC · stereo (2ch) · 48 kHz · 192 kbps · 默认")
                && infoTexts.Contains($"{english} · AAC · 5.1 (6ch) · 48 kHz · 384 kbps")
                && infoTexts.Contains($"{chinese} · ASS · 外挂 · 默认"),
                "real media info lists every audio/subtitle track with channels, rate and flags");
            var mediaInfoCardElement = Walk(bodyPage).OfType<Border>().First(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetAutomationId(x) == "MediaInfoCard");
            var mediaInfoTop = mediaInfoCardElement.TransformToVisual((UIElement)scroll.Content).TransformPoint(new global::Windows.Foundation.Point()).Y;
            scroll.ChangeView(null, Math.Max(0, mediaInfoTop - 48), null, true); await Task.Delay(80);
            await Capture("detail-info-media");
            scroll.ChangeView(null, 0, null, true); await Task.Delay(80);
            check(scroll.ScrollableHeight > 50, "cached detail information provides a real scrollable viewport for refresh verification");
            scroll.ChangeView(null, 50, null, true); await Task.Delay(60);
            var offset = scroll.VerticalOffset;
            check(offset > 0, "cached detail information remains scrollable while a server refresh is pending");
            fixture.ReleaseDetails();
            await WaitFor(() => _model.SelectedMedia.Title == "Refreshed series");
            check(_model.Route == "detail-info", "successful background refresh keeps the user on detail information");
            check(_model.SelectedEpisode == 1, "successful background refresh preserves the user's selected episode");
            await Task.Delay(60);
            check(Math.Abs(DetailInfoScroll().VerticalOffset - offset) < .5, "successful background refresh preserves the detail scroll position");
            check(ReferenceEquals(bodyPage, _transitions.Content) && ReferenceEquals(scroll, DetailInfoScroll()) && bodyUnloads == 0,
                "successful background refresh never unloads or replaces the detail information page");
            check(bodyImages.SequenceEqual(Walk(bodyPage).OfType<Image>()) && bodySources.SequenceEqual(bodyImages.Select(x => x.Source)),
                "title-only background refresh preserves episode artwork and recommendation bitmap sources");
            check((await server.CachedDetail(input))?.Title == "Refreshed series", "successful UI refresh also updates the disk cache");
            CheckQuiet("successful background refresh");
            _model.SelectedEpisode = 2;
            RefreshPlaybackPage("detail-info");
            await WaitFor(() => Walk(PageHost).OfType<StackPanel>().FirstOrDefault(x => Microsoft.UI.Xaml.Automation.AutomationProperties.GetAutomationId(x) == "MediaInfoSection") is not { Visibility: Visibility.Visible });
            check(_model.Route == "detail-info", "an episode without media sources hides the whole media information section");

            fixture.PauseDetails();
            OpenDetail(input); await fixture.DetailStarted.WaitAsync(TimeSpan.FromSeconds(5));
            var unchangedMedia = _model.SelectedMedia;
            var unchangedHero = (FrameworkElement)_transitions.Content!;
            var heroUnloads = 0; unchangedHero.Unloaded += (_, _) => heroUnloads++;
            var unchangedPicker = EpisodeNumbers();
            var unchangedImages = Walk(unchangedHero).OfType<Image>().ToArray();
            await WaitFor(() => unchangedImages.All(x => x.Source is not null));
            var unchangedSources = unchangedImages.Select(x => x.Source).ToArray();
            var unchangedPlay = Walk(unchangedHero).OfType<Controls.PlaybackProgressButton>().Single();
            EpisodeNumbers().SelectedIndex = 0;
            fixture.ReleaseDetails(); await WaitFor(() => !ReferenceEquals(unchangedMedia, _model.SelectedMedia));
            check(ReferenceEquals(unchangedHero, _transitions.Content) && heroUnloads == 0 && ReferenceEquals(unchangedPicker, EpisodeNumbers()),
                "identical server data preserves the hero and episode picker without unloading");
            check(unchangedImages.SequenceEqual(Walk(unchangedHero).OfType<Image>()) && unchangedSources.SequenceEqual(unchangedImages.Select(x => x.Source)),
                "identical server data does not recreate image controls or bitmap sources");
            check(ReferenceEquals(unchangedPlay, Walk(unchangedHero).OfType<Controls.PlaybackProgressButton>().Single()) && _model.SelectedEpisode == 1,
                "background refresh preserves the play action and user episode selection");

            _model.SelectedEpisode = 2;
            RefreshPlaybackPage("detail");
            check(ReferenceEquals(unchangedHero, _transitions.Content) && EpisodeNumbers().SelectedItem is ListViewItem { Tag: DemoEpisode { Number: 2 } },
                "an externally changed playback episode updates the retained picker selection");

            Navigate("home");
            _transitions.SetAnimationsEnabled(true);
            fixture.PauseDetails(); OpenDetail(input); await fixture.DetailStarted.WaitAsync(TimeSpan.FromSeconds(5));
            var enteringPage = (FrameworkElement)_transitions.Content!;
            var enteringMedia = _model.SelectedMedia;
            var enteringUnloads = 0; enteringPage.Unloaded += (_, _) => enteringUnloads++;
            check(_transitions.IsTransitioning, "fast refresh regression starts while the detail entrance animation is active");
            fixture.ReleaseDetails(); await WaitFor(() => !ReferenceEquals(enteringMedia, _model.SelectedMedia));
            await WaitFor(() => !_transitions.IsTransitioning);
            check(ReferenceEquals(enteringPage, _transitions.Content) && enteringUnloads == 0 && enteringPage.Opacity == 1,
                "refresh completing during entrance does not replace or unload the page after the animation");
            _transitions.SetAnimationsEnabled(false);

            fixture.PauseDetails(); fixture.EpisodeSuffix = " updated";
            OpenDetail(input); await fixture.DetailStarted.WaitAsync(TimeSpan.FromSeconds(5));
            var changedHero = _transitions.Content;
            var changedPlay = Walk(changedHero!).OfType<Controls.PlaybackProgressButton>().Single();
            fixture.ReleaseDetails(); await WaitFor(() => _model.SelectedMedia.Episodes?.First().Title.EndsWith(" updated") == true);
            PageHost.UpdateLayout();
            check(ReferenceEquals(changedHero, _transitions.Content) && ReferenceEquals(changedPlay, Walk(changedHero!).OfType<Controls.PlaybackProgressButton>().Single())
                && Walk(changedHero!).OfType<TextBlock>().Any(x => x.Text.Contains("Episode 1 updated")),
                "changed episode metadata updates its region while preserving the foreground and play controls");

            fixture.PauseDetails(); fixture.DetailName = "Partial series"; fixture.FailSimilar = true;
            OpenDetail(input); await fixture.DetailStarted.WaitAsync(TimeSpan.FromSeconds(5)); fixture.ReleaseDetails();
            await WaitFor(() => _model.SelectedMedia.Title == "Partial series"); CheckQuiet("optional recommendation failure");

            fixture.PauseDetails(); fixture.FailDetail = true;
            OpenDetail(input); await fixture.DetailStarted.WaitAsync(TimeSpan.FromSeconds(5));
            var cachedPageMedia = _model.SelectedMedia; CheckQuiet("cached optional warning");
            var failurePage = _transitions.Content;
            var failureImages = Walk(failurePage!).OfType<Image>().ToArray();
            EpisodeNumbers().SelectedIndex = 0; fixture.ReleaseDetails();
            await WaitFor(() => !ReferenceEquals(_model.SelectedMedia, cachedPageMedia));
            check(_model.SelectedMedia.Title == "Partial series" && _model.SelectedMedia.Episodes?.Length == 2,
                "failed background refresh retains the cached title and playable episodes");
            check(_model.SelectedEpisode == 1, "failed background refresh also preserves the user's episode selection");
            check(ReferenceEquals(failurePage, _transitions.Content) && failureImages.SequenceEqual(Walk(failurePage!).OfType<Image>()),
                "failed background refresh preserves the displayed page and image controls");
            CheckQuiet("failed background refresh"); await Capture("detail-cache-fallback");

            fixture.FailDetail = false; fixture.FailSimilar = false;
            core.Tmdb.Settings.Save(new TmdbPreferences(ApiKey: "fixture-only", UseMirror: true,
                ApiMirror: fixture.Url + "/3", ImageMirror: fixture.Url + "/t/p"));
            core.Tmdb.Bind(input, profile.Id, "tv/700");
            var beforePlaybackRefresh = _transitions.Content;
            RefreshAfterPlayback();
            await WaitFor(() => _model.SelectedMedia.Title == "Enriched series");
            var playbackCache = await server.CachedDetail(input, "s1");
            check(playbackCache?.Title == "Enriched series" && playbackCache.SeasonOverview == "Enriched season synopsis",
                "post-playback refresh caches the final TMDB projection instead of raw server metadata");
            check(ReferenceEquals(beforePlaybackRefresh, _transitions.Content) && _model.SelectedEpisode == 1,
                "post-playback enrichment preserves the detail foreground and selected episode");
            core.Tmdb.Settings.Save(new TmdbPreferences());

            var retainedDetail = _model.SelectedMedia;
            _model.ServerItems = [new DemoMedia("e2", "Episode card", "", "", "", "", "", DurationSeconds: 1200)];
            Navigate("library");
            var retainedLibrary = _transitions.Content;
            _model.SelectedMedia = retainedDetail; Navigate("detail");
            var homeRequests = fixture.HomeRequests;
            CoreAdapter.PlaybackSession.Require(core.Client.Call("cache.recordPlaybackProgress", new {
                tenantId = server.ProgressTenant, item = new { id = "e2", name = "Episode 2", kind = "episode" },
                positionSeconds = 600, durationSeconds = 1200, now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000d }));
            RefreshAfterPlayback();
            await WaitFor(() => fixture.HomeRequests > homeRequests && _model.SelectedMedia.Episodes?.Single(x => x.MediaId == "e2").Progress == 50);
            check(_model.ServerItems?.Single().Progress == 50 && _model.SelectedEpisode == 1,
                "playback return synchronizes retained library and episode data while preserving selection");
            Navigate("library");
            check(ReferenceEquals(retainedLibrary, _transitions.Content),
                "updated library return reuses the retained viewport instead of discarding its scroll position");
            _afterPlayback?.Cancel();

            fixture.FailDetail = false; fixture.FailSimilar = false; fixture.PauseDetails();
            OpenDetail(input); await fixture.DetailStarted.WaitAsync(TimeSpan.FromSeconds(5));
            Navigate("settings"); fixture.ReleaseDetails(); await Task.Delay(200);
            check(_model.Route == "settings" && !Notice.IsOpen, "leaving detail cancels the pending refresh without late navigation or notices");

            fixture.FailDetail = true; OpenDetail(input with { Id = "uncached" }); await WaitFor(() => Notice.IsOpen);
            check(Notice.Message.StartsWith("无法加载详情："), "a first-load failure without cached content still explains the error");

            Notice.IsOpen = false; fixture.FailDetail = false; fixture.FailSimilar = false;
            fixture.DetailName = "Progressive series"; fixture.EpisodeSuffix = "";
            core.Tmdb.Settings.Save(new TmdbPreferences(ApiKey: "fixture-only", UseMirror: true,
                ApiMirror: fixture.Url + "/3", ImageMirror: fixture.Url + "/t/p"));
            async Task<MediaServer> OpenCold(string id)
            {
                _load?.Cancel();
                await core.Tmdb.Clear();
                var cold = new MediaServer(core.Client, profile with { Id = id });
                core.SetServer(cold);
                core.Tmdb.Bind(input, cold.Profile.Id, "tv/700");
                Navigate("home");
                await Task.Delay(120);
                fixture.PauseOptional();
                OpenDetail(input);
                await WaitFor(() => _model.Route == "detail" && _model.SelectedMedia.Title == "Progressive series"
                    && !_transitions.IsTransitioning && _transitions.Content is { Opacity: 1, IsHitTestVisible: true });
                await Task.WhenAll(fixture.TmdbStarted, fixture.SimilarStarted).WaitAsync(TimeSpan.FromSeconds(5));
                return cold;
            }

            var progressive = await OpenCold("ui-progressive-tmdb-first");
            var firstPage = _transitions.Content;
            check(!fixture.OptionalReleased && _model.SelectedMedia.Episodes?.Length == 2
                && Walk(PageHost).OfType<Controls.PlaybackProgressButton>().Single().IsEnabled,
                "cold detail and playable episodes appear while both TMDB and recommendations are held indefinitely");
            check((await progressive.CachedDetail(input))?.Episodes?.Length == 2,
                "cold essential detail is cached before optional metadata finishes");
            EpisodeNumbers().SelectedIndex = 0;
            await Capture("detail-progressive-pending");
            fixture.ReleaseTmdb();
            await WaitFor(() => _model.SelectedMedia.Title == "Enriched series");
            check(ReferenceEquals(firstPage, _transitions.Content) && _model.SelectedEpisode == 1
                && _model.SelectedMedia.Similar is null,
                "TMDB updates the retained page and keeps the selected episode while recommendations are still pending");
            fixture.ReleaseSimilar();
            await WaitFor(() => _model.SelectedMedia.Similar?.Length == 1);
            check(_model.SelectedMedia.Title == "Enriched series" && ReferenceEquals(firstPage, _transitions.Content),
                "late recommendations preserve the completed TMDB enrichment and foreground");

            progressive = await OpenCold("ui-progressive-similar-first");
            fixture.ReleaseSimilar();
            await WaitFor(() => _model.SelectedMedia.Similar?.Length == 1);
            check(_model.SelectedMedia.Title == "Progressive series", "recommendations appear independently while TMDB remains pending");
            EpisodeNumbers().SelectedIndex = 0;
            LoadSeason("s1");
            await WaitFor(() => !_model.EpisodesLoading);
            check(_model.SelectedMedia.Episodes?.Length == 2 && _model.SelectedEpisode == 1 && !fixture.OptionalReleased,
                "server season selection finishes and remains playable before optional metadata is released");
            fixture.ReleaseTmdb();
            await WaitFor(() => _model.SelectedMedia.Title == "Enriched series");
            check(_model.SelectedMedia.Similar?.Length == 1 && _model.SelectedEpisode == 1,
                "late TMDB enrichment preserves recommendations and the remembered season episode");

            progressive = await OpenCold("ui-progressive-switch");
            var next = input with { Id = "another" };
            core.Tmdb.Bind(next, progressive.Profile.Id, "tv/700");
            OpenDetail(next);
            await WaitFor(() => _model.SelectedMedia.Id == "another" && _model.Route == "detail");
            fixture.ReleaseOptional();
            await WaitFor(() => _model.SelectedMedia.Title == "Enriched series" && _model.SelectedMedia.Similar?.Length == 1);
            check(_model.SelectedMedia.Id == "another" && !Notice.IsOpen,
                "switching titles cancels old optional requests without overwriting the newly opened title");
            check((await progressive.CachedDetail(next)) is { Title: "Enriched series", Similar.Length: 1 },
                "the final cache contains both optional results regardless of completion order");
            check(_model.SelectedMedia.DetailWarning is null && _model.EpisodeError is null && !Notice.IsOpen,
                "progressive metadata refresh completes without optional warnings or episode errors");
            await Capture("detail-progressive-complete");

            _load?.Cancel();
            await core.Tmdb.Clear();
            var cachedServer = new MediaServer(core.Client, profile with { Id = "ui-progressive-cached-refresh" });
            core.SetServer(cachedServer);
            core.Tmdb.Bind(input, cachedServer.Profile.Id, "tv/700");
            new BrowserCache(cachedServer.Profile).Save("detail:series:", seed with { Title = "Stale cached series", Similar = null });
            Navigate("home");
            await Task.Delay(120);
            fixture.DetailName = "Fresh server series"; fixture.EpisodeSuffix = " fresh";
            fixture.PauseOptional();
            OpenDetail(input);
            await WaitFor(() => _model.Route == "detail" && _model.SelectedMedia.Title == "Fresh server series"
                && _model.SelectedMedia.Episodes?.First().Title == "Episode 1 fresh");
            await Task.WhenAll(fixture.TmdbStarted, fixture.SimilarStarted).WaitAsync(TimeSpan.FromSeconds(5));
            check(!fixture.OptionalReleased && (await cachedServer.CachedDetail(input))?.Title == "Fresh server series",
                "cached detail applies and caches fresh server metadata before held optional requests finish");
            fixture.ReleaseSimilar();
            await WaitFor(() => _model.SelectedMedia.Similar?.Length == 1);
            check(_model.SelectedMedia.Title == "Fresh server series"
                && (await cachedServer.CachedDetail(input)) is { Title: "Fresh server series", Similar.Length: 1 },
                "recommendations on a cache hit merge onto fresh server detail rather than stale cached data");
            fixture.ReleaseTmdb();
            await WaitFor(() => _model.SelectedMedia.Title == "Enriched series");

            fixture.PauseOptional();
            LoadSeason("tmdb:2");
            await fixture.TmdbStarted.WaitAsync(TimeSpan.FromSeconds(5));
            check(_model.EpisodesLoading, "switching to a synthetic TMDB season keeps the loading state until TMDB episodes arrive");
            fixture.ReleaseTmdb();
            await WaitFor(() => !_model.EpisodesLoading && _model.SelectedMedia.SelectedSeasonId == "tmdb:2");
            check(_model.SelectedMedia.Episodes?.Single().Title == "TMDB Season 2 Ep 1" && _model.EpisodeError is null,
                "synthetic TMDB season finishes loading with its fetched episodes");
            fixture.ReleaseOptional();

            fixture.DetailName = "Progressive series"; fixture.EpisodeSuffix = "";
            await OpenCold("ui-progressive-timeout");
            var timedOutPage = _transitions.Content;
            await Task.Delay(TimeSpan.FromSeconds(12));
            var diagnostics = await AppDiagnostics.Read();
            for (var i = 0; i < 100 && !(diagnostics.Recent.Any(x => x.Message.Contains("stage=tmdb-timeout"))
                && diagnostics.Recent.Any(x => x.Message.Contains("stage=similar-timeout"))); i++)
            {
                await Task.Delay(50);
                diagnostics = await AppDiagnostics.Read();
            }
            check(diagnostics.Recent.Any(x => x.Message.Contains("stage=tmdb-timeout"))
                && diagnostics.Recent.Any(x => x.Message.Contains("stage=similar-timeout")),
                "both held optional requests respect their twelve-second budget and record distinct timeout stages");
            check(ReferenceEquals(timedOutPage, _transitions.Content) && _model.SelectedMedia.Title == "Progressive series"
                && _model.SelectedMedia.Episodes?.Length == 2 && _model.SelectedMedia.DetailWarning is null && !Notice.IsOpen,
                "optional timeouts retain the useful server detail and playable episodes without a foreground error");
            fixture.ReleaseOptional();
        }
        finally
        {
            fixture.ReleaseDetails(); fixture.ReleaseOptional(); _load?.Cancel(); core.DisconnectServer(); core.Servers.Delete(profile.Id);
            var vault = new global::Windows.Security.Credentials.PasswordVault();
            foreach (var credential in vault.RetrieveAll().Where(x => x.Resource == resource)) vault.Remove(credential);
        }
    }

    private sealed class DetailCacheFixture : IDisposable
    {
        private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
        private readonly CancellationTokenSource _stop = new();
        private TaskCompletionSource? _detailGate;
        private TaskCompletionSource _detailStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private TaskCompletionSource? _tmdbGate, _similarGate;
        private TaskCompletionSource _tmdbStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private TaskCompletionSource _similarStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public string Url { get; }
        public string DetailName = "Cached series";
        public string EpisodeSuffix = "";
        public bool FailDetail, FailSimilar;
        public int HomeRequests;
        public Task DetailStarted => _detailStarted.Task;
        public Task TmdbStarted => _tmdbStarted.Task;
        public Task SimilarStarted => _similarStarted.Task;
        public bool OptionalReleased => _tmdbGate?.Task.IsCompleted == true && _similarGate?.Task.IsCompleted == true;
        public void PauseOptional()
        {
            _tmdbGate = new(TaskCreationOptions.RunContinuationsAsynchronously);
            _similarGate = new(TaskCreationOptions.RunContinuationsAsynchronously);
            _tmdbStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);
            _similarStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);
        }
        public void ReleaseTmdb() => _tmdbGate?.TrySetResult();
        public void ReleaseSimilar() => _similarGate?.TrySetResult();
        public void ReleaseOptional() { ReleaseTmdb(); ReleaseSimilar(); }
        public DetailCacheFixture() { _listener.Start(); Url = "http://127.0.0.1:" + ((IPEndPoint)_listener.LocalEndpoint).Port; _ = Listen(); }
        public void PauseDetails()
        { _detailStarted = new(TaskCreationOptions.RunContinuationsAsynchronously); _detailGate = new(TaskCreationOptions.RunContinuationsAsynchronously); }
        public void ReleaseDetails() => _detailGate?.TrySetResult();
        private async Task Listen()
        {
            try { while (!_stop.IsCancellationRequested) { var client = await _listener.AcceptTcpClientAsync(_stop.Token); _ = Respond(client); } }
            catch (Exception ex) when (ex is OperationCanceledException or SocketException or ObjectDisposedException) { }
        }
        private async Task Respond(TcpClient client)
        {
            using (client) try
            {
                using var stream = client.GetStream(); using var reader = new StreamReader(stream, Encoding.UTF8, false, leaveOpen: true);
                var line = await reader.ReadLineAsync(_stop.Token); if (line is null) return;
                var uri = new Uri(Url + line.Split(' ')[1]); var path = uri.AbsolutePath;
                while (await reader.ReadLineAsync(_stop.Token) is { Length: > 0 }) { }
                if (path.StartsWith("/3/", StringComparison.Ordinal))
                {
                    _tmdbStarted.TrySetResult();
                    if (_tmdbGate is { } gate) await gate.Task.WaitAsync(_stop.Token);
                }
                var status = 200; object body;
                if (path.Contains("/Images/", StringComparison.Ordinal))
                {
                    var png = Convert.FromBase64String("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j9i8AAAAASUVORK5CYII=");
                    await stream.WriteAsync(Encoding.ASCII.GetBytes($"HTTP/1.1 200 Fixture\r\nContent-Type: image/png\r\nContent-Length: {png.Length}\r\nConnection: close\r\n\r\n"), _stop.Token);
                    await stream.WriteAsync(png, _stop.Token); return;
                }
                if (path.EndsWith("/Items/series") || path.EndsWith("/Items/uncached") || path.EndsWith("/Items/another"))
                {
                    _detailStarted.TrySetResult(); if (_detailGate is { } gate) await gate.Task.WaitAsync(_stop.Token);
                    status = FailDetail ? 503 : 200;
                    body = new { Id = path.EndsWith("/another") ? "another" : "series", Name = DetailName, Type = "Series", OriginalTitle = string.Concat(Enumerable.Repeat("Cached original title. ", 50)),
                        Overview = "The cached synopsis stays available during refresh.",
                        People = Enumerable.Range(1, 3).Select(n => new { Id = "p" + n, Name = "Actor " + n, Type = "Actor", Role = "Role " + n }).ToArray() };
                }
                else if (path.EndsWith("/Seasons") || Uri.UnescapeDataString(uri.Query).Contains("includeItemTypes=Season", StringComparison.OrdinalIgnoreCase))
                    body = new { Items = new[] { new { Id = "s1", Name = "第 1 季", Type = "Season", IndexNumber = 1 } } };
                else if (path.EndsWith("/Resume")) { Interlocked.Increment(ref HomeRequests); body = new { Items = Array.Empty<object>() }; }
                else if (path.EndsWith("/Episodes")) body = new { Items = Enumerable.Range(1, 2).Select(n => new { Id = "e" + n, Name = "Episode " + n + EpisodeSuffix,
                    Type = "Episode", SeriesId = "series", SeasonId = "s1", IndexNumber = n, ParentIndexNumber = 1, RunTimeTicks = 12000000000L,
                    ImageTags = new { Thumb = "episode-thumb" }, UserData = new { Played = n == 1 } }).ToArray() };
                else if (path.EndsWith("/Similar"))
                {
                    _similarStarted.TrySetResult();
                    if (_similarGate is { } gate) await gate.Task.WaitAsync(_stop.Token);
                    status = FailSimilar ? 503 : 200;
                    body = new { Items = FailSimilar ? Array.Empty<object>() : new object[] { new { Id = "sim1", Name = "Similar Series", Type = "Series", ImageTags = new { Primary = "similar-poster" } } } };
                }
                else if (path.EndsWith("/Items") && Uri.UnescapeDataString(uri.Query).Contains("ids=e1", StringComparison.Ordinal))
                {
                    body = new
                    {
                        Items = new[] { new
                        {
                            Id = "e1", Name = "Episode 1", Type = "Episode",
                            MediaSources = new object[]
                            {
                                new { Id = "other", Container = "mp4", Size = 1000L, RunTimeTicks = 5400L * 10_000_000L, Path = "/media/other.mp4", SupportsDirectPlay = false, SupportsDirectStream = false },
                                new { Id = "best", Container = "mkv", Size = 12_345_678_900L, RunTimeTicks = 5400L * 10_000_000L, Path = "/media/Show.S01E01.1080p.mkv", SupportsDirectPlay = true, SupportsDirectStream = true,
                                    MediaStreams = new object[]
                                    {
                                        new { Type = "Video", Codec = "hevc", Width = 1920, Height = 1080, BitRate = 24_500_000L, AverageFrameRate = 23.976, Profile = "Main 10", BitDepth = 10, VideoRangeType = "HDR10", ColorPrimaries = "bt2020", ColorTransfer = "smpte2084", IsInterlaced = false },
                                        new { Type = "Audio", Codec = "aac", Language = "jpn", Channels = 2, ChannelLayout = "stereo", SampleRate = 48000, BitRate = 192_000L, Title = "日语", IsDefault = true },
                                        new { Type = "Audio", Codec = "aac", Language = "eng", Channels = 6, ChannelLayout = "5.1", SampleRate = 48000, BitRate = 384_000L, IsDefault = false },
                                        new { Type = "Subtitle", Codec = "ass", Language = "zho", Title = "简中", IsExternal = true, IsForced = false, IsDefault = true }
                                    } }
                            }
                        } }
                    };
                }
                else if (path == "/3/tv/700") body = new { id = 700, name = "Enriched series", overview = "Enriched series synopsis",
                    seasons = new[] { new { season_number = 1, name = "Season 1", overview = "Enriched season synopsis" } } };
                else if (path == "/3/tv/700/season/1") body = new { id = 701, season_number = 1, name = "Season 1",
                    overview = "Enriched season synopsis", episodes = Array.Empty<object>() };
                else if (path == "/3/tv/700/season/2") body = new { id = 702, season_number = 2, name = "Season 2",
                    overview = "Enriched season 2 synopsis", episodes = new[] { new { episode_number = 1, name = "TMDB Season 2 Ep 1", overview = "Season 2 ep 1", runtime = 24, air_date = "2026-01-01", still_path = "" } } };
                else body = new { Items = Array.Empty<object>() };
                var payload = JsonSerializer.SerializeToUtf8Bytes(body);
                await stream.WriteAsync(Encoding.ASCII.GetBytes($"HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {payload.Length}\r\nConnection: close\r\n\r\n"), _stop.Token);
                await stream.WriteAsync(payload, _stop.Token);
            }
            catch (Exception ex) when (ex is IOException or OperationCanceledException or ObjectDisposedException) { }
        }
        public void Dispose() { ReleaseDetails(); ReleaseOptional(); _stop.Cancel(); _listener.Stop(); _stop.Dispose(); }
    }
}
#endif
