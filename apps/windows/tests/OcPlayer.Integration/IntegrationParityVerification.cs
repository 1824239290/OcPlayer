using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;

internal static partial class Program
{
    private static async Task VerifyIntegrationParity(OcpCoreClient core, string data)
    {
        static JsonElement J(object value) => JsonSerializer.SerializeToElement(value);
        var domains = BangumiDomains.Parse("https://api.bangumi.example:8443/");
        Assert(domains.Api == "https://api.bangumi.example:8443/" && domains.Images == "https://lain.bangumi.example:8443/" && domains.Next == "https://next.bangumi.example:8443/" && domains.Main == "https://bangumi.example:8443/", "mirror root routes four domains and preserves explicit port");
        foreach (var invalid in new[] { "https://example.com/path", "https://user:secret@example.com", "https://example.com/?token=x" })
        { try { BangumiDomains.Parse(invalid); throw new Exception("Invalid mirror accepted"); } catch (ArgumentException) { Assert(true, "mirror rejects paths, credentials and queries"); } }
        var oauthState = Guid.NewGuid().ToString("N"); var authorization = ViewingIntegrations.AuthorizationUrl(J(new { authorize_url = "https://bgm.tv/oauth/authorize?state=" + oauthState }), domains.Api, oauthState);
        Assert(authorization.Host == "bangumi.example" && authorization.Port == 8443, "OAuth browser route uses mirror root and port");
        var normalizedTraditional = BroadcastTimeline.Normalize("聲之形 CAFÉ Ａ"); var normalizedSimplified = BroadcastTimeline.Normalize("声之形 cafe a");
        Assert(normalizedTraditional == normalizedSimplified, $"broadcast titles normalize traditional Chinese, width, case and diacritics ({normalizedTraditional} / {normalizedSimplified})");
        Assert(ViewingIntegrations.EpisodeStatus(J(new { collection = new { status = 3, type = 2 } })) == 3, "p1 collection.status takes precedence over legacy type");
        Assert(!ViewingIntegrations.EpisodeAired(J(new { airdate = DateTime.Today.AddDays(1).ToString("yyyy-MM-dd") })) && !ViewingIntegrations.EpisodeAired(J(new { airdate = "" })) && ViewingIntegrations.EpisodeAired(J(new { airDate = "2000-01-01" })), "unaired and unknown-date chapters remain immutable");
        var item = J(new { title = "Series", type = "电视剧", year = "2026", tmdb_id = 42, douban_id = "douban-5", bangumi_id = 6, poster_path = "https://image.example/p.jpg", overview = "full overview", season = 2 });
        var subscription = MoviePilotPolicies.NewSubscription(item);
        Assert(subscription["year"]!.ToString() == "2026" && subscription["tmdbid"]!.ToString() == "42" && subscription["doubanid"]!.ToString() == "douban-5" && subscription["bangumiid"]!.ToString() == "6" && subscription["poster"]!.ToString().Contains("image.example") && subscription["overview"]!.ToString() == "full overview", "new subscription preserves media identity and result metadata");
        Assert(MoviePilotPolicies.Subscribed(item, [JsonSerializer.SerializeToElement(subscription)]) && !MoviePilotPolicies.Subscribed(item, [J(new { tmdbid = 42, type = "电视剧", season = 1 })]), "duplicate subscriptions match source identity and season");
        MoviePilotPolicies.SetText(subscription, "", true, "tmdbid", "tmdb_id"); Assert(!subscription.ContainsKey("tmdbid") && !subscription.ContainsKey("tmdb_id"), "clearing an identifier removes both protocol aliases");
        Assert(MoviePilotPolicies.State(J(new { state = "P" })) == "暂停" && MoviePilotPolicies.State(J(new { state = "O" })) == "已完成", "MoviePilot paused and completed states use P and O");
        JsonElement Torrent(string site, string season, string promotion, string codec, string edition, string resolution, string group, int size) => J(new { torrent = new { title = "Series", site_name = site, volume_factor = promotion, size, seeders = size, pri_order = size }, meta = new { season_episode = season, video_encode = codec, edition, resource_pix = resolution, resource_team = group } });
        var torrents = new[] { Torrent("A", "S01", "免费", "HEVC", "WEB-DL", "1080p", "Group", 2), Torrent("B", "S02", "普通", "H264", "BluRay", "2160p", "Other", 1) };
        var filters = Enumerable.Range(0, 7).Select(_ => new HashSet<string>()).ToArray();
        for (var i = 0; i < 7; i++) { filters[i].Add(MoviePilotPolicies.FilterValue(torrents[0], i)); Assert(MoviePilotPolicies.Filter(torrents, filters).SequenceEqual([torrents[0]]), "exact resource filter " + MoviePilotPolicies.FilterFields[i].Label); filters[i].Clear(); }
        Assert(MoviePilotPolicies.Sort(torrents, 2, true).First().GetRawText() == torrents[1].GetRawText() && MoviePilotPolicies.Sort(torrents, 3, false).First().GetRawText() == torrents[0].GetRawText(), "resource sort supports both directions without dropping payload");
        var now = DateTimeOffset.Now; var media = new DemoMedia("ep1", "Episode one", "", "2026", "", "", "", Kind: "episode", SeriesId: "series", SeriesTitle: "Series", SeasonNumber: 1, EpisodeNumber: 2);
        var server = new ViewingRecord("ep1", "source", media with { Category = "动画 / 奇幻" }, now, null, true); var actual = new ViewingRecord("session", "source", media, now, 60, false);
        var merged = ViewingHistory.Merge([server], [actual], now);
        Assert(merged.Single().Media.Category == "动画 / 奇幻" && ViewingAnalytics.Genres(merged).Sum(x => x.Seconds) == 60, "actual viewing retains server genres and weighted genre totals conserve time");
        Assert(ViewingAnalytics.Top([actual, actual with { Id = "session2", Media = media with { Id = "ep2" }, ActualSeconds = 40 }]).Single().Seconds == 100, "monthly rankings merge episodes into their series");
        var resource = "OcPlayer.IntegrationParity." + Guid.NewGuid().ToString("N"); var loginCalls = 0; var renewedRequests = 0; var episodeWrites = new List<int>(); var subjectWrites = new List<int>(); var collectionStatus = 200;
        TaskCompletionSource? requestEntered = null, requestRelease = null;
        var searchFinish = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously); string? searchId = null;
        async Task<OcpResponse> Call(string method, string json, CancellationToken token)
        {
            var input = JsonDocument.Parse(json).RootElement; object result = new { };
            if (method == "moviepilot.login") { var call = Interlocked.Increment(ref loginCalls); if (call > 1) await Task.Delay(70, token); result = new { accessToken = call == 1 ? "expired" : "renewed", user = new { name = "test" } }; }
            else if (method == "moviepilot.subscription.list") { if (Json.Text(input, "accessToken") == "expired") return new(false, 2001, false, "expired", default); Interlocked.Increment(ref renewedRequests); if (requestEntered is not null) { requestEntered.TrySetResult(); await requestRelease!.Task; } result = new { items = Array.Empty<object>() }; }
            else if (method == "moviepilot.torrentSearch") { searchId = Json.Text(input, "requestId"); result = await searchFinish.Task.WaitAsync(token); }
            else if (method == "bangumi.request") result = Json.Text(input, "url").Contains("/collections/") ? new { status = collectionStatus, body = "{\"type\":3,\"rate\":8}" } : new { status = 200, body = "{\"username\":\"parity\",\"nickname\":\"Parity\"}" };
            else if (method == "bangumi.episodes") result = new { total = 2, data = new[] { new { id = 10, sort = 1, type = 0, airdate = "2000-01-01", collection = new { status = 2 } }, new { id = 11, sort = 2, type = 0, airdate = "2000-01-01", collection = new { status = 0 } } } };
            else if (method == "bangumi.updateEpisode") episodeWrites.Add((int)Json.Number(input, "collectionType"));
            else if (method == "bangumi.updateSubject" && Json.Get(Json.Get(input, "body"), "type").ValueKind == JsonValueKind.Number) subjectWrites.Add((int)Json.Number(Json.Get(input, "body"), "type"));
            return new(true, 0, false, "", J(result));
        }
        var service = new ViewingIntegrations(Call, resource);
        try
        {
            service.Enable("bangumi", false); var restored = new ViewingIntegrations(Call, resource); Assert(!restored.IsEnabled("bangumi"), "integration enabled preference survives without an account"); service.Enable("bangumi", true);
            await service.ConnectMoviePilot("https://mp.example", "user", "password", default, true);
            await Task.WhenAll(Enumerable.Range(0, 5).Select(_ => service.Mp("subscription.list", null, default)));
            Assert(loginCalls == 2 && renewedRequests == 5, "concurrent MoviePilot 401s coordinate one silent login and replay all requests");
            var updates = new List<JsonElement>(); var search = service.TorrentSearch("Series", [7], updates.Add, default);
            service.ReceiveCoreEvent("moviepilot.searchProgress", J(new { requestId = "other", items = torrents, progress = new { finished = 1, total = 2 } }));
            service.ReceiveCoreEvent("moviepilot.searchProgress", J(new { requestId = searchId, items = torrents.Take(1), progress = new { finished = 1, total = 2 } }));
            Assert(updates.Count == 1 && Json.Items(updates[0]).Length == 1 && !search.IsCompleted, "resource SSE exposes partial results before completion and isolates request IDs");
            searchFinish.SetResult(J(new { items = torrents })); Assert((await search).Length == 2, "resource streaming completes with the final full result projection");
            service.ReceiveCoreEvent("moviepilot.searchProgress", J(new { requestId = searchId, items = torrents })); Assert(updates.Count == 1, "completed searches unsubscribe from late Core events");
            service.RememberMoviePilotPassword(false); Assert(service.MoviePilot is { Password: null, RememberPassword: false }, "disabling remembered password immediately clears the vault account secret");
            await service.ConnectBangumi("https://api.bgm.tv", "access", default); service.ConfigureMirror(true, "https://bangumi.example:8443");
            collectionStatus = 404; Assert(await service.SubjectCollection(101, default) is null, "Bangumi 404 is uncollected rather than default watching"); collectionStatus = 503;
            try { await service.SubjectCollection(101, default); throw new Exception("Server error treated as uncollected"); } catch (InvalidOperationException) { Assert(true, "Bangumi collection transport failures remain errors"); } collectionStatus = 200;
            await service.SubjectCollection(101, default); await service.UpdateSubjectCollection(101, default, rate: 9);
            Assert(service.Snapshot("collection:101") is { } rated && Json.Number(rated, "type") == 3 && Json.Number(rated, "rate") == 9 && subjectWrites.Count == 0, "rating writes preserve collection state and update the local snapshot");
            Assert(service.Bangumi is { AccessToken: "access", BaseUrl: "https://api.bangumi.example:8443/" } && service.RewriteBangumiUrl("https://lain.bgm.tv/pic/cover.jpg") == "https://lain.bangumi.example:8443/pic/cover.jpg", "mirror change keeps login and rewrites existing official image URLs");
            service.ConfigureMirror(false, service.MirrorRoot); Assert(service.MirrorRoot.Contains("bangumi.example") && service.Bangumi?.BaseUrl == BangumiDomains.Official.Api && service.RewriteBangumiUrl("https://lain.bangumi.example:8443/pic/old.jpg") == "https://lain.bgm.tv/pic/old.jpg", "mirror disable retains configuration and restores official API and old image URLs");
            service.LinkBangumi("source", media with { SeasonNumber = null }, 100, "Series");
            Assert(service.ResolveBangumiLink("source", media)?.SubjectId == 100 && service.ResolveBangumiLink("source", media with { SeasonNumber = 2 }) is null && service.ResolveBangumiLink("other", media) is null, "series fallback applies to first season and remains isolated by server");
            service.LinkBangumi("source", media, 101, "Season 1"); service.LinkBangumi("source", media with { SeasonNumber = 2 }, 102, "Season 2");
            Assert(new ViewingIntegrations(Call, resource).ResolveBangumiLink("source", media with { SeasonNumber = 2 })?.SubjectId == 102, "per-season Bangumi links survive restart");
            await service.MarkLinkedEpisodeWatched("source", media, 2, default);
            Assert(episodeWrites.SequenceEqual([2]) && subjectWrites.SequenceEqual([2]), "last linked main episode marks its chapter watched and completes the collection");
            service.SaveSnapshot("subject:101", J(new { id = 101, type = 2, name = "Cached" })); Assert(new ViewingIntegrations(Call, resource).Snapshot("subject:101") is { } cached && Json.Title(cached) == "Cached", "Bangumi subject snapshots survive restart");
            service.SaveSnapshot(ViewingIntegrations.CollectionsKey(2, 3), J(new[] { new { subject = new { id = 101, type = 2 } } }));
            await service.UpdateSubjectCollection(101, default, rate: 8);
            Assert(service.Snapshot(ViewingIntegrations.CollectionsKey(2, 3)) is not null, "rating-only Bangumi updates keep cached collection lists");
            await service.UpdateSubjectCollection(101, default, type: 2);
            Assert(service.Snapshot(ViewingIntegrations.CollectionsKey(2, 3)) is null, "collection-state Bangumi updates invalidate cached collection lists");
            requestEntered = new(TaskCreationOptions.RunContinuationsAsynchronously); requestRelease = new(TaskCreationOptions.RunContinuationsAsynchronously);
            var late = service.Mp("subscription.list", null, default); await requestEntered.Task;
            await service.Logout("moviepilot"); requestRelease.TrySetResult();
            try { await late; throw new Exception("Old account data published after logout"); } catch (OperationCanceledException) { Assert(true, "late MoviePilot responses cannot publish after logout"); }
            Assert(service.MoviePilot is { BaseUrl: "https://mp.example/", AccessToken: "", Password: null }, "MoviePilot logout clears auth while preserving server configuration");
        }
        finally { await service.Logout("bangumi"); await service.Logout("moviepilot"); }

