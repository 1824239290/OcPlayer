using System.Numerics;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Effects;
using Microsoft.UI;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;

namespace OcPlayer.Windows.Controls;

// Soften content behind the floating title bar, like the iOS soft scroll edge.
// Sample only this narrow strip; keep the original page visible and interactive.
// The gradient blends a lightly tinted blur into the scene rather than erasing
// the cards, or redirecting the whole page into an offscreen surface.
internal sealed class ScrollEdgeFade : IDisposable
{
    internal const double FadeHeight = 48;
    private const double ActivationDistance = 24;
    private readonly Grid _host;
    private readonly PageLayout _layout;
    private readonly long _headerToken;
    private FrameworkElement? _page;
    private ScrollViewer? _scroll;
    private bool _enabled;
    private CompositionBackdropBrush? _backdrop;
    private CompositionColorBrush? _tint;
    private CompositionEffectFactory? _factory;
    private CompositionEffectBrush? _effect;
    private CompositionLinearGradientBrush? _gradient;
    private CompositionColorGradientStop? _headerStop;
    private CompositionMaskBrush? _mask;
    private SpriteVisual? _sprite;

    public ScrollEdgeFade(Grid host, PageLayout layout)
    {
        _host = host; _layout = layout;
        _headerToken = layout.RegisterPropertyChangedCallback(PageLayout.HeaderHeightProperty, (_, _) => UpdateGeometry());
        host.Loaded += OnLoaded;
        host.Unloaded += OnUnloaded;
        host.SizeChanged += OnSizeChanged;
        host.ActualThemeChanged += OnThemeChanged;
    }

    public void SetPage(UIElement page, bool enabled)
    {
        if (_page is not null) _page.Loaded -= OnPageLoaded;
        DetachScroll();
        _page = page as FrameworkElement;
        _enabled = enabled;
        if (_page is not null)
        {
            _page.Loaded += OnPageLoaded;
            if (_page.IsLoaded) AttachScroll();
        }
        UpdateFade();
    }

    private void OnLoaded(object sender, RoutedEventArgs args)
    {
        if (_sprite is null)
        {
            var compositor = ElementCompositionPreview.GetElementVisual(_host).Compositor;
            _backdrop = compositor.CreateBackdropBrush();
            _tint = compositor.CreateColorBrush();
            _factory = compositor.CreateEffectFactory(new CompositeEffect
            {
                Mode = CanvasComposite.SourceOver,
                Sources =
                {
                    new GaussianBlurEffect
                    {
                        BlurAmount = 12,
                        BorderMode = EffectBorderMode.Hard,
                        Source = new CompositionEffectSourceParameter("Backdrop")
                    },
                    new CompositionEffectSourceParameter("Tint")
                }
            });
            _effect = _factory.CreateBrush();
            _effect.SetSourceParameter("Backdrop", _backdrop);
            _effect.SetSourceParameter("Tint", _tint);
            _gradient = compositor.CreateLinearGradientBrush();
            _gradient.MappingMode = CompositionMappingMode.Absolute;
            _gradient.ColorStops.Add(compositor.CreateColorGradientStop(0,
                global::Windows.UI.Color.FromArgb(238, 255, 255, 255)));
            _headerStop = compositor.CreateColorGradientStop(.5f,
                global::Windows.UI.Color.FromArgb(164, 255, 255, 255));
            _gradient.ColorStops.Add(_headerStop);
            _gradient.ColorStops.Add(compositor.CreateColorGradientStop(1, Colors.Transparent));
            _mask = compositor.CreateMaskBrush();
            _mask.Source = _effect;
            _mask.Mask = _gradient;
            _sprite = compositor.CreateSpriteVisual();
            _sprite.Brush = _mask;
            _sprite.IsVisible = false;
            ElementCompositionPreview.SetElementChildVisual(_host, _sprite);
            UpdateTheme();
            UpdateGeometry();
        }
        AttachScroll();
    }

