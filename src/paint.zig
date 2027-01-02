//! Paint: turns a layout model into drawing calls.
//!
//! This is the bridge between `layout.zig` (geometry) and a renderer (pixels).
//! It walks the placed nodes in order and issues the primitives each component
//! needs. Keeping it separate means layout stays renderer-independent and the
//! renderer stays unaware of components, as `ARCHITECTURE.md` requires.
//!
//! Order: nodes are painted in the order `layout` produced them, which is
//! parents before children, so a child always draws over its parent's
//! background.
//!
//! Ownership: nothing here allocates; it only reads the model and the theme.

const std = @import("std");
const geometry = @import("geometry.zig");
const color = @import("color.zig");
const component = @import("component.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const text = @import("text.zig");
const software = @import("render/software.zig");
const events_mod = @import("events.zig");

pub const Interaction = events_mod.Interaction;

pub const Rect = geometry.Rect;
pub const Point = geometry.Point;
pub const EdgeInsets = geometry.EdgeInsets;
pub const Color = color.Color;
pub const Theme = theme_mod.Theme;
pub const Model = layout.Model;
pub const Node = component.Node;
pub const Renderer = software.Renderer;

/// Paints `model` into `renderer` using `theme`, rendering hover and press
/// feedback from `interaction`.
pub fn paint(model: Model, renderer: *Renderer, theme: Theme, interaction: Interaction) void {
    for (model.items) |item| {
        paintNode(item, renderer, theme, interaction);
    }
}

fn paintNode(item: layout.Placed, renderer: *Renderer, theme: Theme, interaction: Interaction) void {
    const node = item.node;

    // Pop clips until we reach this node's depth. This keeps the stack
    // aligned with the flat layout model: a sibling at the same depth
    // replaces its predecessor's clip, and a child adds on top.
    while (renderer.clip_stack.items.len > item.depth) {
        renderer.popClip();
    }

    // Background, button surface and border come first: they belong to the
    // border box, not to the content box. They are drawn before the content
    // clip is pushed so padding and borders are never clipped.
    // The button surface is the button's default background; an explicit
    // `modifier.background` is drawn after it and therefore wins.
    if (node.kind == .button) {
        renderer.fillRect(item.rect, buttonSurface(node, theme, interaction));
    }
    if (node.modifier.background) |background| {
        renderer.fillRect(item.rect, background);
    }
    if (node.modifier.border_width > 0) {
        const border_color = node.modifier.border_color orelse theme.palette.border;
        renderer.strokeRect(item.rect, EdgeInsets.all(node.modifier.border_width), border_color);
    }

    // Push the content clip so children and text are clipped to the content
    // box. A collapsed content box pushes an empty clip, so its own content
    // and its children draw nothing — consistent with `hitTest`, which cannot
    // target nodes whose `item.clip` is empty.
    _ = renderer.pushClip(item.content);

    switch (node.kind) {
        .spacer => {},
        .text => |content| {
            renderer.drawText(
                item.content.origin(),
                content.text,
                content.style.color orelse theme.palette.on_background,
                content.style.size,
                content.style.line_height,
            );
        },
        .text_field => |field| {
            paintTextField(renderer, item.content, field, theme);
        },
        .button => |button| {
            // The surface is painted in the border-box phase above, so it
            // covers the whole box instead of being clipped to the content
            // box. Only the label belongs to the content phase.
            // The label contrasts with the surface that is actually painted:
            // the default primary surface carries `on_primary`, while an
            // explicit `modifier.background` wins over the surface and
            // therefore needs `on_background` to stay readable.
            const label_base = if (node.modifier.background != null)
                theme.palette.on_background
            else
                theme.palette.on_primary;
            const label_color = if (button.enabled)
                label_base
            else
                label_base.withAlpha(128);

            // The label is centred inside the content box. `layout.zig` reserves
            // `button_padding` for it, so drawing at the content origin instead
            // would pin the text to the top-left corner.
            // Labels are single-line in practice; when one does contain a line
            // break it must advance exactly like layout measured it, which uses
            // the default text style.
            const label_content = component.TextContent{ .text = button.label };
            const label_size = text.measureSize(button.label, theme.body.size);
            const label_x = item.content.x + geometry.Alignment.center.offset(item.content.width, label_size.width);
            const label_y = item.content.y + geometry.Alignment.center.offset(item.content.height, label_size.height);
            renderer.drawText(
                geometry.Point.init(label_x, label_y),
                button.label,
                label_color,
                theme.body.size,
                label_content.style.line_height,
            );
        },
        // Containers and boxes draw nothing themselves; their children are
        // separate entries in the model.
        .box, .row, .column, .scroll => {},
    }
}

/// The button's surface colour: the palette primary, carrying the interaction
/// feedback — lighter under the pointer, darker while actively pressed, muted
/// when disabled. Painted on the border box, like any background.
fn buttonSurface(node: *const Node, theme: Theme, interaction: Interaction) Color {
    const button = node.kind.button;
    var surface = theme.palette.primary;
    if (!button.enabled) {
        surface = mix(surface, theme.palette.background, 0.5);
    } else if (isPressed(interaction, node)) {
        // Dark enough to read as "held down" at a glance. The previous 0.18
        // moved the primary colour by barely a fifth of a shade, which on a
        // filled button was easy to miss entirely.
        surface = mix(surface, Color.black, 0.28);
    } else if (isHovered(interaction, node)) {
        // Light enough to read as "the pointer is on me". 0.12 was measurable
        // but not visible on a large filled button.
        surface = mix(surface, Color.white, 0.22);
    }
    return surface;
}

/// Paints a single-line text field: the visible window of its text plus, while
/// the field has keyboard focus, the text cursor. The window scrolls just
/// enough to keep the cursor cell visible; the clip stack already limits
/// everything to the content box.
fn paintTextField(renderer: *Renderer, content: Rect, field: component.TextFieldContent, theme: Theme) void {
    const state = field.state;
    const style = field.style;
    const fill = style.color orelse theme.palette.on_background;

    const scale = text.scaleFor(style.size);
    const cell_width: f32 = @floatFromInt(@as(u32, text.advance) * scale);
    const ink_width: f32 = @floatFromInt(@as(u32, text.glyph_width) * scale);
    const glyph_line: f32 = @floatFromInt(@as(u32, text.glyph_height) * scale);

    // Same geometry the renderer's line drawing uses, and the same distinction
    // between the two positions (see `render/software.zig::drawText`): the fit
    // decision is made against `content.x`, where layout placed the field, while
    // the glyphs are blitted on a whole pixel at `x0`. Rounding first would push
    // the last cell past the clip and drop it whenever the field lands on a
    // fractional coordinate.
    const x0 = @round(content.x);
    const clip_right = @min(content.x + content.width, renderer.currentClip().right());

    // How many cells fit with their whole ink inside the box.
    var fit: usize = 0;
    var edge = content.x;
    while (edge + ink_width <= clip_right) : (fit += 1) {
        edge += cell_width;
    }

    // Scroll just enough to keep the cursor on the last visible cell.
    const caret_cell = state.cursorCell();
    const offset: usize = if (state.focused and fit > 0 and caret_cell >= fit)
        caret_cell + 1 - fit
    else
        0;

    // Byte range of the visible window.
    var start_byte: usize = state.len;
    var end_byte: usize = state.len;
    {
        var cell: usize = 0;
        var previous: usize = 0;
        var iterator = text.codepoints(state.text());
        while (iterator.next()) |_| {
            if (cell == offset) start_byte = previous;
            if (cell == offset + fit) {
                end_byte = previous;
                break;
            }
            previous = iterator.index;
            cell += 1;
        }
    }

    // The exact origin, not `x0`: `drawText` makes its own fit decision against
    // the position it is given, so handing it a pre-rounded x would round the
    // origin a second time and drop the last cell all over again — the very
    // defect this function was fixed for. `x0` is still what the caret uses,
    // because a one-pixel bar has to land on a whole pixel.
    renderer.drawText(
        geometry.Point.init(content.x, content.y),
        state.text()[start_byte..end_byte],
        fill,
        style.size,
        style.line_height,
    );

    // The cursor is a thin bar at the cursor's cell. The clip stack hides it
    // when it would fall outside the box.
    if (state.focused) {
        const caret_x = x0 + @as(f32, @floatFromInt(caret_cell - offset)) * cell_width;
        renderer.fillRect(Rect.init(caret_x, content.y, @floatFromInt(scale), glyph_line), fill);
    }
}

/// True when `key` is the hovered node's key. Nodes without a key never show
/// feedback: keys are what ties a description to the interaction state.
/// True when `node` is the hovered one. A key identifies a component across
/// frames; a node built without one is matched by the address of its storage
/// slot, which is compared and never dereferenced. That fallback can highlight
/// the wrong component if the caller reuses one slot for two different unkeyed
/// components between frames — a visual-only limitation, and the reason a `Key`
/// is still the recommended way to identify anything interactive.
fn isHovered(interaction: Interaction, node: *const Node) bool {
    if (!node.key.isNone()) {
        return if (interaction.hovered) |hovered| component.Key.eql(hovered, node.key) else false;
    }
    const hovered = interaction.hovered_node orelse return false;
    return hovered == node;
}

/// True when `node` is both pressed and under the pointer: dragging out of a
/// held button un-presses it visually, like every desktop toolkit.
fn isPressed(interaction: Interaction, node: *const Node) bool {
    if (!node.key.isNone()) {
        const pressing = if (interaction.pressed) |pressed| component.Key.eql(pressed, node.key) else false;
        return pressing and isHovered(interaction, node);
    }
    const pressed = interaction.pressed_node orelse return false;
    return pressed == node and isHovered(interaction, node);
}

/// Mixes `base` towards `target` by `t` (0 = base, 1 = target), rounding per
/// channel and keeping base's alpha. Used for the button's hover, press and
/// disabled shades.
fn mix(base: Color, target: Color, t: f32) Color {
    return .{
        .r = mixChannel(base.r, target.r, t),
        .g = mixChannel(base.g, target.g, t),
        .b = mixChannel(base.b, target.b, t),
        .a = base.a,
    };
}

fn mixChannel(from: u8, to: u8, t: f32) u8 {
    const clamped = std.math.clamp(t, 0, 1);
    const f: f32 = @floatFromInt(from);
    const v: f32 = @floatFromInt(to);
    return @intFromFloat(@round(f + (v - f) * clamped));
}

test "painting a spacer leaves the framebuffer untouched" {
    var storage: Node = undefined;
    const spacer = component.Spacer.node(&storage, component.Key.none, geometry.Size.square(10));

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(spacer, geometry.Size.init(20, 20));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(20, 20));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0)));
}

