using System.Diagnostics;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32;

namespace OcPlayer.Windows.Services;

internal enum AppUpdatePhase
{
    Idle,
    Downloading,
    Verifying,
    Ready,
    Installing,
    Failed
}

internal sealed record AppUpdateStatus(
    AppUpdatePhase Phase,
    string? Version = null,
    long Received = 0,
    long Total = 0,
    string? Message = null)
{
    public bool IsBusy => Phase is AppUpdatePhase.Downloading or AppUpdatePhase.Verifying or AppUpdatePhase.Installing;
    public bool IsReady => Phase == AppUpdatePhase.Ready;
    public double Fraction => Total > 0 ? Math.Clamp((double)Received / Total, 0, 1) : 0;
}

/// Downloads the published Inno Setup installer, verifies its SHA-256, and hands the
/// install to a detached PowerShell helper once the app process has exited. The helper
/// runs the installer silently in the existing install directory and reopens the app.
internal static class AppUpdateInstaller
{
    private static readonly object Gate = new();
    private static readonly HttpClient Http = new(new SocketsHttpHandler
    {
        PooledConnectionLifetime = TimeSpan.FromMinutes(2),
        AutomaticDecompression = DecompressionMethods.None
    })
    { Timeout = TimeSpan.FromMinutes(15) };

    private static AppUpdateStatus _status = new(AppUpdatePhase.Idle);
    private static string? _installerPath;
    private static string? _installerVersion;
    private static long _generation;

    public static AppUpdateStatus Status
    {
        get { lock (Gate) return _status; }
    }

    public static string? PreparedInstallerPath
    {
        get { lock (Gate) return _installerPath; }
    }

    public static event Action<AppUpdateStatus>? Changed;

    /// Remove abandoned update files/directories from earlier app runs.
    public static void CleanupStaleDownloads()
    {
        try
        {
            var root = Path.Combine(Path.GetTempPath(), "OcPlayerUpdate");
            if (!Directory.Exists(root)) return;
            foreach (var directory in Directory.EnumerateDirectories(root))
                if (Directory.GetLastWriteTimeUtc(directory) < DateTime.UtcNow.AddDays(-1)) TryDeleteDirectory(directory);
            foreach (var file in Directory.EnumerateFiles(root))
                if (File.GetLastWriteTimeUtc(file) < DateTime.UtcNow.AddDays(-1)) File.Delete(file);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            AppDiagnostics.Write("debug", "清理更新临时文件失败：" + ex.Message);
        }
    }

