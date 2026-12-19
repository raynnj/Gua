using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace Gua.App.Controls;

/// <summary>
/// 轻量流式换行布局面板（替代仅限 ItemsControl 内部使用的 ItemsWrapGrid）。
/// </summary>
public sealed class WrapPanel : Panel
{
    public double HorizontalSpacing { get; set; }
    public double VerticalSpacing { get; set; }

    protected override Size MeasureOverride(Size availableSize)
    {
        var maxWidth = double.IsInfinity(availableSize.Width) ? double.MaxValue : availableSize.Width;
        double curX = 0;
        double curY = 0;
        double rowHeight = 0;
        double measuredWidth = 0;

        foreach (var child in Children)
        {
            child.Measure(new Size(maxWidth, double.PositiveInfinity));
            var sz = child.DesiredSize;

            if (curX > 0 && curX + HorizontalSpacing + sz.Width > maxWidth)
            {
                measuredWidth = Math.Max(measuredWidth, curX);
                curX = 0;
                curY += rowHeight + VerticalSpacing;
                rowHeight = 0;
            }

            if (curX > 0) curX += HorizontalSpacing;
            curX += sz.Width;
            rowHeight = Math.Max(rowHeight, sz.Height);
        }

        measuredWidth = Math.Max(measuredWidth, curX);
        return new Size(measuredWidth, curY + rowHeight);
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        var maxWidth = finalSize.Width;
        double curX = 0;
        double curY = 0;
        double rowHeight = 0;

        foreach (var child in Children)
        {
            var sz = child.DesiredSize;
            if (curX > 0 && curX + HorizontalSpacing + sz.Width > maxWidth)
            {
                curX = 0;
                curY += rowHeight + VerticalSpacing;
                rowHeight = 0;
            }

            if (curX > 0) curX += HorizontalSpacing;
            child.Arrange(new Rect(curX, curY, sz.Width, sz.Height));
            curX += sz.Width;
            rowHeight = Math.Max(rowHeight, sz.Height);
        }

        return new Size(finalSize.Width, Math.Max(finalSize.Height, curY + rowHeight));
    }
}