test "painting a box fills its background" {
    var box_storage: Node = undefined;
    const box = component.Box.node(
        &box_storage,
        component.Key.none,
        component.Modifier.none.withSize(10, 10).withBackground(Color.fromRgb(0xFF0000)),
        null,
        .start,
        .start,
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(box, geometry.Size.init(20, 20));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(20, 20));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);
    try std.testing.expect(Color.eql(Color.fromRgb(0xFF0000), renderer.getPixel(5, 5)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(15, 15)));
}

test "painting text puts ink inside the content box" {
    var storage: Node = undefined;
    const label = component.Text.node(
        &storage,
        component.Key.none,
        .{},
        .{ .text = "H", .style = .{ .size = 7, .color = Color.white } },
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(label, geometry.Size.init(20, 20));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(20, 20));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);

    // 'H' has ink in its left column; nothing paints outside the glyph cell.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(19, 19)));
}

test "a button fills its box with the primary color" {
    var storage: Node = undefined;
    const button = component.Button.node(&storage, component.Key.none, .{}, "OK", null, null);

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(button, geometry.Size.init(100, 100));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(100, 100));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);

    const corner = renderer.getPixel(0, 0);
    try std.testing.expect(Color.eql(Theme.light.palette.primary, corner));
}

test "a button centres its label instead of pinning it to the corner" {
    var storage: Node = undefined;
    const button = component.Button.node(&storage, component.Key.none, component.Modifier.none.withSize(80, 40), "I", null, null);

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(button, geometry.Size.init(100, 100));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(100, 100));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);

    // 'I' is a narrow glyph with ink on its middle column. At 14px it must appear
    // near the horizontal centre of the 80px wide button, not at the left edge.
    const placed = model.find(button).?;
    const center_x: u32 = @intFromFloat(placed.rect.x + placed.rect.width / 2);

    var found_ink = false;
    var x = center_x - 6;
    while (x <= center_x + 6) : (x += 1) {
        var y: u32 = 0;
        while (y < 40) : (y += 1) {
            if (Color.eql(Theme.light.palette.on_primary, renderer.getPixel(x, y))) found_ink = true;
        }
    }
    try std.testing.expect(found_ink);

    // And the very first column inside the button stays background-free of ink
    // only if the label is not pinned there: assert the leftmost 8 px hold no
    // on_primary pixels at all.
    x = @intFromFloat(placed.rect.x);
    while (x < @as(u32, @intFromFloat(placed.rect.x)) + 8) : (x += 1) {
        var y: u32 = 0;
        while (y < 40) : (y += 1) {
            try std.testing.expect(!Color.eql(Theme.light.palette.on_primary, renderer.getPixel(x, y)));
        }
    }
}

