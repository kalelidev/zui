//! SDL3 backend: initialization, window lifetime and event polling.
//!
//! The backend owns the SDL video subsystem, the window surface and the running
//! flag. Applications drive it with `init`, `pollEvent`, `present` and `deinit`
//! and never see an SDL type.

const std = @import("std");
const app_mod = @import("zui").app;
const events_mod = @import("zui").events;
const sdl = @import("sdl3.zig");
const surface_mod = @import("surface.zig");
const event_loop_mod = @import("event_loop.zig");

pub const Surface = surface_mod.Surface;
pub const Translation = event_loop_mod.Translation;

pub const Error = error{
    /// SDL could not initialize its video subsystem.
    SdlInitFailed,
    /// The installed SDL3 has a different major version than the committed
    /// binding was generated against. The binding declares `extern` signatures
    /// that the linker cannot type-check, so a mismatch would surface later as
    /// a crash instead of a build error.
    SdlVersionMismatch,
    OutOfMemory,
    WindowCreationFailed,
    RendererCreationFailed,
    TextureCreationFailed,
};

/// Owns the SDL video subsystem and the window.
pub const Runtime = struct {
    surface: *Surface,
    /// Set once the platform asked the application to stop. The application is
    /// still free to keep running: this is a request, not an exit.
    should_close: bool = false,
    /// Set when the window has to be painted again (expose, resize). Read it
    /// with `takeRedraw`, which clears it; this is the same contract the X11
    /// backend offers, so a program can swap one for the other.
    needs_redraw: bool = true,

    /// Starts SDL's video subsystem and opens the window.
    pub fn init(title: [*c]const u8, width: c_int, height: c_int) Error!Runtime {
        // `sdl3.zig` is generated and committed, so it keeps the signatures of
        // whichever SDL3 release produced it. Check the runtime major version
        // before touching anything: a mismatch would otherwise fail inside a
        // call that the compiler has no way to verify.
        const runtime_version = sdl.SDL_GetVersion();
        if (sdl.SDL_VERSIONNUM_MAJOR(runtime_version) != sdl.SDL_MAJOR_VERSION) {
            std.debug.print(
                "zui: the SDL3 binding was generated for SDL {d}, but the loaded library reports " ++
                    "{d}.{d}.{d}. Regenerate src/platform/sdl3/sdl3.zig; see docs/UPGRADING.md.\n",
                .{
                    sdl.SDL_MAJOR_VERSION,
                    sdl.SDL_VERSIONNUM_MAJOR(runtime_version),
                    sdl.SDL_VERSIONNUM_MINOR(runtime_version),
                    sdl.SDL_VERSIONNUM_MICRO(runtime_version),
                },
            );
            return error.SdlVersionMismatch;
        }

        if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInitFailed;

        // From here on every failure path must undo the SDL init.
        const surface = surface_mod.Surface.init(title, width, height) catch |err| {
            sdl.SDL_Quit();
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.WindowCreationFailed => error.WindowCreationFailed,
                error.RendererCreationFailed => error.RendererCreationFailed,
                error.TextureCreationFailed => error.TextureCreationFailed,
            };
        };

        surface.show();

        return .{ .surface = surface };
    }

    /// Destroys the window and shuts SDL down. Call exactly once.
    pub fn deinit(runtime: *Runtime) void {
        runtime.surface.deinit();
        sdl.SDL_Quit();
    }

    /// Hands the platform surface to the application runtime so `present`
    /// reaches the window.
    pub fn attach(runtime: *Runtime, app: *app_mod.App) void {
        app.attachSurface(runtime.surface.toSurface());
    }

    /// Returns the next framework event, or null when the queue is drained.
    ///
    /// SDL events the framework does not model are skipped, not returned, so a
    /// caller looping until null sees only meaningful input. A close request is
    /// reported both as `.close_requested` and through `should_close`.
    pub fn pollEvent(runtime: *Runtime) ?events_mod.Event {
        var native: sdl.SDL_Event = undefined;

        while (sdl.SDL_PollEvent(&native)) {
            if (runtime.handleNative(&native)) |event| return event;
        }

        // The window manager may have resized the window while we were idle;
        // re-read the size so the next frame lays out at the right dimensions.
        runtime.surface.syncSize();
        return null;
    }

    /// Blocks until SDL delivers an event, then returns it.
    ///
    /// This is what an idle application uses: the thread sleeps inside SDL's
    /// event wait instead of spinning, so a window with no input costs no CPU.
    /// Returns null when the window is going away or a close was requested.
    ///
    /// The `should_close` check is load-bearing, for the same reason as in the
    /// X11 backend: a quit request translates to no framework event, so without
    /// it the loop would wait again and never let the caller observe the request.
    pub fn waitEvent(runtime: *Runtime) ?events_mod.Event {
        var native: sdl.SDL_Event = undefined;

        while (!runtime.should_close) {
            if (!sdl.SDL_WaitEvent(&native)) {
                runtime.should_close = true;
                return null;
            }
            if (runtime.handleNative(&native)) |event| return event;
        }
        return null;
    }

    /// Applies the side effects of one native event and returns the framework
    /// event it produced, if any.
    fn handleNative(runtime: *Runtime, native: *sdl.SDL_Event) ?events_mod.Event {
        const translation = event_loop_mod.translate(native);
        if (translation.quit) runtime.should_close = true;
        if (translation.needs_redraw) runtime.needs_redraw = true;
        return translation.event;
    }

    pub fn size(runtime: *Runtime) app_mod.Size {
        return runtime.surface.size();
    }

    /// True while the platform has not asked to close.
    pub fn running(runtime: *const Runtime) bool {
        return !runtime.should_close;
    }

    /// True when the frame buffer must be repainted, and clears the flag.
    ///
    /// Repaint requests also travel as an `.expose_requested` or `.resized`
    /// event, so a loop that dispatches every event it receives repaints without
    /// calling this. It exists for loops that decide on their own when to draw,
    /// and because the X11 backend has always offered it: without it here the
    /// two backends were not interchangeable, which `src/platform/platform.zig`
    /// and `README.md` both claim they are.
    pub fn takeRedraw(runtime: *Runtime) bool {
        const needed = runtime.needs_redraw;
        runtime.needs_redraw = false;
        return needed;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "should_close defaults to false" {
    // A window cannot be created here (no display), so the observable default
    // the loop depends on is checked directly.
    const runtime: Runtime = .{ .surface = undefined };
    try std.testing.expect(!runtime.should_close);
    try std.testing.expect(runtime.running());
}

test "a fresh runtime starts needing its first frame" {
    // Same reasoning as above: no window is created, only the loop state is
    // checked. The flag starts set so that the first frame is always drawn,
    // which is what the X11 backend does too.
    const runtime: Runtime = .{ .surface = undefined };
    try std.testing.expect(runtime.needs_redraw);
}

test "takeRedraw reports a pending repaint once and then clears it" {
    var runtime: Runtime = .{ .surface = undefined, .needs_redraw = false };

    try std.testing.expect(!runtime.takeRedraw());

    runtime.needs_redraw = true;
    try std.testing.expect(runtime.takeRedraw());
    // Reading it cleared the request: the next frame is not forced.
    try std.testing.expect(!runtime.takeRedraw());
}
