namespace OcPlayer.Windows.Services;

internal readonly record struct LaunchRect(double X, double Y, double Width, double Height)
{
    public double Right => X + Width;
    public double Bottom => Y + Height;
    public double Area => Width > 0 && Height > 0 ? Width * Height : 0;
    public bool IsFinite => double.IsFinite(X) && double.IsFinite(Y) && double.IsFinite(Width) && double.IsFinite(Height);
}

internal readonly record struct LaunchSize(double Width, double Height)
{
    public bool IsValid => double.IsFinite(Width) && double.IsFinite(Height) && Width > 0 && Height > 0;
}

internal enum PlaybackLaunchKind
{
    Dark,
    Backdrop,
    CardZoom
}

internal sealed record PlaybackLaunchOrigin(
    PlaybackLaunchKind Kind,
    LaunchRect? SourceRect = null,
    double CornerRadius = 0,
    string? ArtworkPath = null,
    object? PreviewImage = null)
{
    public static PlaybackLaunchOrigin Dark { get; } = new(PlaybackLaunchKind.Dark);

    public bool IsCardZoom => Kind == PlaybackLaunchKind.CardZoom && SourceRect is not null;
    public bool HasArtwork => !string.IsNullOrWhiteSpace(ArtworkPath) || PreviewImage is not null;

    public static PlaybackLaunchOrigin ForBackdrop(string? artworkPath, object? previewImage = null)
    {
        var path = string.IsNullOrWhiteSpace(artworkPath) ? null : artworkPath.Trim();
        return path is not null || previewImage is not null
            ? new PlaybackLaunchOrigin(PlaybackLaunchKind.Backdrop, null, 0, path, previewImage)
            : Dark;
    }

    public static PlaybackLaunchOrigin ForCard(
        LaunchRect? sourceRect,
        LaunchSize containerSize,
        double cornerRadius,
        string? artworkPath,
        object? previewImage = null)
    {
        var path = string.IsNullOrWhiteSpace(artworkPath) ? null : artworkPath.Trim();
        if (path is null && previewImage is null) return Dark;

        var validRect = PlaybackLaunchTiming.TryClampCardRect(sourceRect, containerSize);
        if (validRect is not { } rect) return ForBackdrop(path, previewImage);

        var radius = double.IsFinite(cornerRadius) ? Math.Clamp(cornerRadius, 0, 48) : 0;
        return new PlaybackLaunchOrigin(PlaybackLaunchKind.CardZoom, rect, radius, path, previewImage);
    }
}

internal static class PlaybackLaunchTiming
{
    public static readonly TimeSpan CardZoomDuration = TimeSpan.FromMilliseconds(260);
    public static readonly TimeSpan BackdropSettleDuration = TimeSpan.FromMilliseconds(260);
    public static readonly TimeSpan CurtainDismissDuration = TimeSpan.FromMilliseconds(180);
    public static readonly TimeSpan SpinnerRevealDuration = TimeSpan.FromMilliseconds(180);
    public static readonly TimeSpan CardZoomMinimumHold = TimeSpan.FromMilliseconds(220);
    public static readonly TimeSpan SpinnerRevealDelay = TimeSpan.FromMilliseconds(280);

    public const double MinimumCardDimension = 24.0;
    public const double MinimumVisibleAreaRatio = 0.25;
    public const double BackdropInitialScale = 1.04;

    public static LaunchRect? TryClampCardRect(LaunchRect? rect, LaunchSize containerSize)
    {
        if (rect is not { } source || !source.IsFinite || !containerSize.IsValid) return null;
        if (source.Width < MinimumCardDimension || source.Height < MinimumCardDimension) return null;

        var visibleLeft = Math.Max(0, source.X);
        var visibleTop = Math.Max(0, source.Y);
        var visibleRight = Math.Min(containerSize.Width, source.Right);
        var visibleBottom = Math.Min(containerSize.Height, source.Bottom);
        var visibleWidth = visibleRight - visibleLeft;
        var visibleHeight = visibleBottom - visibleTop;
        if (visibleWidth <= 0 || visibleHeight <= 0) return null;

        var sourceArea = source.Area;
        if (sourceArea <= 0) return null;
        var visibleRatio = (visibleWidth * visibleHeight) / sourceArea;
        return visibleRatio >= MinimumVisibleAreaRatio ? source : null;
    }

    public static TimeSpan MinimumHold(PlaybackLaunchOrigin? origin, bool animationsEnabled) =>
        animationsEnabled && origin is { IsCardZoom: true } ? CardZoomMinimumHold : TimeSpan.Zero;

    public static bool ShouldRevealSpinner(TimeSpan elapsed) => elapsed >= SpinnerRevealDelay;

    public static double EaseOutQuart(double progress)
    {
        var clamped = Math.Clamp(progress, 0.0, 1.0);
        var inverse = 1.0 - clamped;
        var inverseSq = inverse * inverse;
        return 1.0 - inverseSq * inverseSq;
    }

    public static LaunchRect InterpolateRect(LaunchRect from, LaunchRect to, double easedProgress)
    {
        var p = Math.Clamp(easedProgress, 0.0, 1.0);
        return new LaunchRect(
            from.X + (to.X - from.X) * p,
            from.Y + (to.Y - from.Y) * p,
            Math.Max(1.0, from.Width + (to.Width - from.Width) * p),
            Math.Max(1.0, from.Height + (to.Height - from.Height) * p));
    }
}
