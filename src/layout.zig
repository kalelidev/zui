//! Layout engine: measurement and placement.
//!
//! The engine takes an immutable component description (`component.Node`) and
//! produces a *layout model*: the absolute rectangle of every node plus its
//! content box. Rendering consumes that model and never walks descriptions.
//!
//! Two phases:
//! 1. **Measure** — compute the intrinsic size of each node, top-down, carrying
//!    `Constraints`. Results are cached in a `Measured` tree so that placement
//!    never re-measures anything.
//! 2. **Place** — assign absolute rectangles, top-down, resolving padding,
//!    spacing and alignment.
//!
//! Ownership:
//! - The engine owns an arena and all `Measured`/`Placed` storage in it. Calling
//!   `layout` again resets the arena, so the returned `Model` (and every pointer
//!   into it) is valid only until the next `layout` or `deinit` call.
//! - Node descriptions and their strings are borrowed, never copied.
//!
//! Units and determinism:
//! - All arithmetic is `f32` in logical pixels; no rounding happens here.
//!   `Rect.round` is applied by the renderer.
//! - Measurement is pure: the same description and constraints always produce
//!   the same numbers, which the tests rely on.
//!
//! This engine intentionally implements only what the MVP components need. It is
//! not a general constraint solver; `Row`/`Column` measure children at their
//! intrinsic size rather than distributing weights, and a child that does not fit
//! is clipped by the renderer instead of being shrunk.

const std = @import("std");
const geometry = @import("geometry.zig");
const component = @import("component.zig");
const theme_mod = @import("theme.zig");

pub const Rect = geometry.Rect;
pub const Size = geometry.Size;
pub const Constraints = geometry.Constraints;
pub const EdgeInsets = geometry.EdgeInsets;
pub const Alignment = geometry.Alignment;
pub const Axis = geometry.Axis;
pub const Node = component.Node;
pub const Theme = theme_mod.Theme;

pub const Error = error{
    /// The node (or one of its descendants) failed its own validity check.
    InvalidNode,
    /// The node tree exceeds the maximum allowed depth (256).
    TreeTooDeep,
    OutOfMemory,
};

/// Maximum allowed tree depth to prevent stack overflow.
pub const MAX_DEPTH: u8 = 255;

pub const Options = struct {
    theme: Theme = Theme.light,
    /// Inner padding around a button's label. It applies on top of the node's
    /// own `modifier.padding`, which always surrounds it.
    button_padding: EdgeInsets = EdgeInsets.symmetric(8, 16),
};

/// One node of the measured tree. Internal to the engine.
const Measured = struct {
    node: *const Node,
    size: Size,
    children: []const *Measured = &.{},
    /// Single child of a `box` or `scroll`, kept separately because they have
    /// at most one.
    box_child: ?*Measured = null,
    /// Size of the content box, i.e. the size without padding.
    content_size: Size = .zero,
};

/// Where a node ended up, in window coordinates.
pub const Placed = struct {
    node: *const Node,
    /// Border box, including padding.
    rect: Rect,
    /// Content box: `rect` shrunk by the node's padding.
    content: Rect,
    /// Region this node is visible through: the intersection of every ancestor
    /// content box. Hit-testing uses it so content clipped away (for example
    /// scrolled out of a viewport) cannot receive pointer input.
    clip: Rect,
    /// Nesting depth within the layout tree (0 = root).
    depth: u16 = 0,
};

pub const Model = struct {
    items: []const Placed,
    /// Size of the laid-out root.
    size: Size,
    /// Layout generation from the engine that produced this model. Compare it
    /// against `Engine.generation` — or call `Engine.isCurrent` — before using a
    /// model that may not be the current frame's.
    generation: u64 = 0,

    /// Last placement for a node, or null when it was not part of the frame.
    /// Linear scan: models are small and this is only used by tests and by
    /// hit-testing during event dispatch.
    pub fn find(model: Model, node: *const Node) ?Placed {
        for (model.items) |item| {
            if (item.node == node) return item;
        }
        return null;
    }

    /// Find placement by stable Key. Linear scan, models are small.
    pub fn findByKey(model: Model, key: component.Key) ?Placed {
        if (key.value == 0) return null; // Key.none is never stored
        for (model.items) |item| {
            if (item.node.key.value == key.value) return item;
        }
        return null;
    }
};

