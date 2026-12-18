using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using OcPlayer.CoreAdapter;

namespace OcPlayer.Windows.Services;

internal sealed partial class ViewingIntegrations
{
    private readonly object _bangumiReadHealthGate = new();
    private DateTimeOffset? _bangumiPrimaryBlockedUntil;
    private readonly TimeSpan _bangumiPrimaryCooldown;
    private readonly TimeProvider _timeProvider;

    private bool BangumiPrimaryAvailable()
    {
        lock (_bangumiReadHealthGate)
            return _bangumiPrimaryBlockedUntil is not { } blocked || _timeProvider.GetUtcNow() >= blocked;
    }

    private void BangumiPrimarySucceeded()
    {
        lock (_bangumiReadHealthGate) _bangumiPrimaryBlockedUntil = null;
    }

    private void BangumiPrimaryFailed()
    {
        lock (_bangumiReadHealthGate) _bangumiPrimaryBlockedUntil = _timeProvider.GetUtcNow() + _bangumiPrimaryCooldown;
    }

    private static bool IsBangumiUpstreamFailure(int code) =>
        code is >= 2100 and <= 2199 or 1521 or 1522 or 1523;

    private async Task<JsonElement> BangumiReadRequest(string method, object? args, IntegrationAccount account, CancellationToken token)
    {
        if (method is not ("search" or "subject" or "episodes" or "collections"))
            return await Request("bangumi." + method, account, args, token);
        if (BangumiPrimaryAvailable())
        {
            try
            {
                var value = await Request("bangumi." + method, account, args, token);
                BangumiPrimarySucceeded();
                return value;
            }
            catch (IntegrationRequestException ex) when (IsBangumiUpstreamFailure(ex.Code))
            {
                BangumiPrimaryFailed();
                AppDiagnostics.Write("warning", $"Bangumi 主接口不可用（{ex.Code}），读请求改用 v0：{method}");
            }
        }
        token.ThrowIfCancellationRequested();
        return await BangumiV0Request(method, args, account, token);
    }

    private async Task<JsonElement> BangumiV0Request(string method, object? args, IntegrationAccount account, CancellationToken token)
    {
        var input = args switch
        {
            JsonElement element => element,
            null => default,
            _ => JsonSerializer.SerializeToElement(args, args.GetType())
        };
        return method switch
        {
            "search" => await BangumiV0Search(account, input, token),
            "subject" => await BangumiV0Subject(account, input, token),
            "episodes" => await BangumiV0Episodes(account, input, token),
            _ => await BangumiV0Collections(account, input, token)
        };
    }

    private static string BangumiV0Url(IntegrationAccount account, string relative, params (string Key, string Value)[] query)
    {
        var uri = new Uri(new Uri(account.BaseUrl), relative);
        if (query.Length == 0) return uri.AbsoluteUri;
        var builder = new UriBuilder(uri)
        {
            Query = string.Join("&", query.Select(pair => $"{Uri.EscapeDataString(pair.Key)}={Uri.EscapeDataString(pair.Value)}"))
        };
        return builder.Uri.AbsoluteUri;
    }

    private async Task<JsonElement> BangumiV0Payload(IntegrationAccount account, string url, string method, object? body, CancellationToken token)
    {
        var args = new Dictionary<string, object?> { ["url"] = url, ["httpMethod"] = method };
        if (body is not null) args["body"] = body;
        var response = await Request("bangumi.request", account, args, token);
        var status = (int)Json.Number(response, "status");
        if (status is 401 or 403) throw new IntegrationRequestException(2001);
        return DecodeBangumi(response);
    }

    private static JsonElement BangumiV0Page(JsonElement[] items, int total) =>
        JsonSerializer.SerializeToElement(new { data = items, total });

    private static async Task<(JsonElement[] Items, int Total)> BangumiV0Pages(
        Func<int, int, Task<JsonElement>> fetch, int limit, int offset, int pageSize, CancellationToken token)
    {
        var requested = Math.Max(1, limit);
        var chunk = Math.Max(1, Math.Min(pageSize, requested));
        var cursor = Math.Max(0, offset);
        var items = new List<JsonElement>();
        var total = -1;
        while (items.Count < requested)
        {
            token.ThrowIfCancellationRequested();
            var take = Math.Min(chunk, requested - items.Count);
            var page = await fetch(cursor, take);
            var data = Json.Get(page, "data");
            var batch = data.ValueKind == JsonValueKind.Array
                ? data.EnumerateArray().Select(x => x.Clone()).ToArray() : [];
            var declared = (int)Json.Number(page, "total", -1);
            if (declared >= 0) total = declared;
            if (batch.Length == 0) break;
            items.AddRange(batch);
            cursor += batch.Length;
            if (total >= 0 && cursor >= total) break;
            if (batch.Length < take && total < 0) break;
        }
        return (items.ToArray(), total >= 0 ? total : offset + items.Count);
    }

