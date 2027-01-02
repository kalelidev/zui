//! Events: input events, hit-testing and dispatch.
//!
//! Platform backends translate their native input into the types here; nothing
//! below the platform layer knows about X11 or SDL keycodes. Dispatch is
//! synchronous and deterministic: an event walks the placed nodes from the
//! deepest match outwards, so tests can assert exact ordering.
//!
//! Coordinate model: pointer positions are in logical pixels relative to the
//! window origin, the same space the layout engine produces.
//!
//! Ownership: events are plain values. Callbacks are borrowed function pointers
//! plus an opaque context pointer owned by the application; the framework never
//! takes ownership of the context and never frees it.
//!
//! Rebuild safety: dispatch state may span several events while the application
//! rebuilds its node storage in between (one frame per event). Node pointers
//! held across events are therefore *re-validated against the current model*
//! before they are dereferenced or clicked: the press fingerprint (key and
//! kind) and the scroll state identity must still match, or the interaction is
//! cancelled. A click can never reach a component that merely inherited the
//! storage slot of the one that was pressed.

const std = @import("std");
const geometry = @import("geometry.zig");
const component = @import("component.zig");
const layout_mod = @import("layout.zig");
const text = @import("text.zig");

pub const Point = geometry.Point;
pub const Rect = geometry.Rect;
pub const Size = geometry.Size;
pub const Node = component.Node;
pub const Placed = layout_mod.Placed;
pub const Model = layout_mod.Model;

/// Keyboard keys the framework understands. This is a small, stable subset:
/// a platform backend maps its native codes onto these values, and adding a key
/// here is an additive change.
pub const Key = enum {
    unknown,
    character,
    enter,
    space,
    backspace,
    escape,
    tab,
    left,
    right,
    up,
    down,
    home,
    end,
    delete,
};

pub const MouseButton = enum { left, right, middle };

pub const Modifiers = struct {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    /// Command on macOS, Super elsewhere. Kept generic on purpose.
    logo: bool = false,

    pub const none: Modifiers = .{};

    pub fn eql(a: Modifiers, b: Modifiers) bool {
        return a.shift == b.shift and a.control == b.control and
            a.alt == b.alt and a.logo == b.logo;
    }
};

pub const Event = union(enum) {
    /// The pointer moved to `position`.
    pointer_moved: struct {
        position: Point,
        modifiers: Modifiers = .none,
    },
    /// A button went down at `position`.
    pointer_down: struct {
        position: Point,
        button: MouseButton,
        modifiers: Modifiers = .none,
    },
    /// A button went up at `position`.
    pointer_up: struct {
        position: Point,
        button: MouseButton,
        modifiers: Modifiers = .none,
    },
    /// The scroll wheel (or a scroll gesture) turned at `position`. `delta_y`
    /// is in wheel notches: positive scrolls the content down (towards its
    /// end), negative towards the top.
    pointer_scrolled: struct {
        position: Point,
        delta_y: f32,
        modifiers: Modifiers = .none,
    },
    /// The window gained or lost focus.
    focus_changed: struct {
        focused: bool,
    },
    key_down: struct {
        key: Key,
        /// Set when `key` is `.character`.
        codepoint: u21 = 0,
        modifiers: Modifiers = .none,
        /// True when the platform reports this as an auto-repeat.
        repeat: bool = false,
    },
    key_up: struct {
        key: Key,
        codepoint: u21 = 0,
        modifiers: Modifiers = .none,
    },
    /// The window was resized by the platform.
    resized: struct {
        size: Size,
    },
    /// The platform lost the contents of the window and asks for a repaint: an
    /// expose event on X11, `SDL_EVENT_WINDOW_EXPOSED` on SDL3. The geometry is
    /// unchanged; the frame simply has to be drawn again.
    ///
    /// This travels as an ordinary event rather than as a backend flag alone so
    /// that a repaint can reach the application while the loop is blocked in
    /// `waitEvent`. A flag by itself would set `needs_redraw` and go straight
    /// back to waiting, leaving the window blank until some unrelated input
    /// arrived.
    expose_requested: void,
    /// The platform asked the application to close.
    close_requested: void,
};

/// What the runtime should do after dispatching an event.
pub const Outcome = struct {
    /// The event changed application state, so a new frame is needed.
    needs_redraw: bool = false,
    /// The application asked to exit.
    should_close: bool = false,
};

/// Result of a hit test.
pub const Hit = struct {
    node: *const Node,
    key: component.Key,
    rect: Rect,
};

/// Finds the deepest node containing `position`.
///
/// The model is ordered parents-before-children, so the last match in that order
/// is the visually topmost one. Nodes that cannot receive pointer input are
/// skipped, which keeps a click from landing on a background `Box` when a
/// `Button` sits on top of it.
pub fn hitTest(model: Model, position: Point) ?Hit {
    var best: ?Hit = null;
    for (model.items) |item| {
        // A node can only be hit where it is visible: inside the intersection
        // of its ancestors' content boxes (`item.clip`). Content scrolled out
        // of a viewport must not swallow clicks.
        if (!item.clip.contains(position)) continue;
        if (!item.rect.contains(position)) continue;
        if (!acceptsPointer(item.node)) continue;
        best = .{ .node = item.node, .key = item.node.key, .rect = item.rect };
    }
    return best;
}

fn acceptsPointer(node: *const Node) bool {
    return switch (node.kind) {
        // Buttons and text fields are the interactive primitives. A disabled
        // button is still a target: it is a visible, opaque control, so a click
        // that lands on it must not fall through to the container behind it —
        // pressing a disabled control should do nothing, not scroll the list
        // underneath. What makes it inert is `pressTarget` and `invokeClick`,
        // not hiding it from hit-testing.
        .button => true,
        .text_field => true,
        // Text and spacers are inert; hit-testing them would make a click on a
        // label fall through to nothing instead of the surrounding button.
        .text, .spacer => false,
        .box, .row, .column, .scroll => true,
    };
}

/// The node a press is recorded for, or null when the node is inert.
///
/// A disabled button is hit-tested so that it blocks what is behind it, but it
/// never becomes the press target: releasing over it does nothing, so there is
/// no press to remember and no frame worth redrawing.
fn pressTarget(node: *const Node) ?*const Node {
    return switch (node.kind) {
        .button => |button| if (button.enabled) node else null,
        else => node,
    };
}