pub const Engine = struct {
    /// Long-lived allocator for the engine itself.
    gpa: std.mem.Allocator,
    /// Per-layout storage, reset on every `layout` call.
    arena: std.heap.ArenaAllocator,
    options: Options,
    items: std.ArrayList(Placed) = .empty,
    /// Monotonically increasing counter, incremented on each layout.
    /// Used to detect stale references across frames.
    generation: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, options: Options) Engine {
        const arena = std.heap.ArenaAllocator.init(gpa);
        return .{
            .gpa = gpa,
            .arena = arena,
            .options = options,
            .items = std.ArrayList(Placed){ .items = &.{}, .capacity = 0, .pointer_stability = .{} },
        };
    }

    /// True when `model` is the result of this engine's most recent `layout`
    /// call.
    ///
    /// A model from an earlier frame must not be dispatched against. Its `items`
    /// slice points into this engine's arena, which every `layout` call resets,
    /// and the nodes it refers to have usually been rebuilt in place since — so
    /// hit-testing it reads memory that has been reused and returns plausible
    /// nonsense instead of an error. The generation turns that mistake into a
    /// question with an answer.
    pub fn isCurrent(engine: *const Engine, model: Model) bool {
        return model.generation != 0 and model.generation == engine.generation;
    }

    pub fn deinit(engine: *Engine) void {
        engine.arena.deinit();
        engine.* = undefined;
    }

    /// Measures and places `root` inside a viewport of `viewport_size`.
    ///
    /// The returned model borrows engine storage and is invalidated by the next
    /// `layout` or `deinit`.
    pub fn layout(engine: *Engine, root: *const Node, viewport_size: Size) Error!Model {
        // Reset per-frame storage. Keeping the arena's backing allocation means
        // steady-state frames do not hit the allocator at all.
        _ = engine.arena.reset(.retain_capacity);
        // items slice is invalid after arena reset; assign fresh empty ArrayList.
        engine.items = std.ArrayList(Placed){ .items = &.{}, .capacity = 0, .pointer_stability = .{} };

        const constraints = Constraints.loose(viewport_size);
        const measured = try engine.measureNode(root, constraints, 0);
        try engine.placeNode(measured, Rect.init(0, 0, measured.size.width, measured.size.height), Rect.fromSize(viewport_size), 0);

        engine.generation += 1;

        return .{
            .items = engine.items.items,
            .size = measured.size,
            .generation = engine.generation,
        };
    }

    fn arenaAllocator(engine: *Engine) std.mem.Allocator {
        return engine.arena.allocator();
    }

    /// Appends a placed item using the arena allocator (no per-frame allocations
    /// in steady state).
    fn appendItem(engine: *Engine, item: Placed) Error!void {
        try engine.items.append(engine.arenaAllocator(), item);
    }

    fn measureNode(engine: *Engine, node: *const Node, constraints: Constraints, depth: u16) Error!*Measured {
        if (depth > MAX_DEPTH) return Error.TreeTooDeep;
        if (!node.isValid()) return Error.InvalidNode;
        if (!constraints.isValid()) return Error.InvalidNode;

        const arena = engine.arenaAllocator();
        const measured = try arena.create(Measured);
        measured.* = .{ .node = node, .size = .zero };

        const padding = node.modifier.padding;
        const content_constraints = constraints.deflate(padding);
        const next_depth = depth + 1;

        var content_size: Size = .zero;

        switch (node.kind) {
            .spacer => |spacer| {
                content_size = spacer.size orelse Size.zero;
            },
            .text => |text| {
                content_size = text.measure();
            },
            .text_field => |field| {
                const content = component.TextContent{ .text = field.state.text(), .style = field.style };
                content_size = content.measure();
            },
            .scroll => |scroll| {
                if (scroll.child) |child| {
                    // The child is measured at its full height: it may be
                    // taller than the viewport and scroll behind it.
                    const child_constraints = Constraints{
                        .min_width = 0,
                        .max_width = content_constraints.max_width,
                        .min_height = 0,
                        .max_height = std.math.inf(f32),
                    };
                    const child_measured = try engine.measureNode(child, child_constraints, next_depth);
                    measured.box_child = child_measured;
                    // The viewport shrinks to the child when the child is
                    // smaller; otherwise it fills the available height.
                    content_size = .{
                        .width = child_measured.size.width,
                        .height = @min(child_measured.size.height, content_constraints.max_height),
                    };
                }
            },
            .button => |button| {
                const label = component.TextContent{ .text = button.label };
                const label_size = label.measure();
                const inner = engine.options.button_padding;
                content_size = .{
                    .width = label_size.width + inner.horizontal(),
                    .height = label_size.height + inner.vertical(),
                };
            },
            .box => |box| {
                if (box.child) |child| {
                    const child_measured = try engine.measureNode(child, content_constraints, next_depth);
                    measured.box_child = child_measured;
                    content_size = child_measured.size;
                }
            },
            .row => |row| {
                var siblings: std.ArrayList(*Measured) = .empty;
                defer siblings.deinit(arena);

                var total_width: f32 = 0;
                var max_height: f32 = 0;
                for (row.children) |child| {
                    // Children are measured at their intrinsic width so that a
                    // row reports the width its content actually wants; the row
                    // itself is then clamped into the incoming constraints.
                    const child_constraints = Constraints{
                        .min_width = 0,
                        .max_width = std.math.inf(f32),
                        .min_height = 0,
                        .max_height = content_constraints.max_height,
                    };
                    const child_measured = try engine.measureNode(child, child_constraints, next_depth);
                    try siblings.append(arena, child_measured);
                    total_width += child_measured.size.width;
                    max_height = @max(max_height, child_measured.size.height);
                }
                if (row.children.len > 1) {
                    total_width += row.spacing * @as(f32, @floatFromInt(row.children.len - 1));
                }

                measured.children = try siblings.toOwnedSlice(arena);
                content_size = .{ .width = total_width, .height = max_height };
            },
            .column => |column| {
                var siblings: std.ArrayList(*Measured) = .empty;
                defer siblings.deinit(arena);

                var max_width: f32 = 0;
                var total_height: f32 = 0;
                for (column.children) |child| {
                    const child_constraints = Constraints{
                        .min_width = 0,
                        .max_width = content_constraints.max_width,
                        .min_height = 0,
                        .max_height = std.math.inf(f32),
                    };
                    const child_measured = try engine.measureNode(child, child_constraints, next_depth);
                    try siblings.append(arena, child_measured);
                    max_width = @max(max_width, child_measured.size.width);
                    total_height += child_measured.size.height;
                }
                if (column.children.len > 1) {
                    total_height += column.spacing * @as(f32, @floatFromInt(column.children.len - 1));
                }

                measured.children = try siblings.toOwnedSlice(arena);
                content_size = .{ .width = max_width, .height = total_height };
            },
        }

        // An explicit size in the modifier wins over the intrinsic size, then
        // constraints have the final say so a component can never escape its
        // parent's box.
        var outer = Size{
            .width = content_size.width + padding.horizontal(),
            .height = content_size.height + padding.vertical(),
        };
        if (node.modifier.width) |width| outer.width = width;
        if (node.modifier.height) |height| outer.height = height;

        measured.size = constraints.constrain(outer);
        measured.content_size = .{
            .width = @max(0, measured.size.width - padding.horizontal()),
            .height = @max(0, measured.size.height - padding.vertical()),
        };
        return measured;
    }

    fn placeNode(engine: *Engine, measured: *const Measured, rect: Rect, clip: Rect, depth: u16) Error!void {
        if (depth > MAX_DEPTH) return Error.TreeTooDeep;
        const node = measured.node;
        const content = rect.inset(node.modifier.padding);

        try engine.items.append(engine.arenaAllocator(), .{ .node = node, .rect = rect, .content = content, .clip = clip, .depth = depth });
        const next_depth = depth + 1;
        // Children are visible through this node's content box on top of what
        // this node itself could see.
        const child_clip = clip.intersect(content);

        switch (node.kind) {
            .spacer, .text, .button, .text_field => {},
            .box => |box| {
                if (measured.box_child) |child| {
                    const x = content.x + box.alignment.offset(content.width, child.size.width);
                    const y = content.y + box.cross_alignment.offset(content.height, child.size.height);
                    try engine.placeNode(child, Rect.init(x, y, child.size.width, child.size.height), child_clip, next_depth);
                }
            },
            .scroll => |scroll| {
                if (measured.box_child) |child| {
                    // Clamp the offset against this frame's geometry so a
                    // shrunk content cannot leave the viewport past its end.
                    _ = scroll.state.clampTo(child.size.height, content.height);
                    const y = content.y - scroll.state.offset;
                    try engine.placeNode(child, Rect.init(content.x, y, child.size.width, child.size.height), child_clip, next_depth);
                }
            },
            .row => |row| {
                if (measured.children.len == 0) return;

                var total_width: f32 = 0;
                for (measured.children) |child| {
                    total_width += child.size.width;
                }
                if (measured.children.len > 1) {
                    total_width += row.spacing * @as(f32, @floatFromInt(measured.children.len - 1));
                }

                // Surplus space inside the content box is handed to the main-axis
                // alignment, matching how Compose arranges children. When the
                // children exceed the content box, every alignment pins them to
                // the leading edge (see `Alignment.offset`) and the overflow
                // spills past the trailing edge, where the clip contains it.
                var cursor = content.x + row.alignment.offset(content.width, total_width);

                for (measured.children, 0..) |child, index| {
                    if (index > 0) cursor += row.spacing;
                    const y = content.y + row.cross_alignment.offset(content.height, child.size.height);
                    try engine.placeNode(child, Rect.init(cursor, y, child.size.width, child.size.height), child_clip, next_depth);
                    cursor += child.size.width;
                }
            },
            .column => |column| {
                if (measured.children.len == 0) return;

                var total_height: f32 = 0;
                for (measured.children) |child| {
                    total_height += child.size.height;
                }
                if (measured.children.len > 1) {
                    total_height += column.spacing * @as(f32, @floatFromInt(measured.children.len - 1));
                }

                var cursor = content.y + column.alignment.offset(content.height, total_height);
                // Same overflow rule as rows: the leading edge wins and the
                // overflow spills past the trailing edge.

                for (measured.children, 0..) |child, index| {
                    if (index > 0) cursor += column.spacing;
                    const x = content.x + column.cross_alignment.offset(content.width, child.size.width);
                    try engine.placeNode(child, Rect.init(x, cursor, child.size.width, child.size.height), child_clip, next_depth);
                    cursor += child.size.height;
                }
            },
        }
    }
};

