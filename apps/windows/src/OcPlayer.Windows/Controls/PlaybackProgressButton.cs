using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using OcPlayer.Windows.Preview;
using Windows.UI;

namespace OcPlayer.Windows.Controls;

// Keep the default Button template and native input states; only its background
// is split into a progress tint and the ordinary button fill.
internal sealed class PlaybackProgressButton : Button
{
    private readonly record struct Palette(Color Normal, Color Over, Color Pressed, Color Accent);
    private static readonly object PaletteGate = new();
    private static readonly Dictionary<ElementTheme, Palette> PaletteCache = [];
    private static readonly List<(WeakReference<PlaybackProgressButton> Button, DispatcherQueue Dispatcher)> LiveButtons = [];
    private static readonly global::Windows.UI.ViewManagement.UISettings? UiSettings = CreateUiSettings();
    private static readonly global::Windows.UI.ViewManagement.AccessibilitySettings? Accessibility = CreateAccessibilitySettings();
    private static bool _colorChangedSubscribed;
    private static long _paletteVersion;
    private double _progress;

    private static global::Windows.UI.ViewManagement.UISettings? CreateUiSettings()
    {
        try
        {
            var settings = new global::Windows.UI.ViewManagement.UISettings();
            settings.ColorValuesChanged += (_, _) => InvalidatePaletteCache();
            _colorChangedSubscribed = true;
            return settings;
        }
        catch (System.Runtime.InteropServices.COMException) { return null; }
    }

    private static global::Windows.UI.ViewManagement.AccessibilitySettings? CreateAccessibilitySettings()
    {
        try { return new global::Windows.UI.ViewManagement.AccessibilitySettings(); }
        catch (System.Runtime.InteropServices.COMException) { return null; }
    }

    private static bool CanCachePalette()
    {
        if (!_colorChangedSubscribed || Accessibility is not { } accessibility) return false;
        try { return !accessibility.HighContrast; }
        catch (System.Runtime.InteropServices.COMException) { return false; }
    }

    private static void InvalidatePaletteCache()
    {
        List<(PlaybackProgressButton Button, DispatcherQueue Dispatcher)> live = [];
        lock (PaletteGate)
        {
            _paletteVersion++;
            PaletteCache.Clear();
            for (var i = LiveButtons.Count - 1; i >= 0; i--)
            {
                if (LiveButtons[i].Button.TryGetTarget(out var button)) live.Add((button, LiveButtons[i].Dispatcher));
                else LiveButtons.RemoveAt(i);
            }
        }
        foreach (var (button, dispatcher) in live)
        {
            dispatcher.TryEnqueue(DispatcherQueuePriority.Low, () =>
            {
                try { if (button.IsLoaded) button.UpdateBackgrounds(); }
                catch (System.Runtime.InteropServices.COMException) { }
            });
        }
    }

    public PlaybackProgressButton(Action play)
    {
        Width = 228;
        Height = 36;
        Content = "播放";
        Click += (_, _) => play();
        Loaded += (_, _) => { RegisterLive(this); UpdateBackgrounds(); };
        Unloaded += (_, _) => UnregisterLive(this);
        ActualThemeChanged += (_, _) =>
        {
            if (!IsLoaded) return;
            lock (PaletteGate)
            {
                _paletteVersion++;
                PaletteCache.Remove(ActualTheme);
            }
            UpdateBackgrounds();
        };
    }

    private static void RegisterLive(PlaybackProgressButton button)
    {
        if (button.DispatcherQueue is not { } dispatcher) return;
        lock (PaletteGate)
        {
            for (var i = LiveButtons.Count - 1; i >= 0; i--)
            {
                if (!LiveButtons[i].Button.TryGetTarget(out var existing)) LiveButtons.RemoveAt(i);
                else if (ReferenceEquals(existing, button))
                {
                    LiveButtons[i] = (LiveButtons[i].Button, dispatcher);
                    return;
                }
            }
            LiveButtons.Add((new WeakReference<PlaybackProgressButton>(button), dispatcher));
        }
    }

    private static void UnregisterLive(PlaybackProgressButton button)
    {
        lock (PaletteGate)
        {
            for (var i = LiveButtons.Count - 1; i >= 0; i--)
            {
                if (!LiveButtons[i].Button.TryGetTarget(out var existing) || ReferenceEquals(existing, button))
                    LiveButtons.RemoveAt(i);
            }
        }
    }