/// Tracks the interaction state dispatch needs across events.
pub const State = struct {
    /// Key of the node currently under the pointer.
    hovered: ?component.Key = null,
    /// Address of the node currently under the pointer. Only ever compared,
    /// never dereferenced — see `Interaction.hovered_node`.
    hovered_node: ?*const Node = null,
    /// The node that received the last pointer-down, i.e. the click target.
    /// Tracked as the node itself: keys may repeat or be absent, and a click
    /// must reach exactly what was pressed.
    ///
    /// The pointer is only a re-location handle: before it is trusted, its key
    /// and kind must still match `pressed_key`/`pressed_kind`, which are
    /// captured here at press time. Node storage is caller-owned and may be
    /// rebuilt or reused between events, so without the fingerprint a release
    /// could click whatever component now occupies the slot.
    pressed: ?*const Node = null,
    /// Key of `pressed`, captured when the press started. Cleared together with
    /// `pressed`. `interaction()` reports this value instead of reading the
    /// node, so the summary stays safe after the tree has been rebuilt.
    pressed_key: ?component.Key = null,
    /// Kind of `pressed`, captured when the press started.
    pressed_kind: PressedKind = .other,
    /// Whether the window currently has keyboard focus.
    focused: bool = true,
    /// Scroll drag in progress, if any.
    drag_scroll: ?DragScroll = null,

    pub const empty: State = .{};

    /// The hover/press summary components use for visual feedback. The pressed
    /// key is the one captured at press time; nodes without a key never show
    /// feedback. The summary never touches the pressed node, so it is safe to
    /// call after the application has rebuilt or freed its node storage.
    pub fn interaction(state: State) Interaction {
        return .{
            .hovered = state.hovered,
            .pressed = state.pressed_key,
            .hovered_node = state.hovered_node,
            .pressed_node = state.pressed,
        };
    }
};

/// Coarse classification of a node, used to detect that a storage slot was
/// reused for a different sort of component between press and release.
const PressedKind = enum { button, text_field, other };

fn pressedKindOf(node: *const Node) PressedKind {
    return switch (node.kind) {
        .button => .button,
        .text_field => .text_field,
        else => .other,
    };
}

/// Visual interaction summary for rendering: which key is hovered and which is
/// pressed. Dispatch maintains it (`State.interaction`); the application hands
/// it to the runtime (`App.interaction`) before painting so components can
/// render hover and press feedback.
pub const Interaction = struct {
    hovered: ?component.Key = null,
    pressed: ?component.Key = null,
    /// Address of the hovered node, as dispatch last saw it.
    ///
    /// Compared against the address of the node being painted and never
    /// dereferenced, so reading it stays safe after the caller has rebuilt or
    /// freed its node storage. It exists for components built without a `Key`:
    /// a key identifies a component across frames, an address only identifies a
    /// storage slot. At worst the wrong component highlights; nothing is read
    /// through the pointer.
    hovered_node: ?*const Node = null,
    /// Address of the node currently held down. Same rules as `hovered_node`.
    pressed_node: ?*const Node = null,

    pub const none: Interaction = .{};
};

/// An in-progress pointer drag that scrolls a `scroll` node.
///
/// `node` and `state` are re-validated before every scroll step: the node must
/// still be a `scroll` in the current model with the same borrowed state, or
/// the drag is cancelled. An ordinary frame rebuild that writes the same
/// component into the same storage keeps the drag alive.
pub const DragScroll = struct {
    /// The scroll node being dragged. Used to re-locate its placement after a
    /// redraw invalidates the previous model.
    node: *const Node,
    state: *component.ScrollState,
    /// Pointer y of the last motion event.
    last_y: f32,
};

/// How far one wheel notch scrolls, in pixels: about three lines of the
/// default text size, matching what desktop toolkits do.
pub const wheel_step_px: f32 = 60;

/// What `dispatchIfCurrent` decided.
pub const GuardedDispatch = struct {
    outcome: Outcome = .{},
    /// True when the model was not the current frame's. Nothing was dispatched:
    /// hit-testing a stale model reads layout memory the engine has since
    /// reused, and the nodes it points at have usually been rebuilt in place.
    stale_model: bool = false,
};

/// Dispatches `event` only when `model` is the current frame's.
///
/// `current_generation` is the generation of the frame that was actually laid
/// out — `app.engine.generation` after `renderFrame`. A loop that always lays
/// out before dispatching can keep calling `dispatch`; this is for loops where
/// an event can arrive after the tree was rebuilt but before the next frame
/// exists, which is exactly when the previous model is dangling.
///
/// Held node pointers were already re-validated by key and kind before a click
/// or a scroll step (`State.pressed_key`, `DragScroll`). This closes the other
/// half: the model itself.
pub fn dispatchIfCurrent(
    state: *State,
    model: Model,
    current_generation: u64,
    event: Event,
) GuardedDispatch {
    if (model.generation == 0 or model.generation != current_generation) {
        return .{ .stale_model = true };
    }
    return .{ .outcome = dispatch(state, model, event) };
}