test "spacer measures its declared size plus padding" {
    var child: Node = undefined;
    var storage: Node = undefined;
    const spacer = component.Spacer.node(&child, component.Key.none, Size.square(10));
    const padded = component.Box.node(
        &storage,
        component.Key.none,
        component.Modifier.none.withPadding(EdgeInsets.all(4)),
        spacer,
        .start,
        .start,
    );

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(padded, Size.init(500, 500));
    try std.testing.expectEqual(@as(f32, 18), model.size.width);
    try std.testing.expectEqual(@as(f32, 18), model.size.height);
    try std.testing.expectEqual(@as(f32, 10), model.items[1].rect.width);
}

test "row sums child widths and spacing" {
    var a_storage: Node = undefined;
    var b_storage: Node = undefined;
    var c_storage: Node = undefined;
    const a = component.Spacer.node(&a_storage, component.Key.init(1), Size.init(10, 10));
    const b = component.Spacer.node(&b_storage, component.Key.init(2), Size.init(20, 30));
    const c = component.Spacer.node(&c_storage, component.Key.init(3), Size.init(5, 10));
    const children = [_]*const Node{ a, b, c };

    var row_storage: Node = undefined;
    const row = component.Row.node(&row_storage, component.Key.none, .{}, &children, 4, .start, .start);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(row, Size.init(500, 500));
    try std.testing.expectEqual(@as(f32, 43), model.size.width); // 10 + 4 + 20 + 4 + 5
    try std.testing.expectEqual(@as(f32, 30), model.size.height);
}

