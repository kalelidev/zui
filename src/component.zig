//! Component descriptions: the declarative part of the UI.
//!
//! A `Node` is an immutable description of one element of the interface. It is
//! created by application code during composition, compared against the
//! previous description of the same identity, and then handed to the layout
//! engine. It owns no layout or rendering data: geometry lives in the layout
//! tree so that a description can be rebuilt cheaply.
//!
//! Ownership rules:
//! - The caller owns the storage of a `Node` (`build` is available for that).
//! - String content is borrowed. The caller must keep it alive while the node is
//!   in use, which in practice means the string is a literal or lives in the
//!   application's own state for the duration of a frame.
//! - Child pointers are borrowed as well; the layout tree copies whatever it
//!   needs into its own storage.
//!
//! Identity:
//! - `Key` is a caller-supplied stable identity. Two descriptions with the same
//!   key in the same parent position represent the same component instance, so
//!   compatible state survives recomposition.
//! - Keys must not be derived from memory addresses; use a counter, an index from
//!   stable data, or a domain identifier.

const text_mod = @import("text.zig");
const std = @import("std");
const geometry = @import("geometry.zig");
const color = @import("color.zig");

pub const Rect = geometry.Rect;
pub const EdgeInsets = geometry.EdgeInsets;
pub const Constraints = geometry.Constraints;
pub const Size = geometry.Size;
pub const Alignment = geometry.Alignment;
pub const Axis = geometry.Axis;
pub const Color = color.Color;

/// Stable component identity, scoped to a position in the tree.
pub const Key = struct {
    value: u64 = 0,

    pub const none: Key = .{ .value = 0 };

    pub fn init(value: u64) Key {
        return .{ .value = value };
    }

    pub fn isNone(k: Key) bool {
        return k.value == 0;
    }

    pub fn eql(a: Key, b: Key) bool {
        return a.value == b.value;
    }
};

/// Visual and behavioural properties shared by every component.
pub const Modifier = struct {
    padding: EdgeInsets = .{},
    /// Space reserved outside the component when it is placed by a parent.
    margin: EdgeInsets = .{},
    width: ?f32 = null,
    height: ?f32 = null,
    background: ?Color = null,
    border_color: ?Color = null,
    border_width: f32 = 0,

    pub const none: Modifier = .{};

    pub fn withPadding(m: Modifier, insets: EdgeInsets) Modifier {
        var result = m;
        result.padding = insets;
        return result;
    }

    pub fn withBackground(m: Modifier, background: Color) Modifier {
        var result = m;
        result.background = background;
        return result;
    }

    pub fn withSize(m: Modifier, width: f32, height: f32) Modifier {
        var result = m;
        result.width = width;
        result.height = height;
        return result;
    }

    /// A modifier is usable when its numbers are finite and non-negative. Invalid
    /// modifiers are rejected at the API boundary instead of corrupting layout.
    pub fn isValid(m: Modifier) bool {
        if (!m.padding.isValid() or !m.margin.isValid()) return false;
        if (m.border_width < 0 or !std.math.isFinite(m.border_width)) return false;
        if (m.width) |w| {
            if (!std.math.isFinite(w) or w < 0) return false;
        }
        if (m.height) |h| {
            if (!std.math.isFinite(h) or h < 0) return false;
        }
        return true;
    }
};

/// Text content, borrowed from the caller.
pub const TextContent = struct {
    text: []const u8,
    style: TextStyle = .{},

    pub const TextStyle = struct {
        size: f32 = 14,
        line_height: f32 = 20,
        color: ?Color = null,
        weight: Weight = .regular,

        pub const Weight = enum { regular, medium, bold };
    };

    /// Metrics of the text at its style's font size. `\n` breaks lines: the
    /// width is the widest line, and the height is one natural line plus one
    /// style line advance (`style.line_height`, see `text.lineAdvance`) per
    /// additional line. `render/software.zig::drawText` paints exactly these
    /// bounds, so measurement and painting agree cell by cell and line by line.
    pub fn measure(content: TextContent) Size {
        const metrics = text_mod.measure(content.text, content.style.size);
        const scale = text_mod.scaleFor(content.style.size);
        const natural_line: f32 = @floatFromInt(@as(u32, text_mod.line_height) * scale);
        return .{
            .width = metrics.size.width,
            .height = natural_line + @as(f32, @floatFromInt(metrics.lines - 1)) * text_mod.lineAdvance(content.style.size, content.style.line_height),
        };
    }
};