    private void OnPageLoaded(object sender, RoutedEventArgs args) => AttachScroll();
    private void OnUnloaded(object sender, RoutedEventArgs args) { DetachScroll(); ReleaseVisuals(); }
    private void OnSizeChanged(object sender, SizeChangedEventArgs args) => UpdateGeometry();
    private void OnThemeChanged(FrameworkElement sender, object args) => UpdateTheme();
    private void OnScrollSizeChanged(object sender, SizeChangedEventArgs args) => UpdateFade();
    private void OnViewChanged(object? sender, ScrollViewerViewChangedEventArgs args) => UpdateFade();

    private void AttachScroll()
    {
        DetachScroll();
        if (_enabled && _page is not null)
        {
            _scroll = FindVerticalScroll(_page);
            if (_scroll is not null)
            {
                _scroll.ViewChanged += OnViewChanged;
                _scroll.SizeChanged += OnScrollSizeChanged;
            }
        }
        UpdateFade();
    }

    private static ScrollViewer? FindVerticalScroll(DependencyObject root)
    {
        if (root is ScrollViewer scroll && scroll.VerticalScrollMode != ScrollMode.Disabled
            && scroll.VerticalScrollBarVisibility != ScrollBarVisibility.Disabled) return scroll;
        // A horizontal rail is a separate scrolling surface, not the page viewport.
        if (root is ScrollView { ContentOrientation: ScrollingContentOrientation.Horizontal }) return null;
        for (var index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
            if (FindVerticalScroll(VisualTreeHelper.GetChild(root, index)) is { } found) return found;
        return null;
    }

    private void DetachScroll()
    {
        if (_scroll is not null)
        {
            _scroll.ViewChanged -= OnViewChanged;
            _scroll.SizeChanged -= OnScrollSizeChanged;
        }
        _scroll = null;
    }

    private void UpdateGeometry()
    {
        if (_sprite is null || _gradient is null || _headerStop is null) return;
        var height = (float)Math.Min(_host.ActualHeight, _layout.HeaderHeight + FadeHeight);
        _sprite.Size = new Vector2((float)_host.ActualWidth, Math.Max(0, height));
        _gradient.StartPoint = Vector2.Zero;
        _gradient.EndPoint = new Vector2(0, Math.Max(1, height));
        _headerStop.Offset = (float)Math.Clamp(_layout.HeaderHeight / Math.Max(1, height), 0, .95);
        UpdateFade();
    }

    private void UpdateTheme()
    {
        if (_tint is null) return;
        _tint.Color = _host.ActualTheme == ElementTheme.Dark
            ? global::Windows.UI.Color.FromArgb(80, 0, 0, 0)
            : global::Windows.UI.Color.FromArgb(96, 255, 255, 255);
    }

    private void UpdateFade()
    {
        if (_sprite is null) return;
        // Preserve the complete first row at rest, including grids with a small
        // top inset. The fade reaches full strength after 24 DIP of scrolling.
        var strength = _enabled && _scroll is { ScrollableHeight: > 0 }
            ? Math.Clamp(_scroll.VerticalOffset / ActivationDistance, 0, 1) : 0;
        _sprite.Opacity = (float)strength;
        _sprite.IsVisible = strength > 0 && _host.ActualWidth > 0 && _host.ActualHeight > 0;
    }

    private void ReleaseVisuals()
    {
        ElementCompositionPreview.SetElementChildVisual(_host, null);
        _sprite?.Dispose(); _mask?.Dispose(); _effect?.Dispose(); _factory?.Dispose();
        _gradient?.Dispose(); _tint?.Dispose(); _backdrop?.Dispose();
        _sprite = null; _mask = null; _effect = null; _factory = null;
        _gradient = null; _headerStop = null; _tint = null; _backdrop = null;
    }

    public void Dispose()
    {
        if (_page is not null) _page.Loaded -= OnPageLoaded;
        _host.Loaded -= OnLoaded;
        _host.Unloaded -= OnUnloaded;
        _host.SizeChanged -= OnSizeChanged;
        _host.ActualThemeChanged -= OnThemeChanged;
        _layout.UnregisterPropertyChangedCallback(PageLayout.HeaderHeightProperty, _headerToken);
        DetachScroll();
        ReleaseVisuals();
    }
}
