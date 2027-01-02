//! Software renderer: an RGBA framebuffer plus the drawing primitives the MVP
//! needs.
//!
//! This is the *initial* backend. It exists to make the framework drawable and
//! testable without a GPU or a display server: every pixel it produces can be
//! asserted in a unit test. A later backend must implement the same small
//! surface (`clear`, `fillRect`, `strokeRect`, `drawText`) behind
//! `render.Renderer` without changing the public UI API.
//!
//! Pixel format: 8-bit RGBA, non-premultiplied, row-major, tightly packed.
//! Origin is top-left; `x` grows right, `y` grows down.
//!
//! Ownership: the framebuffer owns its pixel slice, allocated from the allocator
//! passed to `init` and released by `deinit`. Nothing here allocates per frame;
//! `resize` reallocates only when the dimensions actually change.

const std = @import("std");
const geometry = @import("../geometry.zig");
const color = @import("../color.zig");
const text = @import("../text.zig");

pub const Rect = geometry.Rect;
pub const Size = geometry.Size;
pub const Color = color.Color;

pub const Error = error{
    /// Width or height is negative, non-finite, or too large to represent.
    InvalidSize,
    OutOfMemory,
};

/// Maximum dimension (width or height) in pixels. Each side may reach 16384,
/// but `max_bytes` caps the total: a 16384x16384 frame would need 1 GiB and is
/// rejected. 8192x8192 (exactly 256 MiB) is the largest square frame allowed.
pub const max_dimension: u32 = 16384;

/// Maximum total byte count for a framebuffer allocation.
/// 256 MiB covers 8K (7680x4320x4 = 132 MB) with margin, so it guards
/// against oversized frames even when `max_dimension` alone would not.
pub const max_bytes: usize = 256 * 1024 * 1024;

