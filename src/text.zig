//! Text: font data, glyph lookup and measurement.
//!
//! ZUI ships a built-in bitmap font so that the initial backend can draw text
//! with no external dependency and identical results on every machine. The font
//! is a 5x7 cell with one column of spacing, scaled by an integer factor.
//!
//! This module is the single source of truth for text metrics: the layout engine
//! and the renderer both call `measure` and `scaleFor`, so a measured string
//! always occupies exactly the pixels the renderer paints.
//!
//! Known limitation (MVP): only ASCII letters, digits and a small set of
//! punctuation are defined. Characters outside the set are skipped while still
//! advancing the cursor, so text never overlaps itself. Replacing this with a
//! real scalable font is Future Phase A work (see `docs/ROADMAP.md`).
//!
//! Ownership: everything here is static data plus pure functions. Nothing
//! allocates and nothing needs cleanup.

const std = @import("std");
const geometry = @import("geometry.zig");
const color_mod = @import("color.zig");

pub const Size = geometry.Size;
pub const Point = geometry.Point;
pub const Color = color_mod.Color;

/// Size of one glyph cell, in font pixels before scaling.
pub const glyph_width: u8 = 5;
pub const glyph_height: u8 = 7;
/// Horizontal distance between the start of two consecutive glyphs.
pub const advance: u8 = 6;
/// Vertical distance between two baselines.
pub const line_height: u8 = 9;

/// One glyph as seven rows; bits 0..4 of each row are the columns, left to right.
pub const Glyph = struct {
    rows: [glyph_height]u8,

    pub fn pixel(glyph: Glyph, x: u8, y: u8) bool {
        if (x >= glyph_width or y >= glyph_height) return false;
        return (glyph.rows[y] & (@as(u8, 1) << @intCast(x))) != 0;
    }

    /// True when the glyph paints nothing, e.g. the space character.
    pub fn isEmpty(glyph: Glyph) bool {
        for (glyph.rows) |row| {
            if (row != 0) return false;
        }
        return true;
    }
};

/// A glyph defined as seven 5-character rows, where `#` is ink. Declaring the
/// shapes as art keeps the table reviewable; the bitmasks are built at compile
/// time by `parseArt`.
const Definition = struct {
    codepoint: u21,
    art: [glyph_height][]const u8,
};