test "paint is a no-op on an empty model" {
    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(4, 4));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(.{ .items = &.{}, .size = geometry.Size.zero }, &renderer, Theme.light, .none);
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0)));
}

test "text metrics from layout match what the renderer advances" {
    // Guards the contract that measurement and painting share one source of
    // truth: a string measured at a size must not paint past its measured box.
    const content = "HELLO";
    const size = text.measureSize(content, 7);

    var storage: Node = undefined;
    const label = component.Text.node(
        &storage,
        component.Key.none,
        .{},
        .{ .text = content, .style = .{ .size = 7, .color = Color.white } },
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(label, geometry.Size.init(200, 40));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(200, 40));
    defer renderer.deinit();
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);

    // The last column of the measured box may hold ink; one pixel past it may not.
    const last_x: u32 = @intFromFloat(size.width);
    var x = last_x + 1;
    while (x < 200) : (x += 1) {
        try std.testing.expect(Color.eql(Color.black, renderer.getPixel(x, 0)));
    }
}

test "multi-line text paints every line at the style line height" {
    var storage: Node = undefined;
    const label = component.Text.node(
        &storage,
        component.Key.none,
        .{},
        .{ .text = "H\nH", .style = .{ .size = 7, .line_height = 20, .color = Color.white } },
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(label, geometry.Size.init(30, 40));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(30, 40));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);

    // First line at the top, second line 20 px below (the style line height),
    // and no ink in the gap.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 10)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 20)));
}

