using System.Text.Json;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;

internal static partial class Program
{
    private static async Task VerifyPlaybackProgress(OcpCoreClient core, string data)
    {
        using var fixture = new BrowsingFixture();
        var profile = new ServerProfile("progress-regression", "jellyfin", fixture.Url, "user", "fixture-only");
        var server = new MediaServer(core, profile);
        var series = new DemoMedia("series", "Series", "", "", "", "", "", Kind: "series");
        var episode = series with { Id = "e2", Kind = "episode", SeriesId = "series", SeasonId = "s1", EpisodeNumber = 2 };
        await server.Refresh(default);
        var stale = await server.Detail(episode, default);
        await server.CacheDetail(series, stale, server.CacheRevision, "s1");
        void Save(double position) => PlaybackSession.Require(core.Call("cache.recordPlaybackProgress", new {
            tenantId = server.ProgressTenant, item = new { id = "e2", name = "Episode 2", kind = "episode" },
            positionSeconds = position, durationSeconds = 100, now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000d }));
        Save(42);
        var reopened = await server.Detail(episode, default);
        Assert(reopened.Episodes!.Single(x => x.MediaId == "e2").Progress == 42,
            "stale single-episode detail cannot override the last local position in the episode list");
        foreach (var cached in new[] { await server.CachedDetail(episode), await server.CachedDetail(series, "s1") })
            Assert(cached!.Episodes!.Single(x => x.MediaId == "e2").Progress == 42,
                "episode and series-season cache entries share the latest canonical progress");
        fixture.PauseEpisodes();
        var pending = server.Detail(series, default, "s1");
        await fixture.EpisodesStarted.WaitAsync(TimeSpan.FromSeconds(5));
        Save(60);
        fixture.ReleaseEpisodes();
        Assert((await pending).Episodes!.Single(x => x.MediaId == "e2").Progress == 60,
            "an in-flight response started before final playback cannot undo its newer position");
        await server.Refresh(default);
        Assert(server.Resume.Any(x => x.Id == "e2" && x.Progress == 60),
            "home supplements unconfirmed local playback missing from the server resume list");
        Save(100);
        await server.Refresh(default);
        Assert(server.Resume.All(x => x.Id != "e2"), "completed local playback leaves continue-watching before server confirmation");
        Assert((await server.CachedDetail(episode))!.Episodes!.Single(x => x.MediaId == "e2").Progress == 100,
            "cached episode progress remains complete when the server has not caught up");
        fixture.EpisodePlayed = true; fixture.EpisodePosition = 0;
        await server.Detail(episode, default);
        var record = PlaybackSession.Require(core.Call("progress.get", new { tenantId = server.ProgressTenant, itemId = "e2" })).GetProperty("progress");
        Assert(record.GetProperty("confirmedAt").ValueKind == JsonValueKind.Number,
            "server played flag and cleared position confirm natural completion like macOS");
        fixture.EpisodePlayed = false; fixture.EpisodePosition = 12;
        Assert((await server.Detail(episode, default)).Episodes!.Single(x => x.MediaId == "e2").Progress == 12,
            "a new remote replay can replace previously confirmed local completion");
        var other = new MediaServer(core, profile with { UserId = "other" });
        Save(80);
        Assert((await other.Detail(episode, default)).Episodes!.Single(x => x.MediaId == "e2").Progress == 12,
            "playback reconciliation is isolated by server and account");
        var restored = new MediaServer(core, profile);
        Assert((await restored.CachedDetail(series, "s1"))!.Episodes!.Single(x => x.MediaId == "e2").Progress == 80,
            "recreated sessions overlay persistent progress onto older browser caches");
        Assert(ReferenceEquals(PlaybackSession.GetReportQueue(core), PlaybackSession.GetReportQueue(core)),
            "recreated player sessions share one ordered report queue for the same Core client");
        await VerifyPlaybackReportQueue(data);
        await VerifyResumeResolutionAndProjection(core, fixture, server);
        await VerifyDeletedAndConfirmedResume(core, fixture, server, profile);
        VerifyNativeServerProgress(core, server, profile);
        Evidence.Add(new { stage = "playback-progress", cacheAliases = 2, sharedReconciliation = true });
    }