const definitions = [_]Definition{
    .{ .codepoint = ' ', .art = .{ ".....", ".....", ".....", ".....", ".....", ".....", "....." } },

    .{ .codepoint = 'A', .art = .{ ".###.", "#...#", "#...#", "#####", "#...#", "#...#", "#...#" } },
    .{ .codepoint = 'B', .art = .{ "####.", "#...#", "#...#", "####.", "#...#", "#...#", "####." } },
    .{ .codepoint = 'C', .art = .{ ".###.", "#...#", "#....", "#....", "#....", "#...#", ".###." } },
    .{ .codepoint = 'D', .art = .{ "####.", "#...#", "#...#", "#...#", "#...#", "#...#", "####." } },
    .{ .codepoint = 'E', .art = .{ "#####", "#....", "#....", "####.", "#....", "#....", "#####" } },
    .{ .codepoint = 'F', .art = .{ "#####", "#....", "#....", "####.", "#....", "#....", "#...." } },
    .{ .codepoint = 'G', .art = .{ ".###.", "#...#", "#....", "#.###", "#...#", "#...#", ".###." } },
    .{ .codepoint = 'H', .art = .{ "#...#", "#...#", "#...#", "#####", "#...#", "#...#", "#...#" } },
    .{ .codepoint = 'I', .art = .{ ".###.", "..#..", "..#..", "..#..", "..#..", "..#..", ".###." } },
    .{ .codepoint = 'J', .art = .{ "..###", "...#.", "...#.", "...#.", "...#.", "#..#.", ".##.." } },
    .{ .codepoint = 'K', .art = .{ "#...#", "#..#.", "#.#..", "##...", "#.#..", "#..#.", "#...#" } },
    .{ .codepoint = 'L', .art = .{ "#....", "#....", "#....", "#....", "#....", "#....", "#####" } },
    .{ .codepoint = 'M', .art = .{ "#...#", "##.##", "#.#.#", "#...#", "#...#", "#...#", "#...#" } },
    .{ .codepoint = 'N', .art = .{ "#...#", "##..#", "#.#.#", "#..##", "#...#", "#...#", "#...#" } },
    .{ .codepoint = 'O', .art = .{ ".###.", "#...#", "#...#", "#...#", "#...#", "#...#", ".###." } },
    .{ .codepoint = 'P', .art = .{ "####.", "#...#", "#...#", "####.", "#....", "#....", "#...." } },
    .{ .codepoint = 'Q', .art = .{ ".###.", "#...#", "#...#", "#...#", "#.#.#", "#..#.", ".##.#" } },
    .{ .codepoint = 'R', .art = .{ "####.", "#...#", "#...#", "####.", "#.#..", "#..#.", "#...#" } },
    .{ .codepoint = 'S', .art = .{ ".####", "#....", "#....", ".###.", "....#", "....#", "####." } },
    .{ .codepoint = 'T', .art = .{ "#####", "..#..", "..#..", "..#..", "..#..", "..#..", "..#.." } },
    .{ .codepoint = 'U', .art = .{ "#...#", "#...#", "#...#", "#...#", "#...#", "#...#", ".###." } },
    .{ .codepoint = 'V', .art = .{ "#...#", "#...#", "#...#", "#...#", "#...#", ".#.#.", "..#.." } },
    .{ .codepoint = 'W', .art = .{ "#...#", "#...#", "#...#", "#.#.#", "#.#.#", "##.##", "#...#" } },
    .{ .codepoint = 'X', .art = .{ "#...#", "#...#", ".#.#.", "..#..", ".#.#.", "#...#", "#...#" } },
    .{ .codepoint = 'Y', .art = .{ "#...#", "#...#", ".#.#.", "..#..", "..#..", "..#..", "..#.." } },
    .{ .codepoint = 'Z', .art = .{ "#####", "....#", "...#.", "..#..", ".#...", "#....", "#####" } },

    .{ .codepoint = '0', .art = .{ ".###.", "#...#", "#..##", "#.#.#", "##..#", "#...#", ".###." } },
    .{ .codepoint = '1', .art = .{ "..#..", ".##..", "..#..", "..#..", "..#..", "..#..", ".###." } },
    .{ .codepoint = '2', .art = .{ ".###.", "#...#", "....#", "...#.", "..#..", ".#...", "#####" } },
    .{ .codepoint = '3', .art = .{ "#####", "...#.", "..#..", "...#.", "....#", "#...#", ".###." } },
    .{ .codepoint = '4', .art = .{ "...#.", "..##.", ".#.#.", "#..#.", "#####", "...#.", "...#." } },
    .{ .codepoint = '5', .art = .{ "#####", "#....", "####.", "....#", "....#", "#...#", ".###." } },
    .{ .codepoint = '6', .art = .{ "..##.", ".#...", "#....", "####.", "#...#", "#...#", ".###." } },
    .{ .codepoint = '7', .art = .{ "#####", "....#", "...#.", "..#..", ".#...", ".#...", ".#..." } },
    .{ .codepoint = '8', .art = .{ ".###.", "#...#", "#...#", ".###.", "#...#", "#...#", ".###." } },
    .{ .codepoint = '9', .art = .{ ".###.", "#...#", "#...#", ".####", "....#", "...#.", ".##.." } },

    .{ .codepoint = '.', .art = .{ ".....", ".....", ".....", ".....", ".....", ".##..", ".##.." } },
    .{ .codepoint = ',', .art = .{ ".....", ".....", ".....", ".....", ".##..", ".##..", ".#..." } },
    .{ .codepoint = ':', .art = .{ ".....", ".##..", ".##..", ".....", ".##..", ".##..", "....." } },
    .{ .codepoint = ';', .art = .{ ".....", ".##..", ".##..", ".....", ".##..", ".##..", ".#..." } },
    .{ .codepoint = '!', .art = .{ "..#..", "..#..", "..#..", "..#..", "..#..", ".....", "..#.." } },
    .{ .codepoint = '?', .art = .{ ".###.", "#...#", "....#", "...#.", "..#..", ".....", "..#.." } },
    .{ .codepoint = '-', .art = .{ ".....", ".....", ".....", "#####", ".....", ".....", "....." } },
    .{ .codepoint = '+', .art = .{ ".....", "..#..", "..#..", "#####", "..#..", "..#..", "....." } },
    .{ .codepoint = '/', .art = .{ "....#", "...#.", "...#.", "..#..", ".#...", ".#...", "#...." } },
    .{ .codepoint = '(', .art = .{ "...#.", "..#..", ".#...", ".#...", ".#...", "..#..", "...#." } },
    .{ .codepoint = ')', .art = .{ ".#...", "..#..", "...#.", "...#.", "...#.", "..#..", ".#..." } },
    .{ .codepoint = '\'', .art = .{ "..#..", "..#..", ".....", ".....", ".....", ".....", "....." } },
    .{ .codepoint = '"', .art = .{ ".#.#.", ".#.#.", ".....", ".....", ".....", ".....", "....." } },
    .{ .codepoint = '=', .art = .{ ".....", ".....", "#####", ".....", "#####", ".....", "....." } },
    .{ .codepoint = '_', .art = .{ ".....", ".....", ".....", ".....", ".....", ".....", "#####" } },
    .{ .codepoint = '<', .art = .{ "...#.", "..#..", ".#...", "#....", ".#...", "..#..", "...#." } },
    .{ .codepoint = '>', .art = .{ ".#...", "..#..", "...#.", "....#", "...#.", "..#..", ".#..." } },
    .{ .codepoint = '#', .art = .{ ".#.#.", ".#.#.", "#####", ".#.#.", "#####", ".#.#.", ".#.#." } },
    .{ .codepoint = '%', .art = .{ "##..#", "##..#", "...#.", "..#..", ".#...", "#..##", "#..##" } },
    .{ .codepoint = '*', .art = .{ ".....", "#.#.#", ".###.", "#####", ".###.", "#.#.#", "....." } },
    .{ .codepoint = '&', .art = .{ ".##..", "#..#.", "#.#..", ".#...", "#.#.#", "#..#.", ".##.#" } },
    .{ .codepoint = '@', .art = .{ ".###.", "#...#", "#.###", "#.#.#", "#.###", "#....", ".###." } },
    .{ .codepoint = '$', .art = .{ "..#..", ".####", "#.#..", ".###.", "..#.#", "####.", "..#.." } },
    .{ .codepoint = '|', .art = .{ "..#..", "..#..", "..#..", "..#..", "..#..", "..#..", "..#.." } },
    .{ .codepoint = '~', .art = .{ ".....", ".....", ".#...", "#.#.#", "...#.", ".....", "....." } },
    .{ .codepoint = '^', .art = .{ "..#..", ".#.#.", "#...#", ".....", ".....", ".....", "....." } },
    .{ .codepoint = '`', .art = .{ ".#...", "..#..", ".....", ".....", ".....", ".....", "....." } },
    .{ .codepoint = '[', .art = .{ ".###.", ".#...", ".#...", ".#...", ".#...", ".#...", ".###." } },
    .{ .codepoint = ']', .art = .{ ".###.", "...#.", "...#.", "...#.", "...#.", "...#.", ".###." } },
    .{ .codepoint = '{', .art = .{ "..##.", ".#...", ".#...", "#....", ".#...", ".#...", "..##." } },
    .{ .codepoint = '}', .art = .{ ".##..", "...#.", "...#.", "....#", "...#.", "...#.", ".##.." } },
    .{ .codepoint = '\\', .art = .{ "#....", ".#...", ".#...", "..#..", "...#.", "...#.", "....#" } },

    // Lowercase letters. Each one is a distinct shape from its uppercase form
    // so that mixed-case text is legible instead of reading as small caps.
    .{ .codepoint = 'a', .art = .{ ".....", ".....", ".###.", "#...#", "#####", "#..##", ".###." } },
    .{ .codepoint = 'b', .art = .{ "#....", "#....", "####.", "#...#", "#...#", "#...#", ".###." } },
    .{ .codepoint = 'c', .art = .{ ".....", ".....", ".###.", "#...#", "#....", "#....", ".###." } },
    .{ .codepoint = 'd', .art = .{ "....#", "....#", ".####", "#...#", "#...#", "#...#", ".####" } },
    .{ .codepoint = 'e', .art = .{ ".....", ".....", ".###.", "#...#", "#####", "#....", ".###." } },
    .{ .codepoint = 'f', .art = .{ ".....", ".###.", "#....", "#....", "####.", "#....", "#...." } },
    .{ .codepoint = 'g', .art = .{ ".....", ".....", ".###.", "#...#", "#.#.#", "#...#", ".##.#" } },
    .{ .codepoint = 'h', .art = .{ "#....", "#....", "#...#", "#...#", "#####", "#...#", "#...#" } },
    .{ .codepoint = 'i', .art = .{ ".....", "..#..", ".....", "..#..", "..#..", "..#..", ".###." } },
    .{ .codepoint = 'j', .art = .{ "....#", "....#", "....#", "....#", "..#..", "..#..", ".##.." } },
    .{ .codepoint = 'k', .art = .{ "#....", "#....", "#.#..", "##...", "#.#..", "#..#.", "#...#" } },
    .{ .codepoint = 'l', .art = .{ "..#..", "..#..", "..#..", "..#..", "..#..", "..#..", "..#.." } },
    .{ .codepoint = 'm', .art = .{ ".....", ".....", "#.#.#", "##.##", "#...#", "#...#", "#...#" } },
    .{ .codepoint = 'n', .art = .{ ".....", ".....", ".###.", "#...#", "#...#", "#...#", "#...#" } },
    .{ .codepoint = 'o', .art = .{ ".....", ".....", ".###.", "#...#", "#...#", "#...#", ".###." } },
    .{ .codepoint = 'p', .art = .{ ".....", ".....", ".###.", "#...#", "#####", "#....", "#...." } },
    .{ .codepoint = 'q', .art = .{ ".....", ".....", ".###.", "#...#", "#.#.#", "#...#", "....#" } },
    .{ .codepoint = 'r', .art = .{ ".....", ".....", ".###.", "#...#", "#....", "#....", "#...." } },
    .{ .codepoint = 's', .art = .{ ".....", ".....", ".####", "#....", ".###.", "....#", "####." } },
    .{ .codepoint = 't', .art = .{ ".....", "..#..", "..#..", "#####", "..#..", "..#..", ".###." } },
    .{ .codepoint = 'u', .art = .{ ".....", ".....", ".....", "#...#", "#...#", "#...#", ".###." } },
    .{ .codepoint = 'v', .art = .{ ".....", ".....", ".....", "#...#", "#...#", ".#.#.", "..#.." } },
    .{ .codepoint = 'w', .art = .{ ".....", ".....", ".....", "#...#", "#.#.#", "##.##", "#...#" } },
    .{ .codepoint = 'x', .art = .{ ".....", ".....", ".....", "#...#", ".#.#.", "..#..", ".#.#." } },
    .{ .codepoint = 'y', .art = .{ ".....", ".....", ".....", "#...#", ".#.#.", "..#..", "..#.." } },
    .{ .codepoint = 'z', .art = .{ ".....", ".....", "#####", "....#", "...#.", "..#..", ".#..." } },
};

