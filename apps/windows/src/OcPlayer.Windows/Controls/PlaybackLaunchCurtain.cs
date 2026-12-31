using System.Diagnostics;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using OcPlayer.Windows.Services;
using global::Windows.System;

namespace OcPlayer.Windows.Controls;

internal sealed class PlaybackLaunchCurtain : Grid, IDisposable
{
    private readonly Border _scrim;
    private readonly Grid _artworkHost;
    private readonly ScaleTransform _cardScale;
    private readonly Border _cardFrame;
    private readonly Border _dimOverlay;
    private readonly StackPanel _chrome;
    private readonly ProgressRing _ring;
    private readonly TextBlock _title;

    private PlaybackLaunchOrigin _origin = PlaybackLaunchOrigin.Dark;
    private LaunchRect _sourceRect;
    private double _sourceCornerRadius;
    private double _fallbackWidth;
    private double _fallbackHeight;
    private bool _animationsEnabled;
    private bool _isCardZoom;
    private bool _animatingEntry;
    private bool _playerHostRevealed;
    private bool _playbackReady;
    private bool _chromeRevealed;
    private bool _dismissing;
    private bool _renderingSubscribed;
    private bool _disposed;
    private long _startedTimestamp;
    private long _entryStartedTimestamp;
    private TimeSpan _minimumHold;
    private Storyboard? _chromeStoryboard;
    private Storyboard? _dismissStoryboard;

    public bool IsActive { get; private set; }
    public bool IsDismissing => _dismissing;
    public bool IsBlockingWindowFit => IsActive && _isCardZoom;

    public event EventHandler? PlayerHostRevealRequested;
    public event EventHandler? Dismissed;
    public event EventHandler? CancelRequested;

    public PlaybackLaunchCurtain()
    {
        Visibility = Visibility.Collapsed;
        IsHitTestVisible = false;
        RequestedTheme = ElementTheme.Dark;
        Background = new SolidColorBrush(Colors.Transparent);
        IsTabStop = true;
        UseSystemFocusVisuals = false;

        _scrim = new Border
        {
            Background = new SolidColorBrush(Colors.Black),
            Opacity = 0
        };
        Children.Add(_scrim);

        _artworkHost = new Grid();
        _cardScale = new ScaleTransform { ScaleX = 1, ScaleY = 1 };
        _cardFrame = new Border
        {
            Background = new SolidColorBrush(Colors.Black),
            Child = _artworkHost,
            RenderTransformOrigin = new global::Windows.Foundation.Point(0.5, 0.5),
            RenderTransform = _cardScale
        };
        Children.Add(_cardFrame);

        _dimOverlay = new Border
        {
            Background = new SolidColorBrush(Colors.Black),
            Opacity = 0,
            IsHitTestVisible = false
        };
        Children.Add(_dimOverlay);

        _chrome = new StackPanel
        {
            Spacing = 18,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            MaxWidth = 480,
            Opacity = 0,
            IsHitTestVisible = false
        };
        _ring = new ProgressRing { IsActive = false, Width = 42, Height = 42 };
        _title = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            TextAlignment = TextAlignment.Center,
            FontSize = 20,
            Foreground = new SolidColorBrush(Colors.White)
        };
        var cancel = new Button
        {
            Content = "取消准备",
            HorizontalAlignment = HorizontalAlignment.Center
        };
        cancel.Click += (_, _) => CancelRequested?.Invoke(this, EventArgs.Empty);
        _chrome.Children.Add(_ring);
        _chrome.Children.Add(_title);
        _chrome.Children.Add(cancel);
        Children.Add(_chrome);

