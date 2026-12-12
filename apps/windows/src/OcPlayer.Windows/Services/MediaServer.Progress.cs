using System.Text.Json;
using System.Text.Json.Nodes;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Preview;

namespace OcPlayer.Windows.Services;

internal sealed partial class MediaServer
{
    internal string ProgressTenant => Profile.Id + ":" + Profile.UserId;

    // Use the same SQLite reconciliation as MetadataKit: late replies remain
    // protected until a later request confirms the final local position.
    private async Task<JsonElement> ReconcileResponse(string method, JsonElement data, double started, CancellationToken token)
    {
        async Task<JsonElement> Merge(JsonElement[] items, string? rail = null) => PlaybackSession.Require(
            await core.CallAsync("cache.saveItems", new { tenantId = ProgressTenant, items, rail, requestStartedAt = started,
                now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000d }, token));
        if (method == "browse.detail") return (await Merge([data]))[0].Clone();
        if (method is "browse.episodes" or "browse.seasons" or "browse.latest" or "browse.resume" or "browse.nextUp" or "browse.random")
            return await Merge(data.EnumerateArray().ToArray(), method is "browse.resume" ? "resume" : null);
        if (method == "browse.home")
        {
            var node = JsonNode.Parse(data.GetRawText())!.AsObject();
            foreach (var rail in new[] { "latest", "resume", "nextUp" })
                if (!(data.TryGetProperty("failures", out var failures) && failures.ValueKind == JsonValueKind.Object && failures.TryGetProperty(rail, out _))
                    && data.TryGetProperty(rail, out var items) && items.ValueKind == JsonValueKind.Array)
                    node[rail] = JsonNode.Parse((await Merge(items.EnumerateArray().ToArray(), rail)).GetRawText());
            return JsonSerializer.SerializeToElement(node);
        }
        if ((method is "browse.library" or "browse.similar") && data.TryGetProperty("items", out var rows))
        {
            var node = JsonNode.Parse(data.GetRawText())!.AsObject();
            node["items"] = JsonNode.Parse((await Merge(rows.EnumerateArray().ToArray())).GetRawText());
            return JsonSerializer.SerializeToElement(node);
        }
        return data;
    }

    public DemoMedia[] ApplyProgress(IEnumerable<DemoMedia> media)
    {
        var values = media.ToArray();
        static IEnumerable<string> Ids(DemoMedia item) => new[] { item.Id }
            .Concat(item.Episodes?.Where(x => x.MediaId is not null).Select(x => x.MediaId!) ?? [])
            .Concat((item.Members ?? []).SelectMany(Ids));
        var ids = values.SelectMany(Ids).Where(id => id.Length > 0).Distinct().ToArray();
        if (ids.Length == 0) return values;
        var canonical = PlaybackSession.Require(core.Call("cache.items", new { tenantId = ProgressTenant, ids }))
            .EnumerateArray().Select(x => x.GetProperty("payload")).ToDictionary(x => String(x, "id"));
        // Legacy Windows caches may predate canonical item rows. Keep their
        // independent local_progress records effective on the first offline visit.
        foreach (var id in ids.Where(id => !canonical.ContainsKey(id)))
        {
            var record = PlaybackSession.Require(core.Call("progress.get", new { tenantId = ProgressTenant, itemId = id })).GetProperty("progress");
            if (record.ValueKind == JsonValueKind.Object && record.TryGetProperty("item", out var item) && item.ValueKind == JsonValueKind.Object)
                canonical[id] = item;
        }
        (double Progress, bool Played, double Duration)? State(string id)
        {
            if (!canonical.TryGetValue(id, out var item) || !item.TryGetProperty("playState", out var state) || state.ValueKind != JsonValueKind.Object) return null;
            var played = state.TryGetProperty("played", out var flag) && flag.ValueKind == JsonValueKind.True;
            return (played ? 100 : Number(state, "percentage") * 100, played, Number(item, "runtimeSeconds"));
        }
        DemoMedia Update(DemoMedia item)
        {
            if (State(item.Id) is { } state)
            {
                var duration = state.Duration > 0 ? state.Duration : item.DurationSeconds;
                item = item with { Progress = state.Progress, Played = state.Played, DurationSeconds = duration,
                    RemainingMinutes = duration > 0 ? (int)Math.Ceiling(duration * (1 - state.Progress / 100) / 60) : null };
            }
            return item with { Episodes = item.Episodes?.Select(episode => episode.MediaId is { } id && State(id) is { } state
                    ? episode with { Progress = state.Progress, Played = state.Played, DurationSeconds = state.Duration > 0 ? state.Duration : episode.DurationSeconds } : episode).ToArray(),
                Members = item.Members?.Select(Update).ToArray() };
        }
        return values.Select(Update).ToArray();
    }

    public void RefreshCachedProgress()
    {
        void Update(List<DemoMedia> list) { var updated = ApplyProgress(list); list.Clear(); list.AddRange(updated); }
        Update(Latest); Update(Resume); Update(NextUp);
        var completed = PlaybackSession.Require(core.Call("cache.rail", new { tenantId = ProgressTenant, rail = "resume" }));
        // The shared resume rail already filters completed local playback and
        // supplements unconfirmed playback missing from the server response.
        if (completed.ValueKind == JsonValueKind.Object && completed.TryGetProperty("payload", out var payload) && payload.TryGetProperty("items", out var items))
        { Resume.Clear(); Resume.AddRange(items.EnumerateArray().Select(Project)); }
        else Resume.RemoveAll(item =>
        {
            var record = PlaybackSession.Require(core.Call("progress.get", new { tenantId = ProgressTenant, itemId = item.Id })).GetProperty("progress");
            return record.ValueKind == JsonValueKind.Object && record.GetProperty("completed").GetBoolean();
        });
        NextUp.RemoveAll(x => Resume.Any(y => y.Id == x.Id));
    }
}
