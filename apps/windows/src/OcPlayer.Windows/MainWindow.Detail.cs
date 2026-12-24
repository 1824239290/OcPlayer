using System.Diagnostics;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;

namespace OcPlayer.Windows;

public sealed partial class MainWindow
{
    private sealed class DetailLoadTrace(string itemId, string action = "open")
    {
        private readonly string _id = Guid.NewGuid().ToString("N")[..8];
        private readonly Stopwatch _watch = Stopwatch.StartNew();
        public void Stage(string stage, long? durationMs = null) => AppDiagnostics.Write("info",
            $"detail-load {_id}: action={action}; item={itemId}; stage={stage}; elapsedMs={_watch.ElapsedMilliseconds}"
            + (durationMs is { } duration ? $"; durationMs={duration}" : ""));
    }

    private async void OpenDetail(DemoMedia media)
    {
        if (_model.Route is not ("detail" or "detail-info")) _detailOrigin = _model.Route;
        if (!App.DemoMode && media.IsUncollected) { await OpenUncollectedTmdbMovie(media); return; }
        if (!App.DemoMode && media.FileSourceId is not null) { await OpenFileDetail(media); return; }
        if (!App.DemoMode && media.SourceUri is null && App.Core?.Server is { } server)
        {
            var trace = new DetailLoadTrace(media.Id);
            trace.Stage("start");
            var input = media;
            var revision = server.CacheRevision;
            var pending = BeginLoad();
            DemoMedia? cached;
            try { cached = await server.CachedDetail(media, token: pending.Token); }
            catch (OperationCanceledException) { trace.Stage("cancelled"); return; }
            if (pending.Generation != _loadGeneration || _closing) return;
            trace.Stage(cached is null ? "cache-miss" : "cache-hit");
            if (cached is not null)
            {
                ShowInitialDetail(cached);
                trace.Stage("visible-cache");
            }
            var (token, generation) = BeginLoad();
            try
            {
                media = await server.Detail(media, token, cacheResult: false, includeSimilar: false);
                if (generation != _loadGeneration || _closing || _player is not null) return;
                trace.Stage("server-ready");
                if (cached is null)
                {
                    ShowInitialDetail(media);
                    trace.Stage("visible-server");
                    // Navigating into detail cancels the previous route's load.
                    // Optional work belongs to the newly displayed detail route.
                    (token, generation) = BeginLoad();
                    await server.CacheDetail(input, media, revision).WaitAsync(token);
                }
                else
                {
                    media = media with { Similar = media.Similar ?? cached.Similar };
                    UpdateDetail(media);
                    trace.Stage("visible-server");
                    await server.CacheDetail(input, media, revision).WaitAsync(token);
                }
                await RefreshDetailExtras(server, input, media, revision, token, generation, trace);
            }
            catch (OperationCanceledException) { trace.Stage("cancelled"); }
            catch (ServerNotFoundException ex)
            {
                if (generation != _loadGeneration || _closing) return;
                trace.Stage("not-found");
                Notify(ex.Message);
                if (cached is not null)
                {
                    ClearDetailPages();
                    Navigate(_detailOrigin);
                }
                else if (_model.Route == "home")
                {
                    RefreshHomePage();
                }
            }
            catch (Exception ex)
            {
                if (generation != _loadGeneration || _closing) return;
                trace.Stage("failed");
                if (cached is not null) AppDiagnostics.Write("debug", "详情缓存后台更新失败：" + ex.Message);
                else Notify("无法加载详情：" + ex.Message);
            }
            return;
        }
        ShowInitialDetail(media);
    }

    private void ShowInitialDetail(DemoMedia media)
    {
        if (media.Progress >= 100) _model.Watched.Add(media.Id);
        ClearDetailPages();
        _model.SelectedMedia = media with { DetailWarning = null };
        _model.SelectedEpisode = media.InitialEpisodeNumber;
        Navigate("detail");
    }

