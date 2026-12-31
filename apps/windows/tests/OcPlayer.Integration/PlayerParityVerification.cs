using System.Text.Json;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Services;
using Windows.Graphics;

internal static partial class Program
{
    private static void VerifyPlayerParity(string directory)
    {
        var preferenceDirectory = Path.Combine(directory, "player-parity");
        Directory.CreateDirectory(preferenceDirectory);
        new PlaybackPreferences(1.3, 1.5, .67, true).Save(preferenceDirectory);
        var loaded = PlaybackPreferences.Load(preferenceDirectory);
        Assert(loaded.Rate == 1.5 && loaded.Volume == .67 && loaded.Muted && loaded.SubtitleScale == 1.3,
            "playback speed, independent mute, volume and subtitle scale survive a new preference load");
        (loaded with { Volume = .45 }).Save(preferenceDirectory);
        Assert(PlaybackPreferences.Load(preferenceDirectory).Muted, "changing saved volume does not erase the independent muted preference");
        var validated = new PlaybackPreferences(double.NaN, double.PositiveInfinity, double.NegativeInfinity).Validated();
        Assert(validated.SubtitleScale == 1 && validated.Rate == 1 && validated.Volume == .4,
            "nonfinite saved playback values recover to finite defaults");
        File.WriteAllText(Path.Combine(preferenceDirectory, "playback-preferences.json"), "{\"subtitleScale\":1.7}");
        loaded = PlaybackPreferences.Load(preferenceDirectory);
        Assert(loaded.SubtitleScale == 1.7 && loaded.Rate == 1 && loaded.Volume == .4 && !loaded.Muted,
            "legacy subtitle-only preferences migrate without losing subtitle scale");
        var chapters = new[] { new PlaybackChapter("冷开场", 0, 120), new PlaybackChapter("OP Part A", 120, 165),
            new PlaybackChapter("OP Part B", 165, 210), new PlaybackChapter("正片", 210, 1200),
            new PlaybackChapter("ED", 1200, 1290), new PlaybackChapter("下集预告", 1290, 1320) };
        var marks = PlaybackSkipMarks.FromChapters(chapters, 1320, false);
        Assert(marks.Single(m => m.Kind == "opening") is { Start: 120, End: 210 }, "adjacent OP chapters merge into one complete opening");
        Assert(marks.Single(m => m.Kind == "credits") is { Start: 1200, End: 1290 }, "ED ending preserves the following preview");
        Assert(!PlaybackSkipMarks.Matches("Cold Open", "opening") && !PlaybackSkipMarks.Matches("Intro End", "opening")
            && PlaybackSkipMarks.Matches("NCOP1", "opening") && PlaybackSkipMarks.Matches("片尾曲", "credits"),
            "chapter names honor keyword boundaries, end sentinels, numeric suffixes and CJK words");
        var movie = new[] { new PlaybackChapter("正片", 0, 6300), new PlaybackChapter("Credits", 6300, 7200) };
        Assert(PlaybackSkipMarks.FromChapters(movie, 7200, true).Any(m => m.Kind == "credits")
            && !PlaybackSkipMarks.FromChapters(movie, 7200, false).Any(m => m.Kind == "credits"),
            "movie credits accept the 900 second cap while episodes retain the 450 second cap");
        Assert(PlaybackSkipMarks.FromChapters(chapters, 0, false).Length == 0, "unknown durations never produce speculative skip regions");
        Assert(new PlaybackSkipMark("s", "opening", "mediaSegment", 0, 90).Rank > new PlaybackSkipMark("a", "opening", "aniskip", 0, 85).Rank
            && new PlaybackSkipMark("l", "opening", "learned", 0, 90).Rank > new PlaybackSkipMark("d", "opening", "danmaku", 0, 85).Rank,
            "server and learned intro signals outrank weaker alternatives");
        foreach (var (message, expected, alternate) in new[] { ("HTTP 401 unauthorized", "auth", false),
            ("Network connection reset", "network", true), ("Unsupported codec", "unsupported", true),
            ("HTTP 503 server error", "server", true), ("打开片源超时", "timeout", true), ("cancelled", "cancelled", false) })
        {
            var failure = PlaybackFailure.Classify(message);
            Assert(failure.Category == expected && failure.CanTryAlternateSource == alternate,
                $"playback {expected} failures use the matching recovery route");
        }
        VerifyPlaybackWindowGeometry();
        VerifyPlaybackLaunchTransition();
    }

