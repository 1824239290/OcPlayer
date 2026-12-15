#if DEBUG
using System.Numerics;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using Microsoft.Graphics.Canvas;
using Microsoft.UI;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using OcPlayer.Windows.Services;

namespace OcPlayer.Windows.Preview;

// Runs in a real WinUI dispatcher/compositor, so it catches animations that
// compile successfully but never interpolate or leave the content hidden.
internal sealed class PageTransitionVerification : Window
{
    public PageTransitionVerification(string output)
    {
        Title = "OcPlayer · Transition verification";
        var root = new Grid { Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(255, 24, 24, 28)) };
        var host = new Grid();
        root.Children.Add(host);
        Content = root;
        host.Loaded += async (_, _) =>
        {
            var assertions = new List<string>();
            var samples = new List<object>();
            using var transitions = new PageTransitionController(host);
            void Check(bool passed, string label)
            {
                if (!passed) throw new InvalidOperationException(label);
                assertions.Add(label);
            }
            Grid Page(string title, global::Windows.UI.Color? fill = null) => new()
            {
                Background = fill is { } color ? new SolidColorBrush(color) : null,
                Children =
                {
                    new TextBlock
                    {
                        Text = title,
                        FontSize = 32,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center
                    }
                }
            };
            void Sample(string stage, UIElement oldPage, UIElement newPage) => samples.Add(new { stage, outgoing = oldPage.Opacity, incoming = newPage.Opacity });

            static double SampleStopAlpha(MaskWipeStop[] stops, double u)
            {
                if (stops.Length == 0) return 0;
                if (u <= stops[0].Location) return stops[0].Opacity;
                if (u >= stops[^1].Location) return stops[^1].Opacity;
                for (var i = 0; i < stops.Length - 1; i++)
                {
                    var a = stops[i];
                    var b = stops[i + 1];
                    if (u >= a.Location && u <= b.Location)
                    {
                        var span = b.Location - a.Location;
                        if (span <= 0.00001) return b.Opacity;
                        var t = (u - a.Location) / span;
                        return a.Opacity + (b.Opacity - a.Opacity) * t;
                    }
                }
                return stops[^1].Opacity;
            }

            try
            {
                // Pure geometry verification (1:1 parity with macOS MacWipeNavigationTests).
                {
                    const double span = 1200;
                    const double feather = PageMotion.WipeFeatherWidth;
                    var startOut = MaskWipeGeometry.Stops(0, MaskWipePhaseRole.Outgoing, span, feather);
                    var startIn = MaskWipeGeometry.Stops(0, MaskWipePhaseRole.Incoming, span, feather);
                    Check(Math.Abs(SampleStopAlpha(startOut, 0) - 1) < 0.001 && Math.Abs(SampleStopAlpha(startOut, 1) - 1) < 0.001
                        && Math.Abs(SampleStopAlpha(startIn, 0)) < 0.001 && Math.Abs(SampleStopAlpha(startIn, 1)) < 0.001,
                        "wipe start keeps outgoing fully visible and incoming hidden");

                    var endOut = MaskWipeGeometry.Stops(1, MaskWipePhaseRole.Outgoing, span, feather);
                    var endIn = MaskWipeGeometry.Stops(1, MaskWipePhaseRole.Incoming, span, feather);
                    Check(Math.Abs(SampleStopAlpha(endOut, 0)) < 0.001 && Math.Abs(SampleStopAlpha(endOut, 1)) < 0.001
                        && Math.Abs(SampleStopAlpha(endIn, 0) - 1) < 0.001 && Math.Abs(SampleStopAlpha(endIn, 1) - 1) < 0.001,
                        "wipe end sweeps outgoing completely away and reveals incoming");

                    double[] spans = [800, 1280];
                    double[] feathers = [0, 24, PageMotion.WipeFeatherWidth, 96];
                    double[] progresses = [0, 0.02, 0.25, 0.5, 0.75, 0.98, 1];
                    var complementary = true;
                    foreach (var s in spans)
                    foreach (var f in feathers)
                    foreach (var p in progresses)
                    {
                        var outgoing = MaskWipeGeometry.Stops(p, MaskWipePhaseRole.Outgoing, s, f);
                        var incoming = MaskWipeGeometry.Stops(p, MaskWipePhaseRole.Incoming, s, f);
                        if (outgoing.Length != incoming.Length) { complementary = false; break; }
                        for (var step = 0; step <= 20; step++)
                        {
                            var u = step / 20.0;
                            if (Math.Abs(SampleStopAlpha(outgoing, u) + SampleStopAlpha(incoming, u) - 1.0) > 0.001)
                            {
                                complementary = false;
                                break;
                            }
                        }
                    }
                    Check(complementary, "outgoing and incoming wipe masks are strictly complementary across spans, feathers, and sweep");

                    var mid = MaskWipeGeometry.Stops(0.5, MaskWipePhaseRole.Incoming, 1000, 44);
                    var rampWidth = (mid[2].Location - mid[1].Location) * 1000;
                    Check(mid.Length == 4 && Math.Abs(rampWidth - 44) < 0.01 && Math.Abs(SampleStopAlpha(mid, 0.5) - 0.5) < 0.01,
                        "soft feather midpoint produces a 44-DIP smooth ramp");

                    Check(MaskWipeGeometry.AllDirections.Length == 4
                        && MaskWipeGeometry.Span(MaskWipeDirection.RightToLeft, 1280, 800) == 1280
                        && MaskWipeGeometry.Span(MaskWipeDirection.LeftToRight, 1280, 800) == 1280
                        && MaskWipeGeometry.Span(MaskWipeDirection.BottomToTop, 1280, 800) == 800
                        && MaskWipeGeometry.Span(MaskWipeDirection.TopToBottom, 1280, 800) == 800,
                        "direction geometry covers all four edges");

                    var bandMatchesStops = true;
                    foreach (var dir in MaskWipeGeometry.AllDirections)
                    {
                        var s = MaskWipeGeometry.Span(dir, 1280, 800);
                        foreach (var p in progresses)
                        {
                            var band = MaskWipeGeometry.BandEndpoints(dir, 1280, 800, PageMotion.WipeFeatherWidth, p);
                            var inStops = MaskWipeGeometry.Stops(p, MaskWipePhaseRole.Incoming, s, PageMotion.WipeFeatherWidth);
                            var outStops = MaskWipeGeometry.Stops(p, MaskWipePhaseRole.Outgoing, s, PageMotion.WipeFeatherWidth);
                            for (var step = 0; step <= 20; step++)
                            {
                                var u = step / 20.0;
                                var pt = dir switch
                                {
                                    MaskWipeDirection.RightToLeft => new Vector2((float)((1 - u) * 1280), 400),
                                    MaskWipeDirection.LeftToRight => new Vector2((float)(u * 1280), 400),
                                    MaskWipeDirection.BottomToTop => new Vector2(640, (float)((1 - u) * 800)),
                                    _ => new Vector2(640, (float)(u * 800))
                                };
                                var inBand = MaskWipeGeometry.EvaluateBandAlpha(band, pt, MaskWipePhaseRole.Incoming);
                                var outBand = MaskWipeGeometry.EvaluateBandAlpha(band, pt, MaskWipePhaseRole.Outgoing);
                                if (Math.Abs(inBand - SampleStopAlpha(inStops, u)) > 0.002
                                    || Math.Abs(outBand - SampleStopAlpha(outStops, u)) > 0.002)
                                {
                                    bandMatchesStops = false;
                                }
                            }
                        }
                    }
                    Check(bandMatchesStops, "Composition gradient band endpoints match Stop geometry across all four edges");

                    MaskWipeDirection? previous = null;
                    var seen = new HashSet<MaskWipeDirection>();
                    var rng = new Random(20261215);
                    var noRepeats = true;
                    for (var i = 0; i < 40; i++)
                    {
                        var next = MaskWipeGeometry.RandomExcluding(previous, rng);
                        if (previous == next) noRepeats = false;
                        seen.Add(next);
                        previous = next;
                    }
                    Check(noRepeats && seen.Count >= 3, "random direction picker never repeats the immediately previous edge");
                }

                var heroWheel = new DetailWheelGesture(false);
                Check(heroWheel.Handle(-120, true, 1000) == DetailWheelAction.Flip, "one downward wheel tick opens the detail body");
                var bodyWheel = new DetailWheelGesture(true);
                Check(bodyWheel.Handle(120, true, 1000) == DetailWheelAction.Flip, "one upward wheel tick at the body top returns to the hero");
                Check(bodyWheel.Handle(-120, true, 1020) == DetailWheelAction.Scroll, "downward input keeps native body scrolling");
                Check(bodyWheel.Handle(120, false, 1040) == DetailWheelAction.Scroll, "upward input below the body top keeps native scrolling");
                var smoothWheel = new DetailWheelGesture(true);
                Check(smoothWheel.Handle(10, false, 1000) == DetailWheelAction.Scroll
                    && smoothWheel.Handle(20, true, 1016) == DetailWheelAction.Consume, "a continuous smooth gesture reaching the top does not flip");
                Check(smoothWheel.Handle(10, true, 1200) == DetailWheelAction.Consume
                    && smoothWheel.Handle(10, true, 1216) == DetailWheelAction.Flip, "a new phase-free smooth gesture at the top can return");

                var redFill = global::Windows.UI.Color.FromArgb(255, 224, 52, 52);
                var blueFill = global::Windows.UI.Color.FromArgb(255, 42, 128, 232);
                var first = Page("Home");
                var second = Page("Settings", redFill);
                transitions.Show(first, PageTransitionKind.None);
                transitions.Show(second, PageTransitionKind.Section);
                await Task.Delay(140);
                Sample("section-midpoint", first, second);
                var sectionDirection = transitions.LastWipeDirection;
                var sectionWipeVisual = ElementCompositionPreview.GetElementChildVisual(host) as ContainerVisual;
                var sectionWipeSprites = sectionWipeVisual?.Children.OfType<SpriteVisual>().ToArray() ?? [];
                Check(transitions.IsTransitioning && first.Opacity == 1 && second.Opacity == 1
                    && !first.IsHitTestVisible && !second.IsHitTestVisible
                    && sectionWipeSprites.Length == 2,
                    "section switch uses complementary composition mask wipe with full opacity and input disabled");
                await Task.Delay(380);
                Check(host.Children.Count == 1 && transitions.StageChildCount == 1
                    && ElementCompositionPreview.GetElementChildVisual(host) is null
                    && second.Opacity == 1 && second.IsHitTestVisible && !transitions.IsTransitioning,
                    "section wipe removes the old page and restores input");

                // Route mask wipe verification (Composition visual tree + live DWM pixel check).
                // Warm up the window capture session before starting the wipe so midpoint capture
                // lands near 50% progress instead of spending ~150ms initializing D3D11/WGC.
                var third = Page("Settings subpage", blueFill);
                (byte[] Pixels, uint Width, uint Height)? capturedMidpoint = null;
                if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 20348)
                    && global::Windows.Graphics.Capture.GraphicsCaptureItem.TryCreateFromWindowId(
                        new global::Windows.UI.WindowId(AppWindow.Id.Value)) is { } captureItem)
                {
                    using var device = new CanvasDevice();
                    using var pool = global::Windows.Graphics.Capture.Direct3D11CaptureFramePool.CreateFreeThreaded(device,
                        global::Windows.Graphics.DirectX.DirectXPixelFormat.B8G8R8A8UIntNormalized, 2, captureItem.Size);
                    TaskCompletionSource<(byte[] Pixels, uint Width, uint Height)>? pendingFrame = null;
                    pool.FrameArrived += (sender, _) =>
                    {
                        using var next = sender.TryGetNextFrame();
                        if (next is null) return;
                        var target = Interlocked.Exchange(ref pendingFrame, null);
                        if (target is null) return;
                        try
                        {
                            using var bitmap = CanvasBitmap.CreateFromDirect3D11Surface(device, next.Surface);
                            target.TrySetResult((bitmap.GetPixelBytes(), (uint)bitmap.SizeInPixels.Width, (uint)bitmap.SizeInPixels.Height));
                        }
                        catch (Exception error) { target.TrySetException(error); }
                    };
                    using var session = pool.CreateCaptureSession(captureItem);
                    session.IsCursorCaptureEnabled = false;
                    session.StartCapture();
                    await Task.Delay(80);

                    transitions.Show(third, PageTransitionKind.Route);
                    await Task.Delay(170);
                    var request = new TaskCompletionSource<(byte[] Pixels, uint Width, uint Height)>();
                    Volatile.Write(ref pendingFrame, request);
                    capturedMidpoint = await request.Task.WaitAsync(TimeSpan.FromSeconds(3));
                    if (Environment.GetCommandLineArgs().Contains("--demo-capture-transitions"))
                    {
                        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(output))!);
                        using var file = File.Create(Path.Combine(Path.GetDirectoryName(Path.GetFullPath(output))!, "route-wipe-midpoint.png"));
                        using var stream = file.AsRandomAccessStream();
                        var encoder = await global::Windows.Graphics.Imaging.BitmapEncoder.CreateAsync(
                            global::Windows.Graphics.Imaging.BitmapEncoder.PngEncoderId, stream);
                        encoder.SetPixelData(global::Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8,
                            global::Windows.Graphics.Imaging.BitmapAlphaMode.Premultiplied,
                            capturedMidpoint.Value.Width, capturedMidpoint.Value.Height, 96, 96, capturedMidpoint.Value.Pixels);
                        await encoder.FlushAsync();
                    }
                }
                else
                {
                    transitions.Show(third, PageTransitionKind.Route);
                    await Task.Delay(160);
                }

                Sample("route-wipe-midpoint", second, third);
                var wipeDirection1 = transitions.LastWipeDirection;
                Check(wipeDirection1 != sectionDirection,
                    "section wipe and subsequent route wipe share the direction picker without repeating edges");
                var wipeVisual = ElementCompositionPreview.GetElementChildVisual(host) as ContainerVisual;
                var wipeSprites = wipeVisual?.Children.OfType<SpriteVisual>().ToArray() ?? [];
                var wipeMasks = wipeSprites
                    .Select(x => x.Brush as CompositionMaskBrush)
                    .Where(x => x is not null)
                    .Select(x => x!.Mask as CompositionLinearGradientBrush)
                    .Where(x => x is not null)
                    .ToArray();
                Check(transitions.IsTransitioning && second.Opacity == 1 && third.Opacity == 1
                    && !second.IsHitTestVisible && !third.IsHitTestVisible,
                    "route wipe keeps both layers at full opacity with input disabled");
                Check(wipeSprites.Length == 2 && wipeMasks.Length == 2
                    && wipeMasks[0]!.MappingMode == CompositionMappingMode.Absolute
                    && wipeMasks[1]!.MappingMode == CompositionMappingMode.Absolute
                    && wipeMasks[0]!.ColorStops[0].Color.A == 0 && wipeMasks[0]!.ColorStops[1].Color.A == 255
                    && wipeMasks[1]!.ColorStops[0].Color.A == 255 && wipeMasks[1]!.ColorStops[1].Color.A == 0,
                    "route wipe mounts complementary absolute linear gradient composition masks for outgoing and incoming pages");

                if (capturedMidpoint is { } frame)
                {
                    int redCount = 0, blueCount = 0, blendedCount = 0;
                    var yStart = Math.Min((int)frame.Height - 1, Math.Max(60, (int)(frame.Height * 0.08)));
                    var yEnd = Math.Max(yStart, (int)frame.Height - 12);
                    var xStart = 12;
                    var xEnd = Math.Max(xStart, (int)frame.Width - 12);
                    for (var y = yStart; y < yEnd; y += 2)
                    for (var x = xStart; x < xEnd; x += 2)
                    {
                        var offset = (y * (int)frame.Width + x) * 4;
                        var b = frame.Pixels[offset];
                        var g = frame.Pixels[offset + 1];
                        var r = frame.Pixels[offset + 2];
                        if (r > 180 && b < 80) redCount++;
                        else if (b > 180 && r < 80) blueCount++;
                        else if (r is >= 70 and <= 200 && b is >= 70 and <= 200) blendedCount++;
                    }
                    samples.Add(new { stage = "route-wipe-pixels", direction = wipeDirection1?.ToString(), redCount, blueCount, blendedCount });
                    Check(redCount > 500 && blueCount > 500 && blendedCount > 50,
                        "route wipe renders both outgoing and incoming visual surfaces with a visible soft-feathered blend band");
                }

                await Task.Delay(350);
                Check(host.Children.Count == 1 && transitions.StageChildCount == 1
                    && ElementCompositionPreview.GetElementChildVisual(host) is null
                    && third.Opacity == 1 && third.IsHitTestVisible && !transitions.IsTransitioning,
                    "route wipe tears down composition overlay and restores interactive incoming page");

                var refreshed = Page("Server data arrived");
                transitions.Show(second, PageTransitionKind.Route);
                var wipeDirection2 = transitions.LastWipeDirection;
                Check(wipeDirection2 != wipeDirection1, "consecutive route wipes never repeat the same edge");
                await Task.Delay(100);
                transitions.Show(refreshed, PageTransitionKind.None);
                Check(transitions.IsTransitioning, "same-route server refresh preserves the active wipe transition");
                await Task.Delay(450);
                Check(ReferenceEquals(transitions.Content, refreshed) && host.Children.Count == 1
                    && transitions.StageChildCount == 1 && refreshed.Opacity == 1
                    && ElementCompositionPreview.GetElementChildVisual(host) is null,
                    "server refresh lands cleanly after the route wipe completes");
                third = refreshed;

                var fourth = Page("Detail body");
                transitions.Show(fourth, PageTransitionKind.DetailFlip, MaskWipeDirection.LeftToRight);
                await Task.Delay(220);
                Sample("detail-flip-midpoint", third, fourth);
                var detailWipeVisual = ElementCompositionPreview.GetElementChildVisual(host) as ContainerVisual;
                Check(transitions.IsTransitioning && transitions.LastWipeDirection == MaskWipeDirection.LeftToRight
                    && third.Opacity == 1 && fourth.Opacity == 1 && !third.IsHitTestVisible && !fourth.IsHitTestVisible
                    && detailWipeVisual?.Children.Count == 2,
                    "detail flip wipes hero to body left-to-right with input blocked");
                await Task.Delay(450);
                Check(host.Children.Count == 1 && transitions.StageChildCount == 1
                    && ElementCompositionPreview.GetElementChildVisual(host) is null
                    && fourth.Opacity == 1 && fourth.IsHitTestVisible && !transitions.IsTransitioning,
                    "detail restores input after directional wipe");

                transitions.Show(third, PageTransitionKind.DetailFlip, MaskWipeDirection.RightToLeft);
                await Task.Delay(220);
                Check(transitions.IsTransitioning && transitions.LastWipeDirection == MaskWipeDirection.RightToLeft
                    && !third.IsHitTestVisible && !fourth.IsHitTestVisible,
                    "detail return wipes body to hero right-to-left with input blocked");
                await Task.Delay(450);
                Check(host.Children.Count == 1 && transitions.StageChildCount == 1
                    && ElementCompositionPreview.GetElementChildVisual(host) is null
                    && third.Opacity == 1 && third.IsHitTestVisible && !transitions.IsTransitioning,
                    "detail return restores input after reverse wipe");

                transitions.Show(first, PageTransitionKind.Route);
                await Task.Delay(100);
                transitions.Show(second, PageTransitionKind.Section);
                await Task.Delay(480);
                Check(ReferenceEquals(transitions.Content, second) && host.Children.Count == 1
                    && transitions.StageChildCount == 1 && second.Opacity == 1
                    && ElementCompositionPreview.GetElementChildVisual(host) is null,
                    "a new navigation cancels an active route wipe cleanly");
                transitions.Show(third, PageTransitionKind.Route);
                await Task.Delay(100);
                transitions.SetAnimationsEnabled(false);
                Check(!transitions.IsTransitioning && host.Children.Count == 1 && transitions.StageChildCount == 1
                    && ElementCompositionPreview.GetElementChildVisual(host) is null
                    && third.Opacity == 1 && third.IsHitTestVisible,
                    "disabling system animations settles an active route wipe immediately");
                transitions.Show(first, PageTransitionKind.Route);
                Check(!transitions.IsTransitioning && host.Children.Count == 1 && transitions.StageChildCount == 1 && first.Opacity == 1,
                    "reduced motion navigates immediately");
                File.WriteAllText(output, JsonSerializer.Serialize(new { passed = true, assertions, samples }, new JsonSerializerOptions { WriteIndented = true }));
            }
            catch (Exception error)
            {
                File.WriteAllText(output, JsonSerializer.Serialize(new { passed = false, error = error.ToString(), assertions, samples }, new JsonSerializerOptions { WriteIndented = true }));
            }
            finally { Close(); }
        };
    }
}
#endif