test "row places children left to right with spacing" {
    var a_storage: Node = undefined;
    var b_storage: Node = undefined;
    const a = component.Spacer.node(&a_storage, component.Key.none, Size.init(10, 10));
    const b = component.Spacer.node(&b_storage, component.Key.none, Size.init(20, 10));
    const children = [_]*const Node{ a, b };

    var row_storage: Node = undefined;
    const row = component.Row.node(&row_storage, component.Key.none, .{}, &children, 6, .start, .start);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(row, Size.init(500, 500));
    const a_rect = model.find(a).?.rect;
    const b_rect = model.find(b).?.rect;
    try std.testing.expectEqual(@as(f32, 0), a_rect.x);
    try std.testing.expectEqual(@as(f32, 16), b_rect.x); // 10 + 6
}

test "column stacks children vertically" {
    var a_storage: Node = undefined;
    var b_storage: Node = undefined;
    const a = component.Spacer.node(&a_storage, component.Key.none, Size.init(10, 10));
    const b = component.Spacer.node(&b_storage, component.Key.none, Size.init(30, 20));
    const children = [_]*const Node{ a, b };

    var column_storage: Node = undefined;
    const column = component.Column.node(&column_storage, component.Key.none, .{}, &children, 5, .start, .start);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(column, Size.init(500, 500));
    try std.testing.expectEqual(@as(f32, 30), model.size.width);
    try std.testing.expectEqual(@as(f32, 35), model.size.height); // 10 + 5 + 20
    try std.testing.expectEqual(@as(f32, 15), model.find(b).?.rect.y);
}

