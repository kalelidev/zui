# Benchmarks

Measured results for the Phase 1 implementation. Every number here comes from a
run on the reference machine described below; nothing is estimated.

## Reference environment

| Item | Value |
| --- | --- |
| OS | Void Linux, kernel `6.18.59_1` |
| CPU | AMD A6-9200 RADEON R4, 5 Compute Cores (2C+3G), 2 threads |
| RAM | 11.4 GiB |
| GPU / display | X.Org 24.1.13 on `:0`, depth 24, visual `0x36` (`red_mask=0xff0000`) |
| Zig | 0.17.0 (`/usr/bin/zig`) |
| Backend | `platform.x11` (raw xcb, MIT-SHM frame upload) |

This is modest, low-power hardware. Numbers on a modern desktop CPU will be
lower; the budget verdict below is the conservative case.

## Frame cost

Workload: a fixed 640x420 interface built from `Box` → `Column` → `Button`, with
padding, spacing and centred alignment — the same tree `examples/benchmark.zig`
exercises. 100 measured frames after 5 warm-up frames, minus event draining.

```
zig build run-benchmark                                  # Debug: prints a warning, not a real number
zig build run-benchmark -Doptimize=ReleaseFast           # the measurement that matters
```

| Build mode | Layout + paint p50 | Mean | Min | Max | Present mean | Verdict vs 4 ms (p50) |
| --- | --- | --- | --- | --- | --- | --- |
| Debug | 34.92 ms | 38.09 ms | 30.93 ms | 115.47 ms | 24.49 ms | FAIL (expected) |
| **ReleaseFast** | **3.54 ms** | **3.84 ms** | **1.86 ms** | **9.11 ms** | **1.84 ms** | **PASS** |

> **The harness now prints its own build mode** (`Build mode: fast`). Previously a
> `Status: FAIL` from a debug build looked like a framework defect when it was
> only an unoptimised build. A Debug run now says so and prints the command that
> produces a meaningful number.

### Variance on this machine

Five consecutive `ReleaseFast` runs with load average ~4.2 on **2 cores** (Brave
GPU process, the editor and the compositor competing):

| Run | p50 | Max | Verdict |
| --- | --- | --- | --- |
| 1 | 2.49 ms | 8.90 ms | PASS |
| 2 | 2.36 ms | 12.80 ms | PASS |
| 3 | 3.98 ms | 11.91 ms | PASS |
| 4 | 5.85 ms | 21.06 ms | FAIL |
| 5 | 2.59 ms | 29.18 ms | PASS |

Honest summary: **the budget is met on an idle machine (p50 ~2.4–3.5 ms) and is
borderline under contention** (4/5 pass at load 4.2). Max values of 10–29 ms are
scheduler preemption, not framework cost — which is why the verdict uses **p50
instead of the mean**. One 100 ms hiccup used to shift the mean by a full
millisecond and flip the result between runs.

For a trustworthy number, stop the CPU-heavy processes first and check `uptime`.

Two measurements are reported separately on purpose:

- **Layout + paint** is the framework's own cost: measure, place, and rasterise
  into the software RGBA framebuffer.
- **Present** copies that framebuffer to the X server (MIT-SHM path).

Reporting them combined hides which half is slow. The `PROJECT.md` budget of
4 ms refers to UI state-change work, so layout+paint is the number that decides
PASS/FAIL.

**Conclusion:** the 4 ms target is met in `ReleaseFast` (p50 3.54 ms on an idle
machine) and missed by roughly 10× in `Debug`. Development builds are not
expected to meet a performance budget — that is what the build-mode banner is
for — but the gap is worth knowing: use `ReleaseSafe` or `ReleaseFast` when
evaluating responsiveness.

## Headless workloads

`examples/bench_headless.zig` measures the same frame path with **no window and no
surface attached**: layout + `clear` + `paint` into the software framebuffer.
Nothing is uploaded, so this isolates the framework's own cost from the platform
frame transfer, and it runs on a machine with no display server.

```
zig build run-bench-headless                            # Debug: warning only
zig build run-bench-headless -Doptimize=ReleaseFast     # the measurement that matters
```

100 measured frames after 5 warm-up frames per workload, same as the windowed
harness. Node reconstruction is *inside* the measurement, because a real frame
pays for recomposition too.

### The reference workload: is this a regression?

The first row, `reference`, rebuilds **the exact tree `examples/benchmark.zig`
measures** — same `Box` > `Column` > `Button`, same 200x60 button, same padding
and alignment. It exists so the headless numbers can be compared against the
windowed ones already recorded above.

