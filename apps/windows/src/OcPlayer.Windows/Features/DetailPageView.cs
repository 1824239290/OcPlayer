using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OcPlayer.Windows.Preview;

namespace OcPlayer.Windows.Features;

// Background metadata updates keep the foreground attached to the compositor.
// Only regions whose displayed data changed replace their content.
internal sealed class DetailPageView(string mediaId, string kind) : Grid
{
    private Action<DemoMedia>? _refresh;
    public bool CanRefresh(DemoMedia media) => media.Id == mediaId && media.Kind == kind;
    public void Initialize(Action<DemoMedia> refresh, DemoMedia media)
    {
        _refresh = refresh;
        refresh(media);
    }
    public void Refresh(DemoMedia media) => _refresh?.Invoke(media);
}

internal sealed class DetailRegion : ContentControl
{
    private object? _key;
    public DetailRegion()
    {
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
    }
    public void Set(object key, Func<UIElement> build)
    {
        if (Equals(_key, key)) return;
        _key = key;
        Content = build();
    }
    // Interactive controls already display this state; record it without
    // replacing them so a later identical refresh can retain their images.
    public void UpdateKey(object key) => _key = key;
}

// Record arrays are newly allocated by JSON projection even for identical data.
internal readonly struct DetailSequence<T>(IEnumerable<T> items) : IEquatable<DetailSequence<T>>
{
    private readonly T[] _items = items.ToArray();
    public bool Equals(DetailSequence<T> other) => (_items ?? []).SequenceEqual(other._items ?? []);
    public override bool Equals(object? value) => value is DetailSequence<T> other && Equals(other);
    public override int GetHashCode() => _items?.Length ?? 0;
}
