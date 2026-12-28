using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Preview;
using Windows.Security.Credentials;

namespace OcPlayer.Windows.Services;

/// Owns the permanent file catalog. File sources never impersonate a media server.
internal sealed class FileLibraryService : IDisposable
{
    private readonly OcpCoreClient _core;
    private readonly TmdbSettings _tmdb;
    private readonly string _directory, _resource, _selectionPath;
    private Task? _setup;
    private readonly SemaphoreSlim _validation = new(1);
    private readonly SemaphoreSlim _creation = new(1);
    private readonly Dictionary<string, Task> _restores = [];
    public OcpFileLibrary Sdk { get; }
    public FileLibraryCapabilities? Capabilities { get; private set; }
    public FileLibrarySource[] Sources { get; private set; } = [];
    public FileLibrarySource? LocalSource => Sources.FirstOrDefault(x => x.Kind == "localFolder");
    public string? ActiveId { get; private set; }
    public FileLibrarySource? ActiveSource => Sources.FirstOrDefault(x => x.SourceId == ActiveId);
    public string? Error { get; private set; }
    public MediaLibrary[] Libraries { get; private set; } = [];
    public DemoMedia[] Latest { get; private set; } = [];
    public DemoMedia[] Resume { get; private set; } = [];
    public DemoMedia[] NextUp { get; private set; } = [];
    public event Action? Changed;

    public FileLibraryService(OcpCoreClient core, TmdbSettings tmdb, string directory, string resource)
    {
        _core = core; _tmdb = tmdb; _directory = directory; _resource = resource;
        _selectionPath = Path.Combine(directory, "file-library-selection.json");
        Sdk = new(core);
        try { if (File.Exists(_selectionPath)) ActiveId = JsonSerializer.Deserialize<string>(File.ReadAllText(_selectionPath)); }
        catch (Exception ex) when (ex is IOException or JsonException) { Error = "无法读取上次选择的文件媒体库，请重新选择媒体来源。"; }
        _tmdb.Changed += CredentialsChanged;
    }

