using OcPlayer.Windows.Preview;

namespace OcPlayer.Windows.Services;

/// <summary>
/// Resolve a movie's TMDB collection into the "同系列电影" rail. Local members
/// come from existing TMDB links first, then from an exact TMDB-id search in
/// the active server or file library. Members not in the library remain
/// visible as TMDB placeholders.
/// </summary>
internal static class MovieCollectionService
{
    public static async Task<DemoMedia> AttachAsync(DemoMedia media, TmdbService tmdb,
        MediaServer? server, FileLibraryService? files, CancellationToken token)
    {
        if (media.Kind != "movie" || media.CollectionId is not long collectionId
            || !tmdb.Settings.Current.Configured) return media;
        try
        {
            var collection = await tmdb.Collection(collectionId, token);
            if (collection is null) return media;
            var ordered = collection.Parts
                .GroupBy(part => part.Id).Select(group => group.First())
                .OrderBy(part => string.IsNullOrWhiteSpace(part.ReleaseDate))
                .ThenBy(part => part.ReleaseDate, StringComparer.Ordinal)
                .ThenBy(part => part.Id)
                .ToArray();
            if (ordered.Length <= 1) return media with { CollectionTitle = collection.Title, MovieCollection = [] };
            var entries = new List<DemoMovieCollectionEntry>(ordered.Length);
            foreach (var part in ordered)
            {
                token.ThrowIfCancellationRequested();
                var local = await ResolveMemberAsync(part, media, tmdb, server, files, token);
                entries.Add(MapEntry(part, local, tmdb, tmdb.Settings.Current));
            }
            return media with { CollectionTitle = collection.Title, MovieCollection = entries.ToArray() };
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception ex)
        {
            AppDiagnostics.Write("debug", "同系列电影加载失败：" + ex.Message);
            return media;
        }
    }

    private static async Task<DemoMedia?> ResolveMemberAsync(TmdbCollectionPart part, DemoMedia current,
        TmdbService tmdb, MediaServer? server, FileLibraryService? files, CancellationToken token)
    {
        if (!current.IsUncollected && current.TmdbId == part.Id) return current;
        var terms = new[] { part.Title, part.OriginalTitle }
            .Where(title => !string.IsNullOrWhiteSpace(title))
            .Select(title => title.Trim())
            .Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        var activeFileSourceId = current.FileSourceId ?? (current.IsUncollected ? files?.ActiveId : null);
        if (activeFileSourceId is { Length: > 0 } sourceId)
        {
            if (files is null) return null;
            foreach (var term in terms)
            {
                token.ThrowIfCancellationRequested();
                try
                {
                    var page = await files.Browse(sourceId, null, term, new LibrarySortSettings(), 0, token, 20);
                    var match = page.Items.FirstOrDefault(item => item.Kind == "movie" && item.TmdbId == part.Id);
                    if (match is not null) return match;
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception ex) when (ex is not OutOfMemoryException)
                {
                    AppDiagnostics.Write("debug", $"同系列电影文件库搜索失败（{part.Id}）：{ex.Message}");
                }
            }
            return null;
        }
        if (server is null) return null;
        foreach (var id in tmdb.LinkedItemIDs(server.Profile.Id, part.Id))
        {
            token.ThrowIfCancellationRequested();
            if (id == current.Id) return current;
            try
            {
                var item = await server.Request("browse.detail", new { itemId = id }, token);
                var member = server.Project(item);
                if (member.Kind == "movie" && member.TmdbId == part.Id) return member;
            }
            catch (OperationCanceledException) { throw; }
            catch (ServerConnectionException) { }
        }
        foreach (var term in terms)
        {
            token.ThrowIfCancellationRequested();
            try
            {
                var page = await server.BrowsePage(null, term, new LibrarySortSettings(), 0, token);
                var match = page.Items.FirstOrDefault(item => item.Kind == "movie" && item.TmdbId == part.Id);
                if (match is not null) return match;
            }
            catch (OperationCanceledException) { throw; }
            catch (ServerConnectionException) { }
        }
        return null;
    }

    private static DemoMovieCollectionEntry MapEntry(TmdbCollectionPart part, DemoMedia? local,
        TmdbService tmdb, TmdbPreferences preferences)
    {
        var title = preferences.PreferText && !string.IsNullOrWhiteSpace(part.Title)
            ? part.Title.Trim()
            : local is { Title.Length: > 0 } ? local.Title
            : !string.IsNullOrWhiteSpace(part.Title) ? part.Title.Trim()
            : !string.IsNullOrWhiteSpace(part.OriginalTitle) ? part.OriginalTitle.Trim()
            : "未命名影片";
        var overview = preferences.PreferText && !string.IsNullOrWhiteSpace(part.Overview)
            ? part.Overview.Trim()
            : local is { Description.Length: > 0 } ? local.Description : part.Overview;
        var year = part.Year ?? (int.TryParse(local?.Year, out var parsed) ? parsed : null);
        var tmdbStill = part.BackdropPath.Length > 0 ? tmdb.Image(part.BackdropPath, "w780")
            : part.PosterPath.Length > 0 ? tmdb.Image(part.PosterPath, "w780") : "";
        var localStill = local is null ? "" : FirstNonEmpty(local.DetailArtwork, local.BackdropArtwork,
            local.StillArtwork, local.Artwork);
        var artwork = local is null ? tmdbStill
            : preferences.ReplaceImages || localStill.Length == 0 ? tmdbStill : localStill;
        if (artwork.Length == 0) artwork = localStill;
        return new(part.Id, title, overview, year, artwork, local, part.VoteAverage);
    }

    private static string FirstNonEmpty(params string[] values) =>
        values.FirstOrDefault(value => !string.IsNullOrWhiteSpace(value)) ?? "";
}
