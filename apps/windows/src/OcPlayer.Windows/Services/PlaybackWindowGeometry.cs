using Windows.Graphics;

namespace OcPlayer.Windows.Services;

internal static class PlaybackWindowGeometry
{
    public const int ExternalDragTolerancePixels = 8;
    public const int UserMoveDetectionTolerancePixels = 6;

    public static RectInt32 ComputeVideoFitBounds(
        RectInt32 currentWindow,
        SizeInt32 viewportSize,
        RectInt32 workArea,
        uint videoWidth,
        uint videoHeight)
    {
        if (videoWidth == 0 || videoHeight == 0 || viewportSize.Width <= 0 || viewportSize.Height <= 0)
            return currentWindow;

        var borderWidth = Math.Max(0, currentWindow.Width - viewportSize.Width);
        var borderHeight = Math.Max(0, currentWindow.Height - viewportSize.Height);
        var aspect = (double)videoWidth / videoHeight;
        var targetWidth = Math.Min(
            Math.Max(Math.Max(720, 360 * aspect), viewportSize.Width),
            Math.Max(1, workArea.Width * .9 - borderWidth));
        var targetHeight = targetWidth / aspect;
        var maxHeight = Math.Max(1, workArea.Height * .9 - borderHeight);
        if (targetHeight > maxHeight)
        {
            targetHeight = maxHeight;
            targetWidth = targetHeight * aspect;
        }

        var desiredWidth = Math.Max(1, (int)Math.Round(targetWidth)) + borderWidth;
        var desiredHeight = Math.Max(1, (int)Math.Round(targetHeight)) + borderHeight;
        return CenterAndClamp(currentWindow, new SizeInt32(desiredWidth, desiredHeight), workArea);
    }

    public static RectInt32 ComputeRestoreBounds(
        RectInt32 currentWindow,
        RectInt32 originalBounds,
        RectInt32? lastFittedBounds,
        RectInt32 workArea)
    {
        if (lastFittedBounds is { } fitted &&
            (Math.Abs(currentWindow.X - fitted.X) > UserMoveDetectionTolerancePixels
             || Math.Abs(currentWindow.Y - fitted.Y) > UserMoveDetectionTolerancePixels))
        {
            return CenterAndClamp(currentWindow, new SizeInt32(originalBounds.Width, originalBounds.Height), workArea);
        }

        return ClampToWorkArea(originalBounds, workArea);
    }

    public static RectInt32 CenterAndClamp(RectInt32 anchor, SizeInt32 targetSize, RectInt32 workArea)
    {
        var width = Math.Max(1, targetSize.Width);
        var height = Math.Max(1, targetSize.Height);
        var x = (int)Math.Round(anchor.X + (anchor.Width - width) / 2.0);
        var y = (int)Math.Round(anchor.Y + (anchor.Height - height) / 2.0);
        return ClampToWorkArea(new RectInt32(x, y, width, height), workArea);
    }

    public static RectInt32 ClampToWorkArea(RectInt32 rect, RectInt32 workArea)
    {
        var width = Math.Max(1, rect.Width);
        var height = Math.Max(1, rect.Height);
        if (workArea.Width <= 0 || workArea.Height <= 0)
            return new RectInt32(rect.X, rect.Y, width, height);

        var maxX = workArea.X + Math.Max(0, workArea.Width - width);
        var maxY = workArea.Y + Math.Max(0, workArea.Height - height);
        var x = Math.Clamp(rect.X, workArea.X, maxX);
        var y = Math.Clamp(rect.Y, workArea.Y, maxY);
        return new RectInt32(x, y, width, height);
    }

    public static double EaseOutCubic(double progress)
    {
        var clamped = Math.Clamp(progress, 0.0, 1.0);
        var inverse = 1.0 - clamped;
        return 1.0 - inverse * inverse * inverse;
    }

    public static RectInt32 Interpolate(RectInt32 from, RectInt32 to, double easedProgress)
    {
        if (easedProgress <= 0.0) return from;
        if (easedProgress >= 1.0) return to;

        var fromRight = from.X + from.Width;
        var fromBottom = from.Y + from.Height;
        var toRight = to.X + to.Width;
        var toBottom = to.Y + to.Height;

        var left = (int)Math.Round(from.X + (to.X - from.X) * easedProgress);
        var top = (int)Math.Round(from.Y + (to.Y - from.Y) * easedProgress);
        var right = (int)Math.Round(fromRight + (toRight - fromRight) * easedProgress);
        var bottom = (int)Math.Round(fromBottom + (toBottom - fromBottom) * easedProgress);
        return new RectInt32(left, top, Math.Max(1, right - left), Math.Max(1, bottom - top));
    }

    public static bool HasExternalBoundsChange(RectInt32 expected, RectInt32 actual, int tolerance = ExternalDragTolerancePixels) =>
        Math.Abs(actual.X - expected.X) > tolerance
        || Math.Abs(actual.Y - expected.Y) > tolerance
        || Math.Abs(actual.Width - expected.Width) > tolerance
        || Math.Abs(actual.Height - expected.Height) > tolerance;
}