test "empty containers measure as zero instead of failing" {
    var row_storage: Node = undefined;
    const row = component.Row.node(&row_storage, component.Key.none, .{}, &.{}, 8, .start, .start);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(row, Size.init(100, 100));
    try std.testing.expectEqual(@as(f32, 0), model.size.width);
    try std.testing.expectEqual(@as(f32, 0), model.size.height);
    try std.testing.expectEqual(@as(usize, 1), model.items.len);
}

test "box centers its child inside the content box" {
    var child_storage: Node = undefined;
    const child = component.Spacer.node(&child_storage, component.Key.none, Size.init(20, 20));

    var box_storage: Node = undefined;
    const box = component.Box.node(
        &box_storage,
        component.Key.none,
        component.Modifier.none.withSize(100, 50),
        child,
        .center,
        .center,
    );

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(box, Size.init(500, 500));
    try std.testing.expectEqual(@as(f32, 100), model.size.width);
    try std.testing.expectEqual(@as(f32, 50), model.size.height);

    const child_rect = model.find(child).?.rect;
    try std.testing.expectEqual(@as(f32, 40), child_rect.x); // (100 - 20) / 2
    try std.testing.expectEqual(@as(f32, 15), child_rect.y); // (50 - 20) / 2
}

test "box aligns its child to the end and bottom" {
    var child_storage: Node = undefined;
    const child = component.Spacer.node(&child_storage, component.Key.none, Size.init(20, 20));

    var box_storage: Node = undefined;
    const box = component.Box.node(
        &box_storage,
        component.Key.none,
        component.Modifier.none.withSize(100, 50),
        child,
        .end,
        .end,
    );

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(box, Size.init(500, 500));
    const child_rect = model.find(child).?.rect;
    try std.testing.expectEqual(@as(f32, 80), child_rect.x);
    try std.testing.expectEqual(@as(f32, 30), child_rect.y);
}

test "explicit width clamps a row wider than its parent" {
    var a_storage: Node = undefined;
    var b_storage: Node = undefined;
    const a = component.Spacer.node(&a_storage, component.Key.none, Size.init(80, 10));
    const b = component.Spacer.node(&b_storage, component.Key.none, Size.init(80, 10));
    const children = [_]*const Node{ a, b };

    var row_storage: Node = undefined;
    const row = component.Row.node(&row_storage, component.Key.none, .{}, &children, 0, .start, .start);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    // The viewport is narrower than the content, so the row is clamped.
    const model = try engine.layout(row, Size.init(100, 100));
    try std.testing.expectEqual(@as(f32, 100), model.size.width);
    // Children keep their intrinsic size; the renderer clips the overflow.
    try std.testing.expectEqual(@as(f32, 80), model.find(b).?.rect.width);
}

test "modifier size overrides intrinsic content size" {
    var storage: Node = undefined;
    const text = component.Text.node(
        &storage,
        component.Key.none,
        component.Modifier.none.withSize(50, 30),
        .{ .text = "hello" },
    );

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(text, Size.init(500, 500));
    try std.testing.expectEqual(@as(f32, 50), model.size.width);
    try std.testing.expectEqual(@as(f32, 30), model.size.height);
}

