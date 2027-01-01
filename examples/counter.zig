//! Counter example: a button, a click handler and a label that shows the count.
//!
//! Demonstrates the smallest complete interactive application: state owned by
//! `main`, a tree rebuilt in place every frame, a click handler that mutates that
//! state, and event dispatch. There is no reactive state anywhere (that is
//! Phase 3): the loop redraws when dispatch says an event changed something.
//!
//! Requires a graphical session (DISPLAY).
//! Run: zig build run-counter

const std = @import("std");
const zui = @import("zui");
const platform = @import("platform");

const Node = zui.Node;
const Modifier = zui.Modifier;
const EdgeInsets = zui.EdgeInsets;
const Size = zui.Size;
const Key = zui.Key;

const window_width: u16 = 640;
const window_height: u16 = 420;

/// Application state. It lives in `main` so that everything the tree borrows
/// outlives every frame.
const State = struct {
    clicks: usize = 0,
    /// Interaction state maintained by event dispatch: hover and press feedback.
    dispatch_state: zui.DispatchState = .empty,
};

/// Every node the tree points at, plus the buffer the count label borrows.
/// Declared in `main` so the pointers stay valid for the whole frame: a `Node`
/// is a description, not an owner.
const Interface = struct {
    root: Node = undefined,
    column: Node = undefined,
    title: Node = undefined,
    count: Node = undefined,
    button: Node = undefined,
    children: [3]*const Node = undefined,
    /// Storage for the formatted count. The text node borrows the slice, so it
    /// has to live here rather than in a local of `build`.
    count_buffer: [32]u8 = undefined,

    fn build(ui: *Interface, state: *State, size_value: Size) *const Node {
        const palette = zui.Theme.light.palette;

        ui.title = zui.Text.node(
            &ui.title,
            Key.init(1),
            .{},
            .{ .text = "ZUI counter", .style = .{ .size = 28, .color = palette.on_background } },
        ).*;

        const count_text = std.fmt.bufPrint(&ui.count_buffer, "Clicks: {d}", .{state.clicks}) catch "";
        ui.count = zui.Text.node(
            &ui.count,
            Key.init(2),
            .{},
            .{ .text = count_text, .style = .{ .size = 20, .color = palette.primary } },
        ).*;

        ui.button = zui.Button.node(
            &ui.button,
            Key.init(3),
            Modifier.none.withSize(200, 48),
            "Increment",
            onIncrement,
            state,
        ).*;

        ui.children = .{ &ui.title, &ui.count, &ui.button };
        ui.column = zui.Column.node(&ui.column, Key.init(4), .{}, &ui.children, 16, .center, .center).*;

        ui.root = zui.Box.node(
            &ui.root,
            Key.init(5),
            Modifier.none
                .withSize(size_value.width, size_value.height)
                .withPadding(EdgeInsets.all(48))
                .withBackground(palette.background),
            &ui.column,
            .center,
            .center,
        ).*;

        return &ui.root;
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
    const root = ui.build(state, size_value);
    app.interaction = state.dispatch_state.interaction();
    const model = try app.renderFrame(root);
    try app.present();
    return model;
}
