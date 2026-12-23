using System.Globalization;
using System.Text.Json;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using OcPlayer.Windows.Controls;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;
using static OcPlayer.Windows.Controls.DemoUi;

namespace OcPlayer.Windows.Features;

internal sealed partial class DemoPages
{
    private readonly Dictionary<string, JsonElement> _fileInfoCache = [];
    private readonly Queue<string> _fileInfoCacheOrder = [];

    private sealed record MediaInfoRow(string Label, string Value);
    private sealed record MediaInfoGroup(string Title, IReadOnlyList<MediaInfoRow> Rows);
    private sealed record MediaInfoDocument(int SourceCount, IReadOnlyList<MediaInfoGroup> Groups);

    private sealed class MediaInfoSectionView
    {
        public required StackPanel Root { get; init; }
        public required StackPanel Body { get; init; }
        public required TextBlock Count { get; init; }
        public required ProgressRing Spinner { get; init; }
    }

    /// <summary>
    /// 详情页第二屏的「媒体信息」区块，对齐 macOS DetailMediaInfoSection：
    /// 标题（含版本数）与单张信息卡属于同一区块，没有媒体源或没有可读字段时整块隐藏。
    /// </summary>
    private static MediaInfoSectionView CreateMediaInfoSection(out StackPanel root)
    {
        var section = Stack(10);
        AutomationProperties.SetAutomationId(section, "MediaInfoSection");
        var header = new Grid { ColumnSpacing = 10 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var labels = Row(10);
        labels.VerticalAlignment = VerticalAlignment.Center;
        var heading = Text("媒体信息", 16, true);
        heading.VerticalAlignment = VerticalAlignment.Center;
        labels.Children.Add(heading);
        var count = Muted("", 12);
        count.VerticalAlignment = VerticalAlignment.Center;
        count.Visibility = Visibility.Collapsed;
        labels.Children.Add(count);
        header.Children.Add(labels);

        var spinner = new ProgressRing
        {
            IsActive = false, Width = 16, Height = 16, Visibility = Visibility.Collapsed,
            VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Right
        };
        Grid.SetColumn(spinner, 1);
        header.Children.Add(spinner);
        section.Children.Add(header);

        var body = Stack(0);
        section.Children.Add(body);
        root = section;
        return new MediaInfoSectionView { Root = section, Body = body, Count = count, Spinner = spinner };
    }

    /// <summary>
    /// 当前条目 / 当前选中集的媒体信息。离线 Demo 使用与真实服务端相同的信息卡；
    /// 没有媒体源的目录、合集、直连地址和缺集场景整块不渲染，不留空标题占位。
    /// </summary>
    private UIElement MediaInformation(DemoMedia media)
    {
        if (model.DemoMode) return DemoMediaInformation(media);

        var itemId = media.Kind == "series"
            ? media.Episodes?.FirstOrDefault(x => x.Number == model.SelectedEpisode)?.MediaId
            : media.Id;
        if (media.IsUncollected || itemId is null || media.SourceUri is not null || media.Kind == "boxSet")
            return new StackPanel { Visibility = Visibility.Collapsed };

        if (media.FileSourceId is { } sourceId)
            return App.Core is { } core ? FileMediaInformation(core, sourceId, itemId) : new StackPanel { Visibility = Visibility.Collapsed };

        return App.Core?.Server is { } server
            ? ServerMediaInformation(server, itemId)
            : new StackPanel { Visibility = Visibility.Collapsed };
    }

    private static UIElement DemoMediaInformation(DemoMedia media)
    {
        var view = CreateMediaInfoSection(out var root);
        var groups = new List<MediaInfoGroup>
        {
            new("视频",
            [
                new("分辨率", "1920×1080 · 16:9"),
                new("编码", "H264 · High"),
                new("码率", "1.7 Mbps"),
                new("帧率", "23.976 fps"),
                new("动态范围", "SDR"),
                new("位深", "8 bit")
            ]),
            new("音频", [new("音轨", "日语 · AAC · stereo (2ch) · 48 kHz")]),
            new("文件",
            [
                new("容器", "MP4"),
                new("大小", "364.8 MB"),
                new("时长", MediaInfoLabel.Duration(media.DurationSeconds) ?? "23 分钟")
            ])
        };
        view.Body.Children.Add(MediaInfoCard(groups));
        return root;
    }

    private UIElement ServerMediaInformation(MediaServer server, string itemId)
    {
        var key = server.Profile.Id + ":" + server.Profile.UserId + ":" + itemId;
        var view = CreateMediaInfoSection(out var root);
        var disposed = false;
        CancellationTokenSource? cancellation = null;
        root.Unloaded += (_, _) => { disposed = true; cancellation?.Cancel(); cancellation?.Dispose(); cancellation = null; };

        void ShowBusy()
        {
            root.Visibility = Visibility.Visible;
            view.Spinner.IsActive = true;
            view.Spinner.Visibility = Visibility.Visible;
        }

        void Render(JsonElement file)
        {
            view.Spinner.IsActive = false;
            view.Spinner.Visibility = Visibility.Collapsed;
            var document = file.ValueKind == JsonValueKind.Object ? ParseMediaInfo(file) : null;
            if (document is null || document.Groups.Count == 0)
            {
                view.Body.Children.Clear();
                view.Count.Text = "";
                view.Count.Visibility = Visibility.Collapsed;
                root.Visibility = Visibility.Collapsed;
                return;
            }
            root.Visibility = Visibility.Visible;
            view.Count.Text = document.SourceCount > 1 ? $"共 {document.SourceCount} 个版本" : "";
            view.Count.Visibility = document.SourceCount > 1 ? Visibility.Visible : Visibility.Collapsed;
            view.Body.Children.Clear();
            view.Body.Children.Add(MediaInfoCard(document.Groups));
        }

        async void Load(bool force = false)
        {
            cancellation?.Cancel(); cancellation?.Dispose(); cancellation = new CancellationTokenSource();
            var token = cancellation.Token;
            var hasCached = !force && _fileInfoCache.ContainsKey(key);
            if (hasCached) Render(_fileInfoCache[key]); else ShowBusy();
            try
            {
                JsonElement file;
                if (hasCached) file = _fileInfoCache[key];
                else
                {
                    var info = await server.Request("media.fileInfo", new { itemId }, token);
                    file = info.GetProperty("fileInfo").Clone();
                    if (!_fileInfoCache.ContainsKey(key))
                    {
                        if (_fileInfoCache.Count >= 64 && _fileInfoCacheOrder.TryDequeue(out var oldest)) _fileInfoCache.Remove(oldest);
                        _fileInfoCacheOrder.Enqueue(key);
                    }
                    _fileInfoCache[key] = file;
                }
                if (disposed || token.IsCancellationRequested) return;
                Render(file);
            }
            catch (OperationCanceledException) { }
            catch (Exception ex)
            {
                if (disposed || token.IsCancellationRequested) return;
                view.Spinner.IsActive = false;
                view.Spinner.Visibility = Visibility.Collapsed;
                view.Count.Text = "";
                view.Count.Visibility = Visibility.Collapsed;
                root.Visibility = Visibility.Visible;
                view.Body.Children.Clear();
                var failure = Stack(8);
                failure.Children.Add(Muted("媒体信息加载失败：" + ex.Message, 12));
                var retry = new Button
                {
                    Content = "重试", Padding = new Thickness(10, 4, 10, 4), FontSize = 12,
                    HorizontalAlignment = HorizontalAlignment.Left
                };
                retry.Click += (_, _) => Load(true);
                failure.Children.Add(retry);
                view.Body.Children.Add(failure);
            }
        }

        root.Loaded += (_, _) => { disposed = false; Load(); };
        return root;
    }

    private UIElement FileMediaInformation(CoreRuntime core, string sourceId, string itemId)
    {
        var view = CreateMediaInfoSection(out var root);
        CancellationTokenSource? lifetime = null;
        async Task Load()
        {
            lifetime?.Cancel(); lifetime?.Dispose(); lifetime = new CancellationTokenSource();
            var token = lifetime.Token;
            root.Visibility = Visibility.Visible;
            view.Count.Text = "";
            view.Count.Visibility = Visibility.Collapsed;
            view.Spinner.IsActive = true;
            view.Spinner.Visibility = Visibility.Visible;
            try
            {
                var detail = await core.FileLibrary.Sdk.DetailAsync(sourceId, itemId, token);
                if (token.IsCancellationRequested) return;
                view.Spinner.IsActive = false;
                view.Spinner.Visibility = Visibility.Collapsed;
                if (detail.Assets.Length == 0)
                {
                    view.Body.Children.Clear();
                    root.Visibility = Visibility.Collapsed;
                    return;
                }
                var groups = detail.Assets.Select((asset, index) =>
                {
                    var rows = new List<MediaInfoRow> { new("路径", asset.RelativePath) };
                    if (MediaInfoLabel.Size(asset.Size) is { } size) rows.Add(new("大小", size));
                    var title = detail.Assets.Length > 1 ? $"版本 {index + 1}" : "文件";
                    if (!asset.Available) title += " · 文件不可用";
                    return new MediaInfoGroup(title, rows);
                }).ToArray();
                view.Body.Children.Clear();
                view.Body.Children.Add(MediaInfoCard(groups));
                view.Count.Text = detail.Assets.Length > 1 ? $"共 {detail.Assets.Length} 个版本" : "";
                view.Count.Visibility = detail.Assets.Length > 1 ? Visibility.Visible : Visibility.Collapsed;
            }
            catch (OperationCanceledException) { }
            catch (Exception ex)
            {
                if (token.IsCancellationRequested) return;
                view.Spinner.IsActive = false;
                view.Spinner.Visibility = Visibility.Collapsed;
                view.Body.Children.Clear();
                var failure = Stack(8);
                failure.Children.Add(Muted("媒体信息加载失败：" + ex.Message, 12));
                var retry = new Button
                {
                    Content = "重试", Padding = new Thickness(10, 4, 10, 4), FontSize = 12,
                    HorizontalAlignment = HorizontalAlignment.Left
                };
                retry.Click += (_, _) => _ = Load();
                failure.Children.Add(retry);
                view.Body.Children.Add(failure);
            }
        }
        root.Unloaded += (_, _) => { lifetime?.Cancel(); lifetime?.Dispose(); lifetime = null; };
        root.Loaded += (_, _) => _ = Load();
        return root;
    }

    /// <summary>
    /// 单张半透明信息卡：分组标题 + 可随窗口宽度换列的行网格（最小列宽 280，对齐 macOS）。
    /// </summary>
    private static Border MediaInfoCard(IReadOnlyList<MediaInfoGroup> groups)
    {
        var content = Stack(14);
        for (var i = 0; i < groups.Count; i++)
        {
            if (i > 0)
            {
                // Use the XAML ThemeResource style so the divider follows the window's
                // actual theme even when the user forces dark/light away from the system.
                var divider = new Border { Style = (Style)Application.Current.Resources["SettingsDividerStyle"], Margin = new Thickness(0) };
                content.Children.Add(divider);
            }
            var group = groups[i];
            var block = Stack(8);
            var title = Muted(group.Title, 12);
            title.FontWeight = FontWeights.SemiBold;
            block.Children.Add(title);
            var cells = group.Rows.Select(MediaInfoRowElement).ToArray();
            block.Children.Add(ResponsiveGrid.Create(cells, 280, 8, 8));
            content.Children.Add(block);
        }
        var card = Panel(content, new Thickness(12));
        card.CornerRadius = new CornerRadius(12);
        AutomationProperties.SetAutomationId(card, "MediaInfoCard");
        return card;
    }

    private static Grid MediaInfoRowElement(MediaInfoRow row)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(80) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var label = Muted(row.Label, 12);
        label.FontWeight = FontWeights.Medium;
        label.VerticalAlignment = VerticalAlignment.Top;
        grid.Children.Add(label);
        var value = Text(row.Value, 12);
        value.IsTextSelectionEnabled = true;
        value.VerticalAlignment = VerticalAlignment.Top;
        Grid.SetColumn(value, 1);
        grid.Children.Add(value);
        AutomationProperties.SetAutomationId(grid, "MediaInfoRow");
        return grid;
    }

