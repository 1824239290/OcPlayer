using System.Text.Json;
using System.Xml.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using OcPlayer.Windows.Services;

namespace OcPlayer.Windows;

public sealed partial class PlayerView
{
    private sealed record OverlayComment(double Time, int Mode, uint Color, string Text);
    private sealed record ScheduledComment(int Id, OverlayComment Comment, int Lane, double Width);
    private Canvas? _danmakuCanvas;
    private readonly List<OverlayComment> _overlayComments = [];
    private readonly List<ScheduledComment> _overlaySchedule = [];
    private readonly Dictionary<int, (TextBlock Block, TranslateTransform Transform)> _overlayVisible = [];
    private readonly Stack<TextBlock> _overlayPool = new();
    private readonly Dictionary<uint, SolidColorBrush> _overlayBrushes = [];
    private readonly HashSet<int> _overlayActive = [];
    private readonly List<int> _overlayExpired = [];
    private RectangleGeometry? _overlayClip;
    private bool _useKernelDanmaku;
    private bool? _lastCanvasVisible;
    private double _lastCanvasOpacity = double.NaN;
    private double _overlayWidth, _overlayHeight;
    private double _lastOverlayPosition = double.NaN;
    private double _pendingResizeWidth = -1, _pendingResizeHeight = -1, _pendingResizeAt = -1;
    private const double OverlayLifetime = 8;
    private const int OverlayMaxActive = 400;
    private const int OverlayPoolCapacity = 200;

    private void InitializeDanmakuOverlay()
    {
        _danmakuCanvas = new Canvas { IsHitTestVisible = false };
        PlayerRoot.Children.Insert(PlayerRoot.Children.IndexOf(VideoPanel) + 1, _danmakuCanvas);
    }
    private void RecycleVisibleOverlay()
    {
        foreach (var entry in _overlayVisible.Values)
        {
            if (_overlayPool.Count < OverlayPoolCapacity) _overlayPool.Push(entry.Block);
        }
        _overlayVisible.Clear();
        _danmakuCanvas?.Children.Clear();
    }
    private void ClearDanmakuContent()
    {
        _session?.ClearDanmaku(); _overlayComments.Clear(); _overlaySchedule.Clear();
        _lastOverlayPosition = double.NaN;
        _pendingResizeWidth = _pendingResizeHeight = _pendingResizeAt = -1;
        RecycleVisibleOverlay();
    }
    private void DisposeDanmakuOverlay()
    {
        _overlayPool.Clear();
        _overlayBrushes.Clear();
    }
    private void ApplyDanmakuContent(string json)
    {
        if (_useKernelDanmaku) { _session!.LoadDanmakuJson(json); return; }
        _session?.ClearDanmaku();
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        var entries = root.ValueKind == JsonValueKind.Array ? root : root.TryGetProperty("comments", out var comments) ? comments : default;
        _overlayComments.Clear();
        if (entries.ValueKind != JsonValueKind.Array) throw new InvalidOperationException("弹幕 JSON 必须包含 comments 数组。");
        foreach (var value in entries.EnumerateArray())
        {
            var time = Json.Number(value, "time"); var mode = (int)Json.Number(value, "type"); var color = (uint)Json.Number(value, "color");
            var content = Json.First(value, "content", "text");
            if (time >= 0 && double.IsFinite(time) && mode is 1 or 4 or 5 && content.Length > 0)
                _overlayComments.Add(new(time, mode, color & 0xffffff, content));
        }
        _overlayComments.Sort((a, b) => a.Time.CompareTo(b.Time)); RebuildDanmakuOverlay();
    }
    private void ImportLocalDanmaku(string path)
    {
        if (_useKernelDanmaku) { _session!.LoadDanmaku(path); return; }
        if (Path.GetExtension(path).Equals(".xml", StringComparison.OrdinalIgnoreCase))
        {
            using var input = System.Xml.XmlReader.Create(path, new System.Xml.XmlReaderSettings { DtdProcessing = System.Xml.DtdProcessing.Prohibit, MaxCharactersInDocument = 64 * 1024 * 1024 });
            var document = XDocument.Load(input);
            var comments = document.Descendants("d").Select(x => (Parts: ((string?)x.Attribute("p") ?? "").Split(','), Text: x.Value))
                .Where(x => x.Parts.Length >= 4)
                .Select(x => new { time = double.TryParse(x.Parts[0], System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var t) ? t : -1,
                    type = int.TryParse(x.Parts[1], out var mode) ? mode : 0, color = uint.TryParse(x.Parts[3], out var c) ? c : 0xffffff, content = x.Text });
            ApplyDanmakuContent(JsonSerializer.Serialize(new { comments }));
        }
        else ApplyDanmakuContent(File.ReadAllText(path));
    }
    private static double EstimateCommentWidth(string text, double fontSize)
    {
        double factor = 0;
        foreach (var ch in text)
        {
            if (ch <= ' ') factor += 0.34;
            else if (ch < 0x80)
            {
                factor += ch is (>= 'A' and <= 'Z') or 'M' or 'W' or '@' or '%' or '#' ? 0.66
                    : ch is 'i' or 'l' or 'I' or '!' or '.' or ',' or ':' or ';' or '|' or '\'' ? 0.34
                    : 0.56;
            }
            else factor += 1.02;
        }
        return factor * fontSize + 8;
    }