/// Parses one art row into a column bitmask. Available at comptime only.
fn parseRow(comptime row: []const u8) u8 {
    var mask: u8 = 0;
    for (row, 0..) |cell, index| {
        if (cell == '#') mask |= @as(u8, 1) << @intCast(index);
    }
    return mask;
}

fn parseArt(comptime art: [glyph_height][]const u8) Glyph {
    var rows: [glyph_height]u8 = undefined;
    for (art, 0..) |row, index| {
        if (row.len != glyph_width) {
            @compileError("glyph rows must be exactly " ++ std.fmt.comptimePrint("{d}", .{glyph_width}) ++ " characters wide");
        }
        rows[index] = parseRow(row);
    }
    return .{ .rows = rows };
}

/// Glyph table indexed by ASCII value. Entries that are not defined stay empty,
/// which the lookup function distinguishes from the space character.
const table: [128]?Glyph = blk: {
    @setEvalBranchQuota(20000);
    var result: [128]?Glyph = @splat(null);
    for (definitions) |definition| {
        if (definition.codepoint > 127) @compileError("font table only covers ASCII");
        result[definition.codepoint] = parseArt(definition.art);
    }
    break :blk result;
};

/// Visible stand-in for U+FFFD, so undecodable input shows as a hollow box
/// instead of silently leaving a blank cell.
const replacement_glyph: Glyph = parseArt(.{
    "#####",
    "#...#",
    "#...#",
    "#...#",
    "#...#",
    "#...#",
    "#####",
});

