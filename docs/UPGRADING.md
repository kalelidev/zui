# Upgrading Native Dependencies

ZUI ships its own C bindings as generated Zig source. They are **pinned**: the
committed files declare the exact library versions that were installed when they
were generated. When the system libraries change, the bindings do not follow
automatically, and nothing warns you at build time.

This document is the procedure to follow after upgrading SDL3, libxcb, or any of
the xcb helper libraries.

## Why the bindings are vendored

Zig 0.17.1 **does not provide `@cImport`**:

```
$ zig build-exe test.zig
test.zig:1:11: error: invalid builtin function: '@cImport'
```

Importing the system headers at build time is therefore not an option. Running
`zig translate-c` and committing its output is the only available path. Each
generated unit is a standalone translation unit, which is also why it declares
its own opaque `struct_xcb_connection_t` and needs the two cast helpers in
`src/platform/x11/`.

## The silent failure mode

The bindings are plain Zig declarations of `extern fn` and `extern struct`. If
the installed shared library disagrees with them, the compiler sees nothing
wrong and the build succeeds. The failure appears at runtime instead, as a crash
or as corrupted behaviour, with no link error pointing at the cause.

One guard exists: the SDL3 backend compares `SDL_GetVersion()` against the
compiled-in `SDL_MAJOR_VERSION` during `Runtime.init` and refuses to start on a
major mismatch. There is no equivalent check for the xcb libraries.

## Versions currently pinned

Verified on 2026-11-16 against this machine. SDL3 was re-verified on 2027-01-01
after a system upgrade moved it from 3.4.18 to 3.4.22 and the binding was
regenerated with the procedure below.

| Library | Binding declares | System provides |
| --- | --- | --- |
| SDL3 | 3.4.22 (`SDL_MICRO_VERSION`) | 3.4.22 |
| libxcb | — | 1.17.0 |
| xcb-shm | — | 1.17.0 |
| xcb-image | — | 0.4.1 |
| xcb-keysyms | — | 0.4.1 |

The 2027-01-01 run of `zig build test` reported only the SDL3 row as drifted and
nothing for the xcb libraries, so those three rows still match and were left
untouched. The match is currently exact. That is a state to maintain, not a
property the project guarantees.

## Regenerating the bindings

Run these from the repository root after upgrading a library. Every command below
was executed while writing this document and reproduces the committed file byte
for byte on the pinned versions.

### xcb (core protocol)

```bash
INC=$(pkg-config --variable=includedir xcb)
zig translate-c $(pkg-config --cflags --libs xcb) \
    "$INC/xcb/xcb.h" > src/platform/x11/xcb.zig
```

### xcb-image (offscreen rendering)

```bash
INC=$(pkg-config --variable=includedir xcb)
zig translate-c $(pkg-config --cflags --libs xcb-image) \
    "$INC/xcb/xcb_image.h" > src/platform/x11/xcb-image.zig
```

### xcb-shm (shared memory rendering)

```bash
INC=$(pkg-config --variable=includedir xcb)
zig translate-c $(pkg-config --cflags --libs xcb-shm) \
    "$INC/xcb/shm.h" > src/platform/x11/xcb-shm.zig
```

### xcb-keysyms (key mapping)

```bash
INC=$(pkg-config --variable=includedir xcb)
zig translate-c $(pkg-config --cflags --libs xcb-keysyms) \
    "$INC/xcb/xcb_keysyms.h" > src/platform/x11/xcb-keysyms.zig
```

### SDL3

SDL3 needs the plain include paths. Passing `pkg-config --cflags`
unconditionally adds `-D_REENTRANT`, which makes the output differ from the
committed file by three lines (`__pic__`, `__PIC__`, `_REENTRANT`). Those
declarations are harmless, but they make every future diff noisy, so prefer the
form below.

```bash
INC=$(pkg-config --variable=includedir sdl3)
zig translate-c -I"$INC" -I"$INC/libdecor-0" "$INC/SDL3/SDL.h" \
    > src/platform/sdl3/sdl3.zig
```

`libdecor-0` is required because the SDL3 headers reach it through
`SDL_video.h` on a Wayland-enabled build. Without it the translation fails.

## What to verify afterwards

1. **The regeneration was a no-op before the upgrade.** If you regenerate on the
   pinned versions, `git diff` must be empty. A non-empty diff on unchanged
   libraries means the command line drifted from the one recorded here; fix that
   before attributing any difference to the new version.

2. **The version markers moved as expected.** Check that the new file reports the
   new version:

   ```bash
   rg -n 'SDL_MICRO_VERSION = ' src/platform/sdl3/sdl3.zig
   ```

3. **It compiles and the tests still pass.**

   ```bash
   zig build
   zig build test
   ```

   A binding change that breaks compilation usually means a struct field or
   constant changed name. A binding change that compiles but breaks at runtime
   usually means a struct grew or reordered its fields.

4. **Both backends still open a window.** Tests never touch a display, so they
   cannot catch an ABI break in the Surface layer:

   ```bash
   zig build run-x11
   zig build run-sdl3
   ```

   For X11, confirm the SHM path is taken rather than the `put_image` fallback.
   A silent fallback still paints correctly but loses the performance the backend
   exists for.

5. **Resize and close still work.** These exercise `syncSize()` and the event
   translation layer, which depend on XCB event struct layouts.

## If the translation produces a very different file

Large structural changes in the generated output mean the upstream headers
changed shape. Review the diff instead of committing it blindly: opcodes,
`extern struct` field order and event layouts are ABI, and a mismatch produces
memory corruption rather than a compile error.

## Checking for drift

`tools/check-bindings.sh` compares the pinned versions against the installed
libraries and reports any drift instead of failing silently (Decision 019):

```bash
zig build check-bindings    # full table; exits 1 on any mismatch
zig build test              # runs it in --warn mode: silent when everything matches
```

How it works:

- The SDL3 version is read from the `SDL_*_VERSION` markers inside the committed
  `src/platform/sdl3/sdl3.zig`, so the binding itself is the source of truth.
- The xcb libraries carry no version markers in their translations and are
  compared against the pinned table inside the script — keep it in sync with
  the table in this document (the script cross-checks its own SDL3 value
  against the binding markers and reports the table itself as `STALE` when the
  two disagree).
- Versions are read from `pkg-config --modversion`. When `pkg-config` is
  missing, the check reports that it was skipped.
- The `--warn` mode hooked into `zig build test` prints only problem lines and
  never fails the suite, so a system library upgrade surfaces at the next test
  run without breaking unrelated work. `zig build check-bindings` is the
  strict form for release checks and CI.

A `STALE` or `MISSING` line means the committed translation no longer matches
the system. Follow the regeneration procedure above, then update the pinned
table in both this document and the script.