test "text that overflows its box is elided instead of painted outside" {
    var storage: Node = undefined;
    const label = component.Text.node(
        &storage,
        component.Key.none,
        component.Modifier.none.withSize(12, 20),
        .{ .text = "HELLO", .style = .{ .size = 7, .color = Color.white } },
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(label, geometry.Size.init(30, 20));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(30, 20));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);

    // The 12 px box shows 'H' plus an ellipsis; nothing lands outside it.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(8, 3)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(6, 0)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(13, 0)));
}

test "a focused text field renders its cursor" {
    var buffer: [16]u8 = undefined;
    var field_state = component.TextFieldState.init(&buffer);
    _ = field_state.insertCodepoint('a');
    _ = field_state.insertCodepoint('b');
    field_state.focused = true;

    var storage: Node = undefined;
    const field = component.TextField.node(
        &storage,
        component.Key.init(1),
        component.Modifier.none.withSize(40, 20),
        &field_state,
        .{ .size = 7, .color = Color.white },
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(field, geometry.Size.init(40, 20));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(40, 20));
    defer renderer.deinit();
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);

    // The cursor sits after "ab" (cells 0 and 1), on cell 2 at x=12: a bar
    // from row 0 to row 6 and nothing below it.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(12, 0)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(12, 6)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(12, 7)));

    // An unfocused field shows no cursor.
    field_state.focused = false;
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(12, 0)));
}

test "a text field scrolls its text to keep the cursor visible" {
    // A 5 px wide field shows exactly one cell at a time.
    var buffer: [16]u8 = undefined;
    var field_state = component.TextFieldState.init(&buffer);
    _ = field_state.insertCodepoint('A');
    _ = field_state.insertCodepoint('B');

    var storage: Node = undefined;
    const field = component.TextField.node(
        &storage,
        component.Key.init(1),
        component.Modifier.none.withSize(5, 20),
        &field_state,
        .{ .size = 7, .color = Color.white },
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(field, geometry.Size.init(20, 20));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(20, 20));
    defer renderer.deinit();

    // Focused with the cursor at the end (cell 2): the window scrolls past
    // both glyphs and only the cursor is visible, at the first cell.
    field_state.focused = true;
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 3)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(1, 0)));

    // Unfocused: the window shows the start of the text instead ('A' has ink
    // on row 0 at columns 1-3, and no cursor at column 0).
    field_state.focused = false;
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(1, 0)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0)));
}