    private static JsonElement NormalizeV0Subject(JsonElement raw)
    {
        if (raw.ValueKind != JsonValueKind.Object) return raw.Clone();
        var node = JsonNode.Parse(raw.GetRawText())!.AsObject();
        if (node["nameCN"] is null && node["name_cn"] is not null) node["nameCN"] = node["name_cn"]!.DeepClone();
        if (node["summary"] is null && node["short_summary"] is not null) node["summary"] = node["short_summary"]!.DeepClone();
        if (node["rating"] is not JsonObject)
        {
            var rating = new JsonObject();
            if (node["score"] is not null) rating["score"] = node["score"]!.DeepClone();
            if (node["rank"] is not null) rating["rank"] = node["rank"]!.DeepClone();
            if (rating.Count > 0) node["rating"] = rating;
        }
        return JsonSerializer.SerializeToElement(node);
    }

    private static JsonElement NormalizeV0Episode(JsonElement raw, int? status)
    {
        if (raw.ValueKind != JsonValueKind.Object) return raw.Clone();
        if (status is not { } value) return raw.Clone();
        var node = JsonNode.Parse(raw.GetRawText())!.AsObject();
        node["collection"] = new JsonObject { ["status"] = value, ["type"] = value };
        return JsonSerializer.SerializeToElement(node);
    }

    private static JsonElement? NormalizeV0CollectionItem(JsonElement raw)
    {
        if (raw.ValueKind != JsonValueKind.Object) return null;
        var subject = Json.Get(raw, "subject");
        if (subject.ValueKind != JsonValueKind.Object) return null;
        var node = JsonNode.Parse(raw.GetRawText())!.AsObject();
        node["subject"] = JsonNode.Parse(NormalizeV0Subject(subject).GetRawText());
        if (node["updatedAt"] is null && node["updated_at"] is not null) node["updatedAt"] = NormalizeV0Timestamp(node["updated_at"]);
        if (node["epStatus"] is null && node["ep_status"] is not null) node["epStatus"] = node["ep_status"]!.DeepClone();
        if (node["volStatus"] is null && node["vol_status"] is not null) node["volStatus"] = node["vol_status"]!.DeepClone();
        return JsonSerializer.SerializeToElement(node);
    }

