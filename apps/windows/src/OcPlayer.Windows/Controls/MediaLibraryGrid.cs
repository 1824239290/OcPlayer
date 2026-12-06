using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media.Imaging;
using OcPlayer.Windows.Preview;

namespace OcPlayer.Windows.Controls;

internal sealed class MediaLibraryGrid : GridView
{
    private const double PreferredItemWidth = 200;
    private const double HorizontalGap = 24;
    private const double VerticalGap = 24;
    private const double LabelHeight = 50;

    private static readonly ItemsPanelTemplate SharedItemsPanel = (ItemsPanelTemplate)XamlReader.Load("""
        <ItemsPanelTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
            <ItemsWrapGrid Orientation="Horizontal" />
        </ItemsPanelTemplate>
        """);

    private static readonly Style SharedItemContainerStyle = new(typeof(GridViewItem))
    {
        Setters =
        {
            new Setter(Control.PaddingProperty, new Thickness(12, 8, 12, 16)),
            new Setter(FrameworkElement.MarginProperty, new Thickness(0)),
            new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch),
            new Setter(Control.VerticalContentAlignmentProperty, VerticalAlignment.Stretch),
            new Setter(Control.CornerRadiusProperty, new CornerRadius(8))
        }
    };

    private static readonly DataTemplate SharedItemTemplate = (DataTemplate)XamlReader.Load("""
        <DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="*" />
                    <RowDefinition Height="30" />
                    <RowDefinition Height="20" />
                </Grid.RowDefinitions>
                <ToolTipService.ToolTip>
                    <ToolTip>
                        <StackPanel Spacing="4">
                            <TextBlock Text="{Binding Title}" FontWeight="SemiBold" />
                            <TextBlock Text="{Binding Subtitle}" />
                        </StackPanel>
                    </ToolTip>
                </ToolTipService.ToolTip>
                <Border CornerRadius="8" Background="{ThemeResource CardBackgroundFillColorDefaultBrush}">
                    <Image Stretch="UniformToFill" />
                </Border>
                <TextBlock Grid.Row="1" Text="{Binding Title}" Margin="0,10,0,0"
                           FontSize="14" FontWeight="SemiBold" TextWrapping="NoWrap"
                           MaxLines="1" TextTrimming="CharacterEllipsis" />
                <TextBlock Grid.Row="2" Text="{Binding Subtitle}" Margin="0,4,0,0"
                           FontSize="12" Foreground="{ThemeResource TextFillColorSecondaryBrush}"
                           TextWrapping="NoWrap" MaxLines="1" TextTrimming="CharacterEllipsis" />
            </Grid>
        </DataTemplate>
        """);

    private sealed class ImageLoadState(CancellationTokenSource cancellation)
    {
        public CancellationTokenSource Cancellation { get; } = cancellation;
    }

    private readonly ObservableCollection<DemoMedia> _items;

    public MediaLibraryGrid(IReadOnlyList<DemoMedia> media, Action<DemoMedia> open)
    {
        SelectionMode = ListViewSelectionMode.None;
        IsItemClickEnabled = true;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        ItemsPanel = SharedItemsPanel;
        ItemContainerStyle = SharedItemContainerStyle;
        ItemTemplate = SharedItemTemplate;
        _items = new ObservableCollection<DemoMedia>(media);
        ItemsSource = _items;
        ScrollViewer.SetHorizontalScrollBarVisibility(this, ScrollBarVisibility.Disabled);
        ScrollViewer.SetVerticalScrollBarVisibility(this, ScrollBarVisibility.Auto);
        ItemClick += (_, args) => open((DemoMedia)args.ClickedItem);
        ContainerContentChanging += PopulateImage;
        Loaded += (_, _) => UpdateItemSize();
        SizeChanged += (_, _) => UpdateItemSize();
        RegisterPropertyChangedCallback(PaddingProperty, (_, _) => UpdateItemSize());
    }

    public void SyncItems(IReadOnlyList<DemoMedia> media)
    {
        if (media.Count >= _items.Count)
        {
            var prefixMatches = true;
            for (var i = 0; i < _items.Count; i++)
            {
                if (!ReferenceEquals(_items[i], media[i]))
                {
                    prefixMatches = false;
                    break;
                }
            }
            if (prefixMatches)
            {
                for (var i = _items.Count; i < media.Count; i++)
                    _items.Add(media[i]);
                return;
            }
        }
        // Preserve containers and the scroll anchor when a background refresh
        // returns new instances of the same catalog entries.
        var remaining = media.Select(x => x.Id).ToHashSet(StringComparer.Ordinal);
        for (var i = _items.Count - 1; i >= 0; i--)
            if (!remaining.Contains(_items[i].Id)) _items.RemoveAt(i);
        for (var i = 0; i < media.Count; i++)
        {
            var item = media[i];
            if (i < _items.Count && _items[i].Id == item.Id)
            {
                if (_items[i] != item) _items[i] = item;
                continue;
            }
            var existing = -1;
            for (var j = i + 1; j < _items.Count; j++)
                if (_items[j].Id == item.Id) { existing = j; break; }
            if (existing >= 0)
            {
                _items.Move(existing, i);
                if (_items[i] != item) _items[i] = item;
            }
            else _items.Insert(i, item);
        }
        while (_items.Count > media.Count) _items.RemoveAt(_items.Count - 1);
    }

    private static BitmapImage CreatePosterBitmap(Uri uri) => new(uri)
    {
        DecodePixelWidth = 220,
        DecodePixelType = DecodePixelType.Logical
    };

    private static void CancelImageLoad(Image image)
    {
        if (image.Tag is ImageLoadState previous)
        {
            previous.Cancellation.Cancel();
            previous.Cancellation.Dispose();
            image.Tag = null;
        }
    }

    private void PopulateImage(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue)
        {
            if (args.ItemContainer is GridViewItem recycled) HoverScaleEffect.Reset(recycled);
            if (FindImage(args.ItemContainer) is { } recycledImage)
            {
                CancelImageLoad(recycledImage);
                recycledImage.Source = null;
            }
            return;
        }
        if (args.Item is not DemoMedia item) return;
        AutomationProperties.SetName(args.ItemContainer, $"{item.Title}，{item.Subtitle}，查看详情");
        HoverScaleEffect.Attach((GridViewItem)args.ItemContainer);
        if (args.Phase == 0) { args.RegisterUpdateCallback(1, PopulateImage); return; }
        var image = FindImage(args.ItemContainer); if (image is null) return;
        CancelImageLoad(image);
        image.Source = null;
        var cts = new CancellationTokenSource();
        var state = new ImageLoadState(cts);
        image.Tag = state;
        _ = Load();
        async Task Load()
        {
            var token = cts.Token;
            try
            {
                var source = item;
                if (item.Kind == "boxSet" && !App.DemoMode && App.Core is { Server: { } server } core)
                    source = await core.Tmdb.Enrich(item, server.Profile.Id, token);
                var path = await Services.ImageDiskCache.Resolve(source.PosterPath, token);
                if (!token.IsCancellationRequested && ReferenceEquals(image.Tag, state) && path.Length > 0)
                    image.Source = CreatePosterBitmap(new Uri(path));
            }
            catch (OperationCanceledException) { }
            catch (Exception)
            {
                if (!token.IsCancellationRequested && ReferenceEquals(image.Tag, state) && item.PosterPath.Length > 0)
                    image.Source = CreatePosterBitmap(new Uri(item.PosterPath));
            }
        }
    }
    private static Image? FindImage(DependencyObject parent)
    {
        if (parent is Image image) return image;
        for (var i = 0; i < Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(parent); i++)
            if (FindImage(Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(parent, i)) is { } child) return child;
        return null;
    }

    private void UpdateItemSize()
    {
        if (ItemsPanelRoot is not ItemsWrapGrid panel) return;
        // Reserve the native scrollbar gutter so it never displaces the last column.
        var availableWidth = ActualWidth - Padding.Left - Padding.Right - 16;
        if (availableWidth <= HorizontalGap) return;
        var columns = Math.Max(1, (int)(availableWidth / PreferredItemWidth));
        var itemWidth = availableWidth / columns;
        panel.ItemWidth = itemWidth;
        panel.ItemHeight = (itemWidth - HorizontalGap) * 1.5 + LabelHeight + VerticalGap;
    }
}