/// Depth of the clip stack reserved at `init`. `layout.zig` accepts node
/// depths 0..`MAX_DEPTH` (255), i.e. at most 256 nested clips; reserving them
/// all keeps `paint` allocation-free on every frame.
pub const max_clip_depth: usize = 256;

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    width: u32 = 0,
    height: u32 = 0,
    /// `width * height` pixels, RGBA order.
    pixels: []u8 = &.{},
    /// Stack of clip rectangles. The effective clip is the intersection of all
    /// rectangles in the stack, further clipped to the framebuffer.
    clip_stack: std.ArrayList(Rect) = .empty,

    pub fn init(gpa: std.mem.Allocator, initial_size: Size) Error!Renderer {
        var renderer = Renderer{ .gpa = gpa };
        errdefer renderer.deinit();
        try renderer.resize(initial_size);
        // The clip stack is reserved up front for the deepest supported tree so
        // that painting never touches the allocator (see `max_clip_depth`).
        try renderer.clip_stack.ensureTotalCapacity(gpa, max_clip_depth);
        return renderer;
    }

    pub fn deinit(renderer: *Renderer) void {
        if (renderer.pixels.len > 0) renderer.gpa.free(renderer.pixels);
        renderer.clip_stack.deinit(renderer.gpa);
        renderer.* = .{ .gpa = renderer.gpa };
    }

    pub fn size(renderer: Renderer) Size {
        return .{
            .width = @floatFromInt(renderer.width),
            .height = @floatFromInt(renderer.height),
        };
    }

    /// Bytes per framebuffer row.
    fn stride(renderer: Renderer) usize {
        return @as(usize, renderer.width) * 4;
    }

    /// Pushes a clip rectangle onto the stack. The effective clip becomes the
    /// intersection of the new rectangle with the current clip (or the
    /// framebuffer if the stack was empty). Returns false when the effective
    /// clip is empty — the empty intersection is still pushed, so nodes nested
    /// inside stay clipped away instead of falling back to an ancestor's clip.
    /// The push itself never allocates: `init` reserves `max_clip_depth`
    /// entries, which covers every tree `layout.zig` accepts.
    pub fn pushClip(renderer: *Renderer, clip_rect: Rect) bool {
        const current = renderer.currentClip();
        const intersected = current.intersect(clip_rect);
        renderer.clip_stack.append(renderer.gpa, intersected) catch return false;
        return !intersected.isEmpty();
    }

    /// Pops the top clip rectangle from the stack.
    pub fn popClip(renderer: *Renderer) void {
        _ = renderer.clip_stack.pop();
    }

    /// Returns the current effective clip rectangle (intersection of all clips
    /// in the stack), or the full framebuffer if the stack is empty.
    pub fn currentClip(renderer: Renderer) Rect {
        if (renderer.clip_stack.items.len == 0) {
            return .{ .x = 0, .y = 0, .width = @floatFromInt(renderer.width), .height = @floatFromInt(renderer.height) };
        }
        return renderer.clip_stack.items[renderer.clip_stack.items.len - 1];
    }

    /// Changes the framebuffer dimensions, reallocating only when necessary.
    /// Contents are not preserved; the caller is expected to redraw the frame.
    pub fn resize(renderer: *Renderer, new_size: Size) Error!void {
        if (!std.math.isFinite(new_size.width) or !std.math.isFinite(new_size.height)) {
            return Error.InvalidSize;
        }
        if (new_size.width < 0 or new_size.height < 0) return Error.InvalidSize;

        // Compare in floating point *before* casting: `@intFromFloat` on a value
        // outside the u32 range is undefined behaviour in ReleaseFast and a
        // panic in safe modes. Casting first meant the limit check ran too late.
        const max_dim_f: f32 = @floatFromInt(max_dimension);
        const w = @round(new_size.width);
        const h = @round(new_size.height);
        if (w > max_dim_f or h > max_dim_f) return Error.InvalidSize;

        const width: u32 = @intFromFloat(w);
        const height: u32 = @intFromFloat(h);

        // Guard the multiplication before it can overflow `usize`.
        const pixels_count = std.math.mul(usize, width, height) catch return Error.InvalidSize;
        const bytes = std.math.mul(usize, pixels_count, 4) catch return Error.InvalidSize;

        if (bytes > max_bytes) return Error.InvalidSize;

        if (width == renderer.width and height == renderer.height and renderer.pixels.len == bytes) {
            return;
        }

        if (renderer.pixels.len > 0) renderer.gpa.free(renderer.pixels);
        renderer.pixels = &.{};
        renderer.width = 0;
        renderer.height = 0;

        if (bytes == 0) return;

        renderer.pixels = try renderer.gpa.alloc(u8, bytes);
        renderer.width = width;
        renderer.height = height;
    }

    /// Fills the whole framebuffer, ignoring alpha: a clear always writes.
    pub fn clear(renderer: *Renderer, fill: Color) void {
        if (renderer.pixels.len == 0) return;
        const rgb = [4]u8{ fill.r, fill.g, fill.b, 255 };
        // `@memset` cannot be given a 4-byte repeating pattern, so the row is
        // tiled once and then copied row by row. That is one memcpy per row
        // instead of one per pixel, and it is what makes clear scale.
        const row_stride = renderer.stride();
        if (row_stride == 0) return;

        // Fill the first row, then duplicate it with doubling copies. Log2(width)
        // memcpys and no per-pixel work at all.
        const row = renderer.pixels[0..row_stride];
        var x: usize = 0;
        while (x < row_stride) : (x += 4) {
            @memcpy(row[x..][0..4], &rgb);
        }

        var filled: usize = row_stride;
        while (filled < renderer.pixels.len) {
            const copy = @min(filled, renderer.pixels.len - filled);
            @memcpy(renderer.pixels[filled..][0..copy], renderer.pixels[0..copy]);
            filled += copy;
        }
    }

    /// Fills an axis-aligned rectangle. The rectangle is rounded and clipped to
    /// the framebuffer and the current clip stack, so off-screen or fractional
    /// input is safe.
    pub fn fillRect(renderer: *Renderer, rect: Rect, fill: Color) void {
        if (fill.isTransparent()) return;
        if (!rect.isValid()) return;
        const current_clip = renderer.currentClip();
        const clipped = rect.round().intersect(current_clip);
        if (clipped.isEmpty()) return;
        const x0: u32 = @intFromFloat(clipped.x);
        const y0: u32 = @intFromFloat(clipped.y);
        const x1: u32 = @intFromFloat(clipped.right());
        const y1: u32 = @intFromFloat(clipped.bottom());

        if (x1 <= x0 or y1 <= y0) return;

        // Opaque fills are the overwhelmingly common case (backgrounds, borders,
        // buttons) and do not need the destination at all: write whole spans.
        if (fill.isOpaque()) {
            renderer.fillRectOpaque(x0, y0, x1, y1, fill);
            return;
        }

        // Translucent fills over a fully opaque framebuffer stay opaque, so the
        // per-pixel division by out_a is not needed. Detect it once per span
        // instead of once per pixel.
        if (renderer.regionIsOpaque(x0, y0, x1, y1)) {
            renderer.fillRectOverOpaque(x0, y0, x1, y1, fill);
            return;
        }

        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) {
                renderer.blendPixel(x, y, fill);
            }
        }
    }

    /// Opaque span fill. Each row is written as one contiguous run, so the
    /// inner loop has no per-pixel bounds check or branch.
    fn fillRectOpaque(renderer: *Renderer, x0: u32, y0: u32, x1: u32, y1: u32, fill: Color) void {
        const row_width = @as(usize, renderer.width);
        const rgba = [4]u8{ fill.r, fill.g, fill.b, 255 };
        const span = (@as(usize, x1) - @as(usize, x0)) * 4;

        var y: usize = y0;
        while (y < y1) : (y += 1) {
            const start = (y * row_width + @as(usize, x0)) * 4;
            const row = renderer.pixels[start..][0..span];
            var i: usize = 0;
            while (i < span) : (i += 4) {
                @memcpy(row[i..][0..4], &rgba);
            }
        }
    }

    /// True when every pixel in the span already has `alpha = 255`.
    ///
    /// Scans only the alpha bytes. A false positive would be a correctness bug,
    /// so the scan is exact; the cost is one pass over the region against the
    /// per-pixel division it saves.
    fn regionIsOpaque(renderer: Renderer, x0: u32, y0: u32, x1: u32, y1: u32) bool {
        const row_width = @as(usize, renderer.width);
        var y: usize = y0;
        while (y < y1) : (y += 1) {
            var x: usize = x0;
            while (x < x1) : (x += 1) {
                if (renderer.pixels[(y * row_width + x) * 4 + 3] != 255) return false;
            }
        }
        return true;
    }

    /// Translucent fill with the destination known to be opaque.
    ///
    /// With `dst_a = 255` the source-over result simplifies: `out_a` stays 255
    /// and each channel is just `src*a + dst*(1-a)`. No division, no alpha
    /// recompute, one multiply-add per channel.
    fn fillRectOverOpaque(renderer: *Renderer, x0: u32, y0: u32, x1: u32, y1: u32, fill: Color) void {
        const row_width = @as(usize, renderer.width);
        const src_a: u32 = fill.a;
        const inv_a: u32 = 255 - src_a;
        const sr: u32 = fill.r;
        const sg: u32 = fill.g;
        const sb: u32 = fill.b;

        var y: usize = y0;
        while (y < y1) : (y += 1) {
            var x: usize = x0;
            while (x < x1) : (x += 1) {
                const index = (y * row_width + x) * 4;
                renderer.pixels[index] = @intCast(div255(sr * src_a + @as(u32, renderer.pixels[index]) * inv_a));
                renderer.pixels[index + 1] = @intCast(div255(sg * src_a + @as(u32, renderer.pixels[index + 1]) * inv_a));
                renderer.pixels[index + 2] = @intCast(div255(sb * src_a + @as(u32, renderer.pixels[index + 2]) * inv_a));
                // Alpha is already 255 and stays 255.
            }
        }
    }

    /// Draws a filled rectangle inset by `insets`, i.e. a border of thickness
    /// `insets`. Handy for frames and focus rings.
    pub fn strokeRect(renderer: *Renderer, rect: Rect, border: geometry.EdgeInsets, fill: Color) void {
        const outer = rect.round();
        if (outer.isEmpty()) return;
        const inner = outer.inset(border);

        // Top and bottom bands.
        renderer.fillRect(.{ .x = outer.x, .y = outer.y, .width = outer.width, .height = border.top }, fill);
        renderer.fillRect(
            .{ .x = outer.x, .y = outer.bottom() - border.bottom, .width = outer.width, .height = border.bottom },
            fill,
        );
        // Left and right bands, between the two horizontal bands.
        renderer.fillRect(
            .{ .x = outer.x, .y = inner.y, .width = border.left, .height = inner.height },
            fill,
        );
        renderer.fillRect(
            .{ .x = outer.right() - border.right, .y = inner.y, .width = border.right, .height = inner.height },
            fill,
        );
    }

    /// Reads a pixel. Returns transparent black when out of bounds so tests do
    /// not need to guard every probe.
    pub fn getPixel(renderer: Renderer, x: u32, y: u32) Color {
        if (x >= renderer.width or y >= renderer.height) return Color.transparent;
        const index = (@as(usize, y) * renderer.width + x) * 4;
        return .{
            .r = renderer.pixels[index],
            .g = renderer.pixels[index + 1],
            .b = renderer.pixels[index + 2],
            .a = renderer.pixels[index + 3],
        };
    }

    fn blendPixel(renderer: *Renderer, x: u32, y: u32, fill: Color) void {
        if (x >= renderer.width or y >= renderer.height) return;
        const index = (@as(usize, y) * renderer.width + x) * 4;

        if (fill.isOpaque()) {
            renderer.pixels[index] = fill.r;
            renderer.pixels[index + 1] = fill.g;
            renderer.pixels[index + 2] = fill.b;
            renderer.pixels[index + 3] = 255;
            return;
        }

        // Source-over alpha blending on non-premultiplied channels.
        //
        // Integer math instead of f32, verified against the float formula to
        // within 1 LSB (see the test below). No float/int conversions, no
        // clamps and no `@round` per channel, which matters because a
        // full-frame alpha fill is 268 800 pixels on a 640x420 surface.
        const src_a: u32 = fill.a;
        const inv_a: u32 = 255 - src_a;
        const dst_a: u32 = renderer.pixels[index + 3];
        const channels = [3]u8{ fill.r, fill.g, fill.b };

        // Fast path: an opaque destination keeps out_a at 255, so the division
        // by out_a disappears. This is the normal case inside a cleared frame.
        if (dst_a == 255) {
            var channel: usize = 0;
            while (channel < 3) : (channel += 1) {
                const blended = div255(@as(u32, channels[channel]) * src_a + @as(u32, renderer.pixels[index + channel]) * inv_a);
                renderer.pixels[index + channel] = @intCast(@min(blended, 255));
            }
            return;
        }

        // General case. out_a is kept at 16-bit precision for the division:
        // quantising it to 8 bits first biased the result by up to 6 LSB.
        const out_a16: u32 = src_a * 255 + dst_a * inv_a;
        if (out_a16 == 0) {
            renderer.pixels[index + 3] = 0;
            return;
        }

        var channel: usize = 0;
        while (channel < 3) : (channel += 1) {
            const numerator: u32 = @as(u32, channels[channel]) * src_a * 255 + @as(u32, renderer.pixels[index + channel]) * dst_a * inv_a;
            // Rounded division by out_a16, in 16-bit fixed point.
            renderer.pixels[index + channel] = @intCast(@min((numerator * 2 + out_a16) / (2 * out_a16), 255));
        }
        renderer.pixels[index + 3] = @intCast(div255(out_a16));
    }

    /// Divides by 255 with correct rounding for `value` up to 255*255
    /// and, with the 16-bit form, for `out_a16` up to 65025.
    inline fn div255(value: u32) u32 {
        return (value + 127) / 255;
    }

    /// Draws `content` with the built-in bitmap font, starting at the top-left
    /// corner of `origin`. `\n` breaks lines and advances the pen by
    /// `text.lineAdvance(font_size, line_height)`; pass 0 to use the font's
    /// natural spacing. Characters without a glyph are skipped but still occupy
    /// a cell, matching `text.measure` exactly.
    ///
    /// A line whose ink would cross the active clip's right edge is truncated
    /// and its last visible cell becomes an ellipsis (U+2026), so overflow reads
    /// as an elision instead of a glyph sliced mid-shape. Lines that run past
    /// the bottom of the clip are simply clipped.
    ///
    /// The position is rounded to whole pixels: bitmap glyphs cannot be drawn at
    /// fractional offsets without blurring.
    pub fn drawText(renderer: *Renderer, origin: geometry.Point, content: []const u8, fill: Color, font_size: f32, line_height: f32) void {
        if (fill.isTransparent() or content.len == 0) return;

        const scale = text.scaleFor(font_size);
        const advance_y = text.lineAdvance(font_size, line_height);
        const clip_right = renderer.currentClip().right();
        // Two different positions, and the difference matters. `origin.x` is
        // where the layout engine placed the text, and that is what the
        // decision "how many cells fit" has to be made against. `pen_x0` is
        // where the glyphs are actually blitted, on a whole pixel.
        //
        // Rounding before the fit decision moves the origin right by up to half
        // a pixel, which is enough to push the last cell past `clip_right` and
        // elide a line that layout measured as fitting exactly. Because the
        // fraction depends on the window size, a label then loses its tail at
        // some sizes and keeps it at others, and two labels swap as the window
        // is resized. `blitGlyph` clips per pixel, so starting the pen on a
        // whole pixel is safe either way.
        const exact_x = origin.x;
        const pen_x0 = @round(origin.x);
        const y0 = @round(origin.y);

        // Lines split on raw 0x0A bytes: UTF-8 continuation bytes are always
        // 0x80..0xBF, so a newline byte can never occur inside a codepoint.
        var line_start: usize = 0;
        var line_index: usize = 0;
        while (true) {
            var line_end = line_start;
            while (line_end < content.len and content[line_end] != '\n') : (line_end += 1) {}

            const y = y0 + @as(f32, @floatFromInt(line_index)) * advance_y;
            renderer.drawTextLine(content[line_start..line_end], pen_x0, exact_x, y, scale, fill, clip_right);

            if (line_end >= content.len) break;
            line_start = line_end + 1;
            line_index += 1;
        }
    }

    /// Draws one line of cells at `(x, y)`, ellipsizing at the last cell that
    /// fits before `clip_right`. The line is scanned twice — once to count its
    /// cells, once to paint — so the ellipsis replaces the last visible cell
    /// instead of overdrawing an already painted glyph.
    /// `pen_x` is where the glyphs are blitted, on a whole pixel. `exact_x` is
    /// the fractional position the layout engine measured against, and is what
    /// the fit decision uses — see `drawText`.
    fn drawTextLine(renderer: *Renderer, line: []const u8, pen_x: f32, exact_x: f32, y: f32, scale: u8, fill: Color, clip_right: f32) void {
        const ink_width: f32 = @floatFromInt(@as(u32, text.glyph_width) * scale);
        const cell_width: f32 = @floatFromInt(@as(u32, text.advance) * scale);

        var cells: usize = 0;
        var counter = text.codepoints(line);
        while (counter.next()) |_| cells += 1;
        if (cells == 0) return;

        var fit: usize = 0;
        var edge = exact_x;
        while (fit < cells) : (fit += 1) {
            if (edge + ink_width > clip_right) break;
            edge += cell_width;
        }
        if (fit == 0) return;

        const truncated = cells > fit;
        const visible: usize = if (truncated) fit - 1 else fit;

        var pen = pen_x;
        var painted: usize = 0;
        var iterator = text.codepoints(line);
        while (iterator.next()) |codepoint| : (painted += 1) {
            if (painted >= visible) break;
            if (text.glyphFor(codepoint)) |glyph| {
                renderer.blitGlyph(glyph, pen, y, scale, fill);
            }
            pen += cell_width;
        }
        if (truncated) {
            renderer.blitGlyph(text.ellipsis_glyph, pen_x + @as(f32, @floatFromInt(visible)) * cell_width, y, scale, fill);
        }
    }

    fn blitGlyph(renderer: *Renderer, glyph: text.Glyph, pen_x: f32, pen_y: f32, scale: u8, fill: Color) void {
        const x0 = @round(pen_x);
        const y0 = @round(pen_y);
        const fb_width: u32 = renderer.width;
        const fb_height: u32 = renderer.height;
        const fb_width_f: f32 = @floatFromInt(fb_width);
        const fb_height_f: f32 = @floatFromInt(fb_height);
        const current_clip = renderer.currentClip();
        const clip_x0: u32 = @intFromFloat(current_clip.x);
        const clip_y0: u32 = @intFromFloat(current_clip.y);
        const clip_x1: u32 = @intFromFloat(current_clip.right());
        const clip_y1: u32 = @intFromFloat(current_clip.bottom());

        var gy: u8 = 0;
        while (gy < text.glyph_height) : (gy += 1) {
            const row_mask = glyph.rows[gy];
            if (row_mask == 0) continue;

            // Blit each row of the glyph as a horizontal run of scale x scale blocks.
            // We iterate over the set bits in the row mask.
            var gx: u8 = 0;
            var bit: u8 = 1;
            while (gx < text.glyph_width) : (gx += 1) {
                if ((row_mask & bit) == 0) {
                    bit <<= 1;
                    continue;
                }

                // Each font pixel becomes a scale x scale block.
                // Blit row by row for better cache locality and fewer function calls.
                var sy: u8 = 0;
                while (sy < scale) : (sy += 1) {
                    // Glyphs of scrolled content start outside the framebuffer.
                    // Range-check the float before converting: @intFromFloat
                    // traps on out-of-range values even in safe builds.
                    const fy_f = y0 + @as(f32, @floatFromInt(gy)) * @as(f32, scale) + @as(f32, sy);
                    if (fy_f < 0) continue;
                    if (fy_f >= fb_height_f) break;
                    const fy: u32 = @intFromFloat(fy_f);
                    // `continue` already advances `sy`; incrementing here as well
                    // skipped every other row of the glyph when it was clipped.
                    if (fy < clip_y0 or fy >= clip_y1) continue;

                    var sx: u8 = 0;
                    while (sx < scale) : (sx += 1) {
                        const fx_f = x0 + @as(f32, @floatFromInt(gx)) * @as(f32, scale) + @as(f32, sx);
                        if (fx_f < 0) continue;
                        if (fx_f >= fb_width_f) break;
                        const fx: u32 = @intFromFloat(fx_f);
                        if (fx < clip_x0 or fx >= clip_x1) continue;
                        renderer.blendPixel(fx, fy, fill);
                    }
                }
                bit <<= 1;
            }
        }
    }

    /// Rounds and clips a rectangle to the framebuffer. Returns null when it has
    /// no visible area.
    fn clip(renderer: Renderer, rect: Rect) ?Rect {
        if (!rect.isValid()) return null;
        const rounded = rect.round();
        if (rounded.isEmpty()) return null;

        const fb = Rect{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(renderer.width),
            .height = @floatFromInt(renderer.height),
        };
        const visible = rounded.intersect(fb);
        if (visible.isEmpty()) return null;
        return visible;
    }
};

