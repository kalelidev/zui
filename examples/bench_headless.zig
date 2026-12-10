//! Headless benchmark: measures frame cost without a display server.
//!
//! No window is opened and no surface is attached: the frame runs only through
//! layout + clear + paint into the software framebuffer. That isolates the
//! framework's own cost from the platform's frame upload, which is what the
//! `PROJECT.md` budget refers to.
//!
//! Usage:
//!   zig build run-bench-headless
//!   zig build run-bench-headless -Doptimize=ReleaseFast
//!
const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");

const Node = zui.Node;
const Modifier = zui.Modifier;
const Color = zui.Color;
const EdgeInsets = zui.EdgeInsets;
const Size = zui.Size;

const WIDTH: f32 = 640;
const HEIGHT: f32 = 420;
const ITERATIONS: u32 = 100;
const WARMUP: u32 = 5;
/// Frame budget from `docs/PROJECT.md`: 4 ms of layout + paint.
const BUDGET_NS: u64 = 4_000_000;
/// Row height of one text line in the list workloads.
const ROW_HEIGHT: f32 = 18;
const ROW_TEXT_LEN = 12;

const LONG_TEXT =
    "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor " ++
    "incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis " ++
    "nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat.";

/// A workload owns every node and string it points at. Nodes are rebuilt in
/// place on each iteration so the tree's identity churns like a real frame,
/// but nothing is allocated inside the measured region.
const Workload = struct {
    label: []const u8,
    description: []const u8,
    text_color: Color,
    translucent: bool = false,
    /// Kinds of tree this workload builds.
    shape: Shape = .rows,
    /// One text node per row; empty for the single-text workloads.
    rows: []Node = &.{},
    row_children: []*const Node = &.{},
    /// `form`: one borrowed `TextFieldState` per field, each owning a
    /// `row_text` slice. Lives here so the nodes only borrow it.
    field_states: []zui.TextFieldState = &.{},
    /// `scroll`: scroll position of the viewport, borrowed by the scroll node.
    scroll_state: zui.ScrollState = .{},
    /// `scroll`: the viewport node wrapping the rows column.
    scroll_node: Node = undefined,
    /// `nested`: the chain of nested padded boxes.
    nested_nodes: []Node = &.{},
    /// Child list of the reference column. Owned here rather than a temporary:
    /// the layout engine dereferences it on every later frame.
    ref_children: [1]*const Node = undefined,
    row_text: []u8 = &.{},
    row_count: usize = 0,
    column: Node = undefined,
    box: Node = undefined,
    root: Node = undefined,

    const Shape = enum {
        /// `Column` of fixed-size text rows (100 / 1000).
        rows,
        /// One long text node.
        text,
        /// The exact tree `examples/benchmark.zig` measures: Box > Column > Button.
        reference,
        /// A column of single-line text fields (input components).
        form,
        /// A scroll viewport over the rows column.
        scroll,
        /// A deep chain of nested padded boxes around one text node.
        nested,
    };

    fn deinit(workload: *Workload, gpa: std.mem.Allocator) void {
        if (workload.rows.len > 0) gpa.free(workload.rows);
        if (workload.row_children.len > 0) gpa.free(workload.row_children);
        if (workload.row_text.len > 0) gpa.free(workload.row_text);
        if (workload.field_states.len > 0) gpa.free(workload.field_states);
        if (workload.nested_nodes.len > 0) gpa.free(workload.nested_nodes);
        workload.* = .{
            .label = workload.label,
            .description = workload.description,
            .text_color = workload.text_color,
        };
    }

    /// `rows` text nodes stacked in a column, or one text node when `rows == 0`.
    fn initRows(gpa: std.mem.Allocator, label: []const u8, description: []const u8, rows: usize) !Workload {
        var workload = Workload{
            .label = label,
            .description = description,
            .text_color = Color.fromRgb(0x212121),
            .row_count = rows,
        };
        errdefer workload.deinit(gpa);

        if (rows > 0) {
            workload.rows = try gpa.alloc(Node, rows);
            workload.row_children = try gpa.alloc(*const Node, rows);
            workload.row_text = try gpa.alloc(u8, rows * ROW_TEXT_LEN);
        } else {
            workload.shape = .text;
        }
        return workload;
    }

    /// The reference tree from `examples/benchmark.zig`: a 200x60 button with
    /// 16 px padding, centred inside a padded box. Kept identical so its numbers
    /// can be compared directly with the windowed harness.
    fn initReference(gpa: std.mem.Allocator) !Workload {
        _ = gpa;
        return .{
            .label = "reference",
            .description = "Box > Column > Button (benchmark.zig tree)",
            .text_color = Color.fromRgb(0x212121),
            .shape = .reference,
        };
    }

    /// A column of `count` single-line text fields, each pre-filled with row
    /// text and holding its own `TextFieldState` for the whole run.
    fn initForm(gpa: std.mem.Allocator, label: []const u8, description: []const u8, count: usize) !Workload {
        var workload = try initRows(gpa, label, description, count);
        errdefer workload.deinit(gpa);
        workload.shape = .form;
        workload.field_states = try gpa.alloc(zui.TextFieldState, count);
        for (workload.field_states, 0..) |*state, index| {
            state.* = zui.TextFieldState.init(workload.row_text[index * ROW_TEXT_LEN ..][0..ROW_TEXT_LEN]);
        }
        return workload;
    }

    /// A scroll viewport over `rows` text rows, starting mid-content so each
    /// frame pays for partially visible rows and clipping.
    fn initScroll(gpa: std.mem.Allocator, label: []const u8, description: []const u8, rows: usize) !Workload {
        var workload = try initRows(gpa, label, description, rows);
        workload.shape = .scroll;
        workload.scroll_state = .{ .offset = 200 };
        return workload;
    }

    /// `depth` nested padded boxes around one text node.
    fn initNested(gpa: std.mem.Allocator, label: []const u8, description: []const u8, depth: usize) !Workload {
        var workload = Workload{
            .label = label,
            .description = description,
            .text_color = Color.fromRgb(0x212121),
            .shape = .nested,
        };
        errdefer workload.deinit(gpa);
        workload.nested_nodes = try gpa.alloc(Node, depth);
        return workload;
    }

    fn layoutRoot(workload: *Workload) *const Node {
        const palette = zui.Theme.light.palette;

        if (workload.shape == .reference) {
            // Deliberately a byte-for-byte copy of `benchmark.zig`'s tree: same
            // modifier, same keys, same padding and alignment. Changing it would
            // break comparability with the windowed harness.
            const button_mod = Modifier.none
                .withSize(200, 60)
                .withBackground(Color.fromRgb(0x2962FF))
                .withPadding(EdgeInsets.all(16));

            workload.column = zui.Button.node(
                &workload.column,
                zui.Key.init(1),
                button_mod,
                "Increment",
                null,
                null,
            ).*;

            workload.ref_children = .{&workload.column};

            workload.box = zui.Column.node(
                &workload.box,
                zui.Key.init(2),
                .{},
                &workload.ref_children,
                24,
                .center,
                .center,
            ).*;

            workload.root = zui.Box.node(
                &workload.root,
                zui.Key.init(0),
                Modifier.none
                    .withSize(WIDTH, HEIGHT)
                    .withPadding(EdgeInsets.all(48))
                    .withBackground(palette.background),
                &workload.box,
                .start,
                .start,
            ).*;

            return &workload.root;
        }

        var content: *const Node = undefined;
        if (workload.shape == .nested) {
            // A chain of nested padded boxes, rebuilt in place on each frame.
            // The innermost node is a text row.
            var nested_index: usize = workload.nested_nodes.len;
            var next: ?*const Node = null;
            while (nested_index > 0) {
                nested_index -= 1;
                if (next == null) {
                    workload.nested_nodes[nested_index] = zui.Text.node(
                        &workload.nested_nodes[nested_index],
                        zui.Key.init(nested_index + 1),
                        Modifier.none.withSize(100, ROW_HEIGHT),
                        .{ .text = "Row 0", .style = .{ .size = 14, .color = workload.text_color } },
                    ).*;
                } else {
                    const side: f32 = WIDTH - 2 * 24 - @as(f32, @floatFromInt(nested_index * 2));
                    workload.nested_nodes[nested_index] = zui.Box.node(
                        &workload.nested_nodes[nested_index],
                        zui.Key.init(nested_index + 1),
                        Modifier.none.withSize(side, side).withPadding(EdgeInsets.all(1)),
                        next,
                        .center,
                        .center,
                    ).*;
                }
                next = &workload.nested_nodes[nested_index];
            }
            content = next.?;
        } else if (workload.row_count > 0) {
            var index: usize = 0;
            while (index < workload.row_count) : (index += 1) {
                const text = writeRowText(workload.row_text[index * ROW_TEXT_LEN ..][0..ROW_TEXT_LEN], index);
                if (workload.shape == .form) {
                    const field_state = &workload.field_states[index];
                    // The rows are rewritten every frame; the states keep their
                    // contents, they only refresh the pre-filled row text.
                    field_state.len = text.len;
                    field_state.cursor = text.len;
                    workload.rows[index] = zui.TextField.node(
                        &workload.rows[index],
                        zui.Key.init(index + 1),
                        Modifier.none.withSize(WIDTH - 2 * 24, ROW_HEIGHT),
                        field_state,
                        .{ .size = 14, .color = workload.text_color },
                    ).*;
                } else {
                    workload.rows[index] = zui.Text.node(
                        &workload.rows[index],
                        zui.Key.init(index + 1),
                        Modifier.none.withSize(WIDTH - 2 * 24, ROW_HEIGHT),
                        .{ .text = text, .style = .{ .size = 14, .color = workload.text_color } },
                    ).*;
                }
                workload.row_children[index] = &workload.rows[index];
            }

            workload.column = zui.Column.node(
                &workload.column,
                zui.Key.init(1),
                Modifier.none,
                workload.row_children,
                4,
                .start,
                .start,
            ).*;
            if (workload.shape == .scroll) {
                workload.scroll_node = zui.Scroll.node(
                    &workload.scroll_node,
                    zui.Key.init(2),
                    Modifier.none.withSize(WIDTH - 2 * 24, HEIGHT - 2 * 24),
                    &workload.scroll_state,
                    &workload.column,
                ).*;
                content = &workload.scroll_node;
            } else {
                content = &workload.column;
            }
        } else {
            workload.column = zui.Text.node(
                &workload.column,
                zui.Key.init(1),
                Modifier.none.withSize(WIDTH - 2 * 24, HEIGHT - 2 * 24),
                .{ .text = LONG_TEXT, .style = .{ .size = 14, .color = workload.text_color } },
            ).*;
            content = &workload.column;
        }

        const root_modifier = Modifier.none
            .withSize(WIDTH, HEIGHT)
            .withPadding(EdgeInsets.all(24))
            .withBackground(if (workload.translucent)
            Color.fromRgb(0x2196F3).withAlpha(128)
        else
            palette.background);

        workload.root = zui.Box.node(
            &workload.root,
            zui.Key.init(0),
            root_modifier,
            content,
            .start,
            .start,
        ).*;
        return &workload.root;
    }
};

