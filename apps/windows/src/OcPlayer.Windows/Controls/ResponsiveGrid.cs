using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace OcPlayer.Windows.Controls;

/// <summary>按最小列宽自适应的网格，口径对齐 macOS EqualRowHeightGrid。</summary>
internal static class ResponsiveGrid
{
    public static Grid Create(IEnumerable<FrameworkElement> items, double minimumColumnWidth,
        double horizontalSpacing = 8, double verticalSpacing = 8, int maximumColumns = int.MaxValue)
    {
        var grid = new Grid { ColumnSpacing = horizontalSpacing, RowSpacing = verticalSpacing };
        foreach (var item in items) grid.Children.Add(item);
        var previousColumns = 0;
        void Arrange()
        {
            var width = grid.ActualWidth;
            var columns = width > 0
                ? Math.Clamp((int)((width + horizontalSpacing) / (minimumColumnWidth + horizontalSpacing)), 1, maximumColumns)
                : 1;
            if (columns == previousColumns) return;
            previousColumns = columns;
            grid.ColumnDefinitions.Clear();
            grid.RowDefinitions.Clear();
            for (var i = 0; i < columns; i++) grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            for (var i = 0; i < grid.Children.Count; i++)
            {
                if (i % columns == 0) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                var item = (FrameworkElement)grid.Children[i];
                Grid.SetColumn(item, i % columns);
                Grid.SetRow(item, i / columns);
            }
        }
        grid.SizeChanged += (_, _) => Arrange();
        grid.Loaded += (_, _) => Arrange();
        Arrange();
        return grid;
    }
}
