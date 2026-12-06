using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;
using System.Text.Json;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Services;

internal static partial class Program
{
    private static async Task VerifyFileLibrary(string data)
    {
        var root = new DirectoryInfo(AppContext.BaseDirectory);
        while (root is not null && !File.Exists(Path.Combine(root.FullName, "core", "tests", "fixtures", "file_library_webdav.py"))) root = root.Parent;
        if (root is null) throw new InvalidOperationException("Cannot locate file library protocol fixture.");
        var start = new ProcessStartInfo("python") { RedirectStandardOutput = true, RedirectStandardError = true, UseShellExecute = false, CreateNoWindow = true };
        start.ArgumentList.Add(Path.Combine(root.FullName, "core", "tests", "fixtures", "file_library_webdav.py"));
        var clip = Environment.GetEnvironmentVariable("OCP_TEST_FILE_LIBRARY_MEDIA");
        if (!string.IsNullOrWhiteSpace(clip)) start.ArgumentList.Add(Path.GetFullPath(clip));
        using var fixture = Process.Start(start)!;
        var stderr = fixture.StandardError.ReadToEndAsync();
        using var deadline = new CancellationTokenSource(TimeSpan.FromMinutes(2)); var token = deadline.Token;
        var endpoint = JsonDocument.Parse((await fixture.StandardOutput.ReadLineAsync(token))!).RootElement.GetProperty("base").GetString()!;
        var resource = "OcPlayer.FileLibraryTest." + Guid.NewGuid().ToString("N");
        var credentialRefs = new List<string>();
        var config = JsonSerializer.Serialize(new { dataDirectory = data });
        var settings = new TmdbSettings(resource);
        settings.Save(new(ApiKey: "fixture-key", UseMirror: true, ApiMirror: endpoint + "/3"));
        string localId, movieId, remoteId;
        try
        {
            using (var core = new OcpCoreClient(config))
            using (var files = new FileLibraryService(core, settings, data, resource))
            {
                await files.Setup(token);
                Assert(files.Capabilities is { SchemaVersion: >= 5, RemoteProviders: true }, "bundled Core advertises multi-root local, WebDAV and SMB capabilities");
                var first = Path.Combine(data, "videos-one"); var second = Path.Combine(data, "videos-two"); var tv = Path.Combine(data, "shows");
                Directory.CreateDirectory(first); Directory.CreateDirectory(second);
                Directory.CreateDirectory(Path.Combine(tv, "Show", "Season 0")); Directory.CreateDirectory(Path.Combine(tv, "Show", "Season 1"));
                async Task MediaFile(string path)
                {
                    if (string.IsNullOrWhiteSpace(clip)) await File.WriteAllTextAsync(path, "fixture-video", token);
                    else File.Copy(clip, path);
                }
                await MediaFile(Path.Combine(first, "中文 100% # & (2020).mkv"));
                await MediaFile(Path.Combine(second, "Another (2021).mkv"));
                foreach (var name in new[] { "Show/Season 0/Show S00E01.mkv", "Show/Season 1/Show S01E01.mkv", "Show/Season 1/Show S01E02.mkv" })
                    await MediaFile(Path.Combine(tv, name));
                async Task<FileLibraryCreation> Create(string draft, string path, string type, string? source = null)
                {
                    var receipt = await files.Validate(draft, token); var access = await files.Sdk.PrepareAccessAsync(path, cancellation: token);
                    return await files.Create(new(draft, receipt.VerificationId, FileLibraryService.Revision(settings.Current), settings.Current.ApiBase,
                        access.AccessId, "本地媒体库", access.RootPath, type, type, source), token);
                }
                var local = await Create("local", first, "movies"); localId = local.Library.SourceId;
                await WaitScan(files, localId, token);
                var extra = await files.Sdk.PrepareAccessAsync(second, cancellation: token);
                await files.Sdk.AddRootAsync(localId, local.Library.LibraryId, extra.AccessId, extra.RootPath, cancellation: token);
                await WaitScan(files, localId, token);
                var tvLibrary = await Create("tv", tv, "tvshows");
                await WaitScan(files, localId, token);
                Assert(tvLibrary.Library.SourceId == localId && files.Sources.Count(x => x.Kind == "localFolder") == 1, "adding a category reuses the unique local source");
                Assert((await files.Sdk.LibrariesAsync(localId, token)).First(x => x.LibraryId == local.Library.LibraryId).Roots?.Length == 2, "one movie category retains multiple independent Windows folders");
                files.Select(localId); await files.RefreshHome(localId, token);
                Assert(files.Libraries.Length == 2 && files.Latest.Length == 3, "file catalog projects movie and TV categories into the shared home presentation");
                var movies = await files.Browse(localId, local.Library.LibraryId, "", new(), 0, token);
                Assert(movies.Items.Length == 2 && movies.Items.All(x => x.FileSourceId == localId && x.SourceUri is null), "browse keeps stable source identities without persisting playback URLs");
                var firstMovie = await files.Browse(localId, local.Library.LibraryId, "", new(), 0, token, limit: 1);
                var visibleMovies = await files.Browse(localId, local.Library.LibraryId, "", new(), 0, token, limit: 120);
                Assert(firstMovie.Items.Length == 1 && firstMovie.HasMore && visibleMovies.Items.Select(x => x.Id).SequenceEqual(movies.Items.Select(x => x.Id)),
                    "file-library refresh can request the retained visible range instead of resetting to the default page size");
                var movie = movies.Items[0]; movieId = movie.Id;
                var resolved = await files.Resolve(movie, 1, null, token);
                Assert(File.Exists(resolved.Uri) && resolved.FileLibrarySourceId == localId && resolved.Report is null, "local resolution produces an existing Windows path and no media-server report");
                if (clip is not null) VerifyFilePlayback(core, files, resolved);
                var checkpoint = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000d + 1;
                await files.Sdk.RecordProgressAsync(new(localId, movieId, 12, 100, false, false, checkpoint), token);
                Assert(!await files.Sdk.RecordProgressAsync(new(localId, movieId, 2, 100, false, false, checkpoint - 1), token), "late checkpoints cannot replace newer file progress");
                resolved = await files.Resolve(movie, 1, null, token);
                Assert(resolved.ResumeSeconds == 12, "file playback resumes from permanent Library.sqlite progress");
                await files.Sdk.MarkPlayedAsync(localId, movieId, true, recordedAt: checkpoint + 1, cancellation: token);
                Assert((await files.Resolve(movie, 1, null, token)).ResumeSeconds == 0, "explicitly watched files restart from the beginning");
                var history = new ViewingHistory(data);
                history.SaveActual(new("unscoped", "local", movie, DateTimeOffset.Now, 9, false));
                history.SaveActual(new("file-session", "file-library:" + localId, movie, DateTimeOffset.Now, 8, false));
                await history.SynchronizeFiles(files, localId, token);
                Assert(history.Entries("file-library:" + localId) is [{ Completed: true, ActualSeconds: 8 }], "file statistics merge permanent played state with actual time and exclude loose local playback");
                history.RemoveFileItems("file-library:" + localId, new HashSet<string> { movieId });
                Assert(history.Entries("file-library:" + localId).Length == 0 && history.Entries("local").Length == 1, "file history cleanup is scoped to the selected source and leaf IDs");
                var series = files.Latest.Single(x => x.Kind == "series");
                var detail = await files.Detail(series, token);
                Assert(detail.Seasons?.Any(x => x.Number == 0) == true && detail.Episodes?.Length == 2 && detail.SeasonNumber == 1, "series details preserve specials and choose a regular season by default");
                var next = await files.NextEpisode(detail, 1, token);
                Assert(next?.Episode == 2, "next episode resolves only an available indexed episode");
                var special = await files.Detail(series, token, detail.Seasons!.Single(x => x.Number == 0).Id);
                Assert(special.Episodes?.Single().SeasonNumber == 0 && await files.NextEpisode(special, 1, token) is null, "specials do not auto-advance into regular seasons");
                var refId = Guid.NewGuid().ToString("N"); credentialRefs.Add(refId);
                var davCredential = new FileLibraryWebDavCredential("basic", "user", "fixture-password");
                var remoteAccess = await files.Sdk.PrepareWebDavAsync(endpoint + "/dav/", davCredential, refId, token);
                var directory = await files.Sdk.BrowseWebDavAsync(remoteAccess.AccessId, "Movies", token);
                var verification = await files.Validate("dav", token);
                var input = new FileLibraryCreate("dav", verification.VerificationId, FileLibraryService.Revision(settings.Current), settings.Current.ApiBase,
                    remoteAccess.AccessId, "测试 WebDAV", directory.RootPath, "远程电影", "movies", Kind: "webdav");
                try
                {
                    await files.CreateRemoteSource(input with { SourceName = "" }, refId, davCredential, token);
                    throw new Exception("Core accepted a nameless source");
                }
                catch (InvalidOperationException)
                {
                    Assert(files.WebDavCredential(new("failed", "webdav", "", refId, directory.RootPath, 0)) is null,
                        "failed source creation removes its unused PasswordVault credential");
                }
                var dav = await files.CreateRemoteSource(input, refId, davCredential, token);
                remoteId = dav.Library.SourceId; await WaitScan(files, remoteId, token);
                var remoteMovie = (await files.Browse(remoteId, null, "", new(), 0, token)).Items.Single();
                var stream = await files.Resolve(remoteMovie, 1, null, token);
                Assert(stream.Uri.StartsWith("http://127.0.0.1:") && stream.ResourceLease is not null && stream.HttpHeaders?.Count == 0, "remote playback exposes only a capability URL and retains its lease");
                using var http = new HttpClient();
                using var request = new HttpRequestMessage(HttpMethod.Get, stream.Uri);
                request.Headers.Range = new(1024, 2047);
                using var response = await http.SendAsync(request, token);
                var bytes = await response.Content.ReadAsByteArrayAsync(token);
                var expectedByte = clip is null ? (byte)(1024 % 251) : File.ReadAllBytes(clip)[1024];
                Assert(response.StatusCode == HttpStatusCode.PartialContent && bytes.Length == 1024 && bytes[0] == expectedByte, "Windows host can seek the actual authenticated WebDAV Range bridge");
                stream.ResourceLease!.Dispose(); stream.ResourceLease.Dispose();
                try { using var after = await http.GetAsync(stream.Uri, token); Assert(!after.IsSuccessStatusCode, "released bridge rejects further readers"); }
                catch (HttpRequestException) { Assert(true, "released bridge closes its listener"); }
                var asset = (await files.Sdk.DetailAsync(remoteId, remoteMovie.Id, token)).Assets.Single();
                var lateReply = await core.CallAsync("library.playback.prepare", new { sourceId = remoteId, itemId = remoteMovie.Id, assetId = asset.AssetId }, token);
                var cancelledUri = PlaybackSession.Require(lateReply).GetProperty("uri").GetString();
                using (var cancelled = new CancellationTokenSource())
                {
                    cancelled.Cancel();
                    try
                    {
                        await files.Sdk.CompletePlaybackPreparationAsync(lateReply, cancelled.Token);
                        throw new Exception("Cancelled preparation returned a live playback lease");
                    }
                    catch (OperationCanceledException ex) when (ex.CancellationToken == cancelled.Token) { }
                }
                try { using var after = await http.GetAsync(cancelledUri, token); Assert(!after.IsSuccessStatusCode, "cancelling an acquired lease rejects further readers"); }
                catch (HttpRequestException) { Assert(true, "cancelling an acquired lease closes its listener"); }
                if (clip is not null) VerifyFilePlayback(core, files, await files.Resolve(remoteMovie, 1, null, token));
                await files.EnsureOnline(token);
                var candidates = await files.Sdk.CandidatesAsync(remoteId, remoteMovie.Id, "中文电影", token);
                await files.Sdk.BindAsync(remoteId, remoteMovie.Id, candidates.InputVersion, candidates.Candidates.First().Id, token);
                Assert((await files.Sdk.DetailAsync(remoteId, remoteMovie.Id, token)).Item.MatchStatus == "matched", "manual TMDB matching persists through the shared typed SDK");
                await files.Sdk.UnbindAsync(remoteId, remoteMovie.Id, token);
                Assert((await files.Sdk.DetailAsync(remoteId, remoteMovie.Id, token)).Item.MatchStatus != "matched", "manual unbind clears the saved match");
                await files.UpdateConnection(files.Sources.Single(x => x.SourceId == remoteId), new FileLibraryWebDavCredential("bearer", Token: "fixture-token"), token);
                settings.Save(settings.Current with { ApiKey = "" });
                Assert((await files.Sdk.PageAsync(new(localId), token)).Items.Length == 3, "removing TMDB credentials preserves existing local catalog reads");
                Assert(File.Exists((await files.Resolve(movie, 1, null, token)).Uri), "existing local playback remains available without TMDB credentials");
                files.Select(remoteId);
            }
            using (var core = new OcpCoreClient(config))
            using (var files = new FileLibraryService(core, settings, data, resource))
            {
                Assert(files.ActiveId == remoteId, "selected file source survives restarting the host");
                await files.Setup(token);
                var remoteMovie = (await files.Browse(remoteId, null, "", new(), 0, token)).Items.Single();
                var restored = await files.Resolve(remoteMovie, 1, null, token);
                Assert(restored.ResourceLease is not null, "remote credentials restore from Windows PasswordVault without a TMDB key"); restored.ResourceLease!.Dispose();
                Assert((await files.Sdk.ProgressAsync(localId, movieId, token))?.Played == true, "permanent watched state survives host restart");
                try { await files.Sdk.DetailAsync(remoteId, movieId, token); throw new Exception("Foreign source item resolved"); }
                catch (InvalidOperationException) { Assert(true, "catalog rejects cross-source identities"); }
                await files.DeleteSource(remoteId, token); credentialRefs.Clear();
                Assert(files.ActiveId is null && files.Sources.All(x => x.SourceId != remoteId), "removing selected source clears only its index and active selection");
                Assert(Directory.EnumerateFiles(Path.Combine(data, "videos-one")).Any(), "source management never deletes original media files");
            }
        }
        finally
        {
            fixture.Kill(entireProcessTree: true); await fixture.WaitForExitAsync();
            var vault = new global::Windows.Security.Credentials.PasswordVault();
            foreach (var name in credentialRefs.Select(x => "file-library:" + x).Append("tmdb-settings"))
                try { vault.Remove(vault.Retrieve(resource, name)); } catch (System.Runtime.InteropServices.COMException) { }
        }
    }

