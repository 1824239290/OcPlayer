using System.Runtime.InteropServices;
using Microsoft.UI.Content;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using WinRT;

namespace OcPlayer.Windows.Services;

/// Coordinates WinUI 3 cursor hiding on the UI thread:
/// 1) Creates a 32x32 32bpp transparent ARGB HCURSOR (with 1bpp monochrome fallback)
///    and converts it via IInputCursorStaticsInterop::CreateFromHCursor into a native
///    WinUI InputCursor.
/// 2) Drives InputPointerSource.GetForIsland(XamlRoot.ContentIsland).Cursor directly
///    (and re-asserts it if WinUI resets it), in addition to UIElement.ProtectedCursor
///    on PlayerView, PlayerRoot, and VideoGestures.
/// 3) Prompts Windows 11 InputHost/MIT to commit the cursor change while stationary via
///    a single 1px absolute virtual-desktop SendInput round-trip (immune to Enhance
///    Pointer Precision ballistics and suppressed from waking the HUD).
internal sealed class PlayerPointerController : IDisposable
{
    private const uint InputMouse = 0;
    private const uint MouseEventFMove = 0x0001;
    private const uint MouseEventFVirtualDesk = 0x4000;
    private const uint MouseEventFAbsolute = 0x8000;
    private const int SmXVirtualScreen = 76;
    private const int SmYVirtualScreen = 77;
    private const int SmCxVirtualScreen = 78;
    private const int SmCyVirtualScreen = 79;
    private const uint BlankCursorResourceId = 201;
    private static readonly IntPtr IdcArrow = (IntPtr)32512;
    private static readonly nuint SyntheticMoveTag = 0x4F435043; // "OCPC"
    private static readonly Guid InputCursorStaticsInteropId = new("ac6f5065-90c4-46ce-beb7-05e138e54117");

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int CreateFromHCursorDelegate(IntPtr instance, IntPtr hCursor, out IntPtr result);

    private readonly DispatcherQueue _dispatcher;
    private IntPtr _blankHCursor;
    private InputSystemCursor? _normalCursor;
    private InputCursor? _hiddenCursor;
    private ContentIsland? _boundIsland;
    private InputPointerSource? _pointerSource;
    private bool _hidden;
    private bool _nativeActive;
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
        return Math.Abs(screenX - _syntheticOrigin.X) <= 4 && Math.Abs(screenY - _syntheticOrigin.Y) <= 4;
    }

    public PlayerPointerController(DispatcherQueue dispatcher)
    {
        _dispatcher = dispatcher;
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

        var epoch = ++_transitionEpoch;
        if (hide)
        {
            _hidden = true;
            if (_pointerSource is { } source && _hiddenCursor is not null)
            {
                try { source.Cursor = _hiddenCursor; } catch { }
            }
            if (applyNative)
            {
                _nativeActive = true;
                ScheduleInputHostRefresh(epoch, hiding: true);
                SchedulePostFadeGuard(epoch, xamlRoot);
            }
            else
            {
                _nativeActive = false;
            }
        }
        else
        {
            var wasNative = _nativeActive;
            _hidden = false;
            _nativeActive = false;
            _suppressSyntheticMoveUntil = 0;
            if (_pointerSource is { } source && _normalCursor is not null)
            {
                try { source.Cursor = _normalCursor; } catch { }
            }
            if (wasNative || applyNative)
            {
                ScheduleInputHostRefresh(epoch, hiding: false);
            }
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _transitionEpoch++;
        _hidden = false;
        _nativeActive = false;
        _suppressSyntheticMoveUntil = 0;
        if (_pointerSource is { } source && _normalCursor is not null)
        {
            try { source.Cursor = _normalCursor; } catch { }
        }
        _pointerSource = null;
        _boundIsland = null;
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

    private void ScheduleInputHostRefresh(long epoch, bool hiding)
    {
        // Enqueue at Low priority so XAML ProtectedCursor, InputPointerSource.Cursor,
        // Hud.IsHitTestVisible, and UpdateWindowChrome all commit in this frame first.
        _dispatcher.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            if (_disposed || epoch != _transitionEpoch || _hidden != hiding) return;
            if (!NeedsCursorRefresh(hiding)) return;
            SendMicroNudge(epoch, hiding);
        });
    }

    private bool NeedsCursorRefresh(bool hiding)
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

    private void SendMicroNudge(long epoch, bool hiding)
    {
        if (!GetCursorPos(out var origin)) return;
        var vLeft = GetSystemMetrics(SmXVirtualScreen);
        var targetX = origin.X - 1 >= vLeft ? origin.X - 1 : origin.X + 1;
        if (hiding)
        {
            _syntheticOrigin = origin;
            _suppressSyntheticMoveUntil = Environment.TickCount64 + 180;
        }
        SendAbsoluteMouseMove(targetX, origin.Y);
        _ = Task.Delay(16).ContinueWith(_ => _dispatcher.TryEnqueue(() =>
        {
            if (_disposed || epoch != _transitionEpoch || _hidden != hiding) return;
            if (GetCursorPos(out var current)
                && Math.Abs(current.X - origin.X) <= 4
                && Math.Abs(current.Y - origin.Y) <= 4)
            {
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
        _ = SendInput(1, [input], Marshal.SizeOf<Input>());
    }

    private void SchedulePostFadeGuard(long epoch, XamlRoot? xamlRoot)
    {
        // Safety net right after the 200ms HUD fade-out collapses Hud.Visibility: only
        // re-nudge if the OS cursor actually reverted to the arrow.
        _ = Task.Delay(260).ContinueWith(_ => _dispatcher.TryEnqueue(() =>
        {
            if (_disposed || !_hidden || !_nativeActive || epoch != _transitionEpoch) return;
            EnforceHiddenIfNeeded(xamlRoot);
            if (NeedsCursorRefresh(hiding: true))
                SendMicroNudge(epoch, hiding: true);
        }), TaskScheduler.Default);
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

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr LoadCursor(IntPtr instance, IntPtr cursorName);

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
}