/// Ellipsis (U+2026) — three dots centered vertically. Drawn by the renderer
/// in place of the tail of a line that overflows its box.
pub const ellipsis_glyph: Glyph = parseArt(.{
    ".....",
    ".....",
    ".....",
    "..#..",
    ".....",
    "..#..",
    "..#..",
});

/// Glyph for a codepoint, or null when the font has no shape for it.
pub fn glyphFor(codepoint: u21) ?Glyph {
    if (codepoint == replacement) return replacement_glyph;
    if (codepoint == 0x2026) return ellipsis_glyph;
    if (codepoint > 127) return null;
    if (table[codepoint]) |glyph| return glyph;
    return null;
}

/// Integer scale factor for a logical font size. Bitmap glyphs only scale by
/// whole numbers; fractional scaling would blur the shapes.
pub fn scaleFor(font_size: f32) u8 {
    if (!std.math.isFinite(font_size) or font_size <= 0) return 1;
    const raw = @round(font_size / @as(f32, @floatFromInt(glyph_height)));
    const clamped = std.math.clamp(raw, 1, 8);
    return @intFromFloat(clamped);
}

/// Vertical distance between baselines for a caller-supplied style value.
///
/// `wanted` is what the style asks for. It applies when it is finite and leaves
/// at least the glyph rows of consecutive lines apart; anything else — zero,
/// negative, not finite, or tighter than the glyphs — falls back to the font's
/// natural spacing so lines can never overlap.
pub fn lineAdvance(font_size: f32, wanted: f32) f32 {
    const scale = scaleFor(font_size);
    const natural: f32 = @floatFromInt(@as(u32, line_height) * scale);
    const glyph_line: f32 = @floatFromInt(@as(u32, glyph_height) * scale);
    if (!std.math.isFinite(wanted) or wanted < glyph_line) return natural;
    return wanted;
}

