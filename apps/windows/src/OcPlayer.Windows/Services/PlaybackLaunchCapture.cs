using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;

namespace OcPlayer.Windows.Services;

internal static class PlaybackLaunchCapture
{
    public static PlaybackLaunchOrigin FromElement(
        FrameworkElement? element,
        double cornerRadius,
        string? artworkPath,
        ImageSource? previewImage = null)
    {
        if (element is not { IsLoaded: true, ActualWidth: > 0, ActualHeight: > 0 })
            return PlaybackLaunchOrigin.ForBackdrop(artworkPath, previewImage);

        if (element.XamlRoot?.Content is not FrameworkElement root
            || root.ActualWidth <= 0 || root.ActualHeight <= 0)
            return PlaybackLaunchOrigin.ForBackdrop(artworkPath, previewImage);

        try
        {
            var transform = element.TransformToVisual(root);
            var bounds = transform.TransformBounds(
                new global::Windows.Foundation.Rect(0, 0, element.ActualWidth, element.ActualHeight));
            var sourceRect = new LaunchRect(bounds.X, bounds.Y, bounds.Width, bounds.Height);
            var containerSize = new LaunchSize(root.ActualWidth, root.ActualHeight);
            return PlaybackLaunchOrigin.ForCard(sourceRect, containerSize, cornerRadius, artworkPath, previewImage);
        }
        catch (ArgumentException)
        {
            return PlaybackLaunchOrigin.ForBackdrop(artworkPath, previewImage);
        }
    }
}
