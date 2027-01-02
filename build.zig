const std = @import("std");

/// ZUI build configuration.

/// Two kinds of module, with separate link profiles:
///
///   * `zui`      — the framework core. Pure Zig, no system libraries. Its tests
///                  run anywhere, including a machine with no display.
///   * `platform` — OS integration. Links SDL3, xcb and libc. Imported only by
///                  programs that want a window; the core never reaches it.
///
/// Keeping the graphics stack out of `zui` means `zig build test` cannot silently
/// depend on a display server.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ------------------------------------------------------------------
    // Módulo `zui`: núcleo sin dependencias de sistema
    // ------------------------------------------------------------------
    const zui_mod = b.addModule("zui", .{
        .root_source_file = b.path("src/zui.zig"),
        .target = target,
        .optimize = optimize,
    });

    // ------------------------------------------------------------------
    // Módulo `platform`: integración con el SO
    // ------------------------------------------------------------------
    const platform_mod = b.addModule("platform", .{
        .root_source_file = b.path("src/platform/platform.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui_mod }},
    });

    // SDL3: ventana X11/Wayland detrás de una sola API.
    platform_mod.linkSystemLibrary("SDL3", .{});
    // XCB: backend propio sin dependencias de terceros.
    platform_mod.linkSystemLibrary("xcb", .{});
    platform_mod.linkSystemLibrary("xcb-shm", .{});
    platform_mod.linkSystemLibrary("xcb-keysyms", .{});
    platform_mod.linkSystemLibrary("xcb-image", .{});

    // El backend X11 declara `shmget`/`shmdt`/`shmctl` como `extern "c"` y usa
    // `std.heap.c_allocator`, así que este flag siempre fue necesario: cualquier
    // programa que importe `platform` no compila sin él.
    platform_mod.link_libc = true;

    // ------------------------------------------------------------------
    // Tests del núcleo (sin display, sin SDL, sin X11)
    // ------------------------------------------------------------------
    const core_tests = b.addTest(.{ .root_module = zui_mod });
    const run_core_tests = b.addRunArtifact(core_tests);

    // ------------------------------------------------------------------
    // Tests de la plataforma (enlazan SDL3 y xcb; no abren ventana)
    // ------------------------------------------------------------------
    const platform_tests = b.addTest(.{ .root_module = platform_mod });
    const run_platform_tests = b.addRunArtifact(platform_tests);

    const test_step = b.step("test", "Run the core and platform test suites");
    test_step.dependOn(&run_core_tests.step);
    test_step.dependOn(&run_platform_tests.step);

    // ------------------------------------------------------------------
    // Check de bindings (Decision 019): compara las versiones pineadas de
    // los bindings SDL3/xcb contra las libs instaladas del sistema, para
    // que un `zig translate-c` viejo se reporte en vez de fallar en
    // silencio. `zig build test` solo avisa (--warn, nunca falla);
    // `zig build check-bindings` es estricto y sale con código 1 si hay
    // diferencia de versiones. Ver docs/UPGRADING.md.
    // ------------------------------------------------------------------
    const bindings_warn = b.addSystemCommand(&.{ "sh", "tools/check-bindings.sh", "--warn" });
    test_step.dependOn(&bindings_warn.step);

    const bindings_check = b.addSystemCommand(&.{ "sh", "tools/check-bindings.sh" });
    b.step("check-bindings", "Compare the pinned SDL3/xcb bindings against the installed libraries")
        .dependOn(&bindings_check.step);

    // ------------------------------------------------------------------
    // Estado global oculto: el núcleo no debe tener `var` de ámbito de
    // módulo (AGENTS.md, docs/CONVENTIONS.md). Igual que check-bindings,
    // `zig build test` solo avisa y `zig build check-globals` es estricto.
    // ------------------------------------------------------------------
    const globals_warn = b.addSystemCommand(&.{ "sh", "tools/check-globals.sh", "--warn" });
    test_step.dependOn(&globals_warn.step);

    const globals_check = b.addSystemCommand(&.{ "sh", "tools/check-globals.sh" });
    b.step("check-globals", "Fail when the core module holds hidden global mutable state")
        .dependOn(&globals_check.step);

    // ------------------------------------------------------------------
    // Ejemplo sin display: `zui-image` escribe un PPM
    // ------------------------------------------------------------------
    const image_exe = b.addExecutable(.{
        .name = "zui-image",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/image.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui_mod }},
        }),
    });

    const run_image = b.addRunArtifact(image_exe);
    run_image.addPassthruArgs();
    b.step("image", "Render the example interface to a PPM image")
        .dependOn(&run_image.step);

    // ------------------------------------------------------------------
    // Benchmark headless: mide el costo sin necesidad de ventana
    // ------------------------------------------------------------------
    const bench_headless_exe = b.addExecutable(.{
        .name = "zui-bench-headless",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/bench_headless.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui_mod }},
        }),
    });

    const run_bench_headless = b.addRunArtifact(bench_headless_exe);
    b.step("run-bench-headless", "Run the headless benchmark (no display needed)")
        .dependOn(&run_bench_headless.step);
    b.installArtifact(bench_headless_exe);

    // ------------------------------------------------------------------
    // Ejemplos con ventana
    // ------------------------------------------------------------------
    const Example = struct {
        name: []const u8,
        source: []const u8,
        description: []const u8,
    };

    const examples = [_]Example{
        .{ .name = "zui-sdl3", .source = "examples/sdl3.zig", .description = "SDL3 window example" },
        .{ .name = "zui-x11", .source = "examples/x11.zig", .description = "X11/xcb window example" },
        .{ .name = "zui-lowercase", .source = "examples/lowercase.zig", .description = "Lowercase font demonstration" },
        .{ .name = "zui-measure", .source = "examples/measure.zig", .description = "Text measurement demonstration" },
    };

    for (examples) |example| {
        const exe = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(example.source),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zui", .module = zui_mod },
                    .{ .name = "platform", .module = platform_mod },
                },
            }),
        });

        // Building needs no display; running does. They are separate steps so
        // `zig build` works on a headless machine and CI.
        const build_step_name = if (std.mem.eql(u8, example.name, "zui-sdl3")) "sdl3" else if (std.mem.eql(u8, example.name, "zui-x11")) "x11" else if (std.mem.eql(u8, example.name, "zui-measure")) "measure" else "lowercase";
        b.step(build_step_name, b.fmt("Build the {s}", .{example.description}))
            .dependOn(&exe.step);

        const run_step_name = if (std.mem.eql(u8, example.name, "zui-sdl3")) "run-sdl3" else if (std.mem.eql(u8, example.name, "zui-x11")) "run-x11" else if (std.mem.eql(u8, example.name, "zui-measure")) "run-measure" else "run-lowercase";
        const run = b.addRunArtifact(exe);
        b.step(run_step_name, b.fmt("Run the {s} (needs a display)", .{example.description}))
            .dependOn(&run.step);

        b.installArtifact(exe);
    }

    // ------------------------------------------------------------------
    // Ejemplo contador interactivo
    // ------------------------------------------------------------------
    const counter_exe = b.addExecutable(.{
        .name = "zui-counter",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/counter.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zui", .module = zui_mod },
                .{ .name = "platform", .module = platform_mod },
            },
        }),
    });

    const run_counter = b.addRunArtifact(counter_exe);
    b.step("run-counter", "Run the counter (needs a display)")
        .dependOn(&run_counter.step);
    b.installArtifact(counter_exe);

    // ------------------------------------------------------------------
    // Benchmark harness: mide el costo de actualizar el contador
    // ------------------------------------------------------------------
    const bench_exe = b.addExecutable(.{
        .name = "zui-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/benchmark.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zui", .module = zui_mod },
                .{ .name = "platform", .module = platform_mod },
            },
        }),
    });

    const run_bench = b.addRunArtifact(bench_exe);
    b.step("run-benchmark", "Run the benchmark (needs a display)")
        .dependOn(&run_bench.step);
    b.installArtifact(bench_exe);

    // ------------------------------------------------------------------
    // Ejemplo del README: se compila para que el fragmento publicado no mienta
    // ------------------------------------------------------------------
    const readme_exe = b.addExecutable(.{
        .name = "zui-readme",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/readme.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zui", .module = zui_mod },
                .{ .name = "platform", .module = platform_mod },
            },
        }),
    });

    const run_readme = b.addRunArtifact(readme_exe);
    b.step("run-readme", "Run the example printed in README.md (needs a display)")
        .dependOn(&run_readme.step);
    b.installArtifact(readme_exe);

    // ------------------------------------------------------------------
    // Ejemplo de texto multi-línea
    // ------------------------------------------------------------------
    const multiline_exe = b.addExecutable(.{
        .name = "zui-multiline",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/multiline.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zui", .module = zui_mod },
                .{ .name = "platform", .module = platform_mod },
            },
        }),
    });

    const run_multiline = b.addRunArtifact(multiline_exe);
    b.step("run-multiline", "Run the multi-line text example (needs a display)")
        .dependOn(&run_multiline.step);
    b.installArtifact(multiline_exe);

    // ------------------------------------------------------------------
    // Ejemplo de entrada de texto (formulario con TextField y Button)
    // ------------------------------------------------------------------
    const textfield_exe = b.addExecutable(.{
        .name = "zui-textfield",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/textfield.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zui", .module = zui_mod },
                .{ .name = "platform", .module = platform_mod },
            },
        }),
    });

    const run_textfield = b.addRunArtifact(textfield_exe);
    b.step("run-textfield", "Run the text input example (needs a display)")
        .dependOn(&run_textfield.step);
    b.installArtifact(textfield_exe);

    // ------------------------------------------------------------------
    // Ejemplo de scroll (lista con wheel y drag)
    // ------------------------------------------------------------------
    const scroll_exe = b.addExecutable(.{
        .name = "zui-scroll",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/scroll.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zui", .module = zui_mod },
                .{ .name = "platform", .module = platform_mod },
            },
        }),
    });

    const run_scroll = b.addRunArtifact(scroll_exe);
    b.step("run-scroll", "Run the scroll example (needs a display)")
        .dependOn(&run_scroll.step);
    b.installArtifact(scroll_exe);

    // ------------------------------------------------------------------
    // Ejemplos de la Etapa 2: formulario, notas (lista + editor) y lista
    // con scroll y selección
    // ------------------------------------------------------------------
    const ExampleExtra = struct {
        name: []const u8,
        source: []const u8,
        step_name: []const u8,
        description: []const u8,
    };

    const extra_examples = [_]ExampleExtra{
        .{ .name = "zui-form", .source = "examples/form.zig", .step_name = "run-form", .description = "greeting form example (needs a display)" },
        .{ .name = "zui-notes", .source = "examples/notes.zig", .step_name = "run-notes", .description = "notes example: list + editor (needs a display)" },
        .{ .name = "zui-list", .source = "examples/list.zig", .step_name = "run-list", .description = "scrollable list example (needs a display)" },
    };

    for (extra_examples) |example| {
        const exe = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(example.source),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zui", .module = zui_mod },
                    .{ .name = "platform", .module = platform_mod },
                },
            }),
        });

        const run = b.addRunArtifact(exe);
        b.step(example.step_name, b.fmt("Run the {s}", .{example.description}))
            .dependOn(&run.step);
        b.installArtifact(exe);
    }

    // ------------------------------------------------------------------
    // Instalación: `zig build` deja los binarios en zig-out/bin
    // ------------------------------------------------------------------
    b.installArtifact(image_exe);
}