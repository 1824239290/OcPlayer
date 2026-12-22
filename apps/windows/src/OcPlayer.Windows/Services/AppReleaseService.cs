using System.Net;
using System.Net.Http;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace OcPlayer.Windows.Services;

internal enum UpdateChannel
{
    Stable,
    Preview
}

internal sealed record AppUpdateAsset(string Name, string Url, long Size, string? Sha256);

internal sealed record AppRelease(string Tag, DateTimeOffset? PublishedAt, string Notes, string DownloadUrl,
    AppUpdateAsset? Installer = null, string? ChecksumUrl = null)
{
    public string Version => AppReleaseService.NormalizeTag(Tag);
    public bool IsNewer => AppReleaseService.CompareVersions(Tag, AppReleaseService.CurrentReleaseTag) > 0;
    // Historical Windows releases saved their normalized version before full tags were retained.
    public bool IsIgnored => AppReleaseService.IgnoredVersion == Tag
        || Tag.StartsWith("windows/", StringComparison.Ordinal) && AppReleaseService.IgnoredVersion == Version;
}
internal static class AppReleaseService
{
    private static readonly object CheckLock = new();
    private static long channelGeneration;
    private static readonly HttpClient Http = new(new SocketsHttpHandler
    {
        PooledConnectionLifetime = TimeSpan.FromMinutes(2),
        AutomaticDecompression = DecompressionMethods.All
    })
    { Timeout = TimeSpan.FromSeconds(15) };
    public static string Version => typeof(AppReleaseService).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion.Split('+')[0]
        ?? typeof(AppReleaseService).Assembly.GetName().Version?.ToString() ?? "0.0.0";
    public static string CurrentReleaseTag
    {
        get
        {
            var metadata = typeof(AppReleaseService).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
                .FirstOrDefault(x => string.Equals(x.Key, "ReleaseTag", StringComparison.OrdinalIgnoreCase))?.Value;
            return IsWindowsTag(metadata ?? "") ? metadata! : "v" + Version;
        }
    }
    public static UpdateChannel Channel
    {
        get => string.Equals(RuntimeSettings.Current.UpdateChannel, "preview", StringComparison.OrdinalIgnoreCase) ? UpdateChannel.Preview : UpdateChannel.Stable;
        set
        {
            var channelValue = value == UpdateChannel.Preview ? "preview" : "stable";
            if (string.Equals(RuntimeSettings.Current.UpdateChannel, channelValue, StringComparison.OrdinalIgnoreCase)) return;
            RuntimeSettings.Save(RuntimeSettings.Current with { UpdateChannel = channelValue });
            lock (CheckLock)
            {
                channelGeneration++;
                Latest = null;
            }
        }
    }
    public static string Build
    {
        get
        {
            var informationalVersion = typeof(AppReleaseService).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
            var buildMetadata = informationalVersion?.Split('+').FirstOrDefault(part => part.StartsWith("build.", StringComparison.OrdinalIgnoreCase));
            if (buildMetadata is not null)
            {
                var buildNumber = buildMetadata["build.".Length..].Split('.')[0];
                if (int.TryParse(buildNumber, out _)) return buildNumber;
            }
            return typeof(AppReleaseService).Assembly.GetName().Version?.ToString() ?? "未知";
        }
    }
    public static string DisplayVersion => $"{CurrentReleaseTag} · Build {Build}";
    private static string StatePath => Path.Combine(AppPaths.DataDirectory, "ignored-release.txt");
    public static string? IgnoredVersion { get { try { return File.Exists(StatePath) ? File.ReadAllText(StatePath).Trim() : null; } catch (IOException) { return null; } } }
    public static AppRelease? Latest { get; private set; }
    public static void Ignore(string version) { Directory.CreateDirectory(Path.GetDirectoryName(StatePath)!); File.WriteAllText(StatePath, version); }
    public static async Task<AppRelease?> Check(CancellationToken token = default)
    {
        UpdateChannel selectedChannel;
        long generation;
        lock (CheckLock)
        {
            selectedChannel = Channel;
            generation = ++channelGeneration;
            Latest = null;
        }
        string? feed = Environment.GetEnvironmentVariable("OCP_UPDATE_FEED") ?? "https://api.github.com/repos/1824239290/OcPlayer/releases?per_page=50";
        if (!Uri.TryCreate(feed, UriKind.Absolute, out var initialUri)
            || !(initialUri.Scheme == "https" || (initialUri.Scheme == "http" && initialUri.IsLoopback)))
            throw new InvalidOperationException("更新服务地址必须使用 HTTPS。");
        AppRelease? latest = null;
        var visited = new HashSet<string>(StringComparer.Ordinal);
        const int maxPages = 20;
        while (feed is not null)
        {
            if (visited.Count >= maxPages) break;
            if (!visited.Add(feed)) throw new InvalidOperationException("更新服务返回了重复的分页地址。");
            using var request = new HttpRequestMessage(HttpMethod.Get, feed); request.Headers.TryAddWithoutValidation("User-Agent", RuntimeSettings.Current.EffectiveUserAgent);
            using var response = await Http.SendAsync(request, token);
            if (response.StatusCode == System.Net.HttpStatusCode.NotFound) break;
            response.EnsureSuccessStatusCode(); using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(token));
            var release = ParseRelease(document.RootElement, selectedChannel);
            if (release is not null && (latest is null || CompareVersions(release.Version, latest.Version) > 0)) latest = release;
            string? next = null;
            if (response.Headers.TryGetValues("Link", out var links))
            {
                var match = Regex.Match(string.Join(",", links), @"<([^>]+)>;\s*rel=""next""");
                if (match.Success)
                {
                    var currentUri = new Uri(feed); var nextUri = new Uri(currentUri, match.Groups[1].Value);
                    if (nextUri.Scheme != currentUri.Scheme || nextUri.Authority != currentUri.Authority) throw new InvalidOperationException("更新服务返回了跨站分页地址。");
                    next = nextUri.AbsoluteUri;
                }
            }
            feed = next;
        }
        lock (CheckLock)
        {
            if (generation != channelGeneration || selectedChannel != Channel) return null;
            Latest = latest;
        }
        return latest;
    }
    private static AppRelease? ParseRelease(JsonElement data, UpdateChannel selectedChannel)
    {
        if (data.ValueKind == JsonValueKind.Array)
        {
            JsonElement? selected = null;
            foreach (var release in data.EnumerateArray())
            {
                if (release.ValueKind != JsonValueKind.Object) continue;
                var candidateTag = Json.Text(release, "tag_name");
                var candidatePrerelease = release.TryGetProperty("prerelease", out var candidatePrereleaseValue) && candidatePrereleaseValue.ValueKind == JsonValueKind.True;
                var candidateDraft = release.TryGetProperty("draft", out var candidateDraftValue) && candidateDraftValue.ValueKind == JsonValueKind.True;
                if (candidateDraft || (selectedChannel == UpdateChannel.Stable && (candidatePrerelease || candidateTag.Split('+')[0].Contains('-')))
                    || !IsWindowsTag(candidateTag) || !HasWindowsAsset(release)) continue;
                if (selected is null || CompareVersions(candidateTag, Json.Text(selected.Value, "tag_name")) > 0) selected = release;
            }
            if (selected is null) return null;
            data = selected.Value;
        }
        if (data.ValueKind != JsonValueKind.Object) return null;
        var tag = Json.Text(data, "tag_name");
        var prerelease = data.TryGetProperty("prerelease", out var prereleaseValue) && prereleaseValue.ValueKind == JsonValueKind.True;
        var draft = data.TryGetProperty("draft", out var draftValue) && draftValue.ValueKind == JsonValueKind.True;
        if (draft || (selectedChannel == UpdateChannel.Stable && (prerelease || tag.Split('+')[0].Contains('-')))
            || !IsWindowsTag(tag) || !HasWindowsAsset(data)) return null;
        var url = Json.Text(data, "html_url");
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || !(uri.Scheme == "https" || (uri.Scheme == "http" && uri.IsLoopback))) throw new InvalidOperationException("更新服务返回了无效的下载地址。");
        return new(tag, DateTimeOffset.TryParse(Json.Text(data, "published_at"), out var date) ? date : null, Json.Text(data, "body"), uri.AbsoluteUri,
            FindInstallerAsset(data), FindChecksumUrl(data));
    }
    internal static string NormalizeTag(string value) => value.StartsWith("windows/", StringComparison.Ordinal) ? value["windows/".Length..] : value;
    private static bool IsWindowsTag(string value) => Regex.IsMatch(value, @"^(?:windows/)?v\d+\.\d+\.\d+(?:\.\d+)?(?:-[A-Za-z0-9.-]+)?(?:\+[A-Za-z0-9.-]+)?$");
    private static bool HasWindowsAsset(JsonElement release)
    {
        if (!release.TryGetProperty("assets", out var assets) || assets.ValueKind != JsonValueKind.Array) return false;
        foreach (var asset in assets.EnumerateArray())
        {
            if (asset.ValueKind != JsonValueKind.Object) continue;
            var name = Json.Text(asset, "name").ToLowerInvariant();
            if (name.Contains("arm64") && RuntimeInformation.OSArchitecture != Architecture.Arm64) continue;
            if (name.EndsWith("-setup.exe", StringComparison.Ordinal)
                || name.Contains("windows") && (name.EndsWith(".exe", StringComparison.Ordinal) || name.EndsWith(".msix", StringComparison.Ordinal))) return true;
        }
        return false;
    }

    private static AppUpdateAsset? FindInstallerAsset(JsonElement release)
    {
        if (!release.TryGetProperty("assets", out var assets) || assets.ValueKind != JsonValueKind.Array) return null;
        foreach (var asset in assets.EnumerateArray())
        {
            if (asset.ValueKind != JsonValueKind.Object) continue;
            var originalName = Json.Text(asset, "name");
            var name = originalName.ToLowerInvariant();
            if (name.Contains("arm64") && RuntimeInformation.OSArchitecture != Architecture.Arm64) continue;
            if (!(name.EndsWith("-setup.exe", StringComparison.Ordinal)
                || name.Contains("windows") && name.EndsWith(".exe", StringComparison.Ordinal))) continue;
            if (!Uri.TryCreate(Json.Text(asset, "browser_download_url"), UriKind.Absolute, out var url)
                || !(url.Scheme == "https" || (url.Scheme == "http" && url.IsLoopback))) continue;
            var size = asset.TryGetProperty("size", out var sizeValue) && sizeValue.ValueKind == JsonValueKind.Number && sizeValue.TryGetInt64(out var parsedSize)
                ? parsedSize : 0;
            return new(originalName, url.AbsoluteUri, size, ParseSha256Digest(Json.Text(asset, "digest")));
        }
        return null;
    }

    private static string? FindChecksumUrl(JsonElement release)
    {
        if (!release.TryGetProperty("assets", out var assets) || assets.ValueKind != JsonValueKind.Array) return null;
        foreach (var asset in assets.EnumerateArray())
        {
            if (asset.ValueKind != JsonValueKind.Object
                || !string.Equals(Json.Text(asset, "name"), "SHA256SUMS-windows.txt", StringComparison.OrdinalIgnoreCase)) continue;
            if (Uri.TryCreate(Json.Text(asset, "browser_download_url"), UriKind.Absolute, out var url)
                && (url.Scheme == "https" || (url.Scheme == "http" && url.IsLoopback))) return url.AbsoluteUri;
        }
        return null;
    }

    internal static string? ParseSha256Digest(string? digest)
    {
        const string prefix = "sha256:";
        if (string.IsNullOrWhiteSpace(digest) || !digest.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) return null;
        var value = digest[prefix.Length..].Trim().ToLowerInvariant();
        return value.Length == 64 && value.All(Uri.IsHexDigit) ? value : null;
    }
    internal static int CompareVersions(string a, string b)
    {
        static (int[] Numbers, string[] Suffix) Parse(string value)
        {
            value = NormalizeTag(value.Trim()).TrimStart('v', 'V').Split('+')[0]; var parts = value.Split('-', 2);
            return (parts[0].Split('.').Select(x => int.TryParse(x, out var n) ? n : 0).ToArray(), parts.Length > 1 ? parts[1].Split('.') : Array.Empty<string>());
        }
        var left = Parse(a); var right = Parse(b);
        for (var i = 0; i < Math.Max(left.Numbers.Length, right.Numbers.Length); i++) { var cmp = (i < left.Numbers.Length ? left.Numbers[i] : 0).CompareTo(i < right.Numbers.Length ? right.Numbers[i] : 0); if (cmp != 0) return cmp; }
        if (left.Suffix.Length == 0 && right.Suffix.Length > 0) return 1;
        if (left.Suffix.Length > 0 && right.Suffix.Length == 0) return -1;
        for (var i = 0; i < Math.Max(left.Suffix.Length, right.Suffix.Length); i++)
        {
            if (i >= left.Suffix.Length) return -1;
            if (i >= right.Suffix.Length) return 1;
            var leftPart = left.Suffix[i]; var rightPart = right.Suffix[i];
            var leftNumeric = int.TryParse(leftPart, out var leftNumber); var rightNumeric = int.TryParse(rightPart, out var rightNumber);
            if (leftNumeric && rightNumeric)
            {
                var cmp = leftNumber.CompareTo(rightNumber);
                if (cmp != 0) return cmp;
            }
            else if (leftNumeric != rightNumeric) return leftNumeric ? -1 : 1;
            else
            {
                var cmp = string.Compare(leftPart, rightPart, StringComparison.Ordinal);
                if (cmp != 0) return cmp;
            }
        }
        return 0;
    }
}
