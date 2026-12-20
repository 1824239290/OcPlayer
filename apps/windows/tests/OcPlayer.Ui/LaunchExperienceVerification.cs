#if DEBUG
using System.Diagnostics;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;

namespace OcPlayer.Windows;

public sealed partial class MainWindow
{
    // Run the ordinary application startup, including Core and the system motion
    // preference. Sampling the real window catches a loaded-but-invisible overlay
    // and animations that compile but never interpolate.
    private void AttachLaunchExperienceVerification()
    {
        var output = Environment.GetCommandLineArgs()
            .FirstOrDefault(x => x.StartsWith("--launch-verification=", StringComparison.Ordinal))?.Split('=', 2)[1];
        if (output is null) return;
        if (!Path.IsPathFullyQualified(output) || !output.EndsWith(".json", StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException("Launch verification requires an absolute JSON output path.");
        Directory.CreateDirectory(Path.GetDirectoryName(output)!);

        var clock = Stopwatch.StartNew();
        var samples = new List<LaunchVerificationSample>();
        var captures = new List<object>();
        var assertions = new List<object>();
        var systemAnimationsEnabled = _uiSettings.AnimationsEnabled;
        var launchPreview = Environment.GetCommandLineArgs().Contains("--launch-preview");
        var animationsEnabled = systemAnimationsEnabled || launchPreview;
        double? loadedAtMs = null, activatedAtMs = null, firstRenderAtMs = null;
        var firstRendered = new TaskCompletionSource<double>(TaskCreationOptions.RunContinuationsAsynchronously);
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(16) };
        var completed = false;

        double PartOpacity(string name) => (_launchExperience.FindName(name) as UIElement)?.Opacity ?? -1;
        double PartScale(string name, bool yAxis) => (_launchExperience.FindName(name) as UIElement)?.RenderTransform switch
        {
            ScaleTransform scale => yAxis ? scale.ScaleY : scale.ScaleX,
            CompositeTransform scale => yAxis ? scale.ScaleY : scale.ScaleX,
            _ => 1
        };
        void Sample(string source)
        {
            if (completed) return;
            global::Windows.Foundation.Point? position = _launchExperience.IsLoaded && _launchExperience.Visibility == Visibility.Visible
                ? _launchExperience.TransformToVisual(Root).TransformPoint(default) : null;
            var backgroundOpacity = _launchExperience.Content is Panel { Background: SolidColorBrush brush } panel
                ? _launchExperience.Opacity * panel.Opacity * brush.Opacity * (brush.Color.A / 255.0) : 0;
            samples.Add(new LaunchVerificationSample(clock.Elapsed.TotalMilliseconds, source,
                _launchExperience.IsLoaded, _launchExperience.Visibility.ToString(),
                _launchExperience.ActualWidth, _launchExperience.ActualHeight, _launchExperience.Opacity,
                position?.X, position?.Y, Root.ActualWidth, Root.ActualHeight, backgroundOpacity,
                PartOpacity("Head"), PartOpacity("Triangle"), PartOpacity("WhiskerOne"),
                PartOpacity("WhiskerTwo"), PartOpacity("WhiskerThree"), PartOpacity("WhiskerFour"),
                PartOpacity("Wordmark"), PartOpacity("Mark"), PartScale("Mark", false), PartScale("Mark", true),
                PartScale("Head", false), PartScale("Head", true), PartScale("Triangle", false), PartScale("Triangle", true),
                _uiSettings.AnimationsEnabled));
        }
        void OnRendering(object? sender, object args)
        {
            firstRenderAtMs ??= clock.Elapsed.TotalMilliseconds;
            firstRendered.TrySetResult(firstRenderAtMs.Value);
            Sample("rendering");
        }
        void OnTick(object? sender, object args) => Sample("timer");
        void OnLoaded(object sender, RoutedEventArgs args)
        {
            loadedAtMs ??= clock.Elapsed.TotalMilliseconds;
            Sample("loaded");
        }
        void OnActivated(object sender, WindowActivatedEventArgs args)
        {
            if (args.WindowActivationState != WindowActivationState.Deactivated)
                activatedAtMs ??= clock.Elapsed.TotalMilliseconds;
        }

        CompositionTarget.Rendering += OnRendering;
        timer.Tick += OnTick;
        WindowRoot.Loaded += OnLoaded;
        Activated += OnActivated;
        Sample("attached");
        timer.Start();
        _ = Run();

        async Task WaitUntil(double elapsedMs)
        {
            var remaining = elapsedMs - clock.Elapsed.TotalMilliseconds;
            if (remaining > 0) await Task.Delay(TimeSpan.FromMilliseconds(remaining));
        }
        async Task Capture(string name, double targetMs)
        {
            var origin = await firstRendered.Task.WaitAsync(TimeSpan.FromSeconds(5));
            await WaitUntil(origin + targetMs);
            var atMs = clock.Elapsed.TotalMilliseconds;
            Sample("capture:" + name);
            try
            {
                var bitmap = new RenderTargetBitmap();
                var scale = Math.Min(1, Math.Min(960 / Math.Max(1, WindowRoot.ActualWidth),
                    568 / Math.Max(1, WindowRoot.ActualHeight)));
                await bitmap.RenderAsync(WindowRoot, (int)Math.Max(1, WindowRoot.ActualWidth * scale),
                    (int)Math.Max(1, WindowRoot.ActualHeight * scale));
                var pixels = await bitmap.GetPixelsAsync();
                var bytes = pixels.ToArray();
                var width = bitmap.PixelWidth;
                var height = bitmap.PixelHeight;
                var imagePath = Path.Combine(Path.GetDirectoryName(output)!, Path.GetFileNameWithoutExtension(output) + "-" + name + ".png");
                // PNG encoding runs away from the UI dispatcher so capturing the
                // logo cannot delay the remaining startup frames being measured.
                await Task.Run(async () =>
                {
                    using var file = File.Create(imagePath);
                    using var stream = file.AsRandomAccessStream();
                    var encoder = await global::Windows.Graphics.Imaging.BitmapEncoder.CreateAsync(
                        global::Windows.Graphics.Imaging.BitmapEncoder.PngEncoderId, stream);
                    encoder.SetPixelData(global::Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8,
                        global::Windows.Graphics.Imaging.BitmapAlphaMode.Premultiplied,
                        (uint)width, (uint)height, 96, 96, bytes);
                    await encoder.FlushAsync();
                });
                captures.Add(new { name, targetMs, atMs, imagePath, width, height });
            }
            catch (Exception error) { captures.Add(new { name, targetMs, atMs, error = error.ToString() }); }
        }
        async Task Run()
        {
            string? failure = null;
            var passed = true;
            void Check(bool condition, string label)
            {
                assertions.Add(new { passed = condition, label });
                passed &= condition;
            }
            try
            {
                var origin = await firstRendered.Task.WaitAsync(TimeSpan.FromSeconds(5));
                var imageTasks = new[] { Capture("mark", 500), Capture("home", 2900) };
                await WaitUntil(origin + 3100);
                Sample("complete");

                Check(App.Core is not null && App.CoreError is null, "normal startup initializes the real Core without an error");
                Check(firstRenderAtMs is not null, "the real application window reaches its first render");
                Check(!_launchExperience.IsHitTestVisible && !_launchExperience.IsTabStop, "the decorative overlay leaves mouse and keyboard input available");
                Check(samples.All(x => x.HeadOpacity >= 0 && x.TriangleOpacity >= 0 && x.WordmarkOpacity >= 0),
                    "the launch mark parts are found in the actual loaded namescope");

                var visible = samples.Where(x => x.IsLoaded && x.Visibility == "Visible" && x.OverlayOpacity > .05).ToArray();
                var opaqueFrames = visible.Where(x => x.Source == "rendering" && x.BackgroundOpacity == 1
                    && x.RootWidth > 0 && x.RootHeight > 0).ToArray();
                Check(opaqueFrames.Length > 0 && opaqueFrames.All(x => x.OverlayX is >= -1 and <= 1
                    && x.OverlayY is >= -1 and <= 1 && Math.Abs(x.Width - x.RootWidth) <= 1
                    && Math.Abs(x.Height - x.RootHeight) <= 1),
                    "every opaque launch frame covers the full root, including the custom title bar, within 1 DIP");
                Check(visible.Any(x => x.Width > 0 && x.Height > 0 && x.HeadOpacity > .05
                    && x.TriangleOpacity > .05 && x.MarkOpacity > .05), "normal startup displays visible branding with a nonzero layout");
                if (animationsEnabled && (launchPreview || samples.All(x => x.SystemAnimationsEnabled)))
                {
                    Check(visible.Any(x => x.HeadOpacity is > .05 and < .95 && x.TriangleOpacity <= .01),
                        "the head visibly fades in before the playback triangle");
                    Check(visible.Any(x => x.TriangleOpacity > .05 && x.WhiskerOneOpacity <= .01),
                        "the triangle appears before the whiskers");
                    Check(visible.Any(x => x.WhiskerOneOpacity > .05 && x.WhiskerFourOpacity <= .01),
                        "the first whisker appears before the last whisker");
                    Check(visible.Any(x => x.HeadOpacity > .95 && x.TriangleOpacity > .95
                        && x.WhiskerFourOpacity > .95 && x.WordmarkOpacity > .5),
                        "the completed brand mark and wordmark render before handoff");
                }
                else if (!animationsEnabled)
                {
                    Check(visible.All(x => x.HeadOpacity == 1 && x.TriangleOpacity == 1
                        && x.WhiskerOneOpacity == 1 && x.WhiskerTwoOpacity == 1
                        && x.WhiskerThreeOpacity == 1 && x.WhiskerFourOpacity == 1 && x.WordmarkOpacity == 1),
                        "reduced motion presents the complete static logo without staggered parts");
                    Check(visible.All(x => x.MarkScaleX == 1 && x.MarkScaleY == 1
                        && x.HeadScaleX == 1 && x.HeadScaleY == 1 && x.TriangleScaleX == 1 && x.TriangleScaleY == 1),
                        "reduced motion keeps the logo scale fixed throughout startup");
                    Check(visible.Any(x => x.MarkOpacity is > .01 and < .99),
                        "reduced motion uses a gentle group fade for the static branding");
                    Check(visible.Any(x => x.OverlayOpacity is > .01 and < .99),
                        "reduced motion fades the launch background into the home");
                }
                else
                    Check(_launchExperience.Visibility == Visibility.Collapsed, "disabling system animations during startup dismisses the overlay");

                Check(samples.Any(x => x.ElapsedMs >= origin && x.ElapsedMs <= origin + 3000 && x.Visibility == "Collapsed"),
                    "the overlay hands off to the home within three seconds of the first render");
                await Task.WhenAll(imageTasks);
            }
            catch (Exception error) { passed = false; failure = error.ToString(); }
            finally
            {
                completed = true;
                timer.Stop();
                timer.Tick -= OnTick;
                CompositionTarget.Rendering -= OnRendering;
                WindowRoot.Loaded -= OnLoaded;
                Activated -= OnActivated;
                try
                {
                    File.WriteAllText(output, JsonSerializer.Serialize(new
                    {
                        passed, failure, animationsEnabled, systemAnimationsEnabled, launchPreview, loadedAtMs, activatedAtMs, firstRenderAtMs,
                        coreAvailable = App.Core is not null, coreError = App.CoreError,
                        coreVersion = App.Core?.Version, assertions, captures, samples
                    }, new JsonSerializerOptions { WriteIndented = true }));
                    Environment.ExitCode = passed ? 0 : 1;
                }
                finally { Close(); Application.Current.Exit(); }
            }
        }
    }

    private sealed record LaunchVerificationSample(double ElapsedMs, string Source, bool IsLoaded,
        string Visibility, double Width, double Height, double OverlayOpacity,
        double? OverlayX, double? OverlayY, double RootWidth, double RootHeight, double BackgroundOpacity,
        double HeadOpacity, double TriangleOpacity, double WhiskerOneOpacity, double WhiskerTwoOpacity,
        double WhiskerThreeOpacity, double WhiskerFourOpacity, double WordmarkOpacity,
        double MarkOpacity, double MarkScaleX, double MarkScaleY, double HeadScaleX, double HeadScaleY,
        double TriangleScaleX, double TriangleScaleY, bool SystemAnimationsEnabled);
}
#endif
