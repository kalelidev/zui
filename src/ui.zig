//! Declarative builder over `NodeArena`.
//!
//! Identity is the slot a node occupies in its parent, so applications write no
//! keys for static trees. A `null` child keeps its slot, which means a
//! conditional child does not shift the identity of its siblings. Dynamic lists
//! use `keyed`, so identity follows the item when the list is reordered.
//!
//! Nothing allocates: the caller owns a `Ui.Storage`. Running out of room is
//! reported by `finish`, so builder calls can be nested without `try`.

const std = @import("std");
const component = @import("component.zig");
const node_arena = @import("node_arena.zig");

const Node = component.Node;
const Key = component.Key;
const Modifier = component.Modifier;
const Alignment = component.Alignment;

pub const Error = error{ OutOfNodes, OutOfChildren, OutOfText, DuplicateKey, TreeTooDeep };

const max_depth = 128;
const empty_node: Node = .{ .kind = .{ .spacer = .{} } };

/// What a button does. Handlers receive their state already typed, and `with`
/// also carries a value (an item id, an index) inside the node itself, so no
/// per-item context has to be stored. Nothing allocates.
pub const Action = struct {
    on_click: ?*const fn (?*anyopaque) void = null,
    on_value: ?*const fn (?*anyopaque, u64) void = null,
    context: ?*anyopaque = null,
    value: u64 = 0,

    /// A button that does nothing.
    pub const none: Action = .{};

    /// Calls `handler(state)`. `state` is borrowed.
    pub fn call(comptime handler: anytype, state: anytype) Action {
        const Pointer = @TypeOf(state);
        const Trampoline = struct {
            fn run(context: ?*anyopaque) void {
                handler(@as(Pointer, @ptrCast(@alignCast(context.?))));
            }
        };
        return .{ .on_click = Trampoline.run, .context = state };
    }

    /// Calls `handler(state, value)`. `state` is borrowed, `value` is copied.
    pub fn with(comptime handler: anytype, state: anytype, value: u64) Action {
        const Pointer = @TypeOf(state);
        const Trampoline = struct {
            fn run(context: ?*anyopaque, argument: u64) void {
                handler(@as(Pointer, @ptrCast(@alignCast(context.?))), argument);
            }
        };
        return .{ .on_value = Trampoline.run, .context = state, .value = value };
    }
};

pub const TextOptions = struct {
    modifier: Modifier = .{},
    style: component.TextContent.TextStyle = .{},
};

pub const ButtonOptions = struct {
    modifier: Modifier = .{},
    enabled: bool = true,
};

pub const ScrollOptions = struct {
    modifier: Modifier = .{},
};

pub const LinearOptions = struct {
    modifier: Modifier = .{},
    spacing: f32 = 0,
    alignment: Alignment = .start,
    cross_alignment: Alignment = .start,
};

pub const BoxOptions = struct {
    modifier: Modifier = .{},
    alignment: Alignment = .start,
    cross_alignment: Alignment = .start,
};