test "scrolled content is clipped to the viewport" {
    // A 40x200 red box behind a 40x20 viewport: rows below the viewport stay
    // untouched even though the child covers them.
    var child_storage: Node = undefined;
    const child = component.Box.node(
        &child_storage,
        component.Key.init(1),
        component.Modifier.none.withSize(40, 200).withBackground(Color.fromRgb(0xFF0000)),
        null,
        .start,
        .start,
    );
    var scroll_state = component.ScrollState{};
    var storage: Node = undefined;
    const scroll = component.Scroll.node(&storage, component.Key.init(2), component.Modifier.none.withSize(40, 20), &scroll_state, child);

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(scroll, geometry.Size.init(40, 40));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(40, 40));
    defer renderer.deinit();
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);

    try std.testing.expect(Color.eql(Color.fromRgb(0xFF0000), renderer.getPixel(5, 19)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(5, 20)));
}

test "the scroll offset moves the child behind the viewport" {
    // Two 40x100 boxes (red on top, blue below) behind a 40x20 viewport. At
    // offset 90 the red box covers rows 0-9 and the blue box rows 10-19, so
    // the visible colors prove the offset moved the content.
    var red_storage: Node = undefined;
    const red = component.Box.node(&red_storage, component.Key.init(1), component.Modifier.none.withSize(40, 100).withBackground(Color.fromRgb(0xFF0000)), null, .start, .start);
    var blue_storage: Node = undefined;
    const blue = component.Box.node(&blue_storage, component.Key.init(2), component.Modifier.none.withSize(40, 100).withBackground(Color.fromRgb(0x0000FF)), null, .start, .start);
    var children = [_]*const Node{ red, blue };
    var column_storage: Node = undefined;
    const column = component.Column.node(&column_storage, component.Key.init(3), .{}, &children, 0, .start, .start);
    var scroll_state = component.ScrollState{ .offset = 90 };
    var storage: Node = undefined;
    const scroll = component.Scroll.node(&storage, component.Key.init(4), component.Modifier.none.withSize(40, 20), &scroll_state, column);

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(scroll, geometry.Size.init(40, 40));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(40, 40));
    defer renderer.deinit();
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);

    try std.testing.expect(Color.eql(Color.fromRgb(0xFF0000), renderer.getPixel(5, 5)));
    try std.testing.expect(Color.eql(Color.fromRgb(0x0000FF), renderer.getPixel(5, 15)));
}

test "button surfaces show hover, press and disabled feedback" {
    var storage: Node = undefined;
    const button = component.Button.node(&storage, component.Key.init(1), component.Modifier.none.withSize(20, 40), "OK", null, null);

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(button, geometry.Size.init(20, 40));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(20, 40));
    defer renderer.deinit();

    const primary = Theme.light.palette.primary;
    // (2, 38) is surface: below the centred label.

    // Normal: the plain surface.
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);
    try std.testing.expect(Color.eql(primary, renderer.getPixel(2, 38)));

    // Hover: brighter than the plain surface.
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .{ .hovered = component.Key.init(1) });
    const hover = renderer.getPixel(2, 38);
    try std.testing.expect(!Color.eql(hover, primary));
    try std.testing.expect(hover.r > primary.r or hover.g > primary.g or hover.b > primary.b);

    // Pressed and hovered: darker than the plain surface.
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .{ .hovered = component.Key.init(1), .pressed = component.Key.init(1) });
    const press = renderer.getPixel(2, 38);
    try std.testing.expect(!Color.eql(press, primary));
    try std.testing.expect(press.r < primary.r or press.g < primary.g or press.b < primary.b);

    // Pressed but dragged out: no press feedback, the plain surface shows.
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .{ .hovered = component.Key.init(2), .pressed = component.Key.init(1) });
    try std.testing.expect(Color.eql(primary, renderer.getPixel(2, 38)));

    // Disabled: a muted surface, between the palette colors.
    var disabled_node = button.*;
    disabled_node.kind.button.enabled = false;
    const disabled_root: *const Node = &disabled_node;
    const disabled_model = try engine.layout(disabled_root, geometry.Size.init(20, 40));
    renderer.clear(Color.black);
    paint(disabled_model, &renderer, Theme.light, .{ .hovered = component.Key.init(1) });
    const off = renderer.getPixel(2, 38);
    try std.testing.expect(!Color.eql(off, primary));
    try std.testing.expect(!Color.eql(off, Theme.light.palette.background));
}

