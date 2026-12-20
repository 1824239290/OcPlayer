using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using System.Diagnostics;

namespace OcPlayer.Windows.Controls;

/// <summary>
/// Keeps the exact OcMark contour used by Apple in view while the Windows home is assembled.
/// The short staged reveal follows the Mac launch beats with Fluent easing and restrained motion.
/// </summary>
internal sealed partial class LaunchExperienceView : UserControl, IDisposable
{
    private static readonly TimeSpan MinimumVisible = TimeSpan.FromMilliseconds(900);
    private static readonly TimeSpan ReducedMotionMinimumVisible = TimeSpan.FromMilliseconds(600);
    private static readonly TimeSpan ReducedMotionEntryDuration = TimeSpan.FromMilliseconds(180);
    private static readonly TimeSpan ReadyGrace = TimeSpan.FromMilliseconds(120);
    private static readonly TimeSpan WaitCap = TimeSpan.FromMilliseconds(1600);
    private static readonly TimeSpan ExitDuration = TimeSpan.FromMilliseconds(260);
    private static readonly TimeSpan MarkExitDuration = TimeSpan.FromMilliseconds(150);

    private readonly Stopwatch _clock = new();
    private readonly DispatcherTimer _frameTimer = new() { Interval = TimeSpan.FromMilliseconds(32) };
    private readonly ScaleTransform _markScale = new() { CenterX = 116, CenterY = 116 };
    private TimeSpan? _homeReadyAt;
    private TimeSpan? _exitStartedAt;
    private bool _beginRequested;
    private bool _started;
    private bool _finished;
    private bool _disposed;
    private bool _animationsEnabled;
    private Storyboard? _entry;

