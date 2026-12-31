using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using OcPlayer.Windows.Controls;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;
using static OcPlayer.Windows.Controls.DemoUi;
using Windows.UI;

namespace OcPlayer.Windows.Features;

internal sealed partial class DemoPages
{
    private UIElement Welcome()
    {
        var root = Stack(24);
        if (!model.DemoMode && App.Core is null)
        {
            root.Children.Add(Text("无法加载播放核心", 28, true));
            root.Children.Add(Muted(App.CoreError ?? "播放核心初始化失败，当前无法读取本机媒体库、服务器配置和凭据。"));
            if (App.IsLowIntegrityProcess())
                root.Children.Add(Muted("提示：直接运行下载目录或受限目录中的构建产物会以低完整性启动，导致无法访问本地数据目录和 Windows 凭据库。请使用 scripts\\start-windows.ps1 或正式安装包启动。"));
            root.Children.Add(Button("重试加载核心", () => navigate("retry-core"), true));
            return pageLayout.Scroll(root, new Thickness(52, 36, 52, 36));
        }
        root.Children.Add(Text("欢迎使用 OcPlayer", 32, true));
        root.Children.Add(Muted("连接 Jellyfin / Emby，浏览你的媒体库；也可以从标题栏打开本地文件或直连链接。"));
        var actions = Row(12);
        actions.Children.Add(Button("连接服务器", () => navigate("settings:连接服务器"), true));
        actions.Children.Add(Button("文件媒体库与媒体来源…", () => navigate("settings:媒体来源")));
        if (App.Core?.Servers.Items.Count > 0) actions.Children.Add(Button("使用已保存的服务器", () => navigate("settings:服务器管理")));
        root.Children.Add(actions);
        return pageLayout.Scroll(root, new Thickness(52, 36, 52, 36));
    }
    private static T? FindChild<T>(DependencyObject parent) where T : DependencyObject
    {
        if (parent is T found) return found;
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++) if (FindChild<T>(VisualTreeHelper.GetChild(parent, i)) is { } child) return child;
        return null;
    }
    private static UIElement ExpandableSynopsis(string text, int maxLines = 2)
    {
        var panel = Stack(4); var body = Text(string.IsNullOrWhiteSpace(text) ? "暂无简介" : text, 13);
        body.MaxLines = maxLines; body.LineHeight = 20; body.TextTrimming = TextTrimming.CharacterEllipsis; panel.Children.Add(body);
        var toggle = new Button { Content = "展开全文", Padding = new Thickness(8, 2, 8, 2), FontSize = 12 };
        toggle.Click += async (_, _) =>
        {
            var fullText = Text(text, 14); fullText.LineHeight = 24; fullText.IsTextSelectionEnabled = true;
            var dialog = new ContentDialog
            {
                XamlRoot = panel.XamlRoot, Title = "简介", CloseButtonText = "关闭", DefaultButton = ContentDialogButton.Close,
                RequestedTheme = panel.ActualTheme,
                Content = new ScrollViewer
                {
                    Content = fullText, MaxHeight = Math.Max(120, Math.Min(480, panel.XamlRoot.Size.Height - 200)),
                    VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
                    HorizontalScrollMode = ScrollMode.Disabled
                }
            };
            void HideDialog(object sender, RoutedEventArgs args) => dialog.Hide();
            toggle.IsEnabled = false; panel.Unloaded += HideDialog;
            try { await dialog.ShowAsync(); }
            finally { panel.Unloaded -= HideDialog; toggle.IsEnabled = true; }
        };
        if (!string.IsNullOrWhiteSpace(text)) panel.Children.Add(toggle); return panel;
    }
    private UIElement CollectionMembers(DemoMedia media)
    {
        var root = Stack(12); root.Children.Add(Text("合集内容", 20, true));
        var items = (media.Members ?? []).ToList();
        var grid = new Controls.MediaLibraryGrid(items, open) { MaxHeight = 600 };
        var count = Muted(""); var more = new Button { Content = "加载更多" }; var status = Muted(""); var start = items.Count;
        CancellationTokenSource? cts = null;
        root.Loaded += (_, _) => { cts?.Cancel(); cts?.Dispose(); cts = new CancellationTokenSource(); };
        root.Unloaded += (_, _) => { cts?.Cancel(); cts?.Dispose(); cts = null; };
        void Render()
        {
            grid.SyncItems(items);
            count.Text = $"已加载 {items.Count}" + (media.MemberCount is { } total ? $" / {total}" : "");
            more.Visibility = media.MemberCount is { } n ? items.Count < n ? Visibility.Visible : Visibility.Collapsed : start % 60 == 0 && start > 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        Render(); root.Children.Add(count); root.Children.Add(grid); root.Children.Add(status); root.Children.Add(more);
        more.Click += async (_, _) =>
        {
            if (App.Core?.Server is not { } server) return;
            var active = cts ??= new CancellationTokenSource();
            var token = active.Token;
            if (token.IsCancellationRequested) return;
            more.IsEnabled = false; status.Text = "正在加载…";
            try
            {
                var page = await server.BrowsePage(media.Id, "", new LibrarySortSettings(), start, token, true);
                if (token.IsCancellationRequested) { status.Text = ""; return; }
                start = page.NextIndex;
                var existingIds = items.Select(y => y.Id).ToHashSet(StringComparer.Ordinal);
                foreach (var item in page.Items) if (existingIds.Add(item.Id)) items.Add(item);
                Render(); more.Visibility = page.HasMore ? Visibility.Visible : Visibility.Collapsed; status.Text = "";
            }
            catch (OperationCanceledException) { status.Text = ""; }
            catch (Exception ex) { if (!token.IsCancellationRequested) { status.Text = ex.Message; more.Content = "重试加载"; } }
            finally { more.IsEnabled = true; }
        }; return root;
    }
    private UIElement StillsRail(string[] stills)
    {
        var section = Stack(10);
        section.Children.Add(Text("剧照", 16, true));
        var cards = Row(16);
        foreach (var url in stills)
        {
            var card = new Border
            {
                Width = 288, Height = 162, CornerRadius = new CornerRadius(8),
                Background = new SolidColorBrush(Color.FromArgb(25, 128, 128, 128)),
                Child = Image(url, decodePixelWidth: 576)
            };
            AutomationProperties.SetName(card, "剧照");
            cards.Children.Add(card);
        }
        section.Children.Add(new HorizontalMediaRail(cards, "剧照"));
        return section;
    }

    private UIElement ChapterRail(DemoMedia media, PlaybackChapter[] chapters, MediaServer server)
    {
        var section = Stack(10);
        section.Children.Add(Text("章节", 16, true));
        var cards = Row(12);
        for (var index = 0; index < chapters.Length; index++)
        {
            var chapter = chapters[index];
            var width = 210d;
            var height = width * 9 / 16;
            var thumbnail = server.ChapterImage(media.Id, chapter.ImageIndex >= 0 ? chapter.ImageIndex : index, chapter.ImageTag, 400);
            if (thumbnail.Length == 0)
                thumbnail = FirstNonEmpty(media.DetailArtwork, media.BackdropArtwork, media.StillArtwork, media.Artwork);
            var picture = new Grid { Width = width, Height = height };
            Image? chapterImage = null;
            if (thumbnail.Length > 0)
            {
                chapterImage = Image(thumbnail, decodePixelWidth: (int)Math.Ceiling(width * 2));
                picture.Children.Add(chapterImage);
            }
            var gradient = new LinearGradientBrush
            {
                StartPoint = new global::Windows.Foundation.Point(0, 1),
                EndPoint = new global::Windows.Foundation.Point(0, 0)
            };
            gradient.GradientStops.Add(new GradientStop { Color = Color.FromArgb(205, 0, 0, 0), Offset = 0 });
            gradient.GradientStops.Add(new GradientStop { Color = Color.FromArgb(60, 0, 0, 0), Offset = .55 });
            gradient.GradientStops.Add(new GradientStop { Color = Color.FromArgb(0, 0, 0, 0), Offset = 1 });
            picture.Children.Add(new Border { Background = gradient });
            var caption = Stack(2);
            caption.VerticalAlignment = VerticalAlignment.Bottom;
            caption.Margin = new Thickness(10, 0, 10, 9);
            var name = new TextBlock
            {
                Text = chapter.Name, FontSize = 12, FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Colors.White), MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            var time = new TextBlock
            {
                Text = PlaybackChapters.TimeLabel(chapter.StartSeconds), FontSize = 10,
                Foreground = new SolidColorBrush(Color.FromArgb(204, 255, 255, 255))
            };
            caption.Children.Add(name);
            caption.Children.Add(time);
            picture.Children.Add(caption);
            var frame = new Border { Width = width, Height = height, CornerRadius = new CornerRadius(8), Child = picture };
            var button = new Button
            {
                Content = frame, Padding = new Thickness(0), BorderThickness = new Thickness(0),
                Background = new SolidColorBrush(Colors.Transparent),
                HorizontalContentAlignment = HorizontalAlignment.Stretch
            };
            KeepCardBackgroundTransparent(button);
            HoverScaleEffect.Attach(button);
            var start = chapter.StartSeconds;
            button.Click += (_, _) =>
            {
                var origin = PlaybackLaunchCapture.FromElement(frame, 8, thumbnail, chapterImage?.Source);
                if (playFrom is not null) playFrom(model.SelectedMedia, start, origin);
                else play(model.SelectedMedia, origin);
            };
            AutomationProperties.SetName(button, $"{chapter.Name}，{PlaybackChapters.TimeLabel(start)}");
            ToolTipService.SetToolTip(button, $"从 {PlaybackChapters.TimeLabel(start)} 开始播放：{chapter.Name}");
            cards.Children.Add(button);
        }
        section.Children.Add(new HorizontalMediaRail(cards, "章节"));
        return section;
    }

    private static string FirstNonEmpty(params string[] values) =>
        values.FirstOrDefault(value => !string.IsNullOrWhiteSpace(value)) ?? "";
}
