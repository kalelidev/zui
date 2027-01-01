//! Scrollable list example: 40 selectable rows inside a `Scroll` viewport.
//!
//! Demonstrates scrolling with the wheel or by dragging empty space, click
//! selection with immediate visual feedback, and how the scroll position and
//! the selection survive ordinary redraws because both live in the application
//! state.
//!
//! The rows use an explicit `modifier.background`, which (by design) overrides
//! the automatic button surface: that is how a list paints row colours instead
//! of primary-coloured buttons.
//!
//! Requires a graphical session (DISPLAY).
//! Run: zig build run-list

const std = @import("std");
const zui = @import("zui");
const platform = @import("platform");

const Node = zui.Node;
const Modifier = zui.Modifier;
const Color = zui.Color;
const EdgeInsets = zui.EdgeInsets;
const Size = zui.Size;

const window_width: u16 = 640;
const window_height: u16 = 480;

const item_count = 40;

/// Per-row click context: which item the button selects.
const SelectCtx = struct {
    state: *State,
    index: usize,
};

/// Everything the application owns. Lives in `main` so the tree can borrow it.
const State = struct {
    /// Item labels, filled once at startup. Buttons borrow the slices.
    labels: [item_count][12]u8 = undefined,
    label_lens: [item_count]usize = undefined,
    selected: usize = 0,
    scroll_state: zui.ScrollState = .{},
    dispatch_state: zui.DispatchState = .empty,
    select_ctx: [item_count]SelectCtx = undefined,

    fn init(state: *State) void {
        var index: usize = 0;
        while (index < item_count) : (index += 1) {
            const text = std.fmt.bufPrint(&state.labels[index], "Item {d}", .{index + 1}) catch "";
            state.label_lens[index] = text.len;
            state.select_ctx[index] = .{ .state = state, .index = index };
        }
    }

    fn label(state: *State, index: usize) []const u8 {
        return state.labels[index][0..state.label_lens[index]];
    }
};

/// Every node the tree points at, plus the buffer for the status line.
const Interface = struct {
    root: Node = undefined,
    column: Node = undefined,
    title: Node = undefined,
    hint: Node = undefined,
    list_box: Node = undefined,
    list_scroll: Node = undefined,
    list_column: Node = undefined,
    status: Node = undefined,

    row_btns: [item_count]Node = undefined,
    row_children: [item_count]*const Node = undefined,
    body: [4]*const Node = undefined,

    status_buffer: [64]u8 = undefined,

    fn build(ui: *Interface, state: *State, size_value: Size) *const Node {
        ui.title = zui.Text.node(
            &ui.title,
            zui.Key.init(1),
            .{},
            .{ .text = "SCROLLABLE LIST", .style = .{ .size = 28, .color = Color.fromRgb(0x1A1A1A) } },
        ).*;

        ui.hint = zui.Text.node(
            &ui.hint,
            zui.Key.init(2),
            .{},
            .{
                .text = "Wheel to scroll (or drag empty space), click a row to select it.",
                .style = .{ .size = 12, .color = Color.fromRgb(0x666666) },
            },
        ).*;

        // One button per row. An explicit background paints the row colours;
        // the selected row is highlighted.
        var index: usize = 0;
        while (index < item_count) : (index += 1) {
            const background = if (index == state.selected)
                Color.fromRgb(0xBBDEFB)
            else
                Color.fromRgb(0xFFFFFF);
            ui.row_btns[index] = zui.Button.node(
                &ui.row_btns[index],
                zui.Key.init(100 + index),
                Modifier.none
                    .withSize(520, 32)
                    .withPadding(EdgeInsets.symmetric(6, 12))
                    .withBackground(background),
                state.label(index),
                onSelect,
                &state.select_ctx[index],
            ).*;
            ui.row_children[index] = &ui.row_btns[index];
        }

        ui.list_column = zui.Column.node(
            &ui.list_column,
            zui.Key.init(3),
            .{},
            &ui.row_children,
            2,
            .start,
            .start,
        ).*;

        ui.list_scroll = zui.Scroll.node(
            &ui.list_scroll,
            zui.Key.init(4),
            Modifier.none.withSize(536, 264),
            &state.scroll_state,
            &ui.list_column,
        ).*;

        ui.list_box = zui.Box.node(
            &ui.list_box,
            zui.Key.init(5),
            Modifier.none
                .withSize(552, 280)
                .withPadding(EdgeInsets.all(8))
                .withBackground(Color.fromRgb(0xEEEEEE)),
            &ui.list_scroll,
            .start,
            .start,
        ).*;

        const status_text = std.fmt.bufPrint(
            &ui.status_buffer,
            "Selected: {s}    (scroll offset {d:.0} px)",
            .{ state.label(state.selected), state.scroll_state.offset },
        ) catch "";

        ui.status = zui.Text.node(
            &ui.status,
            zui.Key.init(6),
            .{},
            .{ .text = status_text, .style = .{ .size = 14, .color = Color.fromRgb(0x2962FF) } },
        ).*;

        ui.body = .{ &ui.title, &ui.hint, &ui.list_box, &ui.status };
        ui.column = zui.Column.node(&ui.column, zui.Key.init(7), .{}, &ui.body, 16, .start, .start).*;

        ui.root = zui.Box.node(
            &ui.root,
            zui.Key.init(8),
            Modifier.none
                .withSize(size_value.width, size_value.height)
                .withPadding(EdgeInsets.all(24))
                .withBackground(Color.fromRgb(0xFAFAFA)),
            &ui.column,
            .start,
            .start,
        ).*;

        return &ui.root;
    }
};

fn onSelect(context: ?*anyopaque) void {
    const ctx: *SelectCtx = @ptrCast(@alignCast(context.?));
    ctx.state.selected = ctx.index;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var runtime = platform.x11.Runtime.init("ZUI List", window_width, window_height) catch |err| {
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