    public LaunchExperienceView()
    {
        InitializeComponent();
        Mark.RenderTransform = _markScale;
        _frameTimer.Tick += OnFrame;
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    public void Begin(bool show, bool animationsEnabled)
    {
        if (_finished || _started) return;
        if (!show) { FinishImmediately(); return; }
        _animationsEnabled = animationsEnabled;
        _beginRequested = true;
        Visibility = Visibility.Visible;
        if (IsLoaded) StartAnimation();
    }

    public void HomeReady()
    {
        if (_finished || _homeReadyAt is not null) return;
        _homeReadyAt = _clock.IsRunning ? _clock.Elapsed : TimeSpan.Zero;
    }

    public void FinishImmediately()
    {
        if (_finished) return;
        _finished = true;
        _frameTimer.Stop();
        Visibility = Visibility.Collapsed;
        Opacity = 1;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _frameTimer.Stop();
        _frameTimer.Tick -= OnFrame;
        Loaded -= OnLoaded;
        Unloaded -= OnUnloaded;
        _entry?.Stop();
        _entry = null;
    }

    private void OnLoaded(object sender, RoutedEventArgs args)
    {
        if (_beginRequested) StartAnimation();
        else if (_started && !_finished) _frameTimer.Start();
    }

    private void OnUnloaded(object sender, RoutedEventArgs args)
    {
        if (!_disposed) _frameTimer.Stop();
    }

    private void StartAnimation()
    {
        if (!_beginRequested || _started || _finished || !IsLoaded) return;
        _started = true;
        _clock.Start();
        Head.Opacity = 0;
        WhiskerOne.Opacity = WhiskerTwo.Opacity = WhiskerThree.Opacity = WhiskerFour.Opacity = 0;
        Triangle.Opacity = 0;
        Wordmark.Opacity = 0;
        _markScale.ScaleX = _markScale.ScaleY = 1;
        if (!_animationsEnabled)
        {
            // Match the Mac reduced-motion launch: complete static branding
            // with a short group fade, without scale, stagger, or breathing.
            Head.Opacity = Triangle.Opacity = Wordmark.Opacity = 1;
            WhiskerOne.Opacity = WhiskerTwo.Opacity = WhiskerThree.Opacity = WhiskerFour.Opacity = 1;
            Mark.Opacity = 0;
            _frameTimer.Start();
            return;
        }
        var headScale = new ScaleTransform { ScaleX = .95, ScaleY = .95, CenterX = 512, CenterY = 512 };
        Head.RenderTransform = headScale;

        var storyboard = new Storyboard();
        AddOpacity(storyboard, Head, 0, 1, 80, 500);
        AddScale(storyboard, headScale, 80, .95, 1, 500);
        var triangleScale = new ScaleTransform { ScaleX = .58, ScaleY = .58, CenterX = 512, CenterY = 512 };
        Triangle.RenderTransform = triangleScale;
        AddOpacity(storyboard, Triangle, 0, 1, 470, 170, new CubicEase { EasingMode = EasingMode.EaseOut });
        AddScale(storyboard, triangleScale, 470, .58, 1, 270, new BackEase { EasingMode = EasingMode.EaseOut, Amplitude = .18 });
        AddOpacity(storyboard, WhiskerOne, 0, 1, 610, 120, new CubicEase { EasingMode = EasingMode.EaseOut });
        AddOpacity(storyboard, WhiskerTwo, 0, 1, 640, 120, new CubicEase { EasingMode = EasingMode.EaseOut });
        AddOpacity(storyboard, WhiskerThree, 0, 1, 670, 120, new CubicEase { EasingMode = EasingMode.EaseOut });
        AddOpacity(storyboard, WhiskerFour, 0, 1, 700, 120, new CubicEase { EasingMode = EasingMode.EaseOut });
        AddOpacity(storyboard, Wordmark, 0, 1, 720, 180, new CubicEase { EasingMode = EasingMode.EaseOut });
        _entry = storyboard;
        storyboard.Begin();
        _frameTimer.Start();
    }

    private static void AddOpacity(Storyboard storyboard, UIElement target, double from, double to, double delayMs, double durationMs, EasingFunctionBase? easing = null)
    {
        var animation = new DoubleAnimation
        {
            From = from, To = to, BeginTime = TimeSpan.FromMilliseconds(delayMs),
            Duration = new Duration(TimeSpan.FromMilliseconds(durationMs)), EasingFunction = easing
        };
        Storyboard.SetTarget(animation, target);
        Storyboard.SetTargetProperty(animation, "Opacity");
        storyboard.Children.Add(animation);
    }

    private static void AddScale(Storyboard storyboard, ScaleTransform target, double delayMs, double from, double to, double durationMs, EasingFunctionBase? easing = null)
    {
        AddScaleAxis(storyboard, target, "ScaleX", delayMs, from, to, durationMs, easing);
        AddScaleAxis(storyboard, target, "ScaleY", delayMs, from, to, durationMs, easing);
    }

    private static void AddScaleAxis(Storyboard storyboard, ScaleTransform target, string property, double delayMs, double from, double to, double durationMs, EasingFunctionBase? easing)
    {
        var animation = new DoubleAnimation
        {
            From = from, To = to, BeginTime = TimeSpan.FromMilliseconds(delayMs),
            Duration = new Duration(TimeSpan.FromMilliseconds(durationMs)), EasingFunction = easing
        };
        Storyboard.SetTarget(animation, target);
        Storyboard.SetTargetProperty(animation, property);
        storyboard.Children.Add(animation);
    }

    private void OnFrame(object? sender, object args)
    {
        if (_finished || _disposed) return;
        var elapsed = _clock.Elapsed;
        var minimumVisible = _animationsEnabled ? MinimumVisible : ReducedMotionMinimumVisible;
        var waitingForHome = _homeReadyAt is null;
        if (_exitStartedAt is null && elapsed >= minimumVisible)
        {
            if (!waitingForHome) _exitStartedAt = Max(minimumVisible, _homeReadyAt!.Value + ReadyGrace);
            else if (elapsed >= minimumVisible + WaitCap) _exitStartedAt = minimumVisible + WaitCap;
        }

        var markBreath = _animationsEnabled && elapsed > MinimumVisible && _exitStartedAt is null
            ? 1 + .012 * Math.Sin((elapsed - MinimumVisible).TotalMilliseconds / 2600 * Math.PI * 2)
            : 1;
        var exitProgress = _exitStartedAt is { } start && elapsed > start
            ? Math.Clamp((elapsed - start).TotalMilliseconds / ExitDuration.TotalMilliseconds, 0, 1)
            : 0;
        var easedExit = exitProgress * exitProgress * (3 - 2 * exitProgress);
        var markExitProgress = _exitStartedAt is { } markStart && elapsed > markStart
            ? Math.Clamp((elapsed - markStart).TotalMilliseconds / MarkExitDuration.TotalMilliseconds, 0, 1)
            : 0;
        var markScale = _animationsEnabled ? markBreath * (1 + .045 * easedExit) : 1;
        _markScale.ScaleX = _markScale.ScaleY = markScale;
        var entryProgress = Math.Clamp(elapsed.TotalMilliseconds / ReducedMotionEntryDuration.TotalMilliseconds, 0, 1);
        var markEntry = _animationsEnabled ? 1 : 1 - Math.Pow(1 - entryProgress, 3);
        Mark.Opacity = markEntry * (1 - markExitProgress);
        Opacity = 1 - easedExit;
        if (exitProgress >= 1) FinishImmediately();
    }

    private static TimeSpan Max(TimeSpan left, TimeSpan right) => left >= right ? left : right;
}
