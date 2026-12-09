using System.Collections.Concurrent;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace OcPlayer.Windows.Services;

internal sealed record DiagnosticRecord(DateTimeOffset Time, string Level, string Message, int Suppressed = 0);
internal static class AppDiagnostics
{
    private static readonly object Gate = new();
    private static readonly ConcurrentQueue<(string Directory, string File, string Line)> PendingLines = new();
    private static int _flushScheduled;
    private static readonly Regex WindowsUserPathPattern = new(@"[A-Za-z]:\\Users\\[^\\\s""'<>]+(?:\\[^\s""'<>]*)?", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex UrlPattern = new(@"[a-z][a-z0-9+.-]*://[^\s""'<>]+", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex AuthHeaderPattern = new(@"\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex CredentialPattern = new(@"(""|')?\b(access[_-]?token|refresh[_-]?token|accesstoken|token|authorization|password|passwd|secret|api[_-]?key|apikey|x-emby-token|x-api-key|client[_-]?secret|cookie|set-cookie)\b(""|')?(\s*[:=]\s*)(?:""[^""]*""|'[^']*'|[^\s,;&}\]]+)", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex JwtPattern = new(@"\beyJ[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b", RegexOptions.Compiled);
    public static string DirectoryPath => Path.Combine(AppPaths.DataDirectory, "Logs");
    public static string FilePath => Path.Combine(DirectoryPath, "diagnostics.jsonl");
    public static string[] NativeTracePaths => new[] { "erika-playback.log", "erika-capi.log", "erika-danmaku.log" }.Select(x => Path.Combine(DirectoryPath, x)).ToArray();
    public static long NativeTraceBytes => NativeTracePaths.Sum(path =>
    {
        try { return File.Exists(path) ? new FileInfo(path).Length : 0L; }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return 0L; }
    });
    static AppDiagnostics()
    {
        RuntimeSettings.Changed += ConfigureDanmakuTrace;
        ConfigureDanmakuTrace(RuntimeSettings.Current);
        AppDomain.CurrentDomain.ProcessExit += (_, _) => Flush();
        AppDomain.CurrentDomain.UnhandledException += (_, _) => Flush();
    }
    private static void ConfigureDanmakuTrace(RuntimePreferences settings)
    {
        try { Directory.CreateDirectory(DirectoryPath); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return; }
        Environment.SetEnvironmentVariable("ERIKA_DANMAKU_TRACE_FILE", NativeTracePaths[2]);
        Environment.SetEnvironmentVariable("ERIKA_DANMAKU_TRACE", settings.DanmakuDiagnostics ? "1" : "0");
    }
    /// Called immediately before opening a source. Only detailed native trace waits for the next playback.
    public static void ConfigureNativeTrace()
    {
        var settings = RuntimeSettings.Current;
        try { Directory.CreateDirectory(DirectoryPath); foreach (var path in NativeTracePaths) if (File.Exists(path) && new FileInfo(path).Length > 8 * 1024 * 1024) File.Move(path, path + ".previous", true); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { Write("warning", "无法创建或轮转内核诊断日志：" + ex.Message); }
        Environment.SetEnvironmentVariable("ERIKA_PLAYBACK_TRACE_FILE", NativeTracePaths[0]);
        Environment.SetEnvironmentVariable("ERIKA_CAPI_TRACE_FILE", NativeTracePaths[1]);
        Environment.SetEnvironmentVariable("ERIKA_PLAYBACK_TRACE", settings.DetailedLogging ? "1" : "0");
        Environment.SetEnvironmentVariable("ERIKA_CAPI_TRACE", settings.DetailedLogging ? "1" : "0");
        Environment.SetEnvironmentVariable("ERIKA_CLOCK_TRACE", settings.DetailedLogging ? "1" : "0");
        ConfigureDanmakuTrace(settings);
    }
    public static void Write(string level, string message, bool danmaku = false)
    {
        if (danmaku ? !RuntimeSettings.Current.DanmakuDiagnostics : level is "debug" or "trace" && !RuntimeSettings.Current.DetailedLogging) return;
        // Never persist signed URLs, bearer values, user home paths or server credentials in diagnostics.
        message = WindowsUserPathPattern.Replace(message, "<user-path>");
        message = UrlPattern.Replace(message, "<URL>");
        message = AuthHeaderPattern.Replace(message, "$1 <redacted>");
        message = CredentialPattern.Replace(message, "$1$2$3$4<redacted>");
        message = JwtPattern.Replace(message, "<redacted-token>");
        var line = JsonSerializer.Serialize(new DiagnosticRecord(DateTimeOffset.Now, level, message)) + Environment.NewLine;
        PendingLines.Enqueue((DirectoryPath, FilePath, line));
        if (string.Equals(level, "error", StringComparison.OrdinalIgnoreCase))
        {
            Flush();
            return;
        }
        if (Interlocked.CompareExchange(ref _flushScheduled, 1, 0) == 0)
            _ = Task.Run(DrainBackground);
    }
    private static void DrainPendingLocked()
    {
        if (PendingLines.IsEmpty) return;
        var batches = new Dictionary<(string Directory, string File), StringBuilder>();
        while (PendingLines.TryDequeue(out var entry))
        {
            var key = (entry.Directory, entry.File);
            if (!batches.TryGetValue(key, out var builder))
                batches[key] = builder = new StringBuilder();
            builder.Append(entry.Line);
        }
        foreach (var ((dir, file), builder) in batches)
        {
            try
            {
                Directory.CreateDirectory(dir);
                if (File.Exists(file) && new FileInfo(file).Length > 4 * 1024 * 1024)
                    File.Move(file, Path.Combine(dir, "diagnostics-previous.jsonl"), true);
                File.AppendAllText(file, builder.ToString());
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { /* Logging must not interrupt playback. */ }
        }
    }
    private static void DrainBackground()
    {
        try
        {
            while (!PendingLines.IsEmpty)
            {
                lock (Gate) DrainPendingLocked();
            }
        }
        finally
        {
            Interlocked.Exchange(ref _flushScheduled, 0);
            if (!PendingLines.IsEmpty && Interlocked.CompareExchange(ref _flushScheduled, 1, 0) == 0)
                _ = Task.Run(DrainBackground);
        }
    }
    public static void Flush()
    {
        lock (Gate) DrainPendingLocked();
    }
    public static Task<(long Count, long Bytes, DiagnosticRecord[] Recent)> Read() => Task.Run(() =>
    {
        lock (Gate)
        {
            DrainPendingLocked();
            long count = 0, bytes = 0; var recent = new Queue<DiagnosticRecord>();
            if (Directory.Exists(DirectoryPath)) foreach (var path in Directory.EnumerateFiles(DirectoryPath, "diagnostics*.jsonl").OrderBy(File.GetLastWriteTimeUtc))
            {
                bytes += new FileInfo(path).Length;
                foreach (var line in File.ReadLines(path)) { if (line.Length == 0) continue; count++;
                    try { if (JsonSerializer.Deserialize<DiagnosticRecord>(line) is { } record) { recent.Enqueue(record); if (recent.Count > 100) recent.Dequeue(); } } catch (JsonException) { } }
            }
            return (count, bytes, recent.ToArray());
        }
    });
    public static void Clear()
    {
        lock (Gate)
        {
            while (PendingLines.TryDequeue(out _)) { }
            if (Directory.Exists(DirectoryPath)) foreach (var path in Directory.EnumerateFiles(DirectoryPath, "diagnostics*.jsonl")) File.Delete(path);
            foreach (var path in NativeTracePaths.SelectMany(x => new[] { x, x + ".previous" }).Where(File.Exists)) File.Delete(path);
        }
    }
}
