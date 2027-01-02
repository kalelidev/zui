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
    /// Stable identity: it moves with the note when the list changes.
    id: u64 = 0,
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
    next_id: u64 = 1,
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
        note.id = state.next_id;
        state.next_id += 1;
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

/// Room for one frame: the fixed tree, one button per note and the two
/// formatted lines.
const Storage = zui.Ui.Storage(24 + max_notes, 192);

fn view(ui: *zui.Ui, state: *State, size_value: Size) !*const Node {
    ui.begin();
    return ui.finish(ui.box(.{
        .modifier = Modifier.none
            .withSize(size_value.width, size_value.height)
            .withPadding(EdgeInsets.all(24))
            .withBackground(Color.fromRgb(0xFAFAFA)),
    }, ui.column(.{ .spacing = 16 }, .{
        ui.text("NOTES", .{ .style = .{ .size = 28, .color = Color.fromRgb(0x1A1A1A) } }),
        ui.text("Click a note to edit it. The editor state follows the note.", .{
            .style = .{ .size = 12, .color = Color.fromRgb(0x666666) },
        }),
        ui.row(.{ .spacing = 16 }, .{ noteList(ui, state), editor(ui, state) }),
        ui.row(.{ .spacing = 12 }, .{
            ui.button("New note", onNew, state, .{ .modifier = Modifier.none.withSize(120, 32) }),
            ui.button("Delete note", onDelete, state, .{ .modifier = Modifier.none.withSize(120, 32) }),
        }),
        ui.text(statusText(ui, state), .{ .style = .{ .size = 14, .color = Color.fromRgb(0x2962FF) } }),
    })));
}

/// A scroll over one button per note, keyed by note id.
fn noteList(ui: *zui.Ui, state: *State) *const Node {
    var items: [max_notes]*const Node = undefined;
    for (state.notes[0..state.count], 0..) |*note, index| {
        items[index] = ui.keyed(note.id, ui.button(note.titleSlice(), onSelect, &state.select_ctx[index], .{
            .modifier = Modifier.none.withSize(188, 28),
        }));
    }
    const list = ui.column(.{ .spacing = 4 }, @as([]const *const Node, items[0..state.count]));
    return ui.box(.{
        .modifier = panel(220, 8),
    }, ui.scroll(&state.scroll_state, .{ .modifier = Modifier.none.withSize(204, 244) }, list));
}

fn editor(ui: *zui.Ui, state: *State) *const Node {
    const content = if (state.selectedNote()) |note|
        // Keyed by note, so the field's identity follows the selection.
        ui.keyed(note.id, ui.column(.{ .spacing = 12 }, .{
            ui.text(ui.fmt("Editing: {s}", .{note.titleSlice()}), .{
                .style = .{ .size = 16, .color = Color.fromRgb(0x1A1A1A) },
            }),
            ui.textField(&note.body_state, .{
                .modifier = Modifier.none
                    .withSize(276, 28)
                    .withPadding(EdgeInsets.all(6))
                    .withBackground(Color.fromRgb(0xF5F5F5)),
                .style = .{ .size = 14 },
            }),
            ui.text("Type to edit the note text.", .{
                .style = .{ .size = 12, .color = Color.fromRgb(0x666666) },
            }),
        }))
    else
        ui.column(.{}, .{ui.text("Create a note with New note.", .{
            .style = .{ .size = 14, .color = Color.fromRgb(0x999999) },
        })});
    return ui.box(.{ .modifier = panel(300, 12) }, content);
}

fn panel(width: f32, padding: f32) Modifier {
    return Modifier.none
        .withSize(width, 260)
        .withPadding(EdgeInsets.all(padding))
        .withBackground(Color.fromRgb(0xFFFFFF));
}

fn statusText(ui: *zui.Ui, state: *State) []const u8 {
    const note = state.selectedNote() orelse return ui.fmt("Notes: {d}", .{state.count});
    return ui.fmt("Notes: {d} — editing \"{s}\"", .{ state.count, note.titleSlice() });
}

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
