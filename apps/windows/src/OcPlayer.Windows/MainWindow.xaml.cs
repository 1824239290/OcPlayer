using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using OcPlayer.Windows.Features;
using OcPlayer.Windows.Controls;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.ViewModels;
using OcPlayer.Windows.Services;
using OcPlayer.CoreAdapter;
using Windows.Graphics;
using Windows.Graphics.Imaging;
using System.Runtime.InteropServices.WindowsRuntime;

namespace OcPlayer.Windows;

public sealed partial class MainWindow : Window
{
    private readonly DemoViewModel _model = new();
    private readonly DemoPages _pages;
    private readonly IntegrationPages _integrationPages;
    private readonly PageLayout _pageLayout = new();
    private PlayerView? _player;
    private Control? _focusBeforePlayback;
    private AppWindowPresenter? _presenterBeforePlayback;
    private string _detailOrigin = "home";
    private readonly Dictionary<string, string> _moviePilotOrigins = [];
    private string? _detailPageMediaId;
    private int _detailPageEpisode;
    private readonly Dictionary<string, (UIElement Page, int Episode)> _cachedDetailPages = [];
    private bool _navigating;
    private readonly Dictionary<string, UIElement> _cachedPages = [];
    private CancellationTokenSource? _load;
    private long _loadGeneration;
    private bool _closing, _exitReady;
    private bool _localPlayerMode;
    private readonly AmbientBackdropController _ambient;
    private readonly PageTransitionController _transitions;
    private readonly Controls.ScrollEdgeFade _scrollEdgeFade;
    private readonly WindowBoundsAnimator _windowBoundsAnimator;
    private readonly LaunchExperienceView _launchExperience;
    private readonly PlaybackLaunchCurtain _launchCurtain = new();
    private (uint Width, uint Height)? _pendingVideoDimensions;
    private Storyboard? _playerOverlayStoryboard;
    private bool _dismissingPlayer;
    private readonly global::Windows.UI.ViewManagement.UISettings _uiSettings = new();
    private bool _active = true;
    private string _searchSource = "library";
    private ImageSource _avatarColor = CreateInitialAvatar();
    private static BitmapImage CreateInitialAvatar() => new()
    {
        DecodePixelWidth = 54,
        UriSource = new Uri(Path.Combine(AppContext.BaseDirectory, "Assets", "Demo", "avatar-nav.png"))
    };
    private WriteableBitmap? _avatarGray;
    private string? _loadedAvatarPath;
    private CancellationTokenSource? _avatarLoad;
    private XamlRoot? _rootXamlRoot;
    private bool _titleBarUpdateQueued;
    private RectInt32[]? _lastTitleBarRegions;
    private SizeInt32? _restoredSize;
    private PointInt32? _restoredPosition;
    private readonly DispatcherTimer _windowSaveTimer = new() { Interval = TimeSpan.FromMilliseconds(500) };

    public MainWindow()
    {
        InitializeComponent();
        _launchExperience = new LaunchExperienceView();
        // Cover the floating app header as well as the page so both are revealed
        // together. Native Windows caption buttons remain available above XAML.
        Grid.SetRowSpan(_launchExperience, 2);
        Root.Children.Add(_launchExperience);
        _launchExperience.Begin(ShouldShowLaunchExperience(), LaunchAnimationsEnabled());
        WindowRoot.Children.Add(_launchCurtain);
        WindowRoot.PreviewKeyDown += (_, args) =>
        {
            if (args.Key == global::Windows.System.VirtualKey.Escape && _launchCurtain.TryHandleEscape())
                args.Handled = true;
        };
        _launchCurtain.PlayerHostRevealRequested += (_, _) => RevealPlayerHostAfterLaunchCurtain();
        _launchCurtain.Dismissed += (_, _) => OnLaunchCurtainDismissed();
        _launchCurtain.CancelRequested += (_, _) =>
        {
            if (_closing) return;
            _player?.CancelPreparation();
            DismissPlayer(refresh: true);
        };
        InitializeBrowserParity();
        Title = App.DemoMode ? "OcPlayer · WinUI Demo" : "OcPlayer";
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "Branding", "OcPlayer.ico"));
        ExtendsContentIntoTitleBar = true;
        if (AppWindowTitleBar.IsCustomizationSupported())
            AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        SetTitleBar(TitleBar);
        _windowSaveTimer.Tick += (_, _) =>
        {
            _windowSaveTimer.Stop();
            SaveWindowPlacement();
        };
        RestoreWindowPlacement();
        _ambient = new AmbientBackdropController(Ambience, _model);
        _transitions = new PageTransitionController(PageHost, Ambience);
        _scrollEdgeFade = new Controls.ScrollEdgeFade(ScrollEdgeHost, _pageLayout);
        _windowBoundsAnimator = new WindowBoundsAnimator(AppWindow);
        _transitions.ContentChanged += page => _scrollEdgeFade.SetPage(page, _model.Route != "detail");
        Activated += (_, args) => { _active = args.WindowActivationState != WindowActivationState.Deactivated; UpdateAmbientActivity(); };
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041)) _uiSettings.AnimationsEnabledChanged += AnimationsEnabledChanged;
        Avatar.Source = _avatarColor;
        Root.Loaded += async (_, _) =>
        {
            if (Root.XamlRoot is { } xamlRoot && !ReferenceEquals(_rootXamlRoot, xamlRoot))
            {
                if (_rootXamlRoot is not null) _rootXamlRoot.Changed -= OnRootXamlChanged;
                _rootXamlRoot = xamlRoot;
                _rootXamlRoot.Changed += OnRootXamlChanged;
            }
            UpdateTitleBarRegions();
            await LoadNavigationAvatar();
        };
        _pages = new DemoPages(_model, _pageLayout, Navigate, OpenDetail, Play, SetTheme, ToggleWatched, SetEpisodeWatched,
            () => LoadLibrary(true), () => LoadLibrary(), () => LoadHome(), () => Navigate("settings:首页栏目"), () => LoadSeason(_model.PendingSeasonId ?? _model.SelectedMedia.SelectedSeasonId ?? ""), PlayFrom);
        _integrationPages = new IntegrationPages(_pageLayout, Navigate, OpenDetail, activate: Activate);
        _integrationPages.HeaderChanged += () => { if (_model.Route.StartsWith("viewing:")) ApplyIntegrationHeader(); };
        Closed += (_, _) =>
        {
            _closing = true;
            _afterPlayback?.Cancel();
            _windowSaveTimer.Stop();
            Root.ActualThemeChanged -= Root_ActualThemeChanged;
            if (_rootXamlRoot is not null) { _rootXamlRoot.Changed -= OnRootXamlChanged; _rootXamlRoot = null; }
            _load?.Cancel(); _load?.Dispose(); _load = null;
            DismissPlayer(false);
            StopPlayerOverlayTransition();
            _windowBoundsAnimator.Dispose();
            _launchExperience.Dispose();
            _launchCurtain.Dispose();
            if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041)) _uiSettings.AnimationsEnabledChanged -= AnimationsEnabledChanged;
            _ambient.Dispose();
            _transitions.Dispose();
            _scrollEdgeFade.Dispose();
        };
        AppWindow.Closing += async (_, args) =>
        {
            if (_exitReady) return;
            args.Cancel = true; if (_closing) return;
            _closing = true; _load?.Cancel(); ++_loadGeneration; DismissPlayer(false);
            _windowSaveTimer.Stop();
            SaveWindowPlacement();
            if (App.Core is not null) await App.Core.FinishReports();
            _exitReady = true; Close();
        };
        var route = Environment.GetCommandLineArgs().FirstOrDefault(x => x.StartsWith("--demo-route="))?.Split('=', 2)[1] ?? "home";
        Navigate(route == "player" ? "home" : route);
        if (route == "player") Root.Loaded += (_, _) => PresentPlayer(DemoCatalog.All[4] with { Progress = 10 });
        Root.ActualThemeChanged += Root_ActualThemeChanged;
        TitleBar.SizeChanged += (_, _) => ScheduleTitleBarRegionsUpdate();
        BackButton.SizeChanged += (_, _) => ScheduleTitleBarRegionsUpdate();
        MainNavigation.SizeChanged += (_, _) => ScheduleTitleBarRegionsUpdate();
        Root.SizeChanged += (_, _) => ScheduleTitleBarRegionsUpdate();
        AppWindow.Changed += (_, args) =>
        {
            if (args.DidPresenterChange && AppWindow.Presenter is not OverlappedPresenter { State: OverlappedPresenterState.Restored })
                _windowBoundsAnimator.Cancel();
            if (args.DidSizeChange || args.DidPresenterChange)
                ScheduleTitleBarRegionsUpdate();
            if (args.DidSizeChange || args.DidPositionChange || args.DidPresenterChange)
                OnWindowPlacementChanged();
        };
        SetCaptionTheme();
#if DEBUG
        AttachLaunchExperienceVerification();
        AttachFileLibraryVerification();
        AttachPlayerVerification();
        AttachBrowsingVerification();
        AttachDetailTransitionVerification();
        AttachScrollEdgeVerification();