test "content rect excludes padding" {
    var child_storage: Node = undefined;
    const child = component.Spacer.node(&child_storage, component.Key.none, Size.square(10));

    var box_storage: Node = undefined;
    const box = component.Box.node(
        &box_storage,
        component.Key.none,
        component.Modifier.none.withPadding(EdgeInsets.symmetric(2, 3)),
        child,
        .start,
        .start,
    );

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(box, Size.init(500, 500));
    const box_placed = model.find(box).?;
    try std.testing.expectEqual(@as(f32, 16), box_placed.rect.width);
    try std.testing.expectEqual(@as(f32, 14), box_placed.rect.height);
    try std.testing.expectEqual(@as(f32, 3), box_placed.content.x);
    try std.testing.expectEqual(@as(f32, 2), box_placed.content.y);
    try std.testing.expectEqual(@as(f32, 10), box_placed.content.width);
}

test "nested column inside row keeps absolute coordinates" {
    var a_storage: Node = undefined;
    var b_storage: Node = undefined;
    const a = component.Spacer.node(&a_storage, component.Key.none, Size.init(10, 10));
    const b = component.Spacer.node(&b_storage, component.Key.none, Size.init(10, 10));
    const inner_children = [_]*const Node{ a, b };

    var inner_storage: Node = undefined;
    const inner = component.Column.node(&inner_storage, component.Key.none, .{}, &inner_children, 2, .start, .start);

    var outer_children_storage: Node = undefined;
    const outer_children = [_]*const Node{inner};
    const outer = component.Row.node(&outer_children_storage, component.Key.none, .{}, &outer_children, 0, .start, .start);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(outer, Size.init(500, 500));
    try std.testing.expectEqual(@as(f32, 22), model.size.height);
    try std.testing.expectEqual(@as(f32, 0), model.find(a).?.rect.y);
    try std.testing.expectEqual(@as(f32, 12), model.find(b).?.rect.y);
}

test "button reserves space for its label plus inner padding" {
    var storage: Node = undefined;
    const button = component.Button.node(&storage, component.Key.none, .{}, "OK", null, null);

    var engine = Engine.init(std.testing.allocator, .{
        .button_padding = EdgeInsets.symmetric(4, 6),
    });
    defer engine.deinit();

    const model = try engine.layout(button, Size.init(500, 500));
    const label = component.TextContent{ .text = "OK" };
    try std.testing.expectEqual(label.measure().width + 12, model.size.width);
    try std.testing.expectEqual(label.measure().height + 8, model.size.height);
}

test "a text field measures like its text and honours an explicit size" {
    var buffer: [8]u8 = undefined;
    var field_state = component.TextFieldState.init(&buffer);
    _ = field_state.insertCodepoint('a');
    _ = field_state.insertCodepoint('b');

    var storage: Node = undefined;
    const field = component.TextField.node(&storage, component.Key.init(1), .{}, &field_state, .{ .size = 7 });

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(field, Size.init(100, 100));

    // Two cells at scale 1: 11 px wide, one natural line of 9 px tall.
    try std.testing.expectEqual(@as(f32, 11), model.size.width);
    try std.testing.expectEqual(@as(f32, 9), model.size.height);

    var sized_storage: Node = undefined;
    const sized = component.TextField.node(&sized_storage, component.Key.init(2), component.Modifier.none.withSize(40, 20), &field_state, .{ .size = 7 });
    const sized_model = try engine.layout(sized, Size.init(100, 100));
    try std.testing.expectEqual(@as(f32, 40), sized_model.size.width);
    try std.testing.expectEqual(@as(f32, 20), sized_model.size.height);
}

test "a scroll viewport keeps the child at full height and clamps the offset" {
    var child_storage: Node = undefined;
    const child = component.Spacer.node(&child_storage, component.Key.init(1), Size.init(80, 200));
    var scroll_state = component.ScrollState{};
    var storage: Node = undefined;
    const scroll = component.Scroll.node(&storage, component.Key.init(2), component.Modifier.none.withSize(100, 50), &scroll_state, child);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(scroll, Size.init(200, 200));

    // The viewport is the explicit size; the child keeps its full height.
    try std.testing.expectEqual(@as(f32, 50), model.size.height);
    try std.testing.expectEqual(@as(f32, 200), model.find(child).?.rect.height);

    // The offset moves the child up.
    scroll_state.offset = 40;
    const scrolled = try engine.layout(scroll, Size.init(200, 200));
    try std.testing.expectEqual(@as(f32, -40), scrolled.find(child).?.rect.y);

    // A silly offset is clamped to 150 = 200 - 50 for this geometry.
    scroll_state.offset = 400;
    const clamped = try engine.layout(scroll, Size.init(200, 200));
    try std.testing.expectEqual(@as(f32, 150), scroll_state.offset);
    try std.testing.expectEqual(@as(f32, -150), clamped.find(child).?.rect.y);
}

