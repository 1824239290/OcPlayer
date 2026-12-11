#if DEBUG
using System.Text.Json;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.Graphics.Canvas;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using OcPlayer.Windows.Controls;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;

namespace OcPlayer.Windows;

public sealed partial class MainWindow
{
    private void AttachScrollEdgeVerification()
    {
        var output = Environment.GetCommandLineArgs().FirstOrDefault(x => x.StartsWith("--demo-verify-scroll-edge="))?.Split('=', 2)[1];
        if (output is null) return;
        WindowRoot.Loaded += async (_, _) =>
        {
            var assertions = new List<string>();
            void Check(bool condition, string label)
            {
                if (!condition) throw new InvalidOperationException(label);
                assertions.Add(label);
            }
            static IEnumerable<DependencyObject> Walk(DependencyObject root)
            {
                yield return root;
                for (var index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
                    foreach (var child in Walk(VisualTreeHelper.GetChild(root, index))) yield return child;
            }
            ScrollViewer Scroll() => Walk(_transitions.Content!).OfType<ScrollViewer>().First();
            SpriteVisual Sprite() => (SpriteVisual)ElementCompositionPreview.GetElementChildVisual(ScrollEdgeHost);
            CompositionLinearGradientBrush Gradient() => (CompositionLinearGradientBrush)((CompositionMaskBrush)Sprite().Brush).Mask;
            async Task Move(ScrollViewer scroll, double offset)
            {
                scroll.ChangeView(null, offset, null, true);
                await Task.Delay(100);
            }
            async Task Show(string route)
            {
                Navigate(route);
                for (var index = 0; index < 50 && _transitions.IsTransitioning; index++) await Task.Delay(50);
                Check(!_transitions.IsTransitioning, route + " transition finishes before inspecting the edge");
                PageHost.UpdateLayout(); await Task.Delay(150);
            }
            // Capture this test window through the compositor, including the
            // backdrop effect that RenderTargetBitmap doesn't include.
            async Task Capture(string name)
            {
                if (!Environment.GetCommandLineArgs().Contains("--demo-capture-scroll-edge")
                    || !OperatingSystem.IsWindowsVersionAtLeast(10, 0, 20348)) return;
                var item = global::Windows.Graphics.Capture.GraphicsCaptureItem.TryCreateFromWindowId(
                    new global::Windows.UI.WindowId(AppWindow.Id.Value));
                if (item is null) throw new InvalidOperationException("The verification window could not be captured.");
                using var device = new CanvasDevice();
                using var pool = global::Windows.Graphics.Capture.Direct3D11CaptureFramePool.CreateFreeThreaded(device,
                    global::Windows.Graphics.DirectX.DirectXPixelFormat.B8G8R8A8UIntNormalized, 2, item.Size);
                var ready = new TaskCompletionSource<(byte[] Pixels, uint Width, uint Height)>();
                pool.FrameArrived += (sender, _) =>
                {
                    try
                    {
                        using var frame = sender.TryGetNextFrame();
                        if (frame is null) return;
                        using var bitmap = CanvasBitmap.CreateFromDirect3D11Surface(device, frame.Surface);
                        ready.TrySetResult((bitmap.GetPixelBytes(), (uint)bitmap.SizeInPixels.Width, (uint)bitmap.SizeInPixels.Height));
                    }
                    catch (Exception error) { ready.TrySetException(error); }
                };
                using var capture = pool.CreateCaptureSession(item);
                capture.IsCursorCaptureEnabled = false;
                capture.StartCapture();
                var image = await ready.Task.WaitAsync(TimeSpan.FromSeconds(5));
                using var file = File.Create(Path.Combine(Path.GetDirectoryName(output)!, name + ".png"));
                using var stream = file.AsRandomAccessStream();
                var encoder = await global::Windows.Graphics.Imaging.BitmapEncoder.CreateAsync(
                    global::Windows.Graphics.Imaging.BitmapEncoder.PngEncoderId, stream);
                encoder.SetPixelData(global::Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8,
                    global::Windows.Graphics.Imaging.BitmapAlphaMode.Premultiplied,
                    image.Width, image.Height, 96, 96, image.Pixels);
                await encoder.FlushAsync();
            }
            try
            {
                _transitions.SetAnimationsEnabled(false);
                await Show("home");
                var home = _transitions.Content!;
                var homeScroll = Scroll();
                var background = ElementCompositionPreview.GetElementChildVisual(Ambience);
                Check(!Sprite().IsVisible && ElementCompositionPreview.GetElementVisual(PageHost).Opacity == 1,
                    "the unscrolled first row uses the original clear foreground");
                Check(homeScroll.ScrollableHeight > 80, "the home fixture has a real vertical scroll extent");
                await Move(homeScroll, 12);
                Check(Sprite().Opacity is > 0 and < 1,
                    "the edge enters gradually during the first scrolling gesture");
                await Move(homeScroll, 80);
                Check(Sprite().IsVisible && Sprite().Opacity == 1
                    && Gradient().ColorStops[0].Color.A is > 0 and < 255
                    && Gradient().ColorStops[1].Color.A < Gradient().ColorStops[0].Color.A
                    && Gradient().ColorStops[2].Color.A == 0,
                    "the soft edge weakens gradually towards the body without a solid strip");
                Check(PageHost.Opacity == 1 && home.Opacity == 1 && home.IsHitTestVisible
                    && ElementCompositionPreview.GetElementVisual(PageHost).Opacity == 1
                    && ((CompositionMaskBrush)Sprite().Brush).Source is CompositionEffectBrush,
                    "the original page remains fully visible and interactive beneath the blur");
                Check(ReferenceEquals(background, ElementCompositionPreview.GetElementChildVisual(Ambience)),
                    "scrolling keeps the independent window artwork attached");
                Check(Gradient().StartPoint.Y == 0
                    && Math.Abs(Gradient().EndPoint.Y - _pageLayout.HeaderHeight - 48) < 1
                    && Math.Abs(Sprite().Size.Y - Gradient().EndPoint.Y) < 1,
                    "only the title bar and the next 48 DIP are processed");
                Sprite().IsVisible = false;
                await Task.Delay(100); await Capture("home-before");
                Sprite().IsVisible = true;
                await Task.Delay(100); await Capture("home-soft-edge");
                await Move(homeScroll, 160);
                Root.RequestedTheme = ElementTheme.Dark;
                await Task.Delay(150); await Capture("home-dark-soft-edge");
                Root.RequestedTheme = ElementTheme.Light;
                await Move(homeScroll, 80);

                var catalog = Enumerable.Range(0, 180).Select(i => new DemoMedia("fade-" + i, "Movie " + i, "", "2026", "", "", "")).ToArray();
                var grid = new MediaLibraryGrid(catalog, _ => { });
                _transitions.Show(grid, PageTransitionKind.None);
                PageHost.UpdateLayout(); await Task.Delay(150);
                Check(!Sprite().IsVisible, "a new unscrolled library does not inherit the previous page fade");
                await Move(Scroll(), 150);
                Check(Sprite().IsVisible, "the library GridView's native viewport participates in the edge effect");
                _transitions.Show(home, PageTransitionKind.None);
                PageHost.UpdateLayout(); await Task.Delay(150);
                Check(homeScroll.VerticalOffset > 70 && Sprite().IsVisible,
                    "returning to a cached page restores its scroll position and fade");
                await Move(homeScroll, 0);
                Check(!Sprite().IsVisible && ElementCompositionPreview.GetElementVisual(PageHost).Opacity == 1,
                    "returning to the top restores the complete first row");

                _model.SelectedMedia = DemoCatalog.All[4];
                await Show("detail");
                Check(!Sprite().IsVisible, "the detail cover remains outside the scrolling fade");
                await Show("detail-info");
                await Move(Scroll(), 100);
                Check(Scroll().VerticalOffset > 0 && Sprite().IsVisible,
                    "the detail body uses the same edge effect while retaining native scrolling");
                await Show("settings");
                Check(!Sprite().IsVisible, "leaving a scrolled detail body clears its edge state");
                await Move(Scroll(), 80);
                Check(Scroll().VerticalOffset > 0 && Sprite().IsVisible, "settings pages also use the scrolling fade");
                var oldSize = AppWindow.Size;
                AppWindow.Resize(new global::Windows.Graphics.SizeInt32(960, 660));
                await Task.Delay(200);
                Check(Math.Abs(Sprite().Size.X - PageHost.ActualWidth) < 1
                    && Math.Abs(Sprite().Size.Y - _pageLayout.HeaderHeight - 48) < 1,
                    "resizing keeps the soft edge aligned without allocating a full-window surface");
                Root.RequestedTheme = ElementTheme.Dark;
                await Task.Delay(100);
                Check(ScrollEdgeHost.ActualTheme == ElementTheme.Dark && Sprite().IsVisible,
                    "dark appearance retains the active soft edge");
                Root.RequestedTheme = ElementTheme.Light;
                await Task.Delay(100);
                Check(ScrollEdgeHost.ActualTheme == ElementTheme.Light && Sprite().IsVisible,
                    "light appearance retains the active soft edge");
                AppWindow.Resize(oldSize);
                await Show("home");
                Check(!Sprite().IsVisible && home.IsHitTestVisible,
                    "navigation finishes with clear interactive content");
                File.WriteAllText(output, JsonSerializer.Serialize(new { passed = true, assertions }, new JsonSerializerOptions { WriteIndented = true }));
            }
            catch (Exception error)
            {
                File.WriteAllText(output, JsonSerializer.Serialize(new { passed = false, error = error.ToString(), assertions }, new JsonSerializerOptions { WriteIndented = true }));
            }
            finally { _closing = true; _exitReady = true; Close(); Application.Current.Exit(); }
        };
    }
}
#endif
