//! Notes example: a list with a small editor, without reactive state.
//!
//! Demonstrates the shape of a real little application: a fixed pool of notes,
//! a scrollable list of buttons to select one, a `TextField` editor bound to
//! the selected note, and New/Delete actions. The editor state belongs to each
//! note, so text survives switching selection, scrolling and ordinary redraws.
//!
//! Requires a graphical session (DISPLAY).
//! Run: zig build run-notes

const std = @import("std");
const zui = @import("zui");
const platform = @import("platform");

const Node = zui.Node;
const Modifier = zui.Modifier;
const Color = zui.Color;
const EdgeInsets = zui.EdgeInsets;
const Size = zui.Size;

const window_width: u16 = 640;
const window_height: u16 = 520;

const max_notes = 6;

/// One note: a title buffer (the list button borrows it as its label) and an
/// edit buffer with its `TextFieldState`. The state borrows its own note's
/// buffer; notes are only copied inside `deleteSelected`, which re-points the
/// borrow afterwards.
const Note = struct {
    title: [24]u8 = undefined,
    title_len: usize = 0,
    body: [96]u8 = undefined,
    body_state: zui.TextFieldState = undefined,

    fn titleSlice(note: *const Note) []const u8 {
        return note.title[0..note.title_len];
    }
};

/// Per-button click context for the note list: which slot it selects.
const SelectCtx = struct {
    state: *State,
    index: usize,
};

/// Everything the application owns. Lives in `main` so the tree can borrow it.
const State = struct {
    notes: [max_notes]Note = undefined,
    count: usize = 0,
    selected: usize = 0,
    scroll_state: zui.ScrollState = .{},
    dispatch_state: zui.DispatchState = .empty,
    select_ctx: [max_notes]SelectCtx = undefined,

    fn init(state: *State) void {
        var index: usize = 0;
        while (index < max_notes) : (index += 1) {
            state.select_ctx[index] = .{ .state = state, .index = index };
        }
    }

    fn addNote(state: *State, title: []const u8, body: []const u8) void {
        if (state.count >= state.notes.len) return;
        const note = &state.notes[state.count];
        const written_title = std.fmt.bufPrint(&note.title, "{s}", .{title}) catch return;
        note.title_len = written_title.len;
        const written_body = std.fmt.bufPrint(&note.body, "{s}", .{body}) catch return;
        note.body_state = zui.TextFieldState.init(&note.body);
        note.body_state.len = written_body.len;
        note.body_state.cursor = written_body.len;
        state.selected = state.count;
        state.count += 1;
    }

    fn deleteSelected(state: *State) void {
        if (state.count == 0) return;
        var index = state.selected;
        while (index + 1 < state.count) : (index += 1) {
            state.notes[index] = state.notes[index + 1];
            // The move copied a state that still borrows the *previous* slot's
            // buffer; re-point it at the note's new home. `len` and `cursor`
            // survive, so the editing state moves with the note.
            state.notes[index].body_state.buffer = &state.notes[index].body;
        }
        state.count -= 1;
        state.selected = @min(state.selected, state.count -| 1);
    }

    fn selectedNote(state: *State) ?*Note {
        if (state.count == 0) return null;
        return &state.notes[state.selected];
    }
};

