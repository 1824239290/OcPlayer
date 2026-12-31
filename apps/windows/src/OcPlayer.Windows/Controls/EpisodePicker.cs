using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;
using static OcPlayer.Windows.Controls.DemoUi;
using Windows.UI;

namespace OcPlayer.Windows.Controls;

// Native single-selection lists share one selection without rebuilding the page.
internal sealed class EpisodePicker : StackPanel
{
    internal const double SelectorHeight = 36;
    private static readonly ItemsPanelTemplate HorizontalListPanelTemplate = (ItemsPanelTemplate)XamlReader.Load("""
        <ItemsPanelTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
            <StackPanel Orientation="Horizontal" />
        </ItemsPanelTemplate>
        """);
    private readonly Grid _header = new() { ColumnSpacing = 6, Height = SelectorHeight };
    private readonly ListView _numbers = CreateList("集号");
    private readonly ListView _cards = CreateList("分集");
    private readonly StackPanel _captions = Row(0);
    private readonly HorizontalMediaRail _numberRail;
    private readonly HorizontalMediaRail _cardRail;
    private bool _selecting;
    private ListViewItem? _selectedCard;
    private readonly Dictionary<ListViewItem, (Border Frame, Image? Artwork, string ArtworkPath)> _cardAnchors = [];

    public EpisodePicker(UIElement seasonSelector, DemoEpisode[] episodes, int selectedNumber,
        Action<DemoEpisode> select, Action<DemoEpisode, PlaybackLaunchOrigin?> play, Action<DemoEpisode, bool> markWatched,
        bool expanded = false, bool featureFilm = false, bool allowUnavailableSelection = false)
    {
        Spacing = expanded ? 16 : 10;
        _header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _header.Children.Add(seasonSelector);
        _numbers.Height = SelectorHeight;
        _numbers.MinHeight = SelectorHeight;
        _numbers.VerticalAlignment = VerticalAlignment.Top;
        _numberRail = new HorizontalMediaRail(_numbers, "集号", 0, hoverPadding: false);
        _numberRail.Height = SelectorHeight;
        _numberRail.VerticalAlignment = VerticalAlignment.Top;
        Grid.SetColumn(_numberRail, 1);
        _header.Children.Add(_numberRail);
        Children.Add(_header);
        if (featureFilm) AutomationProperties.SetName(_cards, "正片");
        _captions.HorizontalAlignment = HorizontalAlignment.Left;
        var cardRows = new Grid { RowSpacing = expanded ? 7 : 4 };
        cardRows.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        cardRows.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        cardRows.Children.Add(_cards);
        Grid.SetRow(_captions, 1);
        cardRows.Children.Add(_captions);
        _cardRail = new HorizontalMediaRail(cardRows, featureFilm ? "正片" : "分集", expanded ? 48 : 24);
        Children.Add(_cardRail);

        var width = expanded ? 210d : 160d;
        foreach (var episode in episodes)
        {
            var episodeLabel = featureFilm ? "正片" : $"第 {episode.Number} 集";
            var label = Text(episode.Number.ToString(), 13);
            label.TextWrapping = TextWrapping.NoWrap;
            label.TextAlignment = TextAlignment.Center;
            label.HorizontalAlignment = HorizontalAlignment.Center;
            label.VerticalAlignment = VerticalAlignment.Center;
            if (episode.IsPlayed)
            {
                label.Style = (Style)Application.Current.Resources["MutedTextStyle"];
                label.FontSize = 13;
            }
            var numberWidth = Math.Max(32, episode.Number.ToString().Length * 8 + 20);
            var numberContent = new Grid { MinWidth = numberWidth, Height = SelectorHeight };
            numberContent.Children.Add(new Border
            {
                Child = label, Padding = new Thickness(6, 0, 6, 0), CornerRadius = new CornerRadius(6),
                Style = (Style)Application.Current.Resources["EpisodeNumberCardStyle"]
            });
            if (episode.IsPlayed)
            {
                numberContent.Children.Add(new FontIcon
                {
                    Glyph = "\uE73E", FontSize = 8, Style = (Style)Application.Current.Resources["MutedIconStyle"],
                    HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top,
                    Margin = new Thickness(0, 3, 3, 0), IsHitTestVisible = false
                });
            }
            var selectable = episode.Available || allowUnavailableSelection;
            var number = new ListViewItem
            {
                Content = numberContent, Tag = episode,
                MinWidth = 32, MinHeight = SelectorHeight, Height = SelectorHeight, Padding = new Thickness(0),
                BorderThickness = new Thickness(0),
                Margin = new Thickness(0, 0, 6, 0), CornerRadius = new CornerRadius(6),
                IsEnabled = selectable, HorizontalContentAlignment = HorizontalAlignment.Center,
                VerticalContentAlignment = VerticalAlignment.Stretch
            };
            AutomationProperties.SetName(number, $"{episodeLabel}，{episode.WatchStatus}");
            ToolTipService.SetToolTip(number, $"{episodeLabel} · {episode.WatchStatus}");
            var watchedMenu = new MenuFlyout();
            var watchedAction = new MenuFlyoutItem
            {
                Text = episode.IsPlayed ? "标记为未观看" : "标记为已观看",
                Icon = new FontIcon { Glyph = episode.IsPlayed ? "\uE711" : "\uE73E" },
                IsEnabled = episode.Available
            };
            watchedAction.Click += (_, _) => markWatched(episode, !episode.IsPlayed);
            watchedMenu.Items.Add(watchedAction);
            number.ContextFlyout = watchedMenu;
            _numbers.Items.Add(number);

            var frame = new Grid { Height = width * 9 / 16, Style = (Style)Application.Current.Resources["EpisodeThumbnailFrameStyle"] };
            Image? thumbnailImage = null;
            var artworkPath = episode.Artwork.Length > 0 ? DemoMedia.AssetPath(episode.Artwork) : "";
            if (artworkPath.Length > 0)
            {
                thumbnailImage = Image(artworkPath, decodePixelWidth: (int)Math.Ceiling(width));
                thumbnailImage.Opacity = episode.IsPlayed ? .55 : 1;
                frame.Children.Add(thumbnailImage);
            }
            if (!episode.Available)
            {
                var badgeText = DateTime.TryParse(episode.AirDate, out var airDate) && airDate.Date > DateTime.Today ? "未播出" : "未入库";
                frame.Children.Add(new Border
                {
                    Background = new SolidColorBrush(Color.FromArgb(155, 0, 0, 0)),
                    CornerRadius = new CornerRadius(4), Padding = new Thickness(5, 2, 5, 2),
                    Margin = new Thickness(6), HorizontalAlignment = HorizontalAlignment.Left,
                    VerticalAlignment = VerticalAlignment.Top,
                    Child = new TextBlock
                    {
                        Text = badgeText, FontSize = 11, FontWeight = FontWeights.SemiBold,
                        Foreground = new SolidColorBrush(Colors.White)
                    }
                });
            }
            else if (episode.IsPlayed)
            {
                var watched = new Border
                {
                    Child = new FontIcon { Glyph = "\uE73E", FontSize = 12 },
                    Style = (Style)Application.Current.Resources["EpisodeWatchedBadgeStyle"],
                    Margin = new Thickness(6), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top
                };
                frame.Children.Add(watched);
            }
            else if (episode.Progress > 0) frame.Children.Add(Progress(episode.Progress, width));
            var cardFrame = new Border { Child = frame, CornerRadius = new CornerRadius(8) };
            var card = new ListViewItem
            {
                Content = cardFrame,
                Tag = episode, Width = width + 8, Padding = new Thickness(4),
                Margin = new Thickness(0, 0, 6, 0), CornerRadius = new CornerRadius(10),
                IsEnabled = selectable, HorizontalContentAlignment = HorizontalAlignment.Stretch
            };
            _cardAnchors[card] = (cardFrame, thumbnailImage, artworkPath);
            AutomationProperties.SetName(card, $"{episodeLabel}，{episode.Title}，{episode.WatchStatus}");
            HoverScaleEffect.Attach(card, () => card.IsSelected);
            var cardTooltip = featureFilm
                ? $"正片 · {episode.Title} · {episode.WatchStatus}（双击播放）" + (string.IsNullOrWhiteSpace(episode.Overview) ? "" : $"\n{episode.Overview}")
                : $"{episodeLabel} · {episode.Title} · {episode.WatchStatus}\n{episode.Overview}";
            ToolTipService.SetToolTip(card, cardTooltip);
            card.DoubleTapped += (_, args) => { if (episode.Available) { Choose(episode); play(episode, CaptureCardOrigin(card)); args.Handled = true; } };
            _cards.Items.Add(card);

            // The image and caption share the same rail but only the image is
            // inside the native list item, keeping its indicator in that row.
            var caption = Text(featureFilm ? $"正片 · {episode.Title}" : $"{episodeLabel} {episode.Title}", 11);
            caption.MaxLines = expanded ? 2 : 1;
            caption.TextTrimming = TextTrimming.CharacterEllipsis;
            if (episode.IsPlayed)
            {
                caption.Style = (Style)Application.Current.Resources["MutedTextStyle"];
                caption.FontSize = 11;
            }
            var captionBox = new Border
            {
                Child = caption, Width = width + 8, Padding = new Thickness(4, 0, 4, 0),
                Margin = new Thickness(0, 0, 6, 0), Background = new SolidColorBrush(Colors.Transparent),
                Opacity = episode.Available ? 1 : allowUnavailableSelection ? .72 : .36
            };
            captionBox.Tapped += (_, _) => { if (selectable) Choose(episode); };
            captionBox.DoubleTapped += (_, args) => { if (episode.Available) { Choose(episode); play(episode, CaptureCardOrigin(card)); args.Handled = true; } };
            ToolTipService.SetToolTip(captionBox, featureFilm
                ? $"正片 · {episode.Title} · {episode.WatchStatus}（双击播放）"
                : $"{episodeLabel} · {episode.Title} · {episode.WatchStatus}");
            _captions.Children.Add(captionBox);
        }

        _numbers.SelectionChanged += (_, _) => SelectionChanged(_numbers);
        _cards.SelectionChanged += (_, _) => SelectionChanged(_cards);
        var initial = episodes.FirstOrDefault(x => (x.Available || allowUnavailableSelection) && x.Number == selectedNumber)
            ?? episodes.FirstOrDefault(x => x.Available)
            ?? (allowUnavailableSelection ? episodes.FirstOrDefault() : null);
        if (initial is not null) Choose(initial);
        Loaded += (_, _) => DispatcherQueue.TryEnqueue(RevealSelection);

        void SelectionChanged(ListView list)
        {
            if (!_selecting && list.SelectedItem is ListViewItem { Tag: DemoEpisode episode }) Choose(episode);
        }

        void Choose(DemoEpisode episode)
        {
            _selecting = true;
            _numbers.SelectedItem = _numbers.Items.Cast<ListViewItem>().First(x => ReferenceEquals(x.Tag, episode));
            var selectedCard = _cards.Items.Cast<ListViewItem>().First(x => ReferenceEquals(x.Tag, episode));
            _cards.SelectedItem = selectedCard;
            _selecting = false;
            if (_selectedCard is not null) HoverScaleEffect.Refresh(_selectedCard);
            _selectedCard = selectedCard;
            HoverScaleEffect.Refresh(selectedCard);
            select(episode);
            RevealSelection();
        }
    }

