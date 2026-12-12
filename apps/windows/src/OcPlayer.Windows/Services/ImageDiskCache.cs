using System.Buffers;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;

namespace OcPlayer.Windows.Services;

internal static class ImageDiskCache
{
    public const long CapacityBytes = 512L * 1024 * 1024;
    private static readonly HttpClient Http = new(new SocketsHttpHandler
    {
        PooledConnectionLifetime = TimeSpan.FromMinutes(2),
        MaxConnectionsPerServer = 8,
        AutomaticDecompression = DecompressionMethods.All
    })
    { Timeout = TimeSpan.FromSeconds(20) };
    private static readonly SemaphoreSlim Gate = new(6);
    private sealed class InflightEntry
    {
        public InflightEntry(string requestUrl, string? authorization, Func<InflightEntry, Task<string?>> factory)
        {
            RequestUrl = requestUrl;
            Authorization = authorization;
            LazyTask = new Lazy<Task<string?>>(() => factory(this));
        }
        public string RequestUrl { get; }
        public string? Authorization { get; }
        public Lazy<Task<string?>> LazyTask { get; }
    }
    private static readonly Dictionary<string, InflightEntry> Inflight = [];
    private static readonly Dictionary<string, (string Auth, string PathPrefix)> OriginAuth = new(StringComparer.OrdinalIgnoreCase);
    private static readonly object Sync = new();
    private static bool _clearing;
    private static long _generation;
    private static volatile string? _verifiedDirectory;
    private static int _pruneQueued;
    private static int _originAuthVersion;
    internal static int OriginAuthVersion => Volatile.Read(ref _originAuthVersion);
    public static int RegisterOriginAuthorization(Uri origin, string? authorizationHeader, string? pathPrefix = null)
    {
        var key = $"{origin.Scheme}://{origin.Authority}";
        var normalizedPrefix = string.IsNullOrWhiteSpace(pathPrefix) ? "/" : pathPrefix.Trim();
        if (!normalizedPrefix.StartsWith('/')) normalizedPrefix = "/" + normalizedPrefix;
        if (!normalizedPrefix.EndsWith('/')) normalizedPrefix += "/";
        lock (Sync)
        {
            var changed = false;
            if (string.IsNullOrWhiteSpace(authorizationHeader))
            {
                changed = OriginAuth.Remove(key);
            }
            else
            {
                var next = (authorizationHeader, normalizedPrefix);
                if (!OriginAuth.TryGetValue(key, out var existing) || existing != next)
                {
                    OriginAuth[key] = next;
                    changed = true;
                }
            }
            if (changed) _originAuthVersion++;
            return _originAuthVersion;
        }
    }
    public static void ClearOriginAuthorizations()
    {
        lock (Sync)
        {
            OriginAuth.Clear();
            _originAuthVersion++;
        }
    }
    private static string? AuthorizationForLocked(Uri uri)
    {
        var key = $"{uri.Scheme}://{uri.Authority}";
        if (!OriginAuth.TryGetValue(key, out var entry)) return null;
        return uri.AbsolutePath.StartsWith(entry.PathPrefix, StringComparison.OrdinalIgnoreCase) ? entry.Auth : null;
    }
    private static string? AuthorizationFor(Uri uri)
    {
        lock (Sync) return AuthorizationForLocked(uri);
    }
    public static string DirectoryPath => Path.Combine(AppPaths.DataDirectory, "Images");
    public static long UsedBytes => CacheFiles.UsedBytes(DirectoryPath, x => x.Extension == ".image");
    public static void Maintain() => CacheFiles.Prune(DirectoryPath, CapacityBytes, x => x.Extension == ".image", force: true);
    private static string CacheKeySource(Uri uri)
    {
        if (string.IsNullOrEmpty(uri.Query)) return uri.AbsoluteUri;
        var raw = uri.Query;
        if (!raw.Contains("api_key=", StringComparison.OrdinalIgnoreCase)) return uri.AbsoluteUri;
        var kept = new List<string>();
        foreach (var part in raw[1..].Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            if (part.StartsWith("api_key=", StringComparison.OrdinalIgnoreCase)) continue;
            kept.Add(part);
        }
        var builder = new UriBuilder(uri) { Query = kept.Count > 0 ? string.Join('&', kept) : "" };
        return builder.Uri.AbsoluteUri;
    }

