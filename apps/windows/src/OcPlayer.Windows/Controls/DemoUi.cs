using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;
using Windows.UI;

namespace OcPlayer.Windows.Controls;

internal static class DemoUi
{
    public static bool IsDark { get; set; } = true;
    public static Brush Accent => new SolidColorBrush(Color.FromArgb(255, 236, 166, 107));
    public static Brush Resource(string key)
    {
        var themeKey = IsDark ? "Dark" : "Light";
        if (Application.Current.Resources.ThemeDictionaries.TryGetValue(themeKey, out var dictObj)
            && dictObj is ResourceDictionary themeDict
            && themeDict.TryGetValue(key, out var themeResource)
            && themeResource is Brush themeBrush)
        {
            return themeBrush;
        }
        if (!IsDark)
        {
            if (key == "TextFillColorSecondaryBrush") return new SolidColorBrush(Color.FromArgb(160, 0, 0, 0));
            if (key == "TextFillColorPrimaryBrush") return new SolidColorBrush(Color.FromArgb(228, 0, 0, 0));
            if (key == "CardBackgroundFillColorDefaultBrush") return new SolidColorBrush(Color.FromArgb(255, 255, 255, 255));
            if (key == "CardStrokeColorDefaultBrush") return new SolidColorBrush(Color.FromArgb(32, 0, 0, 0));
            if (key == "SolidBackgroundFillColorBaseBrush") return new SolidColorBrush(Color.FromArgb(255, 243, 243, 243));
            if (key == "ControlFillColorSecondaryBrush") return new SolidColorBrush(Color.FromArgb(20, 0, 0, 0));
        }
        return (Brush)Application.Current.Resources[key];
    }
    public static TextBlock Text(string text, double size = 14, bool strong = false) => new()
    {
        Text = text, FontSize = size, FontWeight = strong ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
        TextWrapping = TextWrapping.Wrap
    };
    public static TextBlock Muted(string text, double size = 13)
    {
        var block = Text(text, size);
        block.Style = (Style)Application.Current.Resources["MutedTextStyle"];
        block.FontSize = size;
        return block;
    }
    public static Button Button(string label, Action action, bool primary = false)
    {
        var button = new Button { Content = label, Padding = new Thickness(18, 10, 18, 10), CornerRadius = new CornerRadius(8) };
        if (primary) { button.Background = Accent; button.Foreground = new SolidColorBrush(Colors.Black); }
        button.Click += (_, _) => action();
        return button;
    }
    public static Image Image(string path, Stretch stretch = Stretch.UniformToFill, int decodePixelWidth = 0)
    {
        var image = new Image { Stretch = stretch };
        if (string.IsNullOrEmpty(path)) return image;
        if (!Uri.TryCreate(path, UriKind.Absolute, out var uri)) return image;
        BitmapImage CreateBitmap(Uri source)
        {
            var bitmap = new BitmapImage();
            if (decodePixelWidth > 0)
            {
                bitmap.DecodePixelWidth = decodePixelWidth;
                bitmap.DecodePixelType = DecodePixelType.Logical;
            }
            bitmap.UriSource = source;
            return bitmap;
        }
        if (uri.Scheme is not ("http" or "https")) { image.Source = CreateBitmap(uri); return image; }
        CancellationTokenSource? load = null;
        var loaded = false;
        const int maxRecoveryRetries = 3;
        void AttachBitmap(Uri source, TaskCompletionSource<bool>? settled = null)
        {
            var bitmap = CreateBitmap(source);
            bitmap.ImageOpened += (_, _) =>
            {
                if (ReferenceEquals(image.Source, bitmap)) loaded = true;
                settled?.TrySetResult(true);
            };
            bitmap.ImageFailed += (_, _) =>
            {
                if (ReferenceEquals(image.Source, bitmap)) { loaded = false; image.Source = null; }
                settled?.TrySetResult(false);
            };
            image.Source = bitmap;
        }
        image.Loaded += async (_, _) =>
        {
            if (loaded && image.Source is not null) return;
            load?.Cancel(); load?.Dispose(); load = new CancellationTokenSource(); var token = load.Token;
            var recoveryRetries = 0;
            while (!token.IsCancellationRequested && image.IsLoaded)
            {
                var epochBefore = Services.ImageDiskCache.HostRecoveryEpoch(path);
                try
                {
                    var outcome = await Services.ImageDiskCache.ResolveDetailed(path, token);
                    if (token.IsCancellationRequested || !image.IsLoaded) return;
                    if (outcome.ResolvedToFile)
                    {
                        AttachBitmap(new Uri(outcome.Path));
                        return;
                    }
                    // 对依赖 Authorization 头的服务（如飞牛影视），BitmapImage 无法携带鉴权头，
                    // 跳过注定 401 的裸 URL 回退请求；普通可重试故障则等宿主恢复后原地重拉。
                    if (!Services.ImageDiskCache.HasOriginAuthorization(uri))
                    {
                        var settled = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                        AttachBitmap(uri, settled);
                        using var cancelFallback = token.Register(() => settled.TrySetCanceled(token));
                        if (await settled.Task) return;
                        if (token.IsCancellationRequested || !image.IsLoaded) return;
                    }
                    if (!outcome.RetryableFailure || recoveryRetries >= maxRecoveryRetries) return;
                    recoveryRetries++;
                    if (!await Services.ImageDiskCache.WaitForHostRecovery(path, epochBefore, token)) return;
                }
                catch (OperationCanceledException) { return; }
                catch (Exception)
                {
                    if (token.IsCancellationRequested || !image.IsLoaded) return;
                    if (recoveryRetries >= maxRecoveryRetries) return;
                    recoveryRetries++;
                    try
                    {
                        if (!await Services.ImageDiskCache.WaitForHostRecovery(path, epochBefore, token)) return;
                    }
                    catch (OperationCanceledException) { return; }
                }
            }
        };
        image.Unloaded += (_, _) => { load?.Cancel(); load?.Dispose(); load = null; };
        return image;
    }
    public static StackPanel Stack(double spacing = 12) => new() { Spacing = spacing };
    public static StackPanel Row(double spacing = 12) => new() { Orientation = Orientation.Horizontal, Spacing = spacing };
    public static Border Panel(UIElement child, Thickness? padding = null)
    {
        var border = new Border { Child = child, Style = (Style)Application.Current.Resources["CardPanelStyle"] };
        if (padding.HasValue) border.Padding = padding.Value;
        return border;
    }
    public static Border Poster(DemoMedia media, double height = 238)
    {
        var grid = new Grid { Height = height, Background = new SolidColorBrush(Color.FromArgb(25, 128, 128, 128)) };
        grid.Children.Add(Image(media.PosterPath, decodePixelWidth: (int)Math.Ceiling(height / 1.5)));
        return new Border { CornerRadius = new CornerRadius(10), Child = grid };
    }
    private static ControlTemplate? _transparentGridViewItemTemplate;
    private static Style? _transparentGridViewItemStyle;
    private static ControlTemplate TransparentGridViewItemTemplate => _transparentGridViewItemTemplate ??= (ControlTemplate)XamlReader.Load("""
        <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                         xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                         TargetType="GridViewItem">
            <ListViewItemPresenter
                x:Name="Root"
                ContentTransitions="{TemplateBinding ContentTransitions}"
                Control.IsTemplateFocusTarget="True"
                FocusVisualMargin="{TemplateBinding FocusVisualMargin}"
                FocusVisualPrimaryBrush="{TemplateBinding FocusVisualPrimaryBrush}"
                FocusVisualPrimaryThickness="{TemplateBinding FocusVisualPrimaryThickness}"
                FocusVisualSecondaryBrush="{TemplateBinding FocusVisualSecondaryBrush}"
                FocusVisualSecondaryThickness="{TemplateBinding FocusVisualSecondaryThickness}"
                FocusBorderBrush="{ThemeResource GridViewItemFocusBorderBrush}"
                PlaceholderBackground="{ThemeResource GridViewItemPlaceholderBackground}"
                PointerOverBackground="Transparent"
                PointerOverForeground="{ThemeResource GridViewItemForegroundPointerOver}"
                PressedBackground="Transparent"
                PointerOverBorderBrush="Transparent"
                SelectedBackground="Transparent"
                SelectedPointerOverBackground="Transparent"
                SelectedPressedBackground="Transparent"
                DisabledOpacity="{ThemeResource ListViewItemDisabledThemeOpacity}"
                HorizontalContentAlignment="{TemplateBinding HorizontalContentAlignment}"
                VerticalContentAlignment="{TemplateBinding VerticalContentAlignment}"
                ContentMargin="{TemplateBinding Padding}"
                CornerRadius="{TemplateBinding CornerRadius}" />
        </ControlTemplate>
        """);
    private static Style? DefaultGridViewItemBaseStyle() =>
        Application.Current.Resources.TryGetValue("DefaultGridViewItemStyle", out var style) ? style as Style : null;
    private static Style TransparentGridViewItemStyle => _transparentGridViewItemStyle ??= CreateTransparentGridViewItemStyle();
    public static Style CreateTransparentGridViewItemStyle(params Setter[] setters)
    {
        var style = new Style(typeof(GridViewItem))
        {
            BasedOn = DefaultGridViewItemBaseStyle()
        };
        foreach (var setter in setters) style.Setters.Add(setter);
        style.Setters.Add(new Setter(Control.TemplateProperty, TransparentGridViewItemTemplate));
        return style;
    }
    public static void KeepCardBackgroundTransparent(Button button)
    {
        // Native buttons paint PointerOver/Pressed backgrounds across the whole
        // control, including caption text below artwork and behind rounded corners.
        var transparent = new SolidColorBrush(Colors.Transparent);
        button.Resources["ButtonBackgroundPointerOver"] = transparent;
        button.Resources["ButtonBackgroundPressed"] = transparent;
        button.Resources["ButtonBorderBrushPointerOver"] = transparent;
        button.Resources["ButtonBorderBrushPressed"] = transparent;
    }
    public static void KeepCardBackgroundTransparent(GridView grid)
    {
        // Native GridViewItem presenters paint hover/pressed fill and border
        // over the entire container, including outer padding and captions.
        grid.ItemContainerStyle = TransparentGridViewItemStyle;
    }
    public static Button MediaCard(DemoMedia media, Action<DemoMedia> open, double width = 174)
    {
        var stack = Stack(8);
        var poster = Poster(media, width * 1.5);
        if (!media.Playable)
        {
            poster.Opacity = 0.48;
            var host = new Grid();
            host.Children.Add(poster);
            var badge = new Border
            {
                Background = new SolidColorBrush(Color.FromArgb(184, 0, 0, 0)),
                CornerRadius = new CornerRadius(999),
                Padding = new Thickness(7, 2, 7, 2),
                Margin = new Thickness(6),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
                Child = new TextBlock { Text = "不可用", FontSize = 11, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Foreground = new SolidColorBrush(Colors.White) }
            };
            host.Children.Add(badge);
            stack.Children.Add(host);
        }
        else
        {
            stack.Children.Add(poster);
        }
        var title = Text(media.Title, 15, true);
        title.TextTrimming = TextTrimming.CharacterEllipsis;
        title.MaxLines = 1;
        stack.Children.Add(title);
        stack.Children.Add(Muted(media.Subtitle, 12));
        var button = new Button { Content = stack, Width = width, Padding = new Thickness(0), Background = new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(0), HorizontalContentAlignment = HorizontalAlignment.Stretch };
        KeepCardBackgroundTransparent(button);
        AutomationProperties.SetName(button, $"{media.Title}，{media.Subtitle}，查看详情");
        button.Click += (_, _) => open(media);
        HoverScaleEffect.Attach(button);
        return button;
    }
    public static UIElement StillCard(DemoMedia media, Action<DemoMedia> open, Action<DemoMedia, PlaybackLaunchOrigin?> play, bool resume, bool showProgress = true)
    {
        var width = resume ? 328d : 230d;
        var stack = Stack(7);
        var image = new Grid { Width = width, Height = width * 9 / 16 };
        var stillImage = Image(media.StillPath, decodePixelWidth: (int)Math.Ceiling(width));
        image.Children.Add(stillImage);
        var artworkFrame = new Border { Child = image, CornerRadius = new CornerRadius(10) };
        var artwork = new Button { Content = artworkFrame,
            Padding = new Thickness(0), BorderThickness = new Thickness(0), Background = new SolidColorBrush(Colors.Transparent),
            HorizontalContentAlignment = HorizontalAlignment.Stretch };
        KeepCardBackgroundTransparent(artwork);
        AutomationProperties.SetName(artwork, $"{media.Title}，查看详情");
        artwork.Click += (_, _) => open(media);
        stack.Children.Add(artwork);
        if (resume && showProgress)
        {
            var progress = new Grid { Height = 3, Width = width };
            progress.Children.Add(new Border { Height = 3, Width = Math.Max(4, width * media.Progress / 100), HorizontalAlignment = HorizontalAlignment.Left,
                Background = new SolidColorBrush(Colors.LightGray), CornerRadius = new CornerRadius(1.5) });
            stack.Children.Add(progress);
        }
        var displayTitle = media.Kind == "episode" && !string.IsNullOrWhiteSpace(media.SeriesTitle) ? media.SeriesTitle + " · " + media.Title : media.Title;
        var title = Text(displayTitle, 13, true); title.MaxLines = 1; title.TextTrimming = TextTrimming.CharacterEllipsis;
        stack.Children.Add(title);
        var remaining = media.RemainingMinutes is > 0 and var minutes ? "还剩 " + (minutes >= 60 ? $"{minutes / 60}小时{minutes % 60}分" : $"{minutes}分") : null;
        var subtitle = Muted(resume ? string.Join(" · ", new[] { media.EpisodeLabel, remaining }.Where(x => !string.IsNullOrWhiteSpace(x))) is { Length: > 0 } summary ? summary : media.SeriesTitle ?? media.Category
            : string.Join(" · ", new[] { media.Year, media.Category.Split(" / ")[0] }.Where(x => !string.IsNullOrEmpty(x))), 12);
        subtitle.Opacity = .75; stack.Children.Add(subtitle);
        var menu = new MenuFlyout();
        var watch = new MenuFlyoutItem { Text = resume ? "继续观看" : "播放" };
        watch.Click += (_, _) => play(media, PlaybackLaunchCapture.FromElement(artworkFrame, 10, media.StillPath, stillImage.Source));
        menu.Items.Add(watch);
        artwork.ContextFlyout = menu;
        stack.Width = width;
        HoverScaleEffect.Attach(stack);
        return stack;
    }
    public static ScrollViewer Scroll(UIElement content, Thickness? padding = null) => new()
    {
        Content = new Grid { Children = { content }, Padding = padding ?? new Thickness(36, 24, 36, 32) },
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        Padding = new Thickness(0)
    };
}