test "oversized children are clipped to the parent content box" {
    // A 100x100 red child inside a 20x20 box with 4 px padding: the content
    // box is (4,4,12,12) and the child's overflow reaches neither the padding
    // nor the world outside.
    var child_storage: Node = undefined;
    const child = component.Box.node(
        &child_storage,
        component.Key.init(1),
        component.Modifier.none.withSize(100, 100).withBackground(Color.fromRgb(0xFF0000)),
        null,
        .start,
        .start,
    );
    var storage: Node = undefined;
    const box = component.Box.node(
        &storage,
        component.Key.init(2),
        component.Modifier.none.withSize(20, 20).withPadding(geometry.EdgeInsets.all(4)),
        child,
        .start,
        .start,
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(box, geometry.Size.init(100, 100));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(100, 100));
    defer renderer.deinit();
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);

    try std.testing.expect(Color.eql(Color.fromRgb(0xFF0000), renderer.getPixel(5, 5)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(2, 2)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(17, 17)));
}

test "button surface covers the whole border box including the padding ring" {
    // The surface is a border-box decoration: with 4 px padding on a 40x24
    // button the whole rect must be primary, not just the inner content box.
    var storage: Node = undefined;
    const button = component.Button.node(
        &storage,
        component.Key.none,
        component.Modifier.none.withSize(40, 24).withPadding(geometry.EdgeInsets.all(4)),
        "OK",
        null,
        null,
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(button, geometry.Size.init(40, 24));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(40, 24));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);

    const primary = Theme.light.palette.primary;
    // Three points inside the padding ring, which used to stay unpainted.
    try std.testing.expect(Color.eql(primary, renderer.getPixel(1, 1)));
    try std.testing.expect(Color.eql(primary, renderer.getPixel(38, 22)));
    try std.testing.expect(Color.eql(primary, renderer.getPixel(1, 22)));
}

test "a collapsed content box hides its children instead of showing them unclipped" {
    // A 20x20 box with 12 px padding: the content box is empty (20 - 24 < 0),
    // so nothing of the 50x50 red child may show — not even outside the box,
    // where the old fallback to the grandparent clip let it through.
    var child_storage: Node = undefined;
    const child = component.Box.node(
        &child_storage,
        component.Key.init(1),
        component.Modifier.none.withSize(50, 50).withBackground(Color.fromRgb(0xFF0000)),
        null,
        .start,
        .start,
    );
    var storage: Node = undefined;
    const box = component.Box.node(
        &storage,
        component.Key.init(2),
        component.Modifier.none.withSize(20, 20).withPadding(geometry.EdgeInsets.all(12)),
        child,
        .start,
        .start,
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(box, geometry.Size.init(100, 100));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(100, 100));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);

    // Inside the collapsed box and in the area the child would cover outside
    // it: both stay untouched.
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(13, 13)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(20, 20)));
}

test "painting deeper than the clip reserve allocates nothing and stays clipped" {
    // 40 nested boxes, each 2 px smaller than its parent and painted in its own
    // shade of grey, with a 4x4 red box at the centre. Painting runs with an
    // allocator that refuses every request: any allocation on the paint path
    // (a growing clip stack, say) would desynchronise the clips and show up as
    // a wrong colour.
    const depth = 40;
    var nodes: [depth]Node = undefined;
    var index: usize = depth;
    var next: ?*const Node = null;
    while (index > 0) {
        index -= 1;
        const is_inner = next == null;
        const side: f32 = @floatFromInt(100 - index * 2);
        const modifier = if (is_inner)
            component.Modifier.none.withSize(4, 4).withBackground(Color.fromRgb(0xFF0000))
        else
            component.Modifier.none
                .withSize(side, side)
                .withPadding(geometry.EdgeInsets.all(1))
                .withBackground(Color.fromRgb(@intCast(0x10101 * (index + 1))));
        const key = component.Key.init(@intCast(index));
        _ = component.Box.node(&nodes[index], key, modifier, next, .center, .center);
        next = &nodes[index];
    }

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(next.?, geometry.Size.init(100, 100));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(100, 100));
    defer renderer.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    renderer.gpa = failing.allocator();

    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);

    // Restore a working allocator before teardown frees the framebuffer.
    renderer.gpa = std.testing.allocator;

    // The centre is the innermost red box.
    try std.testing.expect(Color.eql(Color.fromRgb(0xFF0000), renderer.getPixel(50, 50)));
    // (35, 35): the deepest box reaching it is box 35 (grey 0x242424). If the
    // clip stack desynchronises, a deeper box paints over it instead.
    try std.testing.expect(Color.eql(Color.fromRgb(0x242424), renderer.getPixel(35, 35)));
    // (5, 5): box 5 is the deepest painter (grey 0x060606).
    try std.testing.expect(Color.eql(Color.fromRgb(0x060606), renderer.getPixel(5, 5)));
}

