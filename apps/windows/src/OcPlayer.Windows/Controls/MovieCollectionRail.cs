using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;
using static OcPlayer.Windows.Controls.DemoUi;
using Windows.UI;

namespace OcPlayer.Windows.Controls;

/// <summary>
/// 电影详情「同系列电影」轨道。成员来自 TMDB 合集 parts，片库未入库的成员
/// 保留为可见但不可点击的占位卡。
/// </summary>
internal sealed class MovieCollectionRail : StackPanel
{
    private Border? _selectedFrame;
    private Image? _selectedImage;
    private string? _selectedArtworkPath;

    public MovieCollectionRail(DemoMedia media, bool expanded, Action<DemoMedia> open, Action<DemoMedia, PlaybackLaunchOrigin?> play,
        bool allowUncollectedSelection = false)
    {
        Spacing = expanded ? 12 : 8;
        var entries = media.MovieCollection ?? [];
        var title = Text(string.IsNullOrWhiteSpace(media.CollectionTitle) ? "系列电影" : media.CollectionTitle,
            expanded ? 16 : 14, true);
        title.TextWrapping = TextWrapping.NoWrap;
        title.VerticalAlignment = VerticalAlignment.Center;
        var header = Row(8);
        header.Children.Add(title);
        var count = Muted($"共 {entries.Length} 部", 11);
        count.VerticalAlignment = VerticalAlignment.Center;
        header.Children.Add(count);
        Children.Add(header);

        var cards = Row(12);
        FrameworkElement? current = null;
        foreach (var entry in entries)
        {
            var local = entry.Item is { } item && !media.IsUncollected && item.Id == media.Id ? media : entry.Item;
            var isSelected = local is not null
                ? !media.IsUncollected && local.Id == media.Id
                : media.Id == DemoMedia.UncollectedTmdbMoviePrefix + entry.TmdbId;
            var card = BuildCard(entry, local, isSelected, expanded, allowUncollectedSelection, open, play, media, out var selectedAnchor);
            cards.Children.Add(card);
            if (isSelected)
            {
                current = card;
                (_selectedFrame, _selectedImage, _selectedArtworkPath) = selectedAnchor;
            }
        }
        var rail = new HorizontalMediaRail(cards, "同系列电影");
        Children.Add(rail);
        if (current is not null) Loaded += (_, _) => rail.Reveal(current);
    }

    internal PlaybackLaunchOrigin? CaptureSelectedLaunchOrigin() =>
        _selectedFrame is not null
            ? PlaybackLaunchCapture.FromElement(_selectedFrame, 8, _selectedArtworkPath, _selectedImage?.Source)
            : null;

    private static FrameworkElement BuildCard(DemoMovieCollectionEntry entry, DemoMedia? local, bool selected,
        bool expanded, bool allowUncollectedSelection, Action<DemoMedia> open, Action<DemoMedia, PlaybackLaunchOrigin?> play,
        DemoMedia owner, out (Border Frame, Image? Artwork, string ArtworkPath) anchor)
    {
        var width = expanded ? 210d : 160d;
        var stack = Stack(6);
        stack.Width = width;
        var picture = new Grid();
        Image? thumbnail = null;
        if (entry.Artwork.Length > 0)
        {
            thumbnail = Image(entry.Artwork, decodePixelWidth: (int)Math.Ceiling(width * 2));
            picture.Children.Add(thumbnail);
        }
        var artworkPath = !string.IsNullOrWhiteSpace(entry.Artwork)
            ? entry.Artwork
            : !string.IsNullOrWhiteSpace(local?.StillPath) ? local.StillPath : local?.Backdrop ?? "";

        if (local is null)
        {
            var badge = new Border
            {
                Background = new SolidColorBrush(Color.FromArgb(155, 0, 0, 0)),
                CornerRadius = new CornerRadius(4), Padding = new Thickness(5, 2, 5, 2),
                Margin = new Thickness(6), HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Top,
                Child = new TextBlock
                {
                    Text = "未入库", FontSize = 11, FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(Colors.White)
                }
            };
            picture.Children.Add(badge);
        }
        else if (local.IsPlayed)
        {
            picture.Children.Add(new Border
            {
                Child = new FontIcon { Glyph = "\uE73E", FontSize = 12 },
                Style = (Style)Application.Current.Resources["EpisodeWatchedBadgeStyle"],
                Margin = new Thickness(6), HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top
            });
        }
        else if (local.Progress > 0)
        {
            picture.Children.Add(new ProgressBar
            {
                Value = local.Progress, Width = width, Height = 4, MinHeight = 4,
                VerticalAlignment = VerticalAlignment.Bottom, IsHitTestVisible = false,
                Foreground = Resource("AccentFillColorDefaultBrush"),
                Background = Resource("SolidBackgroundFillColorBaseBrush")
            });
        }

        var canOpenUncollected = local is null && allowUncollectedSelection;
        var frame = new Border
        {
            Width = width, Height = width * 9 / 16, CornerRadius = new CornerRadius(8),
            Background = new SolidColorBrush(Color.FromArgb(25, 128, 128, 128)),
            BorderBrush = selected ? Accent : new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(selected ? 2 : 0),
            Child = picture
        };
        anchor = (frame, thumbnail, artworkPath);
        var button = new Button
        {
            Content = frame, Padding = new Thickness(0), BorderThickness = new Thickness(0),
            Background = new SolidColorBrush(Colors.Transparent),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            IsEnabled = local is not null || canOpenUncollected
        };
        KeepCardBackgroundTransparent(button);
        AutomationProperties.SetName(button, local is null
            ? (canOpenUncollected ? $"{entry.Title}，未入库，查看 TMDB 详情" : $"{entry.Title}，未入库")
            : $"{entry.Title}，{local.Year}，{(local.IsPlayed ? "已观看" : "查看详情")}");
        if (!string.IsNullOrWhiteSpace(entry.Overview)) ToolTipService.SetToolTip(button, entry.Overview);
        if (local is not null)
        {
            button.Click += (_, _) => { if (!selected) open(local); };
            button.DoubleTapped += (_, args) =>
            {
                play(local, PlaybackLaunchCapture.FromElement(frame, 8, artworkPath, thumbnail?.Source));
                args.Handled = true;
            };
            HoverScaleEffect.Attach(button);
        }
        else if (canOpenUncollected)
        {
            button.Click += (_, _) => { if (!selected) open(DemoMedia.UncollectedMovie(entry, owner)); };
            HoverScaleEffect.Attach(button);
        }
        stack.Children.Add(button);

        var caption = Text(entry.Title, 11);
        caption.MaxLines = expanded ? 2 : 1;
        caption.TextTrimming = TextTrimming.CharacterEllipsis;
        if (local is null || local.IsPlayed)
        {
            caption.Style = (Style)Application.Current.Resources["MutedTextStyle"];
            caption.FontSize = 11;
        }
        stack.Children.Add(caption);
        return stack;
    }
}