/// Dispatches one event against a laid-out model.
///
/// Returns what the runtime should do next. Callback errors are the
/// application's concern; the framework cannot recover from them and does not
/// swallow them, so handlers are plain `void` functions.
pub fn dispatch(state: *State, model: Model, event: Event) Outcome {
    var outcome = Outcome{};

    switch (event) {
        .close_requested => outcome.should_close = true,

        .resized => outcome.needs_redraw = true,

        .expose_requested => outcome.needs_redraw = true,

        .focus_changed => |focus| {
            state.focused = focus.focused;
            if (!focus.focused) {
                // Losing focus cancels an in-progress press so a click cannot
                // complete after the pointer left the window, and an in-progress
                // scroll drag with it.
                state.pressed = null;
                state.pressed_key = null;
                state.pressed_kind = .other;
                state.drag_scroll = null;
            }
        },

        .pointer_moved => |moved| {
            // A drag inside a scroll region scrolls it; hover tracking still
            // runs so the hovered state stays truthful.
            if (state.drag_scroll) |*drag| {
                const delta = drag.last_y - moved.position.y;
                drag.last_y = moved.position.y;
                if (applyScroll(model, drag.node, drag.state, delta)) |changed| {
                    if (changed) outcome.needs_redraw = true;
                } else {
                    // The dragged node was removed or its slot now belongs to a
                    // different component: the drag cannot continue safely.
                    state.drag_scroll = null;
                }
            }
            const hit = hitTest(model, moved.position);
            const new_hovered = if (hit) |h| h.key else null;
            const new_hovered_node = if (hit) |h| h.node else null;
            // Two nodes can be different components and still both have no key,
            // so the address has to be compared as well or moving between two
            // unkeyed buttons would never ask for a redraw.
            const same_key = if (new_hovered == null and state.hovered == null) true else if (new_hovered == null or state.hovered == null) false else component.Key.eql(new_hovered.?, state.hovered.?);
            const same_node = if (new_hovered_node == null and state.hovered_node == null) true else if (new_hovered_node == null or state.hovered_node == null) false else new_hovered_node.? == state.hovered_node.?;
            if (!same_key or !same_node) {
                state.hovered = new_hovered;
                state.hovered_node = new_hovered_node;
                outcome.needs_redraw = true;
            }
        },

        .pointer_down => |down| {
            const hit = hitTest(model, down.position);
            // `target` below is the text field the click landed on; this is the
            // node the press is recorded for, which is not always the same one.
            const press_node = if (hit) |h| pressTarget(h.node) else null;
            state.pressed = press_node;
            state.pressed_key = if (press_node) |node| node.key else null;
            state.pressed_kind = if (press_node) |node| pressedKindOf(node) else .other;

            // Clicking a text field gives it keyboard focus and puts the cursor
            // on the clicked cell; clicking anywhere else drops field focus.
            const target: ?*component.TextFieldState = if (hit) |h| textFieldState(h.node) else null;
            if (setFieldFocus(model, target)) outcome.needs_redraw = true;
            if (target) |field_state| {
                placeCursor(model, field_state, down.position);
                outcome.needs_redraw = true;
            }
            if (state.pressed != null) outcome.needs_redraw = true;

            // Dragging empty space inside a scroll region scrolls it. Buttons
            // and text fields keep their normal press behaviour.
            state.drag_scroll = null;
            if (hit) |h| {
                const interactive = switch (h.node.kind) {
                    .button, .text_field => true,
                    else => false,
                };
                if (!interactive) {
                    if (scrollAt(model, down.position)) |scroll_item| {
                        state.drag_scroll = .{
                            .node = scroll_item.node,
                            .state = scroll_item.node.kind.scroll.state,
                            .last_y = down.position.y,
                        };
                    }
                }
            }
        },

        .pointer_up => |up| {
            const hit = hitTest(model, up.position);

            // A click completes only when press and release land on the same
            // node, matching every desktop toolkit. The node itself is the
            // target, so duplicate or missing keys cannot route a click to the
            // wrong button. A release outside every node cancels the press.
            //
            // The release target must also still be the component that was
            // pressed: `released.node == pressed_node` proves the node is in the
            // current model (hit results come from it), and the key and kind
            // fingerprint rejects storage slots reused by another component
            // while the button was held.
            if (state.pressed) |pressed_node| {
                if (hit) |released| {
                    const unchanged = released.node == pressed_node and
                        pressedKindOf(pressed_node) == state.pressed_kind and
                        (if (state.pressed_key) |pk| component.Key.eql(pressed_node.key, pk) else false);
                    if (unchanged) {
                        if (invokeClick(pressed_node)) outcome.needs_redraw = true;
                    }
                }
                outcome.needs_redraw = true;
            }
            state.pressed = null;
            state.pressed_key = null;
            state.pressed_kind = .other;
            state.drag_scroll = null;
        },

        .pointer_scrolled => |scrolled| {
            if (scrollAt(model, scrolled.position)) |scroll_item| {
                const delta = scrolled.delta_y * wheel_step_px;
                if (applyScroll(model, scroll_item.node, scroll_item.node.kind.scroll.state, delta)) |changed| {
                    if (changed) outcome.needs_redraw = true;
                }
            }
        },

        .key_down => |key_event| {
            // Tab is global: it moves keyboard focus between text fields.
            if (key_event.key == .tab) {
                if (advanceFocus(model, key_event.modifiers.shift)) outcome.needs_redraw = true;
            } else if (focusedTextField(model)) |field_state| {
                // Every other key goes to the focused field. Keys a single-line
                // field does not handle (Enter, Escape, arrows up/down, unknown)
                // are accepted and ignored.
                const changed = switch (key_event.key) {
                    .character => field_state.insertCodepoint(key_event.codepoint),
                    .space => field_state.insertCodepoint(' '),
                    .backspace => field_state.deleteBackward(),
                    .delete => field_state.deleteForward(),
                    .left => field_state.moveLeft(),
                    .right => field_state.moveRight(),
                    .home => field_state.moveHome(),
                    .end => field_state.moveEnd(),
                    else => false,
                };
                if (changed) outcome.needs_redraw = true;
            }
        },
        .key_up => {},
    }

    return outcome;
}

/// The text-field state a node edits, or null for every other kind.
fn textFieldState(node: *const Node) ?*component.TextFieldState {
    return switch (node.kind) {
        .text_field => |field| field.state,
        else => null,
    };
}

/// The innermost `scroll` node whose viewport contains `position`, or null.
fn scrollAt(model: Model, position: Point) ?Placed {
    var best: ?Placed = null;
    for (model.items) |item| {
        if (item.node.kind != .scroll) continue;
        if (!item.content.contains(position)) continue;
        if (best == null or item.depth > best.?.depth) best = item;
    }
    return best;
}

/// Scrolls the `scroll` node behind `node` by `delta` pixels, clamped to its
/// content. Returns `true`/`false` for "offset changed"/"nothing happened" and
/// `null` when `node` is no longer the same `scroll` node that borrowed
/// `scroll_state` (removed from the model, or its slot reused by another
/// component), in which case the caller must stop using it.
fn applyScroll(model: Model, node: *const Node, scroll_state: *component.ScrollState, delta: f32) ?bool {
    const item = model.find(node) orelse return null;
    // `find` matched by address; verify the slot still holds a scroll node that
    // borrows the same state before reading its payload.
    if (node.kind != .scroll) return null;
    const scroll = node.kind.scroll;
    if (scroll.state != scroll_state) return null;
    const child = scroll.child orelse return false;
    const child_placed = model.find(child) orelse return false;
    return scroll_state.scrollBy(delta, child_placed.rect.height, item.content.height);
}

/// The text field that currently has keyboard focus, if any.
fn focusedTextField(model: Model) ?*component.TextFieldState {
    for (model.items) |item| {
        if (textFieldState(item.node)) |field_state| {
            if (field_state.focused) return field_state;
        }
    }
    return null;
}

/// Gives keyboard focus to `target` (or clears it when null) and leaves every
/// other text field unfocused. Returns true when anything changed.
fn setFieldFocus(model: Model, target: ?*component.TextFieldState) bool {
    var changed = false;
    for (model.items) |item| {
        if (textFieldState(item.node)) |field_state| {
            const want = if (target) |wanted| field_state == wanted else false;
            if (field_state.focused != want) {
                field_state.focused = want;
                changed = true;
            }
        }
    }
    return changed;
}

/// Moves keyboard focus to the next (or previous) text field in layout order,
/// wrapping around. Returns true when the focus changed.
fn advanceFocus(model: Model, reverse: bool) bool {
    const items = model.items;
    if (items.len == 0) return false;

    // Position of the currently focused field, if any.
    var current: ?usize = null;
    for (items, 0..) |item, index| {
        if (textFieldState(item.node)) |field_state| {
            if (field_state.focused) {
                current = index;
                break;
            }
        }
    }

    if (current) |from| {
        var offset: usize = 1;
        while (offset <= items.len) : (offset += 1) {
            const index = if (reverse)
                (from + items.len - (offset % items.len)) % items.len
            else
                (from + offset) % items.len;
            if (textFieldState(items[index].node)) |field_state| {
                return setFieldFocus(model, field_state);
            }
        }
        // A single field keeps its own focus.
        return false;
    }

    // Nothing focused yet: Tab picks the first field, Shift+Tab the last.
    if (reverse) {
        var index = items.len;
        while (index > 0) {
            index -= 1;
            if (textFieldState(items[index].node)) |field_state| return setFieldFocus(model, field_state);
        }
    } else {
        for (items) |item| {
            if (textFieldState(item.node)) |field_state| return setFieldFocus(model, field_state);
        }
    }
    return false;
}

