using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OcPlayer.Windows.Controls;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;
using OcPlayer.Windows.ViewModels;
using static OcPlayer.Windows.Controls.DemoUi;

namespace OcPlayer.Windows.Features;

internal sealed partial class DemoPages
{
    private HomePageView? _home;
    private string? _homeSession;
    private bool _homeDark;
    private DemoViewModel HomeModel => model;
    private Action<string> HomeNavigate => navigate;
    private Action? HomeRefresh => refreshHome;
    private Action? HomeConfigure => configureHome;
    private PageLayout HomeLayout => pageLayout;
    private UIElement HomeCard(DemoMedia item, string title) => StillCard(item, open, play, title != "最近添加", title != "接下来看");

    public UIElement Home()
    {
        if (!model.DemoMode && App.Core?.Server is null && App.Core?.FileLibrary.ActiveId is null && model.Catalog.Count == 0)
        { _home = null; return Welcome(); }
        var session = model.DemoMode ? "demo" : App.Core?.FileLibrary.ActiveId is { } file ? "file:" + file
            : App.Core?.Server is { } server ? "server:" + server.Profile.Id + ":" + server.Profile.UserId : "local";
        if (_home is null || _homeSession != session || _homeDark != model.DarkTheme)
        { _home = new HomePageView(this); _homeSession = session; _homeDark = model.DarkTheme; }
        _home.Refresh();
        return _home;
    }

    // Keep the scroll viewers, cards and image loads alive when only the busy
    // state or another home section changes.
    private sealed class HomePageView : Grid
    {
        private readonly DemoPages _owner;
        private readonly StackPanel _sections = Stack(48);
        private readonly ProgressBar _loading = new() { IsIndeterminate = false, Height = 3 };
        private readonly TextBlock _warning = Muted("");
        private readonly StackPanel _warningPanel = Stack(8);
        private readonly StackPanel _disabled = Stack(12);
        private readonly StackPanel _empty = Stack(12);
        private readonly TextBlock _emptyText = Muted("");
        private readonly Button _emptyAction;
        private readonly StackPanel _placeholders = Row(20);
        private readonly Dictionary<string, HomeRail> _rails = [];
        private MediaLibrary[] _libraries = [];
        private UIElement? _libraryView;

        public HomePageView(DemoPages owner)
        {
            _owner = owner;
            _warningPanel.Children.Add(_warning);
            _warningPanel.Children.Add(Button("重试刷新", () => owner.HomeRefresh?.Invoke()));
            _disabled.Children.Add(Text("首页栏目都已关闭", 20, true));
            _disabled.Children.Add(Button("去设置", () => owner.HomeConfigure?.Invoke()));
            _empty.Children.Add(_emptyText);
            _emptyAction = Button("", () =>
            {
                if (App.Core?.FileLibrary.ActiveId is { } id) owner.HomeNavigate("settings:文件媒体库:" + id);
                else owner.HomeRefresh?.Invoke();
            });
            _empty.Children.Add(_emptyAction);
            for (var i = 0; i < 4; i++) _placeholders.Children.Add(new Border { Width = 200, Height = 130,
                CornerRadius = new CornerRadius(8), Background = Resource("CardBackgroundFillColorDefaultBrush") });
            var page = Stack(48);
            foreach (var child in new UIElement[] { _loading, _warningPanel, _disabled, _sections, _placeholders, _empty }) page.Children.Add(child);
            Children.Add(owner.HomeLayout.Scroll(page, new Thickness(52, 20, 0, 36)));
        }

