using System.Globalization;

namespace OcPlayer.Windows.Features;

/// <summary>
/// 详情页「媒体信息」区块的格式化工具：服务端元数据 → 人读文本。
/// 与 macOS 的 MediaInfoLabel.swift 同口径；与播放器 HUD 的运行时信息是两套语义。
/// </summary>
internal static class MediaInfoLabel
{
    private static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;

    /// <summary>码率：≥1 Mbps 走小数，其余走 kbps。</summary>
    public static string? Bitrate(double bitsPerSecond)
    {
        if (!double.IsFinite(bitsPerSecond) || bitsPerSecond <= 0) return null;
        if (bitsPerSecond >= 1_000_000)
            return (bitsPerSecond / 1_000_000).ToString("0.0", Invariant) + " Mbps";
        return (long)(bitsPerSecond / 1_000) + " kbps";
    }

    /// <summary>文件大小：与 ByteCountFormatter 的文件口径一致（1000 进制、自适应两位小数）。</summary>
    public static string? Size(double bytes)
    {
        if (!double.IsFinite(bytes) || bytes <= 0) return null;
        string[] units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"];
        var value = bytes;
        var unit = 0;
        while (value >= 1000 && unit < units.Length - 1) { value /= 1000; unit++; }
        var format = unit == 0 ? "0" : value >= 100 ? "0.#" : "0.##";
        return value.ToString(format, Invariant) + " " + units[unit];
    }

    /// <summary>帧率：整数不带小数点，其余保留三位。</summary>
    public static string? FrameRate(double fps)
    {
        if (!double.IsFinite(fps) || fps <= 0) return null;
        var format = Math.Abs(fps - Math.Round(fps)) < 1e-9 ? "0" : "0.000";
        return fps.ToString(format, Invariant) + " fps";
    }

    /// <summary>分辨率：`3840×2160 · 16:9`；约分不出来时退小数（854×480 → 1.78:1）。</summary>
    public static string? Resolution(double width, double height)
    {
        if (!double.IsFinite(width) || !double.IsFinite(height) || width <= 0 || height <= 0) return null;
        var w = (long)Math.Round(width);
        var h = (long)Math.Round(height);
        if (w <= 0 || h <= 0) return null;
        var divisor = Gcd(w, h);
        var reducedWidth = w / divisor;
        var reducedHeight = h / divisor;
        var aspect = reducedWidth <= 50 && reducedHeight <= 50
            ? $"{reducedWidth}:{reducedHeight}"
            : (w / (double)h).ToString("0.00", Invariant) + ":1";
        return $"{w}×{h} · {aspect}";
    }

    private static long Gcd(long a, long b)
    {
        while (b != 0) (a, b) = (b, a % b);
        return Math.Abs(a);
    }

    /// <summary>声道：优先布局名并补实际声道数；没有布局只报声道数。</summary>
    public static string? Channels(double? count, string? layout)
    {
        var trimmedLayout = Trimmed(layout);
        var channels = count is { } value && double.IsFinite(value) && value > 0 ? (long)Math.Round(value) : (long?)null;
        return (trimmedLayout, channels) switch
        {
            (not null, { } actual) => $"{trimmedLayout} ({actual}ch)",
            (not null, null) => trimmedLayout,
            (null, { } actual) => $"{actual}ch",
            _ => null
        };
    }

    /// <summary>采样率：44100 → "44.1 kHz"、48000 → "48 kHz"。</summary>
    public static string? SampleRate(double? hertz)
    {
        if (hertz is not { } value || !double.IsFinite(value) || value <= 0) return null;
        var khz = value / 1000;
        return khz.ToString(Math.Abs(khz - Math.Round(khz)) < 1e-9 ? "0" : "0.0", Invariant) + " kHz";
    }

    /// <summary>动态范围：DOVI 前缀（含变体）统一归「杜比视界」，认不出的回原始串。</summary>
    public static string? DynamicRange(string? videoRangeType)
    {
        var raw = Trimmed(videoRangeType);
        if (raw is null) return null;
        var upper = raw.ToUpperInvariant();
        if (upper.StartsWith("DOVI", StringComparison.Ordinal)) return "杜比视界";
        return upper switch
        {
            "SDR" => "SDR",
            "HDR10" => "HDR10",
            "HDR10PLUS" or "HDR10+" => "HDR10+",
            "HLG" => "HLG",
            "HDR" => "HDR",
            "UNKNOWN" => null,
            _ => raw
        };
    }

    /// <summary>色彩原色：FFmpeg 侧的名字 → 人读标准名；认不出的回原始串（不猜）。</summary>
    public static string? ColorPrimaries(string? raw)
    {
        var value = Trimmed(raw);
        if (value is null) return null;
        return value.ToLowerInvariant() switch
        {
            "bt709" => "BT.709",
            "bt470bg" or "bt601" => "BT.601",
            "bt2020" or "bt2020nc" or "bt2020c" => "BT.2020",
            "smpte431" => "DCI-P3",
            "smpte432" => "Display P3",
            _ => value
        };
    }