pub const Ui = struct {
    arena: node_arena.NodeArena,
    slots: []Slot,
    text_buffer: []u8,
    text_len: usize = 0,
    failure: ?Error = null,

    const Slot = struct { value: u64 = 0, explicit: bool = false };

    /// Caller-owned memory for one frame. It must not move while a `Ui` uses it.
    pub fn Storage(comptime max_nodes: usize, comptime max_text: usize) type {
        return struct {
            nodes: [max_nodes]Node = undefined,
            children: [max_nodes]*const Node = undefined,
            slots: [max_nodes]Slot = undefined,
            text: [max_text]u8 = undefined,
        };
    }

    pub fn init(storage: anytype) Ui {
        return .{
            .arena = .init(&storage.nodes, &storage.children),
            .slots = &storage.slots,
            .text_buffer = &storage.text,
        };
    }

    /// Starts a frame. Everything built before is invalid afterwards.
    pub fn begin(ui: *Ui) void {
        ui.arena.reset();
        ui.text_len = 0;
        ui.failure = null;
    }

    /// Ends a frame: reports any failure and gives every node its identity.
    pub fn finish(ui: *Ui, root: *const Node) Error!*const Node {
        if (ui.failure) |failure| return failure;
        try ui.identify(root, 0, 0, 0);
        return root;
    }

    /// Formats a string that lives as long as the frame.
    pub fn fmt(ui: *Ui, comptime format: []const u8, args: anytype) []const u8 {
        const written = std.fmt.bufPrint(ui.text_buffer[ui.text_len..], format, args) catch {
            ui.fail(Error.OutOfText);
            return "";
        };
        ui.text_len += written.len;
        return written;
    }

    pub fn text(ui: *Ui, content: []const u8, options: TextOptions) *const Node {
        return ui.add(options.modifier, .{ .text = .{ .text = content, .style = options.style } });
    }

    pub fn button(ui: *Ui, label: []const u8, action: Action, options: ButtonOptions) *const Node {
        return ui.add(options.modifier, .{ .button = .{
            .label = label,
            .enabled = options.enabled,
            .on_click = action.on_click,
            .on_value = action.on_value,
            .context = action.context,
            .value = action.value,
        } });
    }

    /// `state` is borrowed and must outlive the node.
    pub fn textField(ui: *Ui, state: *component.TextFieldState, options: TextOptions) *const Node {
        return ui.add(options.modifier, .{ .text_field = .{ .state = state, .style = options.style } });
    }

    /// `state` is borrowed and holds the scroll offset.
    pub fn scroll(ui: *Ui, state: *component.ScrollState, options: ScrollOptions, child: ?*const Node) *const Node {
        return ui.add(options.modifier, .{ .scroll = .{ .state = state, .child = child } });
    }

    pub fn spacer(ui: *Ui, size: ?component.Size) *const Node {
        return ui.add(.{}, .{ .spacer = .{ .size = size } });
    }

    /// `items` is a tuple (entries may be `null`) or a slice of nodes.
    pub fn column(ui: *Ui, options: LinearOptions, items: anytype) *const Node {
        return ui.add(options.modifier, .{ .column = .{
            .children = ui.collect(items),
            .spacing = options.spacing,
            .alignment = options.alignment,
            .cross_alignment = options.cross_alignment,
        } });
    }

    /// `items` is a tuple (entries may be `null`) or a slice of nodes.
    pub fn row(ui: *Ui, options: LinearOptions, items: anytype) *const Node {
        return ui.add(options.modifier, .{ .row = .{
            .children = ui.collect(items),
            .spacing = options.spacing,
            .alignment = options.alignment,
            .cross_alignment = options.cross_alignment,
        } });
    }

    pub fn box(ui: *Ui, options: BoxOptions, child: ?*const Node) *const Node {
        return ui.add(options.modifier, .{ .box = .{
            .child = child,
            .alignment = options.alignment,
            .cross_alignment = options.cross_alignment,
        } });
    }

    /// Gives `node` an identity that follows `id` instead of its position.
    /// `id` must be unique among its siblings.
    pub fn keyed(ui: *Ui, id: u64, node: *const Node) *const Node {
        if (ui.indexOf(node)) |index| ui.slots[index] = .{ .value = id, .explicit = true };
        return node;
    }

    fn fail(ui: *Ui, failure: Error) void {
        if (ui.failure == null) ui.failure = failure;
    }

    fn add(ui: *Ui, modifier: Modifier, kind: component.NodeKind) *const Node {
        const index = ui.arena.usedNodes();
        const node = ui.arena.node(Key.none, modifier, kind) catch |err| {
            ui.fail(err);
            return &empty_node;
        };
        ui.slots[index] = .{};
        return node;
    }

    fn indexOf(ui: *const Ui, node: *const Node) ?usize {
        const base = @intFromPtr(ui.arena.node_storage.ptr);
        const address = @intFromPtr(node);
        if (address < base) return null;
        const index = (address - base) / @sizeOf(Node);
        return if (index < ui.arena.usedNodes()) index else null;
    }

    fn place(ui: *Ui, node: *const Node, position: usize) void {
        const index = ui.indexOf(node) orelse return;
        if (!ui.slots[index].explicit) ui.slots[index].value = position;
    }

    fn collect(ui: *Ui, items: anytype) []const *const Node {
        const start = ui.arena.child_count;
        switch (@typeInfo(@TypeOf(items))) {
            .pointer => for (items, 0..) |item, position| ui.append(item, position),
            else => inline for (items, 0..) |item, position| ui.append(item, position),
        }
        return ui.arena.child_storage[start..ui.arena.child_count];
    }

    fn append(ui: *Ui, item: ?*const Node, position: usize) void {
        const node = item orelse return;
        if (ui.arena.remainingChildren() == 0) return ui.fail(Error.OutOfChildren);
        ui.place(node, position);
        ui.arena.child_storage[ui.arena.child_count] = node;
        ui.arena.child_count += 1;
        ui.arena.peak_children = @max(ui.arena.peak_children, ui.arena.child_count);
    }

    fn identify(ui: *Ui, node: *const Node, parent: u64, position: usize, depth: usize) Error!void {
        if (depth >= max_depth) return Error.TreeTooDeep;
        var id = parent;
        if (ui.indexOf(node)) |index| {
            const slot = ui.slots[index];
            const value = if (slot.explicit) slot.value else position;
            const tag = (@as(u64, @backingInt(std.meta.activeTag(node.kind))) << 1) | @intFromBool(slot.explicit);
            id = mix(mix(parent, tag), value);
            ui.arena.node_storage[index].key = .init(if (id == 0) 1 else id);
        }
        const items = node.children();
        for (items, 0..) |child, i| {
            const child_position = if (ui.indexOf(child)) |c| ui.slots[c].value else i;
            try ui.identify(child, id, child_position, depth + 1);
        }
        if (std.debug.runtime_safety) {
            for (items, 0..) |child, i| {
                for (items[i + 1 ..]) |other| {
                    if (child != &empty_node and child.key.eql(other.key)) return Error.DuplicateKey;
                }
            }
        }
        if (node.boxChild()) |child| try ui.identify(child, id, 0, depth + 1);
        if (node.scrollChild()) |child| try ui.identify(child, id, 0, depth + 1);
    }

    /// SplitMix64 finalizer: cheap and well distributed.
    fn mix(seed: u64, value: u64) u64 {
        var z = seed +% 0x9E3779B97F4A7C15 +% value;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }
};