/// Puts the cursor of `target` on the cell nearest to `position`.
fn placeCursor(model: Model, target: *component.TextFieldState, position: Point) void {
    for (model.items) |item| {
        if (textFieldState(item.node)) |field_state| {
            if (field_state != target) continue;
            const style = item.node.kind.text_field.style;
            const scale = text.scaleFor(style.size);
            const cell_width: f32 = @floatFromInt(@as(u32, text.advance) * scale);
            const relative = position.x - item.content.x;
            var cell: usize = 0;
            if (relative > 0 and cell_width > 0) {
                cell = @intFromFloat(@floor(relative / cell_width + 0.5));
            }
            target.cursor = target.byteOffsetForCell(cell);
            return;
        }
    }
}

fn invokeClick(node: *const Node) bool {
    switch (node.kind) {
        .button => |button| {
            if (!button.enabled) return false;
            if (button.on_click) |handler| {
                handler(button.context);
                return true;
            }
            if (button.on_value) |handler| {
                handler(button.context, button.value);
                return true;
            }
            return false;
        },
        else => return false,
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Builds a small tree: a padded box containing one button.
const Fixture = struct {
    button_storage: Node = undefined,
    box_storage: Node = undefined,
    root: *const Node = undefined,
    engine: layout_mod.Engine = undefined,
    model: Model = undefined,

    fn init(self: *Fixture, gpa: std.mem.Allocator, handler: ?component.Button.ClickHandler, context: ?*anyopaque) !void {
        self.button_storage = undefined;
        const button = component.Button.node(
            &self.button_storage,
            component.Key.init(1),
            component.Modifier.none.withSize(40, 20),
            "OK",
            handler,
            context,
        );
        self.box_storage = undefined;
        self.root = component.Box.node(
            &self.box_storage,
            component.Key.init(2),
            component.Modifier.none.withSize(100, 100).withPadding(geometry.EdgeInsets.all(10)),
            button,
            .start,
            .start,
        );
        self.engine = layout_mod.Engine.init(gpa, .{});
        self.model = try self.engine.layout(self.root, Size.init(200, 200));
    }

    fn deinit(self: *Fixture) void {
        self.engine.deinit();
    }

    fn buttonRect(self: *Fixture) Rect {
        return self.model.find(&self.button_storage).?.rect;
    }
};

test "hitTest finds the topmost interactive node" {
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, null, null);
    defer fixture.deinit();

    const button_rect = fixture.buttonRect();
    const hit = hitTest(fixture.model, button_rect.center()).?;
    try std.testing.expect(hit.node == &fixture.button_storage);
}

test "hitTest falls back to the container outside the button" {
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, null, null);
    defer fixture.deinit();

    // Inside the box padding but outside the button.
    const hit = hitTest(fixture.model, Point.init(5, 5)).?;
    try std.testing.expect(hit.node == &fixture.box_storage);
}

test "hitTest returns null outside every node" {
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, null, null);
    defer fixture.deinit();

    try std.testing.expect(hitTest(fixture.model, Point.init(500, 500)) == null);
}

test "text and spacers are not pointer targets" {
    var text_storage: Node = undefined;
    const label = component.Text.node(&text_storage, component.Key.none, component.Modifier.none.withSize(50, 20), .{ .text = "HI" });

    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(label, Size.init(100, 100));

    // The text occupies area but is inert, so a click finds nothing.
    try std.testing.expect(hitTest(model, Point.init(5, 5)) == null);
}

test "a disabled button blocks the click but never fires" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };
    var counter = Counter{};

    var storage: Node = undefined;
    const root = component.Button.nodeWith(
        &storage,
        component.Key.init(1),
        component.Modifier.none.withSize(30, 30),
        "NO",
        Counter.onClick,
        &counter,
        .{ .enabled = false },
    );

    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(root, Size.init(100, 100));

    // Still a target: the button is visible and opaque, so a click on it must
    // not fall through to whatever is behind it.
    const hit = hitTest(model, Point.init(5, 5));
    try std.testing.expect(hit != null);
    try std.testing.expect(hit.?.node == root);

    var state = State.empty;
    _ = dispatch(&state, model, .{ .pointer_down = .{ .position = Point.init(5, 5), .button = .left } });

    // It never becomes the press target, so there is nothing to release.
    try std.testing.expect(state.pressed == null);
    const outcome = dispatch(&state, model, .{ .pointer_up = .{ .position = Point.init(5, 5), .button = .left } });

    try std.testing.expectEqual(@as(usize, 0), counter.calls);
    try std.testing.expect(!outcome.should_close);
    try std.testing.expect(!outcome.needs_redraw);
}

test "pressing a disabled button does not scroll the region behind it" {
    // The reason a disabled button is still hit-tested. Without it the press
    // would land on the scroll viewport underneath and start a drag, which is
    // not what clicking a disabled control should do.
    var button_storage: Node = undefined;
    const disabled = component.Button.nodeWith(
        &button_storage,
        component.Key.init(1),
        component.Modifier.none.withSize(100, 200),
        "NO",
        null,
        null,
        .{ .enabled = false },
    );
    var scroll_state = component.ScrollState{};
    var scroll_storage: Node = undefined;
    const root = component.Scroll.node(
        &scroll_storage,
        component.Key.init(2),
        component.Modifier.none.withSize(100, 50),
        &scroll_state,
        disabled,
    );

    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(root, Size.init(100, 50));

    var state = State.empty;
    _ = dispatch(&state, model, .{ .pointer_down = .{ .position = Point.init(50, 20), .button = .left } });
    try std.testing.expect(state.drag_scroll == null);

    _ = dispatch(&state, model, .{ .pointer_moved = .{ .position = Point.init(50, 5) } });
    try std.testing.expectEqual(@as(f32, 0), scroll_state.offset);
}

test "a click inside the button runs its handler once" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };

    var counter = Counter{};
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, Counter.onClick, &counter);
    defer fixture.deinit();

    var state = State.empty;
    const center = fixture.buttonRect().center();

    _ = dispatch(&state, fixture.model, .{ .pointer_down = .{ .position = center, .button = .left } });
    const outcome = dispatch(&state, fixture.model, .{ .pointer_up = .{ .position = center, .button = .left } });

    try std.testing.expectEqual(@as(usize, 1), counter.calls);
    try std.testing.expect(outcome.needs_redraw);
    try std.testing.expect(state.pressed == null);
}

test "a release outside every node cancels the press without clicking" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };

    var counter = Counter{};
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, Counter.onClick, &counter);
    defer fixture.deinit();

    var state = State.empty;
    _ = dispatch(&state, fixture.model, .{
        .pointer_down = .{ .position = fixture.buttonRect().center(), .button = .left },
    });
    // The release hits no node at all. This used to unwrap a null release
    // target and crash the dispatch.
    const outcome = dispatch(&state, fixture.model, .{
        .pointer_up = .{ .position = Point.init(500, 500), .button = .left },
    });

    try std.testing.expectEqual(@as(usize, 0), counter.calls);
    try std.testing.expect(outcome.needs_redraw);
    try std.testing.expect(state.pressed == null);
}

test "a release outside the pressed button does not click" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };

    var counter = Counter{};
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, Counter.onClick, &counter);
    defer fixture.deinit();

    var state = State.empty;
    _ = dispatch(&state, fixture.model, .{
        .pointer_down = .{ .position = fixture.buttonRect().center(), .button = .left },
    });
    // Released on the surrounding box: press and release disagree.
    _ = dispatch(&state, fixture.model, .{
        .pointer_up = .{ .position = Point.init(5, 5), .button = .left },
    });

    try std.testing.expectEqual(@as(usize, 0), counter.calls);
}

