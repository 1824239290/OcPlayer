using System.Diagnostics;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace OcPlayer.Windows.Services;

/// Smoothly interpolates an overlapped AppWindow's bounds on VSync frames.
/// Cancels immediately if the window leaves Restored state or the user drags/resizes it.
internal sealed class WindowBoundsAnimator(AppWindow appWindow) : IDisposable
{
    private bool _disposed;
    private bool _animating;
    private bool _isRestoring;
    private RectInt32 _from;
    private RectInt32 _to;
    private RectInt32 _lastApplied;
    private long _startTimestamp;
    private double _durationSeconds;
    private Action<bool>? _onFinished;

    public bool IsAnimating => _animating;
    public bool IsRestoring => _animating && _isRestoring;
    public RectInt32? TargetBounds => _animating ? _to : null;

    public void AnimateTo(
        RectInt32 target,
        TimeSpan duration,
        bool animationsEnabled,
        bool isRestoring = false,
        Action<bool>? onFinished = null)
    {
        if (_disposed) return;

        Stop(invokeFinished: false, completed: false);

        var current = CurrentBounds();
        if (!animationsEnabled || duration <= TimeSpan.Zero || current == target)
        {
            if (current != target && CanAnimateWindow())
                appWindow.MoveAndResize(target);
            onFinished?.Invoke(true);
            return;
        }

        if (!CanAnimateWindow())
        {
            onFinished?.Invoke(false);
            return;
        }

        _from = current;
        _to = target;
        _lastApplied = current;
        _durationSeconds = duration.TotalSeconds;
        _startTimestamp = 0;
        _isRestoring = isRestoring;
        _onFinished = onFinished;
        _animating = true;
        CompositionTarget.Rendering += OnRendering;
    }

    public void Cancel(bool snapToTarget = false, bool notifyFinished = true)
    {
        if (!_animating) return;

        var target = _to;
        if (snapToTarget && CanAnimateWindow())
            appWindow.MoveAndResize(target);

        Stop(invokeFinished: notifyFinished, completed: snapToTarget);
    }

    private void OnRendering(object? sender, object args)
    {
        if (_disposed || !_animating) return;

        if (!CanAnimateWindow())
        {
            Stop(invokeFinished: true, completed: false);
            return;
        }

        var actual = CurrentBounds();
        if (PlaybackWindowGeometry.HasExternalBoundsChange(_lastApplied, actual))
        {
            Stop(invokeFinished: true, completed: false);
            return;
        }

        var now = Stopwatch.GetTimestamp();
        if (_startTimestamp == 0)
            _startTimestamp = now - (long)(Stopwatch.Frequency * 0.008);
        var elapsed = (now - _startTimestamp) / (double)Stopwatch.Frequency;
        var progress = Math.Clamp(elapsed / _durationSeconds, 0.0, 1.0);
        var eased = PlaybackWindowGeometry.EaseOutCubic(progress);
        var next = PlaybackWindowGeometry.Interpolate(_from, _to, eased);

        if (next != actual)
        {
            appWindow.MoveAndResize(next);
            _lastApplied = CurrentBounds();
        }

        if (progress >= 1.0)
            Stop(invokeFinished: true, completed: true);
    }

    private bool CanAnimateWindow() =>
        appWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Restored };

    private RectInt32 CurrentBounds() =>
        new(appWindow.Position.X, appWindow.Position.Y, appWindow.Size.Width, appWindow.Size.Height);

    private void Stop(bool invokeFinished, bool completed)
    {
        if (!_animating) return;

        _animating = false;
        _isRestoring = false;
        CompositionTarget.Rendering -= OnRendering;
        var callback = _onFinished;
        _onFinished = null;
        if (invokeFinished) callback?.Invoke(completed);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        Stop(invokeFinished: false, completed: false);
    }
}
