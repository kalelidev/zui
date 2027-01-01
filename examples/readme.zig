//! The minimal ZUI application, extracted verbatim from README.md.
//!
//! This file exists so the snippet in the README is proven to compile and run
//! rather than merely look plausible. If the README changes, change this too.
//!
//! Run: zig build run-readme
const std = @import("std");
const zui = @import("zui");
const platform = @import("platform");

/// Every node the tree points at. The layout engine borrows these pointers, so
/// they must outlive the frame loop — this struct is the application's window.
const Ui = struct {
    root: zui.Node = undefined,
    column: zui.Node = undefined,
    title: zui.Node = undefined,
    button: zui.Node = undefined,
    children: [2]*const zui.Node = undefined,
    /// Storage for the button label, which the button node borrows.
    label_buffer: [32]u8 = undefined,
    clicks: usize = 0,
    /// Hover and press feedback, maintained by event dispatch.
    dispatch_state: zui.DispatchState = .empty,

    fn build(ui: *Ui) *const zui.Node {
        ui.title = zui.Text.node(&ui.title, zui.Key.init(1), .{}, .{
            .text = "Hello, ZUI",
            .style = .{ .size = 28, .color = zui.Color.fromRgb(0x1A1A1A), .weight = .bold },
        }).*;

        const label = std.fmt.bufPrint(&ui.label_buffer, "Clicks: {d}", .{ui.clicks}) catch "";
        ui.button = zui.Button.node(
            &ui.button,
            zui.Key.init(2),
            zui.Modifier.none.withSize(160, 40),
            label,
            onClick,
            ui,
        ).*;

        ui.children = .{ &ui.title, &ui.button };
        ui.column = zui.Column.node(&ui.column, zui.Key.init(3), .{}, &ui.children, 12, .start, .start).*;

        ui.root = zui.Box.node(
            &ui.root,
            zui.Key.init(0),
            zui.Modifier.none
                .withSize(480, 240)
                .withPadding(zui.EdgeInsets.all(32))
                .withBackground(zui.Theme.light.palette.background),
            &ui.column,
            .start,
            .start,
        ).*;

        return &ui.root;
    }
};

/// The handler runs on a completed click. The context is borrowed: `main` keeps
/// `ui` alive for as long as the window exists.
fn onClick(context: ?*anyopaque) void {
    const ui: *Ui = @ptrCast(@alignCast(context.?));
    ui.clicks += 1;
}

pub fn main(init: std.process.Init) !void {
    // 1. Open a window. This is the only platform-specific line: swap
    //    `platform.x11` for `platform.sdl3` and nothing else changes.
    var runtime = try platform.x11.Runtime.init("Hello, ZUI", 480, 240);
    defer runtime.deinit();

    // 2. Create the runtime that owns layout, the renderer and the theme.
    var app = try zui.App.init(init.gpa, .{
        .surface_size = zui.Size.init(480, 240),
        .theme = zui.Theme.light,
    });
    defer app.deinit();

    runtime.attach(&app);

    var ui: Ui = .{};

    // 3. Draw the first frame. Its model is what event dispatch hit-tests
    //    against, so it has to exist before the first event can be handled.
    var model = try app.draw(ui.build());

    // 4. Block on input. An idle window uses no CPU.
    var dirty = false;
    while (runtime.running()) {
        // Drain what is already queued before blocking, so a burst of events is
        // handled in one pass and the loop cannot miss a pending close.
        while (runtime.pollEvent()) |event| {
            const outcome = zui.events.dispatch(&ui.dispatch_state, model, event);
            if (outcome.needs_redraw) dirty = true;
            if (outcome.should_close) runtime.should_close = true;
        }

        // An expose or a resize already arrives as `needs_redraw` through
        // dispatch. `takeRedraw` covers the rest: the platform knows the window
        // has to be painted again without an event the application can see.
        if (runtime.takeRedraw()) dirty = true;

        if (dirty) {
            dirty = false;
            const size_value = runtime.size();
            // A minimized window reports a zero size. `App` would fall back to
            // the last valid size, but painting into a zero-area window is
            // wasted work, so skip the frame.
            if (size_value.width >= 1 and size_value.height >= 1) {
                app.interaction = ui.dispatch_state.interaction();
                model = try app.draw(ui.build());
            }
        }

        if (runtime.running() and !dirty) {
            const event = runtime.waitEvent() orelse break;
            const outcome = zui.events.dispatch(&ui.dispatch_state, model, event);
            if (outcome.needs_redraw) dirty = true;
            if (outcome.should_close) runtime.should_close = true;
        }
    }
}