/// Metrics of a piece of text at a given logical font size.
pub const Metrics = struct {
    size: Size,
    scale: u8,
    /// Number of visible lines, at least one.
    lines: usize,
};

/// Safe UTF-8 decoder shared by every consumer of text.
///
/// Bytes that do not form a valid codepoint — truncated at the end of the
/// slice, a stray continuation byte, an overlong encoding or a surrogate —
/// become U+FFFD, which occupies one cell and always advances the cursor.
/// Measurement and painting therefore agree cell by cell, and no path can
/// read past the slice regardless of the optimization mode.
pub const CodepointIterator = struct {
    bytes: []const u8,
    index: usize = 0,

    pub fn next(it: *CodepointIterator) ?u21 {
        if (it.index >= it.bytes.len) return null;
        const b0 = it.bytes[it.index];
        if (b0 < 0x80) {
            it.index += 1;
            return @intCast(b0);
        }

        // A leading byte 0x80..0xC1 is either a stray continuation or an
        // overlong encoding, and 0xF5..0xFF would decode above U+10FFFF.
        // Both are invalid: advance one byte and emit the replacement.
        var len: usize = 0;
        var min: u21 = 0;
        if (b0 >= 0xC2 and b0 <= 0xDF) {
            len = 2;
            min = 0x80;
        } else if (b0 >= 0xE0 and b0 <= 0xEF) {
            len = 3;
            min = 0x800;
        } else if (b0 >= 0xF0 and b0 <= 0xF4) {
            len = 4;
            min = 0x10000;
        } else {
            it.index += 1;
            return replacement;
        }

        var cp: u21 = @intCast(b0 & (@as(u8, 0xFF) >> @intCast(len + 1)));
        var used: usize = 1;
        while (used < len) : (used += 1) {
            const pos = it.index + used;
            if (pos >= it.bytes.len or it.bytes[pos] & 0xC0 != 0x80) {
                // Truncated or broken sequence: consume only the bytes already
                // seen so the next valid byte still starts on its own cell.
                it.index += used;
                return replacement;
            }
            cp = (cp << 6) | @as(u21, it.bytes[pos] & 0x3F);
        }

        it.index += len;
        if (cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) {
            return replacement;
        }
        return cp;
    }
};

/// Replacement character used for every invalid byte sequence.
pub const replacement: u21 = 0xFFFD;

/// Iterate `content` as validated codepoints, advancing one cell per result.
pub fn codepoints(content: []const u8) CodepointIterator {
    return .{ .bytes = content };
}