    private static JsonNode? NormalizeV0Timestamp(JsonNode? value)
    {
        if (value is not JsonValue scalar) return value?.DeepClone();
        if (scalar.TryGetValue<long>(out var seconds)) return JsonValue.Create(seconds);
        if (scalar.TryGetValue<double>(out var number) && double.IsFinite(number)) return JsonValue.Create((long)number);
        if (scalar.TryGetValue<string>(out var text))
        {
            if (long.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed)) return JsonValue.Create(parsed);
            if (DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var date))
                return JsonValue.Create(date.ToUnixTimeSeconds());
        }
        return value.DeepClone();
    }

    private async Task<JsonElement> BangumiV0Search(IntegrationAccount account, JsonElement input, CancellationToken token)
    {
        var keyword = Json.Text(input, "keyword");
        var subjectType = (int)Json.Number(input, "subjectType");
        var limit = (int)Json.Number(input, "limit", 30);
        var offset = (int)Json.Number(input, "offset");
        var body = new Dictionary<string, object?> { ["keyword"] = keyword, ["sort"] = "match" };
        if (subjectType > 0) body["filter"] = new { type = new[] { subjectType } };
        var (items, total) = await BangumiV0Pages(async (cursor, take) =>
        {
            var url = BangumiV0Url(account, "v0/search/subjects",
                ("limit", take.ToString()), ("offset", cursor.ToString()));
            return await BangumiV0Payload(account, url, "POST", body, token);
        }, limit, offset, 20, token);
        return BangumiV0Page(items.Select(NormalizeV0Subject).ToArray(), total);
    }

    private async Task<JsonElement> BangumiV0Subject(IntegrationAccount account, JsonElement input, CancellationToken token)
    {
        var id = (long)Json.Number(input, "subjectId");
        var url = BangumiV0Url(account, $"v0/subjects/{id}");
        return NormalizeV0Subject(await BangumiV0Payload(account, url, "GET", null, token));
    }

    private async Task<Dictionary<long, int>> BangumiV0EpisodeStates(IntegrationAccount account, long subjectId, CancellationToken token)
    {
        var states = new Dictionary<long, int>();
        if (string.IsNullOrWhiteSpace(account.AccessToken)) return states;
        const int limit = 1000;
        var offset = 0;
        while (true)
        {
            token.ThrowIfCancellationRequested();
            var url = BangumiV0Url(account, $"v0/users/-/collections/{subjectId}/episodes",
                ("limit", limit.ToString()), ("offset", offset.ToString()));
            var response = await Request("bangumi.request", account,
                new Dictionary<string, object?> { ["url"] = url, ["httpMethod"] = "GET" }, token);
            var status = (int)Json.Number(response, "status");
            if (status is 401 or 403) throw new IntegrationRequestException(2001);
            var body = Json.Text(response, "body");
            if (status == 404 && offset == 0 && body.Contains("not collected", StringComparison.OrdinalIgnoreCase)) break;
            if (status < 200 || status >= 300) throw new InvalidOperationException($"Bangumi 请求失败（{status}）。");
            var payload = DecodeBangumi(response);
            var data = Json.Get(payload, "data");
            if (data.ValueKind != JsonValueKind.Array) break;
            var batch = data.EnumerateArray().ToArray();
            if (batch.Length == 0) break;
            foreach (var row in batch)
            {
                var id = (long)Json.Number(Json.Get(row, "episode"), "id");
                if (id > 0) states[id] = (int)Json.Number(row, "type");
            }
            offset += batch.Length;
            var total = (int)Json.Number(payload, "total", -1);
            if (total >= 0 && offset >= total) break;
            if (total < 0 && batch.Length < limit) break;
        }
        return states;
    }

    private async Task<JsonElement> BangumiV0Episodes(IntegrationAccount account, JsonElement input, CancellationToken token)
    {
        var subjectId = (long)Json.Number(input, "subjectId");
        var limit = (int)Json.Number(input, "limit", 100);
        var offset = (int)Json.Number(input, "offset");
        var (items, total) = await BangumiV0Pages(async (cursor, take) =>
        {
            var url = BangumiV0Url(account, "v0/episodes",
                ("subject_id", subjectId.ToString()), ("limit", take.ToString()), ("offset", cursor.ToString()));
            return await BangumiV0Payload(account, url, "GET", null, token);
        }, limit, offset, 1000, token);
        var states = await BangumiV0EpisodeStates(account, subjectId, token);
        var mapped = items.Select(item =>
        {
            var id = (long)Json.Number(item, "id");
            return NormalizeV0Episode(item, states.TryGetValue(id, out var status) ? status : null);
        }).ToArray();
        return BangumiV0Page(mapped, total);
    }

    private async Task<JsonElement> BangumiV0Collections(IntegrationAccount account, JsonElement input, CancellationToken token)
    {
        if (string.IsNullOrWhiteSpace(account.UserName))
            throw new InvalidOperationException("缺少 Bangumi 用户名，无法回退 v0 收藏列表");
        var collectionType = (int)Json.Number(input, "collectionType");
        var subjectType = (int)Json.Number(input, "subjectType");
        var limit = (int)Json.Number(input, "limit", 100);
        var offset = (int)Json.Number(input, "offset");
        var (items, total) = await BangumiV0Pages(async (cursor, take) =>
        {
            var query = new List<(string Key, string Value)>
            {
                ("limit", take.ToString()), ("offset", cursor.ToString())
            };
            if (subjectType > 0) query.Add(("subject_type", subjectType.ToString()));
            if (collectionType > 0) query.Add(("type", collectionType.ToString()));
            var url = BangumiV0Url(account, $"v0/users/{Uri.EscapeDataString(account.UserName)}/collections", query.ToArray());
            return await BangumiV0Payload(account, url, "GET", null, token);
        }, limit, offset, 100, token);
        var mapped = new List<JsonElement>();
        foreach (var item in items)
            if (NormalizeV0CollectionItem(item) is { } normalized) mapped.Add(normalized);
        return BangumiV0Page(mapped.ToArray(), total);
    }
}