test "a button label contrasts with an explicit background" {
    // An explicit background replaces the primary surface, so the label must
    // use on_background: on a white row, an on_primary (white) label would be
    // invisible.
    var storage: Node = undefined;
    const button = component.Button.node(
        &storage,
        component.Key.none,
        component.Modifier.none
            .withSize(80, 32)
            .withPadding(geometry.EdgeInsets.all(8))
            .withBackground(Color.fromRgb(0xFFFFFF)),
        "I",
        null,
        null,
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(button, geometry.Size.init(80, 32));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(80, 32));
    defer renderer.deinit();
    renderer.clear(Color.black);

    paint(model, &renderer, Theme.light, .none);

    // The premise of this fixture is that the explicit background and
    // `on_primary` are the same white, so "no pixel is on_primary" — the
    // assertion this test used to make — can never hold: the background itself
    // is on_primary. Asserting the premise keeps the test honest if the
    // palette ever changes.
    const explicit_background = Color.fromRgb(0xFFFFFF);
    try std.testing.expect(Color.eql(explicit_background, Theme.light.palette.on_primary));
    try std.testing.expect(!Color.eql(explicit_background, Theme.light.palette.on_background));

    // Every pixel of the button rectangle is either the label ink or the
    // explicit background, so a label drawn in a third colour is caught too.
    var ink_pixels: usize = 0;
    var y: u32 = 0;
    while (y < 32) : (y += 1) {
        var x: u32 = 0;
        while (x < 80) : (x += 1) {
            const pixel = renderer.getPixel(x, y);
            if (Color.eql(Theme.light.palette.on_background, pixel)) {
                ink_pixels += 1;
            } else {
                try std.testing.expect(Color.eql(explicit_background, pixel));
            }
        }
    }

    // The label is actually there. Painted in `on_primary` it would be exactly
    // the explicit background and this count would be zero.
    try std.testing.expect(ink_pixels > 0);
}


test "an unkeyed button still shows hover and press feedback" {
    // A `Key` identifies a component across frames; a button built without one
    // used to get no feedback at all, because the interaction summary was keyed
    // only. Dispatch now also records the address of the hovered and pressed
    // node, which is compared — never dereferenced — when the key is absent.
    var storage: Node = undefined;
    const button = component.Button.node(&storage, component.Key.none, component.Modifier.none.withSize(20, 40), "OK", null, null);

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(button, geometry.Size.init(20, 40));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(20, 40));
    defer renderer.deinit();
    const primary = Theme.light.palette.primary;

    // Plain surface.
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);
    try std.testing.expect(Color.eql(primary, renderer.getPixel(2, 38)));

    // Hovered by address.
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .{ .hovered_node = button });
    const hover = renderer.getPixel(2, 38);
    try std.testing.expect(!Color.eql(hover, primary));

    // Pressed and hovered by address.
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .{ .hovered_node = button, .pressed_node = button });
    const press = renderer.getPixel(2, 38);
    try std.testing.expect(!Color.eql(press, primary));
    try std.testing.expect(!Color.eql(press, hover));

    // A different node's address must not highlight this one.
    var other_storage: Node = undefined;
    const other = component.Button.node(&other_storage, component.Key.none, component.Modifier.none.withSize(20, 40), "NO", null, null);
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .{ .hovered_node = other });
    try std.testing.expect(Color.eql(primary, renderer.getPixel(2, 38)));
}

test "a disabled button shows no hover or press feedback" {
    var storage: Node = undefined;
    const disabled = component.Button.nodeWith(
        &storage,
        component.Key.init(1),
        component.Modifier.none.withSize(20, 40),
        "OK",
        null,
        null,
        .{ .enabled = false },
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(disabled, geometry.Size.init(20, 40));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(20, 40));
    defer renderer.deinit();

    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);
    const plain_disabled = renderer.getPixel(2, 38);
    try std.testing.expect(!Color.eql(plain_disabled, Theme.light.palette.primary));

    // Hovered and pressed: a disabled control stays inert and looks it.
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .{
        .hovered = component.Key.init(1),
        .pressed = component.Key.init(1),
        .hovered_node = disabled,
        .pressed_node = disabled,
    });
    try std.testing.expect(Color.eql(plain_disabled, renderer.getPixel(2, 38)));
}

