const std = @import("std");
const zui = @import("zui");

const Node = zui.Node;
const Modifier = zui.Modifier;
const Color = zui.Color;
const EdgeInsets = zui.EdgeInsets;
const Size = zui.Size;

const canvas_width: f32 = 480;
const canvas_height: f32 = 320;

const Frame = struct {
    root: Node = undefined,
    text_lower: Node = undefined,
    text_upper: Node = undefined,
    text_mixed: Node = undefined,
    text_empty: Node = undefined,
    column: Node = undefined,
    children: [4]*const Node = undefined,

    fn build(frame: *Frame) *const Node {
        const palette = zui.Theme.light.palette;

        frame.text_lower = zui.Text.node(
            &frame.text_lower,
            zui.Key.init(1),
            .{},
            .{ .text = "abcdefghijklmnopqrstuvwxyz", .style = .{ .size = 12, .color = Color.fromRgb(0x333333) } },
        ).*;

        frame.text_upper = zui.Text.node(
            &frame.text_upper,
            zui.Key.init(2),
            .{},
            .{ .text = "ABCDEFGHIJKLMNOPQRSTUVWXYZ", .style = .{ .size = 12, .color = Color.fromRgb(0x333333) } },
        ).*;

        frame.text_mixed = zui.Text.node(
            &frame.text_mixed,
            zui.Key.init(3),
            .{},
            .{ .text = "Hello World 12345", .style = .{ .size = 14, .color = Color.fromRgb(0x1A1A1A) } },
        ).*;

        frame.text_empty = zui.Text.node(
            &frame.text_empty,
            zui.Key.init(4),
            .{},
            .{ .text = "", .style = .{ .size = 12, .color = Color.fromRgb(0x333333) } },
        ).*;

        frame.children = .{ &frame.text_lower, &frame.text_upper, &frame.text_mixed, &frame.text_empty };

        frame.column = zui.Column.node(
            &frame.column,
            zui.Key.init(3),
            .{},
            &frame.children,
            16,
            .start,
            .start,
        ).*;

        frame.root = zui.Box.node(
            &frame.root,
            zui.Key.init(4),
            Modifier.none
                .withSize(canvas_width, canvas_height)
                .withPadding(EdgeInsets.all(24))
                .withBackground(palette.background),
            &frame.column,
            .start,
            .start,
        ).*;

        return &frame.root;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const path = if (args.len > 1) args[1] else "zui-measure.ppm";

    var app = try zui.App.init(init.gpa, .{
        .surface_size = Size.init(canvas_width, canvas_height),
        .theme = zui.Theme.light,
    });
    defer app.deinit();

    var frame: Frame = .{};
    const root = frame.build();

    const model = try app.renderFrame(root);

    const io = init.io;
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try writePpm(&writer.interface, app.renderer);
    try writer.interface.flush();

    std.debug.print("wrote {s} ({d}x{d}), root {d}x{d}\n", .{
        path,
        app.renderer.width,
        app.renderer.height,
        @as(u32, @intFromFloat(model.size.width)),
        @as(u32, @intFromFloat(model.size.height)),
    });
}

fn writePpm(writer: *std.Io.Writer, renderer: zui.Renderer) !void {
    try writer.print("P6\n{d} {d}\n255\n", .{ renderer.width, renderer.height });
    const pixel_count = @as(usize, renderer.width) * renderer.height;
    var index: usize = 0;
    while (index < pixel_count) : (index += 1) {
        const base = index * 4;
        try writer.writeAll(&[3]u8{
            renderer.pixels[base],
            renderer.pixels[base + 1],
            renderer.pixels[base + 2],
        });
    }
}