    private void UpdateDetail(DemoMedia media, int? selectedEpisode = null)
    {
        var previous = _model.SelectedMedia;
        if (previous.Id == media.Id)
            media = media with
            {
                Stills = media.Stills ?? previous.Stills,
                CollectionId = media.CollectionId ?? previous.CollectionId,
                CollectionTitle = media.CollectionTitle ?? previous.CollectionTitle,
                MovieCollection = media.MovieCollection ?? previous.MovieCollection
            };
        var selectedNumber = selectedEpisode ?? _model.SelectedEpisode;
        if (media.Progress >= 100) _model.Watched.Add(media.Id);
        _model.SelectedMedia = media with { DetailWarning = null };
        _model.SelectedEpisode = selectedEpisode is not null
            ? selectedNumber
            : previous.SelectedSeasonId == media.SelectedSeasonId
                && media.Episodes?.Any(x => x.Number == selectedNumber) == true ? selectedNumber : media.InitialEpisodeNumber;
        RefreshPlaybackPage(_model.Route);
    }

    private async Task RefreshDetailExtras(MediaServer server, DemoMedia input, DemoMedia detail, long revision,
        CancellationToken token, long generation, DetailLoadTrace trace, string? seasonId = null)
    {
        bool Current() => !token.IsCancellationRequested && !_closing && _player is null && generation == _loadGeneration
            && ReferenceEquals(App.Core?.Server, server) && _model.Route is "detail" or "detail-info"
            && _model.SelectedMedia.Id == detail.Id;
        if (!Current()) return;
        var latest = _model.SelectedMedia;
        var updateVersion = 0;

        async Task Publish(Func<DemoMedia, DemoMedia> merge)
        {
            if (!Current()) return;
            var updated = latest = merge(latest);
            var version = ++updateVersion;
            await server.CacheDetail(input, updated, revision, seasonId).WaitAsync(token);
            if (Current() && version == updateVersion) UpdateDetail(updated);
        }

        async Task LoadOptional(string name, Func<CancellationToken, Task<bool>> load)
        {
            // Optional metadata must not retain requests and the TMDB queue for
            // the full HTTP retry window after the useful page is available.
            using var budget = CancellationTokenSource.CreateLinkedTokenSource(token);
            budget.CancelAfter(TimeSpan.FromSeconds(12));
            var watch = Stopwatch.StartNew();
            try
            {
                var succeeded = await load(budget.Token);
                trace.Stage(name + (Current() ? succeeded ? "-ready" : "-failed" : "-discarded"), watch.ElapsedMilliseconds);
            }
            catch (OperationCanceledException)
            { trace.Stage(name + (token.IsCancellationRequested ? "-cancelled" : "-timeout"), watch.ElapsedMilliseconds); }
            catch (Exception ex)
            {
                trace.Stage(name + "-failed", watch.ElapsedMilliseconds);
                if (Current()) AppDiagnostics.Write("debug", $"详情后台 {name} 加载失败：{ex.Message}");
            }
        }

        var recommendations = detail.Kind == "boxSet" ? Task.CompletedTask : LoadOptional("similar", async optionalToken =>
        {
            var similar = await server.Similar(detail, optionalToken);
            await Publish(current => current with { Similar = similar });
            return true;
        });
        var enrichment = LoadOptional("tmdb", async optionalToken =>
        {
            var enriched = await EnrichDetailMetadata(detail, server, optionalToken);
            if (!Current()) return false;
            if (enriched.DetailWarning is { } warning)
            {
                AppDiagnostics.Write("debug", warning);
                return false;
            }
            if (!ReferenceEquals(enriched, detail))
            {
                // Recommendations may finish while TMDB is still fetching.
                // Keep their latest result when applying the enriched record.
                var clearCollection = enriched.CollectionId is null;
                await Publish(current => enriched with
                {
                    Similar = current.Similar,
                    CollectionTitle = clearCollection ? "" : current.CollectionTitle,
                    MovieCollection = clearCollection ? [] : current.MovieCollection
                });
            }
            // Publish TMDB metadata (including the stills rail) before resolving
            // the movie collection. A slow server search for collection members
            // must not hold back or discard the stills that are already ready.
            if (enriched.Kind == "movie" && enriched.CollectionId is not null && Current())
            {
                using var collectionBudget = CancellationTokenSource.CreateLinkedTokenSource(optionalToken);
                collectionBudget.CancelAfter(TimeSpan.FromSeconds(6));
                try
                {
                    var withCollection = await AttachMovieCollection(enriched, server, collectionBudget.Token);
                    if (Current() && withCollection.MovieCollection is not null)
                        await Publish(current => current with
                        {
                            CollectionTitle = withCollection.CollectionTitle ?? "",
                            MovieCollection = withCollection.MovieCollection
                        });
                }
                catch (OperationCanceledException) when (!optionalToken.IsCancellationRequested) { }
                catch (OperationCanceledException) { throw; }
                catch (Exception ex) { AppDiagnostics.Write("debug", "同系列电影加载失败：" + ex.Message); }
            }
            return true;
        });
        await Task.WhenAll(recommendations, enrichment);
        trace.Stage("background-finished");
    }