#endif
        if (!App.DemoMode)
        {
            UpdateServerLabel();
            if (App.CoreError is { } error) Notify("无法加载播放核心：" + error);
            else if (App.StartupWarning is { } warning) Notify(warning);
            var open = Environment.GetCommandLineArgs().FirstOrDefault(x => x.StartsWith("--open="))?[7..]
                ?? Environment.GetCommandLineArgs().Skip(1).FirstOrDefault(x => !x.StartsWith('-') && (File.Exists(x) || Uri.TryCreate(x, UriKind.Absolute, out var u) && u.Scheme is "http" or "https" or "file"));
            Root.Loaded += (_, _) =>
            {
                if (App.Core is null) { Notify("无法加载播放核心：" + App.CoreError); _launchExperience.HomeReady(); }
                else if (!string.IsNullOrWhiteSpace(open)) OpenSource(open);
                else if (App.Core.FileLibrary.ActiveId is not null) RestoreFileSource();
                else if (App.Core.Server is not null) LoadHome();
                else if (_localPlayerMode) Notify("点击标题栏的「打开文件」，选择本地视频开始播放。");
                else _launchExperience.HomeReady();
            };
        }
    }

    private bool LaunchAnimationsEnabled()
    {
#if DEBUG
        // Preview changes only the launch motion policy; App still initializes Core normally.
        if (Environment.GetCommandLineArgs().Contains("--launch-preview")) return true;
#endif
        return _uiSettings.AnimationsEnabled;
    }

    private static bool ShouldShowLaunchExperience()
    {
        if (App.DemoMode) return false;
        foreach (var argument in Environment.GetCommandLineArgs().Skip(1))
        {
            if (argument.StartsWith("--verify-", StringComparison.Ordinal)
                || argument.StartsWith("--demo-", StringComparison.Ordinal)
                || argument is "--detail-controls-preview" or "--header-actions-preview" or "--nav-preview"
                || argument.StartsWith("--open=", StringComparison.Ordinal))
                return false;
            if (!argument.StartsWith("-", StringComparison.Ordinal)
                && (File.Exists(argument) || Uri.TryCreate(argument, UriKind.Absolute, out var uri) && uri.Scheme is "file" or "http" or "https"))
                return false;
        }
        return true;
    }

    private void Navigate(string route)
    {
        if (_closing) return;
        var changedDetail = _detailPageMediaId != _model.SelectedMedia.Id;
        var detailFlip = !changedDetail && route != _model.Route
            && (_model.Route is "detail" or "detail-info") && (route is "detail" or "detail-info");
        if (_transitions.IsTransitioning && detailFlip) return;
        if (route.StartsWith("genre:"))
        {
            _model.Category = route[6..]; _model.Query = "";
            _model.LibraryId = null; _model.LibraryName = _model.Category;
            _cachedPages.Remove("library");
            Navigate("library");
            if (!App.DemoMode) LoadLibrary();
            return;
        }
        if (route == "file-match") { MatchFileMedia(_model.SelectedMedia); return; }
        if (route.StartsWith("season:")) { LoadSeason(route[7..]); return; }
        if (route != _model.Route && !detailFlip) { _load?.Cancel(); ++_loadGeneration; _model.LibraryLoading = false; _model.HomeLoading = false; _model.EpisodesLoading = false; }
        if (route == "detail:retry") { OpenDetail(_model.SelectedMedia); return; }
        if (!App.DemoMode && route == "retry-core")
        {
            try
            {
                var runtime = App.EnsureCore();
                UpdateServerLabel();
                if (runtime.FileLibrary.ActiveId is not null) RestoreFileSource();
                else if (runtime.Server is not null) LoadHome();
                else Navigate("home");
            }
            catch (Exception ex) { Notify("无法加载播放核心：" + ex.Message); Navigate("home"); }
            return;
        }
        if (!App.DemoMode && route == "settings:退出确认") { DisconnectServer(); return; }
        var previous = _model.Route;
        var serverConnectionPage = !App.DemoMode && App.Core is not null && (route == "settings:连接服务器"
            || route == "home" && App.Core.Server is null && App.Core.FileLibrary.ActiveId is null && _model.Catalog.Count == 0 && !_localPlayerMode);
        var restoreNavigationFocus = BackButton.FocusState != FocusState.Unfocused;
        if (_transitions.Content is { } current)
        {
            if (previous == "library" && route is "detail" or "detail-info") _cachedPages["library"] = current;
            if (!changedDetail && previous != route && (previous is "detail" or "detail-info") && (route is "detail" or "detail-info"))
                _cachedDetailPages[previous] = (current, _model.SelectedEpisode);
        }
        if (route is not ("library" or "detail" or "detail-info")) _cachedPages.Remove("library");
        if (changedDetail || route is not ("detail" or "detail-info") || previous == route && (route is "detail" or "detail-info")) ClearDetailPages();
        _detailPageMediaId = _model.SelectedMedia.Id;
        _navigating = true;
        if (previous != route && IsMoviePilotContextRoute(route) && _moviePilotOrigins.GetValueOrDefault(previous) != route) _moviePilotOrigins[route] = previous;
        _model.Route = route;
        var section = route.StartsWith("settings") ? "settings" : route.StartsWith("viewing") ? "viewing" : route is "library" or "detail" or "detail-info" ? "home" : route;
        MainNavigation.SelectedItem = section switch
        {
            "viewing" => ViewingNavigationItem,
            "settings" => SettingsNavigationItem,
            _ => HomeNavigationItem
        };
        UpdateNavigationAvatar();
        BackButton.Visibility = route is "library" or "detail" or "detail-info" || route.StartsWith("settings:") || route.StartsWith("viewing:") ? Visibility.Visible : Visibility.Collapsed;
        SortButton.Visibility = route == "library" ? Visibility.Visible : Visibility.Collapsed;
        if (route == "library")
        {
            var sort = _model.LibrarySort;
            var direction = sort.Field == "random" ? "" : sort.Ascending ? "，升序" : "，降序";
            AutomationProperties.SetHelpText(SortButton, $"{LibrarySort.Label(sort.Field)}{direction}，{LibrarySort.WatchLabel(sort.WatchState)}");
        }
        HeaderActions.Visibility = !serverConnectionPage && (route is "home" or "library") ? Visibility.Visible : Visibility.Collapsed;
        ViewingActions.Visibility = route == "viewing" ? Visibility.Visible : Visibility.Collapsed;
        NavGroup.Visibility = !serverConnectionPage && (route is "home" or "settings" or "viewing") ? Visibility.Visible : Visibility.Collapsed;
        // When the focused back button disappears or programmatic navigation leaves focus on
        // another section item, keep focus on the selected section so SelectionFollowsFocus
        // cannot later jump back to a stale tab (for example, when closing playback).
        var staleNavigationFocus = Root.XamlRoot is not null
            && Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(Root.XamlRoot) is NavigationViewItem focusedNavigationItem
            && !ReferenceEquals(focusedNavigationItem, MainNavigation.SelectedItem);
        if ((restoreNavigationFocus || staleNavigationFocus) && NavGroup.Visibility == Visibility.Visible && MainNavigation.SelectedItem is Control navigationItem)
            navigationItem.Focus(FocusState.Programmatic);
        ServerButton.Visibility = route == "home" && !serverConnectionPage ? Visibility.Visible : Visibility.Collapsed;
        if (serverConnectionPage) { Notice.IsOpen = false; Notice.Visibility = Visibility.Collapsed; }
        var transition = previous == route && !(changedDetail && route is "detail" or "detail-info") ? PageTransitionKind.None : detailFlip ? PageTransitionKind.DetailFlip
            : (previous is "home" or "viewing" or "settings") && (route is "home" or "viewing" or "settings") ? PageTransitionKind.Section
            : PageTransitionKind.Route;
        var wasBackdropOverride = previous is "detail" or "detail-info" || previous.StartsWith("viewing:resources");
        var isBackdropOverride = route is "detail" or "detail-info" || route.StartsWith("viewing:resources");
        var syncBackdropWipe = transition == PageTransitionKind.Route
            && (wasBackdropOverride != isBackdropOverride || (isBackdropOverride && (changedDetail || previous != route)));
        if (syncBackdropWipe) _transitions.PrepareBackdropWipe();
        _ambient.Update();
        UpdateAmbientActivity();
        if (_searchSource == "bangumi" && !_model.BangumiEnabled || _searchSource == "moviepilot" && !_model.MoviePilotEnabled) _searchSource = "library";
        UpdateSearchSource();
        PageTitle.Text = route.StartsWith("settings:") ? route[9..] : route switch { "home" => "首页", "library" => _model.LibraryName, "detail" or "detail-info" => _model.SelectedMedia.Title, "viewing" => "观影空间", _ => "设置" };
        if (route.StartsWith("settings:文件媒体库:")) PageTitle.Text = "文件媒体库管理";
        if (serverConnectionPage) PageTitle.Text = "OcPlayer";
        if (route.StartsWith("viewing:")) PageTitle.Text = "观影空间";
        UIElement? reusedDetail = null;
        if (detailFlip && _cachedDetailPages.TryGetValue(route, out var detailPage))
        {
            if (detailPage.Episode == _model.SelectedEpisode)
                reusedDetail = detailPage.Page;
            else if (detailPage.Page is DetailPageView detailView && detailView.CanRefresh(_model.SelectedMedia))
            {
                detailView.Refresh(_model.SelectedMedia);
                reusedDetail = detailPage.Page;
            }
        }
        var page = serverConnectionPage ? ServerConnectionPage()
            : route == "library" && previous is "detail" or "detail-info" && _cachedPages.TryGetValue("library", out var library) ? library
            : reusedDetail is not null ? reusedDetail
            : !App.DemoMode && App.Core is null && (route.StartsWith("viewing:") || route.StartsWith("settings:文件媒体库:") || route is "settings:连接服务器" or "settings:Bangumi" or "settings:MoviePilot" or "settings:媒体来源" or "settings:服务器管理") ? _pages.Home()
            : route.StartsWith("settings:文件媒体库:") ? FileLibraryManagementPage(route[15..])
            : route == "settings:媒体来源" ? MediaSourcesPage()
            : route == "settings:服务器管理" ? ServerManagementPage()
            : !App.DemoMode && App.Core is not null && route is "settings:Bangumi" or "settings:MoviePilot" ? _integrationPages.Settings(route == "settings:Bangumi")
            : !App.DemoMode && App.Core is not null && route.StartsWith("viewing:") ? _integrationPages.Route(route)
            : !App.DemoMode && route == "viewing" ? _integrationPages.Dashboard()
            : route.StartsWith("settings:") ? _pages.SettingsSubpage(route[9..]) : route switch { "library" => _pages.Library(), "detail" => _pages.Detail(), "detail-info" => _pages.DetailInformation(),
                "viewing" => _pages.Viewing(), "settings" => _pages.Settings(), _ => _pages.Home() };
        MaskWipeDirection? detailFlipDirection = detailFlip
            ? (route == "detail-info" ? MaskWipeDirection.LeftToRight : MaskWipeDirection.RightToLeft)
            : null;
        _transitions.Show(page, transition, detailFlipDirection);
        ApplyIntegrationHeader();
        _detailPageEpisode = _model.SelectedEpisode;
        _navigating = false;
        ScheduleTitleBarRegionsUpdate();
        if (!App.DemoMode && route == "library" && previous != "detail" && previous != "detail-info") LoadLibrary();
    }
    private void ClearDetailPages()
    {
        _cachedDetailPages.Clear();
    }
    private async void ToggleWatched(DemoMedia media, bool watched)
    {
        var (token, generation) = BeginLoad();
        try
        {
            if (media.FileSourceId is { } fileId && App.Core is { } fileCore)
                await fileCore.FileLibrary.Sdk.MarkPlayedAsync(fileId, media.Id, watched, cancellation: token);
            else if (media.SourceUri is null && App.Core?.Server is { } server)
                await server.Request(watched ? "server.markPlayed" : "server.markUnplayed", new { itemId = media.Id }, token);
            else if (App.Core is { } core)
                PlaybackSession.Require(core.Client.Call("progress.save", new { tenantId = "local", itemId = media.Id,
                    positionSeconds = watched ? media.DurationSeconds : 0, durationSeconds = media.DurationSeconds > 0 ? (double?)media.DurationSeconds : null,
                    played = watched, completed = watched }));
            if (_closing || generation != _loadGeneration) return;
            if (watched) _model.Watched.Add(media.Id); else _model.Watched.Remove(media.Id);
            if (_model.SelectedMedia.Id == media.Id)
            {
                _model.SelectedMedia = media with { Progress = watched ? 100 : 0, Played = watched,
                    Episodes = media.Episodes?.Select(x => x with { Progress = watched ? 100 : 0, Played = watched }).ToArray() };
                RefreshPlaybackPage(_model.Route);
            }
            App.Core?.RefreshProgress();
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            if (!_closing && generation == _loadGeneration && _model.SelectedMedia.Id == media.Id) RefreshPlaybackPage(_model.Route);
            Notify("无法更新观看状态：" + ex.Message);
        }
    }
    private async void SetEpisodeWatched(DemoMedia media, DemoEpisode episode, bool watched)
    {
        if (media.FileSourceId is not null) { await MarkFileEpisode(media, episode, watched); return; }
        if (App.Core?.Server is not { } server) return;
        var (token, generation) = BeginLoad();
        try
        {
            var updated = await server.SetEpisodeWatched(episode, watched, token);
            if (_closing || generation != _loadGeneration) return;
            if (_model.SelectedMedia.Id == media.Id && _model.SelectedMedia.SelectedSeasonId == media.SelectedSeasonId)
            {
                _model.SelectedMedia = _model.SelectedMedia with { Episodes = _model.SelectedMedia.Episodes?.Select(x =>
                    x.MediaId == episode.MediaId ? updated : x).ToArray() };
                RefreshPlaybackPage(_model.Route);
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            if (!_closing && generation == _loadGeneration && _model.SelectedMedia.Id == media.Id) RefreshPlaybackPage(_model.Route);
            Notify("无法更新此集的观看状态：" + ex.Message);
        }
    }

    private void Play(DemoMedia media) => Play(media, null);

    private async void Play(DemoMedia media, PlaybackLaunchOrigin? launchOrigin)
    {
        if (media.IsSelectedUncollected(_model.SelectedEpisode)) return;
        if (!App.DemoMode && App.Core is null) { Notify(App.CoreError ?? "播放核心不可用。"); return; }
        var startedAt = Stopwatch.GetTimestamp();
        var episodeNumber = _model.SelectedEpisode;
        if (!App.DemoMode && media.FileSourceId is not null) { await PrepareFilePlayback(media, episodeNumber, launchOrigin: launchOrigin, launchTimestamp: startedAt); return; }
        PlaybackSource? source = null;
        if (!App.DemoMode && media.SourceUri is null && App.Core?.Server is { } server)
        {
            await PrepareServerPlayback(media, episodeNumber, server, launchOrigin: launchOrigin, launchTimestamp: startedAt); return;
        }
        else if (!App.DemoMode && media.SourceUri is null) { Notify("此条目没有可播放的片源。"); return; }
        if (media.Kind == "series" && media.Episodes?.FirstOrDefault(x => x.Number == episodeNumber) is { } selected)
        {
            var label = $"S{selected.SeasonNumber}E{selected.Number}";
            media = media with { EpisodeLabel = label, EpisodeNumber = selected.Number, SeasonNumber = selected.SeasonNumber,
                Progress = App.DemoMode && media.EpisodeLabel == label ? media.Progress : selected.Progress,
                DurationSeconds = selected.DurationSeconds > 0 ? selected.DurationSeconds : media.DurationSeconds };
        }
        if (_closing) return;
        PresentPlayer(media, source, launchOrigin, startedAt);
    }

    private void PresentPlayer(DemoMedia media, PlaybackSource? source = null, PlaybackLaunchOrigin? launchOrigin = null, long? launchTimestamp = null)
    {
        _launchExperience.FinishImmediately();
        _afterPlayback?.Cancel();
        if (_dismissingPlayer && _player is not null) DismissPlayer(false, restoreWindow: false);
        else if (_player is not null && _playingSource?.FileLibrarySourceId is not null) DismissPlayer(false, restoreWindow: false);
        _playingMedia = media; _playingEpisode = media.EpisodeNumber ?? _model.SelectedEpisode; _playingSource = source;
        if (_player is not null) { _player.SetMedia(media, source); return; }
        StopPlayerOverlayTransition();
        _pendingVideoDimensions = null;
        if (_boundsBeforePlayback is null)
        {
            if (_windowBoundsAnimator.IsRestoring && _windowBoundsAnimator.TargetBounds is { } pendingRestore)
                _boundsBeforePlayback = pendingRestore;
            else if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Restored })
                _boundsBeforePlayback = new RectInt32(AppWindow.Position.X, AppWindow.Position.Y, AppWindow.Size.Width, AppWindow.Size.Height);
            _lastFittedBounds = null;
        }
        _windowBoundsAnimator.Cancel(notifyFinished: false);
        _focusBeforePlayback ??= Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(Root.XamlRoot) as Control;
        _presenterBeforePlayback ??= AppWindow.Presenter;
        var animationsEnabled = _uiSettings.AnimationsEnabled;
        var effectiveOrigin = launchOrigin ?? PlaybackLaunchOrigin.Dark;
        var useLaunchCurtain = animationsEnabled
            && Root.Visibility == Visibility.Visible
            && (effectiveOrigin.IsCardZoom || (!App.DemoMode && effectiveOrigin.HasArtwork));
        _player = new PlayerView(this, media, source, deferLoadingCurtain: useLaunchCurtain);
        _player.CloseRequested += Player_CloseRequested;
        _player.PlaybackEnded += Player_PlaybackEnded;
        _player.RetryRequested += Player_RetryRequested;
        _player.PlaybackFailed += Player_PlaybackFailed;
        _player.VideoDimensionsAvailable += Player_VideoDimensionsAvailable;
        _player.FirstFrameReady += Player_FirstFrameReady;
        _player.PreparationFailed += Player_PreparationFailed;
        PlayerHost.Children.Add(_player);
        PlayerHost.Visibility = Visibility.Visible;
        WindowRoot.RequestedTheme = ElementTheme.Dark;
        if (useLaunchCurtain)
        {
            PlayerHost.Opacity = 0;
            PlayerHost.IsHitTestVisible = false;
            Root.IsHitTestVisible = false;
            _launchCurtain.Begin(
                media.Title,
                effectiveOrigin,
                animationsEnabled,
                launchTimestamp ?? Stopwatch.GetTimestamp(),
                WindowRoot.ActualWidth,
                WindowRoot.ActualHeight);
            if (App.DemoMode) _launchCurtain.MarkPlaybackReady();
        }
        else
        {
            PlayerHost.IsHitTestVisible = true;
            WindowRoot.Background = new SolidColorBrush(Microsoft.UI.Colors.Black);
            // Retain the actual page tree: selection and scroll position survive playback.
            StartPlayerEnterTransition();
        }
        _lastTitleBarRegions = null;
        SetTitleBar(_player.DragRegion);
        SetCaptionTheme();
        UpdateAmbientActivity();
        _coreEvents.Stop();
    }

    private void RevealPlayerHostAfterLaunchCurtain()
    {
        if (_closing || _player is null) return;
        WindowRoot.Background = new SolidColorBrush(Microsoft.UI.Colors.Black);
        PlayerHost.Opacity = 1;
        PlayerHost.IsHitTestVisible = true;
        Root.Visibility = Visibility.Collapsed;
        Root.IsHitTestVisible = true;
    }

    private void OnLaunchCurtainDismissed()
    {
        if (_closing || _player is null) return;
        _player.Focus(FocusState.Programmatic);
        if (_pendingVideoDimensions is { } dimensions)
        {
            _pendingVideoDimensions = null;
            Player_VideoDimensionsAvailable(dimensions.Width, dimensions.Height);
        }
    }

    private void Player_FirstFrameReady(object? sender, EventArgs args)
    {
        if (!ReferenceEquals(sender, _player)) return;
        _launchCurtain.MarkPlaybackReady();
    }

    private void Player_PreparationFailed(object? sender, EventArgs args)
    {
        if (!ReferenceEquals(sender, _player)) return;
        _pendingVideoDimensions = null;
        if (_launchCurtain.IsActive)
        {
            _launchCurtain.DismissImmediately(revealPlayerHost: true);
            _player?.Focus(FocusState.Programmatic);
        }
    }

    private void Player_CloseRequested(object? sender, EventArgs args) => RequestDismissPlayer();

    private void RequestDismissPlayer()
    {
        if (_closing || _dismissingPlayer || _player is not { } player) return;
        if (!_uiSettings.AnimationsEnabled)
        {
            DismissPlayer(refresh: true);
            return;
        }

        if (_presenterBeforePlayback is { } presenter && AppWindow.Presenter != presenter)
            AppWindow.SetPresenter(presenter);

        if (_boundsBeforePlayback is not { } originalBounds
            || AppWindow.Presenter is not OverlappedPresenter { State: OverlappedPresenterState.Restored } restoredPresenter)
        {
            DismissPlayer(refresh: true);
            return;
        }

        var current = new RectInt32(AppWindow.Position.X, AppWindow.Position.Y, AppWindow.Size.Width, AppWindow.Size.Height);
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        var target = PlaybackWindowGeometry.ComputeRestoreBounds(current, originalBounds, _lastFittedBounds, area);
        if (current == target)
        {
            DismissPlayer(refresh: true);
            return;
        }

        // Mirror playback start: keep the paused video frame visible while the window smoothly
        // glides back to its browsing bounds, then dispose and fade out the black curtain.
        _dismissingPlayer = true;
        _playPrepare?.Cancel(); _playPrepare?.Dispose(); _playPrepare = null;
        player.BeginClosingTransition();
        var minWidth = Math.Min(current.Width, target.Width);
        var minHeight = Math.Min(current.Height, target.Height);
        if (restoredPresenter.PreferredMinimumWidth > minWidth) restoredPresenter.PreferredMinimumWidth = minWidth;
        if (restoredPresenter.PreferredMinimumHeight > minHeight) restoredPresenter.PreferredMinimumHeight = minHeight;
        _windowBoundsAnimator.AnimateTo(
            target,
            PlaybackCloseResizeDuration,
            animationsEnabled: true,
            isRestoring: true,
            onFinished: _ =>
            {
                if (_closing || !ReferenceEquals(_player, player)) return;
                DismissPlayer(refresh: true, restoreWindow: true, restoreBounds: false);
            });
    }

    private void DismissPlayer(bool refresh = true, bool restoreWindow = true, bool restoreBounds = true)
    {
        _dismissingPlayer = false;
        if (!refresh) _afterPlayback?.Cancel();
        _playPrepare?.Cancel(); _playPrepare?.Dispose(); _playPrepare = null;
        if (_player is not { } player) return;
        var playerWasVisible = PlayerHost.Opacity > 0.01 && Root.Visibility != Visibility.Visible;
        _pendingVideoDimensions = null;
        _launchCurtain.DismissImmediately();
        StopPlayerOverlayTransition();
        _windowBoundsAnimator.Cancel(notifyFinished: false);
        player.CloseRequested -= Player_CloseRequested;
        player.PlaybackEnded -= Player_PlaybackEnded;
        player.RetryRequested -= Player_RetryRequested;
        player.PlaybackFailed -= Player_PlaybackFailed;
        player.VideoDimensionsAvailable -= Player_VideoDimensionsAvailable;
        player.FirstFrameReady -= Player_FirstFrameReady;
        player.PreparationFailed -= Player_PreparationFailed;
        // Detach the swap chain and finish progress reporting before removing its XAML surface.
        try { player.Dispose(); }
        catch (Exception ex) { Notify("停止播放时发生错误：" + ex.Message); }
        _player = null;
        PlayerHost.Children.Clear();
        PlayerHost.Opacity = 1;
        PlayerHost.IsHitTestVisible = true;
        if (!restoreWindow) return;

        WindowRoot.Background = null;
        WindowRoot.RequestedTheme = Root.RequestedTheme;
        Root.Visibility = Visibility.Visible;
        Root.Opacity = 1;
        Root.IsHitTestVisible = true;
        var focusBefore = _focusBeforePlayback;
        var presenterBefore = _presenterBeforePlayback;
        var boundsBefore = _boundsBeforePlayback;
        var lastFitted = _lastFittedBounds;
        _focusBeforePlayback = null;
        _presenterBeforePlayback = null;
        _boundsBeforePlayback = null;
        _lastFittedBounds = null;
        if (!_closing)
        {
            if (presenterBefore is { } presenter && AppWindow.Presenter != presenter)
                AppWindow.SetPresenter(presenter);
            var animateRestore = refresh && _uiSettings.AnimationsEnabled;
            var deferRefresh = false;
            if (restoreBounds
                && boundsBefore is { } originalBounds
                && AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Restored } restoredPresenter)
            {
                var current = new RectInt32(AppWindow.Position.X, AppWindow.Position.Y, AppWindow.Size.Width, AppWindow.Size.Height);
                var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
                var target = PlaybackWindowGeometry.ComputeRestoreBounds(current, originalBounds, lastFitted, area);
                var minWidth = Math.Min(current.Width, target.Width);
                var minHeight = Math.Min(current.Height, target.Height);
                if (restoredPresenter.PreferredMinimumWidth > minWidth) restoredPresenter.PreferredMinimumWidth = minWidth;
                if (restoredPresenter.PreferredMinimumHeight > minHeight) restoredPresenter.PreferredMinimumHeight = minHeight;
                deferRefresh = refresh && animateRestore && current != target;
                _windowBoundsAnimator.AnimateTo(
                    target,
                    PlaybackRestoreResizeDuration,
                    animateRestore,
                    isRestoring: true,
                    onFinished: _ =>
                    {
                        FinalizeRestoredWindow();
                        if (deferRefresh && !_closing && _player is null) RefreshAfterPlayback();
                    });
            }
            else
            {
                FinalizeRestoredWindow();
            }
            _lastTitleBarRegions = null;
            SetTitleBar(TitleBar);
            SetCaptionTheme();
            StartPlayerExitTransition(animateRestore && playerWasVisible);
            Root.UpdateLayout();
            UpdateTitleBarRegions();
            focusBefore?.Focus(FocusState.Programmatic);
            UpdateAmbientActivity();
            if (!App.DemoMode) _coreEvents.Start();
            if (refresh && !deferRefresh) RefreshAfterPlayback();
        }
        else
        {
            PlayerHost.Visibility = Visibility.Collapsed;
            WindowRoot.Background = null;
            Root.Opacity = 1;
        }
    }

    private void StartPlayerEnterTransition()
    {
        StopPlayerOverlayTransition();
        if (!_uiSettings.AnimationsEnabled || Root.Visibility != Visibility.Visible)
        {
            PlayerHost.Opacity = 1;
            PlayerHost.IsHitTestVisible = true;
            Root.Opacity = 1;
            Root.IsHitTestVisible = true;
            Root.Visibility = Visibility.Collapsed;
            return;
        }

        Root.IsHitTestVisible = false;
        Root.Opacity = 1;
        PlayerHost.Opacity = 0;
        var animation = new DoubleAnimation
        {
            From = 0,
            To = 1,
            Duration = new Duration(PlaybackOverlayEnterDuration),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        Storyboard.SetTarget(animation, PlayerHost);
        Storyboard.SetTargetProperty(animation, "Opacity");
        var storyboard = new Storyboard();
        storyboard.Children.Add(animation);
        storyboard.Completed += (_, _) =>
        {
            if (ReferenceEquals(_playerOverlayStoryboard, storyboard))
                CompletePlayerOverlayTransition();
        };
        _playerOverlayStoryboard = storyboard;
        storyboard.Begin();
    }

    private void StartPlayerExitTransition(bool animate)
    {
        StopPlayerOverlayTransition();
        if (!animate)
        {
            PlayerHost.Visibility = Visibility.Collapsed;
            PlayerHost.Opacity = 1;
            PlayerHost.IsHitTestVisible = true;
            WindowRoot.Background = null;
            Root.Opacity = 1;
            Root.IsHitTestVisible = true;
            return;
        }

        PlayerHost.IsHitTestVisible = false;
        PlayerHost.Visibility = Visibility.Visible;
        PlayerHost.Opacity = 1;
        var animation = new DoubleAnimation
        {
            From = 1,
            To = 0,
            Duration = new Duration(PlaybackOverlayExitDuration),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        Storyboard.SetTarget(animation, PlayerHost);
        Storyboard.SetTargetProperty(animation, "Opacity");
        var storyboard = new Storyboard();
        storyboard.Children.Add(animation);
        storyboard.Completed += (_, _) =>
        {
            if (ReferenceEquals(_playerOverlayStoryboard, storyboard))
                CompletePlayerOverlayTransition();
        };
        _playerOverlayStoryboard = storyboard;
        storyboard.Begin();
    }

    private void StopPlayerOverlayTransition()
    {
        var storyboard = _playerOverlayStoryboard;
        _playerOverlayStoryboard = null;
        storyboard?.Stop();
    }

    private void CompletePlayerOverlayTransition()
    {
        StopPlayerOverlayTransition();
        PlayerHost.Opacity = 1;
        PlayerHost.IsHitTestVisible = true;
        Root.Opacity = 1;
        Root.IsHitTestVisible = true;
        if (_player is not null)
        {
            Root.Visibility = Visibility.Collapsed;
        }
        else
        {
            PlayerHost.Visibility = Visibility.Collapsed;
            WindowRoot.Background = null;
        }
    }

    private void FinalizeRestoredWindow()
    {
        if (_closing || _player is not null) return;
        ApplyBrowsingMinimumWindowSize();
        if (!App.DemoMode && AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Restored })
        {
            _restoredSize = AppWindow.Size;
            _restoredPosition = AppWindow.Position;
        }
        ScheduleTitleBarRegionsUpdate();
    }

    private void ApplyBrowsingMinimumWindowSize(OverlappedPresenter? presenter = null, double? knownScale = null)
    {
        if (_closing || _player is not null || _windowBoundsAnimator.IsAnimating) return;
        presenter ??= AppWindow.Presenter as OverlappedPresenter;
        if (presenter is not { State: OverlappedPresenterState.Restored }) return;
        double scale;
        if (knownScale is { } s && s > 0)
        {
            scale = s;
        }
        else
        {
            var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
            var dpi = hwnd != IntPtr.Zero ? GetDpiForWindow(hwnd) : 96;
            scale = dpi > 0 ? dpi / 96.0 : (Root.XamlRoot?.RasterizationScale ?? 1.0);
        }
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        var minWidth = Math.Min(area.Width, (int)Math.Round(1062 * scale));
        var minHeight = Math.Min(area.Height, (int)Math.Round(640 * scale));
        if (presenter.PreferredMinimumWidth != minWidth) presenter.PreferredMinimumWidth = minWidth;
        if (presenter.PreferredMinimumHeight != minHeight) presenter.PreferredMinimumHeight = minHeight;
    }

    private CancellationTokenSource? _afterPlayback;
    private async void RefreshAfterPlayback()
    {
        _afterPlayback?.Cancel(); _afterPlayback?.Dispose();
        _afterPlayback = new CancellationTokenSource();
        var token = _afterPlayback.Token;
        if (_closing || App.DemoMode || App.Core is not { } core) return;
        try
        {
            core.RefreshProgress();
            if (core.FileLibrary.ActiveId is { } fileId)
            {
                await core.FinishReports().WaitAsync(token);
                await core.FileLibrary.RefreshHome(fileId, token);
                if (_closing || _player is not null || core.FileLibrary.ActiveId != fileId) return;
                _cachedPages.Remove("library");
                await RefreshFilePlaybackPage();
                return;
            }
            if (core.Server is not { } server)
            {
                _model.SelectedMedia = core.LocalMedia.FirstOrDefault(x => x.Id == _model.SelectedMedia.Id) ?? _model.SelectedMedia;
                RefreshPlaybackPage(_model.Route); return;
            }
            ApplyPlaybackProgress(server);
            await core.FinishReports().WaitAsync(token);
            var repairs = core.FinishReportRepairs();
            var hasPendingRepairs = !repairs.IsCompleted;
            await RefreshServerAfterPlayback(server, token);
            if (hasPendingRepairs)
            {
                await repairs.WaitAsync(token);
                AppDiagnostics.Write("info", "迟到播放上报已收尾，重新同步首页和详情。");
                await RefreshServerAfterPlayback(server, token);
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (!_closing && !token.IsCancellationRequested) Notify("无法刷新观看状态：" + ex.Message); }
    }

    private void ApplyPlaybackProgress(MediaServer server)
    {
        server.RefreshCachedProgress();
        _model.SelectedMedia = server.ApplyProgress([_model.SelectedMedia])[0];
        if (_model.ServerItems is { } items) _model.ServerItems = server.ApplyProgress(items);
        if (_cachedPages.GetValueOrDefault("library") is DemoPages.LibraryPageView library) library.Refresh(_model);
        if (_model.Route == "library") RenderLibrary();
        else if (_model.Route is "home" or "detail" or "detail-info") RefreshPlaybackPage(_model.Route);
    }

    private async Task RefreshServerAfterPlayback(MediaServer server, CancellationToken token)
    {
        bool Current() => !_closing && !token.IsCancellationRequested && _player is null && ReferenceEquals(App.Core?.Server, server);
        if (!Current()) return;
        var media = _model.SelectedMedia;
        var generation = _loadGeneration;
        var detail = (_model.Route is "detail" or "detail-info") && media.SourceUri is null;
        var cacheRevision = server.CacheRevision;
        var trace = new DetailLoadTrace(media.Id, "after-playback");
        trace.Stage("start");
        async Task Home()
        {
            try { await server.Refresh(token); }
            catch (OperationCanceledException) { throw; }
            catch (Exception ex) { server.HomeRefreshFailed("刷新失败：" + ex.Message); AppDiagnostics.Write("warning", "播放后首页同步失败：" + ex.Message); }
            if (!Current()) return;
            ApplyPlaybackProgress(server);
            trace.Stage("home-refreshed");
            _ = VerifySupplementedResumeInBackground(server, token);
        }
        async Task Detail()
        {
            if (!detail) return;
            var refreshed = await server.Detail(media, token, media.SelectedSeasonId, cacheResult: false, includeSimilar: false);
            if (!Current() || generation != _loadGeneration || _model.SelectedMedia.Id != media.Id) return;
            refreshed = refreshed with { Similar = media.Similar };
            UpdateDetail(refreshed);
            trace.Stage("visible-server");
            await server.CacheDetail(media, refreshed, cacheRevision, media.SelectedSeasonId).WaitAsync(token);
            await RefreshDetailExtras(server, media, refreshed, cacheRevision, token, generation, trace, media.SelectedSeasonId);
        }
        await Task.WhenAll(Home(), Detail());
        if (Current()) ApplyPlaybackProgress(server);
    }
    private void RefreshPlaybackPage(string route)
    {
        if (route is "detail" or "detail-info" && _transitions.Content is DetailPageView detail && detail.CanRefresh(_model.SelectedMedia))
        {
            detail.Refresh(_model.SelectedMedia);
            foreach (var key in _cachedDetailPages.Keys.ToArray())
            {
                var cached = _cachedDetailPages[key];
                if (cached.Page is DetailPageView other && other.CanRefresh(_model.SelectedMedia))
                {
                    if (!ReferenceEquals(other, detail)) other.Refresh(_model.SelectedMedia);
                    _cachedDetailPages[key] = (cached.Page, _model.SelectedEpisode);
                }
            }
            _detailPageEpisode = _model.SelectedEpisode;
            PageTitle.Text = _model.SelectedMedia.Title;
            _ambient.Update();
            return;
        }
        static IEnumerable<ScrollViewer> Scrolls(DependencyObject parent)
        {
            if (parent is ScrollViewer scroll) yield return scroll;
            for (var i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
                foreach (var child in Scrolls(VisualTreeHelper.GetChild(parent, i))) yield return child;
        }
        var offsets = Scrolls(PageHost).Select(x => (x.HorizontalOffset, x.VerticalOffset)).ToArray();
        Navigate(route);
        PageHost.UpdateLayout();
        foreach (var (scroll, offset) in Scrolls(PageHost).Zip(offsets))
            scroll.ChangeView(offset.HorizontalOffset, offset.VerticalOffset, null, true);
    }
    private void SetTheme(bool dark)
    {
        Root.RequestedTheme = _model.ThemeMode switch { "dark" => ElementTheme.Dark, "light" => ElementTheme.Light, _ => ElementTheme.Default };
        WindowRoot.RequestedTheme = Root.RequestedTheme;
        _model.DarkTheme = Root.ActualTheme == ElementTheme.Dark;
        Controls.DemoUi.IsDark = _model.DarkTheme;
        SetCaptionTheme();
        DispatcherQueue.TryEnqueue(() => Navigate(_model.Route));
    }
    private void SetCaptionTheme()
    {
        if (_closing || AppWindow?.TitleBar is not { } caption) return;
        _model.DarkTheme = Root.ActualTheme == ElementTheme.Dark;
        Controls.DemoUi.IsDark = _model.DarkTheme;
        Root.Background = new SolidColorBrush(Controls.AmbientBackdropView.PageColor(_model.DarkTheme));
        Ambience.SetStyle(_model.DarkTheme, _model.Route == "detail-info");
        caption.BackgroundColor = Microsoft.UI.Colors.Transparent;
        caption.InactiveBackgroundColor = Microsoft.UI.Colors.Transparent;
        caption.ButtonBackgroundColor = Microsoft.UI.Colors.Transparent;
        caption.ButtonInactiveBackgroundColor = Microsoft.UI.Colors.Transparent;
        caption.ButtonForegroundColor = _player is not null || Root.ActualTheme == ElementTheme.Dark ? Microsoft.UI.Colors.White : Microsoft.UI.Colors.Black;
        caption.ButtonInactiveForegroundColor = _player is not null ? Microsoft.UI.Colors.LightGray : null;
        var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        if (hwnd != IntPtr.Zero)
        {
            var isDark = (_player is not null || _model.DarkTheme) ? 1 : 0;
            if (DwmSetWindowAttribute(hwnd, 20, ref isDark, sizeof(int)) != 0)
                DwmSetWindowAttribute(hwnd, 19, ref isDark, sizeof(int));
        }
    }
    private void Root_ActualThemeChanged(FrameworkElement sender, object args) => SetCaptionTheme();
    private void UpdateAmbientActivity()
    {
        _ambient.SetActivity(_active && !_closing && _player is null, _uiSettings.AnimationsEnabled);
        _transitions.SetAnimationsEnabled(_uiSettings.AnimationsEnabled);
    }
    private void AnimationsEnabledChanged(global::Windows.UI.ViewManagement.UISettings sender, object args) => DispatcherQueue.TryEnqueue(() =>
    {
        UpdateAmbientActivity();
        if (!_uiSettings.AnimationsEnabled)
        {
            if (!LaunchAnimationsEnabled()) _launchExperience.FinishImmediately();
            if (_windowBoundsAnimator.IsAnimating) _windowBoundsAnimator.Cancel(snapToTarget: true);
            _launchCurtain.SetAnimationsEnabled(false);
            CompletePlayerOverlayTransition();
        }
    });
    private void Notify(string message) { if (_closing) return; Notice.Visibility = Visibility.Visible; Notice.Message = message; Notice.IsOpen = true; }
    private void MainNavigation_SelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (!_navigating && args.SelectedItem is NavigationViewItem { Tag: string route }) Navigate(route);
    }
    private void UpdateNavigationAvatar() => Avatar.Source = MainNavigation.SelectedItem is NavigationViewItem { Tag: "home" }
        ? _avatarColor : (ImageSource?)_avatarGray ?? _avatarColor;

    private async Task LoadNavigationAvatar()
    {
        _avatarLoad?.Cancel(); _avatarLoad?.Dispose(); _avatarLoad = new CancellationTokenSource(); var token = _avatarLoad.Token;
        var server = App.Core?.Server;
        try
        {
            var path = !App.DemoMode && App.Core?.Server?.UserAvatarUrl is { } avatar
                ? await ImageDiskCache.Resolve(avatar, token)
                : Path.Combine(AppContext.BaseDirectory, "Assets", "Demo", "avatar-nav.png");
            if (_closing || token.IsCancellationRequested || server != App.Core?.Server) return;
            if (string.Equals(_loadedAvatarPath, path, StringComparison.OrdinalIgnoreCase) && _avatarGray is not null)
            {
                UpdateNavigationAvatar();
                return;
            }
            using var file = File.OpenRead(path);
            using var stream = file.AsRandomAccessStream();
            var decoder = await BitmapDecoder.CreateAsync(stream);
            // Crop to a square, then round the corners in the decoded pixels. ImageIcon
            // displays its source as a plain rectangle and has no corner-radius property.
            const uint edge = 54;
            var scale = (double)edge / Math.Min(decoder.PixelWidth, decoder.PixelHeight);
            var width = (uint)Math.Max(edge, Math.Round(decoder.PixelWidth * scale));
            var height = (uint)Math.Max(edge, Math.Round(decoder.PixelHeight * scale));
            var pixels = (await decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied,
                new BitmapTransform
                {
                    // BitmapTransform bounds are applied after scaling.
                    Bounds = new BitmapBounds
                    {
                        X = (width - edge) / 2,
                        Y = (height - edge) / 2,
                        Width = edge,
                        Height = edge
                    },
                    ScaledWidth = width,
                    ScaledHeight = height,
                    InterpolationMode = BitmapInterpolationMode.Fant
                },
                ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.ColorManageToSRgb)).DetachPixelData();
            ApplyRoundedAvatarCorners(pixels, (int)edge);
            if (_closing || token.IsCancellationRequested || server != App.Core?.Server) return;
            _avatarColor = CreateAvatarBitmap(pixels, (int)edge);
            _avatarGray = null;
            UpdateNavigationAvatar();

            for (var i = 0; i < pixels.Length; i += 4)
            {
                var luminance = (byte)((pixels[i + 2] * 77 + pixels[i + 1] * 150 + pixels[i] * 29 + 128) >> 8);
                pixels[i] = pixels[i + 1] = pixels[i + 2] = luminance;
            }
            if (_closing || token.IsCancellationRequested || server != App.Core?.Server) return;
            _avatarGray = CreateAvatarBitmap(pixels, (int)edge);
            _loadedAvatarPath = path;
            UpdateNavigationAvatar();
        }
        catch (Exception) { /* Keep the last avatar if an optional image decode is unavailable. */ }
    }

    private static WriteableBitmap CreateAvatarBitmap(byte[] pixels, int edge)
    {
        var bitmap = new WriteableBitmap(edge, edge);
        using (var buffer = bitmap.PixelBuffer.AsStream()) buffer.Write(pixels);
        bitmap.Invalidate();
        return bitmap;
    }

    private static void ApplyRoundedAvatarCorners(byte[] pixels, int edge)
    {
        var radius = edge * 0.22;
        for (var y = 0; y < edge; y++)
        for (var x = 0; x < edge; x++)
        {
            var px = x + 0.5;
            var py = y + 0.5;
            var nearestX = Math.Clamp(px, radius, edge - radius);
            var nearestY = Math.Clamp(py, radius, edge - radius);
            var dx = px - nearestX;
            var dy = py - nearestY;
            var coverage = Math.Clamp(radius + 0.5 - Math.Sqrt(dx * dx + dy * dy), 0, 1);
            if (coverage >= 1) continue;

            var offset = (y * edge + x) * 4;
            for (var channel = 0; channel < 4; channel++)
                pixels[offset + channel] = (byte)Math.Round(pixels[offset + channel] * coverage);
        }
    }
    private void GlobalSearch_QuerySubmitted(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs args)
    {
        if (!App.DemoMode && _searchSource != "library")
        {
            Navigate("viewing:" + _searchSource + ":" + (_searchSource == "bangumi" ? "q=" : "") + Uri.EscapeDataString(args.QueryText));
            return;
        }
        _model.Query = args.QueryText;
        if (_model.Route != "library") { _model.LibraryName = "全部媒体库"; _model.LibraryId = null; _model.Category = "全部"; }
        Navigate("library");
    }
    private void Refresh_Click(object sender, RoutedEventArgs e) { if (App.Core?.Server is not null || App.Core?.FileLibrary.ActiveId is not null) { if (_model.Route == "library") LoadLibrary(); else LoadHome(); } else { App.Core?.RefreshProgress(); Navigate(_model.Route); } if (App.DemoMode) Notify("示例片库已刷新。当前是离线前端演示。"); }
    private void ApplyIntegrationHeader()
    {
        var show = !App.DemoMode && _model.Route.StartsWith("viewing:");
        IntegrationHeaderLeading.Content = show ? _integrationPages.HeaderLeading : null;
        IntegrationHeaderTrailing.Content = show ? _integrationPages.HeaderTrailing : null;
        IntegrationHeaderLeading.Visibility = IntegrationHeaderLeading.Content is null ? Visibility.Collapsed : Visibility.Visible;
        IntegrationHeaderTrailing.Visibility = IntegrationHeaderTrailing.Content is null ? Visibility.Collapsed : Visibility.Visible;
        IntegrationSubtitle.Text = show ? _integrationPages.HeaderSubtitle ?? "" : "";
        IntegrationSubtitle.Visibility = IntegrationSubtitle.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (show && _integrationPages.HeaderTitle is { } title) PageTitle.Text = title;
        _ambient.Update(resourceArtwork: show ? _integrationPages.HeaderBackdrop : null);
        ScheduleTitleBarRegionsUpdate();
    }
    private void ViewingMenu_Opening(object sender, object e)
    {
        var menu = (MenuFlyout)sender; menu.Items.Clear(); var source = _integrationPages.ViewingMenu();
        foreach (var item in source.Items.ToArray()) { source.Items.Remove(item); menu.Items.Add(item); }
    }
    private async void ViewingRefresh_Click(object sender, RoutedEventArgs e)
    {
        ViewingRefreshButton.IsEnabled = false;
        try { if (App.DemoMode) Navigate("viewing"); else await _integrationPages.RefreshDashboard(); }
        finally { ViewingRefreshButton.IsEnabled = true; }
    }
    private void OnRootXamlChanged(XamlRoot sender, XamlRootChangedEventArgs args) => ScheduleTitleBarRegionsUpdate();
    private void ScheduleTitleBarRegionsUpdate()
    {
        if (_closing || _titleBarUpdateQueued) return;
        _titleBarUpdateQueued = true;
        if (!DispatcherQueue.TryEnqueue(() =>
        {
            _titleBarUpdateQueued = false;
            UpdateTitleBarRegions();
        }))
        {
            _titleBarUpdateQueued = false;
        }
    }
    private void UpdateTitleBarRegions()
    {
        if (_closing || Root.XamlRoot is not { } xamlRoot) return;
        if (_player is not null) { _player.UpdateWindowChrome(); return; }
        var scale = xamlRoot.RasterizationScale;
        if (AppWindow.Presenter is OverlappedPresenter presenter && presenter.State == OverlappedPresenterState.Restored)
            ApplyBrowsingMinimumWindowSize(presenter, scale);
        // AppWindow metrics are physical pixels; XAML layout uses logical pixels.
        // Keep content and native caption buttons on the same vertical center,
        // and reserve the real caption width across DPI and presenter changes.
        var titleBar = AppWindow.TitleBar;
        if (titleBar.Height > 0)
        {
            var rowHeight = titleBar.Height / scale;
            if (!(Math.Abs(TitleBarRow.Height.Value - rowHeight) <= 0.01)) TitleBarRow.Height = new GridLength(rowHeight);
        }
        if (!(Math.Abs(_pageLayout.HeaderHeight - TitleBarRow.Height.Value) <= 0.01))
            _pageLayout.HeaderHeight = TitleBarRow.Height.Value;
        // Match one native caption button: full title-bar height, no inset or
        // rounded hover surface. RightInset covers the three caption buttons.
        var backWidth = titleBar.RightInset > 0 ? titleBar.RightInset / (3 * scale) : 46;
        if (!(Math.Abs(BackButton.Width - backWidth) <= 0.01)) BackButton.Width = backWidth;
        if (!(Math.Abs(BackButton.Height - TitleBarRow.Height.Value) <= 0.01)) BackButton.Height = TitleBarRow.Height.Value;
        var targetMargin = new Thickness((BackButton.Visibility == Visibility.Visible ? 0 : 18) + titleBar.LeftInset / scale,
            0, 10 + titleBar.RightInset / scale, 0);
        if (!(Math.Abs(TitleBar.Margin.Left - targetMargin.Left) <= 0.01) || !(Math.Abs(TitleBar.Margin.Right - targetMargin.Right) <= 0.01))
            TitleBar.Margin = targetMargin;
        RectInt32 Bounds(FrameworkElement element)
        {
            var point = element.TransformToVisual(Root).TransformPoint(new global::Windows.Foundation.Point());
            return new RectInt32((int)(point.X * scale), (int)(point.Y * scale), (int)(element.ActualWidth * scale), (int)(element.ActualHeight * scale));
        }
        var availableHeaderWidth = Root.ActualWidth;
        if (IntegrationHeaderTrailing.Content is AutoSuggestBox search)
        {
            var searchW = availableHeaderWidth < 800 ? 170d : 280d;
            if (!(Math.Abs(search.Width - searchW) <= 0.01)) search.Width = searchW;
        }
        var globalSearchW = availableHeaderWidth < 1080 ? (availableHeaderWidth < 920 ? 160d : 200d) : 280d;
        if (!(Math.Abs(GlobalSearch.Width - globalSearchW) <= 0.01)) GlobalSearch.Width = globalSearchW;
        var pageTitleMax = availableHeaderWidth < 800 ? 160d : (availableHeaderWidth < 1000 ? 200d : 280d);
        if (!(Math.Abs(PageTitle.MaxWidth - pageTitleMax) <= 0.01)) PageTitle.MaxWidth = pageTitleMax;
        var accountMax = availableHeaderWidth < 1000 ? 180d : 260d;
        if (!(Math.Abs(AccountLabel.MaxWidth - accountMax) <= 0.01)) AccountLabel.MaxWidth = accountMax;
        if (!(Math.Abs(IntegrationSubtitle.MaxWidth - pageTitleMax) <= 0.01)) IntegrationSubtitle.MaxWidth = pageTitleMax;
        var regions = new FrameworkElement[] { NavGroup, BackButton, SortButton, ServerButton, HeaderActions, ViewingActions, IntegrationHeaderLeading, IntegrationHeaderTrailing }.Where(x => x.Visibility == Visibility.Visible && x.ActualWidth > 0).Select(Bounds).ToArray();
        if (_lastTitleBarRegions is null || !_lastTitleBarRegions.SequenceEqual(regions))
        {
            _lastTitleBarRegions = regions;
            InputNonClientPointerSource.GetForWindowId(AppWindow.Id).SetRegionRects(NonClientRegionKind.Passthrough, regions);
        }
    }
    private static bool IsMoviePilotContextRoute(string route) =>
        route.StartsWith("viewing:resources", StringComparison.Ordinal)
        || route == "viewing:downloads"
        || route.StartsWith("viewing:moviepilot:", StringComparison.Ordinal);
    private string BackRoute()
    {
        var route = _model.Route;
        if (route == "detail-info") return "detail";
        if (route == "detail") return _detailOrigin;
        if (route.StartsWith("settings:", StringComparison.Ordinal)) return "settings";
        if (IsMoviePilotContextRoute(route)) return _moviePilotOrigins.GetValueOrDefault(route, "viewing:moviepilot");
        if (route.StartsWith("viewing:", StringComparison.Ordinal)) return "viewing";
        return "home";
    }
    private void Back_Click(object sender, RoutedEventArgs e) => Navigate(BackRoute());
    private void GlobalSearch_TextChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs e)
    {
        if (_navigating || _model.Route is not ("library" or "home") || _searchSource != "library" || e.Reason != AutoSuggestionBoxTextChangeReason.UserInput) return;
        _model.Query = GlobalSearch.Text;
        if (_model.Route == "home") { if (string.IsNullOrWhiteSpace(_model.Query)) return; _model.LibraryId = null; _model.LibraryName = "全部媒体库"; _model.Category = "全部"; Navigate("library"); return; }
        if (App.Core?.Server is not null || App.Core?.FileLibrary.ActiveId is not null) { LoadLibrary(debounce: true); return; }
        RenderLibrary();
    }
    private void UpdateSearchSource()
    {
        SearchSourceButton.Content = _searchSource switch { "bangumi" => "Bangumi", "moviepilot" => "MoviePilot", _ => "媒体库" };
        GlobalSearch.PlaceholderText = _searchSource switch { "bangumi" => "搜索 Bangumi 动画", "moviepilot" => "搜索 MoviePilot 媒体", _ => _model.Route == "library" ? "搜索本库" : "搜索全部媒体库" };
        AutomationProperties.SetName(GlobalSearch, GlobalSearch.PlaceholderText);
    }
    private void SearchSources_Opening(object sender, object e)
    {
        var menu = (MenuFlyout)sender; menu.Items.Clear();
        foreach (var (key, title, enabled) in new[] { ("library", "媒体库", true), ("bangumi", "Bangumi", !App.DemoMode && _model.BangumiEnabled), ("moviepilot", "MoviePilot", !App.DemoMode && _model.MoviePilotEnabled) })
        {
            if (!enabled) continue;
            var item = new RadioMenuFlyoutItem { Text = title, IsChecked = _searchSource == key, GroupName = "SearchSource" };
            item.Click += (_, _) => { _searchSource = key; UpdateSearchSource(); };
            menu.Items.Add(item);
        }
    }
    private void SortMenu_Opening(object sender, object e)
    {
        var menu = (MenuFlyout)sender;
        menu.Items.Clear();
        var settings = _model.LibrarySort;
        foreach (var field in LibrarySort.Options(_model.LibraryCollectionType).Where(x => App.Core?.FileLibrary.ActiveId is null || x is not ("random" or "runtime")))
        {
            var glyph = field switch { "name" => "\uE8D2", "dateAdded" => "\uE81C", "year" => "\uE787",
                "rating" => "\uE734", "runtime" => "\uE916", _ => "\uE8B1" };
            AddChoice(LibrarySort.Label(field), glyph, "LibrarySortField", settings.Field == field,
                () => settings with { Field = field, Ascending = field == "name" });
        }
        if (settings.Field != "random")
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            AddChoice("升序", "\uE74A", "LibrarySortDirection", settings.Ascending, () => settings with { Ascending = true });
            AddChoice("降序", "\uE74B", "LibrarySortDirection", !settings.Ascending, () => settings with { Ascending = false });
        }
        menu.Items.Add(new MenuFlyoutSeparator());
        foreach (var state in new[] { "all", "watched", "unwatched" })
        {
            var glyph = state switch { "watched" => "\uE930", "unwatched" => "\uEA3A", _ => "\uE80A" };
            AddChoice(LibrarySort.WatchLabel(state), glyph, "LibraryWatchState", settings.WatchState == state,
                () => settings with { WatchState = state });
        }

        void AddChoice(string label, string glyph, string group, bool selected, Func<LibrarySortSettings> change)
        {
            var item = new RadioMenuFlyoutItem { Text = label, Icon = new FontIcon { Glyph = glyph }, GroupName = group, IsChecked = selected };
            item.Click += (_, _) =>
            {
                if (selected) return;
                try { _model.LibrarySort = change(); }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { Notify("无法保存媒体库排序：" + ex.Message); }
                Navigate("library");
            };
            menu.Items.Add(item);
        }
    }
    private async void OpenFile_Click(object sender, RoutedEventArgs e) => await OpenLocalFile();
    private async void OpenFileButton_Click(SplitButton sender, SplitButtonClickEventArgs args) => await OpenLocalFile();
    private async Task OpenLocalFile()
    {
        var picker = new global::Windows.Storage.Pickers.FileOpenPicker();
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
        picker.FileTypeFilter.Add("*");
        try
        {
            var file = await picker.PickSingleFileAsync();
            if (file is not null)
                OpenSource(file.Path);
        }
        catch (Exception ex) { Notify("无法打开文件选择器：" + ex.Message); }
    }
    private async void OpenLink_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var input = new TextBox { PlaceholderText = "https://…、file:///… 或本地文件路径", MinWidth = 340 };
            var access = new PasswordBox { Header = "AccessToken（可选）" };
            var fields = new StackPanel { Spacing = 12, Children = { input, access } };
            var dialog = new ContentDialog { XamlRoot = Root.XamlRoot, Title = "打开直连链接", Content = fields,
                PrimaryButtonText = "打开", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Primary, RequestedTheme = Root.RequestedTheme };
            if (await ShowDialogAsync(dialog) != ContentDialogResult.Primary) return;
            OpenSource(input.Text.Trim().Trim('"'), access.Password);
        }
        catch (Exception ex) { Notify("无法打开直连链接：" + ex.Message); }
    }
    private void Server_Click(object sender, RoutedEventArgs e) => Navigate("settings:媒体来源");
    private void UpdateServerLabel()
    {
        AccountLabel.Text = App.Core?.FileLibrary is { ActiveId: not null } files ? files.ActiveSource?.DisplayName ?? "文件媒体库" : App.Core?.Server is { } server
            ? $"{server.Profile.UserName ?? server.Profile.DisplayName} · {server.Profile.DisplayKind} {server.Profile.ServerVersion}"
            : "连接服务器 · Jellyfin / Emby";
        ToolTipService.SetToolTip(ServerButton, App.Core?.Server?.Profile.BaseUrl ?? "连接或管理媒体服务器");
    }
    private (CancellationToken Token, long Generation) BeginLoad()
    {
        _load?.Cancel(); _load?.Dispose(); _load = new CancellationTokenSource(); return (_load.Token, ++_loadGeneration);
    }
    private async void LoadHome()
    {
        if (App.Core?.FileLibrary.ActiveId is not null) { await LoadFileHome(); return; }
        if (App.Core?.Server is not { } server) return;
        var (token, generation) = BeginLoad();
        _model.HomeLoading = true; RefreshHomePage();
        try
        {
            if (server.HomeUpdatedAt is null && await server.RestoreHome(token))
            {
                if (generation != _loadGeneration) return;
                _model.ServerItems = server.Latest; RefreshHomePage();
            }
            await server.Refresh(token); if (generation != _loadGeneration) return; _model.ServerItems = server.Latest; _cachedPages.Clear(); UpdateServerLabel(); await LoadNavigationAvatar(); _ambient.Update(true);
            _ = VerifySupplementedResumeInBackground(server, token);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (generation == _loadGeneration) { server.HomeRefreshFailed("刷新失败：" + ex.Message); Notify(server.HomeWarning!); } }
        finally { if (generation == _loadGeneration) { _model.HomeLoading = false; RefreshHomePage(); _launchExperience.HomeReady(); } }
    }
    private async Task VerifySupplementedResumeInBackground(MediaServer server, CancellationToken token)
    {
        if (server.LastSupplementedResumeIds.Length == 0) return;
        try
        {
            var purged = await server.VerifySupplementedResume(token);
            if (purged.Length > 0 && !_closing && ReferenceEquals(App.Core?.Server, server))
                RefreshHomePage();
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { AppDiagnostics.Write("debug", "校验本地补回续播条目失败：" + ex.Message); }
    }
    private void RefreshHomePage() { if (_model.Route == "home") _transitions.Show(_pages.Home(), PageTransitionKind.None); }
    private string? _libraryQueryKey;
    private async void LoadLibrary(bool append = false, bool debounce = false)
    {
        if (App.Core?.FileLibrary.ActiveId is not null) { await LoadFileLibrary(append, debounce); return; }
        if (App.Core?.Server is not { } server) return;
        if (append && (_model.LibraryLoading || !_model.LibraryHasMore)) return;
        var libraryId = _model.LibraryId; var query = _model.Query; var sort = _model.LibrarySort;
        var cacheRevision = server.CacheRevision;
        var key = server.Profile.Id + ":" + libraryId + ":" + query + ":" + sort;
        if (append && key != _libraryQueryKey) return;
        var (token, generation) = BeginLoad();
        if (!append)
        {
            if (key != _libraryQueryKey) { _model.ServerItems = []; _model.LibraryNextIndex = 0; _model.LibraryHasMore = false; _model.LibraryTotalCount = null; }
            _libraryQueryKey = key; _model.LibraryCacheNotice = null;
        }
        _model.LibraryLoading = true; _model.LibraryError = null;
        RenderLibrary();
        try
        {
            if (!append && await server.CachedBrowse(libraryId, query, sort, token) is { } cached)
            {
                if (generation != _loadGeneration || _model.Route != "library") return;
                _model.ServerItems = cached.Value.Items; _model.LibraryTotalCount = cached.Value.TotalCount;
                _model.LibraryNextIndex = cached.Value.NextIndex; _model.LibraryHasMore = cached.Value.HasMore;
                _model.LibraryCacheNotice = $"缓存更新于 {cached.SavedAt.LocalDateTime:g}";
                RenderLibrary();
            }
            if (!append && debounce) await Task.Delay(350, token);
            var page = await server.BrowsePage(libraryId, query, sort, append ? _model.LibraryNextIndex : 0, token);
            if (generation != _loadGeneration || _model.Route != "library") return;
            _model.ServerItems = (append ? (_model.ServerItems ?? []).Concat(page.Items) : page.Items).DistinctBy(x => x.Id).ToArray();
            _model.LibraryNextIndex = page.NextIndex; _model.LibraryHasMore = page.HasMore; _model.LibraryTotalCount = page.TotalCount;
            _model.LibraryCacheNotice = null;
            // A first-page snapshot restores the viewport quickly without
            // serializing the entire accumulated library on every append.
            if (!append) await server.CacheBrowse(libraryId, query, sort, page, cacheRevision);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (generation == _loadGeneration) _model.LibraryError = "加载失败：" + ex.Message; }
        finally { if (generation == _loadGeneration) { _model.LibraryLoading = false; RenderLibrary(); } }
    }
    private void RenderLibrary()
    {
        if (_model.Route != "library") return;
        if (_transitions.Content is DemoPages.LibraryPageView activeLibrary)
        {
            activeLibrary.Refresh(_model);
            return;
        }
        var offsets = FindVisual<ScrollViewer>(PageHost)?.VerticalOffset ?? 0;
        _transitions.Show(_pages.Library(), PageTransitionKind.None); PageHost.UpdateLayout();
        FindVisual<ScrollViewer>(PageHost)?.ChangeView(null, offsets, null, true);
    }
    private static T? FindVisual<T>(DependencyObject parent) where T : DependencyObject
    {
        if (parent is T result) return result;
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++) if (FindVisual<T>(VisualTreeHelper.GetChild(parent, i)) is { } child) return child;
        return null;
    }
    private async void LoadSeason(string seasonId)
    {
        if (_model.SelectedMedia.FileSourceId is not null) { await OpenFileDetail(_model.SelectedMedia, seasonId); return; }
        if (App.Core?.Server is not { } server) return;
        _model.SeasonSelection[server.Profile.Id + ":" + _model.SelectedMedia.Id + ":" + _model.SelectedMedia.SelectedSeasonId] = _model.SelectedEpisode;
        var (token, generation) = BeginLoad();
        var detailInput = _model.SelectedMedia;
        var cacheRevision = server.CacheRevision;
        var trace = new DetailLoadTrace(detailInput.Id, "season");
        trace.Stage("start");
        _model.PendingSeasonId = seasonId; _model.EpisodesLoading = true; _model.EpisodeError = null;
        RefreshPlaybackPage(_model.Route);
        var refreshOnFinally = true;
        try
        {
            if (seasonId.StartsWith("tmdb:", StringComparison.Ordinal) && int.TryParse(seasonId[5..], out var tmdbSeasonNumber))
            {
                var synthetic = detailInput with { SelectedSeasonId = seasonId, SeasonNumber = tmdbSeasonNumber, EpisodeNumber = null, EpisodeLabel = null, Episodes = [] };
                var enriched = await EnrichDetail(synthetic, server, token);
                if (generation != _loadGeneration || _closing) return;
                if (enriched.DetailWarning is { } warning)
                {
                    trace.Stage("tmdb-failed");
                    _model.EpisodeError = warning;
                    return;
                }
                enriched = enriched with { Similar = detailInput.Similar };
                _model.EpisodesLoading = false;
                refreshOnFinally = false;
                var rememberedTmdb = _model.SeasonSelection.TryGetValue(server.Profile.Id + ":" + enriched.Id + ":" + seasonId, out var savedTmdb)
                    && enriched.Episodes?.Any(x => x.Number == savedTmdb && x.Available) == true ? savedTmdb : enriched.InitialEpisodeNumber;
                UpdateDetail(enriched, rememberedTmdb);
                trace.Stage("visible-tmdb");
                await server.CacheDetail(detailInput, enriched, cacheRevision, seasonId).WaitAsync(token);
                return;
            }
            var media = await server.Detail(detailInput, token, seasonId, cacheResult: false, includeSimilar: false);
            if (generation != _loadGeneration || _closing) return;
            media = media with { Similar = detailInput.Similar };
            _model.EpisodesLoading = false;
            refreshOnFinally = false;
            var remembered = _model.SeasonSelection.TryGetValue(server.Profile.Id + ":" + media.Id + ":" + seasonId, out var saved)
                && media.Episodes?.Any(x => x.Number == saved && x.Available) == true ? saved : media.InitialEpisodeNumber;
            UpdateDetail(media, remembered);
            trace.Stage("visible-server");
            await server.CacheDetail(detailInput, media, cacheRevision, seasonId).WaitAsync(token);
            await RefreshDetailExtras(server, detailInput, media, cacheRevision, token, generation, trace, seasonId);
        }
        catch (OperationCanceledException) { trace.Stage("cancelled"); }
        catch (Exception ex)
        {
            trace.Stage("failed");
            if (generation == _loadGeneration && !_closing) _model.EpisodeError = "加载分季失败：" + ex.Message;
        }
        finally
        {
            if (generation == _loadGeneration && !_closing)
            {
                _model.EpisodesLoading = false;
                if (refreshOnFinally || _model.EpisodeError is not null) RefreshPlaybackPage(_model.Route);
            }
        }
    }
    private void ConnectServer()
    {
        if (_closing) return;
        try { App.EnsureCore(); }
        catch (Exception ex) { Notify("无法加载播放核心：" + ex.Message); return; }
        Navigate("settings:连接服务器");
    }
    private UIElement ServerConnectionPage()
    {
        var initial = _loginProfile; _loginProfile = null;
        return new ServerConnectionView(App.Core!, async server =>
        {
            if (_closing) return;
            await ActivateServer(server, refreshHome: false);
            Notify($"已连接 {server.Profile.DisplayName}，读取到 {server.Libraries.Count} 个媒体库。" + (server.HomeWarning is { } warning ? " " + warning : ""));
        }, () =>
        {
            _localPlayerMode = true; Navigate("home");
        }, initial, () => Navigate("settings:媒体来源"));
    }
    private void DisconnectServer()
    {
        _switchServer?.Cancel(); _networkDebounce?.Cancel(); _avatarLoad?.Cancel(); _loadedAvatarPath = null;
        try
        {
            DismissPlayer(false); App.Core?.DisconnectServer(); BeginLoad(); _model.LibraryId = null; _model.ServerItems = null; _model.Watched.Clear(); _model.SeasonSelection.Clear(); _cachedPages.Clear(); ClearDetailPages(); _libraryQueryKey = null; UpdateServerLabel(); Navigate("home"); Notify("已断开服务器连接。可以连接其它服务器，或打开本地文件。");
        }
        catch (Exception ex) { Notify("断开连接失败：" + ex.Message); }
    }
    private void OpenSource(string source, string? accessToken = null)
    {
        _playPrepare?.Cancel();
        try
        {
            if (Uri.TryCreate(source, UriKind.Absolute, out var fileUri) && fileUri.IsFile) source = fileUri.LocalPath;
            if (App.DemoMode) { Play(DemoCatalog.Movies[0] with { Title = Path.GetFileNameWithoutExtension(source), Progress = 0 }); return; }
            var remote = Uri.TryCreate(source, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https";
            if (!remote && !File.Exists(source)) throw new FileNotFoundException("文件不存在", source);
            source = remote ? uri!.AbsoluteUri : Path.GetFullPath(source);
            var id = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(source)));
            var title = remote ? Path.GetFileName(Uri.UnescapeDataString(uri!.AbsolutePath)) : Path.GetFileNameWithoutExtension(source);
            var media = new DemoMedia(id, string.IsNullOrWhiteSpace(title) ? "直连媒体" : title, "", "", remote ? "网络媒体" : "本地文件", "", "", DurationSeconds: 0, SourceUri: source);
            App.Core?.Remember(media);
            if (remote && !string.IsNullOrWhiteSpace(accessToken)) PresentPlayer(media, new PlaybackSource(id, media.Title, source,
                HttpHeaders: new Dictionary<string, string> { ["X-Emby-Token"] = accessToken }));
            else Play(media);
        }
        catch (Exception ex) { Notify("无法打开媒体：" + ex.Message); }
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);

    [System.Runtime.InteropServices.DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int pvAttribute, int cbAttribute);

    private void RestoreWindowPlacement()
    {
        var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        var dpi = hwnd != IntPtr.Zero ? GetDpiForWindow(hwnd) : 96;
        var scale = dpi > 0 ? dpi / 96.0 : (Root.XamlRoot?.RasterizationScale ?? 1.0);

        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        int minWidth = Math.Min(area.Width, (int)Math.Round(1062 * scale));
        int minHeight = Math.Min(area.Height, (int)Math.Round(640 * scale));

        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = minWidth;
            presenter.PreferredMinimumHeight = minHeight;
        }

        if (App.DemoMode)
        {
            AppWindow.ResizeClient(new SizeInt32((int)Math.Round(1130 * scale), (int)Math.Round(700 * scale)));
            return;
        }

        var prefs = WindowPreferences.Load(AppPaths.DataDirectory);
        int defaultWidth = Math.Min(area.Width, (int)Math.Round(1280 * scale));
        int defaultHeight = Math.Min(area.Height, (int)Math.Round(800 * scale));

        int targetWidth = prefs.Width ?? Math.Clamp(defaultWidth, minWidth, Math.Max(minWidth, (int)(area.Width * 0.85)));
        int targetHeight = prefs.Height ?? Math.Clamp(defaultHeight, minHeight, Math.Max(minHeight, (int)(area.Height * 0.85)));

        targetWidth = Math.Clamp(targetWidth, minWidth, Math.Max(minWidth, area.Width));
        targetHeight = Math.Clamp(targetHeight, minHeight, Math.Max(minHeight, area.Height));

        bool positionRestored = false;
        if (prefs.X is { } x && prefs.Y is { } y)
        {
            var targetRect = new RectInt32(x, y, targetWidth, targetHeight);
            var display = DisplayArea.GetFromRect(targetRect, DisplayAreaFallback.None);
            if (display is not null)
            {
                var work = display.WorkArea;
                var clampedX = Math.Clamp(x, work.X, Math.Max(work.X, work.X + work.Width - 120));
                var clampedY = Math.Clamp(y, work.Y, Math.Max(work.Y, work.Y + work.Height - 80));
                AppWindow.MoveAndResize(new RectInt32(clampedX, clampedY, targetWidth, targetHeight));
                _restoredPosition = new PointInt32(clampedX, clampedY);
                positionRestored = true;
            }
        }

        if (!positionRestored)
        {
            AppWindow.Resize(new SizeInt32(targetWidth, targetHeight));
            _restoredPosition = AppWindow.Position;
        }

        _restoredSize = new SizeInt32(targetWidth, targetHeight);

        if (prefs.IsMaximized && AppWindow.Presenter is OverlappedPresenter overlapped)
        {
            overlapped.Maximize();
        }
    }

    private void OnWindowPlacementChanged()
    {
        if (App.DemoMode || _closing || _player is not null || _windowBoundsAnimator.IsAnimating) return;
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Restored })
        {
            _restoredSize = AppWindow.Size;
            _restoredPosition = AppWindow.Position;
        }
        _windowSaveTimer.Stop();
        _windowSaveTimer.Start();
    }

    private void SaveWindowPlacement()
    {
        if (App.DemoMode) return;
        var isMaximized = AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Maximized };
        var width = _restoredSize?.Width ?? AppWindow.Size.Width;
        var height = _restoredSize?.Height ?? AppWindow.Size.Height;
        var x = _restoredPosition?.X ?? AppWindow.Position.X;
        var y = _restoredPosition?.Y ?? AppWindow.Position.Y;
        new WindowPreferences(width, height, x, y, isMaximized).Save(AppPaths.DataDirectory);
    }
}