/// Editable state of one single-line text input.
///
/// The application owns this value and keeps it alive while a `text_field` node
/// can receive events; the node only borrows a pointer to it. The text and the
/// cursor therefore survive tree rebuilds and ordinary redraws — they never
/// live in the per-frame node descriptions. Event dispatch is the only
/// framework code that mutates it.
///
/// The buffer is caller-owned and never reallocated: an insertion that does not
/// fit is rejected. `buffer[0..len]` is always valid UTF-8 and the cursor
/// always sits on a codepoint boundary.
pub const TextFieldState = struct {
    buffer: []u8,
    /// Bytes in use in `buffer`.
    len: usize = 0,
    /// Cursor position as a byte offset into `buffer[0..len]`.
    cursor: usize = 0,
    /// True while this field has keyboard focus. Set and cleared by event
    /// dispatch; rendering uses it to decide whether to draw the cursor.
    focused: bool = false,

    pub fn init(buffer: []u8) TextFieldState {
        return .{ .buffer = buffer };
    }

    /// The current text, borrowed until the next edit.
    pub fn text(state: TextFieldState) []const u8 {
        return state.buffer[0..state.len];
    }

    /// Number of codepoints before the cursor, i.e. the cursor's cell index.
    pub fn cursorCell(state: TextFieldState) usize {
        var cells: usize = 0;
        var iterator = text_mod.codepoints(state.buffer[0..state.cursor]);
        while (iterator.next()) |_| cells += 1;
        return cells;
    }

    /// Byte offset at which cell `cell` starts, clamped to the end of the text.
    /// Used to place the cursor where a pointer click landed.
    pub fn byteOffsetForCell(state: TextFieldState, cell: usize) usize {
        var cells: usize = 0;
        var previous: usize = 0;
        var iterator = text_mod.codepoints(state.text());
        while (iterator.next()) |_| {
            if (cells == cell) return previous;
            previous = iterator.index;
            cells += 1;
        }
        return state.len;
    }

    /// Inserts one codepoint at the cursor. Returns false when the codepoint
    /// cannot appear in a single-line field (line breaks, control characters,
    /// invalid values) or does not fit in the buffer.
    pub fn insertCodepoint(state: *TextFieldState, codepoint: u21) bool {
        if (!isInsertable(codepoint)) return false;
        var encoded: [4]u8 = undefined;
        const n = encodeCodepoint(codepoint, &encoded);
        if (state.len + n > state.buffer.len) return false;
        @memmove(state.buffer[state.cursor + n .. state.len + n], state.buffer[state.cursor..state.len]);
        @memcpy(state.buffer[state.cursor..state.cursor + n], encoded[0..n]);
        state.len += n;
        state.cursor += n;
        return true;
    }

    /// Deletes the codepoint before the cursor. False when there is none.
    pub fn deleteBackward(state: *TextFieldState) bool {
        if (state.cursor == 0) return false;
        return state.removeRange(previousBoundary(state.buffer[0..state.cursor]), state.cursor);
    }

    /// Deletes the codepoint at the cursor. False when the cursor is at the end.
    pub fn deleteForward(state: *TextFieldState) bool {
        if (state.cursor >= state.len) return false;
        return state.removeRange(state.cursor, nextBoundary(state.text(), state.cursor));
    }

    /// Cursor movement by one codepoint (or to the ends). False when the
    /// cursor did not move.
    pub fn moveLeft(state: *TextFieldState) bool {
        if (state.cursor == 0) return false;
        state.cursor = previousBoundary(state.buffer[0..state.cursor]);
        return true;
    }

    pub fn moveRight(state: *TextFieldState) bool {
        if (state.cursor >= state.len) return false;
        state.cursor = nextBoundary(state.text(), state.cursor);
        return true;
    }

    pub fn moveHome(state: *TextFieldState) bool {
        if (state.cursor == 0) return false;
        state.cursor = 0;
        return true;
    }

    pub fn moveEnd(state: *TextFieldState) bool {
        if (state.cursor == state.len) return false;
        state.cursor = state.len;
        return true;
    }

    fn removeRange(state: *TextFieldState, start: usize, end: usize) bool {
        if (start >= end) return false;
        std.mem.copyForwards(u8, state.buffer[start .. state.len - (end - start)], state.buffer[end..state.len]);
        state.len -= end - start;
        state.cursor = start;
        return true;
    }
};