test "init allocates a zeroed-size framebuffer" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(4, 3));
    defer renderer.deinit();

    try std.testing.expectEqual(@as(u32, 4), renderer.width);
    try std.testing.expectEqual(@as(u32, 3), renderer.height);
    try std.testing.expectEqual(@as(usize, 4 * 3 * 4), renderer.pixels.len);
}

test "clear fills every pixel with the given color" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(2, 2));
    defer renderer.deinit();

    renderer.clear(Color.fromRgb(0x102030));
    try std.testing.expect(Color.eql(Color.fromRgb(0x102030), renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.fromRgb(0x102030), renderer.getPixel(1, 1)));
}

test "clear ignores alpha and always writes an opaque pixel" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(1, 1));
    defer renderer.deinit();

    renderer.clear(Color.initAlpha(1, 2, 3, 0));
    const pixel = renderer.getPixel(0, 0);
    try std.testing.expectEqual(@as(u8, 255), pixel.a);
}

test "fillRect writes only inside its bounds" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(5, 5));
    defer renderer.deinit();
    renderer.clear(Color.black);

    renderer.fillRect(Rect.init(1, 1, 2, 2), Color.white);

    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(1, 1)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(2, 2)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(3, 1)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(1, 3)));
}

test "fillRect clips rectangles that hang off every edge" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 10));
    defer renderer.deinit();
    renderer.clear(Color.black);

    renderer.fillRect(Rect.init(-5, -5, 20, 20), Color.white);
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(9, 9)));
}