test "losing focus cancels a pending press" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };

    var counter = Counter{};
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, Counter.onClick, &counter);
    defer fixture.deinit();

    var state = State.empty;
    const center = fixture.buttonRect().center();
    _ = dispatch(&state, fixture.model, .{ .pointer_down = .{ .position = center, .button = .left } });
    _ = dispatch(&state, fixture.model, .{ .focus_changed = .{ .focused = false } });
    _ = dispatch(&state, fixture.model, .{ .pointer_up = .{ .position = center, .button = .left } });

    try std.testing.expectEqual(@as(usize, 0), counter.calls);
    try std.testing.expect(!state.focused);
}

test "hovering only redraws when the target changes" {
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, null, null);
    defer fixture.deinit();

    var state = State.empty;
    const center = fixture.buttonRect().center();

    const enter = dispatch(&state, fixture.model, .{ .pointer_moved = .{ .position = center } });
    try std.testing.expect(enter.needs_redraw);
    try std.testing.expect(component.Key.eql(state.hovered.?, fixture.button_storage.key));

    // Same target: nothing to redraw.
    const stay = dispatch(&state, fixture.model, .{ .pointer_moved = .{ .position = center } });
    try std.testing.expect(!stay.needs_redraw);

    const leave = dispatch(&state, fixture.model, .{ .pointer_moved = .{ .position = Point.init(5, 5) } });
    try std.testing.expect(leave.needs_redraw);
    try std.testing.expect(component.Key.eql(state.hovered.?, fixture.box_storage.key));
}

test "close and resize events map to the expected outcome" {
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, null, null);
    defer fixture.deinit();

    var state = State.empty;

    const resize = dispatch(&state, fixture.model, .{ .resized = .{ .size = Size.init(50, 50) } });
    try std.testing.expect(resize.needs_redraw);
    try std.testing.expect(!resize.should_close);

    const close = dispatch(&state, fixture.model, .{ .close_requested = {} });
    try std.testing.expect(close.should_close);
}

test "an expose request asks for a redraw and does not close" {
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, null, null);
    defer fixture.deinit();

    var state = State.empty;

    // The window contents are gone. Nothing about the geometry changed, so
    // there is nothing to re-layout, but the frame has to be painted again.
    const exposed = dispatch(&state, fixture.model, .{ .expose_requested = {} });
    try std.testing.expect(exposed.needs_redraw);
    try std.testing.expect(!exposed.should_close);
}

test "keyboard events are accepted without a target" {
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, null, null);
    defer fixture.deinit();

    var state = State.empty;
    const outcome = dispatch(&state, fixture.model, .{
        .key_down = .{ .key = .character, .codepoint = 'a' },
    });
    try std.testing.expect(!outcome.needs_redraw);
    try std.testing.expect(!outcome.should_close);
}

test "a button without a handler is harmless" {
    var fixture: Fixture = .{};
    try fixture.init(std.testing.allocator, null, null);
    defer fixture.deinit();

    var state = State.empty;
    const center = fixture.buttonRect().center();
    _ = dispatch(&state, fixture.model, .{ .pointer_down = .{ .position = center, .button = .left } });
    const outcome = dispatch(&state, fixture.model, .{ .pointer_up = .{ .position = center, .button = .left } });

    try std.testing.expect(!outcome.should_close);
    try std.testing.expect(state.pressed == null);
}

test "modifier equality" {
    try std.testing.expect(Modifiers.eql(.none, .none));
    try std.testing.expect(!Modifiers.eql(.{ .shift = true }, .none));
}

/// Two text fields side by side in a row: A at x 0-40, B at x 50-90.
const FieldsFixture = struct {
    buffer_a: [16]u8 = undefined,
    buffer_b: [16]u8 = undefined,
    field_a: component.TextFieldState = undefined,
    field_b: component.TextFieldState = undefined,
    a_storage: Node = undefined,
    b_storage: Node = undefined,
    root_storage: Node = undefined,
    children: [2]*const Node = undefined,
    root: *const Node = undefined,
    engine: layout_mod.Engine = undefined,
    model: Model = undefined,

    fn init(self: *FieldsFixture, gpa: std.mem.Allocator) !void {
        self.field_a = component.TextFieldState.init(&self.buffer_a);
        self.field_b = component.TextFieldState.init(&self.buffer_b);
        const a = component.TextField.node(&self.a_storage, component.Key.init(1), component.Modifier.none.withSize(40, 20), &self.field_a, .{ .size = 7 });
        const b = component.TextField.node(&self.b_storage, component.Key.init(2), component.Modifier.none.withSize(40, 20), &self.field_b, .{ .size = 7 });
        self.children = .{ a, b };
        self.root = component.Row.node(&self.root_storage, component.Key.init(3), component.Modifier.none.withSize(100, 20), &self.children, 10, .start, .start);
        self.engine = layout_mod.Engine.init(gpa, .{});
        self.model = try self.engine.layout(self.root, Size.init(100, 20));
    }

    fn deinit(self: *FieldsFixture) void {
        self.engine.deinit();
    }
};

test "clicking a text field focuses it and places the cursor" {
    var fixture: FieldsFixture = .{};
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();

    _ = fixture.field_a.insertCodepoint('a');
    _ = fixture.field_a.insertCodepoint('b');
    _ = fixture.field_a.insertCodepoint('c');

    var state = State.empty;
    // x=7 lands in the second cell of field A (cells start at 0, 6, 12).
    const outcome = dispatch(&state, fixture.model, .{ .pointer_down = .{ .position = Point.init(7, 5), .button = .left } });

    try std.testing.expect(outcome.needs_redraw);
    try std.testing.expect(fixture.field_a.focused);
    try std.testing.expect(!fixture.field_b.focused);
    try std.testing.expectEqual(@as(usize, 1), fixture.field_a.cursor);
}

test "clicking outside a text field clears focus" {
    var fixture: FieldsFixture = .{};
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();

    var state = State.empty;
    _ = dispatch(&state, fixture.model, .{ .pointer_down = .{ .position = Point.init(7, 5), .button = .left } });
    try std.testing.expect(fixture.field_a.focused);

    // x=45 is the gap between the fields: only the row is hit, so focus drops.
    const outcome = dispatch(&state, fixture.model, .{ .pointer_down = .{ .position = Point.init(45, 5), .button = .left } });
    try std.testing.expect(outcome.needs_redraw);
    try std.testing.expect(!fixture.field_a.focused);
    try std.testing.expect(!fixture.field_b.focused);
}