    /// <summary>服务端 `media.fileInfo` → 与 macOS 相同的字段顺序、分组与省略规则。</summary>
    private static MediaInfoDocument ParseMediaInfo(JsonElement file)
    {
        var sourceCount = Math.Max(1, (int)Math.Round(InfoNumber(file, "sourceCount", 1)));
        var groups = new List<MediaInfoGroup>();

        if (file.TryGetProperty("video", out var video) && video.ValueKind == JsonValueKind.Object)
        {
            var rows = new List<MediaInfoRow>();
            AddInfoRow(rows, "分辨率", MediaInfoLabel.Resolution(InfoNumber(video, "width"), InfoNumber(video, "height")));
            if (MediaInfoLabel.Codec(InfoText(video, "codec")) is { } codec)
            {
                var profile = Clean(InfoText(video, "profile"));
                rows.Add(new MediaInfoRow("编码", profile is null ? codec : codec + " · " + profile));
            }
            AddInfoRow(rows, "码率", MediaInfoLabel.Bitrate(InfoNumber(video, "bitrate")));
            AddInfoRow(rows, "帧率", MediaInfoLabel.FrameRate(InfoNumber(video, "frameRate")));
            AddInfoRow(rows, "动态范围", MediaInfoLabel.DynamicRange(InfoText(video, "videoRangeType")));
            var color = string.Join(" · ", new[]
            {
                MediaInfoLabel.ColorPrimaries(InfoText(video, "colorPrimaries")),
                MediaInfoLabel.ColorTransfer(InfoText(video, "colorTransfer"))
            }.Where(value => value is not null));
            if (color.Length > 0) rows.Add(new MediaInfoRow("色彩", color));
            var depth = InfoNumber(video, "bitDepth");
            if (depth > 0) rows.Add(new MediaInfoRow("位深", (long)Math.Round(depth) + " bit"));
            if (InfoFlag(video, "isInterlaced")) rows.Add(new MediaInfoRow("扫描", "隔行"));
            if (rows.Count > 0) groups.Add(new MediaInfoGroup("视频", rows));
        }

        var audioRows = TrackRows(file, "audioTracks", "音轨", track =>
        {
            var parts = new List<string>();
            AppendInfoPart(parts, MediaInfoLabel.Language(InfoText(track, "language")));
            AppendInfoPart(parts, MediaInfoLabel.Codec(InfoText(track, "codec")));
            AppendInfoPart(parts, MediaInfoLabel.Channels(InfoNumberOrNull(track, "channels"), InfoText(track, "channelLayout")));
            AppendInfoPart(parts, MediaInfoLabel.SampleRate(InfoNumberOrNull(track, "sampleRate")));
            AppendInfoPart(parts, MediaInfoLabel.Bitrate(InfoNumber(track, "bitrate")));
            if (InfoFlag(track, "isDefault")) parts.Add("默认");
            return parts.Count > 0 ? string.Join(" · ", parts) : "—";
        });
        if (audioRows.Count > 0) groups.Add(new MediaInfoGroup("音频", audioRows));

        var subtitleRows = TrackRows(file, "subtitleTracks", "字幕", track =>
        {
            var parts = new List<string>();
            AppendInfoPart(parts, MediaInfoLabel.Language(InfoText(track, "language")));
            AppendInfoPart(parts, MediaInfoLabel.Codec(InfoText(track, "codec")));
            if (InfoFlag(track, "isExternal")) parts.Add("外挂");
            if (InfoFlag(track, "isForced")) parts.Add("强制");
            if (InfoFlag(track, "isDefault")) parts.Add("默认");
            return parts.Count > 0 ? string.Join(" · ", parts) : "—";
        });
        if (subtitleRows.Count > 0) groups.Add(new MediaInfoGroup("字幕", subtitleRows));

        var fileRows = new List<MediaInfoRow>();
        AddInfoRow(fileRows, "容器", MediaInfoLabel.Container(InfoText(file, "container")));
        AddInfoRow(fileRows, "大小", MediaInfoLabel.Size(InfoNumber(file, "sizeBytes")));
        AddInfoRow(fileRows, "时长", MediaInfoLabel.Duration(InfoNumberOrNull(file, "durationSeconds")));
        AddInfoRow(fileRows, "文件", Clean(InfoText(file, "fileName")));
        if (fileRows.Count > 0) groups.Add(new MediaInfoGroup("文件", fileRows));

        return new MediaInfoDocument(sourceCount, groups);
    }