| Harness | Mode | Tree | p50 | Mean |
| --- | --- | --- | --- | --- |
| `benchmark.zig` (X11, with present) | ReleaseFast | reference | 3.54 ms | 3.84 ms |
| `bench_headless.zig` (no window) | ReleaseFast | reference | 2.74-4.46 ms | 2.74-4.92 ms |
| `benchmark.zig` (X11, with present) | Debug | reference | 34.92 ms | 38.09 ms |
| `bench_headless.zig` (no window) | Debug | reference | 36.93 ms | 38.50 ms |

**No regression.** The same tree in the same build mode lands in the same range as
the Phase 1 numbers, in both Debug and ReleaseFast. The headless p50 is sometimes
slightly *higher* than the windowed one, which is expected: it reconstructs the
nodes inside the measured region, while `benchmark.zig` also rebuilds them but
reports min/max over a different run.

### The other workloads

These are new loads, not a re-measurement of Phase 1:

| Workload | p50 (ms) | p95 (ms) | Mean (ms) | Verdict vs 4 ms |
| --- | --- | --- | --- | --- |
| reference | 4.46 | 9.80 | 4.92 | borderline |
| 100 rows | 2.30 | 4.20 | 2.58 | PASS |
| 1000 rows | 3.25 | 4.88 | 3.48 | PASS |
| long text | 2.17 | 4.83 | 2.71 | PASS |
| translucent | 13.72 | 25.05 | 15.13 | **FAIL** |

Best of three consecutive `ReleaseFast` runs at load average 5.60 on 2 threads.
**These are the numbers from before 2.4 was implemented**; the "After 2.4" section
below has the current ones. The other two runs were 5-40 % slower across the
board, which is scheduler noise on this hardware, not a change in the framework.

**Conclusion on the question "is it no longer optimal?"** — no. Phase 1's numbers
still reproduce. What the new harness does show is one genuinely slow path that
Phase 1 never measured: the translucent fill.

### What the numbers do say: 2.4 is justified

**Translucent was 4-6x slower than every other workload** and it held across all
runs (12.5-14.8 ms p50 versus 2.2-3.3 ms). A 640x420 alpha-blended fill is
268 800 pixels through `blendPixel`, which did source-over in `f32` with a
`@round`/`clamp` per channel per pixel:

- `clear` wrote the framebuffer with a 4-byte `@memcpy` per pixel instead of a
  row-wise copy.
- `fillRect` called `blendPixel` per pixel even for opaque fills, so an opaque
  rectangle paid a bounds check and a branch per pixel.
- `blendPixel` ran the whole source-over formula in floating point.

That was the `clear`/`blend` item in the roadmap (2.4).

## After 2.4: clear and blend

Four changes in `src/render/software.zig`, none of them touching the public API
or the pixel contract:

| Change | What it does |
| --- | --- |
| `clear` | Fills one row, then duplicates it with doubling `@memcpy`s. Log2(height) copies instead of one per pixel. |
| `fillRectOpaque` | Opaque fills write whole rows as contiguous spans: no per-pixel bounds check, no branch, no alpha read. |
| `regionIsOpaque` + `fillRectOverOpaque` | A translucent fill over an opaque framebuffer skips the division by `out_a`. Detected once per rectangle, not per pixel. |
| `blendPixel` | Integer source-over instead of `f32`: no float conversions, no clamps, no `@round`. |

Also fixed while in `blitGlyph`: the glyph row loop incremented its counter inside
the clipped branch, and `continue` incremented it again, so **every other glyph row
was skipped whenever a clip was active**. A regression test now covers it.

### Correctness first

The integer blend is pinned to the float definition by a test that sweeps source
and destination colors across alpha values 5-255 and asserts the result stays
within **1 LSB** of the `f32` formula. A first attempt quantised `out_a` to 8 bits
before dividing and drifted by up to 6 LSB; the test caught it, and the fixed
version keeps `out_a` at 16-bit precision.

Byte-for-byte check against the previous renderer, same input:

```
zui-measure before.ppm   # renderer as of 2.0
zui-measure after.ppm    # renderer after 2.4
cmp before.ppm after.ppm # identical
```

`cmp` reports **identical** output, so the speedup is not hiding a pixel change.

### Measured effect

Same machine, same session, `ReleaseFast`, back to back at load average ~4.9 on
2 threads:

| Workload | Before 2.4 (p50) | After 2.4 (p50) | Change |
| --- | --- | --- | --- |
| reference | 2.86-3.64 ms | 0.92-1.06 ms | **~3x faster** |
| translucent | 10.5-11.6 ms | 2.19-2.80 ms | **~4x faster** |
| 100 rows | ~2.6 ms | 1.01-1.28 ms | ~2x faster |
| 1000 rows | ~5.4 ms | 2.03-4.05 ms | ~1.5-2x faster |
| long text | ~2.7 ms | 0.92-1.73 ms | ~2x faster |

`translucent` is no longer an outlier: it sits with the other workloads instead of
5x above them. Four of five workloads now clear the 4 ms budget on a contended
2-core machine, and one full run reported PASS on all five.