    public static async Task<string> Resolve(string url, CancellationToken token = default)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https")) return url;
        var directory = DirectoryPath;
        var key = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(CacheKeySource(uri))));
        var path = Path.Combine(directory, key + ".image");
        var requestUrl = uri.AbsoluteUri;
        for (var attempt = 0; attempt < 2; attempt++)
        {
            token.ThrowIfCancellationRequested();
            InflightEntry entry;
            bool coalescedDifferentUrl;
            Task<string?> task;
            lock (Sync)
            {
                if (_clearing) return url;
                if (Inflight.TryGetValue(path, out var existing))
                {
                    entry = existing;
                    coalescedDifferentUrl = !string.Equals(existing.RequestUrl, requestUrl, StringComparison.Ordinal);
                }
                else
                {
                    var generation = _generation;
                    var authorization = AuthorizationForLocked(uri);
                    // Start the entire pipeline off the dispatcher, including cache
                    // maintenance and synchronous file metadata/rename operations.
                    entry = new InflightEntry(requestUrl, authorization, self => Task.Run(() => ResolveOrDownload(uri, directory, path, generation, self)));
                    Inflight.Add(path, entry);
                    coalescedDifferentUrl = false;
                }
                task = entry.LazyTask.Value;
            }
            string? resolved;
            try { resolved = await task.WaitAsync(token); }
            finally
            {
                lock (Sync)
                {
                    if (task.IsCompleted && Inflight.TryGetValue(path, out var current) && ReferenceEquals(current, entry))
                        Inflight.Remove(path);
                }
            }
            if (resolved is not null) return resolved;
            // If we coalesced onto an in-flight download using a different request URL
            // (for example, an older api_key token) or an outdated origin Authorization
            // header (fnOS token refresh), retry once with current credentials instead
            // of inheriting the failure or leaking another caller's URL.
            var latestAuth = AuthorizationFor(uri);
            var authUpdated = !string.IsNullOrEmpty(latestAuth) && !string.Equals(latestAuth, entry.Authorization, StringComparison.Ordinal);
            if (!coalescedDifferentUrl && !authUpdated) return url;
        }
        return url;
    }
    private static async Task<string?> ResolveOrDownload(Uri uri, string directory, string path, long generation, InflightEntry entry)
    {
        try
        {
            try
            {
                if (!string.Equals(_verifiedDirectory, directory, StringComparison.OrdinalIgnoreCase))
                {
                    AppPaths.RejectReparsePoints(directory, AppPaths.DataDirectory);
                    _verifiedDirectory = directory;
                }
                if (File.Exists(path))
                {
                    if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
                        throw new IOException("数据操作不支持符号链接或目录联接。");
                    var now = DateTime.UtcNow;
                    if (now - File.GetLastWriteTimeUtc(path) > TimeSpan.FromHours(1))
                    {
                        try { File.SetLastWriteTimeUtc(path, now); }
                        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
                    }
                    lock (Sync)
                    {
                        if (generation != _generation) return null;
                    }
                    return path;
                }
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return null; }

            await Gate.WaitAsync().ConfigureAwait(false);
            var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            var downloaded = false;
            try
            {
                if (File.Exists(path))
                {
                    lock (Sync)
                    {
                        if (generation != _generation) return null;
                    }
                    return path;
                }
                Directory.CreateDirectory(directory);
                using var request = new HttpRequestMessage(HttpMethod.Get, uri);
                request.Headers.TryAddWithoutValidation("User-Agent", RuntimeSettings.Current.EffectiveUserAgent);
                if (AuthorizationFor(uri) is { Length: > 0 } auth)
                    request.Headers.TryAddWithoutValidation("Authorization", auth);
                using var response = await Http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead).ConfigureAwait(false);
                response.EnsureSuccessStatusCode();
                if (response.Content.Headers.ContentLength > 32 * 1024 * 1024) throw new IOException("图片超出缓存单项限制。");
                var buffer = ArrayPool<byte>.Shared.Rent(64 * 1024);
                try
                {
                    await using var source = await response.Content.ReadAsStreamAsync().ConfigureAwait(false);
                    await using var destination = File.Create(temporary);
                    long bytes = 0; int read;
                    while ((read = await source.ReadAsync(buffer).ConfigureAwait(false)) > 0)
                    {
                        bytes += read;
                        if (bytes > 32 * 1024 * 1024) throw new IOException("图片超出缓存单项限制。");
                        await destination.WriteAsync(buffer.AsMemory(0, read)).ConfigureAwait(false);
                    }
                }
                finally { ArrayPool<byte>.Shared.Return(buffer); }
                bool stale;
                lock (Sync) stale = generation != _generation;
                if (stale) return null;
                File.Move(temporary, path, true);
                lock (Sync) stale = generation != _generation;
                if (stale)
                {
                    try { File.Delete(path); } catch { }
                    return null;
                }
                downloaded = true;
                return path;
            }
            catch (Exception ex) when (ex is HttpRequestException or IOException or UnauthorizedAccessException or TaskCanceledException) { return null; }
            finally
            {
                try
                {
                    try { if (File.Exists(temporary)) File.Delete(temporary); }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
                }
                finally
                {
                    Gate.Release();
                    if (downloaded && Interlocked.CompareExchange(ref _pruneQueued, 1, 0) == 0)
                    {
                        _ = Task.Run(() =>
                        {
                            try { CacheFiles.Prune(directory, CapacityBytes, x => x.Extension == ".image", protect: path); }
                            finally { Interlocked.Exchange(ref _pruneQueued, 0); }
                        });
                    }
                }
            }
        }
        finally
        {
            lock (Sync)
            {
                if (Inflight.TryGetValue(path, out var current) && ReferenceEquals(current, entry))
                    Inflight.Remove(path);
            }
        }
    }
    public static async Task Clear()
    {
        Task<string?>[] pending; var directory = DirectoryPath;
        lock (Sync)
        {
            if (_clearing) throw new InvalidOperationException("图片缓存正在清理。");
            _clearing = true; _generation++; _verifiedDirectory = null; pending = Inflight.Values.Select(x => x.LazyTask.Value).ToArray();
        }
        try
        {
            try { await Task.WhenAll(pending); } catch (Exception) { /* Failed downloads cannot prevent deletion. */ }
            await Task.Run(() => CacheFiles.Clear(directory, x => x.Extension == ".image"));
        }
        finally { lock (Sync) _clearing = false; }
    }
}