    public void SetProgress(DemoMedia media, int selectedNumber, bool demoMode = false)
    {
        var percentage = media.PlaybackProgress(selectedNumber, demoMode);
        _progress = double.IsFinite(percentage) && percentage > 0 && percentage < 100 ? percentage / 100 : 0;
        Content = media.PlaybackButtonLabel(selectedNumber, demoMode);
        AutomationProperties.SetName(this, (string)Content);
        AutomationProperties.SetHelpText(this, _progress > 0 ? $"已播放 {percentage:0.#}%" : "播放当前选中的媒体");
        if (IsLoaded) UpdateBackgrounds();
    }

    public void SetUncollectedMode(bool canSearchMoviePilot)
    {
        _progress = 0;
        if (canSearchMoviePilot)
        {
            Content = "MoviePilot 搜索下载";
            IsEnabled = true;
            AutomationProperties.SetName(this, "通过 MoviePilot 搜索资源下载");
            AutomationProperties.SetHelpText(this, "前往 MoviePilot 搜索本片资源下载");
        }
        else
        {
            Content = "未入库";
            IsEnabled = false;
            AutomationProperties.SetName(this, "未入库");
            AutomationProperties.SetHelpText(this, "尚未入库，开启 MoviePilot 后可搜索资源下载");
        }
        if (IsLoaded) UpdateBackgrounds();
    }

    public void SetUnavailableMode(string label = "文件不可用")
    {
        _progress = 0;
        Content = label;
        IsEnabled = false;
        AutomationProperties.SetName(this, label);
        AutomationProperties.SetHelpText(this, "当前没有可用的播放文件");
        if (IsLoaded) UpdateBackgrounds();
    }

    private static Palette ResolvePalette(ElementTheme theme)
    {
        _ = UiSettings;
        var canCache = CanCachePalette();
        long version = 0;
        if (canCache)
        {
            lock (PaletteGate)
            {
                if (PaletteCache.TryGetValue(theme, out var cached)) return cached;
                version = _paletteVersion;
            }
        }
        // Resolve ThemeResource through a theme-specific element once per theme so the
        // native fills follow the page theme without reparsing XAML on every episode click.
        var colors = (StackPanel)XamlReader.Load("""
            <StackPanel xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
                <Border Background="{ThemeResource ControlFillColorDefaultBrush}" />
                <Border Background="{ThemeResource ControlFillColorSecondaryBrush}" />
                <Border Background="{ThemeResource ControlFillColorTertiaryBrush}" />
                <Border Background="{ThemeResource AccentFillColorDefaultBrush}" />
            </StackPanel>
            """);
        colors.RequestedTheme = theme;
        Color ColorAt(int index) => ((SolidColorBrush)((Border)colors.Children[index]).Background).Color;
        var resolved = new Palette(ColorAt(0), ColorAt(1), ColorAt(2), ColorAt(3));
        if (canCache)
        {
            lock (PaletteGate)
            {
                if (_paletteVersion == version) PaletteCache[theme] = resolved;
            }
        }
        return resolved;
    }

    private void UpdateBackgrounds()
    {
        var palette = ResolvePalette(ActualTheme);
        var accent = palette.Accent;
        Brush Fill(Color normal)
        {
            if (_progress == 0) return new SolidColorBrush(normal);
            // A translucent accent keeps the default text legible on both
            // sides while leaving the artwork visible through the button.
            var tint = Color.FromArgb(102, accent.R, accent.G, accent.B);
            return new LinearGradientBrush
            {
                StartPoint = new(0, .5), EndPoint = new(1, .5),
                GradientStops =
                {
                    new GradientStop { Color = tint, Offset = 0 },
                    new GradientStop { Color = tint, Offset = _progress },
                    new GradientStop { Color = normal, Offset = _progress },
                    new GradientStop { Color = normal, Offset = 1 }
                }
            };
        }
        Background = Fill(palette.Normal);
        Resources["ButtonBackgroundPointerOver"] = Fill(palette.Over);
        Resources["ButtonBackgroundPressed"] = Fill(palette.Pressed);
    }
}