/// Measures `content`, honouring `\n` as a hard line break. Width is the widest
/// line; height covers every line.
pub fn measure(content: []const u8, font_size: f32) Metrics {
    const scale = scaleFor(font_size);
    const scale_f: f32 = @floatFromInt(scale);

    var max_columns: usize = 0;
    var columns: usize = 0;
    var lines: usize = 1;

    var iterator = codepoints(content);
    while (iterator.next()) |codepoint| {
        if (codepoint == '\n') {
            max_columns = @max(max_columns, columns);
            columns = 0;
            lines += 1;
            continue;
        }
        // Undefined codepoints still advance: the renderer skips them, so the
        // cursor has to move to keep measurement and painting in agreement.
        columns += 1;
    }
    max_columns = @max(max_columns, columns);

    const width: f32 = if (max_columns == 0)
        0
    else
        @as(f32, @floatFromInt(max_columns * advance - (advance - glyph_width))) * scale_f;

    const height: f32 = @as(f32, @floatFromInt(@as(u32, line_height) * @as(u32, @intCast(lines)))) * scale_f;

    return .{
        .size = .{ .width = width, .height = height },
        .scale = scale,
        .lines = lines,
    };
}

/// Convenience wrapper matching the shape `component.zig` needs.
pub fn measureSize(content: []const u8, font_size: f32) Size {
    return measure(content, font_size).size;
}

test "glyph table is built from the art definitions" {
    const a = glyphFor('A').?;
    try std.testing.expect(!a.isEmpty());
    // 'A' has ink in the top middle column and none in the top-left corner.
    try std.testing.expect(a.pixel(2, 0));
    try std.testing.expect(!a.pixel(0, 0));
    // Its middle bar spans the full width.
    try std.testing.expect(a.pixel(0, 3));
    try std.testing.expect(a.pixel(4, 3));
}

test "every defined glyph paints at least one pixel except space" {
    for (definitions) |definition| {
        const glyph = glyphFor(definition.codepoint).?;
        if (definition.codepoint == ' ') {
            try std.testing.expect(glyph.isEmpty());
        } else {
            try std.testing.expect(!glyph.isEmpty());
        }
    }
}

test "glyph art has glyph_height rows of glyph_width columns" {
    // The compile-time check inside parseArt already enforces the row width; the
    // test guards against the check being bypassed by a future table change.
    for (definitions) |definition| {
        try std.testing.expectEqual(@as(usize, glyph_height), definition.art.len);
        for (definition.art) |row| {
            try std.testing.expectEqual(@as(usize, glyph_width), row.len);
        }
    }
}

test "lowercase has distinct shapes from uppercase" {
    const lower = glyphFor('a').?;
    const upper = glyphFor('A').?;
    // Both exist and both paint pixels, but they are different shapes.
    try std.testing.expect(!lower.isEmpty());
    try std.testing.expect(!upper.isEmpty());
    try std.testing.expect(!std.mem.eql(u8, &upper.rows, &lower.rows));
}

test "unknown codepoints have no glyph" {
    try std.testing.expect(glyphFor(0x2603) == null); // snowman
    try std.testing.expect(glyphFor(200) == null);
}

test "the replacement character has a visible glyph" {
    // Undecodable bytes must not vanish: keep the box so the defect is
    // visible while debugging, and so measurement still matches painting.
    const box = glyphFor(replacement).?;
    try std.testing.expect(!box.isEmpty());
    try std.testing.expect(box.pixel(0, 0));
    try std.testing.expect(box.pixel(glyph_width - 1, glyph_height - 1));
    // A readable hole in the middle distinguishes it from a solid block.
    try std.testing.expect(!box.pixel(2, 3));
}

test "ellipsis glyph (U+2026) has three dots" {
    const ellipsis = glyphFor(0x2026).?;
    try std.testing.expect(!ellipsis.isEmpty());
    // Three dots at positions (2,3), (2,5), (2,6) in the 5x7 grid
    try std.testing.expect(ellipsis.pixel(2, 3));
    try std.testing.expect(ellipsis.pixel(2, 5));
    try std.testing.expect(ellipsis.pixel(2, 6));
    // No other pixels in the middle column
    try std.testing.expect(!ellipsis.pixel(2, 0));
    try std.testing.expect(!ellipsis.pixel(2, 1));
    try std.testing.expect(!ellipsis.pixel(2, 2));
    try std.testing.expect(!ellipsis.pixel(2, 4));
}

