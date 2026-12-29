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

    private static readonly Style SharedItemContainerStyle = DemoUi.CreateTransparentGridViewItemStyle(
        new Setter(Control.PaddingProperty, new Thickness(12, 8, 12, 16)),
        new Setter(FrameworkElement.MarginProperty, new Thickness(0)),
        new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch),
        new Setter(Control.VerticalContentAlignmentProperty, VerticalAlignment.Stretch),
        new Setter(Control.CornerRadiusProperty, new CornerRadius(8)));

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

    private sealed class ImageLoadState(CancellationTokenSource cancellation, string sourceKey)
    {
        private CancellationTokenSource? _cancellation = cancellation;
        public string SourceKey { get; } = sourceKey;
        public bool Completed { get; set; }
        public void DisposeCancellation()
        {
            var cts = _cancellation;
            _cancellation = null;
            if (cts is null) return;
            try { cts.Cancel(); } catch (ObjectDisposedException) { }
            cts.Dispose();
        }
    }

    private readonly ObservableCollection<DemoMedia> _items;
    private readonly HashSet<Image> _trackedImages = [];
    private double _lastItemWidth = double.NaN;
    private double _lastItemHeight = double.NaN;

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
        Loaded += (_, _) => { UpdateItemSize(); ResumeMissingImages(); };
        SizeChanged += (_, _) => UpdateItemSize();
        Unloaded += (_, _) => CancelPendingLoads();
        RegisterPropertyChangedCallback(PaddingProperty, (_, _) => UpdateItemSize());
    }

    private void CancelPendingLoads()
    {
        if (_trackedImages.Count == 0) return;
        foreach (var image in _trackedImages)
        {
            if (image.Tag is ImageLoadState state && !state.Completed)
            {
                state.DisposeCancellation();
                image.Tag = null;
            }
        }
        _trackedImages.Clear();
    }

    private void ResumeMissingImages()
    {
        if (ItemsPanelRoot is not Panel panel) return;
        foreach (var child in panel.Children)
        {
            if (child is GridViewItem { Content: DemoMedia item } container
                && IndexFromContainer(container) >= 0
                && FindImage(container) is { Source: null } image)
            {
                StartImageLoad(image, item);
            }
        }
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
        var remaining = new HashSet<string>(media.Count, StringComparer.Ordinal);
        for (var i = 0; i < media.Count; i++) remaining.Add(media[i].Id);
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
            {
                if (_items[j].Id == item.Id) { existing = j; break; }
            }
            if (existing >= 0)
            {
                _items.Move(existing, i);
                if (_items[i] != item) _items[i] = item;
            }
            else _items.Insert(i, item);
        }
        while (_items.Count > media.Count) _items.RemoveAt(_items.Count - 1);
    }

    private static BitmapImage CreatePosterBitmap(Uri uri)
    {
        var bitmap = new BitmapImage
        {
            DecodePixelWidth = 220,
            DecodePixelType = DecodePixelType.Logical,
            UriSource = uri
        };
        return bitmap;
    }

    private void CancelImageLoad(Image image)
    {
        _trackedImages.Remove(image);
        if (image.Tag is ImageLoadState previous)
        {
            previous.DisposeCancellation();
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
        StartImageLoad(image, item);
    }

    private void StartImageLoad(Image image, DemoMedia item)
    {
        var sourceKey = item.Kind == "boxSet" ? $"boxSet:{item.Id}:{item.PosterPath}" : item.PosterPath;
        if (item.Kind != "boxSet" && item.PosterPath.Length == 0)
        {
            CancelImageLoad(image);
            image.Source = null;
            return;
        }
        if (image.Tag is ImageLoadState existingState && existingState.SourceKey == sourceKey
            && (!existingState.Completed || image.Source is not null))
            return;
        CancelImageLoad(image);
        image.Source = null;
        var cts = new CancellationTokenSource();
        var state = new ImageLoadState(cts, sourceKey);
        image.Tag = state;
        _trackedImages.Add(image);
        _ = Load();
        async Task Load()
        {
            var token = cts.Token;
            const int maxRecoveryRetries = 3;
            try
            {
                var source = item;
                if (item.Kind == "boxSet" && !App.DemoMode && App.Core is { Server: { } server } core)
                    source = await core.Tmdb.Enrich(item, server.Profile.Id, token);
                var targetPath = source.PosterPath;
                if (!Uri.TryCreate(targetPath, UriKind.Absolute, out var targetUri)) return;
                if (targetUri.Scheme is not ("http" or "https"))
                {
                    if (!token.IsCancellationRequested && ReferenceEquals(image.Tag, state))
                    {
                        var bitmap = CreatePosterBitmap(targetUri);
                        bitmap.ImageFailed += (_, _) => { if (ReferenceEquals(image.Tag, state)) { state.Completed = false; image.Tag = null; image.Source = null; } };
                        state.Completed = true;
                        image.Source = bitmap;
                    }
                    return;
                }
                var recoveryRetries = 0;
                while (!token.IsCancellationRequested && ReferenceEquals(image.Tag, state))
                {
                    var epochBefore = Services.ImageDiskCache.HostRecoveryEpoch(targetPath);
                    var outcome = await Services.ImageDiskCache.ResolveDetailed(targetPath, token);
                    if (token.IsCancellationRequested || !ReferenceEquals(image.Tag, state)) return;
                    if (outcome.ResolvedToFile && Uri.TryCreate(outcome.Path, UriKind.Absolute, out var resolvedUri))
                    {
                        var bitmap = CreatePosterBitmap(resolvedUri);
                        bitmap.ImageFailed += (_, _) => { if (ReferenceEquals(image.Tag, state)) { state.Completed = false; image.Tag = null; image.Source = null; } };
                        state.Completed = true;
                        image.Source = bitmap;
                        return;
                    }
                    if (!Services.ImageDiskCache.HasOriginAuthorization(targetUri))
                    {
                        var settled = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                        var bitmap = CreatePosterBitmap(targetUri);
                        bitmap.ImageOpened += (_, _) => settled.TrySetResult(true);
                        bitmap.ImageFailed += (_, _) =>
                        {
                            if (ReferenceEquals(image.Tag, state)) { state.Completed = false; image.Source = null; }
                            settled.TrySetResult(false);
                        };
                        state.Completed = true;
                        image.Source = bitmap;
                        using var cancelFallback = token.Register(() => settled.TrySetCanceled(token));
                        if (await settled.Task) return;
                        state.Completed = false;
                        if (token.IsCancellationRequested || !ReferenceEquals(image.Tag, state)) return;
                    }
                    if (!outcome.RetryableFailure || recoveryRetries >= maxRecoveryRetries) return;
                    recoveryRetries++;
                    if (!await Services.ImageDiskCache.WaitForHostRecovery(targetPath, epochBefore, token)) return;
                }
            }
            catch (OperationCanceledException) { }
            catch (Exception)
            {
                if (!token.IsCancellationRequested && ReferenceEquals(image.Tag, state)
                    && Uri.TryCreate(item.PosterPath, UriKind.Absolute, out var fallbackUri)
                    && !Services.ImageDiskCache.HasOriginAuthorization(fallbackUri))
                {
                    var bitmap = CreatePosterBitmap(fallbackUri);
                    bitmap.ImageFailed += (_, _) => { if (ReferenceEquals(image.Tag, state)) { state.Completed = false; image.Tag = null; image.Source = null; } };
                    state.Completed = true;
                    image.Source = bitmap;
                }
            }
            finally
            {
                if (ReferenceEquals(image.Tag, state)) _trackedImages.Remove(image);
                state.DisposeCancellation();
                if (!state.Completed && ReferenceEquals(image.Tag, state)) image.Tag = null;
            }
        }
    }
    private static Image? FindImage(DependencyObject parent)
    {
        if (parent is GridViewItem { ContentTemplateRoot: Grid root }
            && root.Children.Count > 0 && root.Children[0] is Border { Child: Image direct })
            return direct;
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
        var itemHeight = (itemWidth - HorizontalGap) * 1.5 + LabelHeight + VerticalGap;
        if (Math.Abs(_lastItemWidth - itemWidth) < 0.01 && Math.Abs(_lastItemHeight - itemHeight) < 0.01) return;
        _lastItemWidth = itemWidth;
        _lastItemHeight = itemHeight;
        panel.ItemWidth = itemWidth;
        panel.ItemHeight = itemHeight;
    }
}
