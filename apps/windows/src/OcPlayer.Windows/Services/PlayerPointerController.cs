using System.Runtime.InteropServices;
using Microsoft.UI.Input;
using WinRT;

namespace OcPlayer.Windows.Services;

/// Coordinates all three WinUI 3 / Win32 cursor hiding layers on the UI thread:
/// 1) A real transparent InputCursor created via IInputCursorStaticsInterop::CreateFromHCursor
///    (with InputDesktopResourceCursor fallback) for WinUI 3's ProtectedCursor pipeline.
/// 2) WM_SETCURSOR subclassing across the top-level HWND and WinUI child bridge HWNDs
///    (DesktopChildSiteBridge / InputSiteWindowClass / InputNonClientPointerSource) so
///    WinUI cannot stamp IDC_ARROW back over HTCLIENT/HTCAPTION while hidden.
/// 3) Strictly balanced Win32 ShowCursor(false)/(true) on the UI thread for instant,
///    movement-free hiding and restoration even when DWM/DirectComposition bypasses WM_SETCURSOR.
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
    private bool _hidden;
    private bool _nativeActive;
    private int _showCursorDecrements;
    private bool _disposed;

    public InputCursor? NormalCursor => _normalCursor;
    public InputCursor? HiddenCursor => _hiddenCursor;
    public bool IsHidden => _hidden;
    public bool IsNativeActive => _nativeActive;
    public bool CreatedFromHCursor { get; private set; }

    public PlayerPointerController(IntPtr windowHwnd)
    {
        _windowHwnd = windowHwnd;
        _subclassProc = OnSubclassMessage;
        _normalCursor = InputSystemCursor.Create(InputSystemCursorShape.Arrow);
        _blankHCursor = CreateBlankHCursor();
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

    public void SetHidden(bool hide, bool applyNative)
    {
        if (_disposed) return;
        if (hide == _hidden && (!hide || applyNative == _nativeActive)) return;

        if (hide)
        {
            AttachSubclasses();
            _hidden = true;
            if (applyNative)
            {
                _nativeActive = true;
                ApplyShowCursor(hide: true);
                SetCursor(IntPtr.Zero);
            }
            else if (_nativeActive)
            {
                _nativeActive = false;
                ApplyShowCursor(hide: false);
            }
        }
        else
        {
            var wasNative = _nativeActive;
            _hidden = false;
            _nativeActive = false;
            ApplyShowCursor(hide: false);
            if (wasNative || applyNative)
            {
                SetCursor(LoadCursor(IntPtr.Zero, IdcArrow));
            }
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _hidden = false;
        var wasNative = _nativeActive;
        _nativeActive = false;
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

    private static IntPtr CreateBlankHCursor()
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