test "keyboard events edit the focused text field" {
    var fixture: FieldsFixture = .{};
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();

    var state = State.empty;
    // Click at x=1 puts the cursor on cell 0.
    _ = dispatch(&state, fixture.model, .{ .pointer_down = .{ .position = Point.init(1, 5), .button = .left } });

    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .character, .codepoint = 'h' } });
    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .character, .codepoint = 'i' } });
    try std.testing.expectEqualStrings("hi", fixture.field_a.text());

    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .left } });
    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .character, .codepoint = 'X' } });
    try std.testing.expectEqualStrings("hXi", fixture.field_a.text());

    const backspace = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .backspace } });
    try std.testing.expect(backspace.needs_redraw);
    try std.testing.expectEqualStrings("hi", fixture.field_a.text());

    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .end } });
    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .space } });
    try std.testing.expectEqualStrings("hi ", fixture.field_a.text());

    // At the end of the text, Delete has nothing to do and asks for no redraw.
    const nothing = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .delete } });
    try std.testing.expect(!nothing.needs_redraw);

    // Key releases never change the text.
    _ = dispatch(&state, fixture.model, .{ .key_up = .{ .key = .character, .codepoint = 'z' } });
    try std.testing.expectEqualStrings("hi ", fixture.field_a.text());

    // The other field was never touched.
    try std.testing.expectEqual(@as(usize, 0), fixture.field_b.len);
    try std.testing.expect(!fixture.field_b.focused);
}

test "tab moves keyboard focus between text fields and wraps" {
    var fixture: FieldsFixture = .{};
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();

    var state = State.empty;

    // Nothing focused yet: Tab takes the first field.
    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .tab } });
    try std.testing.expect(fixture.field_a.focused);

    // Tab advances, wraps around, and Shift+Tab goes back.
    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .tab } });
    try std.testing.expect(fixture.field_b.focused);
    try std.testing.expect(!fixture.field_a.focused);

    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .tab } });
    try std.testing.expect(fixture.field_a.focused);

    _ = dispatch(&state, fixture.model, .{ .key_down = .{ .key = .tab, .modifiers = .{ .shift = true } } });
    try std.testing.expect(fixture.field_b.focused);
    try std.testing.expect(!fixture.field_a.focused);
}

/// A 100x50 scroll viewport over a 100x200 spacer child.
const ScrollFixture = struct {
    scroll_state: component.ScrollState = .{},
    child_storage: Node = undefined,
    scroll_storage: Node = undefined,
    root: *const Node = undefined,
    engine: layout_mod.Engine = undefined,
    model: Model = undefined,

    fn init(self: *ScrollFixture, gpa: std.mem.Allocator) !void {
        const child = component.Spacer.node(&self.child_storage, component.Key.init(1), Size.init(100, 200));
        self.root = component.Scroll.node(&self.scroll_storage, component.Key.init(2), component.Modifier.none.withSize(100, 50), &self.scroll_state, child);
        self.engine = layout_mod.Engine.init(gpa, .{});
        self.model = try self.engine.layout(self.root, Size.init(100, 50));
    }

    fn deinit(self: *ScrollFixture) void {
        self.engine.deinit();
    }
};

test "mouse wheel scrolls the content under the pointer" {
    var fixture: ScrollFixture = .{};
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();

    var state = State.empty;

    // One notch down scrolls 60 px; ten notches clamp at 150.
    const first = dispatch(&state, fixture.model, .{ .pointer_scrolled = .{ .position = Point.init(50, 25), .delta_y = 1 } });
    try std.testing.expect(first.needs_redraw);
    try std.testing.expectEqual(@as(f32, 60), fixture.scroll_state.offset);

    _ = dispatch(&state, fixture.model, .{ .pointer_scrolled = .{ .position = Point.init(50, 25), .delta_y = 10 } });
    try std.testing.expectEqual(@as(f32, 150), fixture.scroll_state.offset);

    // Wheel up goes back towards the top and not beyond it.
    _ = dispatch(&state, fixture.model, .{ .pointer_scrolled = .{ .position = Point.init(50, 25), .delta_y = -5 } });
    try std.testing.expectEqual(@as(f32, 0), fixture.scroll_state.offset);

    // Outside the viewport the wheel scrolls nothing.
    const outside = dispatch(&state, fixture.model, .{ .pointer_scrolled = .{ .position = Point.init(50, 80), .delta_y = 1 } });
    try std.testing.expect(!outside.needs_redraw);
    try std.testing.expectEqual(@as(f32, 0), fixture.scroll_state.offset);
}

test "pointer drag scrolls the content" {
    var fixture: ScrollFixture = .{};
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();

    var state = State.empty;

    // Press and drag 20 px up: the content follows the pointer, so the offset
    // grows by 20.
    _ = dispatch(&state, fixture.model, .{ .pointer_down = .{ .position = Point.init(50, 30), .button = .left } });
    try std.testing.expect(state.drag_scroll != null);
    const moved = dispatch(&state, fixture.model, .{ .pointer_moved = .{ .position = Point.init(50, 10) } });
    try std.testing.expect(moved.needs_redraw);
    try std.testing.expectEqual(@as(f32, 20), fixture.scroll_state.offset);

    // Dragging back down clamps at the top.
    _ = dispatch(&state, fixture.model, .{ .pointer_moved = .{ .position = Point.init(50, 200) } });
    try std.testing.expectEqual(@as(f32, 0), fixture.scroll_state.offset);

    // After the release the drag is over: moving no longer scrolls.
    _ = dispatch(&state, fixture.model, .{ .pointer_up = .{ .position = Point.init(50, 200), .button = .left } });
    try std.testing.expect(state.drag_scroll == null);
    _ = dispatch(&state, fixture.model, .{ .pointer_moved = .{ .position = Point.init(50, 0) } });
    try std.testing.expectEqual(@as(f32, 0), fixture.scroll_state.offset);
}

test "a drag does not swallow button clicks inside a scroll" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };
    var counter = Counter{};

    var button_storage: Node = undefined;
    const button = component.Button.node(&button_storage, component.Key.init(1), component.Modifier.none.withSize(100, 40), "OK", Counter.onClick, &counter);
    var scroll_state = component.ScrollState{};
    var scroll_storage: Node = undefined;
    const root = component.Scroll.node(&scroll_storage, component.Key.init(2), component.Modifier.none.withSize(100, 50), &scroll_state, button);

    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(root, Size.init(100, 50));

    var state = State.empty;
    _ = dispatch(&state, model, .{ .pointer_down = .{ .position = Point.init(50, 20), .button = .left } });
    _ = dispatch(&state, model, .{ .pointer_up = .{ .position = Point.init(50, 20), .button = .left } });

    try std.testing.expectEqual(@as(usize, 1), counter.calls);
    try std.testing.expect(state.drag_scroll == null);
    try std.testing.expectEqual(@as(f32, 0), scroll_state.offset);
}

test "content scrolled out of the viewport is not a pointer target" {
    // A 100x200 button inside a 100x50 scroll, scrolled down 100 px: the
    // button's border box still reaches y=100, so without clip-aware hit
    // testing a click at y=55 would land on invisible content.
    var button_storage: Node = undefined;
    const button = component.Button.node(&button_storage, component.Key.init(1), component.Modifier.none.withSize(100, 200), "OK", null, null);
    var scroll_state = component.ScrollState{ .offset = 100 };
    var scroll_storage: Node = undefined;
    const root = component.Scroll.node(&scroll_storage, component.Key.init(2), component.Modifier.none.withSize(100, 50), &scroll_state, button);

    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(root, Size.init(100, 50));

    // Inside the viewport the visible part of the button is a target.
    const hit = hitTest(model, Point.init(50, 25));
    try std.testing.expect(hit != null);
    try std.testing.expect(hit.?.node == button);

    // Below the viewport there is nothing to click.
    try std.testing.expect(hitTest(model, Point.init(50, 55)) == null);
}