    private static async Task VerifyResumeResolutionAndProjection(OcpCoreClient core, BrowsingFixture fixture, MediaServer server)
    {
        var projectedFallback = server.Project(JsonSerializer.SerializeToElement(new
        {
            id = "fallback-ep",
            name = "Fallback Ep",
            kind = "episode",
            runtimeSeconds = 200d,
            playState = new { played = false, percentage = 0d, positionSeconds = 50d }
        }));
        Assert(Math.Abs(projectedFallback.Progress - 25d) < 1e-6,
            "Project derives progress from playState.positionSeconds when percentage is 0");

        var freshServer = new MediaServer(core, server.Profile with { UserId = "resume-resolve-user" });
        fixture.EpisodePlayed = false;
        fixture.EpisodePosition = 47.5;
        fixture.OmitPlayedPercentage = true;
        fixture.OmitItemUserData = false;
        try
        {
            var detail = await freshServer.Detail(new DemoMedia("series", "Series", "", "", "", "", "", Kind: "series"), default);
            var resolved = await freshServer.Resolve(detail, 2, default);
            Assert(Math.Abs(resolved.ResumeSeconds - 47.5) < 0.01,
                "Resolve preserves episode resume position when PlayedPercentage is omitted");
            Assert(fixture.Queries.Any(x => x.Contains("/Items/e2") && x.Contains("enableUserData=true")),
                "single item detail request explicitly includes enableUserData=true");

            fixture.OmitItemUserData = true;
            var fallbackResolved = await freshServer.Resolve(detail, 2, default);
            Assert(Math.Abs(fallbackResolved.ResumeSeconds - 47.5) < 0.01,
                "Resolve falls back to selected episode progress when item detail omits UserData");
        }
        finally
        {
            fixture.OmitPlayedPercentage = false;
            fixture.OmitItemUserData = false;
        }
    }

    private static async Task VerifyDeletedAndConfirmedResume(OcpCoreClient core, BrowsingFixture fixture, MediaServer server, ServerProfile profile)
    {
        // 1. Legacy progress.save payloads without name/kind must never appear as ghost cards in Resume.
        PlaybackSession.Require(core.Call("progress.save", new
        {
            tenantId = server.ProgressTenant,
            itemId = "legacy-deleted",
            positionSeconds = 1200d,
            durationSeconds = 3000d,
            completed = false,
            played = false,
            item = new { id = "legacy-deleted", title = "Legacy Deleted Movie" }
        }));
        await server.Refresh(default);
        Assert(server.Resume.All(x => x.Id != "legacy-deleted"),
            "legacy incomplete local_progress records must not be resurrected into continue-watching");

        // 2. Deleted items with valid local_progress are auto-purged by VerifySupplementedResume when server returns 404.
        var deletedMovie = new DemoMedia("deleted-movie", "Deleted Movie", "", "", "", "", "", Kind: "movie", DurationSeconds: 100);
        await server.CacheDetail(deletedMovie, deletedMovie, server.CacheRevision);
        PlaybackSession.Require(core.Call("cache.recordPlaybackProgress", new
        {
            tenantId = server.ProgressTenant,
            item = new { id = "deleted-movie", name = "Deleted Movie", kind = "movie" },
            positionSeconds = 45d,
            durationSeconds = 100d,
            now = (DateTimeOffset.UtcNow - DateTimeOffset.UnixEpoch).TotalSeconds
        }));
        fixture.DeletedIds.Add("deleted-movie");
        await server.Refresh(default);
        Assert(server.LastSupplementedResumeIds.Contains("deleted-movie"),
            "refresh tracks locally supplemented resume items missing from server response");
        var purged = await server.VerifySupplementedResume(default);
        Assert(purged.Contains("deleted-movie") && server.Resume.All(x => x.Id != "deleted-movie"),
            "404 verification purges deleted items from continue-watching and SQLite");
        Assert(await server.CachedDetail(deletedMovie) is null,
            "404 purge also removes stale detail cache");

        // 3. Clicking a cached deleted item throws ServerNotFoundException instead of silently returning stale cache.
        await server.CacheDetail(deletedMovie, deletedMovie, server.CacheRevision);
        var threwNotFound = false;
        try { _ = await server.Detail(deletedMovie, default); }
        catch (ServerNotFoundException) { threwNotFound = true; }
        Assert(threwNotFound && await server.CachedDetail(deletedMovie) is null,
            "404 on detail throws ServerNotFoundException and clears stale detail cache instead of falling back");

        // 4. Confirming playback report releases protection for short watches omitted by server resume.
        var shortRecordedAt = (DateTimeOffset.UtcNow - DateTimeOffset.UnixEpoch).TotalSeconds;
        PlaybackSession.Require(core.Call("cache.recordPlaybackProgress", new
        {
            tenantId = server.ProgressTenant,
            item = new { id = "short-watch", name = "Short Watch", kind = "movie" },
            positionSeconds = 10d,
            durationSeconds = 5000d,
            now = shortRecordedAt
        }));
        await server.Refresh(default);
        Assert(server.Resume.Any(x => x.Id == "short-watch"),
            "unconfirmed short watch is supplemented before server stop confirmation");
        PlaybackSession.Require(core.Call("cache.confirmProgress", new
        {
            tenantId = server.ProgressTenant,
            itemId = "short-watch",
            recordedAt = shortRecordedAt,
            now = shortRecordedAt + 0.0001
        }));
        await Task.Delay(5);
        await server.Refresh(default);
        Assert(server.Resume.All(x => x.Id != "short-watch"),
            "confirmed short watch is not resurrected when server omits it from resume");
        fixture.DeletedIds.Remove("deleted-movie");
    }

