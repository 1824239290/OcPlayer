namespace OcPlayer.CoreAdapter;

/// Ordered lifecycle reports with the same timeout/late-stop repair used by
/// macOS. Timing out releases the queue while retaining the actual HTTP task.
public sealed class PlaybackReportQueue(Func<string, object, Task> send, TimeSpan? timeout = null)
{
    private readonly TimeSpan _timeout = timeout ?? TimeSpan.FromSeconds(5);
    private readonly Dictionary<string, long> _generations = [];
    private readonly Dictionary<string, List<Task>> _late = [];
    private readonly Dictionary<string, Task> _repairs = [];
    private long _generation;
    private long _sessionGeneration;
    private string _key = "";
    public Task Completed { get; private set; } = Task.CompletedTask;
    public Task RepairsCompleted { get; private set; } = Task.CompletedTask;
    public event Action<string>? Failed;

    public void Begin(string key)
    {
        _key = key;
        _sessionGeneration = ++_generation;
        lock (_late)
        {
            // A repair may already be sending its Stopped when this item is
            // restarted. Carry that request into the new final-stop barrier.
            if (_repairs.TryGetValue(key, out var repair) && !repair.IsCompleted)
            {
                if (!_late.TryGetValue(key, out var reports)) _late[key] = reports = [];
                reports.Add(repair);
            }
        }
    }

    public void Enqueue(string method, object arguments, Func<Task>? onConfirmed = null)
    {
        var preceding = Completed;
        var key = _key;
        var generation = _sessionGeneration;
        Completed = Run();
        async Task Run()
        {
            await preceding.ConfigureAwait(false);
            var work = Send(method, arguments, key, generation);
            var timedOut = false;
            var succeeded = false;
            try { succeeded = await work.WaitAsync(_timeout).ConfigureAwait(false); }
            catch (TimeoutException)
            {
                timedOut = true;
                lock (_late)
                {
                    if (!_late.TryGetValue(key, out var reports)) _late[key] = reports = [];
                    reports.Add(work);
                }
                Failed?.Invoke($"{method} 超时；等待迟到请求后修复最终位置。");
            }
            if (method != "report.stopped") return;
            Task[] pending;
            lock (_late) pending = _late.GetValueOrDefault(key)?.ToArray() ?? [];
            if (pending.Length == 0)
            {
                if (!timedOut && succeeded && onConfirmed is not null)
                    await onConfirmed().ConfigureAwait(false);
                return;
            }
            var previousRepair = RepairsCompleted;
            var repair = Repair();
            lock (_late) _repairs[key] = repair;
            RepairsCompleted = Task.WhenAll(previousRepair, repair);
            async Task Repair()
            {
                await Task.WhenAll(pending).ConfigureAwait(false);
                lock (_generations)
                    if (_generations.GetValueOrDefault(key) != generation) return;
                var repaired = await Send("report.stopped", arguments, key, generation).ConfigureAwait(false);
                lock (_late)
                    if (_late.TryGetValue(key, out var reports)) reports.RemoveAll(pending.Contains);
                if (repaired && onConfirmed is not null)
                {
                    lock (_generations)
                        if (_generations.GetValueOrDefault(key) != generation) return;
                    await onConfirmed().ConfigureAwait(false);
                }
            }
        }
    }

    private async Task<bool> Send(string method, object arguments, string key, long generation)
    {
        try
        {
            await send(method, arguments).ConfigureAwait(false);
            if (method is "report.start" or "report.stopped")
                lock (_generations)
                    if (_generations.GetValueOrDefault(key) < generation) _generations[key] = generation;
            return true;
        }
        catch (Exception ex) { Failed?.Invoke(method + " 失败：" + ex.Message); return false; }
    }
}
