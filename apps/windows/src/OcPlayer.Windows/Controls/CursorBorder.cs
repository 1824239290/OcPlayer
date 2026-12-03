using Microsoft.UI.Input;
using Microsoft.UI.Xaml.Controls;

namespace OcPlayer.Windows.Controls;

public sealed class CursorBorder : Grid
{
    internal InputCursor? Cursor
    {
        get => ProtectedCursor;
        set => ProtectedCursor = value;
    }
}
