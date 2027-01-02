//! Node arena: caller-owned storage for one frame's node descriptions.
//!
//! A `Node` is a description, not an owner: it borrows its strings and the
//! pointers to its children, so their storage has to outlive the frame that
//! reads them. Until now that meant every application declared a struct with
//! one field per node plus fixed arrays for the children — `examples/notes.zig`
//! has about twenty of them — and rebuilt the tree by hand every frame.
//!
//! `NodeArena` replaces that with two flat buffers the caller owns, exactly the
//! way `TextFieldState` borrows an edit buffer:
//!
//! ```zig
//! var node_storage: [64]zui.Node = undefined;
//! var child_storage: [64]*const zui.Node = undefined;
//! var arena = zui.NodeArena.init(&node_storage, &child_storage);
//!
//! // once per frame:
//! arena.reset();
//! const title = try arena.text(zui.Key.init(1), .{}, .{ .text = "Hello" });
//! const button = try arena.button(zui.Key.init(2), .{}, "OK", onClick, &state);
//! const items = try arena.children(&.{ title, button });
//! const column = try arena.column(zui.Key.init(3), .{}, items, 8, .start, .start);
//! ```
//!
//! Rules, which are the same rules the rest of the framework follows:
//!
//! - **It never allocates.** The storage belongs to the caller, so there is no
//!   allocator to pass, nothing to `deinit`, and no allocation on the frame path.
//! - **Capacity is explicit and exhaustion is an error.** Running out of nodes or
//!   child slots returns `OutOfNodes` / `OutOfChildren` instead of writing past
//!   the buffer. Size the buffers for the deepest frame the application can
//!   build; `usedNodes` and `usedChildren` report the current usage and
//!   `peak_nodes` / `peak_children` the high-water mark to size them from.
//! - **`reset()` invalidates everything it handed out.** Pointers from an arena
//!   are valid until the next `reset`, which is the lifetime a node description
//!   has anyway — the layout engine's own arena has the same contract.
//! - **The convenience builders delegate to `component`.** They exist to keep
//!   call sites short, not to duplicate the component API; anything they do not
//!   cover is available through `node`.

const std = @import("std");
const component = @import("component.zig");

pub const Node = component.Node;
pub const Key = component.Key;
pub const Modifier = component.Modifier;
pub const NodeKind = component.NodeKind;
pub const TextContent = component.TextContent;
pub const TextFieldState = component.TextFieldState;
pub const ScrollState = component.ScrollState;
pub const Alignment = component.Alignment;
pub const Size = component.Size;

pub const Error = error{
    /// The node buffer is full. Increase the storage passed to `init`.
    OutOfNodes,
    /// The child-pointer buffer is full. Increase the storage passed to `init`.
    OutOfChildren,
};