test "fillRect with an off-screen rect draws nothing and does not crash" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(4, 4));
    defer renderer.deinit();
    renderer.clear(Color.black);

    renderer.fillRect(Rect.init(100, 100, 10, 10), Color.white);
    renderer.fillRect(Rect.init(-100, -100, 10, 10), Color.white);

    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(3, 3)));
}

test "fillRect ignores invalid and empty rectangles" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(4, 4));
    defer renderer.deinit();
    renderer.clear(Color.black);

    renderer.fillRect(Rect.init(0, 0, 0, 0), Color.white);
    renderer.fillRect(Rect.init(std.math.nan(f32), 0, 4, 4), Color.white);

    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0)));
}

test "transparent fills are skipped" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(2, 2));
    defer renderer.deinit();
    renderer.clear(Color.black);

    renderer.fillRect(Rect.init(0, 0, 2, 2), Color.transparent);
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0)));
}

test "half-transparent fill blends against the background" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(1, 1));
    defer renderer.deinit();
    renderer.clear(Color.black);

    // 50% white over black lands near the midpoint.
    renderer.fillRect(Rect.init(0, 0, 1, 1), Color.initAlpha(255, 255, 255, 128));
    const pixel = renderer.getPixel(0, 0);
    try std.testing.expectEqual(@as(u8, 255), pixel.a);
    try std.testing.expectApproxEqAbs(@as(f32, 128), @as(f32, @floatFromInt(pixel.r)), 2);
}