    private async Task OpenUncollectedTmdbMovie(DemoMedia media)
    {
        ShowInitialDetail(media);
        if (App.Core is not { } core || !core.Tmdb.Settings.Current.Configured) return;
        var (token, generation) = BeginLoad();
        bool Current() => !token.IsCancellationRequested && !_closing && _player is null && generation == _loadGeneration
            && _model.Route is "detail" or "detail-info" && _model.SelectedMedia.Id == media.Id;

        // The clicked rail already carries the collection snapshot. Refresh it
        // immediately instead of waiting for movie/{id}: a slow, blocked or
        // failed TMDB request must not hide the in-library members (which are
        // also the way back to the other movies in the series).
        async Task<bool> PublishCollectionAsync(DemoMedia source)
        {
            if (source.CollectionId is null) return false;
            try
            {
                using var collectionBudget = CancellationTokenSource.CreateLinkedTokenSource(token);
                collectionBudget.CancelAfter(TimeSpan.FromSeconds(8));
                var withCollection = await AttachMovieCollection(source, core.Server, collectionBudget.Token);
                if (!Current() || withCollection.MovieCollection is not { Length: > 0 } entries) return false;
                UpdateDetail(_model.SelectedMedia with
                {
                    CollectionId = withCollection.CollectionId ?? _model.SelectedMedia.CollectionId,
                    CollectionTitle = string.IsNullOrWhiteSpace(withCollection.CollectionTitle)
                        ? _model.SelectedMedia.CollectionTitle : withCollection.CollectionTitle,
                    MovieCollection = entries
                });
                return true;
            }
            catch (OperationCanceledException) { return false; }
            catch (Exception ex)
            {
                if (Current()) AppDiagnostics.Write("debug", "同系列电影加载失败：" + ex.Message);
                return false;
            }
        }

        var collectionTask = PublishCollectionAsync(media);
        try
        {
            var enriched = await core.Tmdb.EnrichUncollectedMovie(media, token);
            if (!Current()) return;
            var latest = _model.SelectedMedia;
            // Keep a collection rail that resolved while the movie metadata was
            // still loading (or came from the clicked rail snapshot).
            UpdateDetail(enriched with
            {
                CollectionId = enriched.CollectionId ?? latest.CollectionId,
                CollectionTitle = latest.MovieCollection is { Length: > 0 } && !string.IsNullOrWhiteSpace(latest.CollectionTitle)
                    ? latest.CollectionTitle : enriched.CollectionTitle ?? latest.CollectionTitle,
                MovieCollection = latest.MovieCollection is { Length: > 0 } ? latest.MovieCollection : enriched.MovieCollection
            });
            if (enriched.CollectionId is not null && enriched.CollectionId != media.CollectionId)
                await PublishCollectionAsync(enriched);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            if (Current()) AppDiagnostics.Write("debug", "未入库电影 TMDB 补全失败：" + ex.Message);
        }
        await collectionTask;
    }

    private Task<DemoMedia> AttachMovieCollection(DemoMedia media, MediaServer? server, CancellationToken token)
    {
        if (App.DemoMode || App.Core is not { } core) return Task.FromResult(media);
        return MovieCollectionService.AttachAsync(media, core.Tmdb, server, core.FileLibrary, token);
    }
}