    private SolidColorBrush GetOverlayBrush(uint color)
    {
        if (!_overlayBrushes.TryGetValue(color, out var brush))
        {
            if (_overlayBrushes.Count >= 256) _overlayBrushes.Clear();
            brush = new SolidColorBrush(global::Windows.UI.Color.FromArgb(255, (byte)(color >> 16), (byte)(color >> 8), (byte)color));
            _overlayBrushes[color] = brush;
        }
        return brush;
    }

    private void RebuildDanmakuOverlay()
    {
        _overlaySchedule.Clear();
        RecycleVisibleOverlay();
        _lastOverlayPosition = double.NaN;
        _pendingResizeWidth = _pendingResizeHeight = _pendingResizeAt = -1;
        if (_useKernelDanmaku || _danmakuCanvas is null) return;
        var p = CurrentDanmakuPreferences; _overlayWidth = PlayerRoot.ActualWidth; _overlayHeight = PlayerRoot.ActualHeight;
        _overlayClip ??= new RectangleGeometry();
        _overlayClip.Rect = new global::Windows.Foundation.Rect(0, 0, Math.Max(0, _overlayWidth), Math.Max(0, _overlayHeight));
        if (!ReferenceEquals(_danmakuCanvas.Clip, _overlayClip)) _danmakuCanvas.Clip = _overlayClip;
        var rows = Math.Max(1, (int)(_overlayHeight * p.DisplayArea / (p.FontSize * 1.5)));
        var scroll = new double[rows]; var top = new double[rows]; var bottom = new double[rows];
        Dictionary<string, double>? seen = p.MergeDuplicates ? new Dictionary<string, double>() : null;
        var count = 0;
        foreach (var comment in _overlayComments)
        {
            if (comment.Mode == 1 && p.BlockScroll || comment.Mode == 5 && p.BlockTop || comment.Mode == 4 && p.BlockBottom) continue;
            if (seen is not null)
            {
                if (seen.TryGetValue(comment.Text, out var previous) && comment.Time - previous < OverlayLifetime) continue;
                seen[comment.Text] = comment.Time;
            }
            var width = EstimateCommentWidth(comment.Text, p.FontSize);
            var lanes = comment.Mode == 1 ? scroll : comment.Mode == 5 ? top : bottom;
            var lane = -1;
            for (var j = 0; j < lanes.Length; j++)
            {
                if (lanes[j] <= comment.Time) { lane = j; break; }
            }
            if (lane < 0) { if (!p.AllowStacking) continue; lane = count % rows; }
            // Scrolling comments reserve until their tail clears the launch edge, with a minimum gap.
            lanes[lane] = comment.Time + (comment.Mode == 1 ? Math.Max(1.2, OverlayLifetime * (width + 32) / Math.Max(1, _overlayWidth + width)) : OverlayLifetime);
            _overlaySchedule.Add(new(count++, comment, lane, width));
        }
    }
    private void DrawDanmakuOverlay(double? presentationTimestamp = null)
    {
        if (_closed || _useKernelDanmaku || _danmakuCanvas is null || _session is null) return;
        var p = CurrentDanmakuPreferences;
        if (_lastCanvasVisible != p.Enabled)
        {
            _lastCanvasVisible = p.Enabled;
            _danmakuCanvas.Visibility = p.Enabled ? Visibility.Visible : Visibility.Collapsed;
        }
        if (_lastCanvasOpacity != p.Opacity)
        {
            _lastCanvasOpacity = p.Opacity;
            _danmakuCanvas.Opacity = p.Opacity;
        }
        if (!p.Enabled) return;
        if (_overlayComments.Count == 0 && _overlayVisible.Count == 0) return;
        var actualWidth = PlayerRoot.ActualWidth;
        var actualHeight = PlayerRoot.ActualHeight;
        if (_overlayWidth <= 0 || _overlayHeight <= 0)
        {
            if (actualWidth > 0 && actualHeight > 0) RebuildDanmakuOverlay();
        }
        else if (Math.Abs(_overlayWidth - actualWidth) > 1 || Math.Abs(_overlayHeight - actualHeight) > 1)
        {
            if (_overlayClip is not null)
                _overlayClip.Rect = new global::Windows.Foundation.Rect(0, 0, Math.Max(0, actualWidth), Math.Max(0, actualHeight));
            var now = _time.Elapsed.TotalSeconds;
            if (Math.Abs(_pendingResizeWidth - actualWidth) > 1 || Math.Abs(_pendingResizeHeight - actualHeight) > 1)
            {
                _pendingResizeWidth = actualWidth;
                _pendingResizeHeight = actualHeight;
                _pendingResizeAt = now;
            }
            else if (now - _pendingResizeAt >= 0.12)
            {
                RebuildDanmakuOverlay();
            }
        }
        else
        {
            _pendingResizeWidth = _pendingResizeHeight = _pendingResizeAt = -1;
        }
        if (_overlaySchedule.Count == 0 && _overlayVisible.Count == 0) return;
        var position = (presentationTimestamp is { } target ? _session.RenderPositionAt(target) : _session.RenderPositionSeconds) - _danmakuShift - _danmakuOffset;
        if (!double.IsNaN(_lastOverlayPosition) && Math.Abs(position - _lastOverlayPosition) < 1e-4 && _pendingResizeAt < 0) return;
        if (!double.IsNaN(_lastOverlayPosition) && Math.Abs(position - _lastOverlayPosition) > OverlayLifetime && _overlayVisible.Count > 0)
            RecycleVisibleOverlay();
        _lastOverlayPosition = position;
        // Use the continuous media clock between native progress reports; binary seek
        // still recreates the same comments after a seek or source change.
        var low = 0; var high = _overlaySchedule.Count;
        while (low < high) { var mid = (low + high) / 2; if (_overlaySchedule[mid].Comment.Time < position - OverlayLifetime) low = mid + 1; else high = mid; }
        var active = _overlayActive; active.Clear();
        for (var i = low; i < _overlaySchedule.Count && _overlaySchedule[i].Comment.Time <= position && active.Count < OverlayMaxActive; i++)
        {
            var scheduled = _overlaySchedule[i]; var item = scheduled.Comment; active.Add(scheduled.Id);
            var added = false;
            if (!_overlayVisible.TryGetValue(scheduled.Id, out var entry))
            {
                TextBlock text;
                TranslateTransform transform;
                if (_overlayPool.TryPop(out var pooled))
                {
                    text = pooled;
                    transform = (TranslateTransform)text.RenderTransform;
                }
                else
                {
                    transform = new TranslateTransform();
                    text = new TextBlock
                    {
                        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                        IsHitTestVisible = false,
                        UseLayoutRounding = false,
                        RenderTransform = transform
                    };
                    Canvas.SetLeft(text, 0);
                }
                text.Text = item.Text;
                text.FontSize = p.FontSize;
                text.Foreground = GetOverlayBrush(item.Color);
                var y = item.Mode == 4 ? _overlayHeight * p.DisplayArea - (scheduled.Lane + 1) * p.FontSize * 1.5 : scheduled.Lane * p.FontSize * 1.5;
                Canvas.SetTop(text, Math.Max(0, y));
                entry = (text, transform);
                _overlayVisible[scheduled.Id] = entry;
                _danmakuCanvas.Children.Add(text);
                added = true;
            }
            if (item.Mode == 1)
                entry.Transform.X = _overlayWidth - (position - item.Time) / OverlayLifetime * (_overlayWidth + scheduled.Width);
            else if (added)
                entry.Transform.X = (_overlayWidth - scheduled.Width) / 2;
        }
        _overlayExpired.Clear();
        foreach (var id in _overlayVisible.Keys) if (!active.Contains(id)) _overlayExpired.Add(id);
        if (_overlayExpired.Count == _overlayVisible.Count && _overlayVisible.Count > 0)
        {
            RecycleVisibleOverlay();
            return;
        }
        foreach (var id in _overlayExpired)
        {
            var entry = _overlayVisible[id];
            _danmakuCanvas.Children.Remove(entry.Block);
            _overlayVisible.Remove(id);
            if (_overlayPool.Count < OverlayPoolCapacity) _overlayPool.Push(entry.Block);
        }
    }
}