test "a click reaches the pressed node even when keys repeat" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };
    var first = Counter{};
    var second = Counter{};

    // Both buttons share key 1: the click must reach exactly what was pressed.
    var first_storage: Node = undefined;
    const b1 = component.Button.node(&first_storage, component.Key.init(1), component.Modifier.none.withSize(40, 20), "A", Counter.onClick, &first);
    var second_storage: Node = undefined;
    const b2 = component.Button.node(&second_storage, component.Key.init(1), component.Modifier.none.withSize(40, 20), "B", Counter.onClick, &second);
    const children = [_]*const Node{ b1, b2 };
    var root_storage: Node = undefined;
    const root = component.Row.node(&root_storage, component.Key.init(2), .{}, &children, 10, .start, .start);

    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(root, Size.init(100, 20));

    // The second button sits at x 50-90.
    var state = State.empty;
    _ = dispatch(&state, model, .{ .pointer_down = .{ .position = Point.init(60, 10), .button = .left } });
    const outcome = dispatch(&state, model, .{ .pointer_up = .{ .position = Point.init(60, 10), .button = .left } });

    try std.testing.expect(outcome.needs_redraw);
    try std.testing.expectEqual(@as(usize, 0), first.calls);
    try std.testing.expectEqual(@as(usize, 1), second.calls);

    // The interaction summary exposes the pressed node's key.
    _ = dispatch(&state, model, .{ .pointer_down = .{ .position = Point.init(60, 10), .button = .left } });
    const summary = state.interaction();
    try std.testing.expect(summary.pressed != null);
    try std.testing.expect(component.Key.eql(summary.pressed.?, component.Key.init(1)));
}

test "a button without a key can be clicked" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };
    var counter = Counter{};

    var storage: Node = undefined;
    const button = component.Button.node(&storage, component.Key.none, component.Modifier.none.withSize(40, 20), "OK", Counter.onClick, &counter);

    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(button, Size.init(100, 40));

    var state = State.empty;
    _ = dispatch(&state, model, .{ .pointer_down = .{ .position = Point.init(10, 10), .button = .left } });
    _ = dispatch(&state, model, .{ .pointer_up = .{ .position = Point.init(10, 10), .button = .left } });

    try std.testing.expectEqual(@as(usize, 1), counter.calls);
}

// ---------------------------------------------------------------------------
// Rebuild safety: node storage is caller-owned and may be rebuilt or reused
// between events. Held pointers must be re-validated, never trusted blindly.
// ---------------------------------------------------------------------------

test "a press followed by a rebuild onto a different button does not click" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };
    var first = Counter{};
    var second = Counter{};

    var slot: Node = undefined;
    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    // Frame 1: the slot holds button A (key 1).
    const a = component.Button.node(&slot, component.Key.init(1), component.Modifier.none.withSize(40, 20), "A", Counter.onClick, &first);
    const model1 = try engine.layout(a, Size.init(100, 40));

    var state = State.empty;
    _ = dispatch(&state, model1, .{ .pointer_down = .{ .position = Point.init(10, 10), .button = .left } });

    // Frame 2: the same storage now holds button B (key 2) with its own handler.
    const b = component.Button.node(&slot, component.Key.init(2), component.Modifier.none.withSize(40, 20), "B", Counter.onClick, &second);
    const model2 = try engine.layout(b, Size.init(100, 40));

    // Releasing over the slot must not click: the pressed component is gone and
    // B never received a press of its own.
    _ = dispatch(&state, model2, .{ .pointer_up = .{ .position = Point.init(10, 10), .button = .left } });

    try std.testing.expectEqual(@as(usize, 0), first.calls);
    try std.testing.expectEqual(@as(usize, 0), second.calls);
    try std.testing.expect(state.pressed == null);
    try std.testing.expect(state.pressed_key == null);
}

test "a slot reused by another kind of component neither clicks nor scrolls" {
    const Counter = struct {
        calls: usize = 0,
        fn onClick(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
        }
    };
    var counter = Counter{};

    var slot: Node = undefined;
    var child_storage: Node = undefined;
    var scroll_state = component.ScrollState{};
    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    // Frame 1: the slot holds a scroll viewport over a tall spacer.
    const child = component.Spacer.node(&child_storage, component.Key.init(1), Size.init(100, 200));
    const scroll_node = component.Scroll.node(&slot, component.Key.init(2), component.Modifier.none.withSize(100, 50), &scroll_state, child);
    const model1 = try engine.layout(scroll_node, Size.init(100, 50));

    var state = State.empty;
    // Press on the inert spacer inside the viewport: this starts a scroll drag
    // and presses the scroll slot.
    _ = dispatch(&state, model1, .{ .pointer_down = .{ .position = Point.init(50, 30), .button = .left } });
    try std.testing.expect(state.drag_scroll != null);

    // Frame 2: the same slot now holds a button with the same key.
    const button = component.Button.node(&slot, component.Key.init(2), component.Modifier.none.withSize(100, 50), "OK", Counter.onClick, &counter);
    const model2 = try engine.layout(button, Size.init(100, 50));

    // The drag must stop instead of scrolling through the wrong node...
    _ = dispatch(&state, model2, .{ .pointer_moved = .{ .position = Point.init(50, 10) } });
    try std.testing.expect(state.drag_scroll == null);
    try std.testing.expectEqual(@as(f32, 0), scroll_state.offset);

    // ...and the release must not click the button that was never pressed.
    _ = dispatch(&state, model2, .{ .pointer_up = .{ .position = Point.init(50, 10), .button = .left } });
    try std.testing.expectEqual(@as(usize, 0), counter.calls);
}

test "the pressed summary keeps the press-time key after a rebuild" {
    var slot: Node = undefined;
    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const first = component.Button.node(&slot, component.Key.init(5), component.Modifier.none.withSize(40, 20), "A", null, null);
    const model1 = try engine.layout(first, Size.init(100, 40));

    var state = State.empty;
    _ = dispatch(&state, model1, .{ .pointer_down = .{ .position = Point.init(10, 10), .button = .left } });

    // The tree is rebuilt while the button is held: the slot now belongs to a
    // component with a different key. The summary still reports what the
    // pointer actually pressed and never reads the rebuilt node.
    const second = component.Button.node(&slot, component.Key.init(9), component.Modifier.none.withSize(40, 20), "B", null, null);
    _ = try engine.layout(second, Size.init(100, 40));

    const summary = state.interaction();
    try std.testing.expect(summary.pressed != null);
    try std.testing.expect(component.Key.eql(summary.pressed.?, component.Key.init(5)));
}

