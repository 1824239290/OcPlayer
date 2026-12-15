using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;

namespace OcPlayer.Windows.Services;

internal enum PageTransitionKind { None, Section, Route, DetailFlip }

// Keep the staged transitions, with shorter waits for desktop navigation.
internal static class PageMotion
{
    public static readonly TimeSpan Standard = TimeSpan.FromSeconds(.2);
    public static readonly TimeSpan RouteFade = TimeSpan.FromSeconds(.35);
    public static readonly TimeSpan Wipe = TimeSpan.FromSeconds(.36);
    public const double WipeFeatherWidth = MaskWipeGeometry.DefaultFeatherWidth;
    public static readonly TimeSpan RestoreDelay = TimeSpan.FromSeconds(.04);
    public static readonly TimeSpan DetailRevealDelay = TimeSpan.FromSeconds(.48);
    public static readonly TimeSpan DetailReveal = TimeSpan.FromSeconds(.32);
    public static readonly TimeSpan DetailMask = TimeSpan.FromSeconds(.55);
    public static TimeSpan DetailMaskDelay(bool expanded) => TimeSpan.Zero;
}

// Owns both foregrounds until the outgoing animation completes. The fixed
// window backdrop stays outside this host, so transparent pages never flash.
// Section switches and route transitions share the zero-displacement, randomized
// 4-edge soft-feathered complementary mask wipe matching macOS MacWipeNavigationStack.
internal sealed class PageTransitionController : IDisposable
{
    private static readonly global::Windows.UI.Color OpaqueMask = global::Windows.UI.Color.FromArgb(255, 255, 255, 255);
    private static readonly global::Windows.UI.Color TransparentMask = global::Windows.UI.Color.FromArgb(0, 255, 255, 255);

    private readonly Grid _host;
    private readonly Controls.AmbientBackdropView? _backdrop;
    private readonly Grid _stage = new();
    private readonly MaskWipeDirectionPicker _directionPicker = new();
    private Grid? _activeSlot;
    private Storyboard? _storyboard;
    private WipeSession? _wipe;
    private MaskWipeDirection? _preparedWipeDirection;
    private MaskWipeDirection? _lastWipeDirection;
    private bool _backdropWipeActive;
    private UIElement? _pendingContent;
    private bool _animations = true;
    private bool _disposed;

    public UIElement? Content { get; private set; }
    public event Action<UIElement>? ContentChanged;
    public bool IsTransitioning => _storyboard is not null || _wipe is not null;
    internal MaskWipeDirection? LastWipeDirection => _lastWipeDirection;
    internal int StageChildCount => _stage.Children.Count;

    public PageTransitionController(Grid host, Controls.AmbientBackdropView? backdrop = null)
    {
        _host = host;
        _backdrop = backdrop;
        _host.Children.Clear();
        _host.Children.Add(_stage);
        _host.SizeChanged += OnHostSizeChanged;
    }

    public void PrepareBackdropWipe()
    {
        if (_disposed || _backdrop is null || !_animations) return;
        if (_host.ActualWidth <= 0 || _host.ActualHeight <= 0 || !_host.IsLoaded || Content is null) return;
        Complete();
        var direction = _directionPicker.Next();
        _preparedWipeDirection = direction;
        _backdropWipeActive = true;
        _backdrop.BeginWipe(direction);
    }