test "a scroll viewport shrinks to a child that fits" {
    var child_storage: Node = undefined;
    const child = component.Spacer.node(&child_storage, component.Key.init(1), Size.init(80, 30));
    var scroll_state = component.ScrollState{};
    var storage: Node = undefined;
    const scroll = component.Scroll.node(&storage, component.Key.init(2), .{}, &scroll_state, child);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(scroll, Size.init(200, 200));

    // No dead space below a child smaller than the available height.
    try std.testing.expectEqual(@as(f32, 80), model.size.width);
    try std.testing.expectEqual(@as(f32, 30), model.size.height);
}

test "children that exceed a row align to the leading edge and overflow" {
    var a_storage: Node = undefined;
    const a = component.Spacer.node(&a_storage, component.Key.init(1), Size.init(40, 10));
    var b_storage: Node = undefined;
    const b = component.Spacer.node(&b_storage, component.Key.init(2), Size.init(40, 10));
    const children = [_]*const Node{ a, b };

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    // 50 px of space, 80 px of children. Every alignment yields the same
    // predictable result: pinned to the leading edge, overflowing the
    // trailing edge at x=40..80.
    inline for (.{ .start, .center, .end }) |alignment| {
        var storage: Node = undefined;
        const row = component.Row.node(&storage, component.Key.init(3), component.Modifier.none.withSize(50, 10), &children, 0, alignment, .start);
        const model = try engine.layout(row, Size.init(200, 200));
        try std.testing.expectEqual(@as(f32, 0), model.find(a).?.rect.x);
        try std.testing.expectEqual(@as(f32, 40), model.find(b).?.rect.x);
        try std.testing.expectEqual(@as(f32, 50), model.size.width);
    }
}

test "children that exceed a column align to the top and overflow" {
    var a_storage: Node = undefined;
    const a = component.Spacer.node(&a_storage, component.Key.init(1), Size.init(10, 40));
    var b_storage: Node = undefined;
    const b = component.Spacer.node(&b_storage, component.Key.init(2), Size.init(10, 40));
    const children = [_]*const Node{ a, b };

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    inline for (.{ .start, .center, .end }) |alignment| {
        var storage: Node = undefined;
        const column = component.Column.node(&storage, component.Key.init(3), component.Modifier.none.withSize(10, 50), &children, 0, alignment, .start);
        const model = try engine.layout(column, Size.init(200, 200));
        try std.testing.expectEqual(@as(f32, 0), model.find(a).?.rect.y);
        try std.testing.expectEqual(@as(f32, 40), model.find(b).?.rect.y);
        try std.testing.expectEqual(@as(f32, 50), model.size.height);
    }
}

test "a sizeless spacer reserves nothing" {
    var storage: Node = undefined;
    const spacer = component.Spacer.node(&storage, component.Key.none, null);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(spacer, Size.init(100, 100));

    try std.testing.expectEqual(@as(f32, 0), model.size.width);
    try std.testing.expectEqual(@as(f32, 0), model.size.height);
}

test "an invalid spacer size is rejected" {
    var storage: Node = undefined;
    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const negative = component.Spacer.node(&storage, component.Key.none, Size.init(-5, 10));
    try std.testing.expectError(Error.InvalidNode, engine.layout(negative, Size.init(100, 100)));

    const nan_size = component.Spacer.node(&storage, component.Key.none, Size.init(std.math.nan(f32), 1));
    try std.testing.expectError(Error.InvalidNode, engine.layout(nan_size, Size.init(100, 100)));
}

test "invalid node is rejected instead of producing geometry" {
    var bad_storage: Node = undefined;
    const bad = component.Column.node(&bad_storage, component.Key.none, .{}, &.{}, -1, .start, .start);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    try std.testing.expectError(Error.InvalidNode, engine.layout(bad, Size.init(100, 100)));
}

test "invalid constraints are rejected" {
    var storage: Node = undefined;
    const spacer = component.Spacer.node(&storage, component.Key.none, Size.square(4));

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    try std.testing.expectError(
        Error.InvalidNode,
        engine.layout(spacer, Size.init(-10, 10)),
    );
}

