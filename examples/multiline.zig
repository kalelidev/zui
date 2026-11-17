//! Multi-line text example: hard line breaks, style line heights and elision.
//!
//! Shows what `Text` does with `\n`, how `TextStyle.line_height` spaces the
//! lines, and what happens to a line that does not fit its box.
//!
//! Requires a graphical session (DISPLAY).
//! Run: zig build run-multiline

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

/// Every node the tree points at. Declared here so the pointers stay valid for
/// the whole frame; building the tree in a helper that returns by value would
/// leave every child pointer dangling.
const Interface = struct {
    root: Node = undefined,
    column: Node = undefined,
    title: Node = undefined,
    para: Node = undefined,
    loose: Node = undefined,
    narrow_box: Node = undefined,
    long_line: Node = undefined,
    hint: Node = undefined,

    body: [5]*const Node = undefined,

    fn build(ui: *Interface, size_value: Size) *const Node {
        ui.title = zui.Text.node(
            &ui.title,
            zui.Key.init(1),
            .{},
            .{ .text = "MULTI-LINE TEXT", .style = .{ .size = 28, .color = Color.fromRgb(0x1A1A1A) } },
        ).*;

        // Hard breaks: every \n starts a new line. The width comes from the
        // widest line and the height covers all of them.
        ui.para = zui.Text.node(
            &ui.para,
            zui.Key.init(2),
            .{},
            .{
                .text = "Hard breaks: every newline starts a new line.\nWidth comes from the widest line;\nheight covers them all.",
                .style = .{ .size = 14, .color = Color.fromRgb(0x333333) },
            },
        ).*;

        // The same kind of text with a custom line advance.
        ui.loose = zui.Text.node(
            &ui.loose,
            zui.Key.init(3),
            .{},
            .{
                .text = "The same three lines with\nline_height = 28\nstyled spacing.",
                .style = .{ .size = 14, .line_height = 28, .color = Color.fromRgb(0x2962FF) },
            },
        ).*;

        // A line that cannot fit its 300 px box is elided with an ellipsis.
        ui.long_line = zui.Text.node(
            &ui.long_line,
            zui.Key.init(4),
            .{},
            .{
                .text = "This line is far too long for the 300 px box around it and is elided.",
                .style = .{ .size = 14, .color = Color.fromRgb(0x333333) },
            },
        ).*;

        ui.narrow_box = zui.Box.node(
            &ui.narrow_box,
            zui.Key.init(5),
            Modifier.none
                .withSize(300, 24)
                .withBackground(Color.fromRgb(0xEEEEEE)),
            &ui.long_line,
            .start,
            .center,
        ).*;

        ui.hint = zui.Text.node(
            &ui.hint,
            zui.Key.init(6),
            .{},
            .{ .text = "Close the window to exit.", .style = .{ .size = 12, .color = Color.fromRgb(0x888888) } },
        ).*;

        ui.body = .{ &ui.title, &ui.para, &ui.loose, &ui.narrow_box, &ui.hint };
        ui.column = zui.Column.node(&ui.column, zui.Key.init(7), .{}, &ui.body, 20, .start, .start).*;

        ui.root = zui.Box.node(
            &ui.root,
            zui.Key.init(8),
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

    var runtime = platform.x11.Runtime.init("ZUI Multi-line Text", window_width, window_height) catch |err| {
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

    var ui: Interface = .{};
    var dispatch_state: zui.DispatchState = .empty;

    // First frame up front: event dispatch needs a laid-out model.
    var model = try frame(&app, &ui, runtime.size());

    var dirty = false;
    while (runtime.running()) {
        while (runtime.pollEvent()) |event| {
            const outcome = zui.events.dispatch(&dispatch_state, model, event);
            if (outcome.needs_redraw) dirty = true;
            if (outcome.should_close) runtime.should_close = true;
        }

        if (dirty) {
            dirty = false;
            model = try frame(&app, &ui, runtime.size());
        }

        // Wait for the next event instead of spinning; idle CPU stays at zero.
        if (runtime.running() and !dirty) {
            if (runtime.waitEvent()) |event| {
                const outcome = zui.events.dispatch(&dispatch_state, model, event);
                if (outcome.needs_redraw) dirty = true;
                if (outcome.should_close) runtime.should_close = true;
            }
        }
    }
}

/// Lays out, paints and presents one frame, returning the model for dispatch.
fn frame(app: *zui.App, ui: *Interface, size_value: Size) !zui.LayoutModel {
    const root = ui.build(size_value);
    const model = try app.renderFrame(root);
    try app.present();
    return model;
}