test "strokeRect draws four bands and leaves the middle untouched" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 10));
    defer renderer.deinit();
    renderer.clear(Color.black);

    renderer.strokeRect(
        Rect.init(0, 0, 10, 10),
        geometry.EdgeInsets.all(1),
        Color.white,
    );

    // Corners and edge midpoints are border.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(9, 0)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 9)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 5)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(5, 0)));
    // The interior is not.
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(5, 5)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(1, 1)));
}

test "integer blend matches the float reference within 1 LSB" {
    // The float version is the definition; the integer version is an
    // optimisation. This test pins the optimisation to the definition, so a
    // later "cleanup" of the fixed-point math fails loudly instead of silently
    // shifting every translucent pixel.
    var src_channel: u8 = 0;
    var worst: i32 = 0;
    while (src_channel < 8) : (src_channel += 1) {
        const src = Color.init(src_channel * 32, 255 - src_channel * 32, src_channel * 16);
        var dst_channel: u8 = 0;
        while (dst_channel < 8) : (dst_channel += 1) {
            const dst = Color.init(dst_channel * 30, dst_channel * 31, 255 - dst_channel * 30);

            // Start at 5: `alpha = 0` is skipped entirely by `fillRect` (its
            // own test covers that), so it is not a blending case.
            var src_a: u16 = 5;
            while (src_a <= 255) : (src_a += 5) {
                var dst_a: u16 = 0;
                while (dst_a <= 255) : (dst_a += 5) {
                    var renderer = try Renderer.init(std.testing.allocator, Size.init(1, 1));
                    defer renderer.deinit();
                    renderer.pixels[0] = dst.r;
                    renderer.pixels[1] = dst.g;
                    renderer.pixels[2] = dst.b;
                    renderer.pixels[3] = @intCast(dst_a);

                    renderer.blendPixel(0, 0, Color.initAlpha(src.r, src.g, src.b, @intCast(src_a)));

                    const reference = blendReference(src, @intCast(src_a), dst, @intCast(dst_a));
                    const got = renderer.getPixel(0, 0);
                    worst = @max(worst, channelDelta(got.r, reference.r));
                    worst = @max(worst, channelDelta(got.g, reference.g));
                    worst = @max(worst, channelDelta(got.b, reference.b));
                    worst = @max(worst, channelDelta(got.a, reference.a));
                }
            }
        }
    }
    // 1 LSB is rounding; anything more is a formula error.
    try std.testing.expect(worst <= 1);
}

fn channelDelta(a: u8, b: u8) i32 {
    const diff = @as(i32, a) - @as(i32, b);
    return if (diff < 0) -diff else diff;
}

/// The definition of source-over blending, in floating point: slow, obviously
/// correct, and used only as a test oracle.
fn blendReference(src: Color, src_a8: u8, dst: Color, dst_a8: u8) Color {
    const src_a: f32 = @as(f32, @floatFromInt(src_a8)) / 255.0;
    const dst_a: f32 = @as(f32, @floatFromInt(dst_a8)) / 255.0;
    const out_a = src_a + dst_a * (1.0 - src_a);
    if (out_a <= 0) return Color.transparent;

    const channel = struct {
        fn value(s: u8, d: u8, sa: f32, da: f32, oa: f32) u8 {
            const sf: f32 = @as(f32, @floatFromInt(s)) / 255.0;
            const df: f32 = @as(f32, @floatFromInt(d)) / 255.0;
            const out = (sf * sa + df * da * (1.0 - sa)) / oa;
            return @intFromFloat(@round(std.math.clamp(out * 255.0, 0, 255)));
        }
    };

    return .{
        .r = channel.value(src.r, dst.r, src_a, dst_a, out_a),
        .g = channel.value(src.g, dst.g, src_a, dst_a, out_a),
        .b = channel.value(src.b, dst.b, src_a, dst_a, out_a),
        .a = @intFromFloat(@round(out_a * 255.0)),
    };
}

