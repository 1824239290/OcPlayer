using Microsoft.UI.Xaml;
using OcPlayer.Windows.Services;

namespace OcPlayer.Windows;

public partial class App : Application
{
    private Window? _window;
    internal static CoreRuntime? Core { get; private set; }
    internal static string? CoreError { get; private set; }
    internal static string? StartupWarning { get; private set; }
    internal static bool DemoMode { get; private set; } = Environment.GetCommandLineArgs().Any(x => x.StartsWith("--demo-"));

    internal static bool IsLowIntegrityProcess()
    {
        if (!OperatingSystem.IsWindows()) return false;
        if (!OpenProcessToken(GetCurrentProcess(), 0x0008 /* TOKEN_QUERY */, out var token)) return false;
        try
        {
            GetTokenInformation(token, 25 /* TokenIntegrityLevel */, nint.Zero, 0, out var length);
            if (length <= 0) return false;
            var buffer = System.Runtime.InteropServices.Marshal.AllocHGlobal((int)length);
            try
            {
                if (!GetTokenInformation(token, 25, buffer, length, out _)) return false;
                var sid = System.Runtime.InteropServices.Marshal.ReadIntPtr(buffer);
                var count = System.Runtime.InteropServices.Marshal.ReadByte(GetSidSubAuthorityCount(sid));
                if (count == 0) return false;
                var rid = (uint)System.Runtime.InteropServices.Marshal.ReadInt32(GetSidSubAuthority(sid, (uint)(count - 1)));
                return rid < 0x2000; // Below SECURITY_MANDATORY_MEDIUM_RID
            }
            finally { System.Runtime.InteropServices.Marshal.FreeHGlobal(buffer); }
        }
        finally { CloseHandle(token); }
    }

