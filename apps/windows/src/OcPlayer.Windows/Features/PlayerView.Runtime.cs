using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Services;
using Windows.Media;
using Windows.System;

namespace OcPlayer.Windows;

public sealed partial class PlayerView
{
    private OverlappedPresenter? _captionPresenter;
    private bool _captionBorder, _captionTitleBar;
    private double _captionHeight, _captionLeftInset, _captionRightInset;
    private PlaybackSystemSession? _systemSession;
    private bool _muted, _restoringPreferences, _preparing, _fastForward, _rightDown, _pointerHidden, _windowActive = true;
    private bool _externalLaunchCurtain, _loadingChromeRevealed;
    private long _preparationStartedTimestamp;
    private Storyboard? _loadingChromeStoryboard, _loadingDismissStoryboard;
    private readonly global::Windows.UI.ViewManagement.UISettings _runtimeUiSettings = new();
    private double _rightPressedAt, _bufferingAt = -1, _bufferShownAt, _lastSystemUpdate = -1, _stallPosition, _stallSince, _lastAccessibilityCheck, _lastPointerCheck;
    private bool _stallReported, _screenReader;
    private Func<bool> _readScreenReader = ReadScreenReaderState;
    private readonly DispatcherTimer _preferenceSave = new() { Interval = TimeSpan.FromMilliseconds(350) };
    private Border _loadingLayer = null!, _fastForwardBadge = null!;
    private StackPanel _loadingChrome = null!;
    private TextBlock _loadingTitle = null!;
    private ProgressRing _loadingRing = null!, _bufferingRing = null!;
    private PlayerPointerController? _pointerController;
    private NativePoint? _lastPointerScreen;
    private DateTime _lastPointerActivity = DateTime.UtcNow;
    private nint _windowHwnd;
    public event EventHandler? PlaybackEnded;
    public event EventHandler? RetryRequested;
    public event Action<PlaybackFailure>? PlaybackFailed;
    public event Action<uint, uint>? VideoDimensionsAvailable;
    public event EventHandler? FirstFrameReady;
    public event EventHandler? PreparationFailed;
    public double PositionSeconds => _session?.PositionSeconds ?? Timeline.Value;