        PreviewKeyDown += OnPreviewKeyDown;
    }

    public void Begin(
        string title,
        PlaybackLaunchOrigin origin,
        bool animationsEnabled,
        long startedTimestamp,
        double containerWidth,
        double containerHeight)
    {
        if (_disposed) return;
        ResetInternal();

        _origin = origin;
        _animationsEnabled = animationsEnabled;
        _startedTimestamp = startedTimestamp;
        _fallbackWidth = Math.Max(1, containerWidth);
        _fallbackHeight = Math.Max(1, containerHeight);
        _isCardZoom = animationsEnabled && origin.IsCardZoom && origin.SourceRect is not null;
        _minimumHold = PlaybackLaunchTiming.MinimumHold(origin, animationsEnabled);

        _title.Text = "正在准备播放\n" + title;
        PopulateArtwork(origin);

        Opacity = 1;
        Visibility = Visibility.Visible;
        IsHitTestVisible = true;
        IsActive = true;
        _playerHostRevealed = false;
        _playbackReady = false;
        _chromeRevealed = false;
        _dismissing = false;
        _chrome.Opacity = 0;
        _chrome.IsHitTestVisible = false;
        _ring.IsActive = false;

        if (_isCardZoom && origin.SourceRect is { } rect)
        {
            _sourceRect = rect;
            _sourceCornerRadius = origin.CornerRadius;
            _cardFrame.HorizontalAlignment = HorizontalAlignment.Left;
            _cardFrame.VerticalAlignment = VerticalAlignment.Top;
            _cardFrame.Width = rect.Width;
            _cardFrame.Height = rect.Height;
            _cardFrame.Margin = new Thickness(rect.X, rect.Y, 0, 0);
            _cardFrame.CornerRadius = new CornerRadius(_sourceCornerRadius);
            _cardScale.ScaleX = 1;
            _cardScale.ScaleY = 1;
            _scrim.Opacity = 0;
            _dimOverlay.Opacity = 0;
            _animatingEntry = true;
            _entryStartedTimestamp = Stopwatch.GetTimestamp();
        }
        else
        {
            SnapCardToFullBounds();
            _dimOverlay.Opacity = origin.HasArtwork ? 0.28 : 0;
            if (animationsEnabled && origin.HasArtwork)
            {
                _scrim.Opacity = 0;
                _cardScale.ScaleX = PlaybackLaunchTiming.BackdropInitialScale;
                _cardScale.ScaleY = PlaybackLaunchTiming.BackdropInitialScale;
                _animatingEntry = true;
                _entryStartedTimestamp = Stopwatch.GetTimestamp();
            }
            else
            {
                _scrim.Opacity = 1;
                _cardScale.ScaleX = 1;
                _cardScale.ScaleY = 1;
                _animatingEntry = false;
                EnsurePlayerHostRevealed();
            }
        }

        SubscribeRendering();
        if (!Focus(FocusState.Programmatic))
        {
            DispatcherQueue?.TryEnqueue(() =>
            {
                if (!_disposed && IsActive && !_dismissing)
                    Focus(FocusState.Programmatic);
            });
        }
    }

    public void SetAnimationsEnabled(bool enabled)
    {
        if (_disposed) return;
        _animationsEnabled = enabled;
        if (enabled || !IsActive) return;

        _minimumHold = TimeSpan.Zero;
        _isCardZoom = false;
        if (_dismissing || _playbackReady)
        {
            EnsurePlayerHostRevealed();
            FinishDismiss();
            return;
        }

        if (_animatingEntry)
        {
            _animatingEntry = false;
            SnapCardToFullBounds();
            _cardScale.ScaleX = 1;
            _cardScale.ScaleY = 1;
            _scrim.Opacity = 1;
            EnsurePlayerHostRevealed();
        }
        if (_chromeRevealed)
        {
            StopChromeStoryboard();
            _chrome.Opacity = 1;
            _dimOverlay.Opacity = _origin.HasArtwork ? 0.52 : 0.0;
        }
    }

    public bool TryHandleEscape()
    {
        if (_disposed || !IsActive || _dismissing) return false;
        CancelRequested?.Invoke(this, EventArgs.Empty);
        return true;
    }

    public void UpdateTitle(string title)
    {
        if (IsActive) _title.Text = "正在准备播放\n" + title;
    }

    public void MarkPlaybackReady()
    {
        if (_disposed || !IsActive || _dismissing || _playbackReady) return;
        _playbackReady = true;
        var elapsed = Stopwatch.GetElapsedTime(_startedTimestamp);
        if (elapsed >= _minimumHold)
        {
            UnsubscribeRendering();
            EnsurePlayerHostRevealed();
            StartCurtainFadeOut();
        }
        else
        {
            SubscribeRendering();
        }
    }

    public void DismissImmediately(bool revealPlayerHost = false)
    {
        if (!IsActive) return;
        if (revealPlayerHost) EnsurePlayerHostRevealed();
        ResetInternal();
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        PreviewKeyDown -= OnPreviewKeyDown;
        ResetInternal();
    }

    private void OnPreviewKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (!IsActive || _dismissing || args.Key != VirtualKey.Escape) return;
        args.Handled = true;
        CancelRequested?.Invoke(this, EventArgs.Empty);
    }

    private void PopulateArtwork(PlaybackLaunchOrigin origin)
    {
        _artworkHost.Children.Clear();
        if (origin.PreviewImage is ImageSource preview)
        {
            _artworkHost.Children.Add(new Image
            {
                Source = preview,
                Stretch = Stretch.UniformToFill
            });
        }
        if (!string.IsNullOrWhiteSpace(origin.ArtworkPath))
        {
            _artworkHost.Children.Add(DemoUi.Image(origin.ArtworkPath, Stretch.UniformToFill));
        }
    }

    private void OnRendering(object? sender, object args)
    {
        if (_disposed || !IsActive || _dismissing)
        {
            UnsubscribeRendering();
            return;
        }

        var launchElapsed = Stopwatch.GetElapsedTime(_startedTimestamp);
        if (_animatingEntry)
        {
            var entryElapsed = Stopwatch.GetElapsedTime(_entryStartedTimestamp);
            var duration = _isCardZoom
                ? PlaybackLaunchTiming.CardZoomDuration
                : PlaybackLaunchTiming.BackdropSettleDuration;
            var t = Math.Clamp(entryElapsed.TotalMilliseconds / duration.TotalMilliseconds, 0.0, 1.0);
            var eased = PlaybackLaunchTiming.EaseOutQuart(t);

            if (_isCardZoom)
            {
                var width = ActualWidth > 0 ? ActualWidth : _fallbackWidth;
                var height = ActualHeight > 0 ? ActualHeight : _fallbackHeight;
                var current = PlaybackLaunchTiming.InterpolateRect(
                    _sourceRect,
                    new LaunchRect(0, 0, width, height),
                    eased);
                _cardFrame.Width = current.Width;
                _cardFrame.Height = current.Height;
                _cardFrame.Margin = new Thickness(current.X, current.Y, 0, 0);
                _cardFrame.CornerRadius = new CornerRadius(_sourceCornerRadius * (1.0 - eased));
                _scrim.Opacity = Math.Clamp(eased * 1.15, 0.0, 1.0);
            }
            else
            {
                var scale = PlaybackLaunchTiming.BackdropInitialScale
                    + (1.0 - PlaybackLaunchTiming.BackdropInitialScale) * eased;
                _cardScale.ScaleX = scale;
                _cardScale.ScaleY = scale;
                _scrim.Opacity = Math.Clamp(eased * 1.2, 0.0, 1.0);
            }

            if (t >= 1.0)
            {
                _animatingEntry = false;
                SnapCardToFullBounds();
                _cardScale.ScaleX = 1;
                _cardScale.ScaleY = 1;
                _scrim.Opacity = 1;
                EnsurePlayerHostRevealed();
            }
        }

        if (_playbackReady && launchElapsed >= _minimumHold)
        {
            UnsubscribeRendering();
            EnsurePlayerHostRevealed();
            StartCurtainFadeOut();
            return;
        }

        if (!_playbackReady && !_chromeRevealed && PlaybackLaunchTiming.ShouldRevealSpinner(launchElapsed))
        {
            RevealLoadingChrome();
        }

        if (!_animatingEntry && _chromeRevealed && !_playbackReady)
        {
            UnsubscribeRendering();
        }
    }

    private void SnapCardToFullBounds()
    {
        _cardFrame.HorizontalAlignment = HorizontalAlignment.Stretch;
        _cardFrame.VerticalAlignment = VerticalAlignment.Stretch;
        _cardFrame.Width = double.NaN;
        _cardFrame.Height = double.NaN;
        _cardFrame.Margin = new Thickness(0);
        _cardFrame.CornerRadius = new CornerRadius(0);
    }

    private void EnsurePlayerHostRevealed()
    {
        if (_playerHostRevealed) return;
        _playerHostRevealed = true;
        PlayerHostRevealRequested?.Invoke(this, EventArgs.Empty);
    }

    private void RevealLoadingChrome()
    {
        if (_chromeRevealed || _dismissing) return;
        _chromeRevealed = true;
        _chrome.IsHitTestVisible = true;
        _ring.IsActive = true;

        var targetDim = _origin.HasArtwork ? 0.52 : 0.0;
        if (!_animationsEnabled)
        {
            _chrome.Opacity = 1;
            _dimOverlay.Opacity = targetDim;
            return;
        }

        StopChromeStoryboard();
        var storyboard = new Storyboard();
        var chromeFade = new DoubleAnimation
        {
            From = _chrome.Opacity,
            To = 1,
            Duration = new Duration(PlaybackLaunchTiming.SpinnerRevealDuration),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        Storyboard.SetTarget(chromeFade, _chrome);
        Storyboard.SetTargetProperty(chromeFade, "Opacity");
        storyboard.Children.Add(chromeFade);

        if (targetDim > _dimOverlay.Opacity)
        {
            var dimFade = new DoubleAnimation
            {
                From = _dimOverlay.Opacity,
                To = targetDim,
                Duration = new Duration(PlaybackLaunchTiming.SpinnerRevealDuration),
                EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
            };
            Storyboard.SetTarget(dimFade, _dimOverlay);
            Storyboard.SetTargetProperty(dimFade, "Opacity");
            storyboard.Children.Add(dimFade);
        }

        _chromeStoryboard = storyboard;
        storyboard.Begin();
    }

    private void StartCurtainFadeOut()
    {
        if (_dismissing) return;
        _dismissing = true;
        _animatingEntry = false;
        SnapCardToFullBounds();
        _cardScale.ScaleX = 1;
        _cardScale.ScaleY = 1;
        _scrim.Opacity = 1;
        IsHitTestVisible = false;
        _ring.IsActive = false;
        StopChromeStoryboard();

        if (!_animationsEnabled)
        {
            FinishDismiss();
            return;
        }

        StopDismissStoryboard();
        var fade = new DoubleAnimation
        {
            From = Opacity,
            To = 0,
            Duration = new Duration(PlaybackLaunchTiming.CurtainDismissDuration),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        Storyboard.SetTarget(fade, this);
        Storyboard.SetTargetProperty(fade, "Opacity");
        var storyboard = new Storyboard();
        storyboard.Children.Add(fade);
        storyboard.Completed += (_, _) =>
        {
            if (ReferenceEquals(_dismissStoryboard, storyboard))
                FinishDismiss();
        };
        _dismissStoryboard = storyboard;
        storyboard.Begin();
    }

    private void FinishDismiss()
    {
        ResetInternal();
        Dismissed?.Invoke(this, EventArgs.Empty);
    }

    private void SubscribeRendering()
    {
        if (_renderingSubscribed || _disposed) return;
        CompositionTarget.Rendering += OnRendering;
        _renderingSubscribed = true;
    }

    private void UnsubscribeRendering()
    {
        if (!_renderingSubscribed) return;
        CompositionTarget.Rendering -= OnRendering;
        _renderingSubscribed = false;
    }

    private void StopChromeStoryboard()
    {
        var storyboard = _chromeStoryboard;
        _chromeStoryboard = null;
        storyboard?.Stop();
    }

    private void StopDismissStoryboard()
    {
        var storyboard = _dismissStoryboard;
        _dismissStoryboard = null;
        storyboard?.Stop();
    }

    private void ResetInternal()
    {
        UnsubscribeRendering();
        StopChromeStoryboard();
        StopDismissStoryboard();
        IsActive = false;
        _isCardZoom = false;
        _animatingEntry = false;
        _playerHostRevealed = false;
        _playbackReady = false;
        _chromeRevealed = false;
        _dismissing = false;
        Visibility = Visibility.Collapsed;
        IsHitTestVisible = false;
        Opacity = 1;
        _ring.IsActive = false;
        _chrome.Opacity = 0;
        _chrome.IsHitTestVisible = false;
        _dimOverlay.Opacity = 0;
        _scrim.Opacity = 0;
        _artworkHost.Children.Clear();
    }
}
