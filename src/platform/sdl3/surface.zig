//! SDL3 surface: implements the runtime `Surface` vtable on top of an SDL3
//! window and renderer.
//!
//! This is the only module that touches SDL3 window/renderer/texture handles and
//! pixel formats. Everything above it talks to `app.zig`'s `Surface`, so the
//! framework core stays backend-agnostic (Decision 017).
//!
//! Frame path: the software renderer owns an RGBA framebuffer; `present` streams
//! those bytes into a `SDL_PIXELFORMAT_RGBA32` texture and blits it to the
//! window. `SDL_TEXTUREACCESS_STREAMING` is the intended use for a
//! once-per-frame upload from CPU memory.

const std = @import("std");
const app_mod = @import("zui").app;
const geometry = @import("zui").geometry;
const render_mod = @import("zui").render.software;
const sdl = @import("sdl3.zig");

pub const Surface = struct {
    window: ?*sdl.SDL_Window,
    renderer: ?*sdl.SDL_Renderer,
    texture: [*c]sdl.SDL_Texture,
    /// Window size as the platform reports it. This is what `size()` returns and
    /// therefore what the layout engine measures against.
    width: c_int,
    height: c_int,
    /// Size the streaming texture was actually created with.
    ///
    /// Tracked separately from the window size on purpose. `syncSize()` updates
    /// `width`/`height` when the window manager resizes the window, without
    /// touching the texture, so comparing an incoming frame against
    /// `width`/`height` would always match and the texture would never be
    /// recreated. Uploading into a texture that does not match the frame reads
    /// past the pixel buffer and segfaults inside SDL's upload.
    texture_width: c_int,
    texture_height: c_int,

    pub const Error = error{
        OutOfMemory,
        WindowCreationFailed,
        RendererCreationFailed,
        TextureCreationFailed,
    };

    /// Creates a resizable window plus the renderer and streaming texture that
    /// receive the software framebuffer. `SDL_Init` must already have succeeded.
    pub fn init(title: [*c]const u8, width: c_int, height: c_int) Error!*Surface {
        // The window outlives every frame, so it cannot live on a caller's stack
        // frame: the allocator here is the process C allocator, matching SDL's
        // own lifetime model.
        const allocator = std.heap.c_allocator;
        const surface = try allocator.create(Surface);
        errdefer allocator.destroy(surface);

        surface.* = .{
            .window = null,
            .renderer = null,
            .texture = null,
            .width = width,
            .height = height,
            .texture_width = 0,
            .texture_height = 0,
        };

        surface.window = sdl.SDL_CreateWindow(
            title,
            width,
            height,
            sdl.SDL_WINDOW_RESIZABLE,
        );
        if (surface.window == null) return error.WindowCreationFailed;

        // A null driver name lets SDL pick the best available backend (GPU or
        // software) for this machine.
        surface.renderer = sdl.SDL_CreateRenderer(surface.window, null);
        if (surface.renderer == null) return error.RendererCreationFailed;

        surface.texture = sdl.SDL_CreateTexture(
            surface.renderer,
            sdl.SDL_PIXELFORMAT_RGBA32,
            sdl.SDL_TEXTUREACCESS_STREAMING,
            width,
            height,
        );
        if (surface.texture == null) return error.TextureCreationFailed;
        surface.texture_width = width;
        surface.texture_height = height;

        return surface;
    }

    /// Releases the texture, renderer, window and the surface allocation.
    pub fn deinit(surface: *Surface) void {
        if (surface.texture != null) sdl.SDL_DestroyTexture(surface.texture);
        if (surface.renderer) |renderer| sdl.SDL_DestroyRenderer(renderer);
        if (surface.window) |window| sdl.SDL_DestroyWindow(window);
        std.heap.c_allocator.destroy(surface);
    }

    /// The vtable handed to `app.zig`. Static: it never changes per instance.
    const vtable = app_mod.Surface.VTable{
        .get_size = getSizeThunk,
        .present = presentThunk,
    };

    pub fn toSurface(surface: *Surface) app_mod.Surface {
        return .{ .context = surface, .vtable = &vtable };
    }

    fn getSizeThunk(context: *anyopaque) app_mod.Size {
        const surface: *Surface = @ptrCast(@alignCast(context));
        return surface.size();
    }

    fn presentThunk(
        context: *anyopaque,
        pixels: []const u8,
        frame_size: app_mod.Size,
    ) app_mod.Surface.SurfaceError!void {
        const surface: *Surface = @ptrCast(@alignCast(context));
        try surface.present(pixels, frame_size);
    }

    pub fn size(surface: *const Surface) app_mod.Size {
        return .{
            .width = @floatFromInt(surface.width),
            .height = @floatFromInt(surface.height),
        };
    }

    /// Uploads one RGBA frame and shows it.
    pub fn present(
        surface: *Surface,
        pixels: []const u8,
        frame_size: app_mod.Size,
    ) app_mod.Surface.SurfaceError!void {
        if (pixels.len == 0) return app_mod.Surface.SurfaceError.PresentFailed;

        // Validate in floating point *before* casting: `@intFromFloat` on a
        // value outside the c_int range is UB in ReleaseFast and a panic in
        // safe modes, and the limit check used to run after the cast.
        if (!std.math.isFinite(frame_size.width) or !std.math.isFinite(frame_size.height)) {
            return app_mod.Surface.SurfaceError.PresentFailed;
        }
        const max_f: f32 = @floatFromInt(render_mod.max_dimension);
        if (frame_size.width > max_f or frame_size.height > max_f) {
            return app_mod.Surface.SurfaceError.PresentFailed;
        }

        const width: c_int = @intFromFloat(@round(frame_size.width));
        const height: c_int = @intFromFloat(@round(frame_size.height));
        if (width <= 0 or height <= 0) return app_mod.Surface.SurfaceError.PresentFailed;

        const expected = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
        if (expected > render_mod.max_bytes) {
            return app_mod.Surface.SurfaceError.PresentFailed;
        }
        if (pixels.len < expected) return app_mod.Surface.SurfaceError.PresentFailed;

        // The texture is recreated when it no longer matches the frame. The
        // comparison is against the size the texture was created with, not
        // against the window size: `syncSize()` updates the latter on its own,
        // so using it here would skip the recreation after every window-manager
        // resize and upload a frame of the wrong size.
        if (surface.textureNeedsResize(width, height)) {
            surface.resize(width, height) catch
                return app_mod.Surface.SurfaceError.PresentFailed;
        }

        const pitch: c_int = @intCast(@as(usize, @intCast(width)) * 4);
        if (!sdl.SDL_UpdateTexture(surface.texture, null, pixels.ptr, pitch)) {
            return app_mod.Surface.SurfaceError.PresentFailed;
        }

        _ = sdl.SDL_RenderClear(surface.renderer);
        _ = sdl.SDL_RenderTexture(surface.renderer, surface.texture, null, null);
        _ = sdl.SDL_RenderPresent(surface.renderer);
    }

    /// True when the streaming texture does not match a frame of this size and
    /// has to be recreated before the upload. Kept out of `present` so the
    /// decision can be exercised without a window or a renderer.
    fn textureNeedsResize(surface: *const Surface, width: c_int, height: c_int) bool {
        return width != surface.texture_width or height != surface.texture_height;
    }

    /// Recreates the streaming texture for a new window size.
    pub fn resize(surface: *Surface, width: c_int, height: c_int) Error!void {
        if (width <= 0 or height <= 0) return;

        if (surface.texture != null) sdl.SDL_DestroyTexture(surface.texture);
        surface.texture = null;
        surface.texture_width = 0;
        surface.texture_height = 0;

        surface.texture = sdl.SDL_CreateTexture(
            surface.renderer,
            sdl.SDL_PIXELFORMAT_RGBA32,
            sdl.SDL_TEXTUREACCESS_STREAMING,
            width,
            height,
        );
        if (surface.texture == null) return error.TextureCreationFailed;

        surface.width = width;
        surface.height = height;
        surface.texture_width = width;
        surface.texture_height = height;
    }

    /// Reads the size SDL currently reports for the window. Used when the window
    /// manager, not the application, performed the resize.
    pub fn syncSize(surface: *Surface) void {
        var width: c_int = 0;
        var height: c_int = 0;
        if (!sdl.SDL_GetWindowSize(surface.window, &width, &height)) return;
        if (width > 0 and height > 0) {
            surface.width = width;
            surface.height = height;
        }
    }

    pub fn show(surface: *Surface) void {
        _ = sdl.SDL_ShowWindow(surface.window);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "size conversion keeps the logical size" {
    var surface: Surface = .{
        .window = null,
        .renderer = null,
        .texture = null,
        .width = 800,
        .height = 600,
        .texture_width = 800,
        .texture_height = 600,
    };
    const size_value = surface.size();
    try std.testing.expectEqual(@as(f32, 800), size_value.width);
    try std.testing.expectEqual(@as(f32, 600), size_value.height);
    try std.testing.expect(size_value.isValid());
}

test "resize rejects non-positive sizes without touching SDL" {
    // Guard before any SDL call: an invalid size must not reach the API.
    var surface: Surface = .{
        .window = null,
        .renderer = null,
        .texture = null,
        .width = 10,
        .height = 10,
        .texture_width = 10,
        .texture_height = 10,
    };
    try surface.resize(0, 10);
    try surface.resize(10, -5);
    // Still the original size because both calls returned early.
    try std.testing.expectEqual(@as(c_int, 10), surface.width);
    try std.testing.expectEqual(@as(c_int, 10), surface.height);
    try std.testing.expectEqual(@as(c_int, 10), surface.texture_width);
    try std.testing.expectEqual(@as(c_int, 10), surface.texture_height);
}

test "vtable exposes the instance size through type erasure" {
    var surface: Surface = .{
        .window = null,
        .renderer = null,
        .texture = null,
        .width = 320,
        .height = 240,
        .texture_width = 320,
        .texture_height = 240,
    };
    const erased = surface.toSurface();
    const size_value = erased.size();
    try std.testing.expectEqual(@as(f32, 320), size_value.width);
    try std.testing.expectEqual(@as(f32, 240), size_value.height);
    _ = &surface;
}

test "the texture is resized when the window manager resizes the window" {
    // Regression for a segfault on resize (2027-01-01).
    //
    // `syncSize()` updated `width`/`height` from `SDL_GetWindowSize` without
    // touching the texture, and `present()` compared the incoming frame against
    // those same fields. They therefore always matched after a window-manager
    // resize, the texture was never recreated, and `SDL_UpdateTexture` read
    // `texture_height` rows out of a buffer built for the new, shorter frame —
    // a read past the end of the pixel buffer, crashing inside SDL's upload.
    //
    // The window size and the texture size have to be tracked independently.
    // No SDL call happens here: only the decision is exercised.
    var surface: Surface = .{
        .window = null,
        .renderer = null,
        .texture = null,
        .width = 640,
        .height = 420,
        .texture_width = 640,
        .texture_height = 420,
    };

    // A frame that matches the texture needs no recreation.
    try std.testing.expect(!surface.textureNeedsResize(640, 420));

    // The window manager resized the window and the frame followed it. The
    // window size now says 800x200 while the texture is still 640x420, so the
    // texture has to be recreated before the upload.
    surface.width = 800;
    surface.height = 200;
    try std.testing.expect(surface.textureNeedsResize(800, 200));

    // And the reverse direction is a resize too, even though it would not have
    // crashed: the frame would have been cropped instead.
    surface.width = 320;
    surface.height = 900;
    try std.testing.expect(surface.textureNeedsResize(320, 900));
}