/// Every node the tree points at, plus buffers for the dynamic texts.
const Interface = struct {
    root: Node = undefined,
    column: Node = undefined,
    title: Node = undefined,
    hint: Node = undefined,
    panels_row: Node = undefined,
    list_box: Node = undefined,
    list_scroll: Node = undefined,
    list_column: Node = undefined,
    editor_box: Node = undefined,
    editor_column: Node = undefined,
    editor_title: Node = undefined,
    editor_field: Node = undefined,
    editor_hint: Node = undefined,
    editor_placeholder: Node = undefined,
    new_btn: Node = undefined,
    delete_btn: Node = undefined,
    actions_row: Node = undefined,
    status: Node = undefined,

    note_btns: [max_notes]Node = undefined,
    list_children: [max_notes]*const Node = undefined,
    editor_children: [3]*const Node = undefined,
    panel_children: [2]*const Node = undefined,
    action_children: [2]*const Node = undefined,
    body: [5]*const Node = undefined,

    editor_title_buffer: [64]u8 = undefined,
    status_buffer: [96]u8 = undefined,

    fn build(ui: *Interface, state: *State, size_value: Size) *const Node {
        ui.title = zui.Text.node(
            &ui.title,
            zui.Key.init(1),
            .{},
            .{ .text = "NOTES", .style = .{ .size = 28, .color = Color.fromRgb(0x1A1A1A) } },
        ).*;

        ui.hint = zui.Text.node(
            &ui.hint,
            zui.Key.init(2),
            .{},
            .{
                .text = "Click a note to edit it. The editor state follows the note.",
                .style = .{ .size = 12, .color = Color.fromRgb(0x666666) },
            },
        ).*;

        // --- Note list: a scroll over one button per note. ---
        var index: usize = 0;
        while (index < state.count) : (index += 1) {
            ui.note_btns[index] = zui.Button.node(
                &ui.note_btns[index],
                zui.Key.init(100 + index),
                Modifier.none.withSize(188, 28),
                state.notes[index].titleSlice(),
                onSelect,
                &state.select_ctx[index],
            ).*;
            ui.list_children[index] = &ui.note_btns[index];
        }
        ui.list_column = zui.Column.node(
            &ui.list_column,
            zui.Key.init(3),
            .{},
            ui.list_children[0..state.count],
            4,
            .start,
            .start,
        ).*;

        ui.list_scroll = zui.Scroll.node(
            &ui.list_scroll,
            zui.Key.init(4),
            Modifier.none.withSize(204, 244),
            &state.scroll_state,
            &ui.list_column,
        ).*;

        ui.list_box = zui.Box.node(
            &ui.list_box,
            zui.Key.init(5),
            Modifier.none
                .withSize(220, 260)
                .withPadding(EdgeInsets.all(8))
                .withBackground(Color.fromRgb(0xFFFFFF)),
            &ui.list_scroll,
            .start,
            .start,
        ).*;

        // --- Editor panel: title + single-line editor (or a placeholder). ---
        const title_text = if (state.selectedNote()) |note|
            std.fmt.bufPrint(&ui.editor_title_buffer, "Editing: {s}", .{note.titleSlice()}) catch ""
        else
            std.fmt.bufPrint(&ui.editor_title_buffer, "No note selected", .{}) catch "";

        ui.editor_title = zui.Text.node(
            &ui.editor_title,
            zui.Key.init(6),
            .{},
            .{ .text = title_text, .style = .{ .size = 16, .color = Color.fromRgb(0x1A1A1A) } },
        ).*;

        ui.editor_hint = zui.Text.node(
            &ui.editor_hint,
            zui.Key.init(7),
            .{},
            .{
                .text = "Type to edit the note text.",
                .style = .{ .size = 12, .color = Color.fromRgb(0x666666) },
            },
        ).*;

        const editor_children_len: usize = if (state.selectedNote()) |note| blk: {
            ui.editor_field = zui.TextField.node(
                &ui.editor_field,
                zui.Key.init(8),
                Modifier.none
                    .withSize(276, 28)
                    .withPadding(EdgeInsets.all(6))
                    .withBackground(Color.fromRgb(0xF5F5F5)),
                &note.body_state,
                .{ .size = 14 },
            ).*;
            ui.editor_children[0] = &ui.editor_title;
            ui.editor_children[1] = &ui.editor_field;
            ui.editor_children[2] = &ui.editor_hint;
            break :blk 3;
        } else blk: {
            ui.editor_placeholder = zui.Text.node(
                &ui.editor_placeholder,
                zui.Key.init(9),
                .{},
                .{
                    .text = "Create a note with New note.",
                    .style = .{ .size = 14, .color = Color.fromRgb(0x999999) },
                },
            ).*;
            ui.editor_children[0] = &ui.editor_placeholder;
            break :blk 1;
        };

        ui.editor_column = zui.Column.node(
            &ui.editor_column,
            zui.Key.init(10),
            .{},
            ui.editor_children[0..editor_children_len],
            12,
            .start,
            .start,
        ).*;

        ui.editor_box = zui.Box.node(
            &ui.editor_box,
            zui.Key.init(11),
            Modifier.none
                .withSize(300, 260)
                .withPadding(EdgeInsets.all(12))
                .withBackground(Color.fromRgb(0xFFFFFF)),
            &ui.editor_column,
            .start,
            .start,
        ).*;

        ui.panel_children = .{ &ui.list_box, &ui.editor_box };
        ui.panels_row = zui.Row.node(&ui.panels_row, zui.Key.init(12), .{}, &ui.panel_children, 16, .start, .start).*;

        // --- Actions and status. ---
        ui.new_btn = zui.Button.node(
            &ui.new_btn,
            zui.Key.init(13),
            Modifier.none.withSize(120, 32),
            "New note",
            onNew,
            state,
        ).*;

        ui.delete_btn = zui.Button.node(
            &ui.delete_btn,
            zui.Key.init(14),
            Modifier.none.withSize(120, 32),
            "Delete note",
            onDelete,
            state,
        ).*;

        ui.action_children = .{ &ui.new_btn, &ui.delete_btn };
        ui.actions_row = zui.Row.node(&ui.actions_row, zui.Key.init(15), .{}, &ui.action_children, 12, .start, .start).*;

        const status_text = if (state.selectedNote()) |note|
            std.fmt.bufPrint(&ui.status_buffer, "Notes: {d} — editing \"{s}\"", .{ state.count, note.titleSlice() }) catch ""
        else
            std.fmt.bufPrint(&ui.status_buffer, "Notes: {d}", .{state.count}) catch "";

        ui.status = zui.Text.node(
            &ui.status,
            zui.Key.init(16),
            .{},
            .{ .text = status_text, .style = .{ .size = 14, .color = Color.fromRgb(0x2962FF) } },
        ).*;

        ui.body = .{ &ui.title, &ui.hint, &ui.panels_row, &ui.actions_row, &ui.status };
        ui.column = zui.Column.node(&ui.column, zui.Key.init(17), .{}, &ui.body, 16, .start, .start).*;

        ui.root = zui.Box.node(
            &ui.root,
            zui.Key.init(18),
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
    if (ctx.index < ctx.state.count) {
        ctx.state.selected = ctx.index;
    }
}

fn onNew(context: ?*anyopaque) void {
    const state: *State = @ptrCast(@alignCast(context.?));
    var title: [24]u8 = undefined;
    const title_text = std.fmt.bufPrint(&title, "Note {d}", .{state.count + 1}) catch return;
    state.addNote(title_text, "");
}

fn onDelete(context: ?*anyopaque) void {
    const state: *State = @ptrCast(@alignCast(context.?));
    state.deleteSelected();
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var runtime = platform.x11.Runtime.init("ZUI Notes", window_width, window_height) catch |err| {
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
    state.addNote("Buy milk", "The green one, 2 liters");
    state.addNote("Ship ZUI", "Phase 2 examples first");
    state.addNote("Call Ana", "Ask about the design review");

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
