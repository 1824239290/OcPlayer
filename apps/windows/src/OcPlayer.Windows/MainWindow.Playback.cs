using System.Diagnostics;
using Microsoft.UI.Windowing;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;
using Windows.Graphics;

namespace OcPlayer.Windows;

public sealed partial class MainWindow
{
    private CancellationTokenSource? _playPrepare;
    private DemoMedia? _playingMedia;
    private PlaybackSource? _playingSource;
    private int _playingEpisode, _sourceAttempt;
    private RectInt32? _boundsBeforePlayback;
    private RectInt32? _lastFittedBounds;
    private static readonly TimeSpan PlaybackFitResizeDuration = TimeSpan.FromMilliseconds(210);
    private static readonly TimeSpan PlaybackCloseResizeDuration = TimeSpan.FromMilliseconds(210);
    private static readonly TimeSpan PlaybackRestoreResizeDuration = TimeSpan.FromMilliseconds(180);
    private static readonly TimeSpan PlaybackOverlayEnterDuration = TimeSpan.FromMilliseconds(150);
    private static readonly TimeSpan PlaybackOverlayExitDuration = TimeSpan.FromMilliseconds(160);
    private sealed record NextEpisodeResult((DemoMedia Media, int Episode)? Next, bool Failed = false);
    private Task<NextEpisodeResult>? _nextEpisode;
    private async void PlayFrom(DemoMedia media, double startSeconds, PlaybackLaunchOrigin? launchOrigin = null)
    {
        if (media.IsSelectedUncollected(_model.SelectedEpisode)) return;
        if (!App.DemoMode && App.Core is null) { Notify(App.CoreError ?? "播放核心不可用。"); return; }
        var startedAt = Stopwatch.GetTimestamp();
        var episodeNumber = _model.SelectedEpisode;
        if (!App.DemoMode && media.FileSourceId is not null)
        { await PrepareFilePlayback(media, episodeNumber, startOverride: startSeconds, launchOrigin: launchOrigin, launchTimestamp: startedAt); return; }
        if (!App.DemoMode && media.SourceUri is null && App.Core?.Server is { } server)
        { await PrepareServerPlayback(media, episodeNumber, server, startOverride: startSeconds, launchOrigin: launchOrigin, launchTimestamp: startedAt); return; }
        Play(media, launchOrigin);
    }
    private async Task PrepareServerPlayback(DemoMedia media, int episode, MediaServer server, bool retry = false, bool alternate = false, double? startOverride = null, PlaybackLaunchOrigin? launchOrigin = null, long? launchTimestamp = null)
    {
        _afterPlayback?.Cancel();
        var startedAt = launchTimestamp ?? Stopwatch.GetTimestamp();
        var resume = retry ? _player?.PositionSeconds ?? 0 : 0;
        _playPrepare?.Cancel(); _playPrepare?.Dispose(); _playPrepare = new CancellationTokenSource(); var token = _playPrepare.Token;
        if (!retry) { _sourceAttempt = 0; _nextEpisode = null; }
        if (alternate) _sourceAttempt++;
        if (_player is null) PresentPlayer(media, launchOrigin: retry || alternate ? null : launchOrigin, launchTimestamp: startedAt);
        else { _player.CancelPreparation(); _player.ShowPreparation(media.Title); }
        _playingMedia = media; _playingEpisode = episode;
        var observed = _player;
        try
        {
            if (media.Kind is "episode" or "season" || media.Kind == "series" && media.Episodes is null)
            { media = await server.Detail(media, token); episode = media.InitialEpisodeNumber; }
            var source = await server.Resolve(media, episode, token, _sourceAttempt);
            token.ThrowIfCancellationRequested(); if (_player != observed || _closing) return;
            if (startOverride is { } start) source = source with { ResumeSeconds = start };
            else if (retry && resume > 0) source = source with { ResumeSeconds = resume };
            if (media.Episodes?.FirstOrDefault(x => x.Number == episode) is { } selected)
                media = media with { EpisodeLabel = $"S{selected.SeasonNumber}E{selected.Number}", EpisodeNumber = selected.Number, SeasonNumber = selected.SeasonNumber, Progress = selected.Progress, DurationSeconds = selected.DurationSeconds };
            _playingMedia = media; _playingEpisode = episode; _playingSource = source;
            _launchCurtain.UpdateTitle(media.Title);
            _player!.SetMedia(media, source);
            _nextEpisode = PrefetchNext(server, media, episode, token);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { if (_player == observed && !token.IsCancellationRequested) { _player?.ShowPreparationFailure(ex.Message); AppDiagnostics.Write("error", ex.Message); } }
    }
    private static async Task<NextEpisodeResult> PrefetchNext(MediaServer server, DemoMedia media, int episode, CancellationToken token)
    {
        try { return new(await server.NextEpisode(media, episode, token)); }
        catch (OperationCanceledException) { return new(null, true); }
        catch (Exception ex) { AppDiagnostics.Write("warning", "下一集预取失败：" + ex.Message); return new(null, true); }
    }
    private async void Player_RetryRequested(object? sender, EventArgs args)
    {
        if (_playingMedia is not { } media || _player is null) return;
        if (media.FileSourceId is not null) { await PrepareFilePlayback(media, _playingEpisode, true); return; }
        if (media.SourceUri is null && App.Core?.Server is { } server) { _sourceAttempt = 0; await PrepareServerPlayback(media, _playingEpisode, server, true); }
        else _player.RetryPlayback(_playingSource is { } source ? source with { ResumeSeconds = _player.PositionSeconds } : null);
    }
    private async void Player_PlaybackFailed(PlaybackFailure failure)
    {
        if (_sourceAttempt >= 2 || !failure.CanTryAlternateSource || _playingMedia is not { SourceUri: null } media || App.Core?.Server is not { } server) return;
        await PrepareServerPlayback(media, _playingEpisode, server, true, true);
    }
    private async void Player_PlaybackEnded(object? sender, EventArgs args)
    {
        var player = _player; var media = _playingMedia; if (player is null || media is null || App.DemoMode) return;
        var episode = _playingEpisode;
        var preparation = _playPrepare;
        var source = _playingSource;
        bool Current() => _player == player && ReferenceEquals(_playingSource, source) && ReferenceEquals(_playPrepare, preparation) && !_closing;
        if (App.Core is { } core && media.Kind == "series")
        {
            var sync = core.Integrations.MarkLinkedEpisodeWatched(core.ViewingSource, media, episode, CancellationToken.None);
            core.TrackReports(SafeSync(sync));
        }
        var result = _nextEpisode is { } pending ? await pending : new NextEpisodeResult(null);
        if (!Current()) return;
        if (result.Failed && App.Core?.Server is { } retryServer && preparation is not null)
            result = await PrefetchNext(retryServer, media, episode, preparation.Token);
        if (!Current()) return;
        if (result.Failed && media.FileSourceId is not null && App.Core is { } fileCore && preparation is not null)
            result = await PrefetchFileNext(fileCore.FileLibrary, media, episode, preparation.Token);
        if (!Current()) return;
        if (result.Failed)
        {
            player.ShowPreparationFailure("当前集已播放完，暂时无法查询下一集。可以重试当前集，或返回剧集页选择下一集。");
            return;
        }
        var next = result.Next;
        if (next is { } fileCandidate && media.FileSourceId is not null)
        { _model.SelectedMedia = fileCandidate.Media; _model.SelectedEpisode = fileCandidate.Episode; await PrepareFilePlayback(fileCandidate.Media, fileCandidate.Episode); }
        else if (next is { } candidate && App.Core?.Server is { } server)
        { _model.SelectedMedia = candidate.Media; _model.SelectedEpisode = candidate.Episode; await PrepareServerPlayback(candidate.Media, candidate.Episode, server); }
        else RequestDismissPlayer();
    }
    private static async Task SafeSync(Task task) { try { await task; } catch (Exception ex) { AppDiagnostics.Write("warning", "Bangumi 章节同步失败：" + ex.Message); } }
    private void Player_VideoDimensionsAvailable(uint width, uint height)
    {
        if (width == 0 || height == 0 || _player is null || _dismissingPlayer || AppWindow.Presenter is not OverlappedPresenter { State: OverlappedPresenterState.Restored } presenter) return;
        if (_launchCurtain.IsBlockingWindowFit)
        {
            _pendingVideoDimensions = (width, height);
            return;
        }
        _player.UpdateLayout();
        var scale = _player.XamlRoot?.RasterizationScale ?? 1;
        var viewportWidth = (int)Math.Round(_player.ActualWidth * scale);
        var viewportHeight = (int)Math.Round(_player.ActualHeight * scale);
        if (viewportWidth <= 0 || viewportHeight <= 0) return;
        var current = new RectInt32(AppWindow.Position.X, AppWindow.Position.Y, AppWindow.Size.Width, AppWindow.Size.Height);
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        var target = PlaybackWindowGeometry.ComputeVideoFitBounds(current, new SizeInt32(viewportWidth, viewportHeight), area, width, height);
        if (presenter.PreferredMinimumHeight > target.Height) presenter.PreferredMinimumHeight = target.Height;
        if (presenter.PreferredMinimumWidth > target.Width) presenter.PreferredMinimumWidth = target.Width;
        _windowBoundsAnimator.AnimateTo(
            target,
            PlaybackFitResizeDuration,
            _uiSettings.AnimationsEnabled,
            isRestoring: false,
            onFinished: completed =>
            {
                if (completed && !_closing && _player is not null)
                    _lastFittedBounds = new RectInt32(AppWindow.Position.X, AppWindow.Position.Y, AppWindow.Size.Width, AppWindow.Size.Height);
            });
    }
}