    private static void VerifyNativeServerProgress(OcpCoreClient core, MediaServer server, ServerProfile profile)
    {
        var hwnd = CreateWindowEx(0, "STATIC", "Playback progress regression", 0x80000000, 0, 0, 320, 180, 0, 0, 0, 0);
        if (hwnd == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
        try
        {
            using var session = new PlaybackSession(core);
            string? error = null; session.Failed += message => error = message;
            session.Attach((ulong)hwnd.ToInt64(), 320, 180, 1);
            System.Runtime.InteropServices.Marshal.Release(session.GetSwapChain());
            var source = new PlaybackSource("native-progress", "Native progress", Path.Combine(AppContext.BaseDirectory, "Fixtures", "playback-three-seconds.mp4"),
                server.ProgressTenant, Report: new PlaybackReport(JsonSerializer.SerializeToElement(profile, MediaServer.JsonOptions), "native-progress", null, null));
            session.Open(source);
            Pump(session, core, () => session.Ready && session.PositionSeconds > .15, () => error);
            session.SetPlaying(false); session.SaveProgress();
            var record = PlaybackSession.Require(core.Call("progress.get", new { tenantId = server.ProgressTenant, itemId = source.Id })).GetProperty("progress");
            Assert(record.GetProperty("positionSeconds").GetDouble() > 0 && !record.GetProperty("completed").GetBoolean(),
                "actual native server playback persists its paused position through shared cache progress");
            PlaybackSession.Require(core.Call("cache.updatePlayState", new { tenantId = server.ProgressTenant, itemId = source.Id,
                state = new { played = true, percentage = 1, positionSeconds = session.PositionSeconds }, now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000d }));
            session.SaveProgress();
            record = PlaybackSession.Require(core.Call("progress.get", new { tenantId = server.ProgressTenant, itemId = source.Id })).GetProperty("progress");
            Assert(record.GetProperty("played").GetBoolean(), "native progress checkpoints preserve an explicit watched state like macOS");
            session.SetPlaying(true);
            Pump(session, core, () => session.HasEnded, () => error);
            record = PlaybackSession.Require(core.Call("progress.get", new { tenantId = server.ProgressTenant, itemId = source.Id })).GetProperty("progress");
            Assert(record.GetProperty("completed").GetBoolean(), "actual native EOF records completion through the shared progress path");
            session.Stop(); session.ReportingCompleted.GetAwaiter().GetResult(); session.ReportingRepairsCompleted.GetAwaiter().GetResult();
            record = PlaybackSession.Require(core.Call("progress.get", new { tenantId = server.ProgressTenant, itemId = source.Id })).GetProperty("progress");
            Assert(record.GetProperty("confirmedAt").ValueKind == JsonValueKind.Number,
                "stopping after natural EOF does not overwrite recordedAt before report.stopped confirmation");

            // Verify native resume seek lands at the requested position and emits diagnostics.
            var diagnostics = new List<string>();
            session.Diagnostic += message => diagnostics.Add(message);
            var resumeSource = new PlaybackSource("native-resume", "Native resume", Path.Combine(AppContext.BaseDirectory, "Fixtures", "playback-three-seconds.mp4"),
                server.ProgressTenant, ResumeSeconds: 1.5);
            session.Open(resumeSource);
            Pump(session, core, () => session.Ready && session.PositionSeconds >= 1.2 && diagnostics.Any(x => x.Contains("FirstPosition")), () => error);
            Assert(session.PositionSeconds >= 1.2, "native resume playback starts near the requested resume position");
            Assert(diagnostics.Any(x => x.Contains("PlaybackSession.Open") && x.Contains("origin=source"))
                && diagnostics.Any(x => x.Contains("FirstPosition")),
                "resume playback emits Open and FirstPosition diagnostic records");
            session.Stop();
        }
        finally { DestroyWindow(hwnd); }
    }

    private static async Task VerifyPlaybackReportQueue(string data)
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var position = 0;
        var stops = 0;
        var errors = new List<string>();
        var queue = new PlaybackReportQueue(async (method, value) =>
        {
            if (method == "report.progress") await release.Task;
            position = (int)value;
            if (method == "report.stopped") Interlocked.Increment(ref stops);
        }, TimeSpan.FromMilliseconds(30));
        queue.Failed += message => { lock (errors) errors.Add(message); };
        var confirmations = 0;
        queue.Begin("server:user:movie");
        queue.Enqueue("report.start", 0);
        queue.Enqueue("report.progress", 12);
        queue.Enqueue("report.stopped", 95, () => { Interlocked.Increment(ref confirmations); return Task.CompletedTask; });
        await queue.Completed.WaitAsync(TimeSpan.FromSeconds(3));
        Assert(position == 95 && stops == 1 && errors.Count == 1 && confirmations == 0,
            "a noncooperative progress report times out without blocking final stopped reporting or confirming early");
        release.SetResult();
        await queue.RepairsCompleted.WaitAsync(TimeSpan.FromSeconds(3));
        Assert(position == 95 && stops == 2 && confirmations == 1,
            "late progress is repaired by another stopped report at the final position and then confirmed");

        var failedConfirmations = 0;
        var failingQueue = new PlaybackReportQueue((_, _) => throw new InvalidOperationException("offline"), TimeSpan.FromMilliseconds(30));
        failingQueue.Begin("offline-item");
        failingQueue.Enqueue("report.stopped", 42, () => { Interlocked.Increment(ref failedConfirmations); return Task.CompletedTask; });
        await failingQueue.Completed.WaitAsync(TimeSpan.FromSeconds(3));
        Assert(failedConfirmations == 0, "failed stop reporting must not confirm local progress");

        var failedOpenReport = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        stops = 0;
        var failedOpen = new PlaybackReportQueue(async (method, value) =>
        {
            if (method == "report.progress") await failedOpenReport.Task;
            position = (int)value;
            if (method == "report.stopped") Interlocked.Increment(ref stops);
        }, TimeSpan.FromMilliseconds(30));
        failedOpen.Begin("same-item"); failedOpen.Enqueue("report.progress", 10); failedOpen.Enqueue("report.stopped", 40);
        await failedOpen.Completed;
        failedOpen.Begin("same-item"); // The replacement source fails before it can report start.
        failedOpenReport.SetResult();
        await failedOpen.RepairsCompleted.WaitAsync(TimeSpan.FromSeconds(3));
        Assert(position == 40 && stops == 2,
            "a failed replacement open leaves the previous final-position repair active");

        var old = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var restarted = new PlaybackReportQueue(async (method, value) =>
        {
            if (method == "report.progress") await old.Task;
            position = (int)value;
        }, TimeSpan.FromMilliseconds(30));
        restarted.Begin("same-item");
        restarted.Enqueue("report.progress", 10); restarted.Enqueue("report.stopped", 40);
        await restarted.Completed;
        restarted.Begin("same-item"); restarted.Enqueue("report.start", 0);
        old.SetResult();
        await restarted.RepairsCompleted;
        restarted.Enqueue("report.stopped", 70);
        await restarted.Completed; await restarted.RepairsCompleted;
        Assert(position == 70, "same-item restart supersedes the old repair and retains the new final position");

        var lateProgress = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var repairStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var repairRelease = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        stops = 0;
        var racing = new PlaybackReportQueue(async (method, value) =>
        {
            if (method == "report.progress") await lateProgress.Task;
            if (method == "report.stopped" && Interlocked.Increment(ref stops) == 2)
            { repairStarted.SetResult(); await repairRelease.Task; }
            position = (int)value;
        }, TimeSpan.FromMilliseconds(30));
        racing.Begin("movie"); racing.Enqueue("report.progress", 10); racing.Enqueue("report.stopped", 40);
        await racing.Completed; lateProgress.SetResult();
        await repairStarted.Task.WaitAsync(TimeSpan.FromSeconds(3));
        racing.Begin("movie"); racing.Enqueue("report.start", 0); racing.Enqueue("report.stopped", 80);
        await racing.Completed; repairRelease.SetResult();
        await racing.RepairsCompleted.WaitAsync(TimeSpan.FromSeconds(3));
        Assert(position == 80, "a repair already in flight at same-item restart cannot replace the new final position");

        // Verify repair-tracking predicate does not falsely report pending repairs on normal completion.
        var previousData = Environment.GetEnvironmentVariable("OCP_DATA_DIRECTORY");
        var repairData = Path.Combine(data, "repair-tracking");
        Directory.CreateDirectory(repairData);
        Environment.SetEnvironmentVariable("OCP_DATA_DIRECTORY", repairData);
        try
        {
            using var runtime = new CoreRuntime("OcPlayer.RepairTracking." + Guid.NewGuid().ToString("N"));
            var fastQueue = new PlaybackReportQueue((_, _) => Task.CompletedTask, TimeSpan.FromMilliseconds(30));
            fastQueue.Begin("fast-item");
            fastQueue.Enqueue("report.stopped", 50);
            runtime.TrackReports(fastQueue.Completed);
            runtime.TrackReportRepair(fastQueue.Completed, () => fastQueue.RepairsCompleted);
            await runtime.FinishReports();
            Assert(runtime.FinishReportRepairs().IsCompleted,
                "normal completed playback reports do not falsely flag pending late-report repairs");

            var delayedProgress = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var slowQueue = new PlaybackReportQueue(async (method, _) =>
            {
                if (method == "report.progress") await delayedProgress.Task;
            }, TimeSpan.FromMilliseconds(30));
            slowQueue.Begin("slow-item");
            slowQueue.Enqueue("report.progress", 10);
            slowQueue.Enqueue("report.stopped", 50);
            runtime.TrackReports(slowQueue.Completed);
            runtime.TrackReportRepair(slowQueue.Completed, () => slowQueue.RepairsCompleted);
            await runtime.FinishReports();
            var pendingRepairs = runtime.FinishReportRepairs();
            Assert(!pendingRepairs.IsCompleted,
                "timed-out progress reports are detected as pending repairs after FinishReports");
            delayedProgress.SetResult();
            await pendingRepairs.WaitAsync(TimeSpan.FromSeconds(3));
            Assert(runtime.FinishReportRepairs().IsCompleted,
                "completed late-report repairs clear cleanly on subsequent checks");
        }
        finally { Environment.SetEnvironmentVariable("OCP_DATA_DIRECTORY", previousData); }
    }
}
