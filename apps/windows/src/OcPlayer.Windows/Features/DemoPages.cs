using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using OcPlayer.Windows.Controls;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;
using OcPlayer.Windows.ViewModels;
using Windows.UI;
using static OcPlayer.Windows.Controls.DemoUi;

namespace OcPlayer.Windows.Features;

internal sealed partial class DemoPages(DemoViewModel model, PageLayout pageLayout, Action<string> navigate, Action<DemoMedia> open,
    Action<DemoMedia, PlaybackLaunchOrigin?> play, Action<bool> themeChanged, Action<DemoMedia, bool>? markWatched = null,
    Action<DemoMedia, DemoEpisode, bool>? markEpisodeWatched = null, Action? loadMore = null, Action? retryLibrary = null,
    Action? refreshHome = null, Action? configureHome = null, Action? retrySeason = null,
    Action<DemoMedia, double, PlaybackLaunchOrigin?>? playFrom = null)
{
    private UIElement Libraries(MediaLibrary[]? supplied = null)
    {
        var librarySection = Stack(26);
        librarySection.Children.Add(Text("媒体库", 14, true));
        var libraries = Row(22);
        var entries = supplied ?? (model.DemoMode ? new[] {
            new MediaLibrary("", "电视剧", DemoCatalog.All[4].Backdrop, "tvshows"),
            new MediaLibrary("", "电影", DemoCatalog.All[1].Backdrop, "movies"),
            new MediaLibrary("", "合集", "", "boxsets", DemoCatalog.All.Take(4).Select(x => x.PosterPath).ToArray()) }
            : App.Core?.FileLibrary is { ActiveId: not null } files ? files.Libraries
            : App.Core?.Server is { } server ? server.Libraries.ToArray() : new[] { new MediaLibrary("", "本地媒体", "") });
        foreach (var library in entries)
        {
            libraries.Children.Add(new LibraryCard(library, () => {
                model.Query = ""; model.Category = "全部"; model.LibraryName = library.Name;
                model.LibraryId = string.IsNullOrEmpty(library.Id) ? null : library.Id; navigate("library");
            }));
        }
        librarySection.Children.Add(new HorizontalMediaRail(libraries, "媒体库")); return librarySection;
    }

    internal sealed class LibraryPageView : Grid
    {
        private readonly MediaLibraryGrid _grid;
        private readonly TextBlock _empty;
        private readonly TextBlock _countText;
        private readonly TextBlock _cacheText;
        private readonly ProgressBar _loadingBar;
        private readonly TextBlock _errorText;
        private readonly Button _retryButton;
        private readonly Button _moreButton;
        private int _itemCount;
        private bool _hasMore;

        public LibraryPageView(DemoViewModel model, PageLayout pageLayout, Action<DemoMedia> open, Action? loadMore, Action? retryLibrary)
        {
            var items = model.FilteredMovies.ToArray();
            _grid = new MediaLibraryGrid(items, open);
            // Container padding supplies half the gap at the edges of the poster grid.
            pageLayout.ApplyInset(_grid, Control.PaddingProperty, new Thickness(40, 8, 40, 24));
            _empty = Muted("");
            _empty.HorizontalAlignment = HorizontalAlignment.Center;
            _empty.VerticalAlignment = VerticalAlignment.Center;
            Children.Add(_grid);
            Children.Add(_empty);

            _countText = Muted("");
            _cacheText = Muted("");
            _loadingBar = new ProgressBar { IsIndeterminate = false, Visibility = Visibility.Collapsed };
            _errorText = Muted("");
            _retryButton = Button("重试", () => { if (_itemCount > 0 && _hasMore) loadMore?.Invoke(); else retryLibrary?.Invoke(); });
            _moreButton = Button("加载更多", () => loadMore?.Invoke());

            var footer = Stack(10);
            footer.Margin = new Thickness(12, 20, 12, 30);
            footer.Children.Add(_countText);
            footer.Children.Add(_cacheText);
            footer.Children.Add(_loadingBar);
            footer.Children.Add(_errorText);
            footer.Children.Add(_retryButton);
            footer.Children.Add(_moreButton);
            _grid.Footer = footer;

            if (loadMore is not null)
            {
                var scrollHooked = false;
                _grid.Loaded += (_, _) =>
                {
                    if (scrollHooked) return;
                    if (FindChild<ScrollViewer>(_grid) is { } scroll)
                    {
                        scrollHooked = true;
                        scroll.ViewChanged += (_, _) =>
                        {
                            if (scroll.ScrollableHeight > 0 && scroll.VerticalOffset >= scroll.ScrollableHeight - 500
                                && model.LibraryHasMore && !model.LibraryLoading && model.LibraryError is null)
                                loadMore();
                        };
                    }
                };
            }
            UpdateState(model, items);
        }

        public void Refresh(DemoViewModel model)
        {
            var items = model.FilteredMovies.ToArray();
            _grid.SyncItems(items);
            UpdateState(model, items);
        }

        private void UpdateState(DemoViewModel model, DemoMedia[] items)
        {
            _itemCount = items.Length;
            _hasMore = model.LibraryHasMore;
            _empty.Text = model.LibraryLoading ? "正在加载媒体库…" : model.LibraryError ?? (model.Query.Length is > 0 and < 2 ? "没有匹配的作品，请输入至少两个字再试。" : model.Query.Length > 0 ? "没有匹配的作品。搜索范围为电影和剧集，不包含单集标题。" : "媒体库暂无内容");
            _empty.Visibility = items.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            _countText.Text = $"已加载 {items.Length}" + (model.LibraryTotalCount is { } total ? $" / {total}" : "");
            if (model.LibraryCacheNotice is { } cache)
            {
                _cacheText.Text = cache;
                _cacheText.Visibility = Visibility.Visible;
            }
            else _cacheText.Visibility = Visibility.Collapsed;
            _loadingBar.IsIndeterminate = model.LibraryLoading;
            _loadingBar.Visibility = model.LibraryLoading ? Visibility.Visible : Visibility.Collapsed;
            var hasError = !model.LibraryLoading && model.LibraryError is not null;
            _errorText.Text = model.LibraryError ?? "";
            _errorText.Visibility = hasError ? Visibility.Visible : Visibility.Collapsed;
            _retryButton.Visibility = hasError ? Visibility.Visible : Visibility.Collapsed;
            _moreButton.Visibility = !model.LibraryLoading && !hasError && model.LibraryHasMore ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    public UIElement Library() => new LibraryPageView(model, pageLayout, open, loadMore, retryLibrary);
    public UIElement Detail()
    {
        var media=model.SelectedMedia;
        var layout=new DetailPageView(media.Id, media.Kind) { Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        DetailPageWheelNavigation.Attach(layout, () => navigate("detail-info"));
        var body=new Grid{Margin=new Thickness(52,8,40,12),RowSpacing=10};
        pageLayout.ApplyInset(body, FrameworkElement.MarginProperty, new Thickness(52,8,40,12));
        body.RowDefinitions.Add(new RowDefinition{Height=new GridLength(1,GridUnitType.Star)});body.RowDefinitions.Add(new RowDefinition{Height=GridLength.Auto});
        var content=Stack(10);content.Width=430;content.HorizontalAlignment=HorizontalAlignment.Left;
        var heading = new DetailRegion(); content.Children.Add(heading);
        var title = Text(media.Title,26,true);
        var original = Muted(media.OriginalTitle,12); content.Children.Add(original);
        var factsLabel = Muted("", 11); content.Children.Add(factsLabel);
        string Facts()
        {
            var facts = new List<string> { media.Year, media.Category };
            if (double.IsFinite(media.DurationSeconds) && media.DurationSeconds > 0)
                facts.Add(media.DurationSeconds < 60 ? $"{Math.Max(1, (int)media.DurationSeconds)} 秒" : $"{(int)(media.DurationSeconds / 60)} 分钟");
            if (media.Kind == "series" && media.Seasons is { Length: > 0 } seasons) facts.Add($"{seasons.Length} 季");
            return string.Join("   ·   ", facts.Where(fact => !string.IsNullOrWhiteSpace(fact)));
        }
        var tagRegion = new DetailRegion(); content.Children.Add(tagRegion);
        UIElement Tags()
        {
            var tags = Row(6);
            foreach (var genre in media.Category.Split(" / ", StringSplitOptions.RemoveEmptyEntries))
            {
                if (media.FileSourceId is not null || media.IsUncollected) { tags.Children.Add(Muted(genre, 12)); continue; }
                var tag = new Button { Content = genre, Padding = new Thickness(10, 3, 10, 3), FontSize = 12 };
                tag.Click += (_, _) => navigate("genre:" + genre);
                tags.Children.Add(tag);
            }
            if (media.CommunityRating is { } rating) tags.Children.Add(Muted($"★ {rating:0.0}", 12));
            if (!string.IsNullOrEmpty(media.OfficialRating)) tags.Children.Add(Muted(media.OfficialRating, 12));
            return tags;
        }
        var synopsis = new DetailRegion(); content.Children.Add(synopsis);
        var warning = new DetailRegion(); content.Children.Add(warning);
        var actions = Row(10);
        bool CanSearchMoviePilot() => model.DemoMode
            ? model.MoviePilotEnabled
            : App.Core?.Integrations.MoviePilot is { Enabled: true, AccessToken.Length: > 0 };
        void UpdatePlayButton(PlaybackProgressButton button, DemoMedia current)
        {
            if (current.IsSelectedUncollected(model.SelectedEpisode))
            {
                button.SetUncollectedMode(CanSearchMoviePilot() && !string.IsNullOrWhiteSpace(current.Title));
                return;
            }
            if (!current.Playable && current.Kind != "boxSet")
            {
                button.SetUnavailableMode();
                return;
            }
            button.SetProgress(current, model.SelectedEpisode, model.DemoMode);
            button.IsEnabled = current.Kind != "boxSet" && (current.Kind != "series" || current.Episodes?.Any(x => x.Available) == true);
        }
        var lower = new DetailRegion(); Grid.SetRow(lower, 1);
        var playButton = new PlaybackProgressButton(() =>
        {
            if (media.IsSelectedUncollected(model.SelectedEpisode))
            {
                if (CanSearchMoviePilot() && !string.IsNullOrWhiteSpace(media.Title))
                    navigate(model.DemoMode ? "settings:MoviePilot" : "viewing:moviepilot:" + Uri.EscapeDataString(media.Title));
                return;
            }
            var captured = FindChild<EpisodePicker>(lower)?.CaptureSelectedLaunchOrigin()
                ?? FindChild<MovieCollectionRail>(lower)?.CaptureSelectedLaunchOrigin();
            play(media, WithMediaBackdropFallback(captured, media));
        });
        UpdatePlayButton(playButton, media);
        actions.Children.Add(playButton);
        var watched = new ToggleButton { Height = 36 };
        var updatingWatched = false;
        void ToggleMovieWatched(bool isWatched)
        {
            if (!model.DemoMode && markWatched is not null)
            {
                updatingWatched = true; watched.IsEnabled = false;
                markWatched(media, isWatched);
                return;
            }
            if (isWatched) model.Watched.Add(media.Id); else model.Watched.Remove(media.Id);
            model.SelectedMedia = media with { Progress = isWatched ? 100 : 0, Played = isWatched };
            navigate("detail");
        }
        watched.Click += (_, _) =>
        {
            var episode = media.Kind == "series" ? media.Episodes?.FirstOrDefault(x => x.Available && x.Number == model.SelectedEpisode) : null;
            var isWatched = watched.IsChecked == true;
            if (media.Kind == "series")
            {
                if (episode is null) { UpdateWatched(); return; }
                if (!model.DemoMode && markEpisodeWatched is not null)
                {
                    updatingWatched = true; watched.IsEnabled = false;
                    markEpisodeWatched(media, episode, isWatched);
                    return;
                }
                model.SelectedMedia = media with { Episodes = media.Episodes?.Select(x =>
                    x.Number == episode.Number ? x with { Progress = isWatched ? 100 : 0, Played = isWatched } : x).ToArray() };
                navigate("detail");
                return;
            }
            ToggleMovieWatched(isWatched);
        };

        void UpdateWatched()
        {
            if (media.IsUncollected)
            {
                watched.Visibility = Visibility.Collapsed;
                watched.IsEnabled = false;
                return;
            }
            watched.Visibility = Visibility.Visible;
            var episode = media.Kind == "series" ? media.Episodes?.FirstOrDefault(x => x.Available && x.Number == model.SelectedEpisode) : null;
            var isPlayed = media.SelectedIsPlayed(model.SelectedEpisode);
            watched.IsChecked = isPlayed;
            watched.Content = isPlayed ? "已观看" : "未观看";
            watched.IsEnabled = !updatingWatched && (media.Kind != "series" || episode is not null);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(watched, episode is null
                ? (string)watched.Content : $"第 {episode.Number} 集，{watched.Content}");
            ToolTipService.SetToolTip(watched, (isPlayed ? "标记为未观看" : "标记为已观看")
                + (episode is null ? "" : $" · 第 {episode.Number} 集"));
        }
        actions.Children.Add(watched);
        if (media.FileSourceId is not null && media.Kind is "movie" or "series")
            actions.Children.Add(Button("匹配 TMDB…", () => navigate("file-match")));
        content.Children.Add(actions);
        Grid.SetRow(content, 0);
        body.Children.Add(content);
        UIElement Picker()
        {
            if(media.Kind=="series")
            {
                return CreateEpisodePicker(media, false, () =>
                {
                    lower.UpdateKey(PickerKey(media));
                    UpdatePlayButton(playButton, media);
                    UpdateWatched();
                });
            }
            return media.Kind == "boxSet" ? Button($"合集内容 · {media.MemberCount ?? media.Members?.Length ?? 0} 项", () => navigate("detail-info"))
                : CreateMoviePicker(media, ToggleMovieWatched);
        }
        body.Children.Add(lower);layout.Children.Add(body);
        layout.Initialize(updated =>
        {
            media = updated;
            title.Text = media.Title;
            heading.Set(media.LogoArtwork, () =>
            {
                if (media.LogoArtwork.Length == 0) return title;
                var logo = Image(media.LogoPath, Stretch.Uniform, decodePixelWidth:220);
                logo.MaxWidth=220; logo.MaxHeight=72; logo.HorizontalAlignment=HorizontalAlignment.Left; return logo;
            });
            original.Text = media.OriginalTitle;
            original.Visibility = !string.IsNullOrWhiteSpace(media.OriginalTitle) && media.OriginalTitle != media.Title ? Visibility.Visible : Visibility.Collapsed;
            factsLabel.Text = Facts(); factsLabel.Visibility = factsLabel.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            tagRegion.Set((media.Category, media.CommunityRating, media.OfficialRating, media.FileSourceId), Tags);
            var summary = string.IsNullOrWhiteSpace(media.SeasonOverview) ? media.Description : media.SeasonOverview;
            synopsis.Set(summary, () => ExpandableSynopsis(summary, 2));
            warning.Visibility = media.DetailWarning is null ? Visibility.Collapsed : Visibility.Visible;
            warning.Set(media.DetailWarning ?? "", () =>
            {
                var panel = Stack(10); panel.Children.Add(Muted(media.DetailWarning ?? ""));
                panel.Children.Add(Button("重试", () => navigate("detail:retry"))); return panel;
            });
            lower.Set(PickerKey(media, featureFilm: media.Kind != "series"), Picker);
            updatingWatched = false;
            UpdatePlayButton(playButton, media);
            UpdateWatched();
        }, media);
        return layout;
    }
    public UIElement DetailInformation()
    {
        var media=model.SelectedMedia;var page=Stack(26);
        var synopsis = new DetailRegion();
        void UpdateSynopsis()
        {
            var summary = media.Episodes?.FirstOrDefault(x => x.Number == model.SelectedEpisode)?.Overview is { Length: > 0 } overview ? overview : media.SeasonOverview is { Length: > 0 } seasonOverview ? seasonOverview : media.Description;
            synopsis.Set(summary, () => ExpandableSynopsis(summary, 4));
        }
        UpdateSynopsis(); page.Children.Add(synopsis);
        var fileInfo = new DetailRegion();
        void UpdateFileInfo() => fileInfo.Set((model.DemoMode, media.FileSourceId, media.Kind == "series" ? media.Episodes?.FirstOrDefault(x => x.Number == model.SelectedEpisode)?.MediaId : media.Id, model.DemoMode ? media.DurationSeconds : 0), () => MediaInformation(media));
        var picker = new DetailRegion();
        if(media.Kind=="series")
        {
            page.Children.Add(picker);
        }
        var moviePicker = new DetailRegion();
        if (media.Kind == "movie") page.Children.Add(moviePicker);
        var chapterRegion = new DetailRegion();
        if (media.Kind == "movie") page.Children.Add(chapterRegion);
        CancellationTokenSource? chapterLoad = null;
        var chapterOwner = "";
        void LoadChapters(DemoMedia current)
        {
            chapterLoad?.Cancel(); chapterLoad?.Dispose(); chapterLoad = null;
            chapterOwner = current.Id;
            chapterRegion.Visibility = Visibility.Collapsed;
            if (App.DemoMode || current.IsUncollected || current.Kind != "movie" || current.SourceUri is not null
                || current.FileSourceId is not null || App.Core?.Server is not { } server) return;
            var request = new CancellationTokenSource();
            chapterLoad = request;
            var token = request.Token;
            _ = Run();
            async Task Run()
            {
                try
                {
                    var chapters = await PlaybackChapters.LoadAsync(server, current.Id, token);
                    if (token.IsCancellationRequested || chapterOwner != current.Id) return;
                    if (chapters.Length == 0) { chapterRegion.Visibility = Visibility.Collapsed; return; }
                    chapterRegion.Set(new DetailSequence<PlaybackChapter>(chapters), () => ChapterRail(current, chapters, server));
                    chapterRegion.Visibility = Visibility.Visible;
                }
                catch (OperationCanceledException) { }
                catch (Exception ex)
                {
                    if (!token.IsCancellationRequested && chapterOwner == current.Id)
                    {
                        AppDiagnostics.Write("debug", "详情章节加载失败：" + ex.Message);
                        chapterRegion.Visibility = Visibility.Collapsed;
                    }
                }
            }
        }
        var association = new DetailRegion();
        if(!model.DemoMode && model.BangumiEnabled && media.Kind=="series") page.Children.Add(association);
        if(model.DemoMode&&model.BangumiEnabled&&media.Kind=="series")
        {
            page.Children.Add(Text("Bangumi   "+media.Title,16,true));var chapters=Row(6);
            for(var i=1;i<=12;i++){var n=i;var text=Stack(2);text.Children.Add(Text(n.ToString("00"),12,true));text.Children.Add(Muted(n<=6?"看过":"未看",10));var button=Button("",()=>{model.SelectedEpisode=n;navigate("detail-info");});button.Content=text;button.Padding=new Thickness(12,6,12,6);button.IsEnabled=n<8;chapters.Children.Add(button);}page.Children.Add(new HorizontalMediaRail(chapters, "Bangumi 章节", 0));
            page.Children.Add(Muted("其他",12));var extras=Row(6);foreach(var label in new[]{"OP 01","ED 01","ED 02"})extras.Children.Add(Button(label+"\n未看",()=>{}));page.Children.Add(extras);
        }
        if(model.MoviePilotEnabled){page.Children.Add(Text("MoviePilot",16,true));var stack=Stack(5);stack.Children.Add(Text("搜索站点资源并下载",13,true));stack.Children.Add(Muted("按标题搜、可选站点；下载完成后 MoviePilot 自动整理入库，稍后出现在媒体库",11));var action=Button("",()=>navigate(model.DemoMode ? "settings:MoviePilot" : "viewing:moviepilot:" + Uri.EscapeDataString(media.Title)));action.Content=stack;action.HorizontalAlignment=HorizontalAlignment.Stretch;action.HorizontalContentAlignment=HorizontalAlignment.Stretch;page.Children.Add(action);}
        var castRegion = new DetailRegion(); page.Children.Add(castRegion);
        UIElement Cast()
        {
            var section = Stack(26); section.Children.Add(Text("演员",16,true));var cast=Row(22);
            foreach (var person in media.Cast ?? [])
            {
                var tile = Stack(6); tile.Width = 110;
                var portrait = new Grid { Background = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)) };
                if (person.Artwork.Length > 0) portrait.Children.Add(Image(DemoMedia.AssetPath(person.Artwork), decodePixelWidth: 100));
                tile.Children.Add(new Border
                {
                    Child = portrait, Width = 100, Height = 100, CornerRadius = new CornerRadius(50),
                    HorizontalAlignment = HorizontalAlignment.Left
                });
                tile.Children.Add(Text(person.Name, 12, true));
                var role = Muted(person.Role, 10); role.MaxLines = 2; tile.Children.Add(role);
                cast.Children.Add(tile);
            }
            section.Children.Add(new HorizontalMediaRail(cast, "演员")); return section;
        }
        page.Children.Add(fileInfo);
        var members = new DetailRegion(); if (media.Kind == "boxSet") page.Children.Add(members);
        var stillsRegion = new DetailRegion(); page.Children.Add(stillsRegion);
        var similarRegion = new DetailRegion(); page.Children.Add(similarRegion);
        var scroll=pageLayout.Scroll(page, new Thickness(52,20,52,48));
        var layout = new DetailPageView(media.Id, media.Kind) { Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        layout.Children.Add(scroll);
        DetailPageWheelNavigation.Attach(layout, () => navigate("detail"), scroll);
        layout.Initialize(updated =>
        {
            media = updated;
            if (media.Kind == "series") picker.Set(PickerKey(media), () => CreateEpisodePicker(media, true, () => { picker.UpdateKey(PickerKey(media)); UpdateSynopsis(); UpdateFileInfo(); }));
            if (media.Kind == "movie")
            {
                moviePicker.Set(PickerKey(media, true), () => CreateMoviePicker(media, isWatched =>
                {
                    if (!model.DemoMode && markWatched is not null) { markWatched(media, isWatched); return; }
                    if (isWatched) model.Watched.Add(media.Id); else model.Watched.Remove(media.Id);
                    model.SelectedMedia = model.SelectedMedia with { Progress = isWatched ? 100 : 0, Played = isWatched };
                    navigate("detail-info");
                }, expanded: true));
                if (chapterOwner != media.Id) LoadChapters(media);
            }
            UpdateSynopsis();
            UpdateFileInfo();
            if (!model.DemoMode && model.BangumiEnabled && media.Kind == "series")
                association.Set((media.SeriesId, media.TmdbId, media.SeasonNumber), () => new IntegrationPages(pageLayout, navigate, open).MediaAssociation(media));
            castRegion.Visibility = media.Cast is { Length: > 0 } ? Visibility.Visible : Visibility.Collapsed;
            if (media.Cast is { Length: > 0 }) castRegion.Set(new DetailSequence<DemoPerson>(media.Cast), Cast);
            if (media.Kind == "boxSet") members.Set((media.MemberCount, CardKeys(media.Members ?? [])), () => CollectionMembers(media));
            var stills = (media.Stills ?? []).Where(url => !string.IsNullOrWhiteSpace(url)).Distinct(StringComparer.Ordinal).ToArray();
            stillsRegion.Visibility = stills.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            if (stills.Length > 0) stillsRegion.Set(new DetailSequence<string>(stills), () => StillsRail(stills));
            var recommendations = (model.DemoMode ? model.Catalog.Where(x=>x.Id!=media.Id).Take(8) : media.Similar ?? []).ToArray();
            similarRegion.Visibility = recommendations.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            if (recommendations.Length > 0) similarRegion.Set(CardKeys(recommendations), () =>
            {
                var section = Stack(26); section.Children.Add(Text("类似推荐",16,true)); var similar=Row(16);
                foreach(var item in recommendations) similar.Children.Add(MediaCard(item,open,150));
                section.Children.Add(new HorizontalMediaRail(similar, "类似推荐")); return section;
            });
        }, media);
        return layout;
    }

    private object PickerKey(DemoMedia media, bool featureFilm = false) => featureFilm
        ? (object)(media.Title, media.StillPath, media.Backdrop, media.Description, media.Progress, media.Played, media.DurationSeconds, media.MemberCount, MovieCollectionKey(media))
        : (media.SelectedSeasonId, model.SelectedEpisode, new DetailSequence<DemoSeason>(media.Seasons ?? []), new DetailSequence<DemoEpisode>(media.Episodes ?? []),
            model.EpisodesDescending, model.EpisodesLoading, model.EpisodeError);

    private static string MovieCollectionKey(DemoMedia media) => media.MovieCollection is not { Length: > 0 } entries ? ""
        : string.Join("\u001e", entries.Select(entry =>
            $"{entry.TmdbId}|{entry.Title}|{entry.Overview}|{entry.Year}|{entry.Artwork}|{entry.Rating}|{entry.Item?.Id}|{entry.Item?.Progress}|{entry.Item?.Played}"));

    private static DetailSequence<(string, string, string, string)> CardKeys(IEnumerable<DemoMedia> items) =>
        new(items.Select(x => (x.Id, x.Title, x.Subtitle, x.PosterPath)));
    public UIElement Viewing()
    {
        if (!model.DemoMode)
        {
            var local = Stack(26); local.Margin = new Thickness(52,20,52,32);
            local.Children.Add(Text("观看记录", 20, true));
            foreach (var media in model.Catalog) local.Children.Add(ViewingRow(media));
            if (model.Catalog.Count == 0) local.Children.Add(Muted("打开本地文件或直连链接后，观看记录会显示在这里。"));
            return pageLayout.Scroll(local);
        }
        var page=Stack(26);page.MaxWidth=1000;page.HorizontalAlignment=HorizontalAlignment.Center;
        var profile=Row(14);var avatar=Image(Path.Combine(AppContext.BaseDirectory,"Assets","Demo","avatar.jpg"),decodePixelWidth:44);avatar.Width=44;avatar.Height=44;profile.Children.Add(new Border{Child=avatar,CornerRadius=new CornerRadius(22)});var identity=Stack(4);identity.Children.Add(Text("橘木苏",20,true));identity.Children.Add(Muted("jumusu · Jellyfin 12.1.0 · 片单与追更",11));profile.Children.Add(identity);page.Children.Add(profile);
        if(model.BangumiEnabled)
        {
            var calendar=Stack(12);calendar.Children.Add(Text("番剧放送",14,true));calendar.Children.Add(Muted("在看 · 媒体库已有 · 按更新时间排序",11));
            var days=new Grid{ColumnSpacing=4};for(var i=0;i<7;i++){days.ColumnDefinitions.Add(new ColumnDefinition());var day=Button(new[]{"一","二","三","四","五","六","日"}[i],()=>{});day.HorizontalAlignment=HorizontalAlignment.Stretch;Grid.SetColumn(day,i);days.Children.Add(day);}calendar.Children.Add(days);calendar.Children.Add(Muted("这一天没有在看且媒体库已有的更新番剧",12));calendar.Children.Add(Muted("预计放送时间 · 本地时区 · bangumi-data",10));page.Children.Add(calendar);
        }
        page.Children.Add(Text("观看记录",14,true));
        var history=new Grid{ColumnSpacing=20};history.ColumnDefinitions.Add(new ColumnDefinition());history.ColumnDefinitions.Add(new ColumnDefinition());
        var today=Stack(12);today.Children.Add(Muted("今天                                        11月15日",11));today.Children.Add(Text("0.4 分钟",30,true));today.Children.Add(Muted("App 实播 0.4 分钟",11));today.Children.Add(Muted("已看 0 部电影 · 已看 0 集剧",11));today.Children.Add(Muted("另有 1 条 App 播放片段",11));history.Children.Add(Panel(today));
        var activity=Stack(12);activity.Children.Add(Text("观看活跃度                                      近 15 周",12));var cells=new Grid{ColumnSpacing=3,RowSpacing=3};for(var c=0;c<15;c++)cells.ColumnDefinitions.Add(new ColumnDefinition());for(var r=0;r<7;r++)cells.RowDefinitions.Add(new RowDefinition());for(var c=0;c<15;c++)for(var r=0;r<7;r++){var cell=new Border{Height=12,CornerRadius=new CornerRadius(2),Background=new SolidColorBrush(c<10?Color.FromArgb(25,150,150,150):Color.FromArgb((byte)(55+(c*11+r*23)%150),236,166,70))};Grid.SetColumn(cell,c);Grid.SetRow(cell,r);cells.Children.Add(cell);}activity.Children.Add(cells);activity.Children.Add(Muted("点击日期查看当天统计                    少 ▪ ▪ ▪ 多",10));var panel=Panel(activity);Grid.SetColumn(panel,1);history.Children.Add(panel);page.Children.Add(history);
        if(model.BangumiEnabled){var tiles=Row(16);tiles.Children.Add(Panel(Text("20   待看",22,true)));tiles.Children.Add(Panel(Text("8   在看",22,true)));page.Children.Add(tiles);}
        var month=Stack(14);month.Children.Add(Text("本月观看                       ‹  2026年11月  ›",14,true));month.Children.Add(Text("5.8 小时",26,true));month.Children.Add(Muted("已看 0 部电影 · 15 集剧 · 11 条播放片段",11));var bars=Row(8);for(var i=0;i<30;i++)bars.Children.Add(new Border{Width=14,Height=i<15?8+(i*29%100):3,VerticalAlignment=VerticalAlignment.Bottom,Background=Accent});month.Children.Add(bars);page.Children.Add(Panel(month));
        var recent=Stack(14);recent.Children.Add(Text("最近观看",14,true));foreach(var media in DemoCatalog.ResumeItems)recent.Children.Add(ViewingRow(media));page.Children.Add(Panel(recent));
        var counts=Row(16);if(model.BangumiEnabled)counts.Children.Add(Panel(Text("看过动画     421",16,true)));if(model.MoviePilotEnabled)counts.Children.Add(Panel(Text("资源订阅     6",16,true)));page.Children.Add(counts);
        var resume=Stack(14);resume.Children.Add(Text("继续观看",14,true));foreach(var media in DemoCatalog.ResumeItems)resume.Children.Add(ViewingRow(media));page.Children.Add(Panel(resume));
        if(model.MoviePilotEnabled){var downloads=Row(22);var subscriptions=Stack(14);subscriptions.Width=440;subscriptions.Children.Add(Text("订阅追更",14,true));subscriptions.Children.Add(Muted("6 部订阅                                        已知缺 52 集",11));foreach(var media in DemoCatalog.ResumeItems)subscriptions.Children.Add(ViewingRow(media));downloads.Children.Add(Panel(subscriptions));var tasks=Stack(12);tasks.Children.Add(Text("下载任务",14,true));tasks.Children.Add(Text("乱马½                                    0%",12));tasks.Children.Add(Muted("downloading · 0 B/s",11));downloads.Children.Add(Panel(tasks));page.Children.Add(Horizontal(downloads));}
        return pageLayout.Scroll(page);
    }
    private UIElement ViewingRow(DemoMedia media)
    {
        var row=Row(12);var poster=Image(media.PosterPath,decodePixelWidth:46);poster.Width=46;poster.Height=64;row.Children.Add(poster);var labels=Stack(5);labels.Children.Add(Text(media.OriginalTitle,13,true));labels.Children.Add(Muted(media.EpisodeLabel??media.Subtitle,11));labels.Children.Add(new ProgressBar{Value=media.Progress,Width=120,Height=2});row.Children.Add(labels);var button=Button("",()=>open(media));button.Content=row;button.Background=new SolidColorBrush(Microsoft.UI.Colors.Transparent);button.BorderThickness=new Thickness(0);return button;
    }
    public UIElement Settings()=>new DemoSettings(model,pageLayout,navigate,themeChanged).Hub();
    public UIElement SettingsSubpage(string name)=>new DemoSettings(model,pageLayout,navigate,themeChanged).Subpage(name);

    private bool CanInspectUncollected() =>
        !model.DemoMode && App.Core?.Tmdb.Settings.Current.Configured == true;

    private UIElement CreateMoviePicker(DemoMedia media, Action<bool> toggleWatched, bool expanded = false)
    {
        if (media.MovieCollection is { Length: > 1 })
            return new MovieCollectionRail(media, expanded, open, play, allowUncollectedSelection: CanInspectUncollected());
        var heading = Text("选集", 14, true);
        heading.TextWrapping = TextWrapping.NoWrap;
        heading.VerticalAlignment = VerticalAlignment.Center;
        heading.Margin = new Thickness(0, 0, 6, 0);
        var artwork = media.StillArtwork.Length > 0 ? media.StillPath
            : media.BackdropArtwork.Length > 0 ? media.Backdrop
            : media.StillPath;
        var feature = new DemoEpisode(1, media.Title, artwork, !media.IsUncollected, media.IsUncollected ? null : media.Id, 1,
            media.PlaybackProgress(1, model.DemoMode), media.DurationSeconds, media.IsPlayed, media.Description);
        return new EpisodePicker(heading, [feature], 1, static _ => { }, (_, origin) => { if (!media.IsUncollected) play(model.SelectedMedia, WithMediaBackdropFallback(origin, model.SelectedMedia)); },
            (_, isWatched) => { if (!media.IsUncollected) toggleWatched(isWatched); }, expanded: expanded, featureFilm: true,
            allowUnavailableSelection: media.IsUncollected);
    }

    private UIElement CreateEpisodePicker(DemoMedia media, bool expanded, Action? changed = null)
    {
        var episodes = media.Episodes ?? [];
        if (model.DemoMode && episodes.Length > 0 && episodes.Min(x => x.Number) == 1 && episodes.Max(x => x.Number) <= 12)
            episodes = Enumerable.Range(1, 12).Select(n => episodes.FirstOrDefault(x => x.Number == n)
                ?? new DemoEpisode(n, "未入库", "", false)).ToArray();
        if (episodes.Length == 0)
        {
            var empty = Stack(12); empty.Children.Add(SeasonSelector(media));
            if (model.EpisodesLoading) empty.Children.Add(new ProgressBar { IsIndeterminate = true });
            empty.Children.Add(Muted(model.EpisodeError ?? "本季暂无已入库分集"));
            if (model.EpisodeError is not null) empty.Children.Add(Button("重试加载分集", () => retrySeason?.Invoke())); return empty;
        }
        var block = Stack(10);
        if (model.EpisodesLoading) block.Children.Add(new ProgressBar { IsIndeterminate = true });
        if (model.EpisodeError is { } failure) { block.Children.Add(Muted(failure)); block.Children.Add(Button("重试加载分集", () => retrySeason?.Invoke())); }
        var controls = Row(8); controls.Children.Add(SeasonSelector(media));
        var orderLabel = model.EpisodesDescending ? "倒序" : "正序";
        var orderContent = Row(6);
        var orderText = Text(orderLabel, 13); orderText.TextWrapping = TextWrapping.NoWrap; orderText.VerticalAlignment = VerticalAlignment.Center;
        orderContent.Children.Add(orderText);
        orderContent.Children.Add(new FontIcon { Glyph = model.EpisodesDescending ? "\uE70D" : "\uE70E", FontSize = 10, VerticalAlignment = VerticalAlignment.Center });
        var orderButton = Button("", () => { model.EpisodesDescending = !model.EpisodesDescending; model.SaveHomeSections(); navigate(model.Route); });
        orderButton.Content = orderContent;
        orderButton.Height = orderButton.MinHeight = EpisodePicker.SelectorHeight;
        orderButton.Padding = new Thickness(12, 0, 12, 0);
        orderButton.VerticalAlignment = VerticalAlignment.Top;
        orderButton.HorizontalContentAlignment = HorizontalAlignment.Center;
        orderButton.VerticalContentAlignment = VerticalAlignment.Center;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(orderButton, "分集排序：" + orderLabel);
        ToolTipService.SetToolTip(orderButton, model.EpisodesDescending ? "切换为正序" : "切换为倒序");
        controls.Children.Add(orderButton);
        var ordered = (model.EpisodesDescending ? episodes.OrderByDescending(x => x.Number) : episodes.OrderBy(x => x.Number)).ToArray();
        var host = new ContentControl();
        var chunkIndex = Math.Max(0, Array.FindIndex(ordered, x => x.Number == model.SelectedEpisode)) / 30;
        void RenderChunk(int index)
        {
        var allowUnavailable = CanInspectUncollected();
        host.Content = new EpisodePicker(controls, ordered.Skip(index * 30).Take(30).ToArray(), model.SelectedEpisode,
            episode => { model.SelectedEpisode = episode.Number; changed?.Invoke(); },
            (episode, origin) => { if (!episode.Available) return; model.SelectedEpisode = episode.Number; play(model.SelectedMedia, WithMediaBackdropFallback(origin, model.SelectedMedia)); },
            (episode, watched) =>
            {
                if (!episode.Available) return;
                if (!model.DemoMode && markEpisodeWatched is not null) { markEpisodeWatched(model.SelectedMedia, episode, watched); return; }
                model.SelectedMedia = model.SelectedMedia with { Episodes = model.SelectedMedia.Episodes?.Select(x =>
                    x.Number == episode.Number ? x with { Progress = watched ? 100 : 0, Played = watched } : x).ToArray() };
                navigate(model.Route);
            }, expanded, allowUnavailableSelection: allowUnavailable);
        }
        if (ordered.Length > 30)
        {
            var ranges = ordered.Chunk(30).Select(x => $"{x[0].Number}–{x[^1].Number}").ToArray();
            var chunks = new ComboBox { Header = "分集范围", ItemsSource = ranges, SelectedIndex = chunkIndex, MinWidth = 140 };
            chunks.SelectionChanged += (_, _) => { if (host.Content is EpisodePicker previous) previous.DetachSeasonSelector(controls); RenderChunk(chunks.SelectedIndex); };
            block.Children.Add(chunks);
        }
        RenderChunk(chunkIndex); block.Children.Add(host); return block;
    }

    private UIElement SeasonSelector(DemoMedia media)
    {
        var seasons = media.Seasons is { Length: > 0 } choices ? choices : new[] { new DemoSeason("demo-season-1", "第 1 季", 1) };
        var combo = new ComboBox
        {
            ItemsSource = seasons, DisplayMemberPath = "Title",
            SelectedItem = seasons.FirstOrDefault(x => x.Id == media.SelectedSeasonId) ?? seasons[0], MinWidth = 110,
            Height = EpisodePicker.SelectorHeight, MinHeight = EpisodePicker.SelectorHeight,
            VerticalAlignment = VerticalAlignment.Top, VerticalContentAlignment = VerticalAlignment.Center
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(combo, "选择季");
        if (model.DemoMode || media.Seasons is not { Length: > 0 }) return combo;
        combo.SelectionChanged += (_, _) => { if (combo.SelectedItem is DemoSeason selected && selected.Id != media.SelectedSeasonId) navigate("season:" + selected.Id); };
        return combo;
    }

    private static Grid Header(string title)
    {
        var grid = new Grid { ColumnSpacing = 20 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var text = Stack(7);
        text.Children.Add(Text(title, 22, true));
        grid.Children.Add(text); return grid;
    }
    private static void AddHeaderAction(Grid header, FrameworkElement action)
    {
        Grid.SetColumn(action, 1); action.VerticalAlignment = VerticalAlignment.Center; header.Children.Add(action);
    }
    private UIElement Section(string title, string subtitle, IEnumerable<DemoMedia> items)
    {
        var section = Stack(14); var heading = Row(14);
        heading.Children.Add(Text(title, 22, true)); var caption = Muted(subtitle); caption.VerticalAlignment = VerticalAlignment.Center; heading.Children.Add(caption);
        section.Children.Add(heading);
        var cards = Row(18); foreach (var media in items) cards.Children.Add(MediaCard(media, open));
        section.Children.Add(Horizontal(cards)); return section;
    }
    private UIElement StillSection(string title, IEnumerable<DemoMedia> items, bool resume, bool showProgress = true)
    {
        var section = Stack(28); section.Children.Add(Text(title, 14, true));
        var cards = Row(22);
        foreach (var media in items) cards.Children.Add(StillCard(media, open, play, resume, showProgress));
        section.Children.Add(new HorizontalMediaRail(cards, title)); return section;
    }
    private Border Integration(string title, string subtitle, string description, string action)
    {
        var stack = Stack(10); stack.Children.Add(Text(title + "  /  " + subtitle, 20, true)); stack.Children.Add(Muted(description));
        stack.Children.Add(Button(action, () => navigate("settings"))); return Panel(stack);
    }
    private static Border SettingsRow(string title, string description, UIElement control)
    {
        var grid = new Grid { ColumnSpacing = 24 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var labels = Stack(5); labels.Children.Add(Text(title, 16, true)); labels.Children.Add(Muted(description));
        grid.Children.Add(labels); Grid.SetColumn((FrameworkElement)control, 1); ((FrameworkElement)control).VerticalAlignment = VerticalAlignment.Center;
        grid.Children.Add(control); return Panel(grid, new Thickness(22, 18, 22, 18));
    }
    private static PlaybackLaunchOrigin WithMediaBackdropFallback(PlaybackLaunchOrigin? origin, DemoMedia media) =>
        origin is { HasArtwork: true }
            ? origin
            : PlaybackLaunchOrigin.ForBackdrop(FirstNonEmpty(media.Backdrop, media.StillPath));

    private static ComboBox Combo(string[] options, string selected) => new() { ItemsSource = options, SelectedItem = selected, MinWidth = 120 };
    private static ScrollViewer Horizontal(UIElement content) => new() { Content = content, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
        VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, HorizontalScrollMode = ScrollMode.Enabled, VerticalScrollMode = ScrollMode.Disabled };
}
