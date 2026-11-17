//! Text input example: a small form built from `TextField`s and a `Button`.
//!
//! Demonstrates the input pipeline end to end: click a field to focus it and
//! put the cursor there, type to edit it, Tab to move between fields, and the
//! button to clear both. The status line mirrors the field contents every
//! frame, which also shows that input state survives ordinary redraws.
//!
//! Requires a graphical session (DISPLAY).
//! Run: zig build run-textfield

const std = @import("std");
const zui = @import("zui");
const platform = @import("platform");

const Node = zui.Node;
const Modifier = zui.Modifier;
const Color = zui.Color;
const EdgeInsets = zui.EdgeInsets;
const Size = zui.Size;

const window_width: u16 = 640;
const window_height: u16 = 420;

/// Everything the application owns: the edit buffers, the field state built
/// over them, and the dispatch state. It lives in `main` so the tree can borrow
/// it for as long as the app runs.
const State = struct {
    buffer_name: [64]u8 = undefined,
    buffer_email: [64]u8 = undefined,
    field_name: zui.TextFieldState = undefined,
    field_email: zui.TextFieldState = undefined,
    dispatch_state: zui.DispatchState = .empty,

    /// Binds the field state to the buffers in place; `TextFieldState` borrows
    /// the buffer, so this must happen where the state lives.
    fn init(state: *State) void {
        state.field_name = zui.TextFieldState.init(&state.buffer_name);
        state.field_email = zui.TextFieldState.init(&state.buffer_email);
    }
};

/// Every node the tree points at, plus the buffer for the status line.
const Interface = struct {
    root: Node = undefined,
    column: Node = undefined,
    title: Node = undefined,
    hint: Node = undefined,
    name_label: Node = undefined,
    name_field: Node = undefined,
    name_row: Node = undefined,
    email_label: Node = undefined,
    email_field: Node = undefined,
    email_row: Node = undefined,
    clear_btn: Node = undefined,
    status: Node = undefined,

    name_children: [2]*const Node = undefined,
    email_children: [2]*const Node = undefined,
    body: [6]*const Node = undefined,

    status_buffer: [128]u8 = undefined,

    fn build(ui: *Interface, state: *State, size_value: Size) *const Node {
        const status_text = std.fmt.bufPrint(
            &ui.status_buffer,
            "NAME: {s}    EMAIL: {s}",
            .{ state.field_name.text(), state.field_email.text() },
        ) catch &.{};

        ui.title = zui.Text.node(
            &ui.title,
            zui.Key.init(1),
            .{},
            .{ .text = "TEXT INPUT", .style = .{ .size = 28, .color = Color.fromRgb(0x1A1A1A) } },
        ).*;

        ui.hint = zui.Text.node(
            &ui.hint,
            zui.Key.init(2),
            .{},
            .{
                .text = "Click a field to focus it, type to edit, Tab to switch fields.",
                .style = .{ .size = 12, .color = Color.fromRgb(0x666666) },
            },
        ).*;

        ui.name_label = zui.Text.node(
            &ui.name_label,
            zui.Key.init(3),
            Modifier.none.withSize(80, 20),
            .{ .text = "Name", .style = .{ .size = 14, .color = Color.fromRgb(0x333333) } },
        ).*;

        ui.name_field = zui.TextField.node(
            &ui.name_field,
            zui.Key.init(4),
            Modifier.none
                .withSize(320, 28)
                .withPadding(EdgeInsets.all(6))
                .withBackground(Color.fromRgb(0xFFFFFF)),
            &state.field_name,
            .{ .size = 14 },
        ).*;

        ui.name_children = .{ &ui.name_label, &ui.name_field };
        ui.name_row = zui.Row.node(&ui.name_row, zui.Key.init(5), .{}, &ui.name_children, 12, .start, .center).*;

        ui.email_label = zui.Text.node(
            &ui.email_label,
            zui.Key.init(6),
            Modifier.none.withSize(80, 20),
            .{ .text = "Email", .style = .{ .size = 14, .color = Color.fromRgb(0x333333) } },
        ).*;

        ui.email_field = zui.TextField.node(
            &ui.email_field,
            zui.Key.init(7),
            Modifier.none
                .withSize(320, 28)
                .withPadding(EdgeInsets.all(6))
                .withBackground(Color.fromRgb(0xFFFFFF)),
            &state.field_email,
            .{ .size = 14 },
        ).*;

        ui.email_children = .{ &ui.email_label, &ui.email_field };
        ui.email_row = zui.Row.node(&ui.email_row, zui.Key.init(8), .{}, &ui.email_children, 12, .start, .center).*;

        ui.clear_btn = zui.Button.node(
            &ui.clear_btn,
            zui.Key.init(9),
            Modifier.none.withSize(120, 32),
            "Clear",
            onClear,
            state,
        ).*;

        ui.status = zui.Text.node(
            &ui.status,
            zui.Key.init(10),
            .{},
            .{ .text = status_text, .style = .{ .size = 14, .color = Color.fromRgb(0x2962FF) } },
        ).*;

        ui.body = .{ &ui.title, &ui.hint, &ui.name_row, &ui.email_row, &ui.clear_btn, &ui.status };
        ui.column = zui.Column.node(&ui.column, zui.Key.init(11), .{}, &ui.body, 16, .start, .start).*;

        ui.root = zui.Box.node(
            &ui.root,
            zui.Key.init(12),
            Modifier.none
                .withSize(size_value.width, size_value.height)
                .withPadding(EdgeInsets.all(48))
                .withBackground(Color.fromRgb(0xFAFAFA)),
            &ui.column,
            .start,
            .start,
        ).*;

        return &ui.root;
    }
};

/// Clears both fields. The application owns the field state, so a button
/// handler simply edits it; the click marks the frame dirty and the next
/// redraw picks the new contents up.
fn onClear(context: ?*anyopaque) void {
    const state: *State = @ptrCast(@alignCast(context.?));
    state.field_name.len = 0;
    state.field_name.cursor = 0;
    state.field_email.len = 0;
    state.field_email.cursor = 0;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var runtime = platform.x11.Runtime.init("ZUI Text Input", window_width, window_height) catch |err| {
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
    state.init();

    var ui: Interface = .{};

    // First frame up front: event dispatch needs a laid-out model.
    var model = try frame(&app, &ui, &state, runtime.size());

    var dirty = false;
    while (runtime.running()) {
        while (runtime.pollEvent()) |event| {
            const outcome = zui.events.dispatch(&state.dispatch_state, model, event);
            if (outcome.needs_redraw) dirty = true;
            if (outcome.should_close) runtime.should_close = true;
        }

        if (dirty) {
            dirty = false;
            model = try frame(&app, &ui, &state, runtime.size());
        }

        // Wait for the next event instead of spinning; idle CPU stays at zero.
        if (runtime.running() and !dirty) {
            if (runtime.waitEvent()) |event| {
                const outcome = zui.events.dispatch(&state.dispatch_state, model, event);
                if (outcome.needs_redraw) dirty = true;
                if (outcome.should_close) runtime.should_close = true;
            }
        }
    }
}

/// Lays out, paints and presents one frame, returning the model for dispatch.
fn frame(app: *zui.App, ui: *Interface, state: *State, size_value: Size) !zui.LayoutModel {
    const root = ui.build(state, size_value);
    app.interaction = state.dispatch_state.interaction();
    const model = try app.renderFrame(root);
    try app.present();
    return model;
}