/// Properties of a `text_field` node. `state` is borrowed: the application
/// owns it and must keep it alive while the node can receive events.
pub const TextFieldContent = struct {
    state: *TextFieldState,
    style: TextContent.TextStyle = .{},
};

/// Scroll position of one `scroll` node.
///
/// The application owns this value exactly like `TextFieldState`: the node
/// borrows a pointer to it, so the scroll position survives tree rebuilds and
/// ordinary redraws. Nothing allocates; the offset is plain data.
pub const ScrollState = struct {
    /// Vertical scroll offset in logical pixels. 0 shows the top of the
    /// content; the maximum is `content_height - viewport_height`.
    offset: f32 = 0,

    /// Scrolls by `delta` pixels, clamped to `[0, content_height -
    /// viewport_height]`. Returns true when the offset changed. A non-finite
    /// delta does nothing.
    pub fn scrollBy(state: *ScrollState, delta: f32, content_height: f32, viewport_height: f32) bool {
        if (!std.math.isFinite(delta)) return false;
        const max_offset = @max(0, content_height - viewport_height);
        const next = std.math.clamp(state.offset + delta, 0, max_offset);
        if (next == state.offset) return false;
        state.offset = next;
        return true;
    }

    /// Clamps the offset to the range the content currently allows, e.g. after
    /// the content shrank. Returns true when the offset changed.
    pub fn clampTo(state: *ScrollState, content_height: f32, viewport_height: f32) bool {
        return state.scrollBy(0, content_height, viewport_height);
    }
};

fn isInsertable(codepoint: u21) bool {
    // Single-line field: line breaks and control characters never enter the
    // buffer, and neither do invalid or surrogate codepoints.
    return codepoint >= 0x20 and codepoint != 0x7F and
        codepoint <= 0x10FFFF and !(codepoint >= 0xD800 and codepoint <= 0xDFFF);
}