test "glyph pixel accessor is bounds-safe" {
    const glyph = glyphFor('A').?;
    try std.testing.expect(!glyph.pixel(glyph_width, 0));
    try std.testing.expect(!glyph.pixel(0, glyph_height));
}

test "scaleFor grows with the font size and stays integral" {
    try std.testing.expectEqual(@as(u8, 1), scaleFor(7));
    try std.testing.expectEqual(@as(u8, 2), scaleFor(14));
    try std.testing.expectEqual(@as(u8, 3), scaleFor(21));
    // Nonsense sizes fall back to 1 rather than producing a zero-size glyph.
    try std.testing.expectEqual(@as(u8, 1), scaleFor(0));
    try std.testing.expectEqual(@as(u8, 1), scaleFor(-5));
    try std.testing.expectEqual(@as(u8, 1), scaleFor(std.math.nan(f32)));
}

test "lineAdvance honours the style value and falls back to natural spacing" {
    // At size 7 the scale is 1: the natural line is 9 px and glyph rows span 7.
    try std.testing.expectEqual(@as(f32, 20), lineAdvance(7, 20));
    try std.testing.expectEqual(@as(f32, 7), lineAdvance(7, 7)); // exactly glyph height: no overlap
    try std.testing.expectEqual(@as(f32, 9), lineAdvance(7, 6)); // tighter than the glyph rows
    try std.testing.expectEqual(@as(f32, 9), lineAdvance(7, 0));
    try std.testing.expectEqual(@as(f32, 9), lineAdvance(7, -5));
    try std.testing.expectEqual(@as(f32, 9), lineAdvance(7, std.math.nan(f32)));
}

test "measure counts characters and applies the trailing-gap rule" {
    // One character is exactly glyph_width wide, with no trailing spacing.
    const one = measure("A", 7);
    try std.testing.expectEqual(@as(f32, @floatFromInt(glyph_width)), one.size.width);

    // Two characters add one advance, not two.
    const two = measure("AB", 7);
    try std.testing.expectEqual(@as(f32, @floatFromInt(glyph_width + advance)), two.size.width);
}

test "measure scales both axes" {
    const single = measure("AB", 7);
    const doubled = measure("AB", 14);
    try std.testing.expectEqual(single.size.width * 2, doubled.size.width);
    try std.testing.expectEqual(single.size.height * 2, doubled.size.height);
}

test "empty text measures as zero width but one line high" {
    const metrics = measure("", 7);
    try std.testing.expectEqual(@as(f32, 0), metrics.size.width);
    try std.testing.expectEqual(@as(f32, @floatFromInt(line_height)), metrics.size.height);
    try std.testing.expectEqual(@as(usize, 1), metrics.lines);
}

test "newlines add lines and width comes from the longest one" {
    const metrics = measure("AB\nABCD", 7);
    try std.testing.expectEqual(@as(usize, 2), metrics.lines);
    try std.testing.expectEqual(@as(f32, @floatFromInt(3 * advance + glyph_width)), metrics.size.width);
    try std.testing.expectEqual(@as(f32, @floatFromInt(2 * line_height)), metrics.size.height);
}

test "undefined codepoints still advance the cursor" {
    // The snowman has no glyph, but it occupies a cell so neighbours do not
    // overlap, and measurement must agree with rendering.
    const metrics = measure("A\u{2603}B", 7);
    try std.testing.expectEqual(@as(f32, @floatFromInt(2 * advance + glyph_width)), metrics.size.width);
}

test "measureSize matches measure" {
    try std.testing.expect(Size.eql(measure("HELLO", 14).size, measureSize("HELLO", 14)));
}

test "metrics agree with the constants they advertise" {
    try std.testing.expect(advance > glyph_width);
    try std.testing.expect(line_height > glyph_height);
}

/// Decodes `input` and asserts the exact codepoints that come out.
fn expectDecoded(input: []const u8, expected: []const u21) !void {
    var it = codepoints(input);
    for (expected) |cp| {
        const actual = it.next() orelse return error.TooFewCodepoints;
        try std.testing.expectEqual(cp, actual);
    }
    try std.testing.expect(it.next() == null);
}

