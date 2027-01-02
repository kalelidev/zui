//! Form example: a small greeting form built from `TextField`s and `Button`s.
//!
//! Demonstrates a complete little application flow without reactive state:
//! read field state in a button handler, validate it, write a status message,
//! and let the next redraw pick the new state up. It also shows error feedback
//! (the status line turns red) and resetting a form.
//!
//! Requires a graphical session (DISPLAY).
//! Run: zig build run-form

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

/// Everything the application owns: edit buffers, field state built over them,
/// the status message and the dispatch state. Lives in `main` so the tree can
/// borrow it for as long as the app runs.
const State = struct {
    buffer_name: [64]u8 = undefined,
    buffer_mood: [64]u8 = undefined,
    field_name: zui.TextFieldState = undefined,
    field_mood: zui.TextFieldState = undefined,
    message_buffer: [128]u8 = undefined,
    message_len: usize = 0,
    message_is_error: bool = false,
    dispatch_state: zui.DispatchState = .empty,

    /// Binds the field states to the buffers in place; `TextFieldState` borrows
    /// the buffer, so this must happen where the state lives.
    fn init(state: *State) void {
        state.field_name = zui.TextFieldState.init(&state.buffer_name);
        state.field_mood = zui.TextFieldState.init(&state.buffer_mood);
    }

    fn message(state: *State) []const u8 {
        return state.message_buffer[0..state.message_len];
    }

    fn setMessage(state: *State, text: []const u8, is_error: bool) void {
        const written = std.fmt.bufPrint(&state.message_buffer, "{s}", .{text}) catch "";
        state.message_len = written.len;
        state.message_is_error = is_error;
    }
};

/// Room for one frame. Form texts are borrowed, so no formatting space is used.
const Storage = zui.Ui.Storage(16, 0);

fn view(ui: *zui.Ui, state: *State, size_value: Size) !*const Node {
    ui.begin();
    return ui.finish(ui.box(.{
        .modifier = Modifier.none
            .withSize(size_value.width, size_value.height)
            .withPadding(EdgeInsets.all(48))
            .withBackground(Color.fromRgb(0xFAFAFA)),
    }, ui.column(.{ .spacing = 16 }, .{
        ui.text("GREETING FORM", .{ .style = .{ .size = 28, .color = Color.fromRgb(0x1A1A1A) } }),
        ui.text("Fill the fields, then press Greet. Tab switches fields.", .{
            .style = .{ .size = 12, .color = Color.fromRgb(0x666666) },
        }),
        labeledField(ui, "Name", &state.field_name),
        labeledField(ui, "Mood", &state.field_mood),
        ui.row(.{ .spacing = 12 }, .{
            ui.button("Greet", onGreet, state, .{ .modifier = Modifier.none.withSize(120, 32) }),
            ui.button("Reset", onReset, state, .{ .modifier = Modifier.none.withSize(120, 32) }),
        }),
        // Blue for feedback, red for a validation error.
        ui.text(state.message(), .{ .style = .{
            .size = 14,
            .color = Color.fromRgb(if (state.message_is_error) 0xC62828 else 0x2962FF),
        } }),
    })));
}

/// A reusable component is just a function that returns a node.
fn labeledField(ui: *zui.Ui, label: []const u8, state: *zui.TextFieldState) *const Node {
    return ui.row(.{ .spacing = 12, .cross_alignment = .center }, .{
        ui.text(label, .{
            .modifier = Modifier.none.withSize(80, 20),
            .style = .{ .size = 14, .color = Color.fromRgb(0x333333) },
        }),
        ui.textField(state, .{
            .modifier = Modifier.none
                .withSize(320, 28)
                .withPadding(EdgeInsets.all(6))
                .withBackground(Color.fromRgb(0xFFFFFF)),
            .style = .{ .size = 14 },
        }),
    });
}

/// Validates the fields and writes the greeting. Handlers run synchronously
/// during event dispatch; the next frame renders whatever they left in the
/// state.
fn onGreet(context: ?*anyopaque) void {
    const state: *State = @ptrCast(@alignCast(context.?));
    const name = state.field_name.text();
    if (name.len == 0) {
        state.setMessage("Please enter your name first.", true);
        return;
    }

    const mood = state.field_mood.text();
    const written: []const u8 = if (mood.len == 0)
        std.fmt.bufPrint(&state.message_buffer, "Hello, {s}! A neutral day, then.", .{name}) catch ""
    else
        std.fmt.bufPrint(&state.message_buffer, "Hello, {s}! Feeling {s} today.", .{ name, mood }) catch "";
    if (written.len == 0) {
        state.setMessage("That greeting does not fit in the buffer.", true);
        return;
    }
    state.message_len = written.len;
    state.message_is_error = false;
}

fn onReset(context: ?*anyopaque) void {
    const state: *State = @ptrCast(@alignCast(context.?));
    state.field_name.len = 0;
    state.field_name.cursor = 0;
    state.field_mood.len = 0;
    state.field_mood.cursor = 0;
    state.setMessage("Form reset. Try again.", false);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var runtime = platform.x11.Runtime.init("ZUI Form", window_width, window_height) catch |err| {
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

    var storage: Storage = .{};
    var ui = zui.Ui.init(&storage);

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
fn frame(app: *zui.App, ui: *zui.Ui, state: *State, size_value: Size) !zui.LayoutModel {
    const root = try view(ui, state, size_value);
    app.interaction = state.dispatch_state.interaction();
    const model = try app.renderFrame(root);
    try app.present();
    return model;
}