    public void Show(UIElement content, PageTransitionKind kind, MaskWipeDirection? fixedDirection = null)
    {
        if (_disposed || ReferenceEquals(content, Content))
        {
            CancelPreparedBackdropWipe();
            return;
        }
        // A fast server response rebuilds the same route while its foreground
        // is still entering. Finish that transition before applying the refresh.
        if (kind == PageTransitionKind.None && IsTransitioning)
        {
            _pendingContent = content;
            return;
        }
        var preparedDirection = _preparedWipeDirection;
        var hasPreparedBackdrop = _backdropWipeActive && preparedDirection is not null;
        _preparedWipeDirection = null;
        if (!hasPreparedBackdrop) Complete();
        var outgoing = Content;
        var outgoingSlot = _activeSlot;
        Content = content;
        if (!_animations || kind == PageTransitionKind.None || outgoing is null || outgoingSlot is null || ReferenceEquals(content, outgoing))
        {
            EndBackdropWipe();
            ClearStage();
            content.Opacity = 1;
            content.IsHitTestVisible = true;
            _activeSlot = CreateSlot(content);
            _stage.Children.Add(_activeSlot);
            ContentChanged?.Invoke(content);
            return;
        }

        if (kind == PageTransitionKind.DetailFlip
            && TryStartMaskWipe(outgoing, outgoingSlot, content, fixedDirection ?? MaskWipeDirection.LeftToRight, PageMotion.DetailMask))
            return;

        if (kind is PageTransitionKind.Route or PageTransitionKind.Section
            && TryStartMaskWipe(outgoing, outgoingSlot, content, fixedDirection ?? preparedDirection, PageMotion.Wipe))
            return;

        EndBackdropWipe();

        content.Opacity = 0;
        content.IsHitTestVisible = false;
        outgoing.IsHitTestVisible = false;
        _activeSlot = CreateSlot(content);
        _stage.Children.Add(_activeSlot);
        ContentChanged?.Invoke(content);
        var storyboard = new Storyboard();
        var fade = kind == PageTransitionKind.Section ? PageMotion.Standard : PageMotion.RouteFade;
        var delay = kind switch
        {
            PageTransitionKind.Section => TimeSpan.Zero,
            PageTransitionKind.DetailFlip => PageMotion.DetailRevealDelay,
            _ => PageMotion.RouteFade + PageMotion.RestoreDelay
        };
        var reveal = kind switch
        {
            PageTransitionKind.Section => PageMotion.Standard,
            PageTransitionKind.DetailFlip => PageMotion.DetailReveal,
            _ => PageMotion.RouteFade
        };
        AddFade(storyboard, outgoing, 1, 0, fade, TimeSpan.Zero);
        AddFade(storyboard, content, 0, 1, reveal, delay);
        _storyboard = storyboard;
        storyboard.Completed += (_, _) => { if (ReferenceEquals(_storyboard, storyboard)) Complete(); };
        storyboard.Begin();
    }

    private bool TryStartMaskWipe(UIElement outgoing, Grid outgoingSlot, UIElement incoming, MaskWipeDirection? explicitDirection, TimeSpan duration)
    {
        var width = _host.ActualWidth;
        var height = _host.ActualHeight;
        if (width <= 0 || height <= 0 || !_host.IsLoaded)
            return false;

        var direction = explicitDirection ?? _directionPicker.Next();
        _lastWipeDirection = direction;
        outgoing.Opacity = 1;
        outgoing.IsHitTestVisible = false;
        incoming.Opacity = 1;
        incoming.IsHitTestVisible = false;

        // Each page lives inside its own wrapper slot so ElementCompositionPreview.GetElementVisual
        // is never invoked on the page element itself (preserving pure XAML Storyboard Opacity
        // animations such as DetailFlip on cached pages).
        var incomingSlot = CreateSlot(incoming);
        _activeSlot = incomingSlot;
        _stage.Children.Add(incomingSlot);
        ContentChanged?.Invoke(incoming);

        var compositor = ElementCompositionPreview.GetElementVisual(_host).Compositor;
        var stageVisual = ElementCompositionPreview.GetElementVisual(_stage);
        var session = new WipeSession(
            compositor,
            outgoingSlot,
            incomingSlot,
            direction,
            duration,
            (float)_host.ActualWidth,
            (float)_host.ActualHeight);

        _wipe = session;
        // Hide the live stage while VisualSurfaces sample its slot children;
        // CompositionVisualSurface renders SourceVisual ignoring parent opacity.
        stageVisual.Opacity = 0f;
        ElementCompositionPreview.SetElementChildVisual(_host, session.Container);

        // Defer animation start by one render frame so the newly mounted incoming
        // page commits its first frame at progress = 0 before the wipe sweeps in.
        session.ScheduleStart(
            _host.DispatcherQueue,
            () =>
            {
                if (!ReferenceEquals(_wipe, session) || _disposed) return;
                var currentWidth = (float)_host.ActualWidth;
                var currentHeight = (float)_host.ActualHeight;
                if (currentWidth <= 0 || currentHeight <= 0)
                {
                    Complete();
                    return;
                }
                if (_backdropWipeActive)
                    _backdrop?.StartWipeAnimation(currentWidth, currentHeight);
                session.StartAnimation(currentWidth, currentHeight, () =>
                {
                    if (ReferenceEquals(_wipe, session)) Complete();
                });
            },
            () =>
            {
                if (ReferenceEquals(_wipe, session)) Complete();
            });
        return true;
    }