    private static void VerifyPlaybackWindowGeometry()
    {
        var workArea = new RectInt32(0, 0, 1920, 1032);
        var original = new RectInt32(320, 140, 1280, 800);
        var viewport = new SizeInt32(1264, 792);

        var fit16x9 = PlaybackWindowGeometry.ComputeVideoFitBounds(original, viewport, workArea, 1920, 1080);
        Assert(fit16x9.Width == 1280 && fit16x9.Height == 719 && fit16x9.X == 320 && Math.Abs((fit16x9.Y + fit16x9.Height / 2.0) - (original.Y + original.Height / 2.0)) <= 1,
            "16:9 playback fit keeps the window centered around its pre-playback midpoint");

        var fitPortrait = PlaybackWindowGeometry.ComputeVideoFitBounds(new RectInt32(1400, 500, 1280, 800), viewport, workArea, 1080, 1920);
        Assert(fitPortrait.X >= workArea.X && fitPortrait.Y >= workArea.Y
            && fitPortrait.X + fitPortrait.Width <= workArea.X + workArea.Width
            && fitPortrait.Y + fitPortrait.Height <= workArea.Y + workArea.Height,
            "portrait playback fit clamps smoothly inside the monitor work area");

        var leftMonitor = new RectInt32(-1920, 0, 1920, 1040);
        var secondaryOrigin = new RectInt32(-1600, 120, 1280, 800);
        var fitSecondary = PlaybackWindowGeometry.ComputeVideoFitBounds(secondaryOrigin, viewport, leftMonitor, 2520, 1080);
        Assert(fitSecondary.X >= leftMonitor.X && fitSecondary.X + fitSecondary.Width <= leftMonitor.X + leftMonitor.Width
            && fitSecondary.Y >= leftMonitor.Y && fitSecondary.Y + fitSecondary.Height <= leftMonitor.Y + leftMonitor.Height,
            "multi-monitor playback fit honors negative monitor work-area coordinates");

        var untouchedRestore = PlaybackWindowGeometry.ComputeRestoreBounds(fit16x9, original, fit16x9, workArea);
        Assert(untouchedRestore == original,
            "leaving playback without dragging restores the exact pre-playback position and size");

        var dragged = new RectInt32(600, 260, fit16x9.Width, fit16x9.Height);
        var draggedRestore = PlaybackWindowGeometry.ComputeRestoreBounds(dragged, original, fit16x9, workArea);
        Assert(draggedRestore.Width == original.Width && draggedRestore.Height == original.Height
            && Math.Abs((draggedRestore.X + draggedRestore.Width / 2.0) - (dragged.X + dragged.Width / 2.0)) <= 1,
            "leaving playback after dragging restores the original size centered at the new window location");

        Assert(PlaybackWindowGeometry.EaseOutCubic(0) == 0 && PlaybackWindowGeometry.EaseOutCubic(1) == 1
            && Math.Abs(PlaybackWindowGeometry.EaseOutCubic(0.5) - 0.875) < 1e-9,
            "cubic ease-out curve matches expected endpoints and deceleration midpoint");

        var mid = PlaybackWindowGeometry.Interpolate(original, fit16x9, 0.5);
        Assert(PlaybackWindowGeometry.Interpolate(original, fit16x9, 0) == original
            && PlaybackWindowGeometry.Interpolate(original, fit16x9, 1) == fit16x9
            && mid.Height < original.Height && mid.Height > fit16x9.Height,
            "rect interpolation moves smoothly between start and target bounds");

        Assert(!PlaybackWindowGeometry.HasExternalBoundsChange(fit16x9, new RectInt32(fit16x9.X + 2, fit16x9.Y - 2, fit16x9.Width, fit16x9.Height))
            && PlaybackWindowGeometry.HasExternalBoundsChange(fit16x9, new RectInt32(fit16x9.X + 24, fit16x9.Y, fit16x9.Width, fit16x9.Height)),
            "external drag detection ignores minor DWM rounding while cancelling on real user moves");
    }