pub const NodeArena = struct {
    /// Caller-owned storage for the nodes themselves.
    node_storage: []Node,
    /// Caller-owned storage for the child pointer arrays containers borrow.
    child_storage: []*const Node,
    node_count: usize = 0,
    child_count: usize = 0,
    /// Most nodes ever in use at once. Never reset; read it to size the buffers.
    peak_nodes: usize = 0,
    /// Most child pointers ever in use at once. Never reset.
    peak_children: usize = 0,

    /// Borrows both buffers. They must outlive the arena and everything it hands
    /// out, which in practice means they live where the application state lives
    /// — usually `main`.
    pub fn init(node_storage: []Node, child_storage: []*const Node) NodeArena {
        return .{ .node_storage = node_storage, .child_storage = child_storage };
    }

    /// Releases every node and child slice handed out so far, in O(1).
    ///
    /// Every pointer previously returned by this arena is dangling afterwards.
    /// That is the intended contract: a node description only ever lives for one
    /// frame, exactly like the layout model built from it.
    pub fn reset(arena: *NodeArena) void {
        arena.node_count = 0;
        arena.child_count = 0;
    }

    /// Nodes handed out since the last `reset`.
    pub fn usedNodes(arena: *const NodeArena) usize {
        return arena.node_count;
    }

    /// Child pointers handed out since the last `reset`.
    pub fn usedChildren(arena: *const NodeArena) usize {
        return arena.child_count;
    }

    /// Nodes still available before `OutOfNodes`.
    pub fn remainingNodes(arena: *const NodeArena) usize {
        return arena.node_storage.len - arena.node_count;
    }

    /// Child pointers still available before `OutOfChildren`.
    pub fn remainingChildren(arena: *const NodeArena) usize {
        return arena.child_storage.len - arena.child_count;
    }

    // -----------------------------------------------------------------
    // Generic builder
    // -----------------------------------------------------------------

    /// Builds one node in the arena. The component helpers below are the ones
    /// applications normally call; this is the escape hatch for anything they
    /// do not cover.
    pub fn node(arena: *NodeArena, key: Key, modifier: Modifier, kind: NodeKind) Error!*const Node {
        if (arena.node_count >= arena.node_storage.len) return Error.OutOfNodes;
        const storage = &arena.node_storage[arena.node_count];
        arena.node_count += 1;
        arena.peak_nodes = @max(arena.peak_nodes, arena.node_count);
        return Node.build(storage, key, modifier, kind);
    }

    /// Copies a list of child pointers into the arena and returns the copy.
    ///
    /// Containers borrow the slice they are given, so it has to live as long as
    /// the frame. Copying is what makes that safe: the caller can pass a
    /// temporary such as `&.{ a, b }` and the arena takes a copy of it.
    pub fn children(arena: *NodeArena, items: []const *const Node) Error![]const *const Node {
        if (items.len > arena.child_storage.len - arena.child_count) return Error.OutOfChildren;
        const start = arena.child_count;
        for (items, 0..) |item, index| {
            arena.child_storage[start + index] = item;
        }
        arena.child_count += items.len;
        arena.peak_children = @max(arena.peak_children, arena.child_count);
        return arena.child_storage[start..arena.child_count];
    }

    // -----------------------------------------------------------------
    // Component builders. Each one is a thin call into `component`.
    // -----------------------------------------------------------------

    pub fn spacer(arena: *NodeArena, key: Key, size: ?Size) Error!*const Node {
        return arena.node(key, .{}, .{ .spacer = .{ .size = size } });
    }

    pub fn text(arena: *NodeArena, key: Key, modifier: Modifier, content: TextContent) Error!*const Node {
        return arena.node(key, modifier, .{ .text = content });
    }

    pub fn button(
        arena: *NodeArena,
        key: Key,
        modifier: Modifier,
        label: []const u8,
        on_click: ?component.Button.ClickHandler,
        context: ?*anyopaque,
    ) Error!*const Node {
        return arena.buttonWith(key, modifier, label, on_click, context, .{});
    }

    pub fn buttonWith(
        arena: *NodeArena,
        key: Key,
        modifier: Modifier,
        label: []const u8,
        on_click: ?component.Button.ClickHandler,
        context: ?*anyopaque,
        options: component.Button.Options,
    ) Error!*const Node {
        return arena.node(key, modifier, .{ .button = .{
            .label = label,
            .enabled = options.enabled,
            .on_click = on_click,
            .context = context,
        } });
    }

    pub fn textField(
        arena: *NodeArena,
        key: Key,
        modifier: Modifier,
        state: *TextFieldState,
        style: TextContent.TextStyle,
    ) Error!*const Node {
        return arena.node(key, modifier, .{ .text_field = .{ .state = state, .style = style } });
    }

    pub fn scroll(
        arena: *NodeArena,
        key: Key,
        modifier: Modifier,
        state: *ScrollState,
        child: ?*const Node,
    ) Error!*const Node {
        return arena.node(key, modifier, .{ .scroll = .{ .state = state, .child = child } });
    }

    pub fn box(
        arena: *NodeArena,
        key: Key,
        modifier: Modifier,
        child: ?*const Node,
        alignment: Alignment,
        cross_alignment: Alignment,
    ) Error!*const Node {
        return arena.node(key, modifier, .{ .box = .{
            .child = child,
            .alignment = alignment,
            .cross_alignment = cross_alignment,
        } });
    }

    pub fn row(
        arena: *NodeArena,
        key: Key,
        modifier: Modifier,
        items: []const *const Node,
        spacing: f32,
        alignment: Alignment,
        cross_alignment: Alignment,
    ) Error!*const Node {
        return arena.node(key, modifier, .{ .row = .{
            .children = items,
            .spacing = spacing,
            .alignment = alignment,
            .cross_alignment = cross_alignment,
        } });
    }

    pub fn column(
        arena: *NodeArena,
        key: Key,
        modifier: Modifier,
        items: []const *const Node,
        spacing: f32,
        alignment: Alignment,
        cross_alignment: Alignment,
    ) Error!*const Node {
        return arena.node(key, modifier, .{ .column = .{
            .children = items,
            .spacing = spacing,
            .alignment = alignment,
            .cross_alignment = cross_alignment,
        } });
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "an arena hands out distinct nodes and counts them" {
    var node_storage: [4]Node = undefined;
    var child_storage: [4]*const Node = undefined;
    var arena = NodeArena.init(&node_storage, &child_storage);

    try testing.expectEqual(@as(usize, 0), arena.usedNodes());
    try testing.expectEqual(@as(usize, 4), arena.remainingNodes());

    const a = try arena.spacer(Key.init(1), Size.square(2));
    const b = try arena.spacer(Key.init(2), Size.square(3));

    try testing.expect(a != b);
    try testing.expectEqual(@as(usize, 2), arena.usedNodes());
    try testing.expectEqual(@as(usize, 2), arena.remainingNodes());
    try testing.expectEqual(@as(u64, 1), a.key.value);
    try testing.expectEqual(@as(u64, 2), b.key.value);
}

test "reset reuses the storage without touching the peak" {
    var node_storage: [4]Node = undefined;
    var child_storage: [4]*const Node = undefined;
    var arena = NodeArena.init(&node_storage, &child_storage);

    _ = try arena.spacer(Key.init(1), null);
    _ = try arena.spacer(Key.init(2), null);
    try testing.expectEqual(@as(usize, 2), arena.usedNodes());

    arena.reset();
    try testing.expectEqual(@as(usize, 0), arena.usedNodes());
    try testing.expectEqual(@as(usize, 2), arena.peak_nodes);

    // The same storage is handed out again, from the start.
    const again = try arena.spacer(Key.init(3), null);
    try testing.expect(again == &node_storage[0]);
    try testing.expectEqual(@as(usize, 2), arena.peak_nodes);
}

test "running out of nodes is an error, not a write past the buffer" {
    var node_storage: [2]Node = undefined;
    var child_storage: [2]*const Node = undefined;
    var arena = NodeArena.init(&node_storage, &child_storage);

    const first = try arena.spacer(Key.init(1), null);
    const second = try arena.spacer(Key.init(2), null);
    try testing.expectError(Error.OutOfNodes, arena.spacer(Key.init(3), null));

    // The nodes already handed out are untouched and still usable.
    try testing.expectEqual(@as(u64, 1), first.key.value);
    try testing.expectEqual(@as(u64, 2), second.key.value);
    try testing.expectEqual(@as(usize, 2), arena.usedNodes());

    // And the arena recovers after a reset.
    arena.reset();
    _ = try arena.spacer(Key.init(4), null);
}

test "children are copied into the arena and counted" {
    var node_storage: [4]Node = undefined;
    var child_storage: [4]*const Node = undefined;
    var arena = NodeArena.init(&node_storage, &child_storage);

    const a = try arena.spacer(Key.init(1), null);
    const b = try arena.spacer(Key.init(2), null);

    const items = try arena.children(&.{ a, b });
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expect(items[0] == a);
    try testing.expect(items[1] == b);
    try testing.expectEqual(@as(usize, 2), arena.usedChildren());

    // The returned slice lives in the arena, not in the caller's temporary.
    try testing.expectEqual(@intFromPtr(&child_storage[0]), @intFromPtr(items.ptr));

    try testing.expectError(Error.OutOfChildren, arena.children(&.{ a, b, a }));
}

test "an empty arena refuses what needs room and accepts what does not" {
    var node_storage: [0]Node = undefined;
    var child_storage: [0]*const Node = undefined;
    var arena = NodeArena.init(&node_storage, &child_storage);

    try testing.expectError(Error.OutOfNodes, arena.spacer(Key.none, null));

    // An empty child list needs no room, so it succeeds even with no capacity
    // at all. Asking for nothing is not a failure — the previous version of
    // this test asserted the opposite and was wrong about the contract.
    const no_items = [_]*const Node{};
    const empty = try arena.children(&no_items);
    try testing.expectEqual(@as(usize, 0), empty.len);

    // Anything that does need room is an error, never a write past the end.
    var dummy: Node = undefined;
    const one_item = [_]*const Node{&dummy};
    try testing.expectError(Error.OutOfChildren, arena.children(&one_item));

    try testing.expectEqual(@as(usize, 0), arena.remainingNodes());
    try testing.expectEqual(@as(usize, 0), arena.remainingChildren());
}

test "every component builder produces a valid node of the right kind" {
    var node_storage: [8]Node = undefined;
    var child_storage: [8]*const Node = undefined;
    var arena = NodeArena.init(&node_storage, &child_storage);

    var buffer: [8]u8 = undefined;
    var field_state = TextFieldState.init(&buffer);
    var scroll_state = ScrollState{};

    const leaf = try arena.text(Key.init(1), .{}, .{ .text = "hi" });
    const btn = try arena.buttonWith(Key.init(2), .{}, "OK", null, null, .{ .enabled = false });
    const field = try arena.textField(Key.init(3), .{}, &field_state, .{});
    const scrolled = try arena.scroll(Key.init(4), .{}, &scroll_state, leaf);
    const boxed = try arena.box(Key.init(5), .{}, leaf, .center, .center);
    const items = try arena.children(&.{ leaf, btn });
    const in_row = try arena.row(Key.init(6), .{}, items, 4, .start, .start);
    const in_column = try arena.column(Key.init(7), .{}, items, 4, .start, .start);
    const blank = try arena.spacer(Key.init(8), null);

    try testing.expect(leaf.kind == .text);
    try testing.expect(btn.kind == .button);
    try testing.expect(!btn.kind.button.enabled);
    try testing.expect(field.kind == .text_field);
    try testing.expect(scrolled.kind == .scroll);
    try testing.expect(boxed.kind == .box);
    try testing.expect(in_row.kind == .row);
    try testing.expect(in_column.kind == .column);
    try testing.expect(blank.kind == .spacer);

    inline for (.{ leaf, btn, field, scrolled, boxed, in_row, in_column, blank }) |item| {
        try testing.expect(item.isValid());
    }
}

test "a tree built in the arena lays out like the hand-written one" {
    const layout = @import("layout.zig");

    var node_storage: [8]Node = undefined;
    var child_storage: [8]*const Node = undefined;
    var arena = NodeArena.init(&node_storage, &child_storage);

    var engine = layout.Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const size = Size.init(200, 100);
    var frame: usize = 0;
    // Rebuilding the whole tree every frame is what a real application does;
    // the arena has to make that cheap and stable rather than merely possible.
    while (frame < 3) : (frame += 1) {
        arena.reset();
        const a = try arena.spacer(Key.init(1), Size.init(10, 10));
        const b = try arena.spacer(Key.init(2), Size.init(30, 20));
        const items = try arena.children(&.{ a, b });
        const root = try arena.row(Key.init(3), .{}, items, 6, .start, .start);

        const model = try engine.layout(root, size);
        try testing.expectEqual(@as(f32, 46), model.size.width); // 10 + 6 + 30
        try testing.expectEqual(@as(f32, 20), model.size.height);
        try testing.expectEqual(@as(f32, 16), model.find(b).?.rect.x);
    }

    try testing.expectEqual(@as(usize, 3), arena.peak_nodes);
    try testing.expectEqual(@as(usize, 2), arena.peak_children);
}