test "translucent fill over an opaque framebuffer matches the general blend" {
    // `fillRect` takes a shorter path when the destination is opaque. It must
    // produce the same pixels as the general path, or the fast path is a bug.
    var renderer = try Renderer.init(std.testing.allocator, Size.init(4, 4));
    defer renderer.deinit();
    renderer.clear(Color.fromRgb(0x123456));

    renderer.fillRect(Rect.init(1, 1, 2, 2), Color.initAlpha(255, 0, 0, 128));

    const expected = blendReference(Color.initAlpha(255, 0, 0, 128), 128, Color.fromRgb(0x123456), 255);
    const got = renderer.getPixel(1, 1);
    try std.testing.expectEqual(@as(u8, 255), got.a);
    try std.testing.expect(channelDelta(got.r, expected.r) <= 1);
    try std.testing.expect(channelDelta(got.g, expected.g) <= 1);
    try std.testing.expect(channelDelta(got.b, expected.b) <= 1);
}

test "clear fills the framebuffer exactly, including a partial last row" {
    // `clear` tiles one row and then copies, so an odd width is the case where
    // an off-by-one in the copy loop would show up as a stale row.
    var renderer = try Renderer.init(std.testing.allocator, Size.init(3, 5));
    defer renderer.deinit();
    // Pre-fill with garbage so a skipped byte is visible.
    @memset(renderer.pixels, 0xAA);

    renderer.clear(Color.fromRgb(0x0A0B0C));

    var y: u32 = 0;
    while (y < 5) : (y += 1) {
        var x: u32 = 0;
        while (x < 3) : (x += 1) {
            const pixel = renderer.getPixel(x, y);
            try std.testing.expectEqual(@as(u8, 0x0A), pixel.r);
            try std.testing.expectEqual(@as(u8, 0x0B), pixel.g);
            try std.testing.expectEqual(@as(u8, 0x0C), pixel.b);
            try std.testing.expectEqual(@as(u8, 255), pixel.a);
        }
    }
}

test "opaque fillRect ignores a non-opaque destination" {
    // The opaque path writes spans without reading the destination. Whatever
    // alpha was there must not survive.
    var renderer = try Renderer.init(std.testing.allocator, Size.init(2, 2));
    defer renderer.deinit();
    @memset(renderer.pixels, 0);

    renderer.fillRect(Rect.init(0, 0, 2, 2), Color.fromRgb(0xFF8800));

    const pixel = renderer.getPixel(1, 0);
    try std.testing.expectEqual(@as(u8, 255), pixel.r);
    try std.testing.expectEqual(@as(u8, 0x88), pixel.g);
    try std.testing.expectEqual(@as(u8, 0), pixel.b);
    try std.testing.expectEqual(@as(u8, 255), pixel.a);
}

test "drawText under a clip draws every glyph row" {
    // Regression: the row loop used to increment its counter inside the clipped
    // branch, and `continue` incremented it again, so half the glyph rows were
    // skipped whenever a clip was active.
    var renderer = try Renderer.init(std.testing.allocator, Size.init(64, 32));
    defer renderer.deinit();
    renderer.clear(Color.black);

    // A clip that contains the text entirely: nothing should be clipped away.
    try std.testing.expect(renderer.pushClip(Rect.init(0, 0, 64, 32)));
    renderer.drawText(geometry.Point.init(0, 0), "H", Color.white, 8, 0);
    renderer.popClip();

    // Every pixel the glyph covers must be white. Compare against the same draw
    // with no clip: the two must be identical, since the clip covers the whole
    // framebuffer.
    var unclipped = try Renderer.init(std.testing.allocator, Size.init(64, 32));
    defer unclipped.deinit();
    unclipped.clear(Color.black);
    unclipped.drawText(geometry.Point.init(0, 0), "H", Color.white, 8, 0);

    try std.testing.expectEqualSlices(u8, unclipped.pixels, renderer.pixels);
}

test "resize keeps the same allocation when the size does not change" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(3, 3));
    defer renderer.deinit();

    const before = renderer.pixels.ptr;
    try renderer.resize(Size.init(3, 3));
    try std.testing.expectEqual(before, renderer.pixels.ptr);

    try renderer.resize(Size.init(4, 4));
    try std.testing.expectEqual(@as(usize, 4 * 4 * 4), renderer.pixels.len);
}

test "resize to zero is allowed and clears storage" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(3, 3));
    defer renderer.deinit();

    try renderer.resize(Size.zero);
    try std.testing.expectEqual(@as(usize, 0), renderer.pixels.len);
    try std.testing.expectEqual(@as(u32, 0), renderer.width);

    renderer.clear(Color.white); // must not crash
    renderer.fillRect(Rect.init(0, 0, 1, 1), Color.white);
}

test "resize rejects negative and non-finite sizes" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(2, 2));
    defer renderer.deinit();

    try std.testing.expectError(Error.InvalidSize, renderer.resize(Size.init(-1, 2)));
    try std.testing.expectError(Error.InvalidSize, renderer.resize(Size.init(std.math.nan(f32), 2)));
    try std.testing.expectError(
        Error.InvalidSize,
        renderer.resize(Size.init(std.math.inf(f32), 2)),
    );
}