    private static void VerifyPlaybackLaunchTransition()
    {
        var container = new LaunchSize(1280, 800);
        var card = new LaunchRect(60, 520, 210, 118);

        Assert(PlaybackLaunchTiming.TryClampCardRect(card, container) == card,
            "in-bounds playback launch card rect is preserved verbatim");

        var partiallyVisible = new LaunchRect(1200, 520, 210, 118); // 80 / 210 = 38.1% visible
        Assert(PlaybackLaunchTiming.TryClampCardRect(partiallyVisible, container) == partiallyVisible,
            "partially visible playback card with at least 25% area keeps card-zoom origin");

        var mostlyOffscreen = new LaunchRect(1240, 520, 210, 118); // 40 / 210 = 19.0% visible
        Assert(PlaybackLaunchTiming.TryClampCardRect(mostlyOffscreen, container) is null,
            "mostly offscreen playback card degrades away from card zoom");

        Assert(PlaybackLaunchTiming.TryClampCardRect(new LaunchRect(10, 10, 16, 16), container) is null
            && PlaybackLaunchTiming.TryClampCardRect(new LaunchRect(double.NaN, 10, 200, 112), container) is null
            && PlaybackLaunchTiming.TryClampCardRect(card, new LaunchSize(0, 800)) is null,
            "tiny, non-finite, or empty-container launch rects are rejected");

        var cardOrigin = PlaybackLaunchOrigin.ForCard(card, container, 8, "https://example.test/thumb.jpg");
        Assert(cardOrigin.IsCardZoom && cardOrigin.SourceRect == card && cardOrigin.CornerRadius == 8 && cardOrigin.HasArtwork,
            "valid card rect with artwork produces a card-zoom launch origin");

        var degraded = PlaybackLaunchOrigin.ForCard(mostlyOffscreen, container, 8, "https://example.test/thumb.jpg");
        Assert(!degraded.IsCardZoom && degraded.Kind == PlaybackLaunchKind.Backdrop && degraded.HasArtwork,
            "offscreen card rect degrades cleanly to backdrop push-in");

        var noArt = PlaybackLaunchOrigin.ForCard(card, container, 8, "   ");
        Assert(noArt.Kind == PlaybackLaunchKind.Dark && !noArt.IsCardZoom && !noArt.HasArtwork,
            "missing artwork degrades cleanly to dark curtain");

        Assert(PlaybackLaunchTiming.MinimumHold(cardOrigin, animationsEnabled: true) == PlaybackLaunchTiming.CardZoomMinimumHold
            && PlaybackLaunchTiming.MinimumHold(cardOrigin, animationsEnabled: false) == TimeSpan.Zero
            && PlaybackLaunchTiming.MinimumHold(degraded, animationsEnabled: true) == TimeSpan.Zero
            && PlaybackLaunchTiming.MinimumHold(PlaybackLaunchOrigin.Dark, animationsEnabled: true) == TimeSpan.Zero
            && PlaybackLaunchTiming.MinimumHold(null, animationsEnabled: true) == TimeSpan.Zero,
            "minimum hold applies only to animated card-zoom launches");

        Assert(!PlaybackLaunchTiming.ShouldRevealSpinner(TimeSpan.FromMilliseconds(279))
            && PlaybackLaunchTiming.ShouldRevealSpinner(TimeSpan.FromMilliseconds(280)),
            "loading spinner stays hidden for instant launches under 280ms");

        Assert(PlaybackLaunchTiming.EaseOutQuart(0) == 0 && PlaybackLaunchTiming.EaseOutQuart(1) == 1
            && Math.Abs(PlaybackLaunchTiming.EaseOutQuart(0.5) - 0.9375) < 1e-9,
            "quartic ease-out curve matches expected endpoints and fast initial expansion");

        var full = new LaunchRect(0, 0, container.Width, container.Height);
        var mid = PlaybackLaunchTiming.InterpolateRect(card, full, 0.5);
        Assert(PlaybackLaunchTiming.InterpolateRect(card, full, 0) == card
            && PlaybackLaunchTiming.InterpolateRect(card, full, 1) == full
            && mid.Width > card.Width && mid.Width < full.Width && mid.X < card.X && mid.Y < card.Y,
            "launch rect interpolation expands smoothly from card frame to full window");
    }

    private static void VerifySubtitleRemoval(PlaybackSession session, OcpCoreClient core, string directory)
    {
        var path = Path.Combine(directory, "remove-subtitle.srt");
        File.WriteAllText(path, "1\n00:00:00,000 --> 23:00:00,000\nRemovable subtitle\n");
        var count = session.Tracks.GetArrayLength();
        var id = session.LoadSubtitle(path);
        Assert(session.Tracks.EnumerateArray().Any(t => t.GetProperty("id").GetInt64() == id && t.GetProperty("canRemove").GetBoolean()),
            "external subtitle imports expose the native removable flag");
        session.RemoveSubtitle(id);
        Assert(session.Tracks.GetArrayLength() == count && !session.Tracks.EnumerateArray().Any(t => t.GetProperty("id").GetInt64() == id),
            "subtitle removal deletes the native track and refreshes the menu immediately");
        using (var playback = core.Snapshot("playback"))
            Assert(playback.RootElement.GetProperty("subtitleTrack").ValueKind == JsonValueKind.Null,
                "removing the selected subtitle immediately clears its shared Core selection");
        var unselected = session.LoadSubtitle(path);
        var selected = session.LoadSubtitle(path);
        session.RemoveSubtitle(unselected);
        Assert(session.Tracks.GetArrayLength() == count + 1
            && !session.Tracks.EnumerateArray().Any(t => t.GetProperty("id").GetInt64() == unselected)
            && session.Tracks.EnumerateArray().Any(t => t.GetProperty("id").GetInt64() == selected && t.GetProperty("selected").GetBoolean()),
            "removing another external subtitle preserves the selected track");
        using (var playback = core.Snapshot("playback"))
            Assert(playback.RootElement.GetProperty("subtitleTrack").GetString() == selected.ToString(System.Globalization.CultureInfo.InvariantCulture),
                "unselected subtitle removal preserves the shared Core selection");
        session.RemoveSubtitle(selected);
        Assert(session.Tracks.GetArrayLength() == count, "successive subtitle removals leave the existing tracks intact");
    }
}
