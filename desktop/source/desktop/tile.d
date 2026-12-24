/// Tile: a pressable box around any content, that can be dragged.
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module desktop.tile;

import std.math : hypot;

import dentrite.access : AccessAction, AccessInfo, AccessRequest, Role, textOnly;
import dentrite.geom : Color, Insets, Point, Rect;
import dentrite.node : Constraints, CursorShape, DragAxes, Key, KeyEvent, Node, PaintContext, PointerEvent, PointerKind,
    Size;
import dentrite.widgets.button : ButtonStyle, PressBehavior;

/// Distance a press moves before it drags the tile.
private enum float dragStart = 8;

/// Box around one child in `ButtonStyle` `variant`, pressed anywhere its content does not take the press itself.
final class Tile : Node
{
    void delegate() onClick;         /// press handler
    void delegate(Point) onDrag;     /// hears the pointer while dragged, null keeps the tile from being dragged
    void delegate(bool) onDragEnd;   /// drag over, true when let go and false when cut short
    string variant;                  /// ButtonStyle variant
    string shortcut;                 /// key that presses it from anywhere, for screen readers
    bool square;                     /// as tall as the width it is given
    bool enabled = true;             /// asked for by `PressBehavior`
    private Point from;              /// where the press began
    private bool dragging;           /// the press became a drag

    mixin PressBehavior press;

    /// Wraps `child`, running `onClick`.
    this(Node child, string variant, void delegate() onClick)
    {
        this.variant = variant;
        this.onClick = onClick;
        add(child);
        interactive = true;
        focusable = true;
        cursor = CursorShape.pointer;
        // Up and down stay with the scroll view on a touch screen.
        drags = DragAxes.horizontal;
    }

    /// Runs the handler.
    void activate()
    {
        if (onClick !is null)
            onClick();
    }

    /// Switches the style variant.
    void setVariant(string v)
    {
        if (v == variant)
            return;
        variant = v;
        markNeedsLayout();
    }

    /// Drags once the press moved far enough, else presses like a button.
    override bool onPointer(ref const PointerEvent e)
    {
        switch (e.kind)
        {
        case PointerKind.down:
            from = e.pos;
            break;
        case PointerKind.move:
            if (pressed == false || onDrag is null)
                break;
            if (dragging == false && hypot(e.pos.x - from.x, e.pos.y - from.y) < dragStart)
                break;
            dragging = true;
            onDrag(e.pos);
            return true;
        case PointerKind.up:
            if (dragging)
            {
                endDrag(true);
                return true;
            }
            break;
        case PointerKind.cancel:
            endDrag(false);
            break;
        default:
        }
        return press.onPointer(e);
    }

    /// Ends a drag, `dropped` when let go.
    private void endDrag(bool dropped)
    {
        if (dragging == false)
            return;
        dragging = false;
        if (onDragEnd !is null)
            onDragEnd(dropped);
    }

    /// Ends a drag cut short.
    override void onDetach()
    {
        endDrag(false);
    }

    /// Button named by `accessName`.
    override void describe(ref AccessInfo a)
    {
        a.role = Role.button;
        a.label = accessName;
        a.shortcut = shortcut;
        a.leaf = textOnly(this);
        a.allow(AccessAction.click);
    }

    /// Child inside the style's padding, filling the tile.
    protected override Size performLayout(Constraints c)
    {
        if (square)
            c = Constraints(c.maxW, c.maxW, c.maxW, c.maxW);
        ButtonStyle s = tree.style!ButtonStyle(variant);
        Insets i = Insets.xy(s.padX, s.padY);
        Size cs = children[0].layout(c.deflate(i));
        children[0].offset = Point(i.left, i.top);
        return Size(cs.w + s.padX * 2, cs.h + s.padY * 2);
    }

    /// Background for the state, the child, then the focus ring.
    override void paint(ref PaintContext ctx, Point origin)
    {
        ButtonStyle s = ctx.style!ButtonStyle(variant);
        Rect r = Rect(origin.x, origin.y, size.w, size.h);
        Color fill = pressed && hovered ? s.fillPressed : hoverInside ? s.fillHover : s.fill;
        if (fill.a > 0)
            ctx.list.rect(r, fill, s.radius);
        paintChildren(ctx, origin);
        if (focusRing)
            ctx.list.rect(r.inset(1), Color.init, s.radius, s.focus, 1);
    }
}
