using System.Numerics;
using System.Runtime.CompilerServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.UI.ViewManagement;

namespace OcPlayer.Windows.Controls;

internal sealed class HoverScaleEffect
{
    private const float HoverScale = 1.055f;
    private static readonly ConditionalWeakTable<FrameworkElement, HoverScaleEffect> Effects = new();
    private static readonly object ActiveGate = new();
    private static readonly HashSet<HoverScaleEffect> ActiveEffects = [];
    private static readonly UISettings SharedUiSettings = CreateUiSettings();

    private readonly FrameworkElement _element;
    private readonly Func<bool>? _stayRaised;
    private readonly Vector3Transition _transition = new() { Duration = TimeSpan.FromMilliseconds(180) };
    private readonly Vector3Transition _translationTransition = new() { Duration = TimeSpan.FromMilliseconds(180) };
    private DispatcherQueue? _dispatcher;
    private Vector3 _originalTranslation;
    private int _originalZIndex;
    private bool _hovered;
    private bool _loaded;
    private bool _hasElevatedCanvasZIndex;

    private HoverScaleEffect(FrameworkElement element, Func<bool>? stayRaised)
    {
        _element = element;
        _stayRaised = stayRaised;
        element.PointerEntered += PointerEntered;
        element.PointerExited += PointerExited;
        element.PointerCanceled += PointerExited;
        element.PointerCaptureLost += PointerExited;
        element.SizeChanged += SizeChanged;
        element.Loaded += Loaded;
        element.Unloaded += Unloaded;
        if (element.IsLoaded) Loaded(element, null!);
    }

    private static UISettings CreateUiSettings()
    {
        var settings = new UISettings();
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041))
            settings.AnimationsEnabledChanged += OnAnimationsEnabledChanged;
        return settings;
    }

    private static void OnAnimationsEnabledChanged(UISettings sender, object args)
    {
        (HoverScaleEffect Effect, DispatcherQueue Dispatcher)[] snapshot;
        lock (ActiveGate)
        {
            snapshot = ActiveEffects
                .Where(x => x._dispatcher is not null)
                .Select(x => (x, x._dispatcher!))
                .ToArray();
        }
        foreach (var (effect, dispatcher) in snapshot)
            dispatcher.TryEnqueue(effect.ApplyIfLoaded);
    }

    public static void Attach(FrameworkElement element, Func<bool>? stayRaised = null)
    {
        if (!Effects.TryGetValue(element, out _)) Effects.Add(element, new HoverScaleEffect(element, stayRaised));
    }

    public static void Refresh(FrameworkElement element)
    {
        if (Effects.TryGetValue(element, out var effect)) effect.ApplyIfLoaded();
    }

    public static void Reset(FrameworkElement element)
    {
        if (Effects.TryGetValue(element, out var effect)) effect.ResetImmediate();
    }

    private void Loaded(object sender, RoutedEventArgs args)
    {
        if (_loaded) return;
        _loaded = true;
        _dispatcher = _element.DispatcherQueue;
        lock (ActiveGate) ActiveEffects.Add(this);
        _originalTranslation = _element.Translation;
        UpdateCenterPoint();
        Apply();
    }

    private void Unloaded(object sender, RoutedEventArgs args)
    {
        lock (ActiveGate) ActiveEffects.Remove(this);
        _dispatcher = null;
        if (!_loaded) return;
        _loaded = false;
        ResetVisualState();
    }

    private void ResetImmediate()
    {
        _hovered = false;
        if (!_loaded) return;
        ResetVisualState();
    }

    private void ResetVisualState()
    {
        _hovered = false;
        RestoreCanvasZIndex();
        _element.TranslationTransition = null;
        _element.Translation = _originalTranslation;
        _element.ScaleTransition = null;
        _element.Scale = Vector3.One;
    }

    private void PointerEntered(object sender, Microsoft.UI.Xaml.Input.PointerRoutedEventArgs args)
    {
        _hovered = true;
        ApplyIfLoaded();
    }

    private void PointerExited(object sender, Microsoft.UI.Xaml.Input.PointerRoutedEventArgs args)
    {
        _hovered = false;
        ApplyIfLoaded();
    }

    private void SizeChanged(object sender, SizeChangedEventArgs args) => UpdateCenterPoint();

    private void UpdateCenterPoint()
    {
        _element.CenterPoint = new Vector3((float)(_element.ActualWidth / 2), (float)(_element.ActualHeight / 2), 0);
    }

    private void ApplyIfLoaded()
    {
        if (_loaded) Apply();
    }

    private void Apply()
    {
        var animationsEnabled = SharedUiSettings.AnimationsEnabled;
        var raised = animationsEnabled && (_hovered || _stayRaised?.Invoke() == true);
        _element.ScaleTransition = animationsEnabled ? _transition : null;
        _element.Scale = raised ? new Vector3(HoverScale, HoverScale, 1) : Vector3.One;
        _element.TranslationTransition = animationsEnabled ? _translationTransition : null;
        _element.Translation = new Vector3(_originalTranslation.X, _originalTranslation.Y,
            _originalTranslation.Z + (raised ? 16 : 0));
        if (raised && _element.Parent is Canvas)
        {
            if (!_hasElevatedCanvasZIndex)
            {
                _originalZIndex = Canvas.GetZIndex(_element);
                _hasElevatedCanvasZIndex = true;
            }
            var elevatedZIndex = _originalZIndex < int.MaxValue ? _originalZIndex + 1 : _originalZIndex;
            Canvas.SetZIndex(_element, elevatedZIndex);
        }
        else RestoreCanvasZIndex();
    }

    private void RestoreCanvasZIndex()
    {
        if (!_hasElevatedCanvasZIndex) return;
        if (_element.Parent is Canvas) Canvas.SetZIndex(_element, _originalZIndex);
        _hasElevatedCanvasZIndex = false;
    }
}