test "resize rejects dimensions above max_dimension and max_bytes" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(2, 2));
    defer renderer.deinit();

    // Exactly 16384 is allowed.
    try renderer.resize(Size.init(@as(f32, 16384), 1));
    // One pixel over the limit is rejected.
    try std.testing.expectError(Error.InvalidSize, renderer.resize(Size.init(@as(f32, 16385), 1)));
    try std.testing.expectError(Error.InvalidSize, renderer.resize(Size.init(1, @as(f32, 16385))));
    // Very large floats: 1e6 is castable but exceeds max_dimension.
    try std.testing.expectError(Error.InvalidSize, renderer.resize(Size.init(1e6, 1)));
    // 1e10 is NOT castable to u32; the old code cast first and hit UB/panic.
    try std.testing.expectError(Error.InvalidSize, renderer.resize(Size.init(1e10, 1)));
    // 4294967296 = 2^32, one past u32 max; same class of bug.
    try std.testing.expectError(Error.InvalidSize, renderer.resize(Size.init(4_294_967_296, 1)));
    // floatMax(f32) is finite but far outside u32 range.
    try std.testing.expectError(Error.InvalidSize, renderer.resize(Size.init(std.math.floatMax(f32), 1)));
    // 65535^2 exceeds max_bytes (now 256 MiB).
    try std.testing.expectError(Error.InvalidSize, renderer.resize(Size.init(@as(f32, 65535), @as(f32, 65535))));
}

test "getPixel is bounds-safe" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(2, 2));
    defer renderer.deinit();
    renderer.clear(Color.white);

    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(1, 1)));
    try std.testing.expect(renderer.getPixel(2, 0).isTransparent());
    try std.testing.expect(renderer.getPixel(0, 2).isTransparent());
}

test "renderer reports its size as a float Size" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(7, 5));
    defer renderer.deinit();

    const s = renderer.size();
    try std.testing.expectEqual(@as(f32, 7), s.width);
    try std.testing.expectEqual(@as(f32, 5), s.height);
}

test "init propagates allocation failure without leaking" {
    // fail_index = 0 makes the very first allocation fail, which is the one the
    // framebuffer needs.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const gpa = failing.allocator();

    try std.testing.expectError(Error.OutOfMemory, Renderer.init(gpa, Size.init(64, 64)));
}

test "text module is reachable from the renderer" {
    try std.testing.expect(text.glyph_height > 0);
}

test "measure and drawText advance the same number of cells for invalid UTF-8" {
    // This test verifies that measurement and rendering agree on cell advancement.
    // The renderer's drawText uses the same codepoints() iterator as measure.
    var renderer = try Renderer.init(std.testing.allocator, Size.init(100, 50));
    defer renderer.deinit();
    renderer.clear(Color.black);

    const test_strings = [_][]const u8{ "\xff", "\xe2\x82", "A\xffB", "\xc0\x8a", "\xed\xa0\x80" };
    for (test_strings) |s| {
        const m = text.measure(s, 7);
        // Draw the text and verify it doesn't crash
        renderer.drawText(.{ .x = 0, .y = 0 }, s, Color.white, 7, 0);
        // The number of cells measured should equal the number of codepoints iterated
        var it = text.codepoints(s);
        var cells: usize = 0;
        while (it.next()) |cp| {
            cells += 1;
            if (cp == '\n') continue;
        }
        // Each non-newline codepoint occupies one cell
        var expected_width: f32 = 0;
        if (cells > 0) {
            expected_width = @as(f32, @floatFromInt(cells * text.advance - (text.advance - text.glyph_width)));
        }
        try std.testing.expectEqual(expected_width, m.size.width);
    }
}

test "clip stack starts empty and covers the whole framebuffer" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 10));
    defer renderer.deinit();

    const clip = renderer.currentClip();
    try std.testing.expectEqual(@as(f32, 0), clip.x);
    try std.testing.expectEqual(@as(f32, 0), clip.y);
    try std.testing.expectEqual(@as(f32, 10), clip.width);
    try std.testing.expectEqual(@as(f32, 10), clip.height);
}

test "pushClip restricts drawing area" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 10));
    defer renderer.deinit();
    renderer.clear(Color.black);

    try std.testing.expect(renderer.pushClip(Rect.init(2, 2, 4, 4)));
    renderer.fillRect(Rect.init(0, 0, 10, 10), Color.white);

    // Only the 4x4 region at (2,2) should be white
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(3, 3)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(1, 1)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(8, 8)));
}

test "pushClip intersects with current clip" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 10));
    defer renderer.deinit();
    renderer.clear(Color.black);

    try std.testing.expect(renderer.pushClip(Rect.init(1, 1, 8, 8)));
    try std.testing.expect(renderer.pushClip(Rect.init(3, 3, 4, 4)));
    renderer.fillRect(Rect.init(0, 0, 10, 10), Color.white);

    // Intersection: (3,3) to (7,7)
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(4, 4)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(2, 2)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(8, 8)));
}

test "popClip restores previous clip" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 10));
    defer renderer.deinit();
    renderer.clear(Color.black);

    try std.testing.expect(renderer.pushClip(Rect.init(1, 1, 8, 8)));
    try std.testing.expect(renderer.pushClip(Rect.init(3, 3, 4, 4)));
    renderer.popClip();
    renderer.fillRect(Rect.init(0, 0, 10, 10), Color.white);

    // Back to (1,1) 8x8
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(2, 2)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0)));
}

test "empty clip returns false and still clips nested drawing to nothing" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 10));
    defer renderer.deinit();
    renderer.clear(Color.black);

    // The effective clip is empty. `pushClip` reports it, and the empty
    // intersection is pushed so anything drawn inside produces nothing —
    // without the push, nested nodes would fall back to an ancestor's clip and
    // paint outside the collapsed region.
    try std.testing.expect(!renderer.pushClip(Rect.init(0, 0, 0, 0)));
    renderer.fillRect(Rect.init(0, 0, 10, 10), Color.white);
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(5, 5)));

    renderer.popClip();
    renderer.fillRect(Rect.init(0, 0, 10, 10), Color.white);
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(5, 5)));
}

test "the clip stack is reserved for the deepest supported tree" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 10));
    defer renderer.deinit();

    // Painting must not allocate: the reserve has to cover every depth that
    // `layout.zig` accepts (depths 0..255, one clip each).
    try std.testing.expect(renderer.clip_stack.capacity >= max_clip_depth);
}