    private static List<MediaInfoRow> TrackRows(JsonElement file, string property, string kind, Func<JsonElement, string> describe)
    {
        var rows = new List<MediaInfoRow>();
        if (!file.TryGetProperty(property, out var tracks) || tracks.ValueKind != JsonValueKind.Array) return rows;
        var list = tracks.EnumerateArray().ToArray();
        for (var i = 0; i < list.Length; i++)
        {
            var title = Clean(InfoText(list[i], "title"));
            var label = title ?? (list.Length > 1 ? $"{kind} {i + 1}" : kind);
            rows.Add(new MediaInfoRow(label, describe(list[i])));
        }
        return rows;
    }

    private static void AddInfoRow(List<MediaInfoRow> rows, string label, string? value)
    {
        if (!string.IsNullOrWhiteSpace(value)) rows.Add(new MediaInfoRow(label, value));
    }

    private static void AppendInfoPart(List<string> parts, string? value)
    {
        if (!string.IsNullOrWhiteSpace(value)) parts.Add(value);
    }

    private static string? Clean(string? raw) => string.IsNullOrWhiteSpace(raw) ? null : raw.Trim();

    private static string InfoText(JsonElement value, string name) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var field)
        && field.ValueKind is not (JsonValueKind.Null or JsonValueKind.Undefined) ? field.ToString() : "";

    private static double InfoNumber(JsonElement value, string name, double fallback = 0) =>
        InfoNumberOrNull(value, name) ?? fallback;

    private static double? InfoNumberOrNull(JsonElement value, string name)
    {
        if (value.ValueKind != JsonValueKind.Object || !value.TryGetProperty(name, out var field)) return null;
        if (field.ValueKind == JsonValueKind.Number && field.TryGetDouble(out var number)) return number;
        if (field.ValueKind is JsonValueKind.String or JsonValueKind.Number
            && double.TryParse(field.ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var parsed)) return parsed;
        return null;
    }

    private static bool InfoFlag(JsonElement value, string name) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var field) && field.ValueKind == JsonValueKind.True;
}