        public void Refresh()
        {
            var model = _owner.HomeModel;
            _loading.IsIndeterminate = model.HomeLoading;
            _loading.Visibility = model.HomeLoading ? Visibility.Visible : Visibility.Collapsed;
            var warning = App.Core?.Server?.HomeWarning;
            _warning.Text = warning ?? "";
            _warningPanel.Visibility = warning is not null ? Visibility.Visible : Visibility.Collapsed;
            _disabled.Visibility = model.HomeSections.All(model.HiddenSections.Contains) ? Visibility.Visible : Visibility.Collapsed;
            var visible = new List<UIElement>();
            foreach (var title in model.HomeSections.Where(x => !model.HiddenSections.Contains(x)))
            {
                if (title == "媒体库")
                {
                    if (!model.DemoMode && App.Core?.Server is { Libraries.Count: 0 }) continue;
                    var entries = model.DemoMode ? null : App.Core?.FileLibrary is { ActiveId: not null } files ? files.Libraries
                        : App.Core?.Server is { } server ? server.Libraries.ToArray() : new[] { new MediaLibrary("", "本地媒体", "") };
                    if (_libraryView is null || entries is not null && !SameLibraries(_libraries, entries))
                    { _libraries = entries ?? []; _libraryView = _owner.Libraries(entries); }
                    visible.Add(_libraryView);
                    continue;
                }
                var items = (title == "继续观看" ? model.ResumeItems : title == "最近添加" ? model.LatestItems : model.NextItems).ToArray();
                if (items.Length == 0) continue;
                if (!_rails.TryGetValue(title, out var rail)) _rails[title] = rail = new HomeRail(_owner, title);
                rail.Refresh(items); visible.Add(rail);
            }
            SyncChildren(_sections, visible);
            var noLatest = !model.LatestItems.Any();
            _placeholders.Visibility = model.HomeLoading && noLatest ? Visibility.Visible : Visibility.Collapsed;
            var emptyFiles = !model.DemoMode && !model.HomeLoading && App.Core?.FileLibrary.ActiveId is not null && noLatest;
            var emptyServer = !model.DemoMode && !model.HomeLoading && App.Core?.Server is { Libraries.Count: 0 };
            _empty.Visibility = emptyFiles || emptyServer ? Visibility.Visible : Visibility.Collapsed;
            _emptyText.Text = emptyFiles ? "文件媒体库暂无作品，可添加分类文件夹或检查扫描任务。" : "服务器没有可见的媒体内容，请检查媒体库和账号权限。";
            _emptyAction.Content = emptyFiles ? "管理分类与扫描" : "重试";
        }

        private static bool SameLibraries(MediaLibrary[] a, MediaLibrary[] b) => a.Length == b.Length && a.Zip(b).All(pair =>
            pair.First.Id == pair.Second.Id && pair.First.Name == pair.Second.Name && pair.First.Artwork == pair.Second.Artwork
            && pair.First.CollectionType == pair.Second.CollectionType && (pair.First.CoverPosters ?? []).SequenceEqual(pair.Second.CoverPosters ?? []));
    }

    private sealed class HomeRail : StackPanel
    {
        private readonly DemoPages _owner;
        private readonly string _title;
        private readonly StackPanel _row = Row(22);
        private List<(DemoMedia Media, UIElement Card)> _cards = [];

        public HomeRail(DemoPages owner, string title)
        {
            _owner = owner; _title = title; Spacing = 28;
            Children.Add(Text(title, 14, true));
            Children.Add(new HorizontalMediaRail(_row, title));
        }

        public void Refresh(DemoMedia[] items)
        {
            var next = new List<(DemoMedia Media, UIElement Card)>(items.Length);
            foreach (var item in items)
            {
                var existing = _cards.FirstOrDefault(x => x.Media == item);
                next.Add((item, existing.Card ?? _owner.HomeCard(item, _title)));
            }
            SyncChildren(_row, next.Select(x => x.Card).ToArray());
            _cards = next;
        }
    }

    private static void SyncChildren(Panel panel, IReadOnlyList<UIElement> desired)
    {
        var keep = desired.ToHashSet();
        for (var i = panel.Children.Count - 1; i >= 0; i--)
            if (!keep.Contains(panel.Children[i])) panel.Children.RemoveAt(i);
        for (var i = 0; i < desired.Count; i++)
        {
            if (i < panel.Children.Count && ReferenceEquals(panel.Children[i], desired[i])) continue;
            if (panel.Children.Contains(desired[i])) panel.Children.Remove(desired[i]);
            panel.Children.Insert(i, desired[i]);
        }
    }
}