/// Counts the pixels that are not the background, in the text band of a
/// 40x20 framebuffer cleared to black.
fn inkPixels(renderer: *const Renderer) usize {
    var count: usize = 0;
    var y: u32 = 0;
    while (y < 20) : (y += 1) {
        var x: u32 = 0;
        while (x < 40) : (x += 1) {
            if (!Color.eql(Color.black, renderer.getPixel(x, y))) count += 1;
        }
    }
    return count;
}

/// Renders `child` inside a box padded by `padding` on every side and returns
/// how many pixels of text ink reached the framebuffer.
fn inkWithPadding(padding: f32, child: *const Node, storage: *Node) !usize {
    const root = component.Box.node(
        storage,
        component.Key.none,
        component.Modifier.none.withPadding(geometry.EdgeInsets.all(padding)),
        child,
        .start,
        .start,
    );

    var engine = layout.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(root, geometry.Size.init(40, 20));

    var renderer = try Renderer.init(std.testing.allocator, geometry.Size.init(40, 20));
    defer renderer.deinit();
    renderer.clear(Color.black);
    paint(model, &renderer, Theme.light, .none);
    return inkPixels(&renderer);
}

test "a line that fits its box is not elided at a fractional origin" {
    // Regression for a defect seen in a running window on 2027-01-02: the same
    // label lost its tail at some window sizes and kept it at others, and two
    // labels swapped as the window was resized.
    //
    // `drawText` rounded the origin with `@round` *before* deciding how many
    // cells fit. Layout measures text at its exact position, so rounding the
    // origin right by up to half a pixel pushed the last cell past `clip_right`
    // and elided a line that fits exactly. The fraction depends on the window
    // size, which is what made the symptom move around.
    //
    // The assertion is a comparison rather than a pixel coordinate: the same
    // label rendered at a whole-pixel origin and at a fractional one has to
    // produce nearly the same amount of ink. Only the integer clipping of the
    // rightmost column may differ; an elided line loses a whole glyph.
    var text_storage: Node = undefined;
    const label = component.Text.node(
        &text_storage,
        component.Key.none,
        .{},
        .{ .text = "AAAA", .style = .{ .size = 7, .color = Color.white } },
    );

    var box_a: Node = undefined;
    var box_b: Node = undefined;
    const whole_pixel = try inkWithPadding(0, label, &box_a);
    const fractional = try inkWithPadding(0.5, label, &box_b);

    try std.testing.expect(whole_pixel > 0);
    // Allow the rightmost column of one glyph to be clipped, and nothing more.
    // The counts are printed only when this fails, so a regression reports what
    // it actually measured instead of just the line it gave up on.
    if (fractional + 8 < whole_pixel) {
        std.debug.print("\n  ink at a whole pixel: {d}, at a fractional one: {d}\n", .{ whole_pixel, fractional });
        return error.TestUnexpectedResult;
    }
}

test "a text field keeps its last cell at a fractional origin" {
    // The same defect in `paintTextField`, twice over: the visible window was
    // computed from a rounded origin, and the origin handed to `drawText` was
    // rounded as well, so the line was elided inside `drawText` even after the
    // fit loop here was corrected.
    var buffer: [8]u8 = undefined;
    var field_state = component.TextFieldState.init(&buffer);
    _ = field_state.insertCodepoint('A');
    _ = field_state.insertCodepoint('A');
    _ = field_state.insertCodepoint('A');

    var field_storage: Node = undefined;
    const field = component.TextField.node(
        &field_storage,
        component.Key.init(1),
        .{},
        &field_state,
        .{ .size = 7, .color = Color.white },
    );

    var box_a: Node = undefined;
    var box_b: Node = undefined;
    const whole_pixel = try inkWithPadding(0, field, &box_a);
    const fractional = try inkWithPadding(0.5, field, &box_b);

    try std.testing.expect(whole_pixel > 0);
    if (fractional + 8 < whole_pixel) {
        std.debug.print("\n  ink at a whole pixel: {d}, at a fractional one: {d}\n", .{ whole_pixel, fractional });
        return error.TestUnexpectedResult;
    }
}