    public async Task Setup(CancellationToken token = default)
    {
        _setup ??= Initialize();
        try { await _setup.WaitAsync(token); }
        catch when (_setup.IsFaulted) { _setup = null; throw; }
    }
    private async Task Initialize()
    {
        try
        {
            var caps = await Sdk.CapabilitiesAsync();
            if (!caps.SourceKinds.Contains("localFolder") || !caps.TmdbAccessValidation || caps.Aggregation)
                throw new InvalidOperationException("当前播放核心不支持文件媒体库，请更新应用。");
            await Sdk.OpenAsync(_directory);
            Capabilities = caps; await RefreshSources(); Error = null;
        }
        catch (Exception ex) { Error = "文件媒体库未就绪：" + ex.Message; throw; }
    }
    public async Task RefreshSources(CancellationToken token = default) => Sources = await Sdk.SourcesAsync(token);
    public void Select(string? sourceId)
    {
        if (sourceId is not null && !Sources.Any(x => x.SourceId == sourceId)) throw new InvalidOperationException("媒体来源已不存在。");
        File.WriteAllText(_selectionPath + ".tmp", JsonSerializer.Serialize(sourceId));
        File.Move(_selectionPath + ".tmp", _selectionPath, true);
        ActiveId = sourceId; Libraries = []; Latest = Resume = NextUp = []; Error = null;
    }
    public static string SourceLabel(string kind) => kind switch { "localFolder" => "本地文件夹", "webdav" => "WebDAV", "smb" => "SMB", _ => "文件媒体库" };
    public static string Revision(TmdbPreferences value) => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(value.ApiKey.Trim() + "\0" + value.ApiBase + "\0" + value.Language)));
    private void CredentialsChanged()
    {
        // Synchronous invalidation closes the gap before any old online result commits.
        PlaybackSession.Require(_core.Call("tmdb.access.invalidate"));
        Changed?.Invoke();
    }
    public async Task<FileLibraryValidation> Validate(string draft, CancellationToken token)
    {
        await Setup(token);
        await _validation.WaitAsync(token);
        try
        {
            var settings = _tmdb.Current;
            if (!settings.Configured) throw new InvalidOperationException("请先在 TMDB 设置中填写 API Key 或 Read Access Token。");
            var revision = Revision(settings);
            var receipt = await Sdk.ValidateAsync(settings.ApiKey, settings.ApiBase, revision, draft, token, settings.Language);
            if (revision != Revision(_tmdb.Current)) throw new InvalidOperationException("TMDB 配置已变更，请重新验证。");
            return receipt;
        }
        finally { _validation.Release(); }
    }
    public async Task EnsureOnline(CancellationToken token)
    {
        await Validate("windows-file-library-online", token);
    }
    public async Task ResumeOnlineWork(string sourceId, CancellationToken token)
    {
        if (!_tmdb.Current.Configured) return;
        await EnsureOnline(token);
        var runs = await Sdk.ScrapesAsync(sourceId, token);
        foreach (var run in runs.Where(x => x.Status is "queued" or "interrupted" or "waitingCredentials"))
            await Sdk.ControlScrapeAsync(sourceId, run.RunId, OcpFileLibrary.ScrapeAction.Resume, token);
    }

    public FileLibraryWebDavCredential? WebDavCredential(FileLibrarySource source) => ReadCredential<FileLibraryWebDavCredential>(source.AccessRef ?? source.SourceId);
    public FileLibrarySmbCredential? SmbCredential(FileLibrarySource source) => ReadCredential<FileLibrarySmbCredential>(source.AccessRef ?? source.SourceId);
    private T? ReadCredential<T>(string accessRef)
    {
        try { var credential = new PasswordVault().Retrieve(_resource, "file-library:" + accessRef); credential.RetrievePassword(); return JsonSerializer.Deserialize<T>(credential.Password); }
        catch (System.Runtime.InteropServices.COMException ex) when (ex.HResult == unchecked((int)0x80070490)) { return default; }
    }
    public void SaveCredential(string accessRef, object credential)
    {
        var json = JsonSerializer.Serialize(credential);
        var vault = new PasswordVault(); var name = "file-library:" + accessRef;
        vault.Add(new PasswordCredential(_resource, name, json));
        var saved = vault.Retrieve(_resource, name); saved.RetrievePassword();
        if (saved.Password != json) throw new IOException("远程连接凭据未能保存，请重试。");
    }
    private void RemoveCredential(string accessRef)
    {
        var vault = new PasswordVault();
        try { vault.Remove(vault.Retrieve(_resource, "file-library:" + accessRef)); }
        catch (System.Runtime.InteropServices.COMException ex) when (ex.HResult == unchecked((int)0x80070490)) { }
    }
    public async Task RestoreAccess(string sourceId, CancellationToken token)
    {
        var source = Sources.FirstOrDefault(x => x.SourceId == sourceId) ?? throw new InvalidOperationException("媒体来源已不存在。");
        if (source.Kind == "localFolder") return;
        if (!_restores.TryGetValue(sourceId, out var pending)) _restores[sourceId] = pending = Restore();
        try { await pending.WaitAsync(token); }
        catch when (pending.IsFaulted) { _restores.Remove(sourceId); throw; }
        async Task Restore()
        {
            if (source.Kind == "webdav") await Sdk.RestoreWebDavAsync(sourceId, source.RootPath, WebDavCredential(source) ?? throw new InvalidOperationException("请更新 WebDAV 连接凭据。"));
            else await Sdk.RestoreSmbAsync(sourceId, source.RootPath, SmbCredential(source) ?? throw new InvalidOperationException("请更新 SMB 连接凭据。"));
        }
    }
    public async Task UpdateConnection(FileLibrarySource source, object credential, CancellationToken token)
    {
        if (credential is FileLibraryWebDavCredential dav) await Sdk.RestoreWebDavAsync(source.SourceId, source.RootPath, dav, token);
        else await Sdk.RestoreSmbAsync(source.SourceId, source.RootPath, (FileLibrarySmbCredential)credential, token);
        SaveCredential(source.AccessRef ?? source.SourceId, credential);
        _restores[source.SourceId] = Task.CompletedTask;
    }
    public async Task<FileLibraryCreation> Create(FileLibraryCreate input, CancellationToken token)
    {
        await _creation.WaitAsync(token);
        try
        {
            await RefreshSources(token);
            if (input.Kind == "localFolder") input = input with { SourceId = LocalSource?.SourceId, SourceName = "本地媒体库" };
            var result = await Sdk.CreateAsync(input, token);
            if (input.Kind != "localFolder") _restores[result.Library.SourceId] = Task.CompletedTask;
            await RefreshSources(token); Changed?.Invoke(); return result;
        }
        finally { _creation.Release(); }
    }
    public async Task<FileLibraryCreation> CreateRemoteSource(FileLibraryCreate input, string accessRef, object credential, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        try
        {
            SaveCredential(accessRef, credential);
            return await Create(input, token);
        }
        catch
        {
            try
            {
                await RefreshSources();
                if (!Sources.Any(source => (source.AccessRef ?? source.SourceId) == accessRef)) RemoveCredential(accessRef);
            }
            catch (Exception ex) { AppDiagnostics.Write("warning", "无法确认或清理远程来源凭据：" + ex.GetType().Name); }
            throw;
        }
    }
    public async Task DeleteSource(string sourceId, CancellationToken token)
    {
        var source = Sources.First(x => x.SourceId == sourceId);
        await Sdk.DeleteSourceAsync(sourceId, token);
        if (source.Kind != "localFolder") RemoveCredential(source.AccessRef ?? sourceId);
        _restores.Remove(sourceId); await RefreshSources(token);
        if (ActiveId == sourceId) Select(null);
        Changed?.Invoke();
    }
    public void NotifyChanged() => Changed?.Invoke();

    public async Task RefreshHome(string sourceId, CancellationToken token)
    {
        await Setup(token);
        var libraries = await Sdk.LibrariesAsync(sourceId, token);
        var resume = await Sdk.ResumeAsync(sourceId, cancellation: token);
        var next = await Sdk.NextUpAsync(sourceId, cancellation: token);
        var latest = await Sdk.PageAsync(new(sourceId, Limit: 24, SortBy: "dateAdded", SortAscending: false), token);
        var projected = new List<MediaLibrary>();
        foreach (var library in libraries)
        {
            var covers = await Sdk.PageAsync(new(sourceId, library.LibraryId, Limit: 24), token);
            projected.Add(new(library.LibraryId, library.Name, "", library.Type,
                covers.Items.Select(Project).Select(x => x.Artwork).Where(x => x.Length > 0).Distinct().Take(4).ToArray()));
        }
        token.ThrowIfCancellationRequested(); if (ActiveId != sourceId) return;
        Libraries = projected.ToArray(); Latest = latest.Items.Select(Project).ToArray(); Resume = resume.Select(Project).ToArray();
        var continuing = resume.Select(x => x.SeriesId).Where(x => x is not null).ToHashSet();
        NextUp = next.Where(x => !continuing.Contains(x.SeriesId)).Select(Project).ToArray(); Error = null;
    }
    public async Task<BrowserPage> Browse(string sourceId, string? library, string query, LibrarySortSettings sort, int start, CancellationToken token, int limit = 60)
    {
        var page = await Sdk.PageAsync(new(sourceId, library, Search: query, StartIndex: start, Limit: Math.Clamp(limit, 1, 500),
            SortBy: sort.Field is "name" or "dateAdded" or "year" or "rating" ? sort.Field : "name", SortAscending: sort.Ascending,
            WatchState: sort.WatchState switch { "watched" => "played", "unwatched" => "unplayed", _ => "all" }), token);
        return new(page.Items.Select(Project).ToArray(), start, checked((int)page.TotalCount), start + page.Items.Length < page.TotalCount);
    }
    public async Task<FileLibraryItem[]> All(FileLibraryQuery query, CancellationToken token)
    {
        var result = new List<FileLibraryItem>();
        while (true)
        {
            var page = await Sdk.PageAsync(query with { StartIndex = result.Count, Limit = 500 }, token);
            result.AddRange(page.Items);
            if (page.Items.Length == 0 || result.Count >= page.TotalCount) return result.ToArray();
        }
    }
    public async Task<DemoMedia> Detail(DemoMedia media, CancellationToken token, string? seasonId = null)
    {
        var sourceId = media.FileSourceId ?? throw new InvalidOperationException("文件来源无效。");
        var detail = await Sdk.DetailAsync(sourceId, media.Id, token);
        var item = detail.Item;
        if (item.Kind is "episode" or "season" && item.SeriesId is { } seriesId)
        {
            seasonId ??= item.Kind == "episode" ? item.ParentId : item.ItemId;
            item = (await Sdk.DetailAsync(sourceId, seriesId, token)).Item;
        }
        var projected = Project(item);
        if (item.Kind != "series") return projected;
        var seasons = await All(new(sourceId, ParentId: item.ItemId), token);
        var selected = seasons.FirstOrDefault(x => x.ItemId == seasonId)
            ?? seasons.FirstOrDefault(x => x.SeasonNumber == media.SeasonNumber)
            ?? seasons.FirstOrDefault(x => x.SeasonNumber > 0) ?? seasons.FirstOrDefault();
        var episodes = selected is null ? [] : await All(new(sourceId, ParentId: selected.ItemId), token);
        return projected with
        {
            Seasons = seasons.Select(x => new DemoSeason(x.ItemId, SeasonTitle(x), x.SeasonNumber, Json.Text(x.Metadata ?? default, "overview"))).ToArray(),
            SelectedSeasonId = selected?.ItemId, SeasonNumber = selected?.SeasonNumber, EpisodeNumber = media.EpisodeNumber,
            SeasonOverview = Json.Text(selected?.Metadata ?? default, "overview"),
            Episodes = episodes.Where(x => x.Kind == "episode").Select(x =>
            {
                var e = Project(x);
                return new DemoEpisode(x.EpisodeNumber ?? 0, x.Title, e.StillArtwork, x.Playable, x.ItemId, x.SeasonNumber ?? 0,
                    e.Progress, e.DurationSeconds, e.Played, e.Description, Json.Text(x.Metadata ?? default, "air_date"));
            }).ToArray()
        };
    }
    public async Task<FileLibraryItem[]> LeafItems(string sourceId, string? libraryId, CancellationToken token)
    {
        var roots = await All(new(sourceId, libraryId), token);
        var leaves = roots.Where(x => x.Kind == "movie").ToList();
        foreach (var series in roots.Where(x => x.Kind == "series"))
            foreach (var season in await All(new(sourceId, ParentId: series.ItemId), token))
                leaves.AddRange((await All(new(sourceId, ParentId: season.ItemId), token)).Where(x => x.Kind == "episode"));
        return leaves.ToArray();
    }
    public async Task<PlaybackSource> Resolve(DemoMedia media, int episode, string? assetId, CancellationToken token)
    {
        var sourceId = media.FileSourceId!;
        var itemId = media.Kind == "series" ? media.Episodes?.FirstOrDefault(x => x.Number == episode && x.Available)?.MediaId : media.Id;
        if (itemId is null) throw new InvalidOperationException("当前没有可播放的剧集。");
        await RestoreAccess(sourceId, token);
        var detail = await Sdk.DetailAsync(sourceId, itemId, token);
        var asset = detail.Assets.FirstOrDefault(x => x.Available && (assetId is null || x.AssetId == assetId))
            ?? throw new InvalidOperationException("当前没有可用的播放文件，请检查目录或重新扫描。");
        var playback = await Sdk.PreparePlaybackAsync(sourceId, itemId, asset.AssetId, token);
        var lease = playback.LeaseId is { } leaseId ? new PlaybackLease(_core, leaseId) : null;
        try
        {
            token.ThrowIfCancellationRequested();
            var uri = new Uri(playback.Uri);
            if (!uri.IsFile && !(uri.Scheme == "http" && uri.Host == "127.0.0.1" && lease is not null))
                throw new InvalidOperationException("文件媒体库返回了无效的播放地址。");
            var progress = playback.Progress;
            var item = detail.Item;
            return new(itemId, item.Title, uri.IsFile ? uri.LocalPath : uri.AbsoluteUri, "file-library:" + sourceId,
                progress is { Played: false, Completed: false } ? progress.PositionSeconds : 0, playback.Headers,
                Metadata: new(Path.GetFileName(asset.RelativePath), asset.Size, progress?.DurationSeconds,
                    media.Kind == "series" ? media.Title : item.SeriesTitle ?? item.Title, media.OriginalTitle,
                    item.EpisodeNumber, item.SeasonNumber, media.Kind == "movie" ? media.TmdbId : null,
                    media.Kind == "series" ? media.TmdbId : null, item.Kind == "movie"),
                FileLibrarySourceId: sourceId, ResourceLease: lease);
        }
        catch { lease?.Dispose(); throw; }
    }
    public async Task<(DemoMedia Media, int Episode)?> NextEpisode(DemoMedia media, int episode, CancellationToken token)
    {
        if (media.Kind != "series" || media.SeasonNumber is null or 0) return null;
        var sourceId = media.FileSourceId!;
        foreach (var season in (media.Seasons ?? []).Where(x => x.Number >= media.SeasonNumber).OrderBy(x => x.Number))
        {
            var episodes = await All(new(sourceId, ParentId: season.Id), token);
            var next = episodes.Where(x => x.Playable && (x.SeasonNumber > media.SeasonNumber || x.EpisodeNumber > episode)).OrderBy(x => x.EpisodeNumber).FirstOrDefault();
            if (next is not null) return (await Detail(Project(next), token), next.EpisodeNumber ?? 1);
        }
        return null;
    }
    public DemoMedia Project(FileLibraryItem item)
    {
        var m = item.Metadata ?? default;
        string Image(string? path, string size = "w780") => string.IsNullOrWhiteSpace(path) ? "" : _tmdb.Current.ImageBase + "/" + size + "/" + path.TrimStart('/');
        var progress = item.Progress;
        var duration = progress?.DurationSeconds ?? Json.Number(m, "runtime") * 60;
        var percent = progress is { Played: true } or { Completed: true } ? 100 : duration > 0 ? Math.Clamp((progress?.PositionSeconds ?? 0) / duration * 100, 0, 100) : 0;
        var genres = Json.Get(m, "genres");
        var category = genres.ValueKind == JsonValueKind.Array ? string.Join(" / ", genres.EnumerateArray().Select(x => x.ValueKind == JsonValueKind.String ? x.GetString() : Json.Text(x, "name"))) : "";
        var poster = Image(Json.Text(m, "poster_path") is { Length: > 0 } p ? p : item.SeriesPosterPath, "w500");
        var backdrop = Image(Json.Text(m, "backdrop_path") is { Length: > 0 } b ? b : item.SeriesBackdropPath);
        var cast = Json.Get(m, "cast");
        var stills = new List<string>();
        var backdropPaths = Json.Get(m, "backdrops");
        if (backdropPaths.ValueKind == JsonValueKind.Array)
            foreach (var path in backdropPaths.EnumerateArray())
                if (path.ValueKind == JsonValueKind.String && path.GetString() is { Length: > 0 } value)
                    stills.Add(Image(value, "w780"));
        if (stills.Count == 0 && Json.Text(m, "backdrop_path") is { Length: > 0 } singleBackdrop)
            stills.Add(Image(singleBackdrop, "w1280"));
        var collectionId = (long)Json.Number(m, "collection_id");
        if (collectionId <= 0 && Json.Get(m, "belongs_to_collection") is { ValueKind: JsonValueKind.Object } belongs)
            collectionId = (long)Json.Number(belongs, "id");
        return new(item.ItemId, item.Kind == "season" ? SeasonTitle(item) : item.Title, Json.First(m, "original_title", "original_name"), item.Year?.ToString() ?? "",
            category, poster, Json.Text(m, "overview"), percent,
            item.EpisodeNumber is { } n ? $"S{item.SeasonNumber}E{n}" : null,
            duration > 0 ? (int)Math.Ceiling(Math.Max(0, duration - (progress?.PositionSeconds ?? 0)) / 60) : null,
            item.Kind, Image(Json.Text(m, "still_path")), backdrop, DurationSeconds: duration, DetailArtwork: backdrop,
            Cast: cast.ValueKind == JsonValueKind.Array ? cast.EnumerateArray().Select(x => new DemoPerson(Json.Text(x, "name"), Json.First(x, "character", "role"), Image(Json.Text(x, "profile_path"), "w185"))).ToArray() : null,
            SeriesId: item.SeriesId, SeasonId: item.Kind == "episode" ? item.ParentId : null, SeasonNumber: item.SeasonNumber, EpisodeNumber: item.EpisodeNumber,
            Played: progress is { Played: true } or { Completed: true }, CommunityRating: Json.Number(m, "vote_average") is > 0 and var rating ? rating : null,
            SeriesTitle: item.SeriesTitle, TmdbId: Json.Number(m, "id") is > 0 and var id ? (long)id : null,
            FileSourceId: item.SourceId, FileLibraryId: item.LibraryId, MatchStatus: item.MatchStatus,
            Stills: stills.Where(url => url.Length > 0).Distinct(StringComparer.Ordinal).ToArray(),
            CollectionId: collectionId > 0 ? collectionId : null,
            Playable: item.Browsable ?? (item.Kind is "series" or "season" ? true : item.Playable));
    }
    private static string SeasonTitle(FileLibraryItem item) => item.Title.StartsWith("Season ") && item.SeasonNumber is { } n ? n == 0 ? "特别篇" : $"第 {n} 季" : item.Title;
    private sealed class PlaybackLease(OcpCoreClient core, string id) : IDisposable
    {
        private int _released;
        public void Dispose() { if (Interlocked.Exchange(ref _released, 1) == 0) PlaybackSession.Require(core.Call("library.playback.release", new { leaseId = id })); }
    }
    public void Dispose() => _tmdb.Changed -= CredentialsChanged;
}