test "layout is deterministic across runs" {
    var a_storage: Node = undefined;
    var b_storage: Node = undefined;
    const a = component.Spacer.node(&a_storage, component.Key.none, Size.init(7, 3));
    const b = component.Spacer.node(&b_storage, component.Key.none, Size.init(11, 5));
    const children = [_]*const Node{ a, b };

    var row_storage: Node = undefined;
    const row = component.Row.node(&row_storage, component.Key.none, .{}, &children, 3, .center, .end);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const first = try engine.layout(row, Size.init(200, 100));
    const first_size = first.size;
    const first_x = first.find(b).?.rect.x;
    const first_y = first.find(b).?.rect.y;

    const second = try engine.layout(row, Size.init(200, 100));
    try std.testing.expectEqual(first_size.width, second.size.width);
    try std.testing.expectEqual(first_size.height, second.size.height);
    try std.testing.expectEqual(first_x, second.find(b).?.rect.x);
    try std.testing.expectEqual(first_y, second.find(b).?.rect.y);
}

test "model records every node once" {
    var leaf_storage: Node = undefined;
    const leaf = component.Text.node(&leaf_storage, component.Key.none, .{}, .{ .text = "zui" });

    var box_storage: Node = undefined;
    const box = component.Box.node(&box_storage, component.Key.none, .{}, leaf, .start, .start);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(box, Size.init(100, 100));
    try std.testing.expectEqual(@as(usize, 2), model.items.len);
    try std.testing.expect(model.find(leaf) != null);
    try std.testing.expect(model.find(box) != null);
}

test "cross axis alignment centres a short child" {
    var short_storage: Node = undefined;
    var tall_storage: Node = undefined;
    const short = component.Spacer.node(&short_storage, component.Key.none, Size.init(10, 10));
    const tall = component.Spacer.node(&tall_storage, component.Key.none, Size.init(10, 30));
    const children = [_]*const Node{ tall, short };

    var row_storage: Node = undefined;
    const row = component.Row.node(&row_storage, component.Key.none, .{}, &children, 0, .start, .center);

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const model = try engine.layout(row, Size.init(500, 500));
    try std.testing.expectEqual(@as(f32, 10), model.find(short).?.rect.y);
}

test "tree depth limit prevents stack overflow" {
    // Build a deeply nested box chain: each box wraps the previous one.
    // At depth 256 we should get TreeTooDeep.
    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    var root: *const Node = undefined;
    var storages: [257]Node = undefined;

    // Start with a leaf
    const leaf = component.Spacer.node(&storages[0], component.Key.none, Size.init(10, 10));
    root = leaf;

    // Wrap in boxes up to MAX_DEPTH (255) - should succeed
    var i: usize = 1;
    while (i <= MAX_DEPTH) : (i += 1) {
        const box_node = component.Box.node(
            &storages[i],
            component.Key.init(i),
            component.Modifier.none,
            root,
            .start,
            .start,
        );
        root = box_node;
    }

    // At MAX_DEPTH depth, layout should succeed
    const model = try engine.layout(root, Size.init(100, 100));
    const expected_items = @as(usize, @intCast(MAX_DEPTH)) + 1;
    try std.testing.expectEqual(expected_items, model.items.len);

    // One more level should fail
    const too_deep_box = component.Box.node(
        &storages[@as(usize, @intCast(MAX_DEPTH)) + 1],
        component.Key.init(256),
        component.Modifier.none,
        root,
        .start,
        .start,
    );
    try std.testing.expectError(Error.TreeTooDeep, engine.layout(too_deep_box, Size.init(100, 100)));
}

test "a model knows whether it is the current frame's" {
    var storage: Node = undefined;
    const root = component.Spacer.node(&storage, component.Key.init(1), Size.init(10, 10));

    var engine = Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const first = try engine.layout(root, Size.init(100, 100));
    try std.testing.expect(engine.isCurrent(first));
    try std.testing.expect(first.generation != 0);

    // Laying out again resets the arena the first model points into, so it is no
    // longer safe to dispatch against even though its contents still look valid.
    const second = try engine.layout(root, Size.init(100, 100));
    try std.testing.expect(engine.isCurrent(second));
    try std.testing.expect(!engine.isCurrent(first));
    try std.testing.expect(second.generation > first.generation);

    // A model that was never produced by an engine is never current.
    try std.testing.expect(!engine.isCurrent(.{ .items = &.{}, .size = Size.zero, .generation = 0 }));
}