    private static Grid CreateSlot(UIElement page) => new() { Children = { page } };

    private void ClearStage()
    {
        foreach (var slot in _stage.Children.OfType<Grid>().ToArray())
            slot.Children.Clear();
        _stage.Children.Clear();
        _activeSlot = null;
    }

    private void OnHostSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (_wipe is not null) Complete();
    }

    private static void AddFade(Storyboard storyboard, UIElement target, double from, double to, TimeSpan duration, TimeSpan delay)
    {
        var animation = new DoubleAnimation
        {
            From = from, To = to, Duration = new Duration(duration), BeginTime = delay,
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseInOut }
        };
        Storyboard.SetTarget(animation, target);
        Storyboard.SetTargetProperty(animation, "Opacity");
        storyboard.Children.Add(animation);
    }

    public void SetAnimationsEnabled(bool enabled)
    {
        _animations = enabled;
        if (!enabled) Complete();
    }

    private void CancelPreparedBackdropWipe()
    {
        _preparedWipeDirection = null;
        EndBackdropWipe();
    }

    private void EndBackdropWipe()
    {
        if (!_backdropWipeActive) return;
        _backdropWipeActive = false;
        _backdrop?.EndWipe();
    }

    private void Complete()
    {
        _preparedWipeDirection = null;
        var storyboard = _storyboard;
        _storyboard = null;
        storyboard?.Stop();

        var wipe = _wipe;
        _wipe = null;
        if (wipe is not null)
        {
            ElementCompositionPreview.SetElementChildVisual(_host, null);
            ElementCompositionPreview.GetElementVisual(_stage).Opacity = 1f;
            wipe.Dispose();
        }
        EndBackdropWipe();

        if (_pendingContent is { } pending)
        {
            _pendingContent = null;
            Content = pending;
            var pendingSlot = CreateSlot(pending);
            _activeSlot = pendingSlot;
            _stage.Children.Add(pendingSlot);
            ContentChanged?.Invoke(pending);
        }
        foreach (var slot in _stage.Children.OfType<Grid>().ToArray())
        {
            var page = slot.Children.FirstOrDefault();
            if (page is not null)
            {
                page.Opacity = 1;
                page.IsHitTestVisible = true;
            }
            if (!ReferenceEquals(slot, _activeSlot))
            {
                slot.Children.Clear();
                _stage.Children.Remove(slot);
            }
        }
        if (Content is not null)
        {
            Content.Opacity = 1;
            Content.IsHitTestVisible = true;
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _host.SizeChanged -= OnHostSizeChanged;
        Complete();
    }

    private sealed class WipeSession : IDisposable
    {
        private readonly Compositor _compositor;
        private readonly MaskWipeDirection _direction;
        private readonly TimeSpan _duration;
        private readonly CompositionVisualSurface _outgoingSurface;
        private readonly CompositionVisualSurface _incomingSurface;
        private readonly CompositionSurfaceBrush _outgoingBrush;
        private readonly CompositionSurfaceBrush _incomingBrush;
        private readonly CompositionLinearGradientBrush _outgoingGradient;
        private readonly CompositionLinearGradientBrush _incomingGradient;
        private readonly CompositionMaskBrush _outgoingMask;
        private readonly CompositionMaskBrush _incomingMask;
        private readonly SpriteVisual _outgoingSprite;
        private readonly SpriteVisual _incomingSprite;
        private readonly CompositionClip _containerClip;
        private readonly CompositionEasingFunction _easing;
        private CompositionScopedBatch? _batch;
        private EventHandler<object>? _renderingHandler;
        private Microsoft.UI.Dispatching.DispatcherQueueTimer? _safetyTimer;
        private bool _disposed;

        public ContainerVisual Container { get; }

        public WipeSession(
            Compositor compositor,
            UIElement outgoing,
            UIElement incoming,
            MaskWipeDirection direction,
            TimeSpan duration,
            float width,
            float height)
        {
            _compositor = compositor;
            _direction = direction;
            _duration = duration;
            var size = new Vector2(Math.Max(width, 1), Math.Max(height, 1));
            var startBand = MaskWipeGeometry.BandEndpoints(direction, size.X, size.Y, PageMotion.WipeFeatherWidth, 0);

            _outgoingSurface = compositor.CreateVisualSurface();
            _outgoingSurface.SourceVisual = ElementCompositionPreview.GetElementVisual(outgoing);
            _outgoingSurface.SourceOffset = Vector2.Zero;
            _outgoingSurface.SourceSize = size;

            _incomingSurface = compositor.CreateVisualSurface();
            _incomingSurface.SourceVisual = ElementCompositionPreview.GetElementVisual(incoming);
            _incomingSurface.SourceOffset = Vector2.Zero;
            _incomingSurface.SourceSize = size;

            _outgoingBrush = compositor.CreateSurfaceBrush(_outgoingSurface);
            _outgoingBrush.Stretch = CompositionStretch.Fill;
            _outgoingBrush.HorizontalAlignmentRatio = 0f;
            _outgoingBrush.VerticalAlignmentRatio = 0f;

            _incomingBrush = compositor.CreateSurfaceBrush(_incomingSurface);
            _incomingBrush.Stretch = CompositionStretch.Fill;
            _incomingBrush.HorizontalAlignmentRatio = 0f;
            _incomingBrush.VerticalAlignmentRatio = 0f;

            _outgoingGradient = CreateGradient(compositor, startBand, MaskWipePhaseRole.Outgoing);
            _incomingGradient = CreateGradient(compositor, startBand, MaskWipePhaseRole.Incoming);

            _outgoingMask = compositor.CreateMaskBrush();
            _outgoingMask.Source = _outgoingBrush;
            _outgoingMask.Mask = _outgoingGradient;

            _incomingMask = compositor.CreateMaskBrush();
            _incomingMask.Source = _incomingBrush;
            _incomingMask.Mask = _incomingGradient;

            _outgoingSprite = compositor.CreateSpriteVisual();
            _outgoingSprite.Size = size;
            _outgoingSprite.Brush = _outgoingMask;

            _incomingSprite = compositor.CreateSpriteVisual();
            _incomingSprite.Size = size;
            _incomingSprite.Brush = _incomingMask;

            _containerClip = compositor.CreateInsetClip();
            Container = compositor.CreateContainerVisual();
            Container.Size = size;
            Container.Clip = _containerClip;
            Container.Children.InsertAtTop(_outgoingSprite);
            Container.Children.InsertAtTop(_incomingSprite);

            _easing = compositor.CreateCubicBezierEasingFunction(new Vector2(.42f, 0), new Vector2(.58f, 1));
        }

        public void ScheduleStart(
            Microsoft.UI.Dispatching.DispatcherQueue? dispatcherQueue,
            Action onReady,
            Action onTimeout)
        {
            if (_disposed) return;
            if (dispatcherQueue is not null)
            {
                var timer = dispatcherQueue.CreateTimer();
                timer.Interval = _duration + TimeSpan.FromMilliseconds(250);
                timer.IsRepeating = false;
                timer.Tick += (_, _) =>
                {
                    if (!_disposed) onTimeout();
                };
                _safetyTimer = timer;
                timer.Start();
            }
            _renderingHandler = (_, _) =>
            {
                if (_renderingHandler is { } handler)
                {
                    CompositionTarget.Rendering -= handler;
                    _renderingHandler = null;
                }
                if (!_disposed) onReady();
            };
            CompositionTarget.Rendering += _renderingHandler;
        }

        public void StartAnimation(float width, float height, Action onCompleted)
        {
            if (_disposed) return;
            var size = new Vector2(Math.Max(width, 1), Math.Max(height, 1));
            _outgoingSurface.SourceSize = size;
            _incomingSurface.SourceSize = size;
            _outgoingSprite.Size = size;
            _incomingSprite.Size = size;
            Container.Size = size;

            var startBand = MaskWipeGeometry.BandEndpoints(_direction, size.X, size.Y, PageMotion.WipeFeatherWidth, 0);
            var endBand = MaskWipeGeometry.BandEndpoints(_direction, size.X, size.Y, PageMotion.WipeFeatherWidth, 1);

            _outgoingGradient.StartPoint = startBand.StartPoint;
            _outgoingGradient.EndPoint = startBand.EndPoint;
            _incomingGradient.StartPoint = startBand.StartPoint;
            _incomingGradient.EndPoint = startBand.EndPoint;

            var batch = _compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
            _batch = batch;
            AnimatePoint(_outgoingGradient, "StartPoint", startBand.StartPoint, endBand.StartPoint);
            AnimatePoint(_outgoingGradient, "EndPoint", startBand.EndPoint, endBand.EndPoint);
            AnimatePoint(_incomingGradient, "StartPoint", startBand.StartPoint, endBand.StartPoint);
            AnimatePoint(_incomingGradient, "EndPoint", startBand.EndPoint, endBand.EndPoint);
            batch.End();
            batch.Completed += (_, _) =>
            {
                if (!_disposed) onCompleted();
            };
        }

        private void AnimatePoint(CompositionLinearGradientBrush target, string property, Vector2 from, Vector2 to)
        {
            using var animation = _compositor.CreateVector2KeyFrameAnimation();
            animation.Duration = _duration;
            animation.InsertKeyFrame(0f, from);
            animation.InsertKeyFrame(1f, to, _easing);
            target.StartAnimation(property, animation);
        }

        private static CompositionLinearGradientBrush CreateGradient(
            Compositor compositor,
            MaskWipeBand band,
            MaskWipePhaseRole role)
        {
            var brush = compositor.CreateLinearGradientBrush();
            brush.MappingMode = CompositionMappingMode.Absolute;
            brush.ExtendMode = CompositionGradientExtendMode.Clamp;
            brush.StartPoint = band.StartPoint;
            brush.EndPoint = band.EndPoint;
            if (role == MaskWipePhaseRole.Incoming)
            {
                brush.ColorStops.Add(compositor.CreateColorGradientStop(0f, OpaqueMask));
                brush.ColorStops.Add(compositor.CreateColorGradientStop(1f, TransparentMask));
            }
            else
            {
                brush.ColorStops.Add(compositor.CreateColorGradientStop(0f, TransparentMask));
                brush.ColorStops.Add(compositor.CreateColorGradientStop(1f, OpaqueMask));
            }
            return brush;
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            if (_safetyTimer is { } timer)
            {
                timer.Stop();
                _safetyTimer = null;
            }
            if (_renderingHandler is { } handler)
            {
                CompositionTarget.Rendering -= handler;
                _renderingHandler = null;
            }
            _outgoingGradient.StopAnimation("StartPoint");
            _outgoingGradient.StopAnimation("EndPoint");
            _incomingGradient.StopAnimation("StartPoint");
            _incomingGradient.StopAnimation("EndPoint");
            _batch?.Dispose();
            _batch = null;
            _outgoingSprite.Brush = null;
            _incomingSprite.Brush = null;
            _outgoingMask.Source = null;
            _outgoingMask.Mask = null;
            _incomingMask.Source = null;
            _incomingMask.Mask = null;
            _outgoingSurface.SourceVisual = null;
            _incomingSurface.SourceVisual = null;
            Container.Clip = null;
            Container.Children.RemoveAll();
            _outgoingSprite.Dispose();
            _incomingSprite.Dispose();
            _outgoingMask.Dispose();
            _incomingMask.Dispose();
            _outgoingGradient.Dispose();
            _incomingGradient.Dispose();
            _outgoingBrush.Dispose();
            _incomingBrush.Dispose();
            _outgoingSurface.Dispose();
            _incomingSurface.Dispose();
            _containerClip.Dispose();
            _easing.Dispose();
            Container.Dispose();
        }
    }
}