test "decoder rejects invalid input without inventing characters" {
    const r = replacement;

    try expectDecoded("\xff", &.{r});
    // A stray continuation must never turn into U+000A or U+0000.
    try expectDecoded("\x8a", &.{r});
    try expectDecoded("\x80", &.{r});
    // Overlong forms: a lone 0xC0 leader plus a bare 0x8A is two bad bytes.
    try expectDecoded("\xc0\x8a", &.{ r, r });
    try expectDecoded("\xe0\x80\x80", &.{r});
    // UTF-16 surrogate halves cannot be encoded in UTF-8.
    try expectDecoded("\xed\xa0\x80", &.{r});
    // Above U+10FFFF.
    try expectDecoded("\xf4\x90\x80\x80", &.{r});
    // A broken sequence must not swallow the valid byte that follows.
    try expectDecoded("\xe2A", &.{ r, 'A' });
    // Truncated at the end of the slice.
    try expectDecoded("\xe2\x82", &.{r});
    try expectDecoded("\xf0\x9f\x98", &.{r});
    // Valid multibyte text still decodes, including outside the font.
    try expectDecoded("\u{F1}\u{20AC}", &.{ 0xF1, 0x20AC });
    try expectDecoded("A\u{F1}z", &.{ 'A', 0xF1, 'z' });
}

test "invalid bytes never produce a line break" {
    // The only way to get U+000A out of the decoder is a literal 0x0A byte.
    const inputs = [_][]const u8{ "\x8a", "\x80", "\xc0\x8a", "\xe0\x80\x8a", "\xf0\x80\x80\x8a" };
    for (inputs) |input| {
        var it = codepoints(input);
        while (it.next()) |cp| {
            try std.testing.expect(cp != '\n');
        }
    }
}

test "decoder agrees with the standard library on valid UTF-8" {
    var rng = std.Random.DefaultPrng.init(0x5EED);
    const random = rng.random();

    var buffer: [128]u8 = undefined;
    for (0..2000) |_| {
        const len = random.intRangeAtMost(usize, 0, buffer.len);
        for (0..len) |j| buffer[j] = random.intRangeAtMost(u8, 0x20, 0x7E);
        const content = buffer[0..len];

        const view = std.unicode.Utf8View.init(content) catch unreachable;
        var it_view = view.iterator();
        var actual = codepoints(content);
        while (it_view.nextCodepoint()) |cp| {
            try std.testing.expectEqual(@as(u21, cp), actual.next().?);
        }
        try std.testing.expect(actual.next() == null);
    }
}

test "fuzz: decoder never emits a surrogate or an out-of-range value" {
    var rng = std.Random.DefaultPrng.init(0xC0FFEE);
    const random = rng.random();

    var buffer: [256]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.intRangeAtMost(usize, 0, buffer.len);
        for (0..len) |j| buffer[j] = random.int(u8);
        const content = buffer[0..len];

        var line_breaks: usize = 0;
        for (content) |byte| {
            if (byte == '\n') line_breaks += 1;
        }

        var decoded_breaks: usize = 0;
        var cells: usize = 0;
        var it = codepoints(content);
        while (it.next()) |cp| {
            cells += 1;
            if (cp == '\n') {
                decoded_breaks += 1;
                continue;
            }
            try std.testing.expect(cp <= 0x10FFFF);
            try std.testing.expect(cp < 0xD800 or cp > 0xDFFF);
        }

        // Invalid bytes collapse into U+FFFD, so there can never be more cells
        // than bytes, and every literal newline survives exactly once.
        try std.testing.expect(cells <= len);
        try std.testing.expectEqual(line_breaks, decoded_breaks);
    }
}

test "measure handles invalid UTF-8 without panic" {
    // Single invalid byte
    const m1 = measure("\xff", 7);
    try std.testing.expectEqual(@as(f32, @floatFromInt(glyph_width)), m1.size.width);
    // Truncated multibyte sequence
    const m2 = measure("\xe2\x82", 7);
    try std.testing.expectEqual(@as(f32, @floatFromInt(glyph_width)), m2.size.width);
    // Mix of valid and invalid
    const m3 = measure("A\xffB", 7);
    try std.testing.expectEqual(@as(f32, @floatFromInt(2 * advance + glyph_width)), m3.size.width);
}