    private static void VerifyFilePlayback(OcpCoreClient core, FileLibraryService files, PlaybackSource source)
    {
        var hwnd = CreateWindowEx(0, "STATIC", "File library native playback", 0x80000000, 0, 0, 640, 360, 0, 0, 0, 0);
        if (hwnd == IntPtr.Zero) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            using var session = new PlaybackSession(core); string? error = null; session.Failed += value => error = value;
            session.Attach((ulong)hwnd.ToInt64(), 640, 360, 1); Marshal.Release(session.GetSwapChain());
            session.Open(source);
            Pump(session, core, () => session.Ready && Frames(session, "decodedVideoFrames") > 5 && Frames(session, "pushedAudioFrames") > 0, () => error);
            Assert(session.DurationSeconds > 60 && session.HasFirstFrame, "file-library source decodes video and audio through the real Windows presenter");
            session.Seek(25);
            Pump(session, core, () => session.PositionSeconds >= 26, () => error);
            session.SetPlaying(false);
            var position = session.PositionSeconds; PumpFor(session, core, .3);
            Assert(Math.Abs(session.PositionSeconds - position) < 1, "file-library seek and pause use the native decoder clock");
            Evidence.Add(new { stage = source.ResourceLease is null ? "file-local" : "file-webdav", session.PositionSeconds, session.DurationSeconds, session.Stats });
            session.Dispose(); // Match PlayerView: destroy all native readers before releasing the bridge.
            var saved = files.Sdk.ProgressAsync(source.FileLibrarySourceId!, source.Id).GetAwaiter().GetResult();
            Assert(saved is { PositionSeconds: >= 25, Completed: false } && PlaybackSession.Require(core.Call("progress.get", new { tenantId = source.TenantId, itemId = source.Id })).GetProperty("progress").ValueKind == JsonValueKind.Null,
                "native file playback writes only the permanent source-scoped library progress");
        }
        finally { source.ResourceLease?.Dispose(); DestroyWindow(hwnd); }
    }

    private static async Task WaitScan(FileLibraryService files, string sourceId, CancellationToken token)
    {
        while (true)
        {
            var jobs = await files.Sdk.JobsAsync(sourceId, token);
            if (jobs.All(x => x.Status is "completed" or "cancelled")) return;
            if (jobs.Any(x => x.Status is "failed" or "waitingPermission" or "partialFailure"))
                throw new InvalidOperationException(JsonSerializer.Serialize(jobs));
            await Task.Delay(25, token);
        }
    }
}
