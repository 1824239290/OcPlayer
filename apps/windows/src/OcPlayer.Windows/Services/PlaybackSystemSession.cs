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
    private bool _lastBuffering;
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
        => _dispatcher.TryEnqueue(() => { if (!_disposed) { InvalidateTimeline(); Seek?.Invoke(args.RequestedPlaybackPosition.TotalSeconds); } });
    private void RateRequested(SystemMediaTransportControls sender, PlaybackRateChangeRequestedEventArgs args)
        => _dispatcher.TryEnqueue(() => { if (!_disposed) Rate?.Invoke(args.RequestedPlaybackRate); });
    public void InvalidateTimeline() => _lastTimelinePosition = double.NaN;

    public void Update(string title, string subtitle, double position, double duration, double rate, bool playing, bool buffering)
    {
        if (_disposed) return;
        SetAwake(playing && !buffering);
        var metadataChanged = _title != title || _subtitle != subtitle;
        if (metadataChanged)
        {
            var updater = _controls.DisplayUpdater;
            updater.Type = MediaPlaybackType.Video;
            updater.VideoProperties.Title = title;
            updater.VideoProperties.Subtitle = subtitle;
            updater.Update();
            _title = title; _subtitle = subtitle;
        }
        var statusChanged = _lastPlaying != playing;
        if (statusChanged)
        {
            _controls.PlaybackStatus = playing ? MediaPlaybackStatus.Playing : MediaPlaybackStatus.Paused;
            _lastPlaying = playing;
        }
        var safeRate = double.IsFinite(rate) && rate > 0 ? rate : 1;
        var rateChanged = _lastRate != safeRate;
        if (rateChanged)
        {
            _controls.PlaybackRate = safeRate;
            _lastRate = safeRate;
        }
        var bufferingChanged = _lastBuffering != buffering;
        var nowMs = Environment.TickCount64;
        var safeDuration = double.IsFinite(duration) ? Math.Max(0, duration) : 0;
        var safePosition = double.IsFinite(position) ? Math.Clamp(position, 0, safeDuration) : 0;
        var durationChanged = double.IsNaN(_lastTimelineDuration) || Math.Abs(_lastTimelineDuration - safeDuration) > 0.5;
        var elapsedSec = (nowMs - _lastTimelineUpdateMs) / 1000d;
        var expectedPosition = _lastPlaying == true && !_lastBuffering && !buffering && !double.IsNaN(_lastTimelinePosition)
            ? _lastTimelinePosition + elapsedSec * safeRate : _lastTimelinePosition;
        var jumpThreshold = playing && !buffering ? 2.0 : 0.5;
        var positionJumped = double.IsNaN(_lastTimelinePosition) || Math.Abs(safePosition - expectedPosition) > jumpThreshold;
        var periodicRefresh = playing && nowMs - _lastTimelineUpdateMs >= (buffering ? 1000 : 5000);
        if (metadataChanged || statusChanged || rateChanged || bufferingChanged || durationChanged || positionJumped || periodicRefresh)
        {
            InvalidateTimeline();
            _controls.UpdateTimelineProperties(new SystemMediaTransportControlsTimelineProperties
            {
                StartTime = TimeSpan.Zero, MinSeekTime = TimeSpan.Zero,
                EndTime = TimeSpan.FromSeconds(safeDuration), MaxSeekTime = TimeSpan.FromSeconds(Math.Max(0, safeDuration - .5)),
                Position = TimeSpan.FromSeconds(safePosition)
            });
            _lastBuffering = buffering;
            _lastTimelineDuration = safeDuration;
            _lastTimelinePosition = safePosition;
            _lastTimelineUpdateMs = nowMs;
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