    public static async Task<bool> DownloadAndPrepareAsync(AppRelease release, CancellationToken token = default)
    {
        if (release.Installer is not { } installer)
        {
            Publish(new(AppUpdatePhase.Failed, release.Tag, Message: "这个版本没有可用的 Windows 更新包，请前往 GitHub 下载。"));
            return false;
        }

        long generation;
        string? previousPath;
        lock (Gate)
        {
            if (_status.IsBusy) return false;
            generation = ++_generation;
            previousPath = _installerPath;
            _installerPath = null;
            _installerVersion = null;
            _status = new(AppUpdatePhase.Downloading, release.Tag, 0, installer.Size);
        }
        if (previousPath is not null) TryDeleteDirectory(Path.GetDirectoryName(previousPath));
        Notify(_status);

        string? workDirectory = null;
        try
        {
            var expected = await ResolveExpectedSha256Async(release, installer, token).ConfigureAwait(false);
            var tempRoot = Path.Combine(Path.GetTempPath(), "OcPlayerUpdate");
            Directory.CreateDirectory(tempRoot);
            workDirectory = Path.Combine(tempRoot, Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(workDirectory);
            var destination = Path.Combine(workDirectory, "Setup.exe");

            using var request = new HttpRequestMessage(HttpMethod.Get, installer.Url);
            request.Headers.TryAddWithoutValidation("User-Agent", RuntimeSettings.Current.EffectiveUserAgent);
            using var response = await Http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
            if (!response.IsSuccessStatusCode)
                throw new InvalidOperationException("下载更新失败（HTTP " + (int)response.StatusCode + "）");

            var contentLength = response.Content.Headers.ContentLength ?? 0;
            var total = contentLength > 0 ? contentLength : installer.Size;
            using var input = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
            using var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 16, useAsync: true);
            using var hasher = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            var buffer = new byte[1 << 16];
            long received = 0;
            var lastPercent = -1;
            var lastReported = 0L;
            int read;
            while ((read = await input.ReadAsync(buffer.AsMemory(), token).ConfigureAwait(false)) > 0)
            {
                await output.WriteAsync(buffer.AsMemory(0, read), token).ConfigureAwait(false);
                hasher.AppendData(buffer, 0, read);
                received += read;
                var percent = total > 0 ? (int)Math.Min(100, received * 100 / total) : -1;
                if (percent != lastPercent || received - lastReported >= 1024 * 1024)
                {
                    lastPercent = percent;
                    lastReported = received;
                    PublishIfGeneration(generation, new(AppUpdatePhase.Downloading, release.Tag, received, total));
                }
            }
            await output.FlushAsync(token).ConfigureAwait(false);

            if (installer.Size > 0 && received != installer.Size)
                throw new InvalidOperationException($"更新包大小不对（应为 {installer.Size} 字节，实际 {received} 字节）。");
            PublishIfGeneration(generation, new(AppUpdatePhase.Verifying, release.Tag, received, total));
            var actual = Convert.ToHexString(hasher.GetHashAndReset()).ToLowerInvariant();
            if (!string.Equals(actual, expected, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("下载的更新包校验失败，请重试。");

            lock (Gate)
            {
                if (generation != _generation) return false;
                _installerPath = destination;
                _installerVersion = release.Tag;
                _status = new(AppUpdatePhase.Ready, release.Tag, received, total);
            }
            Notify(_status);
            AppDiagnostics.Write("info", "应用内更新：已下载并校验 " + release.Version);
            return true;
        }
        catch (Exception ex)
        {
            if (workDirectory is not null) TryDeleteDirectory(workDirectory);
            var message = ex is OperationCanceledException ? "已取消下载更新。" : ex.Message;
            AppDiagnostics.Write("warning", "应用内更新失败：" + ex.Message);
            lock (Gate)
            {
                if (generation == _generation)
                    _status = new(AppUpdatePhase.Failed, release.Tag, Message: message);
            }
            Notify(_status);
            return false;
        }
    }

    private static async Task<string> ResolveExpectedSha256Async(AppRelease release, AppUpdateAsset installer, CancellationToken token)
    {
        if (!string.IsNullOrWhiteSpace(installer.Sha256)) return installer.Sha256;
        if (string.IsNullOrWhiteSpace(release.ChecksumUrl))
            throw new InvalidOperationException("这个版本没有提供可校验的更新摘要，请前往 GitHub 手动下载。");

        using var request = new HttpRequestMessage(HttpMethod.Get, release.ChecksumUrl);
        request.Headers.TryAddWithoutValidation("User-Agent", RuntimeSettings.Current.EffectiveUserAgent);
        using var response = await Http.SendAsync(request, token).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
            throw new InvalidOperationException("获取更新校验文件失败（HTTP " + (int)response.StatusCode + "）");
        var text = await response.Content.ReadAsStringAsync(token).ConfigureAwait(false);
        foreach (var raw in text.Split('\n'))
        {
            var line = raw.Trim();
            if (line.Length == 0) continue;
            var fields = line.Split(new[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
            if (fields.Length < 2) continue;
            var hash = fields[0];
            var name = string.Join(" ", fields.Skip(1)).TrimStart('*');
            if (name.Equals(installer.Name, StringComparison.OrdinalIgnoreCase)
                && hash.Length == 64 && hash.All(Uri.IsHexDigit)) return hash.ToLowerInvariant();
        }
        throw new InvalidOperationException("更新校验文件中没有安装包的摘要。");
    }

    /// Schedule the helper and request app exit. Returns false when the helper could not
    /// be started; the caller keeps the app open so the user can retry.
    public static bool StartInstallAndRelaunch()
    {
        string installerPath;
        string version;
        lock (Gate)
        {
            if (_status.Phase == AppUpdatePhase.Installing) return true;
            if (_status.Phase != AppUpdatePhase.Ready || _installerPath is null || _installerVersion is null
                || !File.Exists(_installerPath))
            {
                _status = new(AppUpdatePhase.Failed, _status.Version, Message: "更新包不在了，请重新下载。");
                installerPath = "";
                version = "";
            }
            else
            {
                installerPath = _installerPath;
                version = _installerVersion;
                _status = new(AppUpdatePhase.Installing, version);
            }
        }
        if (installerPath.Length == 0) { Notify(_status); return false; }
        Notify(_status);
        try
        {
            StartRelaunchHelper(installerPath, version);
            return true;
        }
        catch (Exception ex)
        {
            AppDiagnostics.Write("warning", "应用内更新：启动安装助手失败：" + ex.Message);
            lock (Gate)
            {
                if (_status.Phase == AppUpdatePhase.Installing && _status.Version == version)
                    _status = new(AppUpdatePhase.Failed, version, Message: "无法启动更新程序：" + ex.Message);
            }
            Notify(_status);
            return false;
        }
    }

    /// Clean a downloaded-but-not-installed update, e.g. after switching update channels.
    public static void DiscardPreparedUpdate()
    {
        string? path;
        lock (Gate)
        {
            if (_status.IsBusy) return;
            path = _installerPath;
            _installerPath = null;
            _installerVersion = null;
            _generation++;
            _status = new(AppUpdatePhase.Idle);
        }
        if (path is not null) TryDeleteDirectory(Path.GetDirectoryName(path));
        Notify(_status);
    }

    private static void StartRelaunchHelper(string installerPath, string version)
    {
        var installDirectory = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppContext.BaseDirectory));
        var executable = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(executable) || !File.Exists(executable))
            executable = Path.Combine(installDirectory, "OcPlayer.Windows.exe");
        if (!File.Exists(executable)) throw new InvalidOperationException("找不到当前应用的可执行文件。");

        // Keep helper + log in the installer's own workspace: the helper's finally block
        // removes this directory when the install ends (or the next cleanup removes it).
        var helperDirectory = Path.GetDirectoryName(installerPath) ?? throw new InvalidOperationException("更新包目录无效。");
        var scriptPath = Path.Combine(helperDirectory, "apply-update.ps1");
        var logPath = Path.Combine(helperDirectory, "apply-update.log");
        File.WriteAllText(scriptPath, HelperScript, new UTF8Encoding(false));

        var systemDirectory = Environment.GetFolderPath(Environment.SpecialFolder.System);
        var powershell = Path.Combine(systemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");
        if (!File.Exists(powershell)) powershell = "powershell.exe";
        var start = new ProcessStartInfo
        {
            FileName = powershell,
            UseShellExecute = false,
            CreateNoWindow = true,
            WindowStyle = ProcessWindowStyle.Hidden,
            WorkingDirectory = helperDirectory
        };
        foreach (var argument in new[]
                 {
                     "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                     "-File", scriptPath, "-WaitPid", Environment.ProcessId.ToString(),
                     "-Installer", installerPath, "-InstallDir", installDirectory,
                     "-ExePath", executable, "-Scope", DetectInstallScope(installDirectory),
                     "-LogPath", logPath
                 }) start.ArgumentList.Add(argument);

        using var helper = Process.Start(start) ?? throw new InvalidOperationException("无法启动更新助手。");
        AppDiagnostics.Write("info", "应用内更新：已启动安装助手，准备重启到 " + version);
    }

    private static string DetectInstallScope(string installDirectory)
    {
        try
        {
            using (var key = Registry.CurrentUser.OpenSubKey(@"Software\OcPlayer\Windows\Installer"))
                if (SameDirectory(key?.GetValue("InstallLocation") as string, installDirectory)) return "currentuser";
            using (var key = Registry.LocalMachine.OpenSubKey(@"Software\OcPlayer\Windows\Installer"))
                if (SameDirectory(key?.GetValue("InstallLocation") as string, installDirectory)) return "allusers";
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException)
        {
            AppDiagnostics.Write("debug", "读取安装范围失败：" + ex.Message);
        }

        var programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        var programFilesX86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
        return AppPaths.IsWithin(installDirectory, programFiles)
            || !string.IsNullOrEmpty(programFilesX86) && AppPaths.IsWithin(installDirectory, programFilesX86)
            ? "allusers" : "currentuser";
    }

    private static bool SameDirectory(string? registered, string directory)
    {
        if (string.IsNullOrWhiteSpace(registered)) return false;
        try
        {
            return string.Equals(
                Path.TrimEndingDirectorySeparator(Path.GetFullPath(registered.Trim().Trim('"'))),
                directory, StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return false;
        }
    }

    private static void PublishIfGeneration(long generation, AppUpdateStatus status)
    {
        lock (Gate)
        {
            if (generation != _generation) return;
            _status = status;
        }
        Notify(status);
    }

    private static void Publish(AppUpdateStatus status)
    {
        lock (Gate) _status = status;
        Notify(status);
    }

    private static void Notify(AppUpdateStatus status)
    {
        try { Changed?.Invoke(status); }
        catch (Exception ex) { AppDiagnostics.Write("debug", "应用内更新状态回调失败：" + ex.Message); }
    }

    private static void TryDeleteDirectory(string? directory)
    {
        if (string.IsNullOrWhiteSpace(directory)) return;
        try { Directory.Delete(directory, recursive: true); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
    }

    private const string HelperScript = """
        param(
          [int]$WaitPid,
          [string]$Installer,
          [string]$InstallDir,
          [string]$ExePath,
          [string]$Scope,
          [string]$LogPath
        )
        $ErrorActionPreference = 'Stop'
        function Write-Log([string]$Message) {
          try { Add-Content -LiteralPath $LogPath -Value ((Get-Date).ToString('o') + ' ' + $Message) -Encoding UTF8 } catch { }
        }
        function Start-OldApp {
          try {
            if (Test-Path -LiteralPath $ExePath) { Start-Process -FilePath $ExePath -WorkingDirectory $InstallDir | Out-Null }
          } catch { }
        }
        try {
          Write-Log "waiting for pid $WaitPid"
          $deadline = (Get-Date).AddMinutes(2)
          while ((Get-Process -Id $WaitPid -ErrorAction SilentlyContinue) -and ((Get-Date) -lt $deadline)) {
            Start-Sleep -Milliseconds 200
          }
          Write-Log 'starting installer'
          $argLine = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /DIR="' + $InstallDir + '"'
          if ($Scope -eq 'allusers') { $argLine += ' /ALLUSERS' } elseif ($Scope -eq 'currentuser') { $argLine += ' /CURRENTUSER' }
          $p = Start-Process -FilePath $Installer -ArgumentList $argLine -Wait -PassThru
          Write-Log ("installer exit " + $p.ExitCode)
          if ($p.ExitCode -ne 0) { Start-OldApp; exit $p.ExitCode }
          if (Test-Path -LiteralPath $ExePath) {
            Start-Process -FilePath $ExePath -WorkingDirectory $InstallDir | Out-Null
            Write-Log 'new version started'
          } else {
            Write-Log 'installed executable missing'
            Start-OldApp
            exit 2
          }
        } catch {
          Write-Log ("error: " + $_.Exception.Message)
          Start-OldApp
          exit 1
        } finally {
          try { Remove-Item -LiteralPath (Split-Path -Parent $Installer) -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
        """;
}