        var watching = new[] { J(new { id = 101, name = "Different title" }) }; var calendar = new[] { J(new { weekday = new { id = 1 }, items = watching }) };
        var library = new[] { J(new { id = "series", name = "中文标题", kind = "series", tmdbID = "42", childCount = 1 }) };
        var schedule = new[] { J(new { type = "tv", sites = new[] { new { site = "bangumi", id = "101" }, new { site = "tmdb", id = "tv/42" } } }) };
        Assert(BroadcastTimeline.Match(watching, calendar, library, schedule).Length == 1, "broadcast matches external TMDB identity across languages");
        var seasonLibrary = library.Append(J(new { id = "season2", name = "Season 2", kind = "season", seriesID = "series", tmdbID = "999", seasonNumber = 2, childCount = 1 })).ToArray();
        var seasonSchedule = new[] { J(new { type = "tv", sites = new[] { new { site = "bangumi", id = "101" }, new { site = "tmdb", id = "tv/42/season/2" } } }) };
        Assert(BroadcastTimeline.Match(watching, calendar, seasonLibrary, seasonSchedule).Length == 1 && BroadcastTimeline.Match(watching, calendar, library, seasonSchedule).Length == 0, "later-season matching uses parent TMDB ID and requires the actual season container");
        foreach (var provider in new[] { "mal", "aniList" })
        {
            var providerLibrary = new[] { J(new { id = "series", name = "Unrelated", kind = "series", malID = "77", anilistID = "77", childCount = 1 }) };
            var providerSchedule = new[] { J(new { type = "tv", sites = new[] { new { site = "bangumi", id = "101" }, new { site = provider, id = "77" } } }) };
            Assert(BroadcastTimeline.Match(watching, calendar, providerLibrary, providerSchedule).Length == 1, "broadcast matches external provider " + provider);
        }
        Assert(BroadcastTimeline.Match(watching, calendar, library, schedule, [new("source", "series", null, 999, "Other")], "source").Length == 0, "explicit other-subject link prevents accidental external or title match");
        Assert(BroadcastTimeline.Match(watching, calendar, library, [], [new("source", "series", null, 101, "Chosen")], "source").Length == 1, "explicit Bangumi links establish broadcast availability");
        using var fixture = new ViewingFixture(); var network = new ViewingIntegrations(core, resource + ".wire");
        try { await network.ConnectBangumi(fixture.Url, "fixture", default); await network.Bgm("updateEpisode", new { episodeId = 12, collectionType = 3 }, default); Assert(true, "Core permits Bangumi chapter dropped=3 over the actual request path"); }
        finally { await network.Logout("bangumi"); }
        await VerifyBangumiV0Fallback();
        await VerifyBroadcastScheduleStore(data);
    }

    private static async Task VerifyBangumiV0Fallback()
    {
        static JsonElement J(object value) => JsonSerializer.SerializeToElement(value);
        static string Query(Uri uri, string key)
        {
            foreach (var part in uri.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries))
            {
                var pair = part.Split('=', 2);
                if (Uri.UnescapeDataString(pair[0]) == key) return pair.Length == 2 ? Uri.UnescapeDataString(pair[1]) : "";
            }
            return "";
        }
        var resource = "OcPlayer.BangumiFallback." + Guid.NewGuid().ToString("N");
        var primary = new List<string>();
        var v0 = new List<string>();
        var primaryDown = true;
        var primaryFailure = 2103; // Core maps Bangumi HTTP 503 to 1600 + 503.
        async Task<OcpResponse> Call(string method, string json, CancellationToken token)
        {
            await Task.Yield();
            var input = JsonDocument.Parse(json).RootElement;
            if (method == "bangumi.request")
            {
                var url = Json.Text(input, "url");
                if (url.EndsWith("/v0/me", StringComparison.Ordinal))
                    return new(true, 0, false, "", J(new { status = 200, body = JsonSerializer.Serialize(new { username = "fallback-user", nickname = "Fallback" }) }));
                v0.Add(url);
                var uri = new Uri(url);
                if (uri.AbsolutePath.EndsWith("/v0/search/subjects", StringComparison.Ordinal))
                {
                    var offset = int.Parse(Query(uri, "offset") is { Length: > 0 } value ? value : "0");
                    var limit = int.Parse(Query(uri, "limit") is { Length: > 0 } take ? take : "20");
                    var count = Math.Clamp(25 - offset, 0, limit);
                    var data = Enumerable.Range(offset, count).Select(i => new
                    {
                        id = 1000 + i, type = 2, name = "条目" + i, name_cn = "条目" + i, date = "2024-01-01",
                        short_summary = "简介" + i, score = 7.5, rank = 10, eps = 12
                    }).ToArray();
                    return new(true, 0, false, "", J(new { status = 200, body = JsonSerializer.Serialize(new { data, total = 25 }) }));
                }
                if (uri.AbsolutePath.EndsWith("/v0/subjects/101", StringComparison.Ordinal))
                    return new(true, 0, false, "", J(new
                    {
                        status = 200, body = JsonSerializer.Serialize(new
                        {
                            id = 101, type = 2, name = "Subject", name_cn = "条目 101", summary = "Summary", date = "2020-01-01",
                            rating = new { score = 8.0, rank = 2, total = 100 }, collection = new { doing = 3 }, eps = 12,
                            infobox = new[] { new { key = "别名", value = "Alias" } }
                        })
                    }));
                if (uri.AbsolutePath.EndsWith("/v0/episodes", StringComparison.Ordinal))
                    return new(true, 0, false, "", J(new
                    {
                        status = 200, body = JsonSerializer.Serialize(new
                        {
                            data = new object[] {
                                new { id = 10, type = 0, sort = 1, name = "Episode 1", name_cn = "第1话", airdate = "2020-01-01" },
                                new { id = 11, type = 0, sort = 2, name = "Episode 2", name_cn = "第2话", airdate = "2020-01-01" }
                            }, total = 2
                        })
                    }));
                if (uri.AbsolutePath.EndsWith("/v0/users/-/collections/101/episodes", StringComparison.Ordinal))
                    return new(true, 0, false, "", J(new
                    {
                        status = 200, body = JsonSerializer.Serialize(new
                        {
                            data = new[] { new { episode = new { id = 10 }, type = 2 }, new { episode = new { id = 11 }, type = 0 } }, total = 2
                        })
                    }));
                if (uri.AbsolutePath.Contains("/v0/users/fallback-user/collections", StringComparison.Ordinal))
                    return new(true, 0, false, "", J(new
                    {
                        status = 200, body = JsonSerializer.Serialize(new
                        {
                            data = new object[] {
                                new {
                                    subject = new { id = 201, type = 2, name = "Collection", name_cn = "收藏条目", date = "2020-01-01", score = 7.0, rank = 5, eps = 12 },
                                    type = 3, rate = 8, ep_status = 2, vol_status = 0, updated_at = 1234567890L, comment = "note"
                                },
                                new {
                                    subject = new { id = 202, type = 2, name = "Collection 2", name_cn = "收藏条目 2", date = "2020-01-02", score = 8.0, rank = 6, eps = 12 },
                                    type = 3, rate = 7, ep_status = 1, vol_status = 0, updated_at = "2025-01-02T03:04:05Z", comment = "note 2"
                                }
                            }, total = 2
                        })
                    }));
                return new(true, 0, false, "", J(new { status = 200, body = "{}" }));
            }
            if (method is "bangumi.search" or "bangumi.subject" or "bangumi.episodes" or "bangumi.collections")
            {
                primary.Add(method);
                return primaryDown
                    ? new(false, primaryFailure, true, "down", default)
                    : new(true, 0, false, "", J(new { id = 101, name = "Primary subject", name_cn = "主接口", type = 2, data = Array.Empty<object>(), total = 0 }));
            }
            return new(true, 0, false, "", J(new { }));
        }
        // Use a manual clock so the cooldown assertions do not depend on how
        // long the multi-page v0 fallback takes on a busy machine.
        var clock = new ManualTimeProvider();
        var service = new ViewingIntegrations(Call, resource, TimeSpan.FromSeconds(60), clock);
        try
        {
            await service.ConnectBangumi("https://api.bgm.tv", "access", default);
            var search = await service.Bgm("search", new { keyword = "x", subjectType = 0, limit = 25, offset = 0 }, default);
            var rows = Json.Items(search);
            Assert(rows.Length == 25 && Json.Text(rows[0], "nameCN") == "条目0" && Json.Text(rows[0], "summary") == "简介0"
                && Json.Number(search, "total", -1) == 25,
                "Bangumi v0 fallback aggregates capped search pages and maps subject fields");
            Assert(primary.Count == 1
                && v0.Count(x => x.Contains("/v0/search/subjects?limit=20&offset=0", StringComparison.Ordinal)) == 1
                && v0.Any(x => x.Contains("/v0/search/subjects?limit=5&offset=20", StringComparison.Ordinal)),
                "Bangumi primary 5xx triggers v0 search with 20-entry page aggregation");
            var second = await service.Bgm("search", new { keyword = "x", subjectType = 0, limit = 1, offset = 0 }, default);
            Assert(primary.Count == 1 && Json.Items(second).Length == 1,
                "a cooled-down Bangumi primary endpoint is skipped for subsequent reads");

            clock.Advance(TimeSpan.FromSeconds(61));
            primaryDown = false;
            var primarySubject = await service.Bgm("subject", new { subjectId = 101 }, default);
            Assert(primary.Count == 2 && Json.Title(primarySubject) == "主接口",
                "the first Bangumi read after cooldown probes and restores the primary endpoint");
            primaryDown = true; primaryFailure = 2103;
            var subject = await service.Bgm("subject", new { subjectId = 101 }, default);
            Assert(Json.Title(subject) == "条目 101" && Json.Text(subject, "summary") == "Summary"
                && Json.Number(Json.Get(subject, "rating"), "score") == 8
                && Json.Number(Json.Get(subject, "collection"), "doing") == 3,
                "Bangumi v0 subject fallback maps translated title, summary, rating and collection counts");
            var episodes = await service.Episodes(101, default, TimeSpan.Zero);
            Assert(episodes.Length == 2 && ViewingIntegrations.EpisodeStatus(episodes[0]) == 2
                && ViewingIntegrations.EpisodeStatus(episodes[1]) == 0 && Json.Title(episodes[0]) == "第1话",
                "Bangumi v0 episode fallback merges per-episode collection state without dropping chapters");
            var collections = await service.Collections(3, default, 2, TimeSpan.Zero);
            Assert(collections.Length == 2 && Json.Title(Json.Subject(collections[0])) == "收藏条目"
                && Json.Number(collections[0], "ep_status") == 2 && Json.Number(Json.Get(Json.Subject(collections[0]), "rating"), "score") == 7,
                "Bangumi v0 collection fallback maps nested subjects and preserves watch progress");
            Assert(Json.Number(collections[1], "updatedAt") == new DateTimeOffset(2025, 1, 2, 3, 4, 5, TimeSpan.Zero).ToUnixTimeSeconds(),
                "Bangumi v0 collection fallback normalizes ISO updated_at timestamps for the Windows recent-order sort");

            clock.Advance(TimeSpan.FromSeconds(61));
            primaryFailure = 2000; // HTTP 400 remains an error and must not be hidden by fallback.
            var fallbackCount = v0.Count;
            try
            {
                await service.Bgm("search", new { keyword = "x", subjectType = 0, limit = 1, offset = 0 }, default);
                Assert(false, "Bangumi 4xx must not silently fall back to v0");
            }
            catch (IntegrationRequestException ex) { Assert(ex.Code == 2000, "Bangumi 4xx remains the original request error"); }
            Assert(v0.Count == fallbackCount, "Bangumi 4xx does not issue a v0 fallback request");
        }
        finally { await service.Logout("bangumi"); }
    }

    private sealed class StubHttpHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }

    private static async Task VerifyBroadcastScheduleStore(string data)
    {
        static JsonElement J(object value) => JsonSerializer.SerializeToElement(value);
        var baseNow = new DateTimeOffset(2026, 11, 7, 10, 0, 0, TimeSpan.Zero);
        var clock = baseNow;
        var root = Path.Combine(data, "broadcast-store-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);

        var rawV1 = JsonSerializer.Serialize(new
        {
            items = new object[]
            {
                new
                {
                    title = "活跃番剧",
                    titleTranslate = new Dictionary<string, string[]> { ["zh-Hans"] = ["测试番剧"] },
                    type = "tv",
                    begin = "2026-10-03T15:00:00Z",
                    broadcast = "R/2026-10-03T15:00:00Z/P7D",
                    end = "",
                    sites = new[] { new { site = "bangumi", id = "101" }, new { site = "tmdb", id = "tv/42" }, new { site = "bilibili", id = "99999" } }
                },
                new
                {
                    title = "已完结老番",
                    type = "tv",
                    begin = "2020-01-01T15:00:00Z",
                    broadcast = "R/2020-01-01T15:00:00Z/P7D",
                    end = "2020-04-01T15:00:00Z",
                    sites = new[] { new { site = "bangumi", id = "201" } }
                },
                new
                {
                    title = "剧场版",
                    type = "movie",
                    begin = "2026-10-03T15:00:00Z",
                    end = "",
                    sites = new[] { new { site = "bangumi", id = "202" } }
                },
                new
                {
                    title = "一次性特别篇",
                    type = "tv",
                    begin = "2026-10-03T15:00:00Z",
                    broadcast = "R/2026-10-03T15:00:00Z/P0D",
                    end = "",
                    sites = new[] { new { site = "bangumi", id = "203" } }
                },
                new
                {
                    title = "下季新番",
                    type = "tv",
                    begin = "2027-01-01T15:00:00Z",
                    broadcast = "R/2027-01-01T15:00:00Z/P7D",
                    end = "",
                    sites = new[] { new { site = "bangumi", id = "204" } }
                },
                new
                {
                    title = "无 Bangumi 编号",
                    type = "tv",
                    begin = "2026-10-03T15:00:00Z",
                    end = "",
                    sites = new[] { new { site = "bilibili", id = "777" } }
                }
            }
        });
        var rawV2 = JsonSerializer.Serialize(new
        {
            items = new object[]
            {
                new
                {
                    title = "活跃番剧",
                    type = "tv",
                    begin = "2026-10-03T15:00:00Z",
                    broadcast = "R/2026-10-03T15:00:00Z/P7D",
                    end = "",
                    sites = new[] { new { site = "bangumi", id = "101" } }
                },
                new
                {
                    title = "新增活跃番剧",
                    type = "web",
                    begin = "2026-10-04T12:00:00Z",
                    broadcast = "R/2026-10-04T12:00:00Z/P7D",
                    end = "",
                    sites = new[] { new { site = "bangumi", id = "102" } }
                }
            }
        });

        var requests = new List<(string Url, string? IfNoneMatch)>();
        var mode = "v1-primary";
        var swrGate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var client = new HttpClient(new StubHttpHandler(async (req, ct) =>
        {
            var etag = req.Headers.TryGetValues("If-None-Match", out var vals) ? vals.FirstOrDefault() : null;
            lock (requests) requests.Add((req.RequestUri!.ToString(), etag));
            if (mode == "v1-primary")
            {
                if (req.RequestUri!.Host == "primary.example")
                {
                    var res = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(rawV1, Encoding.UTF8, "application/json") };
                    res.Headers.TryAddWithoutValidation("ETag", "\"etag-v1\"");
                    return res;
                }
                return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
            }
            if (mode == "304")
            {
                if (etag == "\"etag-v1\"") return new HttpResponseMessage(HttpStatusCode.NotModified);
                return new HttpResponseMessage(HttpStatusCode.InternalServerError);
            }
            if (mode == "swr-v2")
            {
                await swrGate.Task.WaitAsync(ct);
                var res = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(rawV2, Encoding.UTF8, "application/json") };
                res.Headers.TryAddWithoutValidation("ETag", "\"etag-v2\"");
                return res;
            }
            if (mode == "fallback-only")
            {
                if (req.RequestUri!.Host == "primary.example") return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
                var res = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(rawV1, Encoding.UTF8, "application/json") };
                res.Headers.TryAddWithoutValidation("ETag", "\"etag-fb\"");
                return res;
            }
            return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
        }));

        var urls = new[] { "https://primary.example/data.json", "https://fallback.example/data.json" };
        var store = new BroadcastScheduleStore(client, urls, () => clock, TimeSpan.FromHours(12), TimeSpan.FromMinutes(15), TimeSpan.FromSeconds(5));
        var updatedNotifications = 0;
        store.Updated += _ => Interlocked.Increment(ref updatedNotifications);

        // 1. 首次拉取：精简索引、保留活跃+未开播、丢弃无关站点、已完结折叠为 ID 集合。
        var first = await store.LoadAsync(root, default);
        Assert(first.Active.Select(x => x.BangumiId).SequenceEqual(new long[] { 101, 204 })
            && first.Active[0].Sites.Select(x => x.Site).SequenceEqual(new[] { "tmdb" })
            && first.InactiveBangumiIds.SequenceEqual(new long[] { 201, 202, 203 }),
            "schedule compaction keeps only active/upcoming entries with relevant sites and folds ended items into inactive IDs");

        // 1b. Match 通过 InactiveBangumiIds 准确排除已完结/剧场版/一次性条目，不误判为时间待定。
        var watching = new[] { J(new { id = 101, name = "测试番剧" }), J(new { id = 201, name = "已完结老番" }), J(new { id = 202, name = "剧场版" }), J(new { id = 203, name = "一次性特别篇" }), J(new { id = 204, name = "下季新番" }) };
        var calendar = new[] { J(new { weekday = new { id = 6 }, items = watching }) };
        var library = new[] { J(new { id = "s1", name = "测试番剧", kind = "series", childCount = 1 }), J(new { id = "s2", name = "已完结老番", kind = "series", childCount = 1 }), J(new { id = "s3", name = "剧场版", kind = "series", childCount = 1 }), J(new { id = "s4", name = "一次性特别篇", kind = "series", childCount = 1 }), J(new { id = "s5", name = "下季新番", kind = "series", childCount = 1 }) };
        var matched = BroadcastTimeline.Match(watching, calendar, library, first, now: baseNow);
        Assert(matched.Length == 1 && (long)Json.Number(matched[0].Subject, "id") == 101,
            "compacted schedule excludes inactive IDs and future items while matching active entries");

        // 2. 新鲜期内不再发网络请求。
        clock = clock.AddHours(6);
        var fresh = await store.LoadAsync(root, default);
        Assert(requests.Count == 1 && fresh.Active.Length == 2, "schedule stays cached within 12-hour freshness window");

        // 3. 过期后强制刷新发送 ETag，收到 304 Not Modified 后 0 字节续命且不触发内容变更通知。
        clock = clock.AddHours(7);
        mode = "304";
        var notModified = await store.LoadAsync(root, default, forceRefresh: true);
        Assert(requests.Last().IfNoneMatch == "\"etag-v1\"" && notModified.Active.Length == 2 && notModified.CheckedAt == clock && updatedNotifications == 1,
            "conditional ETag request renews freshness on HTTP 304 without rewriting content or firing update event");

        // 4. Stale-While-Revalidate：过期非强制读取立即返回旧缓存，后台静默更新完成后通知并生效。
        clock = clock.AddHours(13);
        mode = "swr-v2";
        var staleImmediate = await store.LoadAsync(root, default, forceRefresh: false);
        Assert(staleImmediate.Active.Select(x => x.BangumiId).SequenceEqual(new long[] { 101, 204 }),
            "stale non-forced load returns cached schedule immediately without blocking on network");
        swrGate.TrySetResult();
        await store.WaitForInFlightAsync(root);
        var afterSwr = await store.LoadAsync(root, default, forceRefresh: false);
        Assert(afterSwr.Active.Select(x => x.BangumiId).SequenceEqual(new long[] { 101, 102 }) && updatedNotifications == 2,
            "background SWR refresh updates compact index and raises Updated notification");

        // 5. 全线路失败时返回旧缓存，并进入 15 分钟失败冷却期避免反复重试。
        clock = clock.AddHours(13);
        mode = "all-down";
        var beforeFailCount = requests.Count;
        var staleOnFail = await store.LoadAsync(root, default, forceRefresh: false);
        await store.WaitForInFlightAsync(root);
        var afterFailCount = requests.Count;
        Assert(staleOnFail.Active.Length == 2 && afterFailCount == beforeFailCount + 2,
            "stale refresh tries all configured CDN mirrors and keeps previous schedule when all fail");
        clock = clock.AddMinutes(5);
        _ = await store.LoadAsync(root, default, forceRefresh: false);
        await store.WaitForInFlightAsync(root);
        Assert(requests.Count == afterFailCount, "failure cooldown suppresses repeated network retries within 15 minutes");

        // 6. 多 CDN 回退：主源 503 时自动切换备选源成功。
        var fallbackDir = Path.Combine(root, "fallback");
        Directory.CreateDirectory(fallbackDir);
        mode = "fallback-only";
        var fallbackStore = new BroadcastScheduleStore(client, urls, () => clock);
        var fallbackIndex = await fallbackStore.LoadAsync(fallbackDir, default);
        Assert(fallbackIndex.SourceUrl == "https://fallback.example/data.json" && fallbackIndex.Active.Length == 2,
            "schedule store falls back to secondary CDN mirror when primary mirror fails");

        // 7. 兼容旧版 bangumi-data.json：自动原地精简迁移并清理 8 MB 旧文件，无需联网。
        var legacyDir = Path.Combine(root, "legacy");
        Directory.CreateDirectory(legacyDir);
        var legacyFile = Path.Combine(legacyDir, BroadcastScheduleStore.LegacyFileName);
        File.WriteAllText(legacyFile, rawV1);
        File.SetLastWriteTimeUtc(legacyFile, baseNow.UtcDateTime);
        var legacyRequestsBefore = requests.Count;
        var legacyStore = new BroadcastScheduleStore(client, urls, () => baseNow.AddHours(2));
        var migrated = await legacyStore.LoadAsync(legacyDir, default);
        Assert(requests.Count == legacyRequestsBefore && migrated.Active.Length == 2
            && File.Exists(Path.Combine(legacyDir, BroadcastScheduleStore.IndexFileName)) && !File.Exists(legacyFile),
            "legacy bangumi-data.json migrates offline into compact index and removes oversized raw file");

        // 8. BroadcastEntry[] 页面缓存：落盘后跨缓存读取与相等性对比正确。
        var cacheKey = "jellyfin:user|bgmuser";
        BroadcastTimeline.SaveCachedEntries(root, cacheKey, matched);
        var cachedEntries = BroadcastTimeline.TryGetCachedEntries(root, cacheKey);
        Assert(BroadcastTimeline.EntriesEqual(matched, cachedEntries),
            "broadcast dashboard entries cache persists and restores matched subjects accurately");
    }

    private sealed class ManualTimeProvider : TimeProvider
    {
        private DateTimeOffset _now = DateTimeOffset.UtcNow;
        public override DateTimeOffset GetUtcNow() => _now;
        public void Advance(TimeSpan duration) => _now += duration;
    }
}