    private void InitializeRuntime()
    {
        _windowHwnd = WinRT.Interop.WindowNative.GetWindowHandle(_window);
        _pointerController = new PlayerPointerController(DispatcherQueue);
        var foreground = GetForegroundWindow();
        _windowActive = foreground == IntPtr.Zero || foreground == _windowHwnd || GetAncestor(foreground, 2) == _windowHwnd;
        SnapshotPointerScreen();
        _pointerInside = IsPointerInsideWindow();
        _restoringPreferences = true;
        var preferences = !_demoMode && App.Core is { } core ? PlaybackPreferences.Load(core.DataDirectory) : new();
        _rate = preferences.Rate; _muted = preferences.Muted; Volume.Value = preferences.Volume * 100;
        _restoringPreferences = false;
        _preferenceSave.Tick += (_, _) => FlushPlaybackPreferences();
        var loading = new StackPanel { Spacing = 18, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, MaxWidth = 480, Opacity = 0, IsHitTestVisible = false };
        _loadingChrome = loading;
        _loadingRing = new ProgressRing { IsActive = false, Width = 42, Height = 42 };
        loading.Children.Add(_loadingRing);
        _loadingTitle = new TextBlock { TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, FontSize = 20 };
        loading.Children.Add(_loadingTitle);
        var cancel = new Button { Content = "取消准备", HorizontalAlignment = HorizontalAlignment.Center };
        cancel.Click += (_, _) => { CancelPreparation(); RequestClose(); };
        loading.Children.Add(cancel);
        _loadingLayer = new Border { Child = loading, Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(230, 0, 0, 0)), Visibility = Visibility.Collapsed };
        PlayerRoot.Children.Add(_loadingLayer);
        _bufferingRing = new ProgressRing { IsActive = false, Width = 48, Height = 48, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, Visibility = Visibility.Collapsed, IsHitTestVisible = false };
        PlayerRoot.Children.Add(_bufferingRing);
        _fastForwardBadge = new Border { Child = new TextBlock { Text = "2× 快进", FontSize = 18 }, Padding = new Thickness(14, 8, 14, 8), CornerRadius = new CornerRadius(8), Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(180, 0, 0, 0)), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 76, 0, 0), Visibility = Visibility.Collapsed, IsHitTestVisible = false };
        PlayerRoot.Children.Add(_fastForwardBadge);
        var retry = new Button { Content = "重试" };
        retry.Click += (_, _) => { if (RetryRequested is not null) RetryRequested.Invoke(this, EventArgs.Empty); else RetryPlayback(); };
        PlaybackError.ActionButton = retry;
        PreviewKeyDown += PlayerKeyDown;
        PreviewKeyUp += PlayerKeyUp;
        LostFocus += (_, _) => { if (!IsKeyboardFocusWithin()) EndFastForward(); };
        _window.Activated += RuntimeWindowActivated;
        RuntimeSettings.Changed += RuntimeSettingsChanged;
        if (!_demoMode)
        {
            try
            {
                _systemSession = new PlaybackSystemSession(_window);
                _systemSession.Command += command =>
                {
                    switch (command)
                    {
                        case SystemMediaTransportControlsButton.Play: SetPlaying(true); break;
                        case SystemMediaTransportControlsButton.Pause: SetPlaying(false); break;
                        case SystemMediaTransportControlsButton.Stop: SetPlaying(false); break;
                        case SystemMediaTransportControlsButton.FastForward: Seek(10); break;
                        case SystemMediaTransportControlsButton.Rewind: Seek(-10); break;
                        case SystemMediaTransportControlsButton.Next: Seek(10); break;
                        case SystemMediaTransportControlsButton.Previous: Seek(-10); break;
                    }
                };
                _systemSession.Seek += seconds => Run(() => SetPosition(seconds));
                _systemSession.Rate += rate => SetRate(Math.Clamp(rate, .5, 2));
            }
            catch (Exception ex) { System.Diagnostics.Trace.WriteLine($"System media session: {ex.GetType().Name}"); }
        }
        InitializeSkipPrompts();
        UpdateVolumeIcon();
    }

    private bool IsKeyboardFocusWithin()
    {
        var focus = FocusManager.GetFocusedElement(XamlRoot) as DependencyObject;
        while (focus is not null) { if (ReferenceEquals(focus, this)) return true; focus = VisualTreeHelper.GetParent(focus); }
        return false;
    }
    private void RuntimeWindowActivated(object sender, WindowActivatedEventArgs args)
    {
        _windowActive = args.WindowActivationState != WindowActivationState.Deactivated;
        if (!_windowActive) { EndFastForward(); SetPointerHidden(false); }
        UpdatePlaybackClock();
    }
    private void PlayerKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (_closed || _closing || _menuOpen || FocusManager.GetFocusedElement(XamlRoot) is TextBox or PasswordBox) return;
        var key = args.Key;
        if (key == VirtualKey.Right)
        {
            if (!_rightDown) { _rightDown = true; _rightPressedAt = _time.Elapsed.TotalSeconds; KeepRenderingActive(); }
            args.Handled = true; return;
        }
        Action? action = key switch
        {
            VirtualKey.Space or VirtualKey.Enter => () => SetPlaying(!_playing),
            VirtualKey.Left or VirtualKey.J => () => Seek(-10), VirtualKey.L => () => Seek(10),
            VirtualKey.Up => () => Volume.Value = Math.Min(100, Volume.Value + 10),
            VirtualKey.Down => () => Volume.Value = Math.Max(0, Volume.Value - 10),
            VirtualKey.F => ToggleFullscreen, VirtualKey.M => ToggleMute,
            VirtualKey.Escape => () => { if (DateTime.UtcNow < _ignoreEscapeUntil) return; if (_window.AppWindow.Presenter.Kind == Microsoft.UI.Windowing.AppWindowPresenterKind.FullScreen) ToggleFullscreen(); else RequestClose(); }, _ => null
        };
        if (action is null) return;
        args.Handled = true;
        if (args.KeyStatus.WasKeyDown && key is VirtualKey.Space or VirtualKey.Enter or VirtualKey.F or VirtualKey.M or VirtualKey.Escape) return;
        action();
    }
    private void PlayerKeyUp(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key != VirtualKey.Right || !_rightDown) return;
        var tap = !_fastForward;
        EndFastForward(); if (tap) Seek(10);
        args.Handled = true;
    }
    private void EndFastForward()
    {
        _rightDown = false;
        if (!_fastForward) return;
        _fastForward = false;
        Run(() => _session?.SetRate(_rate));
        _fastForwardBadge.Visibility = Visibility.Collapsed;
    }
    private void StopLoadingAnimations()
    {
        var chrome = _loadingChromeStoryboard;
        _loadingChromeStoryboard = null;
        chrome?.Stop();
        var dismiss = _loadingDismissStoryboard;
        _loadingDismissStoryboard = null;
        dismiss?.Stop();
    }

    private void SetLoadingVisible(bool visible, bool immediate = false)
    {
        StopLoadingAnimations();
        if (visible)
        {
            _loadingChromeRevealed = false;
            _loadingLayer.Opacity = 1;
            _loadingLayer.IsHitTestVisible = true;
            _loadingLayer.Visibility = Visibility.Visible;
            _loadingChrome.Opacity = 0;
            _loadingChrome.IsHitTestVisible = false;
            _loadingRing.IsActive = false;
            return;
        }

        _loadingRing.IsActive = false;
        _loadingChrome.IsHitTestVisible = false;
        _loadingLayer.IsHitTestVisible = false;
        if (immediate || !_runtimeUiSettings.AnimationsEnabled || _loadingLayer.Visibility != Visibility.Visible)
        {
            _loadingLayer.Visibility = Visibility.Collapsed;
            _loadingLayer.Opacity = 1;
            _loadingChrome.Opacity = 0;
            _loadingChromeRevealed = false;
            return;
        }

        var fade = new DoubleAnimation
        {
            From = _loadingLayer.Opacity,
            To = 0,
            Duration = new Duration(PlaybackLaunchTiming.CurtainDismissDuration),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        Storyboard.SetTarget(fade, _loadingLayer);
        Storyboard.SetTargetProperty(fade, "Opacity");
        var storyboard = new Storyboard();
        storyboard.Children.Add(fade);
        storyboard.Completed += (_, _) =>
        {
            if (!ReferenceEquals(_loadingDismissStoryboard, storyboard)) return;
            _loadingDismissStoryboard = null;
            _loadingLayer.Visibility = Visibility.Collapsed;
            _loadingLayer.Opacity = 1;
            _loadingChrome.Opacity = 0;
            _loadingChromeRevealed = false;
        };
        _loadingDismissStoryboard = storyboard;
        storyboard.Begin();
    }

    private void RevealLoadingChrome()
    {
        if (_loadingChromeRevealed || !_preparing || _externalLaunchCurtain) return;
        _loadingChromeRevealed = true;
        _loadingChrome.IsHitTestVisible = true;
        _loadingRing.IsActive = true;
        if (!_runtimeUiSettings.AnimationsEnabled)
        {
            _loadingChrome.Opacity = 1;
            return;
        }

        var chrome = _loadingChromeStoryboard;
        _loadingChromeStoryboard = null;
        chrome?.Stop();
        var fade = new DoubleAnimation
        {
            From = _loadingChrome.Opacity,
            To = 1,
            Duration = new Duration(PlaybackLaunchTiming.SpinnerRevealDuration),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        Storyboard.SetTarget(fade, _loadingChrome);
        Storyboard.SetTargetProperty(fade, "Opacity");
        var storyboard = new Storyboard();
        storyboard.Children.Add(fade);
        _loadingChromeStoryboard = storyboard;
        storyboard.Begin();
    }

    private void SchedulePlaybackPreferences() { if (!_restoringPreferences) { _preferenceSave.Stop(); _preferenceSave.Start(); } }
    private void FlushPlaybackPreferences()
    {
        _preferenceSave.Stop();
        if (_demoMode || App.Core is not { } core) return;
        try { (PlaybackPreferences.Load(core.DataDirectory) with { Rate = _rate, Volume = Volume.Value / 100, Muted = _muted }).Save(core.DataDirectory); }
        catch (Exception ex) { System.Diagnostics.Trace.WriteLine($"Playback preferences: {ex.GetType().Name}"); }
    }
    public void ShowPreparation(string title)
    {
        if (_session is { Ready: true }) Run(() => _session.Stop());
        _playing = false; _systemSession?.SetAwake(false);
        _preparing = true;
        _preparationStartedTimestamp = Stopwatch.GetTimestamp();
        _loadingTitle.Text = "正在准备播放\n" + title;
        if (_externalLaunchCurtain) SetLoadingVisible(false, immediate: true);
        else SetLoadingVisible(true);
        PlaybackError.IsOpen = false; _bufferingAt = -1;
        KeepRenderingActive();
    }
    public void ShowPreparationFailure(string message) => ShowError(message);
    public void CancelPreparation() { _preparing = false; _externalLaunchCurtain = false; SetLoadingVisible(false, immediate: true); Run(() => _session?.Stop()); UpdatePlaybackClock(); }
    public void RetryPlayback(PlaybackSource? source = null)
    {
        if (_closed) return;
        source ??= _source is { } previous ? previous with { ResumeSeconds = PositionSeconds } : null;
        SetMedia(_media, source);
    }
    private void OnNativeEnded() { var generation = _mediaGeneration; DispatcherQueue.TryEnqueue(() => { if (!_closed && generation == _mediaGeneration) PlaybackEnded?.Invoke(this, EventArgs.Empty); }); }
    private void OnNativeFailure(PlaybackFailure failure) { var generation = _mediaGeneration; DispatcherQueue.TryEnqueue(() => { if (!_closed && generation == _mediaGeneration) PlaybackFailed?.Invoke(failure); }); }
    private void OnNativeDimensions(uint width, uint height) { var generation = _mediaGeneration; DispatcherQueue.TryEnqueue(() => { if (!_closed && generation == _mediaGeneration) VideoDimensionsAvailable?.Invoke(width, height); }); }
    private void RuntimeSettingsChanged(RuntimePreferences preferences) => DispatcherQueue.TryEnqueue(() => { if (!_closed) Run(() => ApplyRuntimeSettings(preferences)); });
    private void ApplyRuntimeSettings(RuntimePreferences preferences)
    {
        if (_session is null) return;
        _session.HttpReadAheadBytes = (long)preferences.NetworkBufferMiB * 1024 * 1024;
        _session.HttpBackBufferBytes = (long)preferences.BackBufferMiB * 1024 * 1024;
        _session.UserAgent = preferences.EffectiveUserAgent;
        _session.SetUpscaler(preferences.QualityEnhancement switch { "artcnn-f16" => 1, "artcnn-f32" => 2, "artcnn-f16-denoise" => 3, _ => 0 });
        ApplySubtitleStyle(preferences);
        ApplyPreferredSubtitle(true);
    }
    private void TickRuntime(double seconds, bool updateHud = true, bool renderOverlay = true)
    {
        if (renderOverlay && (!_renderingSubscribed || seconds - _lastPointerCheck >= .09))
        {
            _lastPointerCheck = seconds;
            PollPointerState();
        }
        if (_rightDown && !_fastForward && seconds - _rightPressedAt >= .35)
        { _fastForward = true; Run(() => _session?.SetRate(2)); _fastForwardBadge.Visibility = Visibility.Visible; }
        var buffering = _session?.Buffering == true && _session?.Playing == true;
        if (buffering || _bufferingRing.IsActive || _preparing || updateHud)
        {
            if (buffering && _bufferingAt < 0) _bufferingAt = seconds;
            if (!buffering) _bufferingAt = -1;
            var showBuffer = !_preparing && buffering && seconds - _bufferingAt >= .4;
            if (showBuffer && _bufferingRing.Visibility != Visibility.Visible) _bufferShownAt = seconds;
            var wantBuffer = showBuffer || _bufferingRing.IsActive && seconds - _bufferShownAt < .25;
            if (wantBuffer != _bufferingRing.IsActive)
            {
                _bufferingRing.Visibility = wantBuffer ? Visibility.Visible : Visibility.Collapsed;
                _bufferingRing.IsActive = wantBuffer;
            }
            if (_preparing && !_externalLaunchCurtain && !_loadingChromeRevealed
                && PlaybackLaunchTiming.ShouldRevealSpinner(Stopwatch.GetElapsedTime(_preparationStartedTimestamp)))
            {
                RevealLoadingChrome();
            }
            if (_preparing && _session is { Ready: true } && (_session.HasFirstFrame || _session.VideoWidth == 0 && !HasVideoTrack()))
            {
                _preparing = false;
                _lastInteraction = DateTime.UtcNow;
                var hadExternal = _externalLaunchCurtain;
                _externalLaunchCurtain = false;
                if (!hadExternal) SetLoadingVisible(false);
                FirstFrameReady?.Invoke(this, EventArgs.Empty);
            }
        }
        if (seconds - _lastAccessibilityCheck >= 2)
        { _lastAccessibilityCheck = seconds; _screenReader = _readScreenReader(); }
        if (seconds - _lastSystemUpdate >= .5)
        {
            _lastSystemUpdate = seconds;
            try { _systemSession?.Update(MediaTitle.Text, EpisodeTitle.Text, PositionSeconds, _session?.DurationSeconds ?? 0, _fastForward ? 2 : _rate, _playing && !PlaybackError.IsOpen, buffering); } catch { }
            Run(() => ApplyPreferredSubtitle());
            DetectStall(seconds);
        }
        if (updateHud && renderOverlay)
        {
            UpdatePointerVisibility();
            TickSkipPrompt();
        }
    }

    private void SnapshotPointerScreen()
    {
        if (GetCursorPos(out var pointer)) _lastPointerScreen = pointer;
    }

    private static bool HasPointerMoved(NativePoint previous, NativePoint current) =>
        Math.Abs(current.X - previous.X) >= 2 || Math.Abs(current.Y - previous.Y) >= 2;

    private void HandlePointerMoved(NativePoint current)
    {
        _pointerInside = true;
        if (_pointerController?.ShouldIgnoreSyntheticMove(current.X, current.Y) == true)
        {
            _lastPointerScreen = current;
            return;
        }
        if (_lastPointerScreen is { } previous && !HasPointerMoved(previous, current)) return;
        _lastPointerScreen = current;
        _lastPointerActivity = DateTime.UtcNow;
        SetPointerHidden(false);
        if (!_userHidden) ShowHud();
    }

    private void PollPointerState()
    {
        if (_windowHwnd == 0) return;
        if (!TryGetPointerInWindow(out var pointer))
        {
            if (_pointerInside) PointerLeftPlayer();
            return;
        }
        if (IsHitTestVisible && IsWindowActive())
        {
            if (!_pointerInside)
            {
                _pointerInside = true;
                _lastPointerScreen = pointer;
                _lastPointerActivity = DateTime.UtcNow;
                SetPointerHidden(false);
                if (!_userHidden) ShowHud();
            }
            else if (_lastPointerScreen is null)
            {
                _lastPointerScreen = pointer;
            }
            else if (HasPointerMoved(_lastPointerScreen.Value, pointer))
            {
                HandlePointerMoved(pointer);
            }
        }
    }

    private void UpdatePointerVisibility()
    {
        if (_closed) return;
        var active = IsWindowActive();
        var cursorIdle = !_userHidden || DateTime.UtcNow - _lastPointerActivity > TimeSpan.FromSeconds(3);
        var hidePointer = !_hudVisibility.IsVisible && !_menuOpen && _pointerInside && active && cursorIdle;
        SetPointerHidden(hidePointer);
        if (_pointerHidden) _pointerController?.EnforceHiddenIfNeeded(PlayerRoot.XamlRoot);
    }

    private void SetPointerHidden(bool hide)
    {
        var applyNative = hide && IsHitTestVisible && IsWindowActive() && _pointerInside;
        if (hide == _pointerHidden && (_pointerController?.IsNativeActive ?? false) == applyNative) return;
        _pointerHidden = hide;
        var cursor = hide ? _pointerController?.HiddenCursor : _pointerController?.NormalCursor;
        ProtectedCursor = cursor;
        PlayerRoot.Cursor = cursor;
        VideoGestures.Cursor = cursor;
        _pointerController?.SetHidden(hide, applyNative, PlayerRoot.XamlRoot);
    }

    private bool IsWindowForeground()
    {
        if (_windowHwnd == 0) return false;
        var foreground = GetForegroundWindow();
        return foreground == _windowHwnd || (foreground != IntPtr.Zero && GetAncestor(foreground, 2) == _windowHwnd);
    }

    private bool IsWindowActive()
    {
        if (_windowActive) return true;
        if (IsWindowForeground()) { _windowActive = true; return true; }
        return false;
    }

    private bool TryGetPointerInWindow(out NativePoint pointer)
    {
        pointer = default;
        if (_windowHwnd == 0 || !GetCursorPos(out pointer) || !GetWindowRect(_windowHwnd, out var bounds)) return false;
        if (pointer.X < bounds.Left || pointer.X >= bounds.Right || pointer.Y < bounds.Top || pointer.Y >= bounds.Bottom) return false;
        if (IsWindowForeground()) return true;
        var hit = WindowFromPoint(pointer);
        if (hit != IntPtr.Zero && hit != _windowHwnd)
        {
            var root = GetAncestor(hit, 2);
            if (root != _windowHwnd && GetWindow(hit, 4) != _windowHwnd && GetWindow(root, 4) != _windowHwnd)
                return false;
        }
        return true;
    }

    private bool IsPointerInsideWindow() => _windowHwnd == 0 || TryGetPointerInWindow(out _);

    private void PointerLeftPlayer()
    {
        _pointerInside = false; _lastPointerScreen = null; _lastPointerFallback = null;
        SetPointerHidden(false);
        if (!_menuOpen && !_scrubbing && !HasControlFocus() && !_screenReader && _session?.Buffering != true)
            HideHud(userHidden: false);
    }

    private void SetNativeCaptionButtonsVisible(bool visible)
    {
        if (_window.AppWindow.Presenter is not OverlappedPresenter presenter) return;
        if (!ReferenceEquals(_captionPresenter, presenter))
        {
            RestoreWindowChrome();
            _captionPresenter = presenter;
            _captionBorder = presenter.HasBorder;
            _captionTitleBar = presenter.HasTitleBar;
        }
        // WinUI owns the extended caption buttons; HWND style flags alone do not
        // remove their rendered surface. Let its presenter hide the title bar.
        var showTitleBar = visible && _captionTitleBar;
        if (presenter.HasTitleBar != showTitleBar || presenter.HasBorder != _captionBorder)
            presenter.SetBorderAndTitleBar(_captionBorder, showTitleBar);
    }

    private void RestoreWindowChrome()
    {
        if (_captionPresenter is not { } presenter) return;
        if (presenter.HasBorder != _captionBorder || presenter.HasTitleBar != _captionTitleBar)
            presenter.SetBorderAndTitleBar(_captionBorder, _captionTitleBar);
    }
    private double StatsNumber(string key) => _session?.Stats is { ValueKind: System.Text.Json.JsonValueKind.Object } stats && stats.TryGetProperty(key, out var v) && v.TryGetDouble(out var n) ? n : 0;
    private bool HasVideoTrack() => _session?.Tracks is { ValueKind: System.Text.Json.JsonValueKind.Array } tracks
        && tracks.EnumerateArray().Any(t => t.TryGetProperty("kind", out var k) && k.TryGetInt32(out var kind) && kind == 0);
    private void DetectStall(double seconds)
    {
        var eligible = _session is { Ready: true, Playing: true, Buffering: false } && !_scrubbing;
        if (!eligible || Math.Abs(PositionSeconds - _stallPosition) > .05)
        {
            if (_stallReported) LogPlaybackDiagnostic("stall recovered");
            _stallReported = false; _stallSince = seconds; _stallPosition = PositionSeconds; return;
        }
        if (!_stallReported && seconds - _stallSince >= 8) { _stallReported = true; LogPlaybackDiagnostic("stall: position unchanged for 8 seconds while playing without buffering"); }
    }
    private void LogPlaybackDiagnostic(string text)
    {
        AppDiagnostics.Write(text.StartsWith("stall:", StringComparison.Ordinal) ? "warning" : "info", $"{text}; position={PositionSeconds:0.00}");
    }
    private void DisposeRuntime()
    {
        StopLoadingAnimations();
        EndFastForward(); FlushPlaybackPreferences();
        RuntimeSettings.Changed -= RuntimeSettingsChanged;
        _window.Activated -= RuntimeWindowActivated;
        try { _systemSession?.Dispose(); } catch (Exception ex) { AppDiagnostics.Write("warning", "释放系统媒体会话失败：" + ex.Message); }
        _systemSession = null;
        _pointerHidden = false;
        ProtectedCursor = null;
        PlayerRoot.Cursor = null;
        VideoGestures.Cursor = null;
        _pointerController?.Dispose();
        _pointerController = null;
        DisposeSkipPrompts();
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct NativePoint { public int X; public int Y; }
    [StructLayout(LayoutKind.Sequential)]
    private struct NativeRect { public int Left; public int Top; public int Right; public int Bottom; }
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorPos(out NativePoint point);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetWindowRect(IntPtr window, out NativeRect rect);
    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    private static extern IntPtr WindowFromPoint(NativePoint point);
    [DllImport("user32.dll")]
    private static extern IntPtr GetAncestor(IntPtr window, uint flags);
    [DllImport("user32.dll")]
    private static extern IntPtr GetWindow(IntPtr window, uint command);
    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)] private static extern bool SystemParametersInfo(uint action, uint parameter, [MarshalAs(UnmanagedType.Bool)] out bool value, uint flags);
    private static bool ReadScreenReaderState() => SystemParametersInfo(0x0046, 0, out var active, 0) && active;
}