const testing = std.testing;
const events = @import("events.zig");
const layout = @import("layout.zig");

test "a click delivers the typed state and the value" {
    const State = struct {
        picked: u64 = 0,
        plain: bool = false,
        fn pick(state: *@This(), id: u64) void {
            state.picked = id;
        }
        fn press(state: *@This()) void {
            state.plain = true;
        }
    };
    var state: State = .{};
    var storage: Ui.Storage(4, 0) = .{};
    var ui = Ui.init(&storage);
    ui.begin();
    const size: Modifier = Modifier.none.withSize(40, 20);
    const root = try ui.finish(ui.column(.{}, .{
        ui.button("a", .with(State.pick, &state, 42), .{ .modifier = size }),
        ui.button("b", .call(State.press, &state), .{ .modifier = size }),
    }));

    var engine = layout.Engine.init(testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(root, .{ .width = 100, .height = 100 });
    var dispatch: events.State = .empty;
    for ([_]f32{ 10, 30 }) |y| {
        _ = events.dispatch(&dispatch, model, .{ .pointer_down = .{ .position = .{ .x = 10, .y = y }, .button = .left } });
        _ = events.dispatch(&dispatch, model, .{ .pointer_up = .{ .position = .{ .x = 10, .y = y }, .button = .left } });
    }
    try testing.expectEqual(@as(u64, 42), state.picked);
    try testing.expect(state.plain);
}

test "identity is stable across rebuilds and unaffected by a conditional sibling" {
    var storage: Ui.Storage(8, 16) = .{};
    var ui = Ui.init(&storage);
    var keys: [2]Key = undefined;
    for ([_]bool{ false, true }, &keys) |show, *key| {
        ui.begin();
        const warning: ?*const Node = if (show) ui.text("!", .{}) else null;
        const button = ui.button("OK", .none, .{});
        _ = try ui.finish(ui.column(.{}, .{ warning, button }));
        key.* = button.key;
    }
    try testing.expect(!keys[0].isNone());
    try testing.expect(keys[0].eql(keys[1]));
}

test "keyed items keep their identity and their children's when reordered" {
    var storage: Ui.Storage(16, 16) = .{};
    var ui = Ui.init(&storage);
    var outer: [2]Key = undefined;
    var inner: [2]Key = undefined;
    for ([_][2]u64{ .{ 10, 20 }, .{ 20, 10 } }, 0..) |order, round| {
        ui.begin();
        var items: [2]*const Node = undefined;
        for (order, &items) |id, *item| {
            const label = ui.text("item", .{});
            item.* = ui.keyed(id, ui.row(.{}, .{label}));
        }
        _ = try ui.finish(ui.column(.{}, @as([]const *const Node, &items)));
        const ten = items[if (order[0] == 10) 0 else 1];
        outer[round] = ten.key;
        inner[round] = ten.children()[0].key;
    }
    try testing.expect(outer[0].eql(outer[1]));
    try testing.expect(inner[0].eql(inner[1]));
}

test "text field, scroll and spacer borrow their state and get keys" {
    var storage: Ui.Storage(8, 4) = .{};
    var ui = Ui.init(&storage);
    var buffer: [8]u8 = undefined;
    var field_state = component.TextFieldState.init(&buffer);
    var scroll_state: component.ScrollState = .{};
    ui.begin();
    const field = ui.textField(&field_state, .{});
    const gap = ui.spacer(.square(4));
    const list = ui.scroll(&scroll_state, .{}, ui.column(.{}, .{ field, gap }));
    _ = try ui.finish(list);
    try testing.expect(field.kind.text_field.state == &field_state);
    try testing.expect(list.kind.scroll.state == &scroll_state);
    try testing.expect(!field.key.isNone() and !field.key.eql(gap.key));
}

test "duplicate ids and exhausted storage are errors" {
    var storage: Ui.Storage(3, 4) = .{};
    var ui = Ui.init(&storage);

    ui.begin();
    const a = ui.keyed(1, ui.text("a", .{}));
    const b = ui.keyed(1, ui.text("b", .{}));
    const root = ui.column(.{}, .{ a, b });
    if (std.debug.runtime_safety) try testing.expectError(Error.DuplicateKey, ui.finish(root));

    ui.begin();
    for (0..3) |_| _ = ui.text("x", .{});
    try testing.expectError(Error.OutOfNodes, ui.finish(ui.text("y", .{})));

    ui.begin();
    const label = ui.fmt("{d}", .{123456});
    try testing.expectError(Error.OutOfText, ui.finish(ui.text(label, .{})));
}