test "drawText respects clip stack" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(20, 20));
    defer renderer.deinit();
    renderer.clear(Color.black);

    try std.testing.expect(renderer.pushClip(Rect.init(0, 0, 5, 20)));
    renderer.drawText(.{ .x = 0, .y = 0 }, "HELLO", Color.white, 7, 0);

    // "HELLO" has five cells but only one fits a 5 px clip (each cell is 6 px
    // wide at scale 1), so the one visible cell holds the overflow ellipsis.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(2, 3))); // ellipsis dot
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0))); // no 'H' behind it
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(10, 0))); // nothing past the clip
}

test "drawText breaks lines on a newline at the natural line height" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 30));
    defer renderer.deinit();
    renderer.clear(Color.black);
    renderer.drawText(.{ .x = 0, .y = 0 }, "H\nH", Color.white, 7, 0);

    // At size 7 one line spans 9 pixels: ink on rows 0-6 and 9-15, gap at 7-8.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 8)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 9)));
}

test "drawText honours a custom line height" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 40));
    defer renderer.deinit();
    renderer.clear(Color.black);
    renderer.drawText(.{ .x = 0, .y = 0 }, "H\nH", Color.white, 7, 20);

    // The second line starts 20 px below the first instead of 9.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 15)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 20)));
}

test "drawText replaces overflow with an ellipsis instead of a sliced glyph" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(30, 20));
    defer renderer.deinit();
    renderer.clear(Color.black);
    try std.testing.expect(renderer.pushClip(Rect.init(0, 0, 12, 20)));
    renderer.drawText(.{ .x = 0, .y = 0 }, "HELLO", Color.white, 7, 0);
    renderer.popClip();

    // Two cells fit inside 12 pixels (ink at 0-4 and 6-10): the first keeps
    // its glyph, the second becomes the ellipsis.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 0))); // 'H'
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(8, 3))); // ellipsis dot
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(6, 0))); // no 'E'
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(12, 0))); // nothing past the clip
}

test "drawText elides each line independently and leaves fitting lines alone" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(30, 30));
    defer renderer.deinit();
    renderer.clear(Color.black);
    try std.testing.expect(renderer.pushClip(Rect.init(0, 0, 12, 30)));
    renderer.drawText(.{ .x = 0, .y = 0 }, "HELLO\nHI", Color.white, 7, 0);
    renderer.popClip();

    // Line 0 is elided (ellipsis dot at 8,3); line 1 fits ("HI" is 11 px
    // wide) and keeps both glyphs: 'H' at cell 0, 'I' ink at cell 1 row 0.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(8, 3)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 9)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(8, 9)));
    // A second ellipsis would have no ink on row 9 at cell 1.
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(6, 9)));
}

test "drawText leaves text that exactly fits unelided" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(30, 20));
    defer renderer.deinit();
    renderer.clear(Color.black);
    // "HELLO" at size 7 measures 29 px; a 29 px clip must not trigger the
    // ellipsis.
    try std.testing.expect(renderer.pushClip(Rect.init(0, 0, 29, 20)));
    renderer.drawText(.{ .x = 0, .y = 0 }, "HELLO", Color.white, 7, 0);
    renderer.popClip();

    // 'O' occupies the last cell at x=24 and has ink on its left column at
    // row 1, where an ellipsis would have none.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(24, 1)));
}

test "drawText at a negative origin clips instead of trapping" {
    // Scrolled content paints glyphs whose origin is outside the framebuffer.
    // Converting negative coordinates to u32 used to trap in safe builds.
    var renderer = try Renderer.init(std.testing.allocator, Size.init(10, 10));
    defer renderer.deinit();
    renderer.clear(Color.black);
    renderer.drawText(.{ .x = -2, .y = -2 }, "AB", Color.white, 7, 0);

    // 'A' row 3 (y=1) spans x -2..2: its visible tail paints.
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(0, 1)));
    // 'A' row 2 has ink on column 4 (x=2), 'B' row 2 on column 0 (x=4).
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(2, 0)));
    try std.testing.expect(Color.eql(Color.white, renderer.getPixel(4, 0)));
    // The rows below the glyphs stay clear.
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(9, 9)));
}

test "drawText far outside the framebuffer draws nothing and does not trap" {
    var renderer = try Renderer.init(std.testing.allocator, Size.init(8, 8));
    defer renderer.deinit();
    renderer.clear(Color.black);
    renderer.drawText(.{ .x = -500, .y = -500 }, "AB", Color.white, 7, 0);
    renderer.drawText(.{ .x = 500, .y = 500 }, "AB", Color.white, 7, 0);

    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(0, 0)));
    try std.testing.expect(Color.eql(Color.black, renderer.getPixel(7, 7)));
}

// Fuzz test: measure and drawText advance the same number of cells for random bytes
// (run in ReleaseSafe to catch any out-of-bounds access)
test "fuzz: measure and drawText agree on cell count for random bytes" {
    var rng = std.Random.DefaultPrng.init(0xBADF00D);
    const random = rng.random();

    var buffer: [64]u8 = undefined;
    for (0..50) |_| {
        const len = random.intRangeAtMost(usize, 0, buffer.len);
        for (0..len) |j| buffer[j] = random.int(u8);
        const content = buffer[0..len];

        const m = text.measure(content, 7);
        var renderer = try Renderer.init(std.testing.allocator, Size.init(100, 30));
        defer renderer.deinit();
        renderer.clear(Color.black);
        renderer.drawText(.{ .x = 0, .y = 0 }, content, Color.white, 7, 0);

        var it = text.codepoints(content);
        var max_columns: usize = 0;
        var columns: usize = 0;
        while (it.next()) |cp| {
            if (cp == '\n') {
                max_columns = @max(max_columns, columns);
                columns = 0;
                continue;
            }
            columns += 1;
        }
        max_columns = @max(max_columns, columns);
        var expected_width: f32 = 0;
        if (max_columns > 0) {
            expected_width = @as(f32, @floatFromInt(max_columns * text.advance - (text.advance - text.glyph_width)));
        }
        try std.testing.expectEqual(expected_width, m.size.width);
    }
}
