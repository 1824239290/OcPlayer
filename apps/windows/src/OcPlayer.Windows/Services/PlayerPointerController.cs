using System.Runtime.InteropServices;
using Microsoft.UI.Content;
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
///    and a zero-net-displacement 1px cursor refresh so Windows 11 InputSite applies
///    the hidden cursor immediately even while the mouse is stationary.
internal sealed class PlayerPointerController : IDisposable
{
    private const uint WmSetCursor = 0x0020;
    private const uint WmNcDestroy = 0x0082;
    private const int HtClient = 1;
    private const int HtCaption = 2;
    private const uint BlankCursorResourceId = 201;
    private static readonly IntPtr IdcArrow = (IntPtr)32512;
    private static readonly nuint SubclassId = 0x4F435043; // "OCPC"
    private static readonly Guid InputCursorStaticsInteropId = new("ac6f5065-90c4-46ce-beb7-05e138e54117");

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int CreateFromHCursorDelegate(IntPtr instance, IntPtr hCursor, out IntPtr result);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate IntPtr SubclassProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, nuint subclassId, nuint refData);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);

    private readonly IntPtr _windowHwnd;
    private readonly SubclassProc _subclassProc;
    private readonly HashSet<IntPtr> _subclassed = [];
    private IntPtr _blankHCursor;
    private InputSystemCursor? _normalCursor;
    private InputCursor? _hiddenCursor;
    private ContentIsland? _boundIsland;
    private InputPointerSource? _pointerSource;
    private bool _hidden;
    private bool _nativeActive;
    private int _showCursorDecrements;
    private int _setCursorHits;
    private bool _disposed;

    public InputCursor? NormalCursor => _normalCursor;
    public InputCursor? HiddenCursor => _hiddenCursor;
    public bool IsHidden => _hidden;
    public bool IsNativeActive => _nativeActive;
    public bool CreatedFromHCursor { get; private set; }
    public InputPointerSource? PointerSource => _pointerSource;

    public PlayerPointerController(IntPtr windowHwnd)
    {
        _windowHwnd = windowHwnd;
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

        if (hide)
        {
            AttachSubclasses();
            _hidden = true;
            _setCursorHits = 0;
            if (_pointerSource is { } source && _hiddenCursor is not null)
            {
                try { source.Cursor = _hiddenCursor; } catch { }
            }
            if (applyNative)
            {
                _nativeActive = true;
                ApplyShowCursor(hide: true);
                SetCursor(IntPtr.Zero);
                NudgeStationaryCursor();
            }
            else if (_nativeActive)
            {
                _nativeActive = false;
                ApplyShowCursor(hide: false);
            }
            LogState("hide", applyNative);
        }
        else
        {
            var wasNative = _nativeActive;
            _hidden = false;
            _nativeActive = false;
            if (_pointerSource is { } source && _normalCursor is not null)
            {
                try { source.Cursor = _normalCursor; } catch { }
            }
            ApplyShowCursor(hide: false);
            if (wasNative || applyNative)
            {
                SetCursor(LoadCursor(IntPtr.Zero, IdcArrow));
                NudgeStationaryCursor();
            }
            LogState("show", applyNative);
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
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

    private void LogState(string action, bool applyNative)
    {
        try
        {
            var ci = new CursorInfo { cbSize = Marshal.SizeOf<CursorInfo>() };
            var hasInfo = GetCursorInfo(ref ci);
            var ipsCursor = _pointerSource?.Cursor?.GetType().Name ?? "null";
            AppDiagnostics.Write("info",
                $"pointer {action}: native={applyNative} hCursorOk={CreatedFromHCursor} ips={(_pointerSource is not null)} ipsCursor={ipsCursor} " +
                $"showDecrements={_showCursorDecrements} subclasses={_subclassed.Count} wmSetCursorHits={_setCursorHits} " +
                $"osInfo={hasInfo}(flags={ci.flags},hCur=0x{ci.hCursor.ToInt64():X})");
        }
        catch { }
    }

    private static void NudgeStationaryCursor()
    {
        if (!GetCursorPos(out var pt)) return;
        // A 1px round-trip nudge forces Windows 11 MIT/InputSite to re-evaluate
        // cursor visibility immediately with 0 net displacement (below the 2px wake threshold).
        var nudgeX = pt.X > 0 ? pt.X - 1 : pt.X + 1;
        SetCursorPos(nudgeX, pt.Y);
        SetCursorPos(pt.X, pt.Y);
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
                // Let WinUI's bridge run first so its internal InputSite stays consistent,
                // then immediately enforce a hidden/transparent cursor.
                DefSubclassProc(hwnd, msg, wParam, lParam);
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

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr CreateDIBSection(IntPtr hdc, in BitmapInfoHeader pbmi, uint usage, out IntPtr ppvBits, IntPtr hSection, uint offset);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr CreateBitmap(int width, int height, uint planes, uint bitCount, byte[] bits);

    [DllImport("gdi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeleteObject(IntPtr handle);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr CreateIconIndirect(in IconInfo iconInfo);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr CreateCursor(IntPtr instance, int xHotSpot, int yHotSpot, int width, int height, byte[] andPlane, byte[] xorPlane);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyCursor(IntPtr cursor);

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
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetCursorPos(int x, int y);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorInfo(ref CursorInfo info);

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
