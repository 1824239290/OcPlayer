using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace OcPlayer.Windows.Services;

// Cache only catalog metadata. Credentials and signed image parameters are never persisted.
internal sealed class BrowserCache(ServerProfile profile)
{
    private static readonly ConcurrentDictionary<string, long> LatestWrites = new(StringComparer.OrdinalIgnoreCase);
    private static long _writeSequence;
    public const long CapacityBytes = 128L * 1024 * 1024;
    public static string DirectoryPath => Path.Combine(AppPaths.DataDirectory, "browser-cache");
    private static string Hash(string value) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(value)));
    private string ServerDirectory => Path.Combine(DirectoryPath, Hash(profile.Id));
    public long Revision => Interlocked.Read(ref CacheFiles.For(ServerDirectory).Generation);
    public static long UsedBytes => CacheFiles.UsedBytes(DirectoryPath, CacheFiles.HashedJson);
    private string FileName(string key)
    {
        return Path.Combine(ServerDirectory, Hash(profile.UserId ?? ""), Hash(key) + ".json");
    }
    public (T Value, DateTimeOffset SavedAt)? Read<T>(string key) where T : class
    {
        try
        {
            var path = FileName(key); AppPaths.RejectReparsePoints(path, DirectoryPath);
            var node = JsonNode.Parse(File.ReadAllText(path))!;
            var saved = node["savedAt"]!.GetValue<DateTimeOffset>();
            var value = Transform(node["value"], true)?.Deserialize<T>(MediaServer.JsonOptions);
            return value is null ? null : (value, saved);
        }
        catch (Exception ex) when (ex is IOException or JsonException or UnauthorizedAccessException or InvalidOperationException) { return null; }
    }
    public Task<(T Value, DateTimeOffset SavedAt)?> ReadAsync<T>(string key, CancellationToken token = default) where T : class =>
        Task.Run(() => Read<T>(key), token).WaitAsync(token);

    public Task SaveAsync<T>(string key, T value, long? revision = null)
    {
        var generation = revision ?? Revision;
        var path = FileName(key);
        var sequence = Interlocked.Increment(ref _writeSequence);
        LatestWrites[path] = sequence;
        return Task.Run(() => SaveCore(key, value, generation, sequence));
    }
    public void Save<T>(string key, T value, long? revision = null)
        => SaveCore(key, value, revision);

    public void Delete(string key)
    {
        var path = FileName(key);
        try
        {
            var state = CacheFiles.For(ServerDirectory);
            lock (state.Gate)
            {
                AppPaths.RejectReparsePoints(path, DirectoryPath);
                if (File.Exists(path)) File.Delete(path);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidOperationException) { System.Diagnostics.Debug.WriteLine(ex.Message); }
    }

    private void SaveCore<T>(string key, T value, long? revision, long? sequence = null)
    {
        var path = FileName(key);
        try
        {
            var state = CacheFiles.For(ServerDirectory);
            lock (state.Gate)
            {
                if (revision is not null && revision != state.Generation) return;
                if (sequence is not null && LatestWrites.GetValueOrDefault(path) != sequence) return;
                AppPaths.RejectReparsePoints(path, DirectoryPath); Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                var envelope = new JsonObject { ["savedAt"] = DateTimeOffset.UtcNow, ["value"] = Transform(JsonSerializer.SerializeToNode(value, MediaServer.JsonOptions), false) };
                var temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
                try { File.WriteAllText(temp, envelope.ToJsonString()); File.Move(temp, path, true); }
                finally { if (File.Exists(temp)) File.Delete(temp); }
            }
            CacheFiles.Prune(DirectoryPath, CapacityBytes, CacheFiles.HashedJson, TimeSpan.FromDays(30), path);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { System.Diagnostics.Debug.WriteLine(ex.Message); }
        finally
        {
            if (sequence is { } completed) ((ICollection<KeyValuePair<string, long>>)LatestWrites).Remove(new(path, completed));
        }
    }
    public static void ClearServer(string serverId)
    {
        var directory = Path.Combine(DirectoryPath, Hash(serverId)); var state = CacheFiles.For(directory);
        lock (state.Gate) { state.Generation++; CacheFiles.Clear(directory, CacheFiles.HashedJson); }
    }
    public static void Maintain()
    {
        // Old flat cache files cannot be attributed to a server/account. They are
        // disposable and are invalidated once by the new scoped layout.
        AppPaths.RejectReparsePoints(DirectoryPath, AppPaths.DataDirectory);
        if (Directory.Exists(DirectoryPath))
            foreach (var file in new DirectoryInfo(DirectoryPath).EnumerateFiles("*.json"))
                if ((file.Attributes & FileAttributes.ReparsePoint) == 0) file.Delete();
        CacheFiles.Prune(DirectoryPath, CapacityBytes, CacheFiles.HashedJson, TimeSpan.FromDays(30), force: true);
    }
    private static readonly string[] SecretQueryKeys = ["api_key", "token", "access_token", "x-emby-token"];

    private JsonNode? Transform(JsonNode? value, bool restore)
    {
        if (value is JsonObject obj)
        {
            foreach (var key in obj.Select(x => x.Key).ToArray())
            {
                var child = obj[key];
                if (child is JsonObject or JsonArray) Transform(child, restore);
                else if (child is JsonValue scalar && TryRewriteUrl(scalar, restore, out var rewritten))
                    obj[key] = JsonValue.Create(rewritten);
            }
        }
        else if (value is JsonArray array)
        {
            for (var i = 0; i < array.Count; i++)
            {
                var child = array[i];
                if (child is JsonObject or JsonArray) Transform(child, restore);
                else if (child is JsonValue scalar && TryRewriteUrl(scalar, restore, out var rewritten))
                    array[i] = JsonValue.Create(rewritten);
            }
        }
        else if (value is JsonValue scalar && TryRewriteUrl(scalar, restore, out var rewritten))
            return JsonValue.Create(rewritten);
        return value;
    }

    private bool TryRewriteUrl(JsonValue scalar, bool restore, out string? rewritten)
    {
        rewritten = null;
        if (!scalar.TryGetValue<string>(out var text)
            || !Uri.TryCreate(text, UriKind.Absolute, out var uri)
            || uri.Scheme is not ("http" or "https"))
            return false;
        var url = new UriBuilder(uri);
        var query = uri.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries)
            .Where(x => !SecretQueryKeys.Contains(Uri.UnescapeDataString(x.Split('=')[0]), StringComparer.OrdinalIgnoreCase)).ToList();
        if (restore && !string.IsNullOrEmpty(profile.Token) && uri.AbsolutePath.Contains("/Images/", StringComparison.OrdinalIgnoreCase)
            && profile.AllAddresses.Any(x => text.StartsWith(x.TrimEnd('/') + "/", StringComparison.OrdinalIgnoreCase)))
            query.Add("api_key=" + Uri.EscapeDataString(profile.Token));
        url.Query = string.Join("&", query);
        rewritten = url.Uri.AbsoluteUri;
        return true;
    }
}

internal sealed record BrowserPage(OcPlayer.Windows.Preview.DemoMedia[] Items, int StartIndex, int? TotalCount, bool HasMore)
{
    public int NextIndex => StartIndex + Items.Length;
}