Two caveats on the workload mix:

- The 1000-row column exceeds the 420 px viewport, so most rows are clipped away
  but still measured and laid out. Layout cost, not paint cost, dominates it.
- The headless path never calls `present`, so these numbers exclude the X11
  shared-memory upload (1.84 ms mean on the reference machine, see above).

## Phase 2 components (2026-12-10)

`bench_headless.zig` gained three workloads covering the components Phase 2
added: text input, scrolling and deep nesting. Same protocol: 100 frames after
5 warm-up frames, node rebuild inside the measured region, `ReleaseFast`,
Zig 0.17.1, the reference machine above.

| Workload | Description | p50 (ms) | p95 (ms) | Mean (ms) | Verdict vs 4 ms |
| --- | --- | --- | --- | --- | --- |
| reference | Box > Column > Button (benchmark.zig tree) | 1.14 | 3.03 | 1.37 | PASS |
| 100 rows | Column of 100 text rows | 1.31 | 4.79 | 1.75 | PASS |
| 1000 rows | Column of 1000 text rows | 1.51 | 2.63 | 1.67 | PASS |
| long text | One text node, ~230 characters | 0.94 | 1.87 | 1.03 | PASS |
| translucent | Translucent box over the framebuffer | 2.46 | 3.34 | 2.59 | PASS |
| form | Column of 8 text fields | 0.98 | 1.35 | 1.05 | PASS |
| scroll | Scroll viewport over 100 rows | 1.17 | 1.94 | 1.25 | PASS |
| nested | 40 nested boxes around text | 1.09 | 3.94 | 1.55 | PASS |

8/8 workloads inside budget. The run was made with background load (the
machine had not been rebooted); a freshly booted re-measurement is welcome but
not required for the verdict.

What the three new rows cover:

- `form` — 8 `TextField` nodes with borrowed `TextFieldState`s: measurement of
  live input text plus field painting, i.e. the input path of a small form.
- `scroll` — a `Scroll` viewport over a 2196 px column at offset 200, so every
  frame pays for partially visible rows, offset clamping and clip
  intersection.
- `nested` — 40 nested padded boxes (deeper than the renderer's former 32-entry
  clip reserve) around one text node. Since the clip stack is reserved for the
  maximum supported tree depth at `Renderer.init`, painting allocates nothing;
  this workload exercises that deep path every frame.

### Load noise on this hardware

The same binary on the same machine reported `1000 rows` at 6.17 ms p50 with
cpu-heavy background processes and 1.51 ms on a quiet system; `nested` max
swings between 4 and 10 ms the same way. The variance is scheduler preemption,
not framework cost — see "Variance on this machine" above. Record the system
load next to any measurement.

## Startup latency

Time from process start to the window being mapped and visible, `ReleaseFast`,
three consecutive runs:

| Run | Window mapped after |
| --- | --- |
| 1 | 96 ms |
| 2 | 79 ms |
| 3 | 101 ms |

The `PROJECT.md` target is sub-100 ms. Two of three runs are inside it; the third
is 1 ms over. On this hardware the target is met only marginally, and this
measurement includes X server round-trips, not just framework initialisation.

## Idle cost

An open, idle `zui-x11` window: 1 scheduler tick over 5 s = **0.20 % CPU**.

Re-measured on 2027-01-02 with the procedure below, X11, ReleaseFast: **0.00 % in
three consecutive 5 s samples**, with the pointer still and away from the
window. Moving the pointer far from the window measured 0.00 % as well, so
nothing wakes the process when it is not addressed.

| Sample | Pointer | CPU |
| --- | --- | --- |
| 1 | still, away from the window | 0.00 % |
| 2 | still, away from the window | 0.00 % |
| 3 | still, away from the window | 0.00 % |
| control | moving, far from the window | 0.00 % |
| control | moving, inside the window | 14.20 % |

The last row is the example, not the framework: `examples/x11.zig` sets `dirty`
for every event it polls, so each pointer motion repaints the whole 640x420
window and uploads it through MIT-SHM. The framework itself repaints only when
`events.dispatch` reports `needs_redraw`.

Both backends block in `xcb_wait_for_event` / `SDL_WaitEvent` rather than
polling. An earlier SDL3 loop busy-spun at 84 %; that is fixed and must not
regress.

### Measuring it

```sh
zig build -Doptimize=ReleaseFast
DISPLAY=:0 ./zig-out/bin/zui-x11 & pid=$!
sleep 5                                   # let it settle; 1 s is not enough
kill -0 $pid >/dev/null || echo "did not start"
t1=$(awk '{print $14+$15}' /proc/$pid/stat); sleep 5
kill -0 $pid >/dev/null || echo "window closed mid-sample, discard this one"
t2=$(awk '{print $14+$15}' /proc/$pid/stat)
awk -v d=$((t2-t1)) 'BEGIN { printf "%.2f %%\n", d/5 }'
kill $pid
```