    /// <summary>传输函数：PQ / HLG 是 HDR 的关键值；认不出的回原始串。</summary>
    public static string? ColorTransfer(string? raw)
    {
        var value = Trimmed(raw);
        if (value is null) return null;
        return value.ToLowerInvariant() switch
        {
            "smpte2084" => "PQ",
            "arib-std-b67" => "HLG",
            "bt709" => "BT.709",
            "bt470bg" or "bt601" => "BT.601",
            "iec61966-2-1" or "srgb" => "sRGB",
            "bt2020-10" or "bt2020-12" => "BT.2020",
            _ => value
        };
    }

    private static readonly Dictionary<string, string> LanguageAliases = new(StringComparer.OrdinalIgnoreCase)
    {
        ["zho"] = "zh", ["chi"] = "zh", ["cmn"] = "zh",
        ["eng"] = "en", ["jpn"] = "ja", ["kor"] = "ko",
        ["fre"] = "fr", ["fra"] = "fr", ["ger"] = "de", ["deu"] = "de",
        ["spa"] = "es", ["por"] = "pt", ["rus"] = "ru", ["ita"] = "it",
        ["ara"] = "ar", ["hin"] = "hi", ["tha"] = "th", ["vie"] = "vi",
        ["ind"] = "id", ["msa"] = "ms", ["may"] = "ms", ["tur"] = "tr",
        ["pol"] = "pl", ["dut"] = "nl", ["nld"] = "nl", ["swe"] = "sv",
        ["nor"] = "no", ["dan"] = "da", ["fin"] = "fi", ["cze"] = "cs", ["ces"] = "cs",
        ["hun"] = "hu", ["gre"] = "el", ["ell"] = "el", ["heb"] = "he", ["ukr"] = "uk",
        ["rum"] = "ro", ["ron"] = "ro", ["bul"] = "bg", ["hrv"] = "hr", ["srp"] = "sr",
        ["slk"] = "sk", ["slo"] = "sk", ["slv"] = "sl", ["lit"] = "lt", ["lav"] = "lv",
        ["est"] = "et", ["fil"] = "fil", ["tgl"] = "fil", ["ben"] = "bn", ["tam"] = "ta",
        ["tel"] = "te", ["mal"] = "ml", ["kan"] = "kn", ["mar"] = "mr", ["guj"] = "gu",
        ["pan"] = "pa", ["urd"] = "ur", ["fas"] = "fa", ["per"] = "fa", ["afr"] = "af",
        ["swa"] = "sw", ["khm"] = "km", ["lao"] = "lo", ["bur"] = "my", ["mya"] = "my",
        ["nep"] = "ne", ["sin"] = "si", ["alb"] = "sq", ["sqi"] = "sq", ["mac"] = "mk",
        ["mkd"] = "mk", ["bos"] = "bs", ["cat"] = "ca", ["eus"] = "eu", ["baq"] = "eu",
        ["glg"] = "gl", ["isl"] = "is", ["ice"] = "is", ["geo"] = "ka", ["kat"] = "ka",
        ["hye"] = "hy", ["arm"] = "hy", ["aze"] = "az", ["kaz"] = "kk", ["uzb"] = "uz",
        ["mon"] = "mn", ["tib"] = "bo", ["bod"] = "bo"
    };

    /// <summary>语言代码 → 本地化语言名（"jpn" → "日语"）；认不出回原串。</summary>
    public static string? Language(string? code)
    {
        var raw = Trimmed(code);
        if (raw is null) return null;
        var tag = raw.Replace('_', '-');
        if (LanguageAliases.TryGetValue(tag, out var alias)) tag = alias;
        try
        {
            var culture = CultureInfo.GetCultureInfo(tag);
            if (culture.DisplayName.Length > 0
                && !culture.EnglishName.StartsWith("Unknown Language", StringComparison.OrdinalIgnoreCase)
                && !culture.EnglishName.StartsWith("Unknown", StringComparison.OrdinalIgnoreCase))
                return culture.DisplayName;
        }
        catch (ArgumentException) { }
        return raw;
    }

    /// <summary>编码名统一大写（hevc → HEVC）。</summary>
    public static string? Codec(string? raw) => Trimmed(raw)?.ToUpperInvariant();

    /// <summary>容器格式统一大写（mkv → MKV）。</summary>
    public static string? Container(string? raw) => Codec(raw);

    /// <summary>时长：秒 → 「1 小时 27 分」；不足 1 小时 → 「44 分钟」。</summary>
    public static string? Duration(double? seconds)
    {
        if (seconds is not { } value || !double.IsFinite(value) || value <= 0) return null;
        var total = (long)(value / 60);
        if (total >= 60) return $"{total / 60} 小时 {total % 60} 分";
        return $"{Math.Max(total, 1)} 分钟";
    }

    private static string? Trimmed(string? raw) => string.IsNullOrWhiteSpace(raw) ? null : raw.Trim();
}