    internal PlaybackLaunchOrigin? CaptureSelectedLaunchOrigin() =>
        _selectedCard is { } selected ? CaptureCardOrigin(selected) : null;

    private PlaybackLaunchOrigin? CaptureCardOrigin(ListViewItem item) =>
        _cardAnchors.TryGetValue(item, out var anchor)
            ? PlaybackLaunchCapture.FromElement(anchor.Frame, 8, anchor.ArtworkPath, anchor.Artwork?.Source)
            : null;

    private void RevealSelection()
    {
        if (_numbers.SelectedItem is ListViewItem number) _numberRail.Reveal(number);
        if (_cards.SelectedItem is ListViewItem card) _cardRail.Reveal(card);
    }
    public void DetachSeasonSelector(UIElement selector)
    {
        if (!_header.Children.Remove(selector) && selector is FrameworkElement { Parent: Panel parent })
            parent.Children.Remove(selector);
    }

    private static ProgressBar Progress(double value, double width) => new()
    {
        Value = value, Width = width, Height = 4, MinHeight = 4, VerticalAlignment = VerticalAlignment.Bottom,
        Foreground = Resource("AccentFillColorDefaultBrush"), Background = Resource("SolidBackgroundFillColorBaseBrush"),
        IsHitTestVisible = false
    };

    private static ListView CreateList(string label)
    {
        var list = new ListView
        {
            SelectionMode = ListViewSelectionMode.Single,
            ItemsPanel = HorizontalListPanelTemplate,
            Padding = new Thickness(0), BorderThickness = new Thickness(0),
            HorizontalAlignment = HorizontalAlignment.Left
        };
        ScrollViewer.SetHorizontalScrollMode(list, ScrollMode.Disabled);
        ScrollViewer.SetVerticalScrollMode(list, ScrollMode.Disabled);
        ScrollViewer.SetHorizontalScrollBarVisibility(list, ScrollBarVisibility.Disabled);
        ScrollViewer.SetVerticalScrollBarVisibility(list, ScrollBarVisibility.Disabled);
        AutomationProperties.SetName(list, label);
        return list;
    }
}
