using System.Globalization;
using System.Text.Json;
using OcPlayer.CoreAdapter;

namespace OcPlayer.Windows.Services;

internal sealed record PlaybackChapter(string Name, double StartSeconds, double? EndSeconds, string? ImageTag = null, int ImageIndex = -1);

internal static class PlaybackChapters
{
    public static async Task<PlaybackChapter[]> LoadAsync(OcpCoreClient core, PlaybackReport report, CancellationToken token)
    {
        var profile = report.Profile.Deserialize<ServerProfile>(MediaServer.JsonOptions)
            ?? throw new InvalidOperationException("无法读取当前片源的服务器信息。");
        var server = new MediaServer(core, profile);
        return await LoadAsync(server, report.ItemId, token);
    }

    public static async Task<PlaybackChapter[]> LoadAsync(MediaServer server, string itemId, CancellationToken token)
    {
        var response = await server.Request("browse.chapters", new { itemId }, token);
        token.ThrowIfCancellationRequested();
        if (!response.TryGetProperty("chapters", out var rows) || rows.ValueKind != JsonValueKind.Array)
            throw new InvalidOperationException("服务器返回的章节信息格式不正确。");
        var starts = new List<(string Name, double Start, string? ImageTag, int ImageIndex)>();
        for (var rawIndex = 0; rawIndex < rows.GetArrayLength(); rawIndex++)
        {
            var row = rows[rawIndex];
            if (row.ValueKind != JsonValueKind.Object)
                throw new InvalidOperationException("服务器返回的章节条目格式不正确。");
            var name = Property(row, "Name");
            var ticks = Property(row, "StartPositionTicks");
            var imageTag = Property(row, "ImageTag");
            var start = ticks.ValueKind == JsonValueKind.Number && ticks.TryGetDouble(out var number) ? number
                : ticks.ValueKind == JsonValueKind.String && double.TryParse(ticks.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out number) ? number : 0;
            if (!double.IsFinite(start) || start < 0) continue;
            var title = name.ValueKind == JsonValueKind.String ? name.GetString()?.Trim() : null;
            var tag = imageTag.ValueKind == JsonValueKind.String && imageTag.GetString() is { Length: > 0 } value ? value : null;
            starts.Add((string.IsNullOrWhiteSpace(title) ? $"章节 {starts.Count + 1}" : title, start / 10_000_000, tag, rawIndex));
        }
        return Build(starts);
    }

    public static PlaybackChapter[] Demo(double duration)
    {
        if (!double.IsFinite(duration) || duration <= 0) duration = 1440;
        return Build([("序章", 0, null, 0), ("片头", duration * .06, null, 1), ("正片", duration * .12, null, 2),
            ("片尾", duration * .88, null, 3), ("下集预告", duration * .96, null, 4)]);
    }

    public static int CurrentIndex(IReadOnlyList<PlaybackChapter> chapters, double position)
    {
        for (var index = chapters.Count - 1; index >= 0; index--)
            if (position >= chapters[index].StartSeconds && (chapters[index].EndSeconds is not { } end || position < end)) return index;
        return -1;
    }

    public static string TimeLabel(double seconds)
    {
        var total = Math.Max(0, (int)Math.Floor(seconds));
        return total >= 3600 ? $"{total / 3600}:{total / 60 % 60:00}:{total % 60:00}" : $"{total / 60}:{total % 60:00}";
    }

    private static PlaybackChapter[] Build(IEnumerable<(string Name, double Start, string? ImageTag, int ImageIndex)> starts)
    {
        var ordered = starts.OrderBy(x => x.Start).ToArray();
        return ordered.Select((chapter, index) => new PlaybackChapter(chapter.Name, chapter.Start,
            index + 1 < ordered.Length ? ordered[index + 1].Start : null, chapter.ImageTag, chapter.ImageIndex)).ToArray();
    }

    private static JsonElement Property(JsonElement value, string name)
    {
        if (value.ValueKind == JsonValueKind.Object)
            foreach (var property in value.EnumerateObject())
                if (property.Name.Equals(name, StringComparison.OrdinalIgnoreCase)) return property.Value;
        return default;
    }
}
