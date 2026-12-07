using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Windows.Media;
using Windows.System.Display;

namespace OcPlayer.Windows.Services;

/// One system session and one display request per visible player. Never owns the decoder.
internal sealed class PlaybackSystemSession : IDisposable
{
    private readonly SystemMediaTransportControls _controls;
    private readonly DisplayRequest _display = new();
    private readonly DispatcherQueue _dispatcher;
    private bool _awake, _disposed;
    private string _title = "", _subtitle = "";
    private bool? _lastPlaying;
    private double _lastRate = double.NaN;
    private double _lastTimelineDuration = double.NaN;
    private double _lastTimelinePosition = double.NaN;
    private long _lastTimelineUpdateMs;
    public event Action<SystemMediaTransportControlsButton>? Command;
    public event Action<double>? Seek;
    public event Action<double>? Rate;

    public PlaybackSystemSession(Window window)
    {
        _dispatcher = window.DispatcherQueue;
        _controls = SystemMediaTransportControlsInterop.GetForWindow(WinRT.Interop.WindowNative.GetWindowHandle(window));
        _controls.IsEnabled = _controls.IsPlayEnabled = _controls.IsPauseEnabled = true;
        _controls.IsFastForwardEnabled = _controls.IsRewindEnabled = true;
        _controls.IsNextEnabled = _controls.IsPreviousEnabled = true;
        _controls.ButtonPressed += ButtonPressed;
        _controls.PlaybackPositionChangeRequested += PositionRequested;
        _controls.PlaybackRateChangeRequested += RateRequested;
    }
    private void ButtonPressed(SystemMediaTransportControls sender, SystemMediaTransportControlsButtonPressedEventArgs args)
        => _dispatcher.TryEnqueue(() => { if (!_disposed) Command?.Invoke(args.Button); });
    private void PositionRequested(SystemMediaTransportControls sender, PlaybackPositionChangeRequestedEventArgs args)
        => _dispatcher.TryEnqueue(() => { if (!_disposed) Seek?.Invoke(args.RequestedPlaybackPosition.TotalSeconds); });
    private void RateRequested(SystemMediaTransportControls sender, PlaybackRateChangeRequestedEventArgs args)
        => _dispatcher.TryEnqueue(() => { if (!_disposed) Rate?.Invoke(args.RequestedPlaybackRate); });

    public void Update(string title, string subtitle, double position, double duration, double rate, bool playing, bool buffering)
    {
        if (_disposed) return;
        SetAwake(playing && !buffering);
        var metadataChanged = _title != title || _subtitle != subtitle;
        if (metadataChanged)
        {
            _title = title; _subtitle = subtitle;
            var updater = _controls.DisplayUpdater;
            updater.Type = MediaPlaybackType.Video;
            updater.VideoProperties.Title = title;
            updater.VideoProperties.Subtitle = subtitle;
            updater.Update();
        }
        var statusChanged = _lastPlaying != playing;
        if (statusChanged)
        {
            _lastPlaying = playing;
            _controls.PlaybackStatus = playing ? MediaPlaybackStatus.Playing : MediaPlaybackStatus.Paused;
        }
        var rateChanged = _lastRate != rate;
        if (rateChanged)
        {
            _lastRate = rate;
            _controls.PlaybackRate = rate;
        }
        var nowMs = Environment.TickCount64;
        var safeDuration = Math.Max(0, duration);
        var safePosition = Math.Clamp(position, 0, safeDuration);
        var durationChanged = double.IsNaN(_lastTimelineDuration) || Math.Abs(_lastTimelineDuration - safeDuration) > 0.5;
        var elapsedSec = (nowMs - _lastTimelineUpdateMs) / 1000d;
        var expectedPosition = _lastPlaying == true && !double.IsNaN(_lastTimelinePosition)
            ? _lastTimelinePosition + elapsedSec * rate : _lastTimelinePosition;
        var jumpThreshold = playing ? 2.0 : 0.5;
        var positionJumped = double.IsNaN(_lastTimelinePosition) || Math.Abs(safePosition - expectedPosition) > jumpThreshold;
        var periodicRefresh = playing && nowMs - _lastTimelineUpdateMs >= 5000;
        if (metadataChanged || statusChanged || rateChanged || durationChanged || positionJumped || periodicRefresh)
        {
            _lastTimelineDuration = safeDuration;
            _lastTimelinePosition = safePosition;
            _lastTimelineUpdateMs = nowMs;
            _controls.UpdateTimelineProperties(new SystemMediaTransportControlsTimelineProperties
            {
                StartTime = TimeSpan.Zero, MinSeekTime = TimeSpan.Zero,
                EndTime = TimeSpan.FromSeconds(safeDuration), MaxSeekTime = TimeSpan.FromSeconds(Math.Max(0, safeDuration - .5)),
                Position = TimeSpan.FromSeconds(safePosition)
            });
        }
    }
    public void SetAwake(bool awake)
    {
        if (_awake == awake) return;
        if (awake) _display.RequestActive(); else _display.RequestRelease();
        _awake = awake;
    }
    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        SetAwake(false);
        _controls.ButtonPressed -= ButtonPressed;
        _controls.PlaybackPositionChangeRequested -= PositionRequested;
        _controls.PlaybackRateChangeRequested -= RateRequested;
        _controls.PlaybackStatus = MediaPlaybackStatus.Closed;
        _controls.DisplayUpdater.ClearAll();
        _controls.DisplayUpdater.Update();
        _controls.IsEnabled = false;
    }
}
