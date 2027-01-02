//! Counter example: a button, a click handler and a label that shows the count.
//!
//! Demonstrates the smallest complete interactive application: state owned by
//! `main`, a tree rebuilt every frame out of a `NodeArena`, a click handler that
//! mutates that state, and event dispatch. There is no reactive state anywhere
//! (that is Phase 3): the loop redraws when dispatch says an event changed
//! something.
//!
//! The tree is built with `NodeArena` rather than with one struct field per
//! node, which is the pattern the other examples had to spell out by hand.
//!
//! Requires a graphical session (DISPLAY).
//! Run: zig build run-counter

const std = @import("std");
const zui = @import("zui");
const platform = @import("platform");

const Modifier = zui.Modifier;
const EdgeInsets = zui.EdgeInsets;
const Size = zui.Size;
const Key = zui.Key;

const window_width: u16 = 640;
const window_height: u16 = 420;

/// How many nodes and child pointers one frame needs. Size these for the deepest
/// frame the application can build: the arena reports `OutOfNodes` rather than
/// writing past the end, and `peak_nodes` says what the real high-water mark is.
const max_nodes = 8;
const max_children = 8;

/// Application state. It lives in `main` so that everything the tree borrows
/// outlives every frame.
const State = struct {
    clicks: usize = 0,
    /// Interaction state maintained by event dispatch: hover and press feedback.
    dispatch_state: zui.DispatchState = .empty,
};

/// Everything one frame's tree borrows. The arena owns the nodes; this owns the
/// buffers the arena hands out and the strings the nodes borrow.
const Interface = struct {
    node_storage: [max_nodes]zui.Node = undefined,
    child_storage: [max_children]*const zui.Node = undefined,
    arena: zui.NodeArena = undefined,
    /// Storage for the formatted count. The text node borrows the slice, so it
    /// has to live here rather than in a local of `build`.
    count_buffer: [32]u8 = undefined,

    fn init(ui: *Interface) void {
        ui.arena = zui.NodeArena.init(&ui.node_storage, &ui.child_storage);
    }

    fn build(ui: *Interface, state: *State, size_value: Size) !*const zui.Node {
        const palette = zui.Theme.light.palette;
        const arena = &ui.arena;
        arena.reset();

        const title = try arena.text(Key.init(1), .{}, .{
            .text = "ZUI counter",
            .style = .{ .size = 28, .color = palette.on_background },
        });

        const count_text = std.fmt.bufPrint(&ui.count_buffer, "Clicks: {d}", .{state.clicks}) catch "";
        const count = try arena.text(Key.init(2), .{}, .{
            .text = count_text,
            .style = .{ .size = 20, .color = palette.primary },
        });

        const button = try arena.button(
            Key.init(3),
            Modifier.none.withSize(200, 48),
            "Increment",
            onIncrement,
            state,
        );

        const items = try arena.children(&.{ title, count, button });
        const column = try arena.column(Key.init(4), .{}, items, 16, .center, .center);

        return arena.box(
            Key.init(5),
            Modifier.none
                .withSize(size_value.width, size_value.height)
                .withPadding(EdgeInsets.all(48))
                .withBackground(palette.background),
            column,
            .center,
            .center,
        );
    }
};

/// The click handler. The context pointer is borrowed, never owned: `main` keeps
/// the state alive for as long as the button can be clicked.
fn onIncrement(context: ?*anyopaque) void {
    const state: *State = @ptrCast(@alignCast(context.?));
    state.clicks += 1;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var runtime = platform.x11.Runtime.init("ZUI Counter", window_width, window_height) catch |err| {
        std.debug.print(
            "cannot open X11 window ({s}): set DISPLAY\n",
            .{@errorName(err)},
        );
        return err;
    };
    defer runtime.deinit();

    var app = try zui.App.init(gpa, .{
        .surface_size = Size.init(@floatFromInt(window_width), @floatFromInt(window_height)),
        .theme = zui.Theme.light,
    });
    defer app.deinit();

    runtime.attach(&app);

    var state: State = .{};
    var ui: Interface = .{};
    ui.init();

    // The first frame has to exist before the first event can be dispatched:
    // hit-testing and dispatch work against a laid-out model.
    var model = try frame(&app, &ui, &state, runtime.size());

    var dirty = false;
    while (runtime.running()) {
        while (runtime.pollEvent()) |event| {
            const outcome = zui.events.dispatch(&state.dispatch_state, model, event);
            if (outcome.needs_redraw) dirty = true;
            if (outcome.should_close) runtime.should_close = true;
        }
        // A repaint the application cannot see as an event: the window contents
        // were lost (expose) or the geometry changed.
        if (runtime.takeRedraw()) dirty = true;

        if (dirty) {
            dirty = false;
            model = try frame(&app, &ui, &state, runtime.size());
        }

        // Wait for the next event instead of spinning: an idle window costs no CPU.
        if (runtime.running() and !dirty) {
            if (runtime.waitEvent()) |event| {
                const outcome = zui.events.dispatch(&state.dispatch_state, model, event);
                if (outcome.needs_redraw) dirty = true;
                if (outcome.should_close) runtime.should_close = true;
            }
        }
    }

    std.debug.print("counter closed after {d} clicks\n", .{state.clicks});
}

/// Lays out, paints and presents one frame, returning the model dispatch needs.
fn frame(app: *zui.App, ui: *Interface, state: *State, size_value: Size) !zui.LayoutModel {
    const root = try ui.build(state, size_value);
    app.interaction = state.dispatch_state.interaction();
    const model = try app.renderFrame(root);
    try app.present();
    return model;
}