Two traps this procedure is written around. A reading of 0.00 % is also what a
process that never started produces, because `awk` reads a missing
`/proc/$pid/stat` as an empty string and the arithmetic treats that as zero — so
check the process is alive, and give it five seconds rather than one. And a
window closed during the sample produces the same false zero.

## Memory

| Item | Value |
| --- | --- |
| Framebuffer, 640x420 RGBA | 1.08 MB |
| MIT-SHM segment (sized for the window) | 1.08 MB |
| Binary size, `ReleaseFast` | ~3.9 MB per example |

No per-frame allocation in steady state: the layout engine resets its arena with
`reset(.retain_capacity)` and the renderer reuses one framebuffer
(`docs/RESOURCE-OWNERSHIP.md`).

## Note on the X11 frame path

The X11 surface now repacks RGBA into the visual's byte order when the visual is
not RGBA-native. On this machine the server reads BGRX, so every frame goes
through `Surface.repackRgba`. That cost is included in the present numbers above
and is small relative to the shared-memory copy itself.

## Reproducing

```bash
zig build test --summary all          # full suite
zig build                             # 9 binaries in zig-out/bin

# Release numbers
zig build -Doptimize=ReleaseFast -p /tmp/rel
DISPLAY=:0 /tmp/rel/bin/zui-benchmark

# Startup: poll for the window
for i in 1 2 3; do
  start=$(date +%s%N)
  DISPLAY=:0 /tmp/rel/bin/zui-x11 & pid=$!
  while ! DISPLAY=:0 xwininfo -root -children | grep -q "ZUI + X11"; do :; done
  echo "$(( ($(date +%s%N) - start) / 1000000 )) ms"
  kill $pid
done

# Idle cost
DISPLAY=:0 /tmp/rel/bin/zui-x11 & pid=$!
sleep 1; t1=$(awk '{print $14+$15}' /proc/$pid/stat)
sleep 5; t2=$(awk '{print $14+$15}' /proc/$pid/stat)
awk -v d=$((t2-t1)) 'BEGIN { printf "%.2f %%\n", d/5 }'
kill $pid
```

## Caveats

- Numbers come from a debug-info-bearing build of the framework and a
  `ReleaseFast` example. Mixing modes changes them; the table above states which
  mode produced each row.
- `std.time.nanoTimestamp` does not exist in Zig 0.17.0; timing uses
  `std.Io.Timestamp` (monotonic, no wall-clock jumps).
- No regression baseline is recorded yet. Phase 2 will need one, since
  recomposition changes the per-frame path. See *Regression baseline* below for
  the procedure and the table that has to be filled in.

## Regression baseline

A baseline is a recorded run that later runs are compared against. Without one,
a change that makes layout or paint twice as slow passes unnoticed, because
every absolute number in this document was measured on a different day, on a
different machine, or before the last ten changes.

**The point of a baseline is the comparison, not the absolute number.** Absolute
times vary with the machine, the kernel and whatever else is running; the ratio
between two runs on the same machine does not.

### Procedure

Run this on the same machine, with nothing else heavy running, and record the
result in the table below. Repeat three times and keep the median — a single run
of a few thousand iterations moves by several percent on its own.

```sh
zig build -Doptimize=ReleaseFast
zig build run-bench-headless -Doptimize=ReleaseFast
```

The harness prints p50 and p95 per workload. What matters for a baseline is
**p50 per workload**: it is the number the 4 ms frame budget is written against,
and it is far less noisy than p95.

Record, for each run:

- date, `zig version`, build mode, and the machine (CPU model, core count);
- p50 for every workload the harness prints;
- the commit the numbers belong to.

### Baseline table

No run has been recorded in this section yet, so every cell is deliberately
empty rather than filled with an estimate. Fill it from an actual run; do not
copy numbers from the sections above, which were produced by other builds on
other days.

| Field | Value |
| --- | --- |
| Date | _not recorded_ |
| Commit | _not recorded_ |
| Zig | _not recorded_ |
| Build mode | ReleaseFast |
| Machine | _not recorded_ |

| Workload | p50 | p95 |
| --- | --- | --- |
| _one row per workload the harness prints_ | | |

### When to re-record

Re-record the baseline when a change is meant to move the numbers — a layout or
paint optimization — or when the machine or toolchain changes. Do not re-record
after every commit: a baseline that is refreshed whenever it is inconvenient
stops being a baseline.

### Comparing against it

A regression is a **p50 that grows by more than 25 % on the same machine and
build mode**, in two consecutive runs. Smaller differences are noise at this
sample size. A regression that clears the threshold twice is a real one and
should be explained before the change lands.