    [System.Runtime.InteropServices.DllImport("kernel32.dll")]
    private static extern nint GetCurrentProcess();
    [System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(nint processHandle, uint desiredAccess, out nint tokenHandle);
    [System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(nint tokenHandle, int tokenInformationClass, nint tokenInformation, uint tokenInformationLength, out uint returnLength);
    [System.Runtime.InteropServices.DllImport("advapi32.dll")]
    private static extern nint GetSidSubAuthorityCount(nint pSid);
    [System.Runtime.InteropServices.DllImport("advapi32.dll")]
    private static extern nint GetSidSubAuthority(nint pSid, uint nSubAuthority);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(nint handle);

    internal static CoreRuntime EnsureCore(string credentialResource = "OcPlayer.Windows")
    {
        if (Core is not null) return Core;
        try
        {
            Core = new CoreRuntime(credentialResource);
            CoreError = null;
            StartupWarning = IsLowIntegrityProcess() && Core.Server is null && Core.Servers.Items.Count > 0
                ? "当前进程处于低完整性/受限目录，系统阻止读取已保存的账号凭据。请通过 scripts\\start-windows.ps1 启动或从正常安装目录运行。"
                : null;
            return Core;
        }
        catch (Exception ex)
        {
            CoreError = IsLowIntegrityProcess() && ex is UnauthorizedAccessException or IOException
                ? $"{ex.Message}（当前进程处于低完整性/受限目录，无法访问本机数据目录与凭据库，请通过 scripts\\start-windows.ps1 启动）"
                : ex.Message;
            throw;
        }
    }

    /// Close the main window through the normal AppWindow.Closing path so playback
    /// progress is finished before the helper starts replacing files.
    internal static void CloseMainWindowForUpdate()
    {
        if (Current is App app && app._window is { } window)
        {
            // The first Close is cancelled by AppWindow.Closing to finish reports;
            // Exit only after the real Closed event, when that cleanup is complete.
            window.Closed += (_, _) => Current?.Exit();
            window.Close();
        }
        else Current?.Exit();
    }

    internal static void LeaveDemo() => DemoMode = false;

    public App()
    {
        UnhandledException += (_, args) =>
        {
            AppDiagnostics.Write("error", args.Exception.ToString());
            AppDiagnostics.Flush();
            Console.Error.WriteLine(args.Exception.ToString());
        };
        InitializeComponent();
    }

    protected override async void OnLaunched(LaunchActivatedEventArgs args)
    {
        AppUpdateInstaller.CleanupStaleDownloads();
        var launchArguments = Environment.GetCommandLineArgs();
        var callbackIndex = Array.IndexOf(launchArguments, BangumiOAuthBrowser.CallbackArgument);
        if (callbackIndex >= 0)
        {
            try
            {
                // Protocol activation must only supply `<exe> --bangumi-oauth-callback <uri>`.
                // Handle it first and reject extra arguments so an unescaped URI cannot smuggle switches.
                if (callbackIndex != 1 || launchArguments.Length != 3)
                    throw new InvalidOperationException("回调参数无效。");
                using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                await BangumiOAuthBrowser.Forward(launchArguments[2], deadline.Token);
                Exit();
            }
            catch
            {
                // No Core, credentials or media session is opened in this process.
                _window = new Window { Title = "Bangumi 授权" };
                var message = new Microsoft.UI.Xaml.Controls.StackPanel { Spacing = 18, Padding = new Thickness(24) };
                message.Children.Add(new Microsoft.UI.Xaml.Controls.TextBlock { Text = "登录已取消、过期，或发起登录的窗口已关闭。请回到 OcPlayer 设置重新登录。", TextWrapping = TextWrapping.Wrap });
                var close = new Microsoft.UI.Xaml.Controls.Button { Content = "关闭" }; close.Click += (_, _) => _window.Close(); message.Children.Add(close);
                _window.Content = message; _window.AppWindow.ResizeClient(new global::Windows.Graphics.SizeInt32(420, 180)); _window.Activate();
            }
            return;
        }
        if (launchArguments.Length == 2 && launchArguments[1].StartsWith(AppDataMigration.Argument, StringComparison.Ordinal))
        {
            try { AppDataMigration.Import(launchArguments[1][AppDataMigration.Argument.Length..], AppPaths.DataDirectory); }
            catch (Exception ex) { Console.Error.WriteLine(ex.Message); Environment.ExitCode = 1; }
            Exit(); return;
        }
        if (launchArguments.Length == 2 && launchArguments[1].StartsWith("--verify-runtime=", StringComparison.Ordinal))
        {
            var output = launchArguments[1].Split('=', 2)[1].Trim();
            var allowed = true;
#if !DEBUG
            allowed = string.Equals(Environment.GetEnvironmentVariable("OCP_ALLOW_RUNTIME_PROBE"), "1", StringComparison.Ordinal);
#endif
            if (!allowed || AppPaths.IsUncOrDevicePath(output) || !Path.IsPathFullyQualified(output)
                || !output.EndsWith(".json", StringComparison.OrdinalIgnoreCase))
            {
                Environment.ExitCode = 1;
                Exit(); return;
            }
            try
            {
                var dataDirectory = AppPaths.DataDirectory;
                output = Path.GetFullPath(output);
                AppPaths.RejectReparsePoints(output, dataDirectory);
                Directory.CreateDirectory(Path.GetDirectoryName(output)!);
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine(ex.Message);
                Environment.ExitCode = 1;
                Exit(); return;
            }
            try
            {
                using var runtime = new CoreRuntime("OcPlayer.RuntimeProbe." + Guid.NewGuid().ToString("N"));
                using var presenter = new OcPlayer.CoreAdapter.ErikaPresenter();
                Core = runtime;
                var probeWindow = new MainWindow();
                probeWindow.Close();
                Core = null;
                var modules = System.Diagnostics.Process.GetCurrentProcess().Modules.Cast<System.Diagnostics.ProcessModule>()
                    .Where(x => new[] { "Microsoft.UI.Xaml.dll", "coreclr.dll", "vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll" }.Contains(x.ModuleName, StringComparer.OrdinalIgnoreCase))
                    .ToDictionary(x => x.ModuleName, x => x.FileName);
                File.WriteAllText(output, System.Text.Json.JsonSerializer.Serialize(new { passed = true, version = AppReleaseService.Version,
                    coreVersion = runtime.Version, kernelVersion = KernelVersion.Read(), modules, dataDirectory = runtime.DataDirectory }));
            }
            catch (Exception ex) { File.WriteAllText(output, System.Text.Json.JsonSerializer.Serialize(new { passed = false, error = ex.ToString() })); Environment.ExitCode = 1; }
            Exit(); return;
        }
        if (launchArguments.Length == 2 && string.Equals(launchArguments[1], BangumiOAuthBrowser.RegisterArgument, StringComparison.Ordinal))
        {
            try { BangumiOAuthBrowser.RegisterProtocol(); }
            catch (Exception ex) { Console.Error.WriteLine(ex.Message); Environment.ExitCode = 1; }
            Exit(); return;
        }
#if DEBUG
        if (launchArguments.Any(x => x.StartsWith("--verify-file-library=")))
        {
            var resource = "OcPlayer.UiFileLibraryTest." + Guid.NewGuid().ToString("N");
            var runtime = EnsureCore(resource);
            runtime.Danmaku.Settings.Save(new DanmakuPreferences(AutoLoad: false));
            RuntimeSettings.Save(new RuntimePreferences(SkipIntro: false, SkipOutro: false));
            _window = new MainWindow();
            _window.Closed += (_, _) =>
            {
                Core?.Dispose(); Core = null;
                var vault = new global::Windows.Security.Credentials.PasswordVault();
                try { vault.Remove(vault.Retrieve(resource, "danmaku-settings")); }
                catch (System.Runtime.InteropServices.COMException) { }
            };
            _window.Activate(); return;
        }
        var cadenceVerification = launchArguments.FirstOrDefault(x => x.StartsWith("--verify-danmaku-cadence="));
        if (cadenceVerification is not null)
        {
            var mediaPath = launchArguments.First(x => x.StartsWith("--open=")).Split('=', 2)[1];
            var resource = "OcPlayer.UiCadenceTest." + Guid.NewGuid().ToString("N");
            EnsureCore(resource);
            _window = new Preview.DanmakuCadenceVerification(mediaPath, cadenceVerification.Split('=', 2)[1], resource);
            _window.Closed += (_, _) => { Core?.Dispose(); Core = null; };
            _window.Activate(); return;
        }
        var serverConnectionVerification = launchArguments.FirstOrDefault(x => x.StartsWith("--verify-server-connection="));
        if (serverConnectionVerification is not null)
        {
            _window = new Preview.ServerConnectionVerification(serverConnectionVerification.Split('=', 2)[1]);
            _window.Activate(); return;
        }
        var nativeVerification = launchArguments.FirstOrDefault(x => x.StartsWith("--verify-native-player="));
        if (nativeVerification is not null)
        {
            var mediaPath = launchArguments.First(x => x.StartsWith("--open=")).Split('=', 2)[1];
            var resource = "OcPlayer.UiNativeTest." + Guid.NewGuid().ToString("N");
            EnsureCore(resource);
            _window = new Preview.NativePlayerVerification(mediaPath, nativeVerification.Split('=', 2)[1], resource);
            _window.Closed += (_, _) => { Core?.Dispose(); Core = null; };
            _window.Activate();
            return;
        }
        if (launchArguments.Contains("--verify-danmaku-ui"))
        {
            var mediaPath = launchArguments.First(x => x.StartsWith("--open=")).Split('=', 2)[1];
            var resource = "OcPlayer.UiDanmakuTest." + Guid.NewGuid().ToString("N");
            EnsureCore(resource);
            _window = new Preview.DanmakuVerificationWindow(mediaPath, resource);
            _window.Closed += (_, _) => { Core?.Dispose(); Core = null; };
            _window.Activate();
            return;
        }
        var moviePilotVerification = launchArguments.FirstOrDefault(x => x.StartsWith("--verify-moviepilot="));
        if (moviePilotVerification is not null)
        {
            _window = new Preview.MoviePilotPageVerification(moviePilotVerification.Split('=', 2)[1]);
            _window.Activate(); return;
        }
        var viewingVerification = Environment.GetCommandLineArgs().FirstOrDefault(x => x.StartsWith("--verify-viewing="));
        if (viewingVerification is not null)
        {
            EnsureCore("OcPlayer.UiViewingTest." + Guid.NewGuid().ToString("N"));
            _window = new Preview.ViewingPageVerification(viewingVerification.Split('=', 2)[1]);
            _window.Closed += (_, _) => { Core?.Dispose(); Core = null; };
            _window.Activate();
            return;
        }
        var verification = Environment.GetCommandLineArgs().FirstOrDefault(x => x.StartsWith("--demo-verify-transitions="));
        if (verification is not null)
        {
            _window = new Preview.PageTransitionVerification(verification.Split('=', 2)[1]);
            _window.Activate();
            return;
        }
#endif
        if (Environment.GetCommandLineArgs().Contains("--detail-controls-preview"))
        {
            _window = new Features.DetailControlsPreviewWindow();
#if DEBUG
            Preview.DemoCapture.Attach(_window);
#endif
            _window.Activate();
            return;
        }
        if (Environment.GetCommandLineArgs().Contains("--header-actions-preview"))
        {
            _window = new Features.HeaderActionsPreviewWindow();
#if DEBUG
            Preview.DemoCapture.Attach(_window);
#endif
            _window.Activate();
            return;
        }
        if (Environment.GetCommandLineArgs().Contains("--nav-preview"))
        {
            _window = new Features.NavigationPreviewWindow();
            _window.Activate();
            return;
        }
        if (!DemoMode)
        {
            try { EnsureCore(); }
            catch { /* The main window displays the load failure. */ }
        }
        var main = new MainWindow(); _window = main;
        var instance = Microsoft.Windows.AppLifecycle.AppInstance.GetCurrent();
        instance.Activated += (_, activation) => main.DispatcherQueue.TryEnqueue(() => main.HandleExternalActivation(activation));
        ((FrameworkElement)main.Content).Loaded += (_, _) => main.HandleExternalActivation(instance.GetActivatedEventArgs());
#if DEBUG
        Preview.DemoCapture.Attach(_window);
#endif
        _window.Closed += (_, _) => { Core?.Dispose(); Core = null; };
        _window.Activate();
        if (!DemoMode && Core is { } activeCore)
            _ = Task.Run(() => CoreRuntime.RunBackgroundMaintenance(activeCore));
    }
}