test "a scroll drag is cancelled when the scrolled node disappears" {
    var child_storage: Node = undefined;
    var slot: Node = undefined;
    var scroll_state = component.ScrollState{};
    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const child = component.Spacer.node(&child_storage, component.Key.init(1), Size.init(100, 200));
    const scroll_node = component.Scroll.node(&slot, component.Key.init(2), component.Modifier.none.withSize(100, 50), &scroll_state, child);
    const model1 = try engine.layout(scroll_node, Size.init(100, 50));

    var state = State.empty;
    _ = dispatch(&state, model1, .{ .pointer_down = .{ .position = Point.init(50, 30), .button = .left } });
    try std.testing.expect(state.drag_scroll != null);

    // The scroll node is gone from the next frame entirely.
    var other_storage: Node = undefined;
    const other = component.Spacer.node(&other_storage, component.Key.init(3), Size.init(100, 50));
    const model2 = try engine.layout(other, Size.init(100, 50));

    _ = dispatch(&state, model2, .{ .pointer_moved = .{ .position = Point.init(50, 10) } });
    try std.testing.expect(state.drag_scroll == null);
    try std.testing.expectEqual(@as(f32, 0), scroll_state.offset);
}

test "a scroll drag does not move a different scroll state when the slot is reused" {
    var child_a: Node = undefined;
    var child_b: Node = undefined;
    var slot: Node = undefined;
    var state_a = component.ScrollState{};
    var state_b = component.ScrollState{};
    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    // Frame 1: the slot is a scroll node borrowing state_a.
    const a_child = component.Spacer.node(&child_a, component.Key.init(1), Size.init(100, 200));
    const a_node = component.Scroll.node(&slot, component.Key.init(2), component.Modifier.none.withSize(100, 50), &state_a, a_child);
    const model1 = try engine.layout(a_node, Size.init(100, 50));

    var state = State.empty;
    _ = dispatch(&state, model1, .{ .pointer_down = .{ .position = Point.init(50, 30), .button = .left } });
    try std.testing.expect(state.drag_scroll != null);

    // Frame 2: the same slot, key and kind, but a different borrowed state.
    const b_child = component.Spacer.node(&child_b, component.Key.init(1), Size.init(100, 200));
    const b_node = component.Scroll.node(&slot, component.Key.init(2), component.Modifier.none.withSize(100, 50), &state_b, b_child);
    const model2 = try engine.layout(b_node, Size.init(100, 50));

    // The drag captured state_a; scrolling either state would be wrong.
    _ = dispatch(&state, model2, .{ .pointer_moved = .{ .position = Point.init(50, 10) } });
    try std.testing.expect(state.drag_scroll == null);
    try std.testing.expectEqual(@as(f32, 0), state_a.offset);
    try std.testing.expectEqual(@as(f32, 0), state_b.offset);
}

test "a scroll drag survives an ordinary frame rebuild" {
    var child_storage: Node = undefined;
    var slot: Node = undefined;
    var scroll_state = component.ScrollState{};
    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const child = component.Spacer.node(&child_storage, component.Key.init(1), Size.init(100, 200));
    const scroll_node = component.Scroll.node(&slot, component.Key.init(2), component.Modifier.none.withSize(100, 50), &scroll_state, child);
    const model1 = try engine.layout(scroll_node, Size.init(100, 50));

    var state = State.empty;
    _ = dispatch(&state, model1, .{ .pointer_down = .{ .position = Point.init(50, 30), .button = .left } });

    // The application rebuilds the same component into the same storage (one
    // frame per event). The drag re-locates the node in the new model and
    // continues against the same borrowed state.
    const rebuilt_child = component.Spacer.node(&child_storage, component.Key.init(1), Size.init(100, 200));
    const rebuilt = component.Scroll.node(&slot, component.Key.init(2), component.Modifier.none.withSize(100, 50), &scroll_state, rebuilt_child);
    const model2 = try engine.layout(rebuilt, Size.init(100, 50));

    const moved = dispatch(&state, model2, .{ .pointer_moved = .{ .position = Point.init(50, 10) } });
    try std.testing.expect(moved.needs_redraw);
    try std.testing.expectEqual(@as(f32, 20), scroll_state.offset);
    try std.testing.expect(state.drag_scroll != null);
}


test "hovering an unkeyed button records its address and asks for a redraw" {
    var storage: Node = undefined;
    const button = component.Button.node(&storage, component.Key.none, component.Modifier.none.withSize(40, 20), "OK", null, null);

    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const model = try engine.layout(button, Size.init(100, 40));

    var state = State.empty;
    const center = Point.init(20, 10);

    // Nothing hovered yet: entering the button has to request a redraw even
    // though neither node has a key to compare.
    const enter = dispatch(&state, model, .{ .pointer_moved = .{ .position = center } });
    try std.testing.expect(enter.needs_redraw);
    try std.testing.expect(state.hovered_node == button);

    const summary = state.interaction();
    try std.testing.expect(summary.hovered_node == button);
    // The hovered key is the key of the node that was hit, and a node built
    // without one has `Key.none` — which is not the same thing as an absent
    // key. Dispatch stores whatever key the node carried, so the optional is
    // present and holds the none key. `isHovered` checks the node's own key
    // first and falls back to the address, so both representations agree. The
    // previous version of this test expected `null` here and was wrong about
    // what the summary contains.
    try std.testing.expect(summary.hovered != null);
    try std.testing.expect(summary.hovered.?.isNone());

    // Staying on the same node changes nothing.
    const stay = dispatch(&state, model, .{ .pointer_moved = .{ .position = center } });
    try std.testing.expect(!stay.needs_redraw);

    // Leaving it does.
    const leave = dispatch(&state, model, .{ .pointer_moved = .{ .position = Point.init(90, 35) } });
    try std.testing.expect(leave.needs_redraw);
    try std.testing.expect(state.hovered_node == null);
}
test "dispatchIfCurrent refuses a model from an earlier frame" {
    var storage: Node = undefined;
    const button = component.Button.node(&storage, component.Key.init(1), component.Modifier.none.withSize(20, 20), "OK", null, null);

    var engine = layout_mod.Engine.init(std.testing.allocator, .{});
    defer engine.deinit();

    const first = try engine.layout(button, Size.init(40, 40));
    const second = try engine.layout(button, Size.init(40, 40));

    var state = State.empty;
    const position = Point.init(10, 10);

    // The current model dispatches normally.
    const ok = dispatchIfCurrent(&state, second, engine.generation, .{ .pointer_moved = .{ .position = position } });
    try std.testing.expect(!ok.stale_model);
    try std.testing.expect(ok.outcome.needs_redraw);

    // The earlier one is refused before anything touches it.
    const stale = dispatchIfCurrent(&state, first, engine.generation, .{ .pointer_down = .{ .position = position, .button = .left } });
    try std.testing.expect(stale.stale_model);
    try std.testing.expect(!stale.outcome.needs_redraw);
    try std.testing.expect(state.pressed == null);

    // A model that never came from an engine is refused too.
    const never = dispatchIfCurrent(&state, .{ .items = &.{}, .size = Size.zero, .generation = 0 }, engine.generation, .{ .close_requested = {} });
    try std.testing.expect(never.stale_model);
    try std.testing.expect(!never.outcome.should_close);
}