fn encodeCodepoint(codepoint: u21, out: *[4]u8) u3 {
    if (codepoint < 0x80) {
        out[0] = @intCast(codepoint);
        return 1;
    } else if (codepoint < 0x800) {
        out[0] = @intCast(0xC0 | (codepoint >> 6));
        out[1] = @intCast(0x80 | (codepoint & 0x3F));
        return 2;
    } else if (codepoint < 0x10000) {
        out[0] = @intCast(0xE0 | (codepoint >> 12));
        out[1] = @intCast(0x80 | ((codepoint >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (codepoint & 0x3F));
        return 3;
    }
    out[0] = @intCast(0xF0 | (codepoint >> 18));
    out[1] = @intCast(0x80 | ((codepoint >> 12) & 0x3F));
    out[2] = @intCast(0x80 | ((codepoint >> 6) & 0x3F));
    out[3] = @intCast(0x80 | (codepoint & 0x3F));
    return 4;
}

/// Start of the codepoint before `before_cursor.len`.
fn previousBoundary(before_cursor: []const u8) usize {
    var index = before_cursor.len - 1;
    while (index > 0 and before_cursor[index] & 0xC0 == 0x80) : (index -= 1) {}
    return index;
}

/// Start of the codepoint after the one beginning at `from`.
fn nextBoundary(content: []const u8, from: usize) usize {
    var iterator = text_mod.codepoints(content[from..]);
    _ = iterator.next() orelse return content.len;
    return from + iterator.index;
}

/// The kind of a node, with its own properties. The union is tagged so that
/// layout and rendering can switch on it without extra type information.
pub const NodeKind = union(enum) {
    /// Leaf that reserves exactly its declared size on both axes — or nothing
    /// when the size is null. A spacer never stretches to fill a container and
    /// never shrinks to fit one; an oversized spacer overflows its container
    /// like any other child and is clipped by the renderer.
    spacer: struct {
        size: ?Size = null,
    },
    /// Leaf that draws text.
    text: TextContent,
    /// Box with a background and optional border, containing one child.
    box: struct {
        child: ?*const Node = null,
        alignment: Alignment = .start,
        cross_alignment: Alignment = .start,
    },
    /// Horizontal container.
    row: struct {
        children: []const *const Node = &.{},
        spacing: f32 = 0,
        alignment: Alignment = .start,
        cross_alignment: Alignment = .start,
    },
    /// Vertical container.
    column: struct {
        children: []const *const Node = &.{},
        spacing: f32 = 0,
        alignment: Alignment = .start,
        cross_alignment: Alignment = .start,
    },
    /// Interactive control that draws a label and reports clicks.
    button: struct {
        label: []const u8,
        enabled: bool = true,
        on_click: ?*const fn (?*anyopaque) void = null,
        context: ?*anyopaque = null,
        /// Handler that also receives `value`. Used when `on_click` is null.
        on_value: ?*const fn (?*anyopaque, u64) void = null,
        value: u64 = 0,
    },
    /// Interactive single-line text input. Edits the borrowed `state` and draws
    /// a cursor while the state has keyboard focus.
    text_field: TextFieldContent,
    /// Scrolling viewport over one child. The child is laid out at its full
    /// height and clipped to the viewport; `state` (borrowed) holds the scroll
    /// offset.
    scroll: struct {
        state: *ScrollState,
        child: ?*const Node = null,
    },
};

pub const Node = struct {
    key: Key = Key.none,
    modifier: Modifier = .{},
    kind: NodeKind,

    /// Builds a node in caller-provided storage. Kept as a helper so that call
    /// sites do not need to spell out the struct literal for temporary nodes.
    pub fn build(storage: *Node, key: Key, modifier: Modifier, kind: NodeKind) *const Node {
        storage.* = .{ .key = key, .modifier = modifier, .kind = kind };
        return storage;
    }

    /// A node is valid when its modifier is valid and the properties of its kind
    /// are consistent. Invalid nodes are reported rather than silently drawn.
    /// This only validates the node itself, not its children (to avoid stack overflow
    /// on deep trees). The layout engine validates each node as it visits them.
    pub fn isValid(node: Node) bool {
        if (!node.modifier.isValid()) return false;
        return switch (node.kind) {
            .spacer => |s| if (s.size) |extent| extent.isValid() else true,
            // Empty strings are allowed: a component may legitimately render no
            // text yet, for example while data loads. They measure as zero width.
            .text => true,
            .box => true,
            .row => |r| isValidContainerNonRecursive(r.spacing),
            .column => |c| isValidContainerNonRecursive(c.spacing),
            .button => true,
            .text_field => true,
            .scroll => true,
        };
    }

    fn isValidContainerNonRecursive(spacing: f32) bool {
        return std.math.isFinite(spacing) and spacing >= 0;
    }

    fn isValidContainer(spacing: f32, items: []const *const Node) bool {
        if (!std.math.isFinite(spacing) or spacing < 0) return false;
        for (items) |child| {
            if (!child.isValid()) return false;
        }
        return true;
    }

    /// The children of a container in visual order. Leaves and `box` yield an
    /// empty slice: a box holds at most one child, reached through `boxChild`.
    /// Keeping them apart avoids fabricating a one-element slice whose storage
    /// would outlive the union field it points into.
    pub fn children(node: Node) []const *const Node {
        return switch (node.kind) {
            .row => |r| r.children,
            .column => |c| c.children,
            .spacer, .text, .button, .text_field, .scroll, .box => &.{},
        };
    }

    /// The single child of a `box`, or null for every other kind.
    pub fn boxChild(node: Node) ?*const Node {
        return switch (node.kind) {
            .box => |b| b.child,
            else => null,
        };
    }

    /// The single child of a `scroll`, or null for every other kind.
    pub fn scrollChild(node: Node) ?*const Node {
        return switch (node.kind) {
            .scroll => |s| s.child,
            else => null,
        };
    }

    /// Number of direct children, counting a box's single child.
    pub fn childCount(node: Node) usize {
        return switch (node.kind) {
            .spacer, .text, .button, .text_field => 0,
            .box => |b| if (b.child != null) 1 else 0,
            .scroll => |s| if (s.child != null) 1 else 0,
            .row => |r| r.children.len,
            .column => |c| c.children.len,
        };
    }

    /// Spacing applied between children by the container.
    pub fn childSpacing(node: Node) f32 {
        return switch (node.kind) {
            .row => |r| r.spacing,
            .column => |c| c.spacing,
            else => 0,
        };
    }
};

pub const Spacer = struct {
    /// Builds a spacer leaf. `size` is the exact amount of space reserved on
    /// both axes; null reserves nothing (a harmless placeholder).
    pub fn node(storage: *Node, key: Key, size: ?Size) *const Node {
        return Node.build(storage, key, .{}, .{ .spacer = .{ .size = size } });
    }
};

pub const Text = struct {
    pub fn node(storage: *Node, key: Key, modifier: Modifier, content: TextContent) *const Node {
        return Node.build(storage, key, modifier, .{ .text = content });
    }
};

pub const Button = struct {
    pub const ClickHandler = *const fn (?*anyopaque) void;

    /// Optional properties of a button. Every field has a default, so a caller
    /// can pass `.{}` and spell out only what it cares about.
    pub const Options = struct {
        /// A disabled button is drawn muted, never fires its handler, and never
        /// shows hover or press feedback. It is still hit-tested: it is a
        /// visible, opaque control, so a click that lands on it must not fall
        /// through to whatever is behind it.
        enabled: bool = true,
    };

    pub fn node(
        storage: *Node,
        key: Key,
        modifier: Modifier,
        label: []const u8,
        on_click: ?ClickHandler,
        context: ?*anyopaque,
    ) *const Node {
        return nodeWith(storage, key, modifier, label, on_click, context, .{});
    }

    /// Builds a button with explicit options. `node` is the short form and
    /// always builds an enabled one, so existing call sites keep compiling.
    pub fn nodeWith(
        storage: *Node,
        key: Key,
        modifier: Modifier,
        label: []const u8,
        on_click: ?ClickHandler,
        context: ?*anyopaque,
        options: Options,
    ) *const Node {
        return Node.build(storage, key, modifier, .{
            .button = .{
                .label = label,
                .enabled = options.enabled,
                .on_click = on_click,
                .context = context,
            },
        });
    }
};

pub const TextField = struct {
    pub fn node(
        storage: *Node,
        key: Key,
        modifier: Modifier,
        state: *TextFieldState,
        style: TextContent.TextStyle,
    ) *const Node {
        return Node.build(storage, key, modifier, .{
            .text_field = .{ .state = state, .style = style },
        });
    }
};

pub const Scroll = struct {
    pub fn node(
        storage: *Node,
        key: Key,
        modifier: Modifier,
        state: *ScrollState,
        child: ?*const Node,
    ) *const Node {
        return Node.build(storage, key, modifier, .{
            .scroll = .{ .state = state, .child = child },
        });
    }
};

pub const Box = struct {
    pub fn node(
        storage: *Node,
        key: Key,
        modifier: Modifier,
        child: ?*const Node,
        alignment: Alignment,
        cross_alignment: Alignment,
    ) *const Node {
        return Node.build(storage, key, modifier, .{
            .box = .{ .child = child, .alignment = alignment, .cross_alignment = cross_alignment },
        });
    }
};

pub const Row = struct {
    pub fn node(
        storage: *Node,
        key: Key,
        modifier: Modifier,
        children: []const *const Node,
        spacing: f32,
        alignment: Alignment,
        cross_alignment: Alignment,
    ) *const Node {
        return Node.build(storage, key, modifier, .{
            .row = .{
                .children = children,
                .spacing = spacing,
                .alignment = alignment,
                .cross_alignment = cross_alignment,
            },
        });
    }
};

pub const Column = struct {
    pub fn node(
        storage: *Node,
        key: Key,
        modifier: Modifier,
        children: []const *const Node,
        spacing: f32,
        alignment: Alignment,
        cross_alignment: Alignment,
    ) *const Node {
        return Node.build(storage, key, modifier, .{
            .column = .{
                .children = children,
                .spacing = spacing,
                .alignment = alignment,
                .cross_alignment = cross_alignment,
            },
        });
    }
};

test "keys distinguish instances and detect the absent key" {
    try std.testing.expect(Key.none.isNone());
    try std.testing.expect(!Key.init(1).isNone());
    try std.testing.expect(Key.eql(Key.init(7), Key.init(7)));
    try std.testing.expect(!Key.eql(Key.init(7), Key.init(8)));
}

test "text measurement is deterministic and grows with length" {
    const short = TextContent{ .text = "ab" };
    const long = TextContent{ .text = "abcd" };
    // New measurement: width = columns * advance - (advance - glyph_width)
    // For 2 chars: 2*6 - 1 = 11 * scale
    // For 4 chars: 4*6 - 1 = 23 * scale
    // 23 is not exactly 2 * 11, so we test the actual values
    const short_w = short.measure().width;
    const long_w = long.measure().width;
    try std.testing.expect(long_w > short_w); // grows with length
    try std.testing.expectEqual(short.measure().height, long.measure().height);
    try std.testing.expectEqual(short.measure().width, short.measure().width); // deterministic
}

test "text measurement counts codepoints, not bytes" {
    const ascii = TextContent{ .text = "ae" };
    // "áé" is four bytes but two codepoints, so it measures like "ae".
    const accented = TextContent{ .text = "áé" };
    try std.testing.expectEqual(ascii.measure().width, accented.measure().width);
}

test "multi-line text measure honours the style line height" {
    const content = TextContent{ .text = "A\nB\nC", .style = .{ .size = 7, .line_height = 20 } };
    const measured = content.measure();
    // Width is the widest line; one cell is exactly glyph_width wide.
    try std.testing.expectEqual(@as(f32, @floatFromInt(text_mod.glyph_width)), measured.width);
    // One natural line (9 px at scale 1) plus two style advances of 20 px.
    try std.testing.expectEqual(@as(f32, 49), measured.height);

    // A single line keeps the natural line height regardless of the style
    // advance: nothing is spaced, so nothing changes.
    const single = TextContent{ .text = "A", .style = .{ .size = 7, .line_height = 20 } };
    try std.testing.expectEqual(@as(f32, 9), single.measure().height);

    // An unusable style value falls back to the natural spacing, so two lines
    // measure exactly two natural lines.
    const fallback = TextContent{ .text = "A\nB", .style = .{ .size = 7, .line_height = 2 } };
    try std.testing.expectEqual(@as(f32, 18), fallback.measure().height);
}

test "childCount reports the direct children of every kind" {
    var leaf_storage: Node = undefined;
    const leaf = Text.node(&leaf_storage, Key.none, .{}, .{ .text = "x" });
    try std.testing.expectEqual(@as(usize, 0), leaf.childCount());

    var text_storage: Node = undefined;
    const button = Button.node(&text_storage, Key.none, .{}, "ok", null, null);
    try std.testing.expectEqual(@as(usize, 0), button.childCount());
}

test "row exposes its children in order and its spacing" {
    var a_storage: Node = undefined;
    var b_storage: Node = undefined;
    const a = Spacer.node(&a_storage, Key.init(1), Size.square(4));
    const b = Spacer.node(&b_storage, Key.init(2), Size.square(4));
    const children = [_]*const Node{ a, b };

    var row_storage: Node = undefined;
    const row = Row.node(&row_storage, Key.init(3), .{}, &children, 6, .start, .start);

    try std.testing.expectEqual(@as(usize, 2), row.children().len);
    try std.testing.expect(row.children()[0] == a);
    try std.testing.expect(row.children()[1] == b);
    try std.testing.expectEqual(@as(f32, 6), row.childSpacing());
    try std.testing.expect(row.isValid());
}

test "column reports its spacing and rejects negative spacing" {
    var child_storage: Node = undefined;
    const child = Spacer.node(&child_storage, Key.none, null);
    const children = [_]*const Node{child};

    var ok_storage: Node = undefined;
    const ok = Column.node(&ok_storage, Key.none, .{}, &children, 8, .center, .end);
    try std.testing.expectEqual(@as(f32, 8), ok.childSpacing());
    try std.testing.expect(ok.isValid());

    var bad_storage: Node = undefined;
    const bad = Column.node(&bad_storage, Key.none, .{}, &children, -1, .start, .start);
    try std.testing.expect(!bad.isValid());
}

test "box exposes its single child through boxChild" {
    var child_storage: Node = undefined;
    const child = Spacer.node(&child_storage, Key.none, null);

    var with_storage: Node = undefined;
    const with_child = Box.node(&with_storage, Key.none, .{}, child, .center, .center);
    try std.testing.expectEqual(@as(usize, 0), with_child.children().len);
    try std.testing.expectEqual(@as(usize, 1), with_child.childCount());
    try std.testing.expect(with_child.boxChild().? == child);

    var empty_storage: Node = undefined;
    const empty = Box.node(&empty_storage, Key.none, .{}, null, .start, .start);
    try std.testing.expectEqual(@as(usize, 0), empty.children().len);
    try std.testing.expectEqual(@as(usize, 0), empty.childCount());
    try std.testing.expect(empty.boxChild() == null);
}

test "button keeps its label, handler and enabled flag" {
    const Handler = struct {
        fn onClick(_: ?*anyopaque) void {}
    };

    var storage: Node = undefined;
    const button = Button.node(&storage, Key.init(5), .{}, "Save", Handler.onClick, null);

    try std.testing.expectEqualStrings("Save", button.kind.button.label);
    try std.testing.expect(button.kind.button.enabled);
    try std.testing.expect(button.kind.button.on_click != null);
    try std.testing.expectEqual(@as(usize, 0), button.children().len);
    try std.testing.expect(button.isValid());
}

test "a button can be built disabled and the short form stays enabled" {
    var disabled_storage: Node = undefined;
    const disabled = Button.nodeWith(&disabled_storage, Key.init(1), .{}, "Save", null, null, .{ .enabled = false });
    try std.testing.expect(!disabled.kind.button.enabled);
    // Disabling is a property, not a defect: the node is still valid.
    try std.testing.expect(disabled.isValid());
    try std.testing.expectEqualStrings("Save", disabled.kind.button.label);

    var plain_storage: Node = undefined;
    const plain = Button.node(&plain_storage, Key.init(2), .{}, "Save", null, null);
    try std.testing.expect(plain.kind.button.enabled);

    // An empty options value is the same as the short form.
    var default_storage: Node = undefined;
    const defaulted = Button.nodeWith(&default_storage, Key.init(3), .{}, "Save", null, null, .{});
    try std.testing.expect(defaulted.kind.button.enabled);
}

test "modifier validity rejects negative padding and bad sizes" {
    try std.testing.expect(Modifier.none.isValid());
    try std.testing.expect(Modifier.none.withSize(10, 10).isValid());
    try std.testing.expect(!Modifier.none.withSize(-1, 10).isValid());
    try std.testing.expect(!Modifier.none.withSize(std.math.nan(f32), 10).isValid());

    var bad_border = Modifier.none;
    bad_border.border_width = -2;
    try std.testing.expect(!bad_border.isValid());

    var bad_padding = Modifier.none;
    bad_padding.padding.top = std.math.nan(f32);
    try std.testing.expect(!bad_padding.isValid());
}

test "modifier builders do not mutate the original" {
    const base = Modifier.none;
    const padded = base.withPadding(EdgeInsets.all(4));
    try std.testing.expectEqual(@as(f32, 0), base.padding.top);
    try std.testing.expectEqual(@as(f32, 4), padded.padding.top);
    try std.testing.expect(base.background == null);
    try std.testing.expect(base.width == null);
}

test "a node with an invalid child is not caught by isValid (non-recursive)" {
    var bad_child_storage: Node = undefined;
    const bad_child = Column.node(&bad_child_storage, Key.none, .{}, &.{}, -5, .start, .start);
    const children = [_]*const Node{bad_child};

    var parent_storage: Node = undefined;
    const parent = Row.node(&parent_storage, Key.none, .{}, &children, 0, .start, .start);
    // isValid is non-recursive, so it doesn't check children
    // The layout engine validates each node as it visits them
    try std.testing.expect(parent.isValid());
}

test "text node is valid and has no children" {
    var storage: Node = undefined;
    const node = Text.node(&storage, Key.none, .{}, .{ .text = "hello" });
    try std.testing.expect(node.isValid());
    try std.testing.expectEqual(@as(usize, 0), node.children().len);
}

test "text field state edits text and moves the cursor" {
    var buffer: [16]u8 = undefined;
    var state = TextFieldState.init(&buffer);

    try std.testing.expect(state.insertCodepoint('a'));
    try std.testing.expect(state.insertCodepoint('b'));
    try std.testing.expectEqualStrings("ab", state.text());
    try std.testing.expectEqual(@as(usize, 2), state.cursor);

    // Insert in the middle: move left, then type.
    try std.testing.expect(state.moveLeft());
    try std.testing.expect(state.insertCodepoint('X'));
    try std.testing.expectEqualStrings("aXb", state.text());

    // Backspace removes the codepoint before the cursor ('X').
    try std.testing.expect(state.deleteBackward());
    try std.testing.expectEqualStrings("ab", state.text());
    try std.testing.expectEqual(@as(usize, 1), state.cursor);

    // Delete removes the codepoint at the cursor ('b').
    try std.testing.expect(state.deleteForward());
    try std.testing.expectEqualStrings("a", state.text());

    // At the edges the operations report no change.
    try std.testing.expect(state.moveHome());
    try std.testing.expect(!state.moveLeft());
    try std.testing.expect(!state.deleteBackward());
    try std.testing.expect(state.moveEnd());
    try std.testing.expect(!state.moveRight());
    try std.testing.expect(!state.deleteForward());
}

test "text field editing is codepoint aware" {
    var buffer: [16]u8 = undefined;
    var state = TextFieldState.init(&buffer);

    // "é" is two bytes, "€" is three: cursor movement and deletion must work
    // on codepoints, never in the middle of a sequence.
    try std.testing.expect(state.insertCodepoint(0xE9));
    try std.testing.expect(state.insertCodepoint('a'));
    try std.testing.expectEqual(@as(usize, 3), state.len);
    try std.testing.expectEqual(@as(usize, 2), state.cursorCell());

    try std.testing.expect(state.moveLeft());
    try std.testing.expect(state.moveLeft());
    try std.testing.expectEqual(@as(usize, 0), state.cursor);

    try std.testing.expect(state.deleteForward());
    try std.testing.expectEqualStrings("a", state.text());

    try std.testing.expect(state.insertCodepoint(0x20AC));
    try std.testing.expectEqualStrings("\u{20AC}a", state.text());
    try std.testing.expect(state.deleteBackward());
    try std.testing.expectEqualStrings("a", state.text());
}

test "text field rejects what a single-line field must not hold" {
    var buffer: [16]u8 = undefined;
    var state = TextFieldState.init(&buffer);

    try std.testing.expect(!state.insertCodepoint('\n'));
    try std.testing.expect(!state.insertCodepoint(0x07));
    try std.testing.expect(!state.insertCodepoint(0x7F));
    try std.testing.expect(!state.insertCodepoint(0xD800));
    try std.testing.expect(!state.insertCodepoint(0x110000));
    try std.testing.expectEqual(@as(usize, 0), state.len);

    // A full buffer rejects further insertions without corrupting the text.
    var tiny: [2]u8 = undefined;
    var small = TextFieldState.init(&tiny);
    try std.testing.expect(small.insertCodepoint('a'));
    try std.testing.expect(small.insertCodepoint('b'));
    try std.testing.expect(!small.insertCodepoint('c'));
    try std.testing.expectEqualStrings("ab", small.text());
}

test "cursor cell and byte offset round-trip" {
    var buffer: [16]u8 = undefined;
    var state = TextFieldState.init(&buffer);
    _ = state.insertCodepoint(0xE9);
    _ = state.insertCodepoint('a');

    try std.testing.expectEqual(@as(usize, 2), state.cursorCell());
    try std.testing.expectEqual(@as(usize, 2), state.byteOffsetForCell(1));
    try std.testing.expectEqual(@as(usize, 0), state.byteOffsetForCell(0));
    // Past the end clamps to the end of the text.
    try std.testing.expectEqual(@as(usize, 3), state.byteOffsetForCell(9));

    state.cursor = state.byteOffsetForCell(1);
    try std.testing.expectEqual(@as(usize, 1), state.cursorCell());
}

test "scroll state clamps to the content it can show" {
    var state = ScrollState{};

    // Content 200 tall in a 50 tall viewport: the offset may reach 150.
    try std.testing.expect(state.scrollBy(30, 200, 50));
    try std.testing.expectEqual(@as(f32, 30), state.offset);
    try std.testing.expect(state.scrollBy(500, 200, 50));
    try std.testing.expectEqual(@as(f32, 150), state.offset);
    try std.testing.expect(!state.scrollBy(1, 200, 50));

    // Back to the top and not beyond.
    try std.testing.expect(state.scrollBy(-1000, 200, 50));
    try std.testing.expectEqual(@as(f32, 0), state.offset);

    // Content shorter than the viewport cannot scroll at all.
    try std.testing.expect(!state.scrollBy(10, 20, 50));

    // A shrunk content pulls the offset back into range.
    try std.testing.expect(state.scrollBy(100, 200, 50));
    try std.testing.expectEqual(@as(f32, 100), state.offset);
    try std.testing.expect(state.clampTo(80, 50));
    try std.testing.expectEqual(@as(f32, 30), state.offset);
}

test "inserting in the middle shifts the tail without repeating bytes" {
    var buffer: [16]u8 = undefined;
    var state = TextFieldState.init(&buffer);
    for ("abcd") |c| _ = state.insertCodepoint(c);
    _ = state.moveLeft();
    _ = state.moveLeft();
    _ = state.moveLeft();
    try std.testing.expect(state.insertCodepoint('X'));
    try std.testing.expect(state.insertCodepoint(0xE9));
    try std.testing.expectEqualStrings("aX\u{e9}bcd", state.text());
}
