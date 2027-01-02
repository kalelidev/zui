//! Counter example: a button, a click handler and a label that shows the count.
//!
//! Demonstrates the smallest complete interactive application: state owned by
//! `main`, a tree rebuilt every frame with `zui.Ui`, a click handler that
//! mutates that state, and event dispatch. There is no reactive state anywhere
//! (that is Phase 3): the loop redraws when dispatch says an event changed
//! something.
//!
//! Component identity comes from each node's position, so no keys are written.
//!
//! Requires a graphical session (DISPLAY).
//! Run: zig build run-counter

const std = @import("std");
const zui = @import("zui");
const platform = @import("platform");

const Modifier = zui.Modifier;
const EdgeInsets = zui.EdgeInsets;
const Size = zui.Size;

const window_width: u16 = 640;
const window_height: u16 = 420;

/// Application state. It lives in `main` so that everything the tree borrows
/// outlives every frame.
const State = struct {
    clicks: usize = 0,
    /// Interaction state maintained by event dispatch: hover and press feedback.
    dispatch_state: zui.DispatchState = .empty,
};

/// Room for one frame: 8 nodes and 32 bytes of formatted text.
const Storage = zui.Ui.Storage(8, 32);

/// The whole interface. No keys, no child arrays, no per-node storage.
fn view(ui: *zui.Ui, state: *State, size: Size) !*const zui.Node {
    const palette = zui.Theme.light.palette;
    ui.begin();
    return ui.finish(ui.box(.{
        .modifier = Modifier.none
            .withSize(size.width, size.height)
            .withPadding(EdgeInsets.all(48))
            .withBackground(palette.background),
        .alignment = .center,
        .cross_alignment = .center,
    }, ui.column(.{ .spacing = 16, .alignment = .center, .cross_alignment = .center }, .{
        ui.text("ZUI counter", .{ .style = .{ .size = 28, .color = palette.on_background } }),
        ui.text(ui.fmt("Clicks: {d}", .{state.clicks}), .{ .style = .{ .size = 20, .color = palette.primary } }),
        ui.button("Increment", onIncrement, state, .{ .modifier = Modifier.none.withSize(200, 48) }),
    })));
}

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
    var storage: Storage = .{};
    var ui = zui.Ui.init(&storage);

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
fn frame(app: *zui.App, ui: *zui.Ui, state: *State, size_value: Size) !zui.LayoutModel {
    const root = try view(ui, state, size_value);
    app.interaction = state.dispatch_state.interaction();
    const model = try app.renderFrame(root);
    try app.present();
    return model;
}
