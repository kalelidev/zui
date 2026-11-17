//! Scroll example: a long list inside a `Scroll` viewport.
//!
//! Demonstrates vertical scrolling end to end: the wheel scrolls under the
//! pointer, dragging empty list space scrolls by hand, and the scroll position
//! is application state that survives every redraw (the tree rebuilds each
//! frame and nothing resets the offset).
//!
//! Requires a graphical session (DISPLAY).
//! Run: zig build run-scroll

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

const row_count: usize = 16;

/// Application-owned state: the scroll position and the dispatch state.
const State = struct {
    scroll_state: zui.ScrollState = .{},
    dispatch_state: zui.DispatchState = .empty,
};

/// Every node the tree points at, plus the buffers for the row labels.
const Interface = struct {
    root: Node = undefined,
    column: Node = undefined,
    title: Node = undefined,
    hint: Node = undefined,
    scroll: Node = undefined,
    list: Node = undefined,
    status: Node = undefined,

    rows: [row_count]Node = undefined,
    row_children: [row_count]*const Node = undefined,
    body: [4]*const Node = undefined,

    row_buffers: [row_count][48]u8 = undefined,
    status_buffer: [96]u8 = undefined,

    fn build(ui: *Interface, state: *State, size_value: Size) *const Node {
        const status_text = std.fmt.bufPrint(
            &ui.status_buffer,
            "OFFSET {d:.0} px",
            .{state.scroll_state.offset},
        ) catch &.{};

        ui.title = zui.Text.node(
            &ui.title,
            zui.Key.init(1),
            .{},
            .{ .text = "SCROLL", .style = .{ .size = 28, .color = Color.fromRgb(0x1A1A1A) } },
        ).*;

        ui.hint = zui.Text.node(
            &ui.hint,
            zui.Key.init(2),
            .{},
            .{
                .text = "Wheel scrolls under the pointer; drag the list to scroll by hand.",
                .style = .{ .size = 12, .color = Color.fromRgb(0x666666) },
            },
        ).*;

        // The rows are ordinary text nodes; the scroll viewport shows a few at
        // a time and clips the rest.
        for (&ui.rows, 0..) |*row, index| {
            const label = std.fmt.bufPrint(
                &ui.row_buffers[index],
                "Row {d} of {d}",
                .{ index + 1, row_count },
            ) catch &.{};
            const background = if (index % 2 == 0) Color.fromRgb(0xFFFFFF) else Color.fromRgb(0xEFEFEF);
            row.* = zui.Text.node(
                row,
                zui.Key.init(100 + index),
                Modifier.none
                    .withSize(520, 36)
                    .withPadding(EdgeInsets.all(10))
                    .withBackground(background),
                .{ .text = label, .style = .{ .size = 14, .color = Color.fromRgb(0x333333) } },
            ).*;
            ui.row_children[index] = row;
        }

        ui.list = zui.Column.node(&ui.list, zui.Key.init(3), .{}, &ui.row_children, 8, .start, .start).*;

        ui.scroll = zui.Scroll.node(
            &ui.scroll,
            zui.Key.init(4),
            Modifier.none
                .withSize(544, 260)
                .withBackground(Color.fromRgb(0xF5F5F5)),
            &state.scroll_state,
            &ui.list,
        ).*;

        ui.status = zui.Text.node(
            &ui.status,
            zui.Key.init(5),
            .{},
            .{ .text = status_text, .style = .{ .size = 14, .color = Color.fromRgb(0x2962FF) } },
        ).*;

        ui.body = .{ &ui.title, &ui.hint, &ui.scroll, &ui.status };
        ui.column = zui.Column.node(&ui.column, zui.Key.init(6), .{}, &ui.body, 16, .start, .start).*;

        ui.root = zui.Box.node(
            &ui.root,
            zui.Key.init(7),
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

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var runtime = platform.x11.Runtime.init("ZUI Scroll", window_width, window_height) catch |err| {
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
    const model = try app.renderFrame(root);
    try app.present();
    return model;
}