/// Writes `Row NNNN` (padded to `ROW_TEXT_LEN`) and returns the used slice.
fn writeRowText(buffer: []u8, index: usize) []const u8 {
    return std.fmt.bufPrint(buffer, "Row {d}", .{index}) catch buffer[0..0];
}

const Result = struct {
    label: []const u8,
    description: []const u8,
    iterations: u32,
    mean_ns: u64,
    p50_ns: u64,
    p95_ns: u64,
    min_ns: u64,
    max_ns: u64,

    fn passed(result: Result) bool {
        return result.p50_ns < BUDGET_NS;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var app = try zui.App.init(gpa, .{
        .surface_size = Size.init(WIDTH, HEIGHT),
        .theme = zui.Theme.light,
    });
    defer app.deinit();

    // No surface is attached on purpose: `renderFrame` falls back to the
    // renderer size, and `present` is never called.
    std.debug.assert(app.surface == null);

    printHeader();

    var results: [8]Result = undefined;
    var count: usize = 0;

    // First: the same tree the windowed harness measures, so the two numbers are
    // directly comparable. Same tree, no window: the delta is present cost.
    var reference = try Workload.initReference(gpa);
    defer reference.deinit(gpa);
    results[count] = try measure(io, &app, &reference, ITERATIONS, WARMUP);
    count += 1;

    var rows_100 = try Workload.initRows(gpa, "100 rows", "Column of 100 text rows", 100);
    defer rows_100.deinit(gpa);
    results[count] = try measure(io, &app, &rows_100, ITERATIONS, WARMUP);
    count += 1;

    var rows_1000 = try Workload.initRows(gpa, "1000 rows", "Column of 1000 text rows", 1000);
    defer rows_1000.deinit(gpa);
    results[count] = try measure(io, &app, &rows_1000, ITERATIONS, WARMUP);
    count += 1;

    var long_text = try Workload.initRows(gpa, "long text", "One text node, ~230 characters", 0);
    defer long_text.deinit(gpa);
    results[count] = try measure(io, &app, &long_text, ITERATIONS, WARMUP);
    count += 1;

    var translucent = try Workload.initRows(gpa, "translucent", "Translucent box over the framebuffer", 0);
    defer translucent.deinit(gpa);
    translucent.translucent = true;
    translucent.text_color = Color.fromRgb(0x2196F3).withAlpha(128);
    results[count] = try measure(io, &app, &translucent, ITERATIONS, WARMUP);
    count += 1;

    // The components Phase 2 added: input, scrolling and deep nesting.
    var form = try Workload.initForm(gpa, "form", "Column of 8 text fields", 8);
    defer form.deinit(gpa);
    results[count] = try measure(io, &app, &form, ITERATIONS, WARMUP);
    count += 1;

    var scroll = try Workload.initScroll(gpa, "scroll", "Scroll viewport over 100 rows", 100);
    defer scroll.deinit(gpa);
    results[count] = try measure(io, &app, &scroll, ITERATIONS, WARMUP);
    count += 1;

    var nested = try Workload.initNested(gpa, "nested", "40 nested boxes around text", 40);
    defer nested.deinit(gpa);
    results[count] = try measure(io, &app, &nested, ITERATIONS, WARMUP);
    count += 1;

    printResults(results[0..count]);
}

fn printHeader() void {
    std.debug.print("=== Headless benchmark (no display) ===\n", .{});
    std.debug.print("Build mode: {s}", .{@tagName(builtin.mode)});
    if (builtin.mode == .debug) {
        std.debug.print("  <-- unoptimised: numbers are NOT representative", .{});
    }
    std.debug.print("\n", .{});
    std.debug.print("Zig: {s}\n", .{builtin.zig_version_string});
    std.debug.print("Target: {s}-{s}\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag) });
    std.debug.print("CPU: {s} ({d} threads)\n", .{ builtin.cpu.model.name, std.Thread.getCpuCount() catch 0 });
    std.debug.print("Framebuffer: {d}x{d} RGBA, {d} iterations after {d} warm-up frames\n\n", .{
        @as(u32, @intFromFloat(WIDTH)),
        @as(u32, @intFromFloat(HEIGHT)),
        ITERATIONS,
        WARMUP,
    });
}

fn measure(
    io: std.Io,
    app: *zui.App,
    workload: *Workload,
    iterations: u32,
    warmup: u32,
) !Result {
    var warm: u32 = 0;
    while (warm < warmup) : (warm += 1) {
        _ = try app.renderFrame(workload.layoutRoot());
    }

    var samples: [ITERATIONS]u64 = undefined;
    var measured: u32 = 0;
    var total_ns: u64 = 0;
    var min_ns: u64 = std.math.maxInt(u64);
    var max_ns: u64 = 0;

    var iter: u32 = 0;
    while (iter < iterations) : (iter += 1) {
        // Rebuilding the nodes is inside the measurement on purpose: a real
        // frame pays for recomposition too, not only for layout and paint.
        const root = workload.layoutRoot();

        const t0 = std.Io.Timestamp.now(io, .awake);
        _ = try app.renderFrame(root);
        const t1 = std.Io.Timestamp.now(io, .awake);

        const ns: u64 = @intCast(@as(i64, @truncate(t0.durationTo(t1).nanoseconds)));
        total_ns += ns;
        if (ns < min_ns) min_ns = ns;
        if (ns > max_ns) max_ns = ns;
        samples[measured] = ns;
        measured += 1;
    }

    if (measured == 0) return error.NoFramesMeasured;

    std.mem.sort(u64, samples[0..measured], {}, std.sort.asc(u64));

    return .{
        .label = workload.label,
        .description = workload.description,
        .iterations = measured,
        .mean_ns = total_ns / measured,
        // Percentiles use the shared index helper: `p95` with the raw
        // `measured * 95 / 100` index walked one past the end for 1 sample.
        .p50_ns = samples[percentileIndex(measured, 50)],
        .p95_ns = samples[percentileIndex(measured, 95)],
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn percentileIndex(measured: u32, percentile: u32) usize {
    if (measured == 0) return 0;
    const last = measured - 1;
    const raw = measured * percentile / 100;
    return @min(raw, last);
}

fn printResults(results: []const Result) void {
    std.debug.print("{s:<12} {s:<40} {s:>9} {s:>9} {s:>9}\n", .{
        "Workload", "Description", "p50 (ms)", "p95 (ms)", "mean (ms)",
    });
    std.debug.print("{s:-<85}\n", .{""});

    for (results) |result| {
        std.debug.print("{s:<12} {s:<40} {d:>9.3} {d:>9.3} {d:>9.3}\n", .{
            result.label,
            result.description,
            nsToMs(result.p50_ns),
            nsToMs(result.p95_ns),
            nsToMs(result.mean_ns),
        });
    }

    std.debug.print("\nMin/max per workload:\n", .{});
    for (results) |result| {
        std.debug.print("  {s:<12} min {d:.3} ms  max {d:.3} ms\n", .{
            result.label,
            nsToMs(result.min_ns),
            nsToMs(result.max_ns),
        });
    }

    std.debug.print("\nBudget: layout + paint p50 < {d:.1} ms (60 FPS = 16.67 ms/frame)\n", .{
        nsToMs(BUDGET_NS),
    });

    var failed: usize = 0;
    for (results) |result| {
        if (!result.passed()) failed += 1;
    }

    if (failed == 0) {
        std.debug.print("Verdict (p50): PASS ({d}/{d} workloads inside budget)\n", .{ results.len, results.len });
    } else {
        std.debug.print("Verdict (p50): FAIL ({d}/{d} workloads over budget)\n", .{ failed, results.len });
    }

    if (builtin.mode == .debug) {
        std.debug.print("\nDebug builds are not performance-meaningful. Re-run with:\n", .{});
        std.debug.print("  zig build run-bench-headless -Doptimize=ReleaseFast\n", .{});
    }
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}
