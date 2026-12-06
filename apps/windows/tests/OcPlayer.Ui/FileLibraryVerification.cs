#if DEBUG
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using System.Reflection;
using OcPlayer.CoreAdapter;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics.Imaging;

namespace OcPlayer.Windows;

public sealed partial class MainWindow
{
    private void AttachFileLibraryVerification()
    {
        var argument = Environment.GetCommandLineArgs().FirstOrDefault(x => x.StartsWith("--verify-file-library="));
        if (argument is null) return;
        var output = Path.GetFullPath(argument.Split('=', 2)[1]);
        Root.Loaded += async (_, _) =>
        {
            var assertions = new List<string>(); Directory.CreateDirectory(output);
            void Check(bool value, string message)
            {
                if (!value) throw new InvalidOperationException(message);
                assertions.Add(message); File.AppendAllText(Path.Combine(output, "steps.log"), DateTimeOffset.Now.ToString("O") + " " + message + Environment.NewLine);
            }
            IEnumerable<DependencyObject> Walk(DependencyObject parent)
            {
                yield return parent;
                for (var i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
                    foreach (var child in Walk(VisualTreeHelper.GetChild(parent, i))) yield return child;
            }
            async Task Capture(string name, FrameworkElement? element = null)
            {
                // Route transitions intentionally fade out before revealing the next page.
                for (var i = 0; i < 40 && _transitions.IsTransitioning; i++) await Task.Delay(50);
                Check(!_transitions.IsTransitioning, name + " completes its page transition");
                await Task.Delay(200); Root.UpdateLayout();
                var bitmap = new RenderTargetBitmap(); await bitmap.RenderAsync(element ?? WindowRoot);
                var pixels = await bitmap.GetPixelsAsync();
                using var file = File.Create(Path.Combine(output, name + ".png")); using var stream = file.AsRandomAccessStream();
                var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
                encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, (uint)bitmap.PixelWidth, (uint)bitmap.PixelHeight, 96, 96, pixels.ToArray());
                await encoder.FlushAsync();
            }
            try
            {
                _transitions.SetAnimationsEnabled(false);
                await Task.Delay(300);
                var files = App.Core!.FileLibrary; await files.Setup();
                var source = files.LocalSource ?? throw new InvalidOperationException("Run the file-library integration fixture first, then point OCP_DATA_DIRECTORY to its data directory.");
                await ActivateFileSource(source.SourceId);
                Check(_model.ServerItems?.Any(x => x.FileSourceId == source.SourceId) == true && App.Core.Server is null, "file source drives the existing home without a media-server session");
                Navigate("library");
                for (var i = 0; i < 100 && _model.LibraryLoading; i++) await Task.Delay(50);
                var libraryPage = _transitions.Content;
                var countBefore = _model.ServerItems?.Count ?? 0;
                var refreshing = LoadFileLibrary(false, false);
                Check(countBefore > 0 && _model.ServerItems?.Count == countBefore, "file-library background refresh retains existing cards while the query is pending");
                await refreshing;
                Check(ReferenceEquals(libraryPage, _transitions.Content) && _model.ServerItems?.Count == countBefore,
                    "file-library refresh reuses the existing grid and retains its loaded entries");
                Navigate("home");
                WindowRoot.RequestedTheme = Root.RequestedTheme = ElementTheme.Light; await Capture("home-light");
                WindowRoot.RequestedTheme = Root.RequestedTheme = ElementTheme.Dark; await Capture("home-dark");
                var series = files.Latest.Single(x => x.Kind == "series");
                await OpenFileDetail(series);
                Check(_model.SelectedMedia.Episodes?.Length == 2, "series detail presents indexed episodes in the shared picker");
                await Capture("series-detail");
                Navigate("settings:媒体来源"); await Task.Delay(250);
                Check(Walk(PageHost).OfType<Button>().Any(x => x.Content as string == "管理分类与任务"), "source management exposes category and background-task controls");
                await Capture("sources");
                Navigate("settings:文件媒体库:" + source.SourceId); await Task.Delay(250);
                Check(Walk(PageHost).OfType<Button>().Any(x => x.Content as string == "添加文件夹…"), "existing categories expose multi-root folder additions");
                await Capture("management");
                Navigate("settings:媒体来源"); await Task.Delay(150);
                var pending = ShowAddFileLibrary(source);
                await Task.Delay(250);
                var popup = VisualTreeHelper.GetOpenPopupsForXamlRoot(Root.XamlRoot).SelectMany(x => Walk(x.Child)).OfType<ContentDialog>().First();
                Check(!popup.IsPrimaryButtonEnabled && Walk(popup).OfType<Button>().Any(x => x.Content as string == "验证 TMDB"), "new category creation requires verified TMDB access and selected folders");
                await Capture("add-local", popup); popup.Hide(); await pending;
                pending = ShowAddFileLibrary(remote: true); await Task.Delay(200);
                popup = VisualTreeHelper.GetOpenPopupsForXamlRoot(Root.XamlRoot).SelectMany(x => Walk(x.Child)).OfType<ContentDialog>().First();
                var kind = Walk(popup).OfType<ComboBox>().First(x => x.Header as string == "来源类型");
                kind.SelectedIndex = 1; await Task.Delay(100);
                Check(Walk(popup).OfType<CheckBox>().Any(x => x.Content as string == "要求 SMB 连接签名" && x.Visibility == Visibility.Visible && x.IsChecked == true), "SMB form defaults to required signing");
                await Capture("add-smb", popup); popup.Hide(); await pending;
                if (Environment.GetEnvironmentVariable("OCP_TEST_FILE_LIBRARY_MEDIA") is not null)
                {
                    var movie = files.Latest.First(x => x.Kind == "movie");
                    await PrepareFilePlayback(movie, 1);
                    PlaybackSession? Session() => _player is null ? null : (PlaybackSession?)typeof(PlayerView).GetField("_session", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(_player);
                    for (var i = 0; i < 300 && Session()?.HasFirstFrame != true; i++) await Task.Delay(50);
                    var session = Session() ?? throw new InvalidOperationException("Player did not create its native session.");
                    Check(session.Ready && session.HasFirstFrame && _playingSource?.FileLibrarySourceId == source.SourceId, "file library play action attaches the real WinUI player and native video surface");
                    session.Seek(15);
                    for (var i = 0; i < 100 && session.PositionSeconds < 16; i++) await Task.Delay(50);
                    DismissPlayer(false);
                    Check(_player is null && (await files.Sdk.ProgressAsync(source.SourceId, movie.Id)) is { PositionSeconds: >= 15, Completed: false }, "closing the file player saves library progress and destroys the presenter");
                }
                Navigate("viewing"); await Task.Delay(200); await Capture("viewing");
                File.WriteAllText(Path.Combine(output, "results.json"), JsonSerializer.Serialize(new { passed = true, assertions }));
            }
            catch (Exception ex) { File.WriteAllText(Path.Combine(output, "results.json"), JsonSerializer.Serialize(new { passed = false, assertions, error = ex.ToString() })); }
            finally { Close(); }
        };
    }
}
#endif
