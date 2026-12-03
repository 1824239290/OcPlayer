using System.Runtime.InteropServices;
using System.Text;
using Microsoft.UI.Content;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using WinRT;

namespace OcPlayer.Windows.Services;

/// Coordinates WinUI 3 and Win32 cursor hiding on the UI thread:
/// 1) Creates a 32x32 32bpp transparent ARGB HCURSOR (with 1bpp monochrome fallback)
///    and converts it via IInputCursorStaticsInterop::CreateFromHCursor into a native
///    WinUI InputCursor.
/// 2) Drives InputPointerSource.GetForIsland(XamlRoot.ContentIsland).Cursor directly
///    (and re-asserts it if WinUI resets it during layout/fade/background transitions),
///    in addition to UIElement.ProtectedCursor on PlayerView and VideoGestures.
/// 3) Enforces WM_SETCURSOR after DefSubclassProc, balanced ShowCursor(false)/(true),
///    and an async 1px round-trip nudge (across message-pump frames so win32k does not
///    coalesce it away) to force Windows 11 InputSite to re-evaluate cursor state.
internal sealed class PlayerPointerController : IDisposable
{
    private const uint WmSetCursor = 0x0020;
    private const uint WmNcDestroy = 0x0082;
    private const uint InputMouse = 0;
    private const uint MouseEventFMove = 0x0001;
    private const uint MouseEventFVirtualDesk = 0x4000;
    private const uint MouseEventFAbsolute = 0x8000;
    private const int SmXVirtualScreen = 76;
    private const int SmYVirtualScreen = 77;
    private const int SmCxVirtualScreen = 78;
    private const int SmCyVirtualScreen = 79;
    private const int HtClient = 1;
    private const int HtCaption = 2;
    private const uint BlankCursorResourceId = 201;
    private static readonly IntPtr IdcArrow = (IntPtr)32512;
    private static readonly nuint SubclassId = 0x4F435043; // "OCPC"
    private static readonly nuint SyntheticMoveTag = 0x4F435043;
    private static readonly Guid InputCursorStaticsInteropId = new("ac6f5065-90c4-46ce-beb7-05e138e54117");

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int CreateFromHCursorDelegate(IntPtr instance, IntPtr hCursor, out IntPtr result);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate IntPtr SubclassProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, nuint subclassId, nuint refData);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);

    private readonly IntPtr _windowHwnd;
    private readonly DispatcherQueue _dispatcher;
    private readonly SubclassProc _subclassProc;
    private readonly HashSet<IntPtr> _subclassed = [];
    private readonly uint _uiThreadId;
    private IntPtr _blankHCursor;
    private InputSystemCursor? _normalCursor;
    private InputCursor? _hiddenCursor;
    private ContentIsland? _boundIsland;
    private InputPointerSource? _pointerSource;
    private bool _hidden;
    private bool _nativeActive;
    private int _showCursorDecrements;
    private int _setCursorHits;
    private int _enforceCount;
    private int _sendInputCalls;
    private uint _lastSendInputSent;
    private int _lastSendInputErr;
    private bool _sendInputNudgeUsed;
    private int _lastNudgeDeltaX;
    private int _syntheticMovesIgnored;
    private IntPtr _lastDefCursor;
    private IntPtr _lastHiddenOsCursor;
    private long _suppressSyntheticMoveUntil;
    private Point _syntheticOrigin;
    private long _transitionEpoch;
    private bool _disposed;

    public InputCursor? NormalCursor => _normalCursor;
    public InputCursor? HiddenCursor => _hiddenCursor;
    public bool IsHidden => _hidden;
    public bool IsNativeActive => _nativeActive;
    public bool CreatedFromHCursor { get; private set; }
    public InputPointerSource? PointerSource => _pointerSource;

    public bool ShouldIgnoreSyntheticMove(int screenX, int screenY)
    {
        if (Environment.TickCount64 >= _suppressSyntheticMoveUntil) return false;
        if (Math.Abs(screenX - _syntheticOrigin.X) <= 4 && Math.Abs(screenY - _syntheticOrigin.Y) <= 4)
        {
            _syntheticMovesIgnored++;
            return true;
        }
        return false;
    }

    public PlayerPointerController(IntPtr windowHwnd, DispatcherQueue dispatcher)
    {
        _windowHwnd = windowHwnd;
        _dispatcher = dispatcher;
        _uiThreadId = GetCurrentThreadId();
        _subclassProc = OnSubclassMessage;
        _normalCursor = InputSystemCursor.Create(InputSystemCursorShape.Arrow);
        _blankHCursor = CreateBlankArgbHCursor();
        if (_blankHCursor == IntPtr.Zero) _blankHCursor = CreateBlankMonoHCursor();
        _hiddenCursor = CreateInputCursorFromHCursor(_blankHCursor);
        if (_hiddenCursor is not null)
        {
            CreatedFromHCursor = true;
        }
        else
        {
            _hiddenCursor = CreateResourceCursorFallback();
        }
        AttachSubclasses();
    }

    public void BindIsland(XamlRoot? xamlRoot)
    {
        if (_disposed) return;
        var island = xamlRoot?.ContentIsland;
        if (island is null || ReferenceEquals(island, _boundIsland)) return;
        _boundIsland = island;
        try { _pointerSource = InputPointerSource.GetForIsland(island); }
        catch { _pointerSource = null; }
    }

    /// Re-asserts the transparent cursor on InputPointerSource if WinUI resets it
    /// (for example when HUD collapses after fade-out or background tasks finish).
    public void EnforceHiddenIfNeeded(XamlRoot? xamlRoot)
    {
        if (_disposed || !_hidden) return;
        BindIsland(xamlRoot);
        if (_pointerSource is { } source && _hiddenCursor is { } hidden && !ReferenceEquals(source.Cursor, hidden))
        {
            _enforceCount++;
            try { source.Cursor = hidden; } catch { }
        }
    }

    public void SetHidden(bool hide, bool applyNative, XamlRoot? xamlRoot)
    {
        if (_disposed) return;
        BindIsland(xamlRoot);
        if (hide == _hidden && (!hide || applyNative == _nativeActive))
        {
            if (hide) EnforceHiddenIfNeeded(xamlRoot);
            return;
        }

        var epoch = ++_transitionEpoch;
        if (hide)
        {
            AttachSubclasses();
            _hidden = true;
            _setCursorHits = 0;
            _enforceCount = 0;
            _sendInputCalls = 0;
            _lastSendInputSent = 0;
            _lastSendInputErr = 0;
            _sendInputNudgeUsed = false;
            _lastNudgeDeltaX = 0;
            _syntheticMovesIgnored = 0;
            _lastDefCursor = IntPtr.Zero;
            if (_pointerSource is { } source && _hiddenCursor is not null)
            {
                try { source.Cursor = _hiddenCursor; } catch { }
            }
            if (applyNative)
            {
                _nativeActive = true;
                ApplyShowCursor(hide: true);
                SetCursor(IntPtr.Zero);
                TriggerInputHostRefresh(epoch, hiding: true);
                SchedulePostHideRefreshAndDiagnostics(epoch, xamlRoot);
            }
            else if (_nativeActive)
            {
                _nativeActive = false;
                ApplyShowCursor(hide: false);
            }
            LogState("hide@0ms", applyNative, IntPtr.Zero);
        }
        else
        {
            var preCi = new CursorInfo { cbSize = Marshal.SizeOf<CursorInfo>() };
            var preCur = GetCursorInfo(ref preCi) ? preCi.hCursor : IntPtr.Zero;
            var wasNative = _nativeActive;
            _hidden = false;
            _nativeActive = false;
            _suppressSyntheticMoveUntil = 0;
            if (_pointerSource is { } source && _normalCursor is not null)
            {
                try { source.Cursor = _normalCursor; } catch { }
            }
            ApplyShowCursor(hide: false);
            if (wasNative || applyNative)
            {
                SetCursor(LoadCursor(IntPtr.Zero, IdcArrow));
                TriggerInputHostRefresh(epoch, hiding: false);
            }
            LogState("show@0ms", applyNative, preCur);
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _transitionEpoch++;
        _hidden = false;
        var wasNative = _nativeActive;
        _nativeActive = false;
        if (_pointerSource is { } source && _normalCursor is not null)
        {
            try { source.Cursor = _normalCursor; } catch { }
        }
        _pointerSource = null;
        _boundIsland = null;
        ApplyShowCursor(hide: false);
        if (wasNative) SetCursor(LoadCursor(IntPtr.Zero, IdcArrow));
        DetachAllSubclasses();
        _hiddenCursor?.Dispose();
        _hiddenCursor = null;
        _normalCursor?.Dispose();
        _normalCursor = null;
        if (_blankHCursor != IntPtr.Zero)
        {
            DestroyCursor(_blankHCursor);
            _blankHCursor = IntPtr.Zero;
        }
    }

    private void TriggerInputHostRefresh(long epoch, bool hiding)
    {
        if (!GetCursorPos(out var origin)) return;
        // First try an absolute zero-delta hardware mouse packet at the current pixel
        // so Windows 11 InputHost/MIT re-evaluates InputPointerSource.Cursor without jitter.
        SendAbsoluteMouseMove(origin.X, origin.Y);
        // If InputHost still hasn't swapped the OS cursor after 60ms, follow up with an
        // absolute 1px (and if needed 2px) virtual-desktop SendInput round-trip. Using
        // MOUSEEVENTF_ABSOLUTE|MOUSEEVENTF_VIRTUALDESK bypasses Enhance Pointer Precision
        // ballistics that otherwise truncate relative dx=±1 to 0px.
        _ = Task.Delay(60).ContinueWith(_ => _dispatcher.TryEnqueue(() =>
        {
            if (_disposed || epoch != _transitionEpoch || _hidden != hiding) return;
            if (!NeedsCursorFallback(hiding)) return;
            SendMicroNudge(epoch, hiding, step: 1);
            _ = Task.Delay(90).ContinueWith(_ => _dispatcher.TryEnqueue(() =>
            {
                if (_disposed || epoch != _transitionEpoch || _hidden != hiding) return;
                if (!NeedsCursorFallback(hiding)) return;
                SendMicroNudge(epoch, hiding, step: 2);
            }), TaskScheduler.Default);
        }), TaskScheduler.Default);
    }

    private bool NeedsCursorFallback(bool hiding)
    {
        var ci = new CursorInfo { cbSize = Marshal.SizeOf<CursorInfo>() };
        if (!GetCursorInfo(ref ci)) return false;
        var arrow = LoadCursor(IntPtr.Zero, IdcArrow);
        if (hiding)
        {
            if (ci.hCursor != arrow && ci.hCursor != IntPtr.Zero)
            {
                _lastHiddenOsCursor = ci.hCursor;
                return false;
            }
            return ci.hCursor == arrow;
        }
        return _lastHiddenOsCursor != IntPtr.Zero && ci.hCursor == _lastHiddenOsCursor;
    }

    private void SendMicroNudge(long epoch, bool hiding, int step)
    {
        if (!GetCursorPos(out var origin)) return;
        _sendInputNudgeUsed = true;
        var vLeft = GetSystemMetrics(SmXVirtualScreen);
        var targetX = origin.X - step >= vLeft ? origin.X - step : origin.X + step;
        if (hiding)
        {
            _syntheticOrigin = origin;
            _suppressSyntheticMoveUntil = Environment.TickCount64 + 250;
        }
        SendAbsoluteMouseMove(targetX, origin.Y);
        _ = Task.Delay(35).ContinueWith(_ => _dispatcher.TryEnqueue(() =>
        {
            if (_disposed || epoch != _transitionEpoch || _hidden != hiding) return;
            if (GetCursorPos(out var current))
            {
                _lastNudgeDeltaX = current.X - origin.X;
                if (Math.Abs(current.X - origin.X) <= 4 && Math.Abs(current.Y - origin.Y) <= 4)
                    SendAbsoluteMouseMove(origin.X, origin.Y);
            }
        }), TaskScheduler.Default);
    }

    private void SendAbsoluteMouseMove(int screenX, int screenY)
    {
        var vLeft = GetSystemMetrics(SmXVirtualScreen);
        var vTop = GetSystemMetrics(SmYVirtualScreen);
        var vWidth = Math.Max(1, GetSystemMetrics(SmCxVirtualScreen));
        var vHeight = Math.Max(1, GetSystemMetrics(SmCyVirtualScreen));
        var absX = Math.Clamp((int)Math.Floor(((screenX - vLeft) + 0.5) * 65536.0 / vWidth), 0, 65535);
        var absY = Math.Clamp((int)Math.Floor(((screenY - vTop) + 0.5) * 65536.0 / vHeight), 0, 65535);
        var input = new Input
        {
            type = InputMouse,
            mi = new MouseInput
            {
                dx = absX,
                dy = absY,
                dwFlags = MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk,
                dwExtraInfo = SyntheticMoveTag
            }
        };
        _sendInputCalls++;
        _lastSendInputSent = SendInput(1, [input], Marshal.SizeOf<Input>());
        _lastSendInputErr = _lastSendInputSent == 0 ? Marshal.GetLastWin32Error() : 0;
    }

    private void SchedulePostHideRefreshAndDiagnostics(long epoch, XamlRoot? xamlRoot)
    {
        // Re-assert right after the 200ms HUD fade-out collapses Hud.Visibility,
        // and log live OS cursor state at +400ms and +1500ms for verification.
        _ = Task.Delay(260).ContinueWith(_ => _dispatcher.TryEnqueue(() =>
        {
            if (_disposed || !_hidden || !_nativeActive || epoch != _transitionEpoch) return;
            AttachSubclasses();
            EnforceHiddenIfNeeded(xamlRoot);
            if (NeedsCursorFallback(hiding: true))
                TriggerInputHostRefresh(epoch, hiding: true);
        }), TaskScheduler.Default);

        foreach (var delayMs in new[] { 400, 1500 })
        {
            var ms = delayMs;
            _ = Task.Delay(ms).ContinueWith(_ => _dispatcher.TryEnqueue(() =>
            {
                if (_disposed || !_hidden || epoch != _transitionEpoch) return;
                EnforceHiddenIfNeeded(xamlRoot);
                LogState($"hide@{ms}ms", _nativeActive, IntPtr.Zero);
            }), TaskScheduler.Default);
        }
    }

    private void LogState(string action, bool applyNative, IntPtr preCur)
    {
        try
        {
            var ci = new CursorInfo { cbSize = Marshal.SizeOf<CursorInfo>() };
            var hasInfo = GetCursorInfo(ref ci);
            var arrow = LoadCursor(IntPtr.Zero, IdcArrow);
            var ipsCursor = _pointerSource?.Cursor?.GetType().Name ?? "null";
            var hitHwnd = hasInfo ? WindowFromPoint(ci.pt) : IntPtr.Zero;
            var hitClass = hitHwnd != IntPtr.Zero ? ClassName(hitHwnd) : "";
            var hitTid = hitHwnd != IntPtr.Zero ? GetWindowThreadProcessId(hitHwnd, out _) : 0u;
            var fgHwnd = GetForegroundWindow();
            var fgClass = fgHwnd != IntPtr.Zero ? ClassName(fgHwnd) : "";
            var curPixels = hasInfo && ci.hCursor != IntPtr.Zero ? DescribeCursorPixels(ci.hCursor) : "none";
            AppDiagnostics.Write("info",
                $"pointer {action}: native={applyNative} blank=0x{_blankHCursor.ToInt64():X} hCursorOk={CreatedFromHCursor} " +
                $"ips={(_pointerSource is not null)} ipsCursor={ipsCursor} enforce={_enforceCount} " +
                $"si={_sendInputCalls}(sent={_lastSendInputSent},err={_lastSendInputErr},sz={Marshal.SizeOf<Input>()},nudge={_sendInputNudgeUsed},dx={_lastNudgeDeltaX},ign={_syntheticMovesIgnored}) " +
                $"showDec={_showCursorDecrements} sub={_subclassed.Count} wmHits={_setCursorHits} defCur=0x{_lastDefCursor.ToInt64():X} preCur=0x{preCur.ToInt64():X} " +
                $"os={hasInfo}(flags={ci.flags},hCur=0x{ci.hCursor.ToInt64():X},isArrow={ci.hCursor == arrow},isBlank={ci.hCursor == _blankHCursor},{curPixels}) " +
                $"hit=0x{hitHwnd.ToInt64():X}({hitClass},tid={hitTid},sameTid={hitTid == _uiThreadId},sub={_subclassed.Contains(hitHwnd)}) " +
                $"fg=0x{fgHwnd.ToInt64():X}({fgClass})");
        }
        catch { }
    }

    private static string DescribeCursorPixels(IntPtr hCursor)
    {
        if (!GetIconInfo(hCursor, out var ii)) return "noIconInfo";
        try
        {
            var sb = new StringBuilder();
            if (ii.hbmMask != IntPtr.Zero && GetObject(ii.hbmMask, Marshal.SizeOf<Bitmap>(), out var bm) > 0)
            {
                var bytes = new byte[bm.bmWidthBytes * bm.bmHeight];
                GetBitmapBits(ii.hbmMask, bytes.Length, bytes);
                var nonFF = 0;
                foreach (var b in bytes) if (b != 0xFF) nonFF++;
                sb.Append($"m={bm.bmWidth}x{bm.bmHeight}(nonFF={nonFF})");
            }
            if (ii.hbmColor != IntPtr.Zero && GetObject(ii.hbmColor, Marshal.SizeOf<Bitmap>(), out var cm) > 0)
            {
                var bytes = new byte[cm.bmWidthBytes * cm.bmHeight];
                GetBitmapBits(ii.hbmColor, bytes.Length, bytes);
                var non00 = 0;
                foreach (var b in bytes) if (b != 0) non00++;
                sb.Append($",c={cm.bmWidth}x{cm.bmHeight}x{cm.bmBitsPixel}(non00={non00})");
            }
            return sb.ToString();
        }
        finally
        {
            if (ii.hbmMask != IntPtr.Zero) DeleteObject(ii.hbmMask);
            if (ii.hbmColor != IntPtr.Zero) DeleteObject(ii.hbmColor);
        }
    }

    private static string ClassName(IntPtr hwnd)
    {
        var sb = new StringBuilder(128);
        GetClassName(hwnd, sb, sb.Capacity);
        return sb.ToString();
    }

    private void AttachSubclasses()
    {
        if (_windowHwnd == IntPtr.Zero) return;
        AttachSubclass(_windowHwnd);
        EnumChildWindows(_windowHwnd, (child, _) =>
        {
            AttachSubclass(child);
            return true;
        }, IntPtr.Zero);
    }

    private void AttachSubclass(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero || _subclassed.Contains(hwnd)) return;
        if (SetWindowSubclass(hwnd, _subclassProc, SubclassId, 0))
            _subclassed.Add(hwnd);
    }

    private void DetachSubclass(IntPtr hwnd)
    {
        if (!_subclassed.Remove(hwnd)) return;
        RemoveWindowSubclass(hwnd, _subclassProc, SubclassId);
    }

    private void DetachAllSubclasses()
    {
        if (_subclassed.Count == 0) return;
        foreach (var hwnd in _subclassed.ToArray())
            RemoveWindowSubclass(hwnd, _subclassProc, SubclassId);
        _subclassed.Clear();
    }

    private IntPtr OnSubclassMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, nuint subclassId, nuint refData)
    {
        if (msg == WmSetCursor && _hidden && _nativeActive)
        {
            var hitTest = (int)((long)lParam & 0xFFFF);
            if (hitTest is HtClient or HtCaption)
            {
                _setCursorHits++;
                DefSubclassProc(hwnd, msg, wParam, lParam);
                _lastDefCursor = GetCursor();
                SetCursor(IntPtr.Zero);
                return (IntPtr)1;
            }
        }
        else if (msg == WmNcDestroy)
        {
            DetachSubclass(hwnd);
        }
        return DefSubclassProc(hwnd, msg, wParam, lParam);
    }

    private void ApplyShowCursor(bool hide)
    {
        if (hide)
        {
            if (_showCursorDecrements > 0) return;
            for (var guard = 0; guard < 16; guard++)
            {
                var count = ShowCursor(false);
                _showCursorDecrements++;
                if (count < 0) break;
            }
        }
        else
        {
            while (_showCursorDecrements > 0)
            {
                ShowCursor(true);
                _showCursorDecrements--;
            }
        }
    }

    private static IntPtr CreateBlankArgbHCursor()
    {
        const int size = 32;
        var header = new BitmapInfoHeader
        {
            biSize = Marshal.SizeOf<BitmapInfoHeader>(),
            biWidth = size,
            biHeight = -size,
            biPlanes = 1,
            biBitCount = 32,
            biCompression = 0
        };
        var colorBitmap = CreateDIBSection(IntPtr.Zero, in header, 0, out var bits, IntPtr.Zero, 0);
        if (colorBitmap == IntPtr.Zero) return IntPtr.Zero;
        IntPtr maskBitmap = IntPtr.Zero;
        try
        {
            if (bits != IntPtr.Zero)
            {
                var zeros = new byte[size * size * 4];
                Marshal.Copy(zeros, 0, bits, zeros.Length);
            }
            var andMask = new byte[size * size / 8];
            Array.Fill(andMask, (byte)0xFF);
            maskBitmap = CreateBitmap(size, size, 1, 1, andMask);
            if (maskBitmap == IntPtr.Zero) return IntPtr.Zero;
            var info = new IconInfo
            {
                fIcon = false,
                xHotspot = 0,
                yHotspot = 0,
                hbmMask = maskBitmap,
                hbmColor = colorBitmap
            };
            return CreateIconIndirect(in info);
        }
        finally
        {
            if (maskBitmap != IntPtr.Zero) DeleteObject(maskBitmap);
            DeleteObject(colorBitmap);
        }
    }

    private static IntPtr CreateBlankMonoHCursor()
    {
        var andMask = new byte[128];
        Array.Fill(andMask, (byte)0xFF);
        var xorMask = new byte[128];
        return CreateCursor(IntPtr.Zero, 0, 0, 32, 32, andMask, xorMask);
    }

    private static InputCursor? CreateInputCursorFromHCursor(IntPtr hCursor)
    {
        if (hCursor == IntPtr.Zero) return null;
        try
        {
            using var factory = ActivationFactory.Get("Microsoft.UI.Input.InputCursor");
            var iid = InputCursorStaticsInteropId;
            if (Marshal.QueryInterface(factory.ThisPtr, in iid, out var interopPtr) != 0 || interopPtr == IntPtr.Zero)
                return null;
            try
            {
                var vtable = Marshal.ReadIntPtr(interopPtr);
                var create = Marshal.GetDelegateForFunctionPointer<CreateFromHCursorDelegate>(Marshal.ReadIntPtr(vtable, 6 * IntPtr.Size));
                if (create(interopPtr, hCursor, out var cursorAbi) != 0 || cursorAbi == IntPtr.Zero)
                    return null;
                try { return MarshalInspectable<InputCursor>.FromAbi(cursorAbi); }
                finally { Marshal.Release(cursorAbi); }
            }
            finally { Marshal.Release(interopPtr); }
        }
        catch
        {
            return null;
        }
    }

    private static InputCursor? CreateResourceCursorFallback()
    {
        foreach (var module in new[]
        {
            "OcPlayer.CoreAdapter.dll",
            System.IO.Path.Combine(AppContext.BaseDirectory, "OcPlayer.CoreAdapter.dll")
        })
        {
            try { return InputDesktopResourceCursor.CreateFromModule(module, BlankCursorResourceId); }
            catch { }
        }
        return null;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Point { public int X, Y; }

    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public nuint dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Input
    {
        public uint type;
        public MouseInput mi;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CursorInfo { public int cbSize, flags; public IntPtr hCursor; public Point pt; }

    [StructLayout(LayoutKind.Sequential)]
    private struct IconInfo
    {
        [MarshalAs(UnmanagedType.Bool)] public bool fIcon;
        public int xHotspot;
        public int yHotspot;
        public IntPtr hbmMask;
        public IntPtr hbmColor;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Bitmap
    {
        public int bmType, bmWidth, bmHeight, bmWidthBytes;
        public ushort bmPlanes, bmBitsPixel;
        public IntPtr bmBits;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfoHeader
    {
        public int biSize;
        public int biWidth;
        public int biHeight;
        public ushort biPlanes;
        public ushort biBitCount;
        public uint biCompression;
        public uint biSizeImage;
        public int biXPelsPerMeter;
        public int biYPelsPerMeter;
        public uint biClrUsed;
        public uint biClrImportant;
    }

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr CreateDIBSection(IntPtr hdc, in BitmapInfoHeader pbmi, uint usage, out IntPtr ppvBits, IntPtr hSection, uint offset);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr CreateBitmap(int width, int height, uint planes, uint bitCount, byte[] bits);

    [DllImport("gdi32.dll")]
    private static extern int GetObject(IntPtr handle, int size, out Bitmap bitmap);

    [DllImport("gdi32.dll")]
    private static extern int GetBitmapBits(IntPtr handle, int count, byte[] bits);

    [DllImport("gdi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeleteObject(IntPtr handle);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr CreateIconIndirect(in IconInfo iconInfo);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetIconInfo(IntPtr icon, out IconInfo info);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr CreateCursor(IntPtr instance, int xHotSpot, int yHotSpot, int width, int height, byte[] andPlane, byte[] xorPlane);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyCursor(IntPtr cursor);

    [DllImport("user32.dll")]
    private static extern IntPtr GetCursor();

    [DllImport("user32.dll")]
    private static extern IntPtr SetCursor(IntPtr cursor);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr LoadCursor(IntPtr instance, IntPtr cursorName);

    [DllImport("user32.dll")]
    private static extern int ShowCursor([MarshalAs(UnmanagedType.Bool)] bool show);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorPos(out Point point);

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int index);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, Input[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorInfo(ref CursorInfo info);

    [DllImport("user32.dll")]
    private static extern IntPtr WindowFromPoint(Point point);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hwnd, StringBuilder buffer, int maxCount);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool EnumChildWindows(IntPtr parent, EnumWindowsProc callback, IntPtr lParam);

    [DllImport("comctl32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowSubclass(IntPtr hwnd, SubclassProc proc, nuint subclassId, nuint refData);

    [DllImport("comctl32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RemoveWindowSubclass(IntPtr hwnd, SubclassProc proc, nuint subclassId);

    [DllImport("comctl32.dll")]
    private static extern IntPtr DefSubclassProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
}
