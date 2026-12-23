const std = @import("std");
const builtin = @import("builtin");
// The official C translator (Zig 0.17 removed `@cImport`; mapping row L07).
// Pinned by build.zig.zon to the 2.0.2 commit the mastery audit validated.
const Translator = @import("translate_c").Translator;

// The manifest's `minimum_zig_version` is a declaration only — nothing in
// the build system compares it with the running compiler — so the refusal
// lives here, where it is actually enforced. Every dependency (wgslender
// 1.7.0, SJON 1.9.0, translate-c 2.0.2) is on the 0.17.1 line and a 0.16
// compiler fails inside their build scripts with misleading errors before
// reaching pngine code; this states the real requirement up front.
comptime {
    const minimum = std.SemanticVersion.parse("0.17.1") catch unreachable;
    if (builtin.zig_version.order(minimum) == .lt) {
        @panic("pngine's build.zig requires Zig 0.17.1 or newer");
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // zgpu disabled: zpool dependency uses deprecated @Type (incompatible with Zig 0.16)
    // Re-enable when zgpu updates zpool for Zig 0.16 compatibility
    // const zgpu_dep = b.lazyDependency("zgpu", .{
    //     .target = target,
    //     .optimize = optimize,
    // });
    const zgpu_dep: ?*std.Build.Dependency = null;

    // Shared types module (zero dependencies, used by multiple modules)
    const types_module = stdModule(b, target, optimize, "src/types/main.zig", &.{});

    // Payload module: the carrier-agnostic envelope + kind registry (02.C1).
    // Zero deps, but now imported BY the png module (02.C2's walkPng/packPng
    // go through the frozen envelope), so one instance is shared by lib,
    // png tests and anything else that reaches src/png/.
    const payload_module = stdModule(b, target, optimize, "src/payload/main.zig", &.{});

    // Bytecode module (depends on types, used by executor)
    const bytecode_module = stdModule(b, target, optimize, "src/bytecode/standalone.zig", &.{
        .{ .name = "types", .module = types_module },
    });

    // ========================================================================
    // wgslender (native Zig WGSL reflection/minification)
    // ========================================================================
    // `lsp = false`: wgslender's switch defaults TRUE, and true makes it
    // lazily fetch and import its own URL-pinned SJON beside this project's
    // sibling `../SJON` path dep. Two copies with identical build options is
    // one generated `options.zig` used as the root of two modules, which Zig
    // 0.16 refuses outright (`file exists in modules 'build_options' and
    // 'build_options1'`, reported at SJON's Host.zig:1:1) — it broke this
    // whole build, `drift` included, until this line existed. Nothing is
    // lost: the switch only compiles out wgslender's LSP project support
    // (`wgslender.Pngine` becomes `void`), which pngine never touches — pngine
    // is a SJON host itself, and its SJON is the path dep below.
    const wgslender_dep = b.dependency("wgslender", .{
        .target = target,
        .optimize = optimize,
        .lsp = false,
    });
    const wgslender_mod = wgslender_dep.module("wgslender");

    // ========================================================================
    // SJON host (schema + validator + lowering)
    // ========================================================================
    // plugin-exec=false: PNGine never runs executable WASM plugins — its
    // expressions use plugins.core's native expr-funcs — so we skip the
    // libwasmtime/libc link SJON would otherwise add on native (SJON's
    // `plugin-exec` build option defaults to true on native). Forced off on
    // wasm32 too; see the `test-sjon-wasm` gate below.
    const sjon_dep = b.dependency("sjon", .{
        .target = target,
        .optimize = optimize,
        .@"plugin-exec" = false,
    });
    const sjon_mod = sjon_dep.module("sjon");

    // Reflect module (for main lib, WGSL reflection via wgslender)
    const reflect_module = stdModule(b, target, optimize, "src/reflect.zig", &.{
        .{ .name = "wgslender", .module = wgslender_mod },
    });

    // Executor module (for main lib, bytecode dispatch)
    const lib_executor_module = stdModule(b, target, optimize, "src/executor/standalone.zig", &.{
        .{ .name = "bytecode", .module = bytecode_module },
    });

    // Main library module (exposed for dependents)
    const lib_module = b.addModule("pngine", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_module.addImport("types", types_module);
    lib_module.addImport("bytecode", bytecode_module);
    lib_module.addImport("reflect", reflect_module);
    lib_module.addImport("executor", lib_executor_module);
    // The envelope behind pNGx (02.C2): src/png/{embed,extract}.zig import it
    // by module name — a relative hop would leave src/png's module root.
    lib_module.addImport("payload", payload_module);

    // Build options for GPU module (zgpu availability)
    const gpu_build_options = b.addOptions();
    gpu_build_options.addOption(bool, "has_zgpu", zgpu_dep != null);

    // -Dgpu-native: link the real wgpu-native backend into the CLI so that
    // `pngine --frame` produces pixel-exact native renders (no browser in the
    // loop). Defaults to true on a macOS host build when the vendored static lib
    // is present. `vendor/` is gitignored, so we DETECT the lib rather than
    // assume it. `zig build npm` forces this off (cross targets have no libs).
    const vendored_wgpu_static_lib = "vendor/wgpu-native/lib/libwgpu_native.a";
    const vendored_wgpu_present = buildRootFilePresent(b, vendored_wgpu_static_lib);
    // Zig 0.17 caches configuration (mapping row B06): a config that ran with
    // the lib present and then absent (or re-downloaded, different bytes)
    // would silently keep the old verdict. Declaring the file while it exists
    // makes removals and re-downloads invalidate the cache — the hit check
    // re-stats every declared path. The dependency CANNOT be declared while
    // the file is missing: the configuration writer stats every declared path
    // too (std/compiler/Maker.zig -> Manifest.addDiscoveredPath) and fails the
    // whole configure with FileSystemFailure, verified on 0.17.1. So the one
    // direction nothing can watch is absent -> present on a checkout whose
    // config was already cached without the lib (e.g. GPU-less gates, then
    // `scripts/download-wgpu-native.sh`). The render gates therefore run
    // poisoned in npm/publish.sh, and the guard below repeats the hint.
    if (vendored_wgpu_present) {
        b.dependOnFileContents(b.path(vendored_wgpu_static_lib));
    }
    const gpu_native_default = target.result.os.tag == .macos and vendored_wgpu_present;
    const has_wgpu_native = b.option(
        bool,
        "gpu-native",
        "Link the native wgpu backend for real --frame rendering (default: macOS host with vendored lib)",
    ) orelse gpu_native_default;
    gpu_build_options.addOption(bool, "has_wgpu_native", has_wgpu_native);
    lib_module.addImport("gpu_build_options", gpu_build_options.createModule());

    // Whether THIS build links the vendored backend — the one boolean the link
    // settings below and the static-link guard (at the CLI, ~500 lines down)
    // both key off, so the guard can never be wired for a configuration the
    // link is not, nor left unwired for one it is.
    const wgpu_link_active = has_wgpu_native and vendored_wgpu_present;

    // When the native GPU backend is on, attach its link settings to lib_module.
    // In Zig 0.16 module-level link settings propagate to every artifact whose
    // graph includes the module, so this single attachment covers the CLI exe
    // (`zig build`) AND the lib tests (`zig build test`/`test-fast`), both of
    // which import `pngine`. test-standalone uses per-module roots (not
    // lib_module) so it stays GPU-free. Template mirrors the `native` step below.
    //
    // The link is STATIC BY CONSTRUCTION: `addObjectFile` hands the linker the
    // exact `vendored_wgpu_static_lib` archive probed above — one expression,
    // one decision. It must NOT be `linkSystemLibrary("wgpu_native", …)`: that
    // asks for a by-name `-l` search, and wgpu-native's macOS zip vendors a
    // libwgpu_native.dylib NEXT TO the archive which a dylib-first search
    // (ld64's default; Zig's linker matches) prefers — shipping an
    // `@rpath/libwgpu_native.dylib` dependency that only resolves against the
    // build host's vendor/ path and kills the binary on every other machine
    // (Library not loaded: @rpath/libwgpu_native.dylib). The same decision is
    // made observable by tools/assert_wgpu_static.zig, which fails the default
    // install if the produced CLI ever carries a dynamic wgpu_native entry.
    if (has_wgpu_native) {
        if (vendored_wgpu_present) {
            // Translate the vendored wgpu headers once per configuration and
            // hand the module to lib_module as `wgpu_c_api`; gpu/wgpu_c.zig
            // re-exports it as `c`. The translator executable is a host tool
            // the dependency builds; the translated module targets `target`,
            // matching the artifacts that link the backend.
            const translate_c_dep = b.dependency("translate_c", .{
                .target = b.graph.host,
                .optimize = .safe,
            });
            const wgpu_translator: Translator = .init(translate_c_dep, .{
                .name = "wgpu_c_api",
                .c_source_file = b.path("src/gpu/wgpu_c.h"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            wgpu_translator.addIncludePath(b.path("vendor/wgpu-native/include"));
            lib_module.addImport("wgpu_c_api", wgpu_translator.mod);
            lib_module.addIncludePath(b.path("vendor/wgpu-native/include"));
            lib_module.addObjectFile(b.path(vendored_wgpu_static_lib));
            lib_module.link_libc = true;
            if (target.result.os.tag == .macos) {
                lib_module.linkFramework("Metal", .{});
                lib_module.linkFramework("MetalKit", .{});
                lib_module.linkFramework("QuartzCore", .{});
                // The archive's members reference Foundation symbols
                // (NSKeyValueChangeNewKey among them) that the dylib satisfied
                // internally; a static link must name the framework itself or
                // the darwin link dies on undefined symbols.
                lib_module.linkFramework("Foundation", .{});
            }
        } else {
            // Only reachable via an explicit `-Dgpu-native=true` with no lib.
            const fail = b.addFail(
                "-Dgpu-native=true but vendor/wgpu-native/lib/libwgpu_native.a is " ++
                    "missing. Run scripts/download-wgpu-native.sh first.",
            );
            b.getInstallStep().dependOn(&fail.step);
        }
    }

    // Add zgpu to library module if available (native targets only)
    if (zgpu_dep) |dep| {
        lib_module.addImport("zgpu", dep.module("root"));
    }

    // WASM build target (moved up so CLI can depend on it)
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });

    // Types module for WASM target
    const wasm_types_module = stdModule(b, wasm_target, .small, "src/types/main.zig", &.{});

    // Bytecode module for WASM target
    const wasm_bytecode_module = stdModule(b, wasm_target, .small, "src/bytecode/standalone.zig", &.{
        .{ .name = "types", .module = wasm_types_module },
    });

    // Default wasm_config — the standard 2 MiB head / 4 MiB data / 64 KiB
    // command capacities (memcap 02.4) plus the one knob: `-Ddebug-log`
    // compiles the executor's dbg() host-log sites (and the env.log import).
    // Off by default so shipping executors carry zero host imports and none of
    // std.fmt's formatting code. The micro build has its own 16/32/8 KiB
    // options and must keep them.
    const wasm_debug_log = b.option(
        bool,
        "debug-log",
        "Compile the executor's dbg() host-log sites (env.log import); off by default",
    ) orelse false;
    const wasm_default_config = b.addOptions();
    wasm_default_config.addOption(bool, "debug_log", wasm_debug_log);
    wasm_default_config.addOption(u32, "max_bytecode_kb", 2048);
    wasm_default_config.addOption(u32, "max_data_kb", 4096);
    wasm_default_config.addOption(u32, "command_buffer_kb", 64);

    // Default `plugins` options module — all plugins on ("full"). Wired at every
    // target that compiles src/executor/plugins.zig WITHOUT its own per-variant
    // flags (generic wasm, native/micro executor, standalone executor tests), so
    // the C11 `@import("plugins")` shim always resolves and defaults to full. The
    // executor VARIANTS below wire their own real flags instead. (Helper because
    // an addOptions' createModule() is consumed per import site.)
    const pluginDefaultModule = struct {
        fn make(bld: *std.Build) *std.Build.Module {
            const opts = bld.addOptions();
            opts.addOption(bool, "core", true);
            opts.addOption(bool, "render", true);
            opts.addOption(bool, "compute", true);
            opts.addOption(bool, "wasm", true);
            opts.addOption(bool, "animation", true);
            opts.addOption(bool, "texture", true);
            return opts.createModule();
        }
    }.make;

    // Core-only `plugins` module (every optional plugin off) — used to
    // conformance-test the plugin-disabled `else` skip arms of wasm_entry, which
    // item 2.1 routed through the shared wire_schema spine and item 2.2 made
    // live. Without this the disabled arms would compile but never run in tests.
    const pluginCoreModule = struct {
        fn make(bld: *std.Build) *std.Build.Module {
            const opts = bld.addOptions();
            opts.addOption(bool, "core", true);
            opts.addOption(bool, "render", false);
            opts.addOption(bool, "compute", false);
            opts.addOption(bool, "wasm", false);
            opts.addOption(bool, "animation", false);
            opts.addOption(bool, "texture", false);
            return opts.createModule();
        }
    }.make;

    // Create WASM entry module (separate from main library)
    const wasm_module = stdModule(b, wasm_target, .small, "src/wasm_entry.zig", &.{
        .{ .name = "types", .module = wasm_types_module },
        .{ .name = "bytecode", .module = wasm_bytecode_module },
        .{ .name = "wasm_config", .module = wasm_default_config.createModule() },
        .{ .name = "plugins", .module = pluginDefaultModule(b) },
    });

    const wasm = b.addExecutable(.{
        .name = "pngine",
        .root_module = wasm_module,
    });
    // Export symbols for JS access
    wasm.rdynamic = true;
    // No main() - use exported functions
    wasm.entry = .disabled;

    // Note: AOT compilation is available via wamrc but doesn't work well for
    // embedded scenarios because @embedFile puts data in read-only memory which
    // can't be properly mmap'd for execution. The WASM interpreter is used instead.
    // AOT can be used for loading WASM files from disk (future feature).
    //
    // If you need AOT, use: ./tools/wamrc --target=x86_64 -o file.aot file.wasm

    // Ancillary WASM modules (mvp.wasm for matrix generation)
    const mvp_wasm_module = stdModule(b, wasm_target, .small, "src/ancillary/mvp.zig", &.{});
    const mvp_wasm = b.addExecutable(.{
        .name = "mvp",
        .root_module = mvp_wasm_module,
    });
    mvp_wasm.rdynamic = true;
    mvp_wasm.entry = .disabled;

    // ========================================================================
    // Executor Variants (embedded in CLI binaries)
    // ========================================================================
    //
    // Pre-built executor WASM modules with different plugin combinations.
    // These are embedded in CLI binaries and in PNG payloads.
    // Built here (before CLI) so artifacts are available for @embedFile.
    //
    // See: docs/plans/archive/embedded-executor-plan.md for architecture details.

    const executors_step = b.step("executors", "Build executor WASM variants");

    const ExecutorVariant = struct {
        name: []const u8,
        render: bool,
        compute: bool,
        wasm: bool,
        animation: bool,
        texture: bool,
        // Size budget (item 4.2 / C7b): measured 2026-07-15 + ~5% headroom.
        // Enforced by tools/assert_executor_budgets.zig; bump deliberately.
        // Re-derived at Arc-3 §5.4: id-narrowing hardening (the noinline `narrowId`
        // guard + its ~57 call sites) grew the shipping executor ~730 B (full
        // 12198→12929) — a deliberate, loud-over-silent trade recorded here.
        // Re-derived again at spec/09 step D: widening the render-pass clear value
        // from 4×u8 to 4×f32 cost +110 B (compute) to +382 B (render-wasm), ~3%.
        // Most of it is the skip table, which is why even the render-less variants
        // moved. Measured, not estimated: deleting the retired 0x10/0x1B writers
        // changed nothing, so the linker was already dropping them and the growth
        // is the wider wire itself.
        //
        // Re-measured 2026-11-11 (frame-program milestone 0) after retiring the
        // unreachable animation-table scheduler from wasm_entry.zig (plan §8.1,
        // decision D1): it freed exactly 797 B in every variant —
        //   core 9521→8724, render 12311→11514, compute 9805→9008,
        //   render-compute 12603→11806, render-wasm 13177→12380, full 14120→13323
        //   (the two -anim twins stayed byte-identical to their non-anim twins).
        // The caps above are deliberately UNCHANGED: the reclaimed bytes are the
        // headroom the frame-program controls and guards (§7) will spend, so a
        // variant exceeding its old size before those land is a regression, not
        // a windfall. Do not raise a cap without measuring.
        //
        // 2026-11-19 (plan 02 Task 3b, bare `zig build` measured): command
        // write_texture = 0x28 plus the wasm-entry texture arm. Before → after,
        // and the new cap (each cap moves by exactly its variant's measured
        // delta, preserving the headroom it carried into this task):
        //   core               9446 →  9591 (+145)  cap 9550 →  9695
        //   render            12236 → 12381 (+145)  cap 12350 → 12495
        //   compute            9730 →  9875 (+145)  cap 9850 →  9995
        //   render-compute    12528 → 12673 (+145)  cap 12650 → 12795
        //   render-anim       12236 → 12381 (+145)  cap 12350 → 12495
        //   render-compute-anim 12528 → 12673 (+145) cap 12650 → 12795
        //   render-wasm       13103 → 13248 (+145)  cap 13200 → 13345
        //   full              14046 → 14853 (+807)  cap 14150 → 14957
        // The +145 every variant pays is the skip/spine table plus the routed
        // switch arm, which a texture-less executor still needs to step past a
        // well-formed 0x2D. The extra +662 on `full` is the one command writer
        // and one decode arm (presence flags → the shared WriteLayout): the
        // bytes Task 3a deliberately left for this task, not duplication. Full
        // remains below the ~15 KB executor goal (14,853 B measured).
        //
        // 2026-11-20 (plan 05 slice 2, bare `zig build` measured): PNGB
        // copy_buffer_to_texture = 0x2E / copy_texture_to_buffer = 0x2F and
        // their one shared 14-field wire layout. Before → after, and the new
        // cap (each cap moves by exactly its variant's measured delta,
        // preserving the headroom it carried into this task):
        //   core                 9591 →  9753 (+162)  cap  9695 →  9857
        //   render              12381 → 12543 (+162)  cap 12495 → 12657
        //   compute              9875 → 10037 (+162)  cap  9995 → 10157
        //   render-compute      12673 → 12835 (+162)  cap 12795 → 12957
        //   render-anim         12381 → 12543 (+162)  cap 12495 → 12657
        //   render-compute-anim 12673 → 12835 (+162)  cap 12795 → 12957
        //   render-wasm         13248 → 13410 (+162)  cap 13345 → 13507
        //   full                14853 → 15015 (+162)  cap 14957 → 15119
        // The +162 every variant pays is the ONE new distinct Layout's skip
        // body: `skipParams` monomorphizes a body per distinct Layout, and even
        // a texture-less executor must step past a well-formed 0x2E/0x2F. It is
        // irreducible without forking the shared skipper or dropping the
        // semantic field names `readOperands` uses; the added opcode cases in
        // wasm_entry's skip group are part of the same delta. `full` is now
        // 15,015 B measured — 15 B over the informal ~15 KB executor goal; the
        // crossing is attributable to that same shared body, required because
        // both opcodes have fixtures that every executor variant must walk.
        //
        // 2026-11-20 (plan 05 slice 3, bare `zig build` measured): the
        // shipping executor now EXECUTES copy_buffer_to_texture /
        // copy_texture_to_buffer (0x2E/0x2F) instead of walking them. Before →
        // after, all eight variants, and the new cap (only `full` moves; it is
        // the only variant with the texture plugin, and the other seven compile
        // the arms out and dead-strip the writer):
        //   core                 9753 →  9753 (  0)  cap  9857 (unchanged)
        //   render              12543 → 12543 (  0)  cap 12657 (unchanged)
        //   compute             10037 → 10037 (  0)  cap 10157 (unchanged)
        //   render-compute      12835 → 12835 (  0)  cap 12957 (unchanged)
        //   render-anim         12543 → 12543 (  0)  cap 12657 (unchanged)
        //   render-compute-anim 12835 → 12835 (  0)  cap 12957 (unchanged)
        //   render-wasm         13410 → 13410 (  0)  cap 13507 (unchanged)
        //   full                15015 → 15727 (+712) cap 15119 → 15831
        // The delta is the first browser execution of both commands: one
        // hand-read 14-field copy record (its wire layout is pinned at comptime
        // in wasm_entry, the `exec_if`/`write_controls` precedent), one 42-byte
        // layout tail already shared with `write_texture`, and the two opcode
        // cases plus their texture-plugin gate. The first implementation
        // duplicated the decoder and the 46-byte writer and measured 16,779 B;
        // sharing the tail and the decode took 1,052 B off before this table
        // was taken. It is irreducible in `full` without forking the one
        // writer/decoder or leaving the commands unexecuted, which is the
        // feature. `full` is now 15,727 B — 712 B over the 15,015 B already
        // recorded against the informal ~15 KB executor goal; the crossing is
        // attributable to these two executing copy commands, not to incidental
        // creep, and every other variant is byte-identical.
        //
        // 2026-11-20 (plan 06 slice 2, bare `zig build` measured): PNGB
        // copy_texture_subresource = 0x80 and its 16-field wire layout. Every
        // variant paid exactly +257 B. Before → after, and the new cap (each
        // cap moves by exactly its variant's measured delta, preserving the
        // headroom it carried into this task):
        //   core                 9753 → 10010 (+257)  cap  9857 → 10114
        //   render              12543 → 12800 (+257)  cap 12657 → 12914
        //   compute             10037 → 10294 (+257)  cap 10157 → 10414
        //   render-compute      12835 → 13092 (+257)  cap 12957 → 13214
        //   render-anim         12543 → 12800 (+257)  cap 12657 → 12914
        //   render-compute-anim 12835 → 13092 (+257)  cap 12957 → 13214
        //   render-wasm         13410 → 13667 (+257)  cap 13507 → 13764
        //   full                15727 → 15984 (+257)  cap 15831 → 16088
        // The delta is the new distinct Layout's skip body (`skipParams`
        // monomorphizes per shape; every variant must step past a well-formed
        // 0x80) plus the wasm_entry opcode case that routes it to the walk.
        // Slice 3 will replace the walk with browser execution in `full`.
        //
        // 2026-11-20 (plan 06 slice 3, bare `zig build` measured): the
        // shipping executor now EXECUTES copy_texture_subresource (0x80) —
        // one decoded record, one 51-byte command writer, and the routed
        // texture-plugin arm — instead of walking it. Before → after, all
        // eight variants, and the new cap (only `full` moves; the other seven
        // compile the arm out and dead-strip the writer):
        //   core                 10010 → 10010 (  0)  cap 10114 (unchanged)
        //   render              12800 → 12800 (  0)  cap 12914 (unchanged)
        //   compute             10294 → 10294 (  0)  cap 10414 (unchanged)
        //   render-compute      13092 → 13092 (  0)  cap 13214 (unchanged)
        //   render-anim         12800 → 12800 (  0)  cap 12914 (unchanged)
        //   render-compute-anim 13092 → 13092 (  0)  cap 13214 (unchanged)
        //   render-wasm         13667 → 13667 (  0)  cap 13764 (unchanged)
        //   full                15984 → 16453 (+469) cap 16088 → 16557
        // The delta is the execution itself: the shared `readOperands` decode
        // of the existing 16-field 0x80 layout (already paid as a skip body),
        // the 51-byte two-endpoint command writer, and the opcode's move from
        // the walk group into the texture-plugin arm. Slimming was attempted:
        // factoring the endpoint half into a helper measured 16,564 B (+580),
        // 111 B WORSE than straight-line writes because the call/struct copies
        // outgrew the duplicated five writes; it was reverted. `full` remains
        // over the informal ~15 KB goal — it crossed in plan 05 slice 3, and
        // this slice adds the execution of the second copy family, not
        // incidental creep. The cap preserves the 104 B headroom it carried in.
        // 2026-11-20 (plan 09 slice 1, bare `zig build` measured): PNGB
        // begin_render_pass_views = 0x81 and its 8-field repeat layout. Every
        // variant paid exactly +210 B. Before → after, and the new cap (each
        // cap moves by exactly its variant's measured delta, preserving the
        // headroom it carried into this task):
        //   core                 10010 → 10220 (+210)  cap 10114 → 10324
        //   render              12800 → 13010 (+210)  cap 12914 → 13124
        //   compute             10294 → 10504 (+210)  cap 10414 → 10624
        //   render-compute      13092 → 13302 (+210)  cap 13214 → 13424
        //   render-anim         12800 → 13010 (+210)  cap 12914 → 13124
        //   render-compute-anim 13092 → 13302 (+210)  cap 13214 → 13424
        //   render-wasm         13667 → 13877 (+210)  cap 13764 → 13974
        //   full                16453 → 16663 (+210)  cap 16557 → 16767
        // The uniform delta is ONE distinct Layout's skip body (`skipParams`
        // monomorphizes per distinct Kind sequence, and every variant must step
        // past a well-formed 0x81) plus the routed walk case in wasm_entry. The
        // new elem is NOT the MRT elem: every attachment carries target and
        // resolve varints, so the shapes cannot alias without desyncing. There
        // is no execution, writer, command-buffer or plugin code in this slice
        // — 0x81 is walk-only until slice 2 — so no further diet exists here.
        // The emitter's shared clear-colour writer and the one target-resolution
        // helper live in the compiler/reference path and add no executor bytes.
        // `full` remains over the informal ~15 KB goal (now 16,663 B); the
        // crossing predates this slice (plan 05 slice 3), and this is the
        // plan-09-measured, attributable cost of the new wire record.
        // 2026-11-21 (plan 09 slice 2, bare `zig build` measured): command 0x55
        // begin_render_pass_views execution in the shipping executor. Before →
        // after and the new cap (each cap moves by exactly its variant's
        // measured delta, preserving the headroom it carried in):
        //   core                 10220 → 10259 (+39)   cap 10324 → 10363
        //   render               13010 → 13514 (+504)  cap 13124 → 13628
        //   compute              10504 → 10543 (+39)   cap 10624 → 10663
        //   render-compute       13302 → 13798 (+496)  cap 13424 → 13920
        //   render-anim          13010 → 13514 (+504)  cap 13124 → 13628
        //   render-compute-anim  13302 → 13798 (+496)  cap 13424 → 13920
        //   render-wasm          13877 → 14377 (+500)  cap 13974 → 14474
        //   full                 16663 → 17155 (+492)  cap 16767 → 17259
        // The non-render +39 is the new Cmd arm in execRenderPass walking 0x81
        // through skipOpcodeParams (a variant without the render plugin must
        // still step the record; that arm is compiled but never executes a
        // pass). The render deltas are the decode loop, the two shared readers
        // and the command writer. Sharing, each measured rather than assumed:
        //  - 0x54/0x55 straight-line writers            → shared attachment body        −6 B
        //  - shared clear-bits writer with 0x53         →                            −4 B
        //  - 0x54/0x55 attachment head                  →                            −53 B
        //  - 0x54/0x55 attachment decode in wasm_entry  → one readAttachmentHead      −170 B
        // Duplicating any of those measured WORSE; the numbers above are the
        // final build. What was rejected: a second browser begin-pass
        // implementation (forbidden by the plan, and gpu.js's resolver is
        // shared by colour/resolve/depth); extracting the resolver out of the
        // closure (it reads five tables plus the canvas context); a new
        // command opcode for depth-only passes (zero colour count is already
        // legal in 0x55, and the plan forbids a second single-view opcode).
        // Irreducibility: the remaining delta is one writer plus one decode
        // arm that every render variant must carry to execute a valid 0x81;
        // both now share their bodies with the legacy records. No existing
        // layout, opcode or wire byte changed. `full` remains over the
        // informal ~15 KB goal (17,155 B); the crossing predates this slice,
        // and this is 0x55's measured execution cost, not incidental creep.
        // 2026-11-21 (executor diet, bare `zig build` measured): one packed,
        // runtime-walked skip table replaces `skipParams`'s per-layout
        // monomorphization (one `inline else` body per distinct Layout).
        // Before → after, and the new cap (each cap moves by exactly its
        // variant's measured delta, preserving the headroom it carried in):
        //   core                 10259 →  8764 (−1,495)  cap 10363 →  8868
        //   render               13514 → 12019 (−1,495)  cap 13628 → 12133
        //   compute              10543 →  9048 (−1,495)  cap 10663 →  9168
        //   render-compute       13798 → 12303 (−1,495)  cap 13920 → 12425
        //   render-anim          13514 → 12019 (−1,495)  cap 13628 → 12133
        //   render-compute-anim  13798 → 12303 (−1,495)  cap 13920 → 12425
        //   render-wasm          14377 → 12882 (−1,495)  cap 14474 → 12979
        //   full                 17155 → 15663 (−1,492)  cap 17259 → 15767
        // The uniform delta is one shared skipper: 2,373 B of
        // `skipOpcodeParams` plus ~430 B of per-Layout helpers become one
        // 256-byte opcode→row map, a 282-byte descriptor stream, a 58-byte
        // starts array and one walker. On `full`: code −2,150 B, data +657 B,
        // type/function framing +1 B. Field names never affected a skip, so
        // rows dedupe by KIND SEQUENCE; the golden traces and the
        // wire-conformance suites pin the identical behavior. This is the
        // executor-diet profile's Option 2, measured at −1,495 B/variant
        // (−1,492 in full).
        // 2026-11-23 (task 02.2, `zig build executors` measured): the two
        // additive capacity exports — `getBytecodeCapacity()` and
        // `getDataCapacity()`, pure comptime reads with no allocation, state or
        // PNGB field — cost every variant exactly +56 B (the two export entries
        // and their bodies). Before → after, and the new cap (only the two
        // variants whose measured size crossed move, each by exactly its
        // measured delta, preserving the headroom it carried in; the other six
        // were measured over their old sizes and stayed under their caps):
        //   core                 8799 →  8855 (+56)  cap  8868 (unchanged; 13 B)
        //   render              12059 → 12115 (+56)  cap 12133 (unchanged; 18 B)
        //   compute              9088 →  9144 (+56)  cap  9168 (unchanged; 24 B)
        //   render-compute      12348 → 12404 (+56)  cap 12425 (unchanged; 21 B)
        //   render-anim         12059 → 12115 (+56)  cap 12133 (unchanged; 18 B)
        //   render-compute-anim 12348 → 12404 (+56)  cap 12425 (unchanged; 21 B)
        //   render-wasm         12932 → 12988 (+56)  cap 12979 → 13035 (+9 over)
        //   full                15733 → 15789 (+56)  cap 15767 → 15823 (+22 over)
        // The growth is irreducible: each export is one function returning a
        // comptime constant. It is the measurement the host uses instead of
        // assuming the standard 256 KiB/512 KiB (and the micro build's own
        // numbers), so the alternative is a host that keeps guessing.
        // 2026-11-23 (task 02.4, `zig build executors` measured): raising the
        // standard head/data configuration to 2 MiB / 4 MiB widened the
        // MAX_EXEC_ITERATIONS loop bounds (262,144 → 2,097,152), costing every
        // variant exactly +12 B. Before → after; caps are UNCHANGED because the
        // measurement did not cross any of them, with this headroom left:
        //   core                 8855 →  8867 (+12)  cap  8868 (unchanged;   1 B)
        //   render              12115 → 12127 (+12)  cap 12133 (unchanged;   6 B)
        //   compute              9144 →  9156 (+12)  cap  9168 (unchanged;  12 B)
        //   render-compute      12404 → 12416 (+12)  cap 12425 (unchanged;   9 B)
        //   render-anim         12115 → 12127 (+12)  cap 12133 (unchanged;   6 B)
        //   render-compute-anim 12404 → 12416 (+12)  cap 12425 (unchanged;   9 B)
        //   render-wasm         12988 → 13000 (+12)  cap 13035 (unchanged;  35 B)
        //   full                15789 → 15801 (+12)  cap 15823 (unchanged;  22 B)
        // The buffers are BSS: the data section is unchanged and only initial
        // memory moves (30 → 114 pages standard; micro stays 17). The plan's
        // +68 B forecast was arithmetic, not this build.
        //
        // 2026-12-22 (Zig 0.16.0 → 0.17.1 migration, `zig build executors`
        // measured): the toolchain change moved every variant — the two
        // compute-flavored bases grew (the wasm now IMPORTS a mutable
        // `__stack_pointer` global instead of defining it internally, plus
        // codegen drift), the render family shrank slightly:
        //   core                 8867 →  9413 (+546)  cap  8868 →  9426 (+13 headroom kept)
        //   render              12127 → 12115 (−12)  cap 12133 (unchanged;  18 B)
        //   compute              9156 →  9702 (+546)  cap  9168 →  9714 (+12 headroom kept)
        //   render-compute      12416 → 12404 (−12)  cap 12425 (unchanged;  21 B)
        //   render-anim         12127 → 12115 (−12)  cap 12133 (unchanged;  18 B)
        //   render-compute-anim 12416 → 12404 (−12)  cap 12425 (unchanged;  21 B)
        //   render-wasm         13000 → 12988 (−12)  cap 13035 (unchanged;  47 B)
        //   full                15801 → 15810 ( +9)  cap 15823 (unchanged;  13 B)
        // No pngine source on the executor path changed semantics; the drift
        // is 0.17 codegen (import-section entry + framing), measured, not
        // estimated. The byte-difference and npm-wasm drift gates below
        // re-pin to the same builds.
        max_bytes: u32,
    };

    const executor_variants = [_]ExecutorVariant{
        .{ .name = "core", .render = false, .compute = false, .wasm = false, .animation = false, .texture = false, .max_bytes = 9426 },
        .{ .name = "render", .render = true, .compute = false, .wasm = false, .animation = false, .texture = false, .max_bytes = 12133 },
        .{ .name = "compute", .render = false, .compute = true, .wasm = false, .animation = false, .texture = false, .max_bytes = 9714 },
        .{ .name = "render-compute", .render = true, .compute = true, .wasm = false, .animation = false, .texture = false, .max_bytes = 12425 },
        .{ .name = "render-anim", .render = true, .compute = false, .wasm = false, .animation = true, .texture = false, .max_bytes = 12133 },
        .{ .name = "render-compute-anim", .render = true, .compute = true, .wasm = false, .animation = true, .texture = false, .max_bytes = 12425 },
        .{ .name = "render-wasm", .render = true, .compute = false, .wasm = true, .animation = false, .texture = false, .max_bytes = 13035 },
        .{ .name = "full", .render = true, .compute = true, .wasm = true, .animation = true, .texture = true, .max_bytes = 15823 },
    };

    const ExecutorArtifact = struct {
        name: []const u8,
        bin: std.Build.LazyPath,
        max_bytes: u32,
    };
    var executor_artifacts: [executor_variants.len]ExecutorArtifact = undefined;

    for (executor_variants, 0..) |variant, i| {
        const plugin_options = b.addOptions();
        plugin_options.addOption(bool, "core", true);
        plugin_options.addOption(bool, "render", variant.render);
        plugin_options.addOption(bool, "compute", variant.compute);
        plugin_options.addOption(bool, "wasm", variant.wasm);
        plugin_options.addOption(bool, "animation", variant.animation);
        plugin_options.addOption(bool, "texture", variant.texture);

        const executor_module = stdModule(b, wasm_target, .small, "src/wasm_entry.zig", &.{
            .{ .name = "plugins", .module = plugin_options.createModule() },
            .{ .name = "bytecode", .module = wasm_bytecode_module },
            .{ .name = "wasm_config", .module = wasm_default_config.createModule() },
        });

        const executor = b.addExecutable(.{
            .name = b.fmt("pngine-{s}", .{variant.name}),
            .root_module = executor_module,
        });
        executor.rdynamic = true;
        executor.entry = .disabled;

        executor_artifacts[i] = .{
            .name = variant.name,
            .bin = executor.getEmittedBin(),
            .max_bytes = variant.max_bytes,
        };

        const install_executor = b.addInstallArtifact(executor, .{
            .dest_dir = .{ .override = .{ .custom = "executors" } },
        });
        executors_step.dependOn(&install_executor.step);
    }

    // `pngine compile --embed-executor` prefers these installed variants over
    // the CLI's compile-time fallback, so a plain `zig build` must refresh them
    // or every payload embeds whatever WASM happened to be on disk last.
    b.getInstallStep().dependOn(executors_step);

    // C11 guard (item 2.2): the `core` and `full` variants MUST be byte-different.
    // Byte-identical binaries mean plugin gating silently regressed to the
    // pre-2.2 state (every variant compiled all-plugins-on). Runs on
    // `zig build executors` and on every default build (install step).
    {
        var core_bin: ?std.Build.LazyPath = null;
        var full_bin: ?std.Build.LazyPath = null;
        for (executor_artifacts) |art| {
            if (std.mem.eql(u8, art.name, "core")) core_bin = art.bin;
            if (std.mem.eql(u8, art.name, "full")) full_bin = art.bin;
        }
        const guard_mod = stdModule(b, target, optimize, "tools/assert_variants_differ.zig", &.{});
        const guard_exe = b.addExecutable(.{ .name = "assert-variants-differ", .root_module = guard_mod });
        const run_guard = b.addRunArtifact(guard_exe);
        // Verdict step: must re-run on every install (0.17 warm-cache reuse, B14).
        run_guard.has_side_effects = true;
        run_guard.addFileArg(core_bin.?);
        run_guard.addFileArg(full_bin.?);
        executors_step.dependOn(&run_guard.step);
        b.getInstallStep().dependOn(&run_guard.step);
    }

    // Per-variant size budget guard (item 4.2 / C7b): each executor WASM must
    // stay under its budget (measured reality + ~10% headroom, declared on the
    // variant table above). The executor ships inside every PNG, so drift here
    // is the costliest — this catches a regression the byte-difference guard
    // cannot (both variants can grow together and still differ).
    {
        const budget_mod = stdModule(b, target, optimize, "tools/assert_executor_budgets.zig", &.{});
        const budget_exe = b.addExecutable(.{ .name = "assert-executor-budgets", .root_module = budget_mod });
        const run_budget = b.addRunArtifact(budget_exe);
        // Verdict step: must re-run on every install (B14).
        run_budget.has_side_effects = true;
        for (executor_artifacts) |art| {
            run_budget.addArg(art.name);
            run_budget.addArg(b.fmt("{d}", .{art.max_bytes}));
            run_budget.addFileArg(art.bin);
        }
        executors_step.dependOn(&run_budget.step);
        b.getInstallStep().dependOn(&run_budget.step);
    }

    // CLI executable
    const cli_module = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_module.addImport("pngine", lib_module);

    // Add zgpu to CLI module if available
    if (zgpu_dep) |dep| {
        cli_module.addImport("zgpu", dep.module("root"));
    }

    // Add WAMR C library for native WASM execution
    // WAMR provides interpreter + AOT loader support
    const wamr_dep = b.lazyDependency("wamr", .{});
    const wamr_lib: ?*std.Build.Step.Compile = if (wamr_dep) |dep| blk: {
        // Detect target architecture for AOT relocation
        const is_aarch64 = target.result.cpu.arch == .aarch64;
        const is_x86_64 = target.result.cpu.arch == .x86_64;
        const is_darwin = target.result.os.tag == .macos;
        const is_openbsd = target.result.os.tag == .openbsd;
        const is_linux = target.result.os.tag == .linux;

        // Core interpreter sources
        const interp_sources: []const []const u8 = &.{
            "core/iwasm/interpreter/wasm_loader.c",
            "core/iwasm/interpreter/wasm_runtime.c",
            "core/iwasm/interpreter/wasm_interp_classic.c",
        };

        // Common runtime sources (without invokeNative - added separately per platform)
        const common_sources: []const []const u8 = &.{
            "core/iwasm/common/wasm_runtime_common.c",
            "core/iwasm/common/wasm_native.c",
            "core/iwasm/common/wasm_exec_env.c",
            "core/iwasm/common/wasm_memory.c",
            "core/iwasm/common/wasm_application.c",
            "core/iwasm/common/wasm_loader_common.c",
            "core/iwasm/common/wasm_c_api.c",
        };

        // Platform-specific invokeNative (handles 64-bit pointer passing correctly)
        const invoke_native_source: []const u8 = if (is_darwin)
            "core/iwasm/common/arch/invokeNative_osx_universal.s"
        else if (target.result.cpu.arch == .x86_64)
            "core/iwasm/common/arch/invokeNative_em64.s"
        else if (target.result.cpu.arch == .aarch64)
            "core/iwasm/common/arch/invokeNative_aarch64.s"
        else
            "core/iwasm/common/arch/invokeNative_general.c";

        // AOT loader sources (not compiler - just loading pre-compiled AOT)
        const aot_sources: []const []const u8 = &.{
            "core/iwasm/aot/aot_loader.c",
            "core/iwasm/aot/aot_runtime.c",
            "core/iwasm/aot/aot_intrinsic.c",
        };

        // Shared utility sources
        const utils_sources: []const []const u8 = &.{
            "core/shared/utils/bh_assert.c",
            "core/shared/utils/bh_bitmap.c", // Required for bulk memory
            "core/shared/utils/bh_common.c",
            "core/shared/utils/bh_hashmap.c",
            "core/shared/utils/bh_list.c",
            "core/shared/utils/bh_log.c",
            "core/shared/utils/bh_queue.c",
            "core/shared/utils/bh_vector.c",
            "core/shared/utils/bh_leb128.c",
            "core/shared/utils/runtime_timer.c",
            "core/shared/utils/uncommon/bh_read_file.c",
        };

        // Memory allocator sources
        const mem_sources: []const []const u8 = &.{
            "core/shared/mem-alloc/mem_alloc.c",
            "core/shared/mem-alloc/ems/ems_alloc.c",
            "core/shared/mem-alloc/ems/ems_hmu.c",
            "core/shared/mem-alloc/ems/ems_kfc.c",
        };

        // POSIX platform sources (for Darwin/macOS and Linux)
        const posix_sources: []const []const u8 = &.{
            "core/shared/platform/common/posix/posix_thread.c",
            "core/shared/platform/common/posix/posix_time.c",
            "core/shared/platform/common/posix/posix_malloc.c",
            "core/shared/platform/common/posix/posix_memmap.c",
            "core/shared/platform/common/posix/posix_clock.c",
            "core/shared/platform/common/posix/posix_blocking_op.c",
            "core/shared/platform/common/memory/mremap.c", // Fallback os_mremap for Darwin
        };

        // Architecture-specific BUILD_TARGET defines for WAMR AOT relocation
        // WAMR needs both BUILD_TARGET_* (preprocessor check) and BUILD_TARGET (string literal)
        const build_target_flag: []const u8 = if (is_aarch64)
            "-DBUILD_TARGET_AARCH64"
        else if (is_x86_64)
            "-DBUILD_TARGET_X86_64"
        else
            "-DBUILD_TARGET_X86_64"; // Fallback

        // BUILD_TARGET must be a string literal for get_current_target() in aot_reloc_*.c
        const build_target_str: []const u8 = if (is_aarch64)
            "-DBUILD_TARGET=\"AARCH64\""
        else if (is_x86_64)
            "-DBUILD_TARGET=\"X86_64\""
        else
            "-DBUILD_TARGET=\"X86_64\""; // Fallback

        // WAMR platform layer: darwin/, linux/ or openbsd/ — all three ship in the
        // fork at ../wasm-micro-runtime (linux/ is upstream's own; the fork adds
        // OpenBSD). Mirrors each dir's shared_platform.cmake: the platform define
        // plus the platform dir on the include path (added below).
        const platform_define: []const u8 = if (is_openbsd) "-DBH_PLATFORM_OPENBSD" else if (is_linux) "-DBH_PLATFORM_LINUX" else "-DBH_PLATFORM_DARWIN";
        // Common compile flags for all WAMR sources
        // Note: -fno-sanitize=alignment disables alignment sanitizer which catches
        // misaligned accesses in WAMR's internal table instantiation code
        const wamr_common_flags: []const []const u8 = &.{
            "-std=gnu11",
            "-fno-sanitize=alignment", // WAMR has misaligned table accesses
            "-DWASM_ENABLE_INTERP=1",
            "-DWASM_ENABLE_FAST_INTERP=0", // Classic interpreter
            "-DWASM_ENABLE_AOT=1",
            "-DWASM_ENABLE_BULK_MEMORY=1", // Required for AOT modules
            "-DWASM_ENABLE_BULK_MEMORY_OPT=1", // WAMR 2.4: its CMake pairs this with BULK_MEMORY; the interpreter assumes it
            "-DWASM_ENABLE_REF_TYPES=1", // Required for Zig-produced WASM
            "-DBH_MALLOC=wasm_runtime_malloc",
            "-DBH_FREE=wasm_runtime_free",
            platform_define,
            build_target_flag,
            build_target_str, // String literal for get_current_target()
        };

        // Build WAMR as static library
        const wamr_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });

        // Add all source files with common flags
        wamr_module.addCSourceFiles(.{
            .root = dep.path("."),
            .files = interp_sources,
            .flags = wamr_common_flags,
        });
        wamr_module.addCSourceFiles(.{
            .root = dep.path("."),
            .files = common_sources,
            .flags = wamr_common_flags,
        });
        // Platform-specific invokeNative (assembly for proper 64-bit ABI)
        wamr_module.addCSourceFiles(.{
            .root = dep.path("."),
            .files = &.{invoke_native_source},
            .flags = wamr_common_flags,
        });
        wamr_module.addCSourceFiles(.{
            .root = dep.path("."),
            .files = aot_sources,
            .flags = wamr_common_flags,
        });
        wamr_module.addCSourceFiles(.{
            .root = dep.path("."),
            .files = utils_sources,
            .flags = wamr_common_flags,
        });
        wamr_module.addCSourceFiles(.{
            .root = dep.path("."),
            .files = mem_sources,
            .flags = wamr_common_flags,
        });
        wamr_module.addCSourceFiles(.{
            .root = dep.path("."),
            .files = posix_sources,
            .flags = wamr_common_flags,
        });

        // Platform-specific init
        if (is_darwin) {
            wamr_module.addCSourceFiles(.{
                .root = dep.path("."),
                .files = &.{"core/shared/platform/darwin/platform_init.c"},
                .flags = wamr_common_flags,
            });
        } else if (is_openbsd) {
            wamr_module.addCSourceFiles(.{
                .root = dep.path("."),
                .files = &.{"core/shared/platform/openbsd/platform_init.c"},
                .flags = wamr_common_flags,
            });
        } else if (is_linux) {
            wamr_module.addCSourceFiles(.{
                .root = dep.path("."),
                .files = &.{"core/shared/platform/linux/platform_init.c"},
                .flags = wamr_common_flags,
            });
        }

        // Architecture-specific AOT relocation
        if (is_aarch64) {
            wamr_module.addCSourceFiles(.{
                .root = dep.path("."),
                .files = &.{"core/iwasm/aot/arch/aot_reloc_aarch64.c"},
                .flags = wamr_common_flags,
            });
        } else if (is_x86_64) {
            wamr_module.addCSourceFiles(.{
                .root = dep.path("."),
                .files = &.{"core/iwasm/aot/arch/aot_reloc_x86_64.c"},
                .flags = wamr_common_flags,
            });
        }

        // Include paths
        wamr_module.addIncludePath(dep.path("core"));
        wamr_module.addIncludePath(dep.path("core/iwasm/include"));
        wamr_module.addIncludePath(dep.path("core/iwasm/common"));
        wamr_module.addIncludePath(dep.path("core/iwasm/interpreter"));
        wamr_module.addIncludePath(dep.path("core/iwasm/aot"));
        wamr_module.addIncludePath(dep.path("core/shared/utils"));
        wamr_module.addIncludePath(dep.path("core/shared/utils/uncommon"));
        wamr_module.addIncludePath(dep.path("core/shared/mem-alloc"));
        wamr_module.addIncludePath(dep.path("core/shared/mem-alloc/ems"));
        wamr_module.addIncludePath(dep.path("core/shared/platform/include"));
        wamr_module.addIncludePath(dep.path("core/shared/platform/common/libc-util"));
        if (is_darwin) {
            wamr_module.addIncludePath(dep.path("core/shared/platform/darwin"));
        } else if (is_openbsd) {
            wamr_module.addIncludePath(dep.path("core/shared/platform/openbsd"));
        } else if (is_linux) {
            wamr_module.addIncludePath(dep.path("core/shared/platform/linux"));
        }

        const lib = b.addLibrary(.{
            .name = "wamr",
            .root_module = wamr_module,
            .linkage = .static,
        });

        linkWamr(cli_module, lib, dep);

        break :blk lib;
    } else null;

    // Create build options with embedded WASM
    // Note: AOT is disabled because embedded AOT doesn't work well
    // (read-only memory can't be mmap'd for execution)
    const npm_version = npmPackageVersion(b);
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", npm_version);
    build_options.addOption(bool, "has_embedded_wasm", true);
    build_options.addOption(bool, "has_embedded_aot", false);
    build_options.addOption(bool, "has_wamr", wamr_dep != null);
    cli_module.addImport("build_options", build_options.createModule());

    // Embedded so the CLI works from any directory (bundle command, browser
    // payloads, and the WAMR interpreter all read these).
    addExecutorBlobs(b, cli_module, wasm.getEmittedBin(), executor_artifacts);

    const cli = b.addExecutable(.{
        .name = "pngine",
        .root_module = cli_module,
    });

    b.installArtifact(cli);

    // Static-link guard for the wgpu-native decision above (`wgpu_link_active`):
    // whenever the vendored backend is linked, the built CLI must carry NO
    // dynamic wgpu_native dependency — the shipped defect was an
    // `@rpath/libwgpu_native.dylib` entry that only resolved on the build host.
    // On the default install step, like the variant/budget guards, so the
    // `zig build` that links the backend cannot skip it. The guard takes the
    // CLI as its file arg, so it runs after the link it judges.
    if (wgpu_link_active) {
        const guard_mod = stdModule(b, target, optimize, "tools/assert_wgpu_static.zig", &.{});
        const guard_exe = b.addExecutable(.{ .name = "assert-wgpu-static", .root_module = guard_mod });
        const run_wgpu_guard = b.addRunArtifact(guard_exe);
        // Verdict step: must re-run on every install (B14).
        run_wgpu_guard.has_side_effects = true;
        run_wgpu_guard.addArtifactArg(cli);
        b.getInstallStep().dependOn(&run_wgpu_guard.step);
    }

    // Run step for CLI
    const run_cmd = b.addRunArtifact(cli);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the CLI");
    run_step.dependOn(&run_cmd.step);

    // Native tests
    const tests = b.addTest(.{
        .root_module = lib_module,
    });
    const run_tests = b.addRunArtifact(tests);
    // 0.17 reuses an earlier test run when nothing changed; a warm
    // `zig build test` would succeed without executing anything (B14).
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // Fast tests: lib only (skips CLI and viewer which need WASM compile)
    // ~5s vs ~7min for full test suite
    // Use: zig build test-fast
    // Even faster: zig test src/main.zig --test-filter "Lexer"
    const fast_test_step = b.step("test-fast", "Run lib tests only (~5s vs 7min)");
    fast_test_step.dependOn(&run_tests.step);

    // ========================================================================
    // Standalone Test Modules (compile in parallel)
    // ========================================================================
    //
    // These modules have zero external dependencies and can compile/run
    // independently. Use `zig build test-standalone` to run all in parallel.
    //
    // | Module       | Tests | Description                    |
    // |--------------|-------|--------------------------------|
    // | types        | 10    | Core type definitions          |
    // | png          | 91    | PNG encoding/embedding         |
    // | bytecode     | 147   | Format, opcodes, emitter, etc. |
    // | reflect      | 9     | WGSL shader reflection         |
    // | executor     | 114   | Dispatcher, mock_gpu, etc.     |
    // | sjon         | —     | SJON host: schema + emitter    |
    // | sjon-golden  | 74    | Frozen MockGPU call-log traces |
    // | sjon-invalid | 9     | Validator-rejection negatives  |
    // (These counts rot — the live source is `test-standalone --summary all`.)
    //
    // (The legacy .pngine dsl-frontend/backend/complete modules were deleted in
    // Phase 5 B3 and the .pbsf assembler was retired after it; the SJON host
    // carries all source-frontend coverage now.)
    //
    // Usage:
    //   zig build test-standalone   # Run all standalone modules (~3s)
    //   zig build test-types        # Just types
    //   zig build test-png          # Just png
    //   zig build test-bytecode     # Just bytecode
    //   zig build test-sjon         # Just SJON host (schema + emitter)
    //   zig build test-sjon-golden  # Just golden-trace regression
    //   zig build test-reflect      # Just reflect
    //   zig build test-executor     # Just executor

    const standalone_step = b.step("test-standalone", "Run standalone module tests in parallel (~2s)");

    // The fixture glob's own test. build.zig is a normal Zig program, so its
    // test block can drive `collectSjonFixtureNames` over a temp directory the
    // test creates — the one place the name-vs-dirent-kind rule is exercised
    // without depending on what kind the host filesystem reports.
    const build_script_step = b.step("test-build-script", "Run build.zig's own tests (the fixture glob)");
    const build_script_mod = stdModule(b, target, optimize, "build.zig", &.{});
    addStandaloneTest(b, standalone_step, build_script_step, "build-script", build_script_mod);

    // Types module
    const types_test_step = b.step("test-types", "Run types module tests");
    const types_test_mod = stdModule(b, target, optimize, "src/types/main.zig", &.{});
    addStandaloneTest(b, standalone_step, types_test_step, "types", types_test_mod);

    // Surface capability registry (VGPU-02 item 1). Imports the shared `types`
    // module (its opcodes and plugins) rather than relative copies, so the
    // registry, the CLI and the bytecode emitter all read the same enums. The
    // generated JSON/doc projections are gated separately by
    // `capabilities-export` and `drift`.
    const capabilities_test_step = b.step("test-capabilities", "Run the surface capability registry tests");
    const capabilities_test_mod = stdModule(b, target, optimize, "src/capabilities.zig", &.{
        .{ .name = "types", .module = types_module },
    });
    addStandaloneTest(b, standalone_step, capabilities_test_step, "capabilities", capabilities_test_mod);

    // PNG module (encoding/embedding). Imports the payload module: walkPng
    // feeds the frozen envelope, packPng writes it (02.C2).
    const png_test_step = b.step("test-png", "Run PNG module tests");
    const png_test_mod = stdModule(b, target, optimize, "src/png/main.zig", &.{
        .{ .name = "payload", .module = payload_module },
    });
    addStandaloneTest(b, standalone_step, png_test_step, "png", png_test_mod);

    // Payload module (the envelope + kind registry, 02.C1). Zero deps, so it
    // roots directly like png/types.
    const payload_step = b.step("test-payload", "Run payload envelope tests (02.C1)");
    addStandaloneTest(b, standalone_step, payload_step, "payload", payload_module);

    // (The legacy test-dsl-frontend and test-dsl-backend step blocks were
    // deleted in Phase 5 B3 along with src/dsl/.)

    // Bytecode module (format, opcodes, emitter, tables) - uses types module import
    const bytecode_step = b.step("test-bytecode", "Run bytecode module tests");
    const bytecode_mod = stdModule(b, target, optimize, "src/bytecode/standalone.zig", &.{
        .{ .name = "types", .module = types_module },
    });
    addStandaloneTest(b, standalone_step, bytecode_step, "bytecode", bytecode_mod);

    // Dedicated tests (moved to tests/zig/bytecode/)
    const bytecode_dedicated_mod = stdModule(b, target, optimize, "tests/zig/test_bytecode.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "types", .module = types_module },
    });
    // VGPU-05 Task 2a: a pinned pre-section payload must keep parsing with no
    // identity metadata. The museum fixture is read-only evidence.
    bytecode_dedicated_mod.addAnonymousImport("museum_payload", .{
        .root_source_file = b.path("tests/npm/fixtures/abi/v5/payloads/uniform_access.pngb"),
    });
    addStandaloneTest(b, standalone_step, bytecode_step, "bytecode-dedicated", bytecode_dedicated_mod);

    // Reflect module (WGSL shader reflection via native wgslender)
    const reflect_step = b.step("test-reflect", "Run reflect module tests");
    const reflect_standalone_mod = stdModule(b, target, optimize, "src/reflect/standalone.zig", &.{
        .{ .name = "wgslender", .module = wgslender_mod },
    });
    // The test graph calls std's libc clock_gettime; Zig won't link libc implicitly.
    reflect_standalone_mod.link_libc = true;

    addStandaloneTest(b, standalone_step, reflect_step, "reflect", reflect_standalone_mod);

    // VGPU-06 Task 1: the Zig half of the shared WGSL layout corpus. It reads
    // `tests/fixtures/layout/cases/*.json` — the same files
    // `tests/npm/layout-cases.test.js` reads — and holds the current reflection
    // path to the corpus's expected layout and status. No production code is
    // on this path: the step is an instrument, not a behaviour change.
    const layout_cases_step = b.step("test-layout-cases", "Run the shared WGSL layout corpus (Zig runner)");
    // The runner measures the compiler's wire view with the production
    // flattening helpers (`uniforms.flattenFields` / `leafType`), the same
    // functions `Emitter.flattenBinding` calls. This module has only the
    // reflect + bytecode imports, so it fits the test graph without pulling
    // the whole SJON host in.
    const uniforms_mod = stdModule(b, target, optimize, "src/dsl_sjon/uniforms.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "reflect", .module = reflect_module },
    });
    // VGPU-06 Task 3: the reflection→layout-tree builder is the writer side the
    // emitter calls. The corpus's wire column uses the same module, so the
    // instrument and production cannot drift.
    const layout_wire_mod = stdModule(b, target, optimize, "src/dsl_sjon/layout_wire.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "reflect", .module = reflect_module },
    });
    // The builder has its own unit tests (bare/shared shape facts), including
    // the resolved-alias-to-array rule; run them rather than only compiling
    // them through the corpus graph.
    const layout_wire_step = b.step("test-layout-wire", "Run the reflection→layout-tree builder tests");
    addStandaloneTest(b, standalone_step, layout_wire_step, "layout-wire", layout_wire_mod);
    const layout_cases_mod = stdModule(b, target, optimize, "tests/zig/layout/layout_cases_test.zig", &.{
        .{ .name = "reflect", .module = reflect_module },
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "uniforms", .module = uniforms_mod },
        .{ .name = "layout_wire", .module = layout_wire_mod },
    });
    // Same libc clock_gettime dependency as `test-reflect` (wgslender's
    // diagnostics path calls std's clock lazily; Zig does not link libc
    // implicitly in a test graph).
    layout_cases_mod.link_libc = true;
    addStandaloneTest(b, standalone_step, layout_cases_step, "layout-cases", layout_cases_mod);

    // Executor module (dispatcher, mock_gpu, command_buffer) - uses bytecode module import
    const executor_step = b.step("test-executor", "Run executor module tests");
    const executor_mod = stdModule(b, target, optimize, "src/executor/standalone.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "plugins", .module = pluginDefaultModule(b) },
    });
    addStandaloneTest(b, standalone_step, executor_step, "executor", executor_mod);

    // Zip module (format, reader, writer)
    const zip_step = b.step("test-zip", "Run zip module tests");
    const zip_mod = stdModule(b, target, optimize, "src/zip.zig", &.{});
    addStandaloneTest(b, standalone_step, zip_step, "zip", zip_mod);

    // Dedicated zip tests (moved to tests/zig/zip/)
    const zip_dedicated_mod = stdModule(b, target, optimize, "tests/zig/test_zip.zig", &.{
        .{ .name = "zip", .module = zip_mod },
    });
    addStandaloneTest(b, standalone_step, zip_step, "zip-dedicated", zip_dedicated_mod);

    // VGPU-04 Task 1: the pure verification-suite parser and the dry
    // doctor/verify report. Std-only by construction: no GPU, no pngine module,
    // no backend. The CLI's `doctor`/`verify` commands use the same files, so
    // the parser tested here is the one the commands run.
    const verify_step = b.step("test-verify", "Run verification-suite parser and dry-report tests");
    const verify_mod = stdModule(b, target, optimize, "src/verify/main.zig", &.{});
    addStandaloneTest(b, standalone_step, verify_step, "verify", verify_mod);
    // VGPU-04 Task 2: the verification runner drives the REAL reference
    // dispatcher over the deterministic fake, and the doctor fail probes are
    // exercised through the same report code the CLI uses. Kept in a separate
    // module because it imports executor/bytecode; the parser/report module
    // above stays std-only by construction.
    const verify_runner_lib = stdModule(b, target, optimize, "src/verify/runner.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "executor", .module = executor_mod },
    });
    const verify_runner_mod = stdModule(b, target, optimize, "tests/zig/verify/runner_test.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "executor", .module = executor_mod },
        .{ .name = "verify_runner", .module = verify_runner_lib },
    });
    addStandaloneTest(b, standalone_step, verify_step, "verify-runner", verify_runner_mod);

    // (The legacy test-dsl-complete step + dsl_complete_mod were deleted in
    // Phase 5 B3; the SJON golden gate carries the emitter regression coverage.)

    // ========================================================================
    // SJON host — PRODUCTION module (Phase 3, Commit 1)
    // ========================================================================
    // Makes the proven `.sjon` compiler importable by the CLI/WASM, not just the
    // test harness. Rooted at Compiler.zig. CRITICAL: it reuses the SAME bytecode/
    // executor instances `lib_module` uses (`bytecode_module` / `lib_executor_module`,
    // NOT the standalone `bytecode_mod` / `executor_mod`), so dsl_sjon's
    // `format.PluginSet` / `Builder` types are identical to the legacy `dsl` path's
    // across the CLI boundary. The four vendored backend sub-modules are declared
    // here (hoisted out of the test-sjon block below) and shared with it — they
    // import only `types`/std, so no bytecode-instance conflict.
    const vendored_mods = dslSjonVendored(b, target, optimize, types_module);
    const dsl_sjon_mod = addDslSjonModule(b, target, optimize, "src/dsl_sjon/Compiler.zig", .{
        .types = types_module,
        .bytecode = bytecode_module,
        .reflect = reflect_module,
        .executor = lib_executor_module,
        .sjon = sjon_mod,
        .vendored = vendored_mods,
    });
    lib_module.addImport("dsl_sjon", dsl_sjon_mod);

    // ========================================================================
    // SJON host module (schema + new emitter) — standalone tests
    // ========================================================================
    // Standalone wiring (types/bytecode/reflect/executor) plus the `sjon` module
    // and the embedded `schema/pngine.sjon` manifest. Joins `test-standalone` so
    // the full matrix stays green.
    const sjon_step = b.step("test-sjon", "Run SJON host/emitter tests");
    // Note the DIFFERENT root (complete.zig) and the DIFFERENT bytecode/executor
    // instances (the standalone `*_mod`, not the lib's `*_module`) — which is why
    // `addDslSjonModule` takes both as parameters. `vendored_mods` is the same set
    // the production block built: those four import only `types`/std + the mesh
    // blobs, so sharing them causes no bytecode-instance skew.
    const sjon_test_mod = addDslSjonModule(b, target, optimize, "src/dsl_sjon/complete.zig", .{
        .types = types_module,
        .bytecode = bytecode_mod,
        .reflect = reflect_module,
        .executor = executor_mod,
        .sjon = sjon_mod,
        .vendored = vendored_mods,
    });
    // F5: the select example and its hand-written twin, so Emitter_test can
    // hold the pair byte-identical without embedding a third copy of the
    // document. Same convention as the golden/render harnesses (`*_sjon`).
    sjon_test_mod.addAnonymousImport("select_backdrop_sjon", .{
        .root_source_file = b.path("examples/select_backdrop.sjon"),
    });
    sjon_test_mod.addAnonymousImport("select_backdrop_hand_sjon", .{
        .root_source_file = b.path("examples/select_backdrop_hand.sjon"),
    });
    // VGPU-05 Task 1's graph_compose identity fixture (the composition twin).
    sjon_test_mod.addAnonymousImport("graph_compose_sjon", .{
        .root_source_file = b.path("examples/graph_compose.sjon"),
    });
    // Bind-group buffer slices: two rows for one qualified name through two
    // entries (two_cubes) and one row at the physical slice offset
    // (test_bind_offset).
    sjon_test_mod.addAnonymousImport("two_cubes_sjon", .{
        .root_source_file = b.path("examples/two_cubes.sjon"),
    });
    sjon_test_mod.addAnonymousImport("test_bind_offset_sjon", .{
        .root_source_file = b.path("examples/test_bind_offset.sjon"),
    });
    // two_cubes' shader fragment; the document tests inject it through a
    // TableResolver so the compile needs no filesystem.
    sjon_test_mod.addAnonymousImport("perspective_wgsl", .{
        .root_source_file = b.path("examples/lib/perspective.wgsl"),
    });
    // VGPU-09 C1: the runtime-input agreement is ONE fixture file both suites
    // import. The executor test roots reach `runtime_inputs_agreement.zig`
    // relatively (same module); `Emitter_test.zig` lives in the `src` module
    // and cannot, so it gets the file as a named module. That is what lets the
    // compiler test compile the fixture's own `source` document and compare the
    // lowering with the `build()` payload both executors actually run.
    const runtime_inputs_agreement_mod = stdModule(b, target, optimize, "tests/zig/executor/runtime_inputs_agreement.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
    });
    sjon_test_mod.addImport("runtime_inputs_agreement", runtime_inputs_agreement_mod);
    addStandaloneTest(b, standalone_step, sjon_step, "sjon", sjon_test_mod);

    // descriptor_encoder is a leaf module — imported by the SJON host but never the
    // ROOT of a test compilation, so its `test` blocks (the byte-layout unit tests
    // for every descriptor kind, incl. the §5.2 sampler field set) never ran. Give
    // it its own standalone target so those encoder tests actually execute.
    const desc_enc_step = b.step("test-descriptor-encoder", "Run descriptor-encoder byte-layout unit tests");
    addStandaloneTest(b, standalone_step, desc_enc_step, "descriptor-encoder", vendored_mods.descriptor_encoder);

    // Same leaf-module trap (§257/§258): wasm_data, wgsl_scan, and shapes all
    // carry test blocks but were never test roots — dead tests. One standalone
    // target each keeps them in the matrix.
    const wasm_data_step = b.step("test-wasm-data", "Run data-WASM parser unit tests");
    addStandaloneTest(b, standalone_step, wasm_data_step, "wasm-data", vendored_mods.wasm_data);
    const wgsl_scan_step = b.step("test-wgsl-scan", "Run WGSL feature-scan unit tests");
    addStandaloneTest(b, standalone_step, wgsl_scan_step, "wgsl-scan", vendored_mods.wgsl_scan);
    const shapes_step = b.step("test-shapes", "Run compile-time shape-generator unit tests");
    addStandaloneTest(b, standalone_step, shapes_step, "shapes", vendored_mods.shapes);

    // Flat (pNGf) writer refusal conformance (Arc-3 §4.2). `src/cli/flat.zig` is
    // imported by the CLI exe only, so its behavior never rode a test root (the
    // leaf-module gotcha). Expose it as a module and give it a test root that
    // compiles real examples through `flattenPayload` to prove the mini-refusal.
    const flat_module = b.createModule(.{
        .root_source_file = b.path("src/cli/flat.zig"),
        .target = target,
        .optimize = optimize,
    });
    flat_module.addImport("pngine", lib_module);
    const flat_step = b.step("test-flat", "Run pNGf flat-writer refusal conformance tests");
    const flat_test_mod = stdModule(b, target, optimize, "tests/zig/flat/flat_conformance_test.zig", &.{
        .{ .name = "pngine", .module = lib_module },
        .{ .name = "flat", .module = flat_module },
    });
    flat_test_mod.addAnonymousImport("simple_triangle_sjon", .{
        .root_source_file = b.path("examples/simple_triangle.sjon"),
    });
    flat_test_mod.addAnonymousImport("rotating_cube_sjon", .{
        .root_source_file = b.path("examples/rotating_cube.sjon"),
    });
    addStandaloneTest(b, standalone_step, flat_step, "flat", flat_test_mod);

    // The init/frame split is answered by TWO writers over the same MockGPU call
    // log — flat.zig above and js_codegen.zig — with two different rules, and
    // they must agree about the invariant underneath them (LEAK-08-D). Both are
    // reached through `src/cli/writers.zig`: rooting each as its own module in
    // one compilation would claim their shared `call_split.zig` twice, which Zig
    // refuses (a file belongs to exactly one module). Its own doc comment says
    // so; the shipping CLI does not import it.
    const writers_module = b.createModule(.{
        .root_source_file = b.path("src/cli/writers.zig"),
        .target = target,
        .optimize = optimize,
    });
    writers_module.addImport("pngine", lib_module);
    const split_step = b.step("test-split", "Run init/frame split agreement tests (flat vs --html)");
    const split_test_mod = stdModule(b, target, optimize, "tests/zig/cli/split_agreement_test.zig", &.{
        .{ .name = "pngine", .module = lib_module },
        .{ .name = "writers", .module = writers_module },
    });
    addStandaloneTest(b, standalone_step, split_step, "split", split_test_mod);

    // types_gen: pure .d.ts string formatting over the uniform table. Its tests
    // were reachable only through `cli_test_module` (which depends on the WASM
    // build), so they ran only in the ~7-minute `zig build test` — far too slow
    // a lane for what they check. It touches nothing but format/string_table/
    // uniform_table, all of which `bytecode_module` re-exports, so it can be
    // rooted directly. The import is named "pngine" because that is the name
    // src/cli/types_gen.zig asks for; this is the same subset, not the full lib.
    const types_gen_step = b.step("test-types-gen", "Run TypeScript type-generator tests");
    const types_gen_mod = stdModule(b, target, optimize, "src/cli/types_gen.zig", &.{
        .{ .name = "pngine", .module = bytecode_module },
    });
    addStandaloneTest(b, standalone_step, types_gen_step, "types-gen", types_gen_mod);

    // arg_reader: same story — pure std (the module is deliberately stderr-free
    // and dependency-free), yet its tests were also stuck behind the WASM build.
    const arg_reader_step = b.step("test-arg-reader", "Run CLI argument-reader tests");
    const arg_reader_mod = stdModule(b, target, optimize, "src/cli/arg_reader.zig", &.{});
    addStandaloneTest(b, standalone_step, arg_reader_step, "arg-reader", arg_reader_mod);

    // stdio: the `-` convention. Same reasoning as arg_reader — the sniffing
    // table and the tty predicate are pure std, so they do not belong behind a
    // WASM build. The impure half (real stdin, real fd 1) is covered by the
    // spawned `test-cli-pipe` harness instead.
    const cli_stdio_step = b.step("test-cli-stdio", "Run CLI stdin/stdout sniffing + guard unit tests");
    const cli_stdio_mod = stdModule(b, target, optimize, "src/cli/stdio.zig", &.{});
    addStandaloneTest(b, standalone_step, cli_stdio_step, "cli-stdio", cli_stdio_mod);

    // cli utils: `deriveSiblingPath`, the one place the `<dir>/<stem><suffix>`
    // shape lives after r3-06 folded six near-identical `derive*Path` functions
    // into it. Its table test absorbed the six `deriveTypesPath` cases, which
    // ran in `test-types-gen` before — rooting utils here keeps them in a fast
    // lane instead of demoting them to the ~7-minute `zig build test`.
    // Pure std, like arg_reader and stdio.
    const cli_utils_step = b.step("test-cli-utils", "Run CLI path-derivation unit tests");
    const cli_utils_mod = stdModule(b, target, optimize, "src/cli/utils.zig", &.{});
    addStandaloneTest(b, standalone_step, cli_utils_step, "cli-utils", cli_utils_mod);

    // VGPU-12: the compile manifest. Pure std (paths, SHA-256, JSON, atomic
    // replacement), like the three CLI modules above — so it gets a fast
    // standalone lane rather than riding the ~7-minute `zig build test`.
    const manifest_step = b.step("test-manifest", "Run compile-manifest unit tests");
    const manifest_mod = stdModule(b, target, optimize, "src/cli/manifest.zig", &.{});
    addStandaloneTest(b, standalone_step, manifest_step, "manifest", manifest_mod);

    // WAMR wrapper. It has always had inline tests and they have never RUN:
    // the module is a leaf, rooted only by the desktop-viewer executable, and a
    // Zig test binary discovers tests in compilation roots. So the buffer
    // alignment LEAK-09 D got wrong had no gate at all. Built with has_wamr
    // FALSE — the same configuration this checkout compiles it in, since the
    // `wamr` dependency is lazy and unfetched — which is exactly why the
    // allocator agreement is exercised through the helper pair rather than
    // through `loadModule`, whose every entry point returns NotAvailable first.
    const wamr_step = b.step("test-wamr", "Run WAMR wrapper tests (buffer alignment; no WAMR needed)");
    const wamr_test_options = b.addOptions();
    wamr_test_options.addOption(bool, "has_wamr", false);
    const wamr_test_mod = stdModule(b, target, optimize, "src/cli/inspect/wamr.zig", &.{
        .{ .name = "build_options", .module = wamr_test_options.createModule() },
    });
    addStandaloneTest(b, standalone_step, wamr_step, "wamr", wamr_test_mod);

    // SJON cross-compile gate: the host must build for wasm32-freestanding with
    // link_libc=false (no libwasmtime, no libc) so Phase 3's in-browser
    // compiler can embed it. Isolated from the real wasm_compiler wiring.
    const wasm_sjon_mod = b.dependency("sjon", .{
        .target = wasm_target,
        .optimize = .small,
        .@"plugin-exec" = false,
    }).module("sjon");
    const sjon_wasm_smoke_mod = b.createModule(.{
        .root_source_file = b.path("src/dsl_sjon/wasm_smoke.zig"),
        .target = wasm_target,
        .optimize = .small,
        .link_libc = false,
    });
    sjon_wasm_smoke_mod.addImport("sjon", wasm_sjon_mod);
    const sjon_wasm_smoke = b.addObject(.{
        .name = "sjon-wasm-smoke",
        .root_module = sjon_wasm_smoke_mod,
    });
    const sjon_wasm_step = b.step("test-sjon-wasm", "Compile SJON host for wasm32-freestanding");
    sjon_wasm_step.dependOn(&sjon_wasm_smoke.step);
    // Joined to test-standalone (R1-04 C). It was reachable only by typing the
    // step name, which meant it never ran — a cross-compile gate nobody runs is
    // not a gate. `addObject`, not a test binary, so it cannot go through
    // `addStandaloneTest`: depend on the compile step directly.
    standalone_step.dependOn(&sjon_wasm_smoke.step);

    // ========================================================================
    // Shared SJON fixture-name lists — the golden regen exe and the golden gate
    // (below) cover whatever `examples/` holds, GLOBBED rather than enumerated
    // so a new example cannot ship without golden coverage. The same names are
    // written to a generated source the harness imports, so build.zig and
    // `tests/zig/sjon_golden.zig` cannot disagree. (The `.pngine` ↔ `.sjon`
    // parity oracle that also used these lists was retired in Phase 5 B3 along
    // with the legacy frontend; the golden traces — frozen while parity still
    // held — now carry the net.)
    const sjon_root_fixtures = sjonFixtureNames(b, "examples");
    const sjon_sample_fixtures = sjonFixtureNames(b, "examples/samples");
    const fixture_list = generateFixtureList(b, sjon_root_fixtures, sjon_sample_fixtures);

    // ========================================================================
    // SJON golden-trace regression net (Phase 5 Stage A2) — the coverage that
    // SURVIVES the legacy cut. Two artifacts share tests/zig/sjon_golden.zig:
    //   • test-sjon-golden (addTest, joined to test-standalone): the gate. Embeds
    //     the committed tests/zig/golden/*.trace and asserts the SJON emitter
    //     reproduces each byte-for-byte. Imports ONLY dsl_sjon/bytecode/executor
    //     (never `dsl`), so it keeps compiling after Stage B deletes the frontend.
    //   • gen-goldens (addExecutable): rewrites the traces (`-- --regen`). The exe
    //     build skips `test` blocks, so it does NOT depend on the goldens existing
    //     — which bootstraps the very first regen.
    // Both reuse the parity fixture lists, so the golden set == the parity set.
    const golden_gen_mod = stdModule(b, target, optimize, "tests/zig/sjon_golden.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "executor", .module = executor_mod },
        .{ .name = "dsl_sjon", .module = sjon_test_mod },
    });
    const golden_test_mod = stdModule(b, target, optimize, "tests/zig/sjon_golden.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "executor", .module = executor_mod },
        .{ .name = "dsl_sjon", .module = sjon_test_mod },
    });
    for ([_]struct { dir: []const u8, names: []const []const u8 }{
        .{ .dir = "examples", .names = sjon_root_fixtures },
        .{ .dir = "examples/samples", .names = sjon_sample_fixtures },
    }) |group| {
        for (group.names) |name| {
            const src = b.path(b.fmt("{s}/{s}.sjon", .{ group.dir, name }));
            const trace = b.path(b.fmt("tests/zig/golden/{s}.trace", .{name}));
            golden_gen_mod.addAnonymousImport(b.fmt("{s}_sjon", .{name}), .{ .root_source_file = src });
            golden_test_mod.addAnonymousImport(b.fmt("{s}_sjon", .{name}), .{ .root_source_file = src });
            golden_test_mod.addAnonymousImport(b.fmt("{s}_golden", .{name}), .{ .root_source_file = trace });
        }
    }
    // frame-1 goldens (sjon_golden.zig `frame1_fixtures`): gate-only imports —
    // the gen exe skips test blocks, which bootstraps the first --regen.
    golden_test_mod.addAnonymousImport("boids_frame1_golden", .{ .root_source_file = b.path("tests/zig/golden/boids.frame1.trace") });
    golden_test_mod.addAnonymousImport("webgpu_particle_life_frame1_golden", .{ .root_source_file = b.path("tests/zig/golden/webgpu_particle_life.frame1.trace") });
    // Minified goldens (sjon_golden.zig `minified_fixtures`): same gate-only
    // shape. These pin WGSL minifier OUTPUT — the trace's `code=len=N fnv=…`
    // moves on any change to it, including an accidental entry-point rename.
    for ([_][]const u8{ "uniform_access", "boids", "rotating_cube", "pass_shader_art" }) |name| {
        golden_test_mod.addAnonymousImport(
            b.fmt("{s}_min_golden", .{name}),
            .{ .root_source_file = b.path(b.fmt("tests/zig/golden/{s}.min.trace", .{name})) },
        );
    }
    // Guarded-input goldens (sjon_golden.zig `guarded_fixtures`, F4b): the
    // same fixture traced at more than one time and control value, because a
    // single trace at time 0 shows only the default arm (plan §7.2). Gate-only
    // like the two blocks above; the regen exe bootstraps them.
    for ([_][2][]const u8{
        .{ "frame_guards", "t2" },
        .{ "frame_guards", "t9" },
        .{ "frame_guards", "scene1" },
        .{ "frame_guards", "t9s1" },
        .{ "select_backdrop", "scene1" },
        .{ "select_backdrop", "scene2" },
        .{ "frame_select_scenes", "scene1" },
        .{ "frame_select_scenes", "scene2" },
        .{ "frame_select_scenes", "bloom0" },
        .{ "frame_timeline", "t12" },
        .{ "frame_timeline", "t40" },
        .{ "frame_pass_control", "warp1" },
        .{ "adaptive_quality", "quality0" },
        .{ "adaptive_quality", "quality2" },
    }) |lane| {
        golden_test_mod.addAnonymousImport(
            b.fmt("{s}_{s}_golden", .{ lane[0], lane[1] }),
            .{ .root_source_file = b.path(b.fmt("tests/zig/golden/{s}.{s}.trace", .{ lane[0], lane[1] })) },
        );
    }
    golden_gen_mod.addAnonymousImport("fixture_list", .{ .root_source_file = fixture_list });
    golden_test_mod.addAnonymousImport("fixture_list", .{ .root_source_file = fixture_list });
    const golden_step = b.step("test-sjon-golden", "Run SJON golden-trace regression tests");
    addStandaloneTest(b, standalone_step, golden_step, "sjon-golden", golden_test_mod);
    const golden_gen_exe = b.addExecutable(.{ .name = "pngine-gen-goldens", .root_module = golden_gen_mod });
    const run_gen_goldens = b.addRunArtifact(golden_gen_exe);
    // Verify/regen tool: writes into tests/ when asked; always re-runs (B14).
    run_gen_goldens.has_side_effects = true;
    run_gen_goldens.addPassthruArgs();
    const gen_goldens_step = b.step("gen-goldens", "Regenerate tests/zig/golden/*.trace (pass -- --regen to write)");
    gen_goldens_step.dependOn(&run_gen_goldens.step);

    // ========================================================================
    // SJON invalid-negatives gate (Phase 5 Stage A3) — the `.sjon` replacement
    // for the legacy `examples/invalid/` validator-rejection coverage. Asserts
    // the SJON compiler REJECTS each ported negative (with the right error class)
    // under strict validation. Imports ONLY dsl_sjon (never `dsl`), so it keeps
    // gating after Stage B deletes the legacy frontend.
    const sjon_invalid_mod = stdModule(b, target, optimize, "tests/zig/sjon_invalid.zig", &.{
        .{ .name = "dsl_sjon", .module = sjon_test_mod },
    });
    inline for (.{ "bad_wgsl_syntax", "missing_entry_point", "buffer_too_small", "missing_bind_group", "unaligned_uniform", "bad_scissor_rect", "uniform_too_small_for_struct", "missing_uniform_bind", "address_space_mismatch", "workgroup_too_large", "bind_kind_mismatch", "vertex_location_unbound", "texture_sample_type_mismatch", "sampler_comparison_mismatch", "vertex_format_mismatch", "fragment_output_type_mismatch", "fragment_output_unbound", "pass_attachment_count_mismatch", "pass_attachment_format_mismatch", "pass_depth_missing_in_pipeline", "pass_depth_missing_in_pass", "pass_depth_format_mismatch", "pass_resolve_format_mismatch", "pass_sample_count_mismatch", "storage_texture_format_mismatch", "too_many_passes", "too_many_bundles", "sampler_anisotropy_out_of_range", "texture_dimension_numeric", "texture_view_dimension_not_a_member", "pipeline_layout_dangling_bgl", "primitive_strip_index_format", "workgroup_512_no_limits", "bind_offset_without_buffer", "bind_slice_past_end", "bind_offset_at_end", "bundle_ref_lowered", "too_many_wasm_args", "unknown_wasm_arg", "pass_mixed_stages", "pass_no_entry_point", "pass_graph_empty", "pass_too_many_entries", "init_workgroups_unresolved", "override_no_default", "override_no_default_compute", "constant_unknown_override", "constant_type_mismatch", "constant_conflict", "pool_overflow", "pool_expression_overflow", "shape_sphere_zero", "shape_cone_bomb", "define_overflow", "pass_shader_name_collision", "fragment_no_targets", "stage_no_module", "depth_stencil_no_format", "texture_no_size", "buffer_no_size", "pipeline_no_layout", "compute_stage_no_module", "bundle_no_color_formats", "attachment_no_load_op", "pipeline_two_vertex_stages", "blend_missing_alpha", "pipeline_name_shared_across_kinds", "define_ref_typo", "write_buffer_offset_unaligned", "bgl_entry_two_resources", "bgl_entry_no_resource", "data_two_generators", "dup_name_cross_kind", "reserved_name_builtin", "copy_no_destination", "compute_pass_no_dispatch", "dispatch_no_workgroups", "bundle_no_draw", "write_mask_not_a_member", "pipeline_two_primitive", "depth_stencil_two_stencil_front", "strip_index_format_on_list_topology", "strip_topology_indexed_draw", "clear_value_with_load_op", "depth_clear_without_value", "depth_attachment_no_store_op", "alpha_to_coverage_single_sample", "render_pass_no_attachments", "occlusion_query_no_set", "anisotropy_without_linear_filters", "map_read_extra_usage", "wasm_data_size_unaligned", "wasm_gen_memory_name", "wasm_data_missing_file", "data_file_missing", "data_bytes_and_float32", "data_bytes_both_sources", "data_bytes_bad_base64", "data_bytes_file_missing", "data_bytes_empty", "depth_stencil_colour_format", "depth_write_on_stencil_only_format", "stencil_state_on_depth_only_format", "depth_format_no_write_enabled", "depth_compare_missing_with_write", "depth_bias_on_line_topology", "blend_on_integer_target", "alpha_to_coverage_no_alpha_target", "alpha_to_coverage_no_fragment", "depth_ops_on_stencil_only_attachment", "stencil_ops_missing_on_combined_attachment", "stencil_ops_on_depth_only_attachment", "msaa_texture_mipped", "msaa_texture_not_attachment", "msaa_texture_sample_count_two", "volume_texture_multisampled", "attachment_texture_1d", "copy_source_without_copy_src", "copy_destination_without_copy_dst", "copy_past_end_of_buffer", "write_buffer_target_without_copy_dst", "copy_texture_source_without_copy_src", "bundle_color_format_is_depth", "bundle_depth_format_is_colour", "bundle_pipeline_format_mismatch", "bundle_pipeline_sample_count_mismatch", "bundle_pipeline_depth_mismatch", "bundle_pass_format_mismatch", "bundle_pass_attachment_count", "bundle_pass_depth_missing", "bundle_pass_sample_count_mismatch", "define_ref_fractional_in_count", "define_cycle", "expression_negative", "count_expression_overflow", "stray_command_at_root", "pass_outside_pass_graph", "bundle_no_pipeline", "pass_no_code", "pass_feedback_on_last", "pass_controls_undeclared", "pass_format_on_canvas_pass", "pass_format_depth", "pass_format_on_compute", "pass_format_unfilterable", "pass_reads_unused", "pass_reads_no_texture_binding", "pass_reads_multisampled", "pass_reads_volume", "pass_reads_array_layers", "pass_reads_stencil", "pass_reads_depth_sampled", "pass_reads_name_collision", "pass_scale_on_compute", "pass_scale_on_canvas_pass", "texture_scale_without_canvas", "texture_scale_narrows_to_zero", "pass_graph_second_frame", "render_pass_draw_no_pipeline", "draw_indirect_offset_unaligned", "query_set_count_over_max", "expression_unknown_constant", "define_unknown_constant", "pipeline_no_vertex", "bind_group_index_define_overflow", "binding_expression_overflow", "anisotropy_define_overflow", "limits_negative_expression", "texture_depth_define_zero", "mip_level_literal_overflow", "origin_define_overflow", "pool_offset_define_overflow", "query_count_define_overflow", "pool_offset_past_pool", "wgsl_cycle", "wgsl_entry_in_fragment", "wgsl_both_code_and_file", "wgsl_neither_code_nor_file", "wgsl_dangling_import", "wgsl_missing_hole", "wgsl_binding_in_pass_fragment", "wgsl_broken_fragment_located", "wgsl_missing_file", "wgsl_escapes_dir", "unbound_binding_reached_by_pipeline", "prune_unused_on_explicit_layout", "prune_unused_empties_group", "bind_kind_mismatch_scoped", "derived_group_prune_unused_redundant", "derived_group_explicit_pipeline_layout", "derived_group_empties_below_reach", "derived_group_omitted_in_bundle", "draw_graph_attachment_unknown_texture", "draw_graph_duplicate_stage", "draw_graph_fragment_without_color", "draw_graph_geometry_no_in", "draw_graph_group_index_gap", "draw_graph_group_layout", "draw_graph_group_prune_unused", "draw_graph_multisampled_attachment", "draw_graph_name_collision", "draw_graph_no_draw", "draw_graph_no_geometry", "draw_graph_no_stage", "draw_graph_second_frame", "draw_graph_stage_no_attachment", "draw_graph_target_count", "draw_graph_stage_unused", "draw_graph_two_draws", "graph_named_no_frame", "graph_named_before", "graph_two_unnamed", "step_group_cycle", "guard_cycle", "draw_graph_unknown_stage", "draw_graph_with_pass_graph", "draw_graph_sample_count_overflow", "draw_graph_group_define_ref", "bind_group_entries_over_255", "wgsl_entry_in_file_fragment", "wasm_data_length_over_budget", "write_buffer_frame_inputs_too_small", "bind_group_pool_over_native_cap", "render_pass_too_many_attachments", "pass_graph_expose_missing", "pass_expose_blit_collision", "control_when_unknown", "control_compare_unit", "control_compare_unknown_define", "control_key_without_when", "control_else_without_when", "control_dup_name", "control_name_wgsl_reserved", "select_no_cases", "select_sixty_five_cases", "select_on_unknown", "mip_chain_array", "mip_chain_dimension_1d", "mip_chain_dimension_3d", "mip_chain_format_compressed", "mip_chain_format_depth", "mip_chain_format_not_renderable", "mip_chain_format_unfilterable", "mip_chain_huge_mip", "mip_chain_msaa", "mip_chain_name_collision", "mip_chain_no_render_attachment", "mip_chain_no_texture_binding", "mip_chain_one_mip", "mip_chain_pooled", "mip_chain_zero_mip", "write_texture_no_copy_dst", "write_texture_msaa", "write_texture_1d", "write_texture_pooled", "write_texture_view_target", "write_texture_canvas_target", "write_texture_unknown_texture", "write_texture_unknown_data", "write_texture_image_data", "write_texture_short_data", "write_texture_row_too_small", "write_texture_missing_row_stride", "write_texture_missing_image_stride", "write_texture_zero_row_stride", "write_texture_zero_image_stride", "write_texture_mip_past_end", "write_texture_origin_past_end", "write_texture_extent_past_end", "write_texture_color_depth_aspect", "write_texture_color_stencil_aspect", "write_texture_overflow", "write_texture_bad_origin_type", "write_texture_bad_size_type", "write_texture_duplicate_key", "write_texture_depth_all", "write_texture_depth24", "write_texture_depth32float", "write_texture_depth_subregion", "write_texture_one_byte_short", "copy_buffer_to_texture_source_without_copy_src", "copy_buffer_to_texture_destination_without_copy_dst", "copy_texture_to_buffer_source_without_copy_src", "copy_texture_to_buffer_destination_without_copy_dst", "copy_buffer_to_texture_row_alignment", "copy_texture_to_buffer_offset_alignment", "copy_buffer_to_texture_byte_short", "copy_texture_to_buffer_byte_short", "copy_buffer_to_texture_extent_past_end", "copy_texture_subresource_source_without_copy_src", "copy_texture_subresource_destination_without_copy_dst", "copy_texture_subresource_format_mismatch", "copy_texture_subresource_mip_past_end", "copy_texture_subresource_origin_past_end", "copy_texture_subresource_extent_past_end", "copy_texture_subresource_depth_aspect", "copy_texture_subresource_overlap", "copy_texture_subresource_pooled", "copy_texture_subresource_canvas_destination", "copy_texture_subresource_sample_count_mismatch", "copy_texture_subresource_depth_stencil_partial", "copy_texture_subresource_msaa_partial", "auto_uniforms_join_cap", "auto_uniforms_layout_conflict", "auto_uniforms_sampled_handle", "auto_uniforms_alignment_conflict", "auto_uniforms_member_layout_conflict", "auto_uniforms_name_collision", "auto_uniforms_join_cap_repeat", "auto_uniforms_empty", "auto_uniforms_explicit_layout", "auto_uniforms_too_small", "auto_uniforms_too_large", "auto_uniforms_unsupported_binding", "auto_uniforms_runtime_array", "vertex_input_missing_location", "vertex_input_duplicate_location", "vertex_location_no_layout" }) |name| {
        sjon_invalid_mod.addAnonymousImport(name ++ "_invalid", .{ .root_source_file = b.path("examples/invalid/" ++ name ++ ".sjon") });
    }
    // Plan 09 slice 3 — the attachment-view refusals, in their own loop so the
    // established single-line corpus above stays byte-for-byte untouched. One
    // fixture per rule the plan's long-tail table names, plus the shape/format/
    // sample negatives only the new 0x81 path can see.
    inline for (.{
        "attachment_view_no_render_attachment",
        "attachment_view_mip_out_of_bounds",
        "attachment_view_mip_count_overflow",
        "attachment_view_layer_out_of_bounds",
        "attachment_view_layer_count_overflow",
        "attachment_view_two_mips",
        "attachment_view_two_layers",
        "attachment_view_3d",
        "attachment_view_depth_as_colour",
        "attachment_view_colour_as_depth",
        "attachment_view_canvas_depth",
        "attachment_view_sample_count_mismatch",
        "attachment_view_resolve_requires_msaa",
        "attachment_view_resolve_multisampled",
        "attachment_view_resolve_format_mismatch",
        "attachment_view_resolve_extent_mismatch",
        "attachment_view_name_collision",
        "attachment_view_pooled",
        "attachment_view_not_renderable",
    }) |name| {
        sjon_invalid_mod.addAnonymousImport(name ++ "_invalid", .{ .root_source_file = b.path("examples/invalid/" ++ name ++ ".sjon") });
    }
    // VGPU-09 Task 3 — the widened `:init` refusals. Every signature the
    // one-time slot must refuse (canvas, duplicates, cycles, guards, unresolved
    // assets, generated names), one fixture each.
    inline for (.{
        "once_canvas_target",
        "once_canvas_bound",
        "once_compute_canvas_bound",
        "once_render_pass_canvas_bound",
        "once_bundle_canvas_bound",
        "once_queue_canvas_target",
        "once_duplicate_step",
        "once_duplicate_perform",
        "once_duplicate_group",
        "once_duplicate_frames",
        "once_cycle",
        "once_guarded_group",
        "once_guarded_select",
        "once_guarded_use",
        "once_generated_name",
        "once_unresolved_asset",
        "once_unresolved_asset_bytes",
        "once_unresolved_asset_wasm_data",
        "once_unresolved_asset_wasm_call",
        "once_runtime_inputs",
        "once_init_too_deep",
        "once_init_too_many",
        "once_init_exhausted",
        "once_init_exhausted_recurring",
        "once_duplicate_name",
    }) |name| {
        sjon_invalid_mod.addAnonymousImport(name ++ "_invalid", .{ .root_source_file = b.path("examples/invalid/" ++ name ++ ".sjon") });
    }
    const sjon_invalid_step = b.step("test-sjon-invalid", "Run SJON invalid-negatives rejection tests");
    addStandaloneTest(b, standalone_step, sjon_invalid_step, "sjon-invalid", sjon_invalid_mod);

    // ========================================================================
    // OOM-injection sweep (LEAK-10). The negatives above prove the compile path
    // is leak-tight on every INPUT-reachable path; this one proves it on the
    // ALLOCATION-FAILURE path — the one the editor's per-keystroke
    // `wasm_allocator` takes, in linear memory that never shrinks. Rooted at its
    // own harness so the sweep's per-iteration DebugAllocator never shares state
    // with `std.testing.allocator`.
    const sjon_oom_mod = stdModule(b, target, optimize, "tests/zig/sjon_oom.zig", &.{
        .{ .name = "dsl_sjon", .module = sjon_test_mod },
        .{ .name = "bytecode", .module = bytecode_mod },
        // The `.png` lane: the browser's `compileToPng()` = compileWithPlugins +
        // PNG encode + pNGb embed, swept end to end.
        .{ .name = "png", .module = png_test_mod },
        // The read-side lane: `format.deserialize` + `Dispatcher(MockGPU)`,
        // the `inspect` path, swept the same way.
        .{ .name = "executor", .module = executor_mod },
    });
    // The corpus lane imports the SAME globbed fixture set the golden gate does
    // (third leak pass): every `examples/**/*.sjon` as `<name>_sjon`, plus the
    // generated name list. `-Doom-corpus=true` sweeps all of them exhaustively
    // (minutes); the default sweeps the `corpus_sample` the harness picks.
    const oom_corpus = b.option(bool, "oom-corpus", "OOM sweep: walk EVERY example fixture, not the sample (slow)") orelse false;
    const oom_options = b.addOptions();
    oom_options.addOption(bool, "corpus", oom_corpus);
    sjon_oom_mod.addImport("oom_options", oom_options.createModule());
    sjon_oom_mod.addAnonymousImport("fixture_list", .{ .root_source_file = fixture_list });
    for ([_]struct { dir: []const u8, names: []const []const u8 }{
        .{ .dir = "examples", .names = sjon_root_fixtures },
        .{ .dir = "examples/samples", .names = sjon_sample_fixtures },
    }) |group| {
        for (group.names) |name| {
            const src = b.path(b.fmt("{s}/{s}.sjon", .{ group.dir, name }));
            sjon_oom_mod.addAnonymousImport(b.fmt("{s}_sjon", .{name}), .{ .root_source_file = src });
        }
    }
    const sjon_oom_step = b.step("test-sjon-oom", "Run the compile-pipeline OOM-injection sweep (-Doom-corpus=true for every fixture)");
    addStandaloneTest(b, standalone_step, sjon_oom_step, "sjon-oom", sjon_oom_mod);

    // ========================================================================
    // Peak-memory measurement at the entry boundary (R3-04). The OOM sweep
    // above proves nothing LEAKS; it says nothing about how much is HELD. This
    // one compiles a spread of fixtures under a counting allocator in both
    // regimes — the manual frees shipping today, and one `ArenaAllocator` per
    // call — and prints the two peaks side by side. `PEAK_CEILING` in the
    // harness turns that into a watched number: a change that materially
    // raises the compiler's peak fails here instead of being found in a
    // profiler. Seconds, so it rides `test-standalone`.
    const sjon_arena_mod = stdModule(b, target, optimize, "tests/zig/sjon_arena.zig", &.{
        .{ .name = "dsl_sjon", .module = sjon_test_mod },
        // The `minifyWgsl` lane goes straight at the minifier, the way that
        // export does — no compile around it.
        .{ .name = "reflect", .module = reflect_module },
    });
    for ([_][]const u8{
        "simple_triangle",
        "rotating_cube",
        "teapot",
        "dragon",
        "webgpu_shadow_mapping_graph",
        "webgpu_marching_cubes",
    }) |name| {
        sjon_arena_mod.addAnonymousImport(b.fmt("{s}_sjon", .{name}), .{
            .root_source_file = b.path(b.fmt("examples/{s}.sjon", .{name})),
        });
    }
    // The fragments the `minifyWgsl` lane assembles into one real shader.
    for ([_][]const u8{ "perspective", "look_at", "shadow_scene", "shadow_pcf", "shadow_lit" }) |name| {
        sjon_arena_mod.addAnonymousImport(b.fmt("{s}_wgsl", .{name}), .{
            .root_source_file = b.path(b.fmt("examples/lib/{s}.wgsl", .{name})),
        });
    }
    const sjon_arena_step = b.step("test-sjon-arena", "Measure compiler peak memory: manual frees vs one arena per call (R3-04)");
    addStandaloneTest(b, standalone_step, sjon_arena_step, "sjon-arena", sjon_arena_mod);

    // ========================================================================
    // Mutation sweep (third leak pass). The corpus is not a fuzzer (pitfall
    // 44): every example, mutated token-by-token (edge numbers, swapped
    // symbols, deleted keys, duplicated/deleted forms, truncation), must come
    // back from the compiler as a result or a named error — never a panic,
    // never a leak. Seeded by `testing.random_seed`, so `--seed` reproduces.
    const sjon_mutate_mod = stdModule(b, target, optimize, "tests/zig/sjon_mutate.zig", &.{
        .{ .name = "dsl_sjon", .module = sjon_test_mod },
    });
    const mutate_verbose = b.option(bool, "mutate-verbose", "Mutation sweep: print every mutant before compiling it (to read the one that crashed)") orelse false;
    const mutate_options = b.addOptions();
    mutate_options.addOption(bool, "verbose", mutate_verbose);
    sjon_mutate_mod.addImport("mutate_options", mutate_options.createModule());
    sjon_mutate_mod.addAnonymousImport("fixture_list", .{ .root_source_file = fixture_list });
    for ([_]struct { dir: []const u8, names: []const []const u8 }{
        .{ .dir = "examples", .names = sjon_root_fixtures },
        .{ .dir = "examples/samples", .names = sjon_sample_fixtures },
    }) |group| {
        for (group.names) |name| {
            const src = b.path(b.fmt("{s}/{s}.sjon", .{ group.dir, name }));
            sjon_mutate_mod.addAnonymousImport(b.fmt("{s}_sjon", .{name}), .{ .root_source_file = src });
        }
    }
    const sjon_mutate_step = b.step("test-sjon-mutate", "Run the corpus mutation sweep over the compile pipeline");
    addStandaloneTest(b, standalone_step, sjon_mutate_step, "sjon-mutate", sjon_mutate_mod);

    // ========================================================================
    // The empty-registry gate (sugar-tier-ledger.md step 3). Compiles the SAME
    // globbed corpus with NO lowering hooks registered: every document either
    // compiles byte-identically to its ordinary compile (it is core, and the
    // sugar tier contributed nothing) or is refused with `lowering_hook_missing`
    // (it is sugar, and SJON says so at the form). That is the standing proof
    // that half A of the schema stands without half B — on every build, since
    // `test-standalone` is a dependency of `zig build test`.
    const sjon_core_mod = stdModule(b, target, optimize, "tests/zig/sjon_core.zig", &.{
        .{ .name = "dsl_sjon", .module = sjon_test_mod },
    });
    sjon_core_mod.addAnonymousImport("fixture_list", .{ .root_source_file = fixture_list });
    for ([_]struct { dir: []const u8, names: []const []const u8 }{
        .{ .dir = "examples", .names = sjon_root_fixtures },
        .{ .dir = "examples/samples", .names = sjon_sample_fixtures },
    }) |group| {
        for (group.names) |name| {
            const src = b.path(b.fmt("{s}/{s}.sjon", .{ group.dir, name }));
            sjon_core_mod.addAnonymousImport(b.fmt("{s}_sjon", .{name}), .{ .root_source_file = src });
        }
    }
    const sjon_core_step = b.step("test-core", "Compile every example with an EMPTY lowering registry (the core stands without the sugar)");
    addStandaloneTest(b, standalone_step, sjon_core_step, "core", sjon_core_mod);

    // ========================================================================
    // §11's bytecode-identity gate (frame-program plan, task F12). Two
    // artifacts share tests/zig/bytecode_identity.zig:
    //   • test-bytecode-identity (addTest, joined to test-standalone): the
    //     gate. Compiles every document the committed manifest names — the
    //     BASE commit's corpus — with HEAD's compiler and fails on any
    //     compiler-output section (bytecode/strings/data/wgsl/uniform/
    //     animation) whose offset, length or fnv moves. test-core cannot be
    //     this evidence: it compares two compilations by the SAME compiler.
    //   • gen-bytecode-identity (addExecutable): `-- --regen <pngb-dir>
    //     --base <sha>` hashes PNGBs another (base) compiler emitted and
    //     prints the manifest for review + commit. The exe skips test
    //     blocks, so it never needs the manifest to exist — bootstrapping.
    // ========================================================================
    const bytecode_identity_mod = stdModule(b, target, optimize, "tests/zig/bytecode_identity.zig", &.{
        .{ .name = "dsl_sjon", .module = sjon_test_mod },
        .{ .name = "bytecode", .module = bytecode_mod },
    });
    bytecode_identity_mod.addAnonymousImport("fixture_list", .{ .root_source_file = fixture_list });
    bytecode_identity_mod.addAnonymousImport("bytecode_identity_manifest", .{ .root_source_file = b.path("tests/fixtures/bytecode-identity.manifest") });
    for ([_]struct { dir: []const u8, names: []const []const u8 }{
        .{ .dir = "examples", .names = sjon_root_fixtures },
        .{ .dir = "examples/samples", .names = sjon_sample_fixtures },
    }) |group| {
        for (group.names) |name| {
            const src = b.path(b.fmt("{s}/{s}.sjon", .{ group.dir, name }));
            bytecode_identity_mod.addAnonymousImport(b.fmt("{s}_sjon", .{name}), .{ .root_source_file = src });
        }
    }
    const bytecode_identity_step = b.step("test-bytecode-identity", "Every pre-existing document's compiler-emitted sections still hash to the base compiler's manifest");
    addStandaloneTest(b, standalone_step, bytecode_identity_step, "bytecode-identity", bytecode_identity_mod);

    const bytecode_identity_gen = b.addExecutable(.{
        .name = "gen-bytecode-identity",
        .root_module = bytecode_identity_mod,
    });
    const run_gen_bytecode_identity = b.addRunArtifact(bytecode_identity_gen);
    // Verify/regen tool: always re-runs (B14).
    run_gen_bytecode_identity.has_side_effects = true;
    run_gen_bytecode_identity.addPassthruArgs();
    const bytecode_identity_gen_step = b.step("gen-bytecode-identity", "Print the bytecode-identity manifest from PNGBs a base compiler emitted (-- --regen <dir> --base <sha>)");
    bytecode_identity_gen_step.dependOn(&run_gen_bytecode_identity.step);

    // ========================================================================
    // Native GPU render tests + snapshot/coverage gates (Phase 2 + 3 of the
    // headless render keystone). Two artifacts share tests/zig/render/render_test.zig:
    //   • test-render (addTest): structural pixel assertions + the snapshot gate
    //     (render in-process, png.decode a committed reference PNG, png.compare
    //     with a per-fixture tolerance). Skips if no GPU adapter is available.
    //   • gen-render-snapshots (addExecutable): default mode = the COVERAGE gate
    //     (render every golden fixture as an ISOLATED `pngine --frame` child, diff
    //     the committed coverage.txt, exit 1 on drift); `-- --regen` rewrites the
    //     snapshot PNGs + coverage.txt. Subprocess isolation is mandatory: ~half
    //     the fixtures still SIGABRT inside wgpu-native, which would kill an
    //     in-process harness. The exe build skips `test` blocks, so it doesn't
    //     need the committed snapshots to exist — bootstrapping the first regen.
    //     Mirrors the gen-goldens / schema-export gate/regen split.
    // DELIBERATELY NOT in test-standalone/test: links wgpu-native, needs a real
    // adapter, and (for coverage) shells out to the built CLI. On a GPU-less build
    // both steps fail clean with a rebuild hint instead of compiling the stub.
    const render_test_step = b.step("test-render", "Run native GPU render + snapshot tests (requires -Dgpu-native)");
    const gen_render_step = b.step("gen-render-snapshots", "Coverage gate over all fixtures; `-- --regen` rewrites snapshots + coverage.txt");
    if (has_wgpu_native) {
        // Snapshot `.sjon` sources — rendered in-process by BOTH the test binary
        // (gate) and the regen exe. (embed-key, path) pairs; sample paths differ.
        const render_src_imports = .{
            .{ "simple_triangle_sjon", "examples/simple_triangle.sjon" },
            .{ "pass_shader_art_sjon", "examples/pass_shader_art.sjon" },
            .{ "moving_triangle_sjon", "examples/moving_triangle.sjon" },
            .{ "webgpu_hello_triangle_sjon", "examples/webgpu_hello_triangle.sjon" },
            .{ "pass_compute_rainbow_sjon", "examples/pass_compute_rainbow.sjon" },
            .{ "sample_01_gradient_background_sjon", "examples/samples/01_gradient_background.sjon" },
            .{ "sample_02_shader_art_sjon", "examples/samples/02_shader_art.sjon" },
            .{ "rotating_cube_sjon", "examples/rotating_cube.sjon" },
            .{ "teapot_sjon", "examples/teapot.sjon" },
            .{ "pass_postprocess_sjon", "examples/pass_postprocess.sjon" },
            .{ "pass_bloom_sjon", "examples/pass_bloom.sjon" },
            .{ "pass_bloom_hand_sjon", "examples/pass_bloom_hand.sjon" },
            .{ "pass_acid_cubes_sjon", "examples/pass_acid_cubes.sjon" },
            .{ "pass_acid_cubes_hand_sjon", "examples/pass_acid_cubes_hand.sjon" },
            .{ "pass_hdr_tonemap_sjon", "examples/pass_hdr_tonemap.sjon" },
            .{ "pass_hdr_tonemap_hand_sjon", "examples/pass_hdr_tonemap_hand.sjon" },
            .{ "pass_reads_depth_sjon", "examples/pass_reads_depth.sjon" },
            .{ "pass_reads_depth_hand_sjon", "examples/pass_reads_depth_hand.sjon" },
            .{ "pass_half_res_sjon", "examples/pass_half_res.sjon" },
            .{ "pass_half_res_hand_sjon", "examples/pass_half_res_hand.sjon" },
            .{ "pass_fbm_noise_sjon", "examples/pass_fbm_noise.sjon" },
            .{ "pass_fbm_noise_fragments_sjon", "examples/pass_fbm_noise_fragments.sjon" },
            .{ "test_wgsl_imports_sjon", "examples/test_wgsl_imports.sjon" },
            .{ "test_prune_unused_sjon", "examples/test_prune_unused.sjon" },
            .{ "test_derived_bind_groups_sjon", "examples/test_derived_bind_groups.sjon" },
            .{ "webgpu_deferred_rendering_sjon", "examples/webgpu_deferred_rendering.sjon" },
            .{ "webgpu_deferred_rendering_fragments_sjon", "examples/webgpu_deferred_rendering_fragments.sjon" },
            .{ "simple_triangle_msaa_sjon", "examples/simple_triangle_msaa.sjon" },
            .{ "sample_11_simple_lighting_sjon", "examples/samples/11_simple_lighting.sjon" },
            .{ "test_stencil_sjon", "examples/test_stencil.sjon" },
            .{ "test_stencil_back_sjon", "examples/test_stencil_back.sjon" },
            .{ "test_depth_clear_sjon", "examples/test_depth_clear.sjon" },
            .{ "webgpu_shadow_mapping_sjon", "examples/webgpu_shadow_mapping.sjon" },
            .{ "webgpu_shadow_mapping_fragments_sjon", "examples/webgpu_shadow_mapping_fragments.sjon" },
            .{ "webgpu_shadow_mapping_graph_sjon", "examples/webgpu_shadow_mapping_graph.sjon" },
            .{ "draw_graph_offscreen_sjon", "examples/draw_graph_offscreen.sjon" },
            .{ "draw_graph_blend_sjon", "examples/draw_graph_blend.sjon" },
            .{ "frame_index_sjon", "examples/frame_index.sjon" },
            .{ "graph_compose_sjon", "examples/graph_compose.sjon" },
            .{ "graph_compose_hand_sjon", "examples/graph_compose_hand.sjon" },
            .{ "sample_20_particle_fountain_sjon", "examples/samples/20_particle_fountain.sjon" },
            .{ "boids_init_only_sjon", "examples/boids_init_only.sjon" },
            .{ "boids_init_only_hand_sjon", "examples/boids_init_only_hand.sjon" },
            .{ "webgpu_indirect_draw_sjon", "examples/webgpu_indirect_draw.sjon" },
            .{ "webgpu_indirect_dispatch_sjon", "examples/webgpu_indirect_dispatch.sjon" },
            .{ "webgpu_blend_constant_sjon", "examples/webgpu_blend_constant.sjon" },
            .{ "webgpu_bgl_resources_sjon", "examples/webgpu_bgl_resources.sjon" },
            .{ "webgpu_bgl_storage_texture_sjon", "examples/webgpu_bgl_storage_texture.sjon" },
            .{ "webgpu_compute_512_sjon", "examples/webgpu_compute_512.sjon" },
            .{ "test_copy_texture_sjon", "examples/test_copy_texture.sjon" },
            .{ "test_copy_buffer_sjon", "examples/test_copy_buffer.sjon" },
            // Plan 03: the raw-byte queue write, sampled by a later pass. Not a
            // snapshot row — the structural test asserts the uploaded 0x22
            // texel, so no Metal-generated reference PNG is needed.
            .{ "texture_write_ordering_sjon", "examples/texture_write_ordering.sjon" },
            .{ "test_viewport_sjon", "examples/test_viewport.sjon" },
            .{ "pipeline_constants_sjon", "examples/pipeline_constants.sjon" },
            .{ "draw_graph_after_sjon", "examples/draw_graph_after.sjon" },
            .{ "draw_graph_after_hand_sjon", "examples/draw_graph_after_hand.sjon" },
            .{ "test_data_pass_sjon", "examples/test_data_pass.sjon" },
            .{ "test_data_pass_hand_sjon", "examples/test_data_pass_hand.sjon" },
            .{ "pass_game_of_life_sjon", "examples/pass_game_of_life.sjon" },
            .{ "pass_game_of_life_hand_sjon", "examples/pass_game_of_life_hand.sjon" },
            // Plan 08 slice 3's canvas pair. Both documents upload their own
            // level-0 checkers and present both chains to the canvas; their
            // reference PNGs are generated on the Metal host by
            // `zig build gen-render-snapshots -- --regen`.
            .{ "mip_chain_view_sjon", "examples/mip_chain_view.sjon" },
            .{ "mip_chain_view_hand_sjon", "examples/mip_chain_view_hand.sjon" },
        };
        // Committed reference PNGs — embedded by the TEST binary only (the regen
        // exe writes them, so it must compile before they exist).
        const render_snapshot_labels = .{
            "simple_triangle",                     "moving_triangle_t0",
            "moving_triangle_t1",                  "pass_shader_art",
            "webgpu_hello_triangle",               "pass_compute_rainbow",
            "sample_01_gradient_background",       "sample_02_shader_art",
            "rotating_cube",                       "teapot",
            "pass_postprocess",                    "pass_bloom",
            "webgpu_deferred_rendering",           "simple_triangle_msaa",
            "sample_11_simple_lighting",           "test_stencil",
            "test_stencil_back",                   "test_depth_clear",
            "webgpu_shadow_mapping",               "webgpu_indirect_draw",
            "webgpu_indirect_dispatch",            "webgpu_blend_constant",
            "webgpu_bgl_resources",                "webgpu_bgl_storage_texture",
            "pipeline_constants",                  "pass_fbm_noise",
            "pass_fbm_noise_fragments",            "test_wgsl_imports",
            "test_prune_unused",                   "webgpu_shadow_mapping_fragments",
            "webgpu_deferred_rendering_fragments", "test_derived_bind_groups",
            "pass_hdr_tonemap",                    "pass_reads_depth",
            "pass_half_res",                       "pass_half_res_hand",
            "webgpu_shadow_mapping_graph",         "draw_graph_offscreen",
            "draw_graph_blend",                    "frame_index",
            "graph_compose",                       "graph_compose_hand",
            "pass_reads_depth_hand",               "boids_init_only",
            "boids_init_only_hand",                "pass_hdr_tonemap_hand",
            "draw_graph_after",                    "pass_game_of_life",
            "pass_bloom_hand",                     "pass_acid_cubes",
            "pass_acid_cubes_hand",                "draw_graph_after_hand",
            "pass_game_of_life_hand",              "test_data_pass",
            "test_data_pass_hand",                 "mip_chain_view",
            "mip_chain_view_hand",
        };

        // --- test-render: structural + snapshot gate (in-process) ---
        // Imports `pngine` (lib_module), which already carries the wgpu-native
        // link settings — so the test binary links the backend transitively.
        const render_test_mod = stdModule(b, target, optimize, "tests/zig/render/render_test.zig", &.{
            .{ .name = "pngine", .module = lib_module },
            // The shared malformed corpus, so the NATIVE backend is proven against
            // the same hostile bytes the dispatcher/wasm_entry harnesses use rather
            // than a second hand-maintained copy of them. (R1-01)
            //
            // `bytecode_module`, NOT the standalone `bytecode_mod`: the corpus and
            // `pngine` end up in one binary here, and two modules rooted at the
            // same file are a "file exists in modules 'bytecode' and 'bytecode0'"
            // compile error. The standalone harnesses have no such constraint.
            .{ .name = "malformed_corpus", .module = stdModule(b, target, optimize, "tests/zig/malformed/corpus.zig", &.{
                .{ .name = "bytecode", .module = bytecode_module },
            }) },
        });
        inline for (render_src_imports) |imp|
            render_test_mod.addAnonymousImport(imp[0], .{ .root_source_file = b.path(imp[1]) });
        inline for (render_snapshot_labels) |label|
            render_test_mod.addAnonymousImport(label ++ "_snapshot", .{ .root_source_file = b.path("tests/zig/render/snapshots/" ++ label ++ ".png") });
        // The SAME globbed list the golden gate imports (R1-04 A). The coverage
        // table used to be hand-typed here and had drifted to 111 of 116.
        render_test_mod.addAnonymousImport("fixture_list", .{ .root_source_file = fixture_list });
        const render_test = b.addTest(.{ .name = "render", .root_module = render_test_mod });
        const run_render_test = b.addRunArtifact(render_test);
        // Test execution must always run (B14).
        run_render_test.has_side_effects = true;
        render_test_step.dependOn(&run_render_test.step);

        // --- gen-render-snapshots: coverage gate (default) / regen (-- --regen) ---
        const render_gen_mod = stdModule(b, target, optimize, "tests/zig/render/render_test.zig", &.{
            .{ .name = "pngine", .module = lib_module },
        });
        inline for (render_src_imports) |imp|
            render_gen_mod.addAnonymousImport(imp[0], .{ .root_source_file = b.path(imp[1]) });
        render_gen_mod.addAnonymousImport("fixture_list", .{ .root_source_file = fixture_list });
        const render_gen_exe = b.addExecutable(.{ .name = "pngine-gen-render", .root_module = render_gen_mod });
        const run_render_gen = b.addRunArtifact(render_gen_exe);
        run_render_gen.addArtifactArg(cli); // argv[1] = built pngine path (children shell out to it)
        run_render_gen.addPassthruArgs(); // argv[2..] = --regen (optional)
        // It renders live (one subprocess per fixture + file writes), so it must always re-run
        // AND its stderr must reach the terminal — otherwise the drift diagnostic is
        // swallowed (infer_from_args → .ignore unless side effects are declared).
        run_render_gen.has_side_effects = true;
        gen_render_step.dependOn(&run_render_gen.step);

        // --- native lifetime balance: the wgpu refcount ledger (LEAK-01) ---
        // Separate root from render_test.zig because it asserts on process-global
        // counters: sharing a binary with the snapshot tests would let any
        // fixture's renders drift the ledger between a baseline and its
        // comparison. Rides `test-render` (same -Dgpu-native requirement, same
        // adapter, ~1s) so the native gate stays one command.
        const balance_mod = stdModule(b, target, optimize, "tests/zig/render/native_frame_balance_test.zig", &.{
            .{ .name = "pngine", .module = lib_module },
        });
        inline for (.{
            .{ "simple_triangle_sjon", "examples/simple_triangle.sjon" },
            .{ "simple_triangle_msaa_sjon", "examples/simple_triangle_msaa.sjon" },
            .{ "webgpu_deferred_rendering_sjon", "examples/webgpu_deferred_rendering.sjon" },
            // The valid-document reproduction for the create_texture_view guard
            // hole: one texture + one explicit (texture-view …) bound into the
            // pass, so a per-frame bytecode replay re-creates the view.
            .{ "texture_view_sjon", "examples/texture_view.sjon" },
        }) |imp|
            balance_mod.addAnonymousImport(imp[0], .{ .root_source_file = b.path(imp[1]) });
        const balance_test = b.addTest(.{ .name = "native-balance", .root_module = balance_mod });
        const run_balance_test = b.addRunArtifact(balance_test);
        // Test execution must always run (B14).
        run_balance_test.has_side_effects = true;
        render_test_step.dependOn(&run_balance_test.step);
    } else {
        const fail = b.addFail(
            "the native render gates require the wgpu-native backend. Rebuild on a " ++
                "macOS host with the vendored lib (scripts/download-wgpu-native.sh); " ++
                "npm binaries are GPU-less by design. If the lib IS present, the 0.17 " ++
                "configuration cache is holding a stale GPU-less verdict — rerun this " ++
                "step once with --cache-poison=poisoned.",
        );
        render_test_step.dependOn(&fail.step);
        gen_render_step.dependOn(&fail.step);
    }

    // ========================================================================
    // Schema export — generate the editor-facing TS `.d.ts` + JSON-Schema from
    // `schema/pngine.sjon` via SJON's `SchemaExport`. The tool embeds the SAME
    // `pngine_schema` bytes the compiler validates against, so the artifacts
    // can't drift from the live schema. Default mode diffs the committed
    // `schema/pngine.{d.ts,schema.json}` against a fresh export (exit 1 on
    // drift) — joined to `standalone_step` as a build-time gate. `--regen`
    // (forwarded via `-- --regen`) rewrites them after an intentional schema
    // edit. Self-contained native tool: not imported by `dsl_sjon`/the wasm
    // compiler, so the freestanding surface (`test-sjon-wasm`) is untouched.
    const schema_export_mod = stdModule(b, target, optimize, "tools/schema_export.zig", &.{
        .{ .name = "sjon", .module = sjon_mod },
    });
    schema_export_mod.addAnonymousImport("pngine_schema", .{
        .root_source_file = b.path("schema/pngine.sjon"),
    });
    const schema_export_exe = b.addExecutable(.{
        .name = "pngine-schema-export",
        .root_module = schema_export_mod,
    });
    const run_schema_export = b.addRunArtifact(schema_export_exe);
    // Verify/regen tool: always re-runs (B14).
    run_schema_export.has_side_effects = true;
    run_schema_export.addPassthruArgs();
    const schema_export_step = b.step("schema-export", "Verify schema/pngine.{d.ts,schema.json} match the schema (pass -- --regen to write)");
    schema_export_step.dependOn(&run_schema_export.step);
    standalone_step.dependOn(&run_schema_export.step);

    // ========================================================================
    // Surface capability export — project src/capabilities.zig into the
    // machine-readable matrix and the generated doc. Same verify/regen split
    // as schema-export: default mode diffs both committed artifacts (exit 1
    // on drift) and `-- --regen` writes them. The registry is an anonymous
    // import so this tool can never read a second, generated copy of itself.
    const capabilities_export_mod = stdModule(b, target, optimize, "tools/capabilities_export.zig", &.{});
    capabilities_export_mod.addAnonymousImport("pngine_capabilities", .{
        .root_source_file = b.path("src/capabilities.zig"),
        .imports = &.{.{ .name = "types", .module = types_module }},
    });
    const capabilities_export_exe = b.addExecutable(.{
        .name = "pngine-capabilities-export",
        .root_module = capabilities_export_mod,
    });
    const run_capabilities_export = b.addRunArtifact(capabilities_export_exe);
    // Verify/regen tool: always re-runs (B14).
    run_capabilities_export.has_side_effects = true;
    run_capabilities_export.addPassthruArgs();
    const capabilities_export_step = b.step("capabilities-export", "Verify schema/surface-capabilities.json and docs/capabilities.md match src/capabilities.zig (pass -- --regen to write)");
    capabilities_export_step.dependOn(&run_capabilities_export.step);
    standalone_step.dependOn(&run_capabilities_export.step);

    // Dedicated executor tests (moved to tests/zig/executor/)
    // Note: executor_test.zig needs DescriptorEncoder. Phase 5 B3 deleted the
    // legacy `dsl-complete` module, so it now imports the vendored encoder
    // (src/dsl_sjon/descriptor_encoder.zig, the byte-identical copy).
    const executor_dedicated_mod = stdModule(b, target, optimize, "tests/zig/test_executor.zig", &.{
        .{ .name = "executor", .module = executor_mod },
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "descriptor_encoder", .module = vendored_mods.descriptor_encoder },
    });
    addStandaloneTest(b, standalone_step, executor_step, "executor-dedicated", executor_dedicated_mod);

    // Wire-conformance for the SHIPPING executor (src/wasm_entry.zig), compiled
    // for the NATIVE target. Only linkable since item 1.1 (§221) gated off the
    // `env.log` import by default (`debug_log` off) — with the log sites pruned
    // there is no `extern "env"` symbol for a native linker to resolve. This
    // proves wasm_entry's hand-written skipOpcodeParams + executeOpcode consume
    // the exact operand bytes the emitter produced, for every opcode — the same
    // net wire_conformance_test.zig runs against the reference interpreter.
    // Plugins default-on (the all-on default module), so every handler runs.
    const wasm_entry_step = b.step("test-wasm-entry", "Run wasm_entry (shipping executor) wire-conformance tests");
    const wasm_entry_native_mod = stdModule(b, target, optimize, "src/wasm_entry.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "wasm_config", .module = wasm_default_config.createModule() },
        .{ .name = "plugins", .module = pluginDefaultModule(b) },
    });
    const wasm_entry_test_mod = stdModule(b, target, optimize, "tests/zig/test_wasm_entry.zig", &.{
        .{ .name = "wasm_entry", .module = wasm_entry_native_mod },
        .{ .name = "bytecode", .module = bytecode_mod },
    });
    addStandaloneTest(b, standalone_step, wasm_entry_step, "wasm-entry", wasm_entry_test_mod);

    // Same wire-conformance fixtures over a CORE-ONLY executor (every optional
    // plugin off). Here executeOpcode routes every render/compute/texture/wasm
    // opcode through its plugin-disabled `else` arm — which item 2.1 unified onto
    // wire_schema.skipParams. This proves those disabled arms consume exactly the
    // instruction, the same guarantee the all-on build gives the enabled arms.
    const wasm_entry_core_mod = stdModule(b, target, optimize, "src/wasm_entry.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "wasm_config", .module = wasm_default_config.createModule() },
        .{ .name = "plugins", .module = pluginCoreModule(b) },
    });
    const wasm_entry_core_test_mod = stdModule(b, target, optimize, "tests/zig/test_wasm_entry.zig", &.{
        .{ .name = "wasm_entry", .module = wasm_entry_core_mod },
        .{ .name = "bytecode", .module = bytecode_mod },
    });
    addStandaloneTest(b, standalone_step, wasm_entry_step, "wasm-entry-core", wasm_entry_core_test_mod);

    // ========================================================================
    // VGPU-09 Task 4 — the one-time slot's wire budget. Task 3 widened :init
    // with no wire change; these modules prove it rather than assert it.
    //
    //   • once-wire (compiler/bytecode): every opcode the widened fixture emits
    //     is in the frozen 8051bca4 inventory; the synthetic pass's define_pass
    //     record is well formed and a torn descriptor is refused; the
    //     compute-init corpus is byte-identical to a checked-in SHA-256
    //     manifest produced by the base commit's CLI; the once_generated_name
    //     collision stays a compile refusal. `gen-once-wire-identity` is the
    //     regen half (`-- --regen <pngb-dir> --base <sha>`).
    //   • once-wire-reference / once-wire-shipping: the reference scanner walks
    //     the synthetic-pass payload to its bytecode end; the shipping executor
    //     refuses an unknown flag bit in that pass; ABI museum generation 2
    //     (pinned 2026-11-20, before plan 09) replays the then-stream recorded
    //     at pin time under both executors.
    // ========================================================================
    const once_wire_mod = stdModule(b, target, optimize, "tests/zig/once_wire.zig", &.{
        .{ .name = "dsl_sjon", .module = sjon_test_mod },
        .{ .name = "bytecode", .module = bytecode_mod },
    });
    once_wire_mod.addAnonymousImport("fixture_list", .{ .root_source_file = fixture_list });
    for ([_]struct { dir: []const u8, names: []const []const u8 }{
        .{ .dir = "examples", .names = sjon_root_fixtures },
        .{ .dir = "examples/samples", .names = sjon_sample_fixtures },
    }) |group| {
        for (group.names) |name| {
            const src = b.path(b.fmt("{s}/{s}.sjon", .{ group.dir, name }));
            once_wire_mod.addAnonymousImport(b.fmt("{s}_sjon", .{name}), .{ .root_source_file = src });
        }
    }
    once_wire_mod.addAnonymousImport("once_wire_sjon", .{
        .root_source_file = b.path("tests/fixtures/vgpu-once-wire/once-wire.sjon"),
    });
    once_wire_mod.addAnonymousImport("once_wire_pngb", .{
        .root_source_file = b.path("tests/fixtures/vgpu-once-wire/once-wire.pngb"),
    });
    once_wire_mod.addAnonymousImport("once_wire_identity_manifest", .{
        .root_source_file = b.path("tests/fixtures/vgpu-once-wire/byte-identity.manifest"),
    });
    once_wire_mod.addAnonymousImport("once_generated_name_sjon", .{
        .root_source_file = b.path("examples/invalid/once_generated_name.sjon"),
    });
    const once_wire_step = b.step("test-once-wire", "Prove the VGPU-09 one-time :init adds no wire record and keeps compute-init payloads byte-identical");
    addStandaloneTest(b, standalone_step, once_wire_step, "once-wire", once_wire_mod);

    const once_wire_gen = b.addExecutable(.{
        .name = "gen-once-wire-identity",
        .root_module = once_wire_mod,
    });
    const run_gen_once_wire = b.addRunArtifact(once_wire_gen);
    // Verify/regen tool: always re-runs (B14).
    run_gen_once_wire.has_side_effects = true;
    run_gen_once_wire.addPassthruArgs();
    const once_wire_gen_step = b.step("gen-once-wire-identity", "Print the VGPU-09 compute-init SHA-256 manifest from PNGBs a base compiler emitted (-- --regen <dir> --base <sha>)");
    once_wire_gen_step.dependOn(&run_gen_once_wire.step);

    // Two roots, not one: Zig assigns each source file to exactly one module,
    // and the executor/wasm_entry roots both own `executor/plugins.zig`. The
    // scanner and old-payload reference replay need `executor`; the unknown-flag
    // refusal and old-payload shipping replay need `wasm_entry`.
    const once_wire_reference_mod = stdModule(b, target, optimize, "tests/zig/once_wire_reference.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "executor", .module = executor_mod },
    });
    const once_wire_shipping_mod = stdModule(b, target, optimize, "tests/zig/once_wire_shipping.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "wasm_entry", .module = wasm_entry_native_mod },
    });
    for ([_]*std.Build.Module{ once_wire_reference_mod, once_wire_shipping_mod }) |mod| {
        mod.addAnonymousImport("once_wire_pngb", .{
            .root_source_file = b.path("tests/fixtures/vgpu-once-wire/once-wire.pngb"),
        });
        mod.addAnonymousImport("old_payload_pngb", .{
            .root_source_file = b.path("tests/npm/fixtures/abi/v2/payloads/simple_triangle.pngb"),
        });
        mod.addAnonymousImport("old_payload_log", .{
            .root_source_file = b.path("tests/npm/fixtures/abi/v2/golden/simple_triangle.log"),
        });
    }
    const once_wire_reference_step = b.step("test-once-wire-reference", "Run the VGPU-09 one-time wire fixture through the reference scanner and old-payload replay");
    addStandaloneTest(b, standalone_step, once_wire_reference_step, "once-wire-reference", once_wire_reference_mod);
    const once_wire_shipping_step = b.step("test-once-wire-shipping", "Run the VGPU-09 one-time wire fixture through the shipping executor");
    addStandaloneTest(b, standalone_step, once_wire_shipping_step, "once-wire-shipping", once_wire_shipping_mod);

    // ========================================================================
    // VGPU-09 Task 5 — reference/shipping command parity on one payload.
    //
    // The reference half is this Zig root: the fixture is run through
    // `Dispatcher(MockGPU)` with the worker's init/frame lifecycle and its call
    // log is compared to the committed golden. The shipping half is
    // tests/npm/vgpu-init-parity.test.js: the same payload is driven through
    // the REAL worker-core message spine in Node, and the shipping executor's
    // command buffer is decoded and compared to the same golden. The two
    // executor roots cannot be linked in one Zig compilation (wasm_entry.zig
    // owns executor/command_buffer.zig by relative import), so one fixture and
    // one golden compared from both sides is the agreement.
    // ========================================================================
    const init_parity_mod = stdModule(b, target, optimize, "tests/zig/init_parity_reference.zig", &.{
        .{ .name = "bytecode", .module = bytecode_mod },
        .{ .name = "executor", .module = executor_mod },
    });
    init_parity_mod.addAnonymousImport("init_parity_pngb", .{
        .root_source_file = b.path("tests/fixtures/vgpu-init-parity/init-parity.pngb"),
    });
    init_parity_mod.addAnonymousImport("init_parity_golden", .{
        .root_source_file = b.path("tests/fixtures/vgpu-init-parity/expected-stream.txt"),
    });
    init_parity_mod.addAnonymousImport("init_parity_recurring_pngb", .{
        .root_source_file = b.path("tests/fixtures/vgpu-init-parity/init-parity-recurring.pngb"),
    });
    init_parity_mod.addAnonymousImport("init_parity_recurring_golden", .{
        .root_source_file = b.path("tests/fixtures/vgpu-init-parity/expected-recurring-stream.txt"),
    });
    const init_parity_step = b.step("test-init-parity", "Run the VGPU-09 reference half of the init command parity");
    addStandaloneTest(b, standalone_step, init_parity_step, "init-parity", init_parity_mod);

    // Dynamic compiler I/O ownership (memcap 01.1). Rooted at the leaf helper,
    // so the native sweep exercises the same allocation/free mechanics the
    // wasm compiler uses without pulling in dsl_sjon or any executor module.
    const wasm_compiler_io_step = b.step("test-wasm-compiler-io", "Run dynamic compiler source-ownership tests");
    const wasm_compiler_io_mod = stdModule(b, target, optimize, "src/wasm_compiler_io.zig", &.{});
    const wasm_compiler_io_test_mod = stdModule(b, target, optimize, "tests/zig/wasm_compiler_io.zig", &.{
        .{ .name = "wasm_compiler_io", .module = wasm_compiler_io_mod },
    });
    addStandaloneTest(b, standalone_step, wasm_compiler_io_step, "wasm-compiler-io", wasm_compiler_io_test_mod);

    // Ancillary module (MVP matrix generator for WASM)
    const ancillary_step = b.step("test-ancillary", "Run ancillary WASM module tests");
    const ancillary_mod = stdModule(b, target, optimize, "src/ancillary/mvp.zig", &.{});
    addStandaloneTest(b, standalone_step, ancillary_step, "ancillary", ancillary_mod);

    // Make 'zig build test' also run standalone dedicated tests
    test_step.dependOn(standalone_step);

    // Coverage step (requires kcov installed)
    const coverage_step = b.step("coverage", "Run tests with coverage (requires kcov)");

    // Build test executable for coverage (don't run it directly)
    const coverage_tests = b.addTest(.{
        .root_module = lib_module,
    });

    // Run kcov with the test binary
    const run_coverage = b.addSystemCommand(&.{
        "kcov",
        "--clean",
        "--include-path=src",
        "--exclude-pattern=test.zig,_test.zig",
        "--exclude-line=unreachable,@panic",
        "coverage",
    });
    run_coverage.addArtifactArg(coverage_tests);
    coverage_step.dependOn(&run_coverage.step);

    // CLI tests
    const cli_test_module = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_test_module.addImport("pngine", lib_module);
    cli_test_module.addImport("build_options", build_options.createModule());
    addExecutorBlobs(b, cli_test_module, wasm.getEmittedBin(), executor_artifacts);
    if (wamr_lib) |lib| linkWamr(cli_test_module, lib, wamr_dep);

    const cli_tests = b.addTest(.{
        .root_module = cli_test_module,
    });
    cli_tests.step.dependOn(&wasm.step);
    const run_cli_tests = b.addRunArtifact(cli_tests);
    // Test execution must always run (B14).
    run_cli_tests.has_side_effects = true;
    test_step.dependOn(&run_cli_tests.step);
    // The unfiltered root on its own: `cli-play` keeps one file, so a test that
    // does not compile anywhere under `src/cli.zig` — or one only this root
    // includes — is otherwise seen only when the whole suite runs.
    const cli_all_step = b.step("test-cli", "Run the unfiltered CLI test root (src/cli.zig)");
    cli_all_step.dependOn(&run_cli_tests.step);

    // Play tests are rooted at src/cli.zig: a module rooted at
    // src/cli/play.zig cannot compile because render.zig imports
    // ../test_utils.zig, outside a src/cli/ module root (same constraint as
    // src/png/extract.zig:30-33 and this file's CLI test module). Filtering on
    // the module-path prefix keeps this lane focused on play tests while still
    // covering play.zig and play_html.zig (whose full names both begin
    // `cli.play`); `zig build test` retains the unfiltered CLI suite as the
    // completeness net.
    const cli_play_tests = b.addTest(.{
        .name = "cli-play",
        .root_module = cli_test_module,
        .filters = &.{"cli.play"},
    });
    cli_play_tests.step.dependOn(&wasm.step);
    const run_cli_play_tests = b.addRunArtifact(cli_play_tests);
    // Test execution must always run (B14).
    run_cli_play_tests.has_side_effects = true;
    const cli_play_step = b.step("test-cli-play", "Run play-command tests (rooted at src/cli.zig)");
    cli_play_step.dependOn(&run_cli_play_tests.step);
    test_step.dependOn(&run_cli_play_tests.step);

    // Dedicated CLI tests (moved to tests/zig/cli/)
    const cli_dedicated_mod = stdModule(b, target, optimize, "tests/zig/test_cli.zig", &.{
        .{ .name = "cli", .module = cli_test_module },
        // 02.C2: walk_test.zig reads the museum PNGs through the lib's
        // walker beside the CLI it drives.
        .{ .name = "pngine", .module = lib_module },
    });
    const cli_dedicated_test = b.addTest(.{ .name = "cli-dedicated", .root_module = cli_dedicated_mod });
    cli_dedicated_test.step.dependOn(&wasm.step);
    const run_cli_dedicated = b.addRunArtifact(cli_dedicated_test);
    // Test execution must always run (B14).
    run_cli_dedicated.has_side_effects = true;
    test_step.dependOn(&run_cli_dedicated.step);

    // CLI pipe e2e — the `-` stdin/stdout convention. An executable, not a
    // test: the only way to observe what the CLI does with real file
    // descriptors is to spawn it, and a spawned child needs the built binary's
    // path, which `addArtifactArg` supplies as argv[1]. Same shape as
    // gen-goldens / gen-render-snapshots, minus their -Dgpu-native gate — this
    // one runs anywhere, so `test` depends on it.
    const pipe_e2e_mod = stdModule(b, target, optimize, "tests/zig/cli/pipe_e2e.zig", &.{});
    // The tty-guard case allocates a pty, and std has no API for that: the
    // four steps (posix_openpt/grantpt/unlockpt/ptsname) are libc. macOS links
    // libSystem regardless; this is what makes the same code link elsewhere.
    pipe_e2e_mod.link_libc = true;
    const pipe_e2e = b.addExecutable(.{ .name = "pngine-pipe-e2e", .root_module = pipe_e2e_mod });
    const run_pipe_e2e = b.addRunArtifact(pipe_e2e);
    // Spawns the CLI and observes real fds; always re-runs (B14).
    run_pipe_e2e.has_side_effects = true;
    run_pipe_e2e.addArtifactArg(cli);
    const pipe_step = b.step("test-cli-pipe", "Run CLI stdin/stdout pipe e2e (spawns the built binary)");
    pipe_step.dependOn(&run_pipe_e2e.step);
    test_step.dependOn(&run_pipe_e2e.step);

    // ------------------------------------------------------------------
    // Source-only cut: no tests/ directory
    // ------------------------------------------------------------------
    //
    // `scripts/mirror.sh` publishes the engine without tests — it deletes
    // tests/ and strips every inline `test {}` block. The steps above are all
    // rooted at files in there, so in the public release repo `zig build test`
    // died with `failed to check cache: 'tests/zig/test_bytecode.zig'
    // FileNotFound`, which reads like a broken checkout rather than a
    // deliberate cut.
    //
    // Dropping the dependencies here, rather than guarding ~25 registration
    // sites, keeps this to one block that CANNOT fire in the development
    // repo: tests/ is present, so the branch is dead. And it fails loudly
    // instead of reporting a green run over zero tests (pitfall 43) — a
    // reviewer who types `zig build test` gets told where the tests live.
    const tests_present = buildRootFilePresent(b, "tests");
    if (!tests_present) {
        const fail = b.addFail(
            "this is a release cut: the test suite (tests/) is not part of the " ++
                "public repositories. `zig build` and `zig build drift` do work " ++
                "in this checkout.",
        );
        for ([_]*std.Build.Step{ test_step, fast_test_step, standalone_step, render_test_step }) |s| {
            s.dependencies.clearRetainingCapacity();
            s.dependOn(&fail.step);
        }
    }

    // Benchmark executable
    const bench_module = stdModule(b, target, optimize, "src/benchmark.zig", &.{
        .{ .name = "pngine", .module = lib_module },
    });

    const bench = b.addExecutable(.{
        .name = "pngine-bench",
        .root_module = bench_module,
    });

    const run_bench = b.addRunArtifact(bench);
    // Benchmarks are meaningless cached; always re-run (B14).
    run_bench.has_side_effects = true;
    const bench_step = b.step("bench", "Run performance benchmarks");
    bench_step.dependOn(&run_bench.step);

    // WASM build step (wasm artifact defined earlier for CLI embedding)
    const wasm_step = b.step("wasm", "Build WASM for browser");
    wasm_step.dependOn(&b.addInstallArtifact(wasm, .{}).step);

    // Micro WASM: stripped-down executor for size-coding (demoscene, JS13K)
    // Reduced buffer sizes: 16KB bytecode, 32KB data, 8KB commands, 8 passes
    {
        const micro_config = b.addOptions();
        micro_config.addOption(u32, "max_bytecode_kb", 16);
        micro_config.addOption(u32, "max_data_kb", 32);
        micro_config.addOption(u32, "command_buffer_kb", 8);
        micro_config.addOption(u32, "max_wgsl_modules", 16);
        micro_config.addOption(u32, "max_passes", 8);

        const micro_module = stdModule(b, wasm_target, .small, "src/wasm_entry.zig", &.{
            .{ .name = "types", .module = wasm_types_module },
            .{ .name = "bytecode", .module = wasm_bytecode_module },
            .{ .name = "wasm_config", .module = micro_config.createModule() },
            .{ .name = "plugins", .module = pluginDefaultModule(b) },
        });

        const micro_wasm = b.addExecutable(.{
            .name = "pngine-micro",
            .root_module = micro_module,
        });
        micro_wasm.rdynamic = true;
        micro_wasm.entry = .disabled;

        const micro_step = b.step("wasm-micro", "Build micro WASM executor (reduced buffers for size-coding)");
        micro_step.dependOn(&b.addInstallArtifact(micro_wasm, .{}).step);
    }

    // Executor variants are built earlier (before CLI) so they can be embedded.
    // See "Executor Variants" section above.
    // The `executors_step` and `executor_artifacts` are defined there.

    // WASM Compiler: DSL → PNGB in the browser (for live preview)
    const wasm_compiler_step = b.step("wasm-compiler", "Build WASM compiler module");

    // Reflect module for WASM target (with native wgslender)
    //
    // `.lsp = false` for the same reason the native dependency passes it
    // (`d7801c91`): true makes wgslender fetch and import its own URL-pinned
    // SJON beside this project's `../SJON` path dep, and Zig 0.16 refuses one
    // generated `options.zig` as the root of two modules. Leaving it off here
    // broke `zig build wasm-compiler` — the step that synchronizes the
    // committed `npm/pngine/schema/pngine.sjon` — which is how it went
    // unnoticed: every other gate in the tree builds a different graph.
    const wasm_wgslender_dep = b.dependency("wgslender", .{
        .target = wasm_target,
        .optimize = .small,
        .lsp = false,
    });
    const wasm_reflect_module = stdModule(b, wasm_target, .small, "src/reflect.zig", &.{
        .{ .name = "wgslender", .module = wasm_wgslender_dep.module("wgslender") },
    });

    // WASM compiler module
    const wasm_compiler_module = stdModule(b, wasm_target, .small, "src/wasm_compiler.zig", &.{
        .{ .name = "types", .module = wasm_types_module },
        .{ .name = "bytecode", .module = wasm_bytecode_module },
        .{ .name = "reflect", .module = wasm_reflect_module },
    });

    // PNG module for PNG encoding and bytecode embedding. Imports the payload
    // module (02.C2): envelope.zig is pure std, so it crosses to wasm32
    // without new deps.
    const wasm_payload_module = stdModule(b, wasm_target, .small, "src/payload/main.zig", &.{});
    const wasm_png_module = stdModule(b, wasm_target, .small, "src/png/main.zig", &.{
        .{ .name = "payload", .module = wasm_payload_module },
    });
    wasm_compiler_module.addImport("png", wasm_png_module);

    // ── SJON host for wasm32-freestanding (in-browser .sjon compile) ─────────
    // Phase 3 Commit 4: the SAME dsl_sjon module the CLI imports, cross-compiled
    // for the in-browser compiler. CRITICAL (mirrors the native §57 discipline):
    // reuse the SAME `wasm_types_module` / `wasm_bytecode_module` instances
    // `wasm_compiler_module` imports, so dsl_sjon's `format.PluginSet` is the
    // IDENTICAL type `getExecutorWasm` expects — no adapter across the boundary
    // (`format.zig` imports `plugins` from `types`, so both trace to one
    // `wasm_types_module`). This is the first build of the FULL dsl_sjon host
    // (Compiler+Emitter+values+shapes+…+sjon) for wasm32-freestanding —
    // `test-sjon-wasm` only proved the bare `sjon` dep links libc-free. The four
    // vendored sub-modules import only `types`/std (+ mesh blobs) → no
    // bytecode-instance skew, same as the native block.
    const wasm_executor_module = stdModule(b, wasm_target, .small, "src/executor/standalone.zig", &.{
        .{ .name = "bytecode", .module = wasm_bytecode_module },
    });
    const wasm_dsl_sjon_mod = addDslSjonModule(b, wasm_target, .small, "src/dsl_sjon/Compiler.zig", .{
        .types = wasm_types_module,
        .bytecode = wasm_bytecode_module,
        .reflect = wasm_reflect_module,
        .executor = wasm_executor_module,
        .sjon = wasm_sjon_mod,
        .vendored = dslSjonVendored(b, wasm_target, .small, wasm_types_module),
    });
    wasm_compiler_module.addImport("dsl_sjon", wasm_dsl_sjon_mod);

    // Embed all executor variant WASMs (for compileToPng)
    for (executor_artifacts) |artifact| {
        wasm_compiler_module.addAnonymousImport(b.fmt("executor_{s}", .{artifact.name}), .{
            .root_source_file = artifact.bin,
        });
    }

    const wasm_compiler = b.addExecutable(.{
        .name = "pngine-compiler",
        .root_module = wasm_compiler_module,
    });
    wasm_compiler.rdynamic = true;
    wasm_compiler.entry = .disabled;

    const install_wasm_compiler = b.addInstallArtifact(wasm_compiler, .{
        .dest_dir = .{ .override = .{ .custom = "playground" } },
    });
    wasm_compiler_step.dependOn(&install_wasm_compiler.step);
    wasm_compiler_step.dependOn(executors_step);

    // Also copy the compiler WASM + schema into the npm package. pnpm packs
    // npm/pngine by its `files` list, so anything a downstream consumer (e.g.
    // pstudio) resolves through node_modules must exist in-package. The wasm
    // is a gitignored build product (like dist/); the schema copy is
    // committed and drift-gated.
    const install_npm_wasm_compiler = b.addInstallArtifact(wasm_compiler, .{
        .dest_dir = .{ .override = .{ .custom = "../npm/pngine/wasm" } },
    });
    wasm_compiler_step.dependOn(&install_npm_wasm_compiler.step);
    const install_npm_schema = b.addInstallFile(
        b.path("schema/pngine.sjon"),
        "../npm/pngine/schema/pngine.sjon",
    );
    wasm_compiler_step.dependOn(&install_npm_schema.step);

    // Web build: WASM + JS files for browser deployment
    // Uses source JS files for development (works with Vite dev server)
    // For production bundles, use: node npm/pngine/scripts/bundle.cjs
    const web_step = b.step("web", "Build demo bundle (WASM + JS)");

    // Include compiler WASM in web build
    web_step.dependOn(wasm_compiler_step);

    // Install ancillary mvp.wasm to playground/assets directory
    const install_mvp_wasm = b.addInstallArtifact(mvp_wasm, .{
        .dest_dir = .{ .override = .{ .custom = "playground/assets" } },
    });
    web_step.dependOn(&install_mvp_wasm.step);

    // Also copy WASM to npm package directory
    const install_npm_wasm = b.addInstallArtifact(wasm, .{
        .dest_dir = .{ .override = .{ .custom = "../npm/pngine/wasm" } },
    });
    web_step.dependOn(&install_npm_wasm.step);

    // Copy demo HTML files.
    //
    // The gallery page IS this list's consumer contract: Vite's root is
    // zig-out/playground and `appType: 'mpa'`, so a page that is not installed
    // here 404s no matter what sits in tools/. It reads `./gallery.json` (the
    // generated VGPU-15 index, installed below) and the committed thumbnail
    // trees, so the page and its facts survive `zig build web` together.
    const html_files = [_][]const u8{
        "tools/playground/index.html",
        "tools/inspector/inspect.html",
        "tools/gallery/gallery.html",
    };
    for (html_files) |file| {
        const install_file = b.addInstallFile(b.path(file), b.fmt("playground/{s}", .{std.fs.path.basename(file)}));
        web_step.dependOn(&install_file.step);
    }

    // VGPU-15 Task 2 gallery data: the generated index is the page's only
    // source of counts, and the committed real images are the only thumbnails
    // it may show. Both are copied under the Vite root; an `unavailable`
    // entry has no file here and the page says so rather than showing a
    // placeholder. `docs/plans/` (the index) and `tests/`+`site/` (the images)
    // are stripped from the release cut, so each install is guarded.
    const gallery_index_path = "docs/plans/vgpu/15-gallery-index.json";
    const gallery_index_present = buildRootFilePresent(b, gallery_index_path);
    if (gallery_index_present) {
        const install_gallery_index = b.addInstallFile(b.path(gallery_index_path), "playground/gallery.json");
        web_step.dependOn(&install_gallery_index.step);
    }
    const gallery_thumbnail_trees = [_]struct { src: []const u8, dest: []const u8 }{
        .{ .src = "tests/zig/render/snapshots", .dest = "playground/gallery/tests/zig/render/snapshots" },
        .{ .src = "site/src/samples", .dest = "playground/gallery/site/src/samples" },
    };
    for (gallery_thumbnail_trees) |tree| {
        const present = buildRootFilePresent(b, tree.src);
        if (!present) continue;
        const install_gallery_thumbnails = b.addInstallDirectory(.{
            .source_dir = b.path(tree.src),
            .install_dir = .{ .custom = tree.dest },
            .install_subdir = "",
            .include_extensions = &.{".png"},
        });
        web_step.dependOn(&install_gallery_thumbnails.step);
    }

    // Copy ALL JS modules from npm/pngine/src/ to the playground. A directory
    // glob — NOT a hand-maintained list — so a newly-added module can't be
    // forgotten: that omission shipped a broken dev demo during the JS arc
    // (gpu.js imported the new descriptor-decode.js, absent from the old list,
    // so Vite 500'd the whole module graph; journal §204). `.mjs` bundler entry
    // points are intentionally excluded.
    const install_src_js = b.addInstallDirectory(.{
        .source_dir = b.path("npm/pngine/src"),
        .install_dir = .{ .custom = "playground" },
        .install_subdir = "",
        .include_extensions = &.{".js"},
    });
    web_step.dependOn(&install_src_js.step);

    // Per-file install: index.js is ALSO exposed as pngine.js (the demo's public
    // entry point).
    const SrcFile = struct { src: []const u8, dest: []const u8 };
    const js_files = [_]SrcFile{
        .{ .src = "npm/pngine/src/index.js", .dest = "playground/pngine.js" },
    };
    for (js_files) |file| {
        const install_file = b.addInstallFile(b.path(file.src), file.dest);
        web_step.dependOn(&install_file.step);
    }

    // Web bundle: minified production bundles (requires Node.js + esbuild)
    // Produces npm/pngine/dist/{viewer,dev,core,executor}.mjs with DEBUG=false
    const web_bundle_step = b.step("web-bundle", "Build minified production JS bundle");
    web_bundle_step.dependOn(web_step);
    const bundle_cmd = b.addSystemCommand(&.{ "node", "npm/pngine/scripts/bundle.cjs" });
    web_bundle_step.dependOn(&bundle_cmd.step);

    // Committed play runtime: src/cli/play_runtime.min.mjs
    // <- `node scripts/gen-play-runtime.mjs`
    //
    // The play page embeds this asset with @embedFile and hands it to the
    // browser as a Blob module, so the CLI ships a runtime without requiring
    // Node or esbuild at build time. The generator runs the npm bundler and
    // copies dist/dev.mjs byte-for-byte; it must run LOCALLY (esbuild lives in
    // node_modules), never through obs.
    const gen_play_runtime_step = b.step("gen-play-runtime", "Regenerate the committed play runtime from npm/pngine/dist/dev.mjs");
    const gen_play_runtime = b.addSystemCommand(&.{ "node", "scripts/gen-play-runtime.mjs" });
    gen_play_runtime_step.dependOn(&gen_play_runtime.step);

    // One command for "is any generated artifact stale?".
    //
    // Every gate below is the verify half of a regenerate/verify pair, and each
    // was previously reachable only by hand — a gate nobody runs is not a gate.
    // `schema-export` already blocks `test-standalone`; these join it so the
    // rest can't rot in place the way the website's gallery payloads did
    // (journal §268 — those left with the site in §302, and the gate with them:
    // an artifact this repo no longer stores cannot go stale in this repo).
    //
    // They run in check mode UNCONDITIONALLY: passthrough args are
    // deliberately not wired (no `addPassthruArgs` on these steps), so
    // `zig build drift -- --regen` cannot talk a gate into rewriting the
    // artifact it is supposed to be judging. Regenerating is always the
    // sibling step's job, named in each comment.
    //
    // Requires Node.js (all but the schema export are node scripts). That is
    // why this hangs off `test`, the full developer suite, and not off
    // `test-standalone`/`test-fast`, which stay pure-Zig and fast.
    //
    // Several skip cleanly when their input is absent, and say so (each says
    // which input in its own comment below).
    // `test` depends on `drift`, so without that a release clone fails its own
    // suite on things it was never meant to carry: journal-toc and
    // check-bundle-doc and check-sjon-reference read files `.mirrorignore`
    // strips, webgpu-enums needs the external/gpuweb clone, gen-js-fragments
    // needs terser out of node_modules. A skip is never total —
    // check-bundle-doc errors if EVERY table it knows about is gone, and
    // check-sjon-reference errors if it parses no forms out of the schema.
    const drift_step = b.step("drift", "Verify every generated artifact is current (schema, journal index, npm versions+metadata, executor wasm + its no-allocator property, wgpu wrapper coverage, npm schema, bundle doc, js fragments, play runtime, webgpu enums, sjon reference, sugar ledger, payload kinds, cli flags, llms.txt, doc fences, installed package content manifest + examples, overhaul shape, init-contract fixture, compile-inference table, WGSL-package substrate measurement, shader-hygiene measurement, gallery-facts table + index + page, discoverability-facts table, performance-facts table, shared-context measurement)");

    // schema/pngine.{d.ts,schema.json} <- `zig build schema-export -- --regen`
    const drift_schema = b.addRunArtifact(schema_export_exe);
    // Drift gate: a cached verdict is no verdict (B14).
    drift_schema.has_side_effects = true;
    drift_step.dependOn(&drift_schema.step);

    // schema/surface-capabilities.json + docs/capabilities.md
    // <- `zig build capabilities-export -- --regen`
    const drift_capabilities = b.addRunArtifact(capabilities_export_exe);
    // Drift gate: a cached verdict is no verdict (B14).
    drift_capabilities.has_side_effects = true;
    drift_step.dependOn(&drift_capabilities.step);

    // The inventory gate: every schema form and OpCode member classified in
    // exactly one place, every plugin named, and the JSON equal to the Zig
    // table. A stale generated file already fails the export run above; this
    // names the offending form/opcode/id/cell instead.
    const drift_capabilities_gate = b.addSystemCommand(&.{ "node", "scripts/check-capabilities.mjs" });
    drift_step.dependOn(&drift_capabilities_gate.step);

    // docs/journal.md section index <- `node scripts/journal-toc.mjs`
    const drift_journal = b.addSystemCommand(&.{ "node", "scripts/journal-toc.mjs", "--check" });
    drift_step.dependOn(&drift_journal.step);

    // npm package version lockstep <- `node npm/pngine/scripts/sync-versions.mjs`
    const drift_versions = b.addSystemCommand(&.{ "node", "npm/pngine/scripts/sync-versions.mjs", "--check" });
    drift_step.dependOn(&drift_versions.step);

    // npm/pngine/wasm/pngine.wasm <- `zig build web`
    //
    // The committed runtime-fallback executor (downstream consumers like
    // pstudio resolve the same file via the npm package) rots in place when
    // the executor changes — the §291 opcode sweep shipped without
    // refreshing it (§292). Byte-exact, which it can afford to be because the
    // executor build is reproducible.
    const drift_npm_wasm = b.addSystemCommand(&.{
        "sh", "-c",
        \\cmp -s "$0" "$1" || {
        \\  echo "npm/pngine/wasm/pngine.wasm is stale (committed != built executor)." >&2
        \\  echo "Regenerate with: zig build web" >&2
        \\  exit 1
        \\}
    });
    drift_npm_wasm.addFileArg(wasm.getEmittedBin());
    drift_npm_wasm.addArg("npm/pngine/wasm/pngine.wasm");
    drift_step.dependOn(&drift_npm_wasm.step);

    // The executor allocates nothing — checked in the shipped bytes.
    //
    // A module can only get more memory through `memory.grow`, so its absence
    // from the code section IS the property. Nothing gated it before: the
    // "fixed-size .bss, no allocator" design was true, load-bearing (§309's
    // flat-`wasmBytes` soak leans on it), and one `std.heap.wasm_allocator`
    // away from shipping otherwise in silence. Not a regenerate/verify pair
    // like its neighbours — there is nothing to regenerate, only something that
    // must stay true. (LEAK-09 E)
    const drift_executor_static = b.addSystemCommand(&.{ "node", "scripts/check-executor-static.mjs" });
    drift_step.dependOn(&drift_executor_static.step);

    // Every wgpu reference goes through src/gpu/wgpu_c.zig's wrappers.
    //
    // The refcount ledger those wrappers keep is what the LEAK-01/02/04 balance
    // tests assert on, and it is only as complete as the claim that nothing
    // reaches wgpu around it. That claim lived in a COMMENT, was false, and the
    // one kind that escaped (surfaces) was the one kind nothing could see leak.
    // Same shape as the gate above: nothing to regenerate, just something that
    // must stay true. (LEAK-04)
    const drift_wgpu_wrappers = b.addSystemCommand(&.{ "node", "scripts/check-wgpu-wrappers.mjs" });
    drift_step.dependOn(&drift_wgpu_wrappers.step);

    // npm/pngine/schema/* <- the two generated schema sources
    //
    // The npm package ships the schema (the editor imports
    // `pngine/schema/pngine.sjon?raw`) and the capability matrix (a consumer
    // packages the registry with it); each committed copy must stay
    // byte-identical to its single source of truth. The instructions are per
    // pair, because the two artifacts have different generators.
    const drift_npm_schema = b.addSystemCommand(&.{
        "sh", "-c",
        \\cmp -s "$0" "$1" || {
        \\  echo "npm/pngine/schema/pngine.sjon is stale (committed != schema/pngine.sjon)." >&2
        \\  echo "Regenerate with: zig build wasm-compiler" >&2
        \\  exit 1
        \\}
        \\cmp -s "$2" "$3" || {
        \\  echo "npm/pngine/schema/surface-capabilities.json is stale (committed != schema/surface-capabilities.json)." >&2
        \\  echo "Regenerate with: zig build capabilities-export -- --regen, then copy schema/surface-capabilities.json over npm/pngine/schema/surface-capabilities.json (the step writes only the repository's copy)" >&2
        \\  exit 1
        \\}
    });
    drift_npm_schema.addArg("schema/pngine.sjon");
    drift_npm_schema.addArg("npm/pngine/schema/pngine.sjon");
    drift_npm_schema.addArg("schema/surface-capabilities.json");
    drift_npm_schema.addArg("npm/pngine/schema/surface-capabilities.json");
    drift_step.dependOn(&drift_npm_schema.step);

    // docs/publishing.md's bundle table <- hand-written, checked against
    // `npm/pngine/scripts/bundle.cjs`.
    //
    // The odd one out: there is no regen sibling, because the artifact is
    // PROSE. That is also why it needed a gate more than the others did — the
    // table documented `browser.mjs` (a file the bundler actively deletes) and
    // missed the whole player-profile split, for two refactors, because nothing
    // ever compared it to the build (§324).
    const drift_bundle_doc = b.addSystemCommand(&.{ "node", "scripts/check-bundle-doc.mjs", "--check" });
    drift_step.dependOn(&drift_bundle_doc.step);

    // src/cli/js_fragments.zig <- `zig build gen-fragments`
    //
    // The regen step existed with no verify half for its whole life. The file
    // is the JS that every `--html` page ships, so an edit to
    // scripts/gen-js-fragments.js that nobody regenerated left the generator
    // and the shipped output silently disagreeing.
    const drift_fragments = b.addSystemCommand(&.{ "node", "scripts/gen-js-fragments.js", "--check" });
    drift_step.dependOn(&drift_fragments.step);

    // src/cli/play_runtime.min.mjs <- `node scripts/gen-play-runtime.mjs`
    //
    // The play page's whole browser program is committed as this one asset; it
    // must stay the byte-exact production dev.mjs bundle. This gate has no
    // esbuild dependency by design — ordinary `zig build`/`drift` must not
    // need Node packages — so it compares the locally refreshed dist artifact.
    // A missing dist is a hard FAIL in the development tree (running the
    // checker locally is the documented pre-flight), never a silent pass.
    // dist/ is a gitignored build product absent from a release clone, whose
    // CLAUDE.md is also stripped by .mirrorignore: skip there with a notice,
    // the same rule as check-cli-flags.
    const drift_play_runtime = b.addSystemCommand(&.{
        "sh", "-c",
        \\if [ ! -f CLAUDE.md ]; then
        \\  echo "play-runtime drift: CLAUDE.md absent — skipping (stripped by .mirrorignore in a release clone)."
        \\  exit 0
        \\fi
        \\if [ ! -f npm/pngine/dist/dev.mjs ]; then
        \\  echo "play-runtime drift: npm/pngine/dist/dev.mjs is missing." >&2
        \\  echo "Run locally: node scripts/gen-play-runtime.mjs" >&2
        \\  exit 1
        \\fi
        \\cmp -s npm/pngine/dist/dev.mjs src/cli/play_runtime.min.mjs || {
        \\  echo "play-runtime: stale; run node scripts/gen-play-runtime.mjs" >&2
        \\  exit 1
        \\}
    });
    drift_step.dependOn(&drift_play_runtime.step);

    // schema/webgpu-enums.json <- `node scripts/extract-webgpu-enums.mjs --regen`
    //
    // Skips cleanly without the `external/gpuweb` clone (the snapshot is the
    // source of truth for everything that consumes it; the spec is only needed
    // to regenerate). The check mode already existed — it was just never wired.
    const drift_webgpu_enums = b.addSystemCommand(&.{ "node", "scripts/extract-webgpu-enums.mjs" });
    drift_step.dependOn(&drift_webgpu_enums.step);

    // Licence + repository metadata across all eight publishable packages.
    //
    // The six platform packages shipped `"license": "MIT"` against a CC0-1.0
    // project for their whole existence, and no package carried its licence
    // TEXT. CHANGELOG 1.0.27 claims the first as fixed — that fix touched
    // `npm/pngine` alone, because nothing compared the other seven to it.
    const drift_npm_metadata = b.addSystemCommand(&.{ "node", "scripts/check-npm-metadata.mjs", "--check" });
    drift_step.dependOn(&drift_npm_metadata.step);

    // docs/sjon-reference.md <- schema/pngine.sjon
    //
    // The second prose gate, and the same shape as the bundle table: the schema
    // is the declared source of truth for what a document may contain, the
    // reference is where a human is told, and nothing compared them. It had
    // drifted to missing 16 of 67 forms — the entire depth/stencil group, render
    // bundles, query sets, all three copies, both wasm forms — plus 73 keys
    // (r2-05, §334). Forms and keys only: value-kinds are the schema's internal
    // type vocabulary and gating them would force fabricated mentions.
    const drift_sjon_reference = b.addSystemCommand(&.{ "node", "scripts/check-sjon-reference.mjs", "--check" });
    drift_step.dependOn(&drift_sjon_reference.step);

    // schema/sugar-ledger.mjs <- the SUGAR TIER of schema/pngine.sjon.
    //
    // The WebGPU half of the schema is held against the gpuweb IDL snapshot
    // bidirectionally (tests/npm/webgpu-conformance.test.js). The half pngine
    // invented had nothing: grep its ten forms against schema/webgpu-mapping.mjs
    // and you get zero hits, all ten, so every key on them landed because
    // someone decided it should. Four of the last fifteen CONTRIBUTING pitfalls
    // are one each from a recent `(pass …)` key.
    //
    // Sugar's anchor is the hand-written twin: a hook's `:produces` names only
    // core forms, so its output is by definition a document a human could have
    // written. The gate derives the sugar form set from the schema (`:lowering`
    // plus the positional closure, minus every produced head), so a new sugar
    // form or a new key on an old one fails until the ledger states what it
    // desugars to and either names a twin or admits there is none.
    // docs/plans/sugar-tier-ledger.md, §425.
    const drift_sugar_ledger = b.addSystemCommand(&.{ "node", "scripts/check-sugar-ledger.mjs", "--check" });
    drift_step.dependOn(&drift_sugar_ledger.step);

    // CLAUDE.md's CLI options tables <- the `src/cli/*.zig` parsers.
    //
    // The third prose gate. Ten gates and not one read the CLI tables, so the
    // Compile Options table documented `--no-executor` — a flag `compile` has
    // never had (it is `--embed-executor`, and the default is inverted) — until
    // a user copied it and got `Unknown option`. Flag EXISTENCE only: help
    // prose, defaults and percentage claims need a human, and gating them would
    // force fabricated matches (min1-03, §340).
    const drift_cli_flags = b.addSystemCommand(&.{ "node", "scripts/check-cli-flags.mjs", "--check" });
    drift_step.dependOn(&drift_cli_flags.step);

    // One name for the allocator, one spelling for its type.
    //
    // The tree grew three names for the same parameter and two spellings of
    // `std.mem.Allocator` because nothing enforced either; R3-05 unified them.
    // Lexical, not textual: the gate skips comments and literals, so prose
    // about "the caller's allocator" is not a finding. NAME at a binding site
    // only — whether a given allocator should have been an arena is a
    // judgement, and gating it would produce a decoration.
    const drift_alloc_names = b.addSystemCommand(&.{ "node", "scripts/check-allocator-names.mjs", "--check" });
    drift_step.dependOn(&drift_alloc_names.step);

    // docs/payload-kinds.md <- src/payload/envelope.zig's v1_kinds table.
    //
    // The kind registry (02.C1, FROZEN v1 at X0): the doc is the registry's
    // face, the Zig table its anchor, this gate the weld. Tag set, status
    // and owner must agree; lowercase-initial (private) tags must never be
    // listed. Bodies, handlers and legacy carriers are prose the doc carries
    // alone. The step is named `drift_payload_kinds` (the spec's own name)
    // so its verdict is runnable alone, like the sibling `drift` gate runs
    // them all.
    const drift_payload_kinds_step = b.step("drift_payload_kinds", "Check docs/payload-kinds.md against src/payload/envelope.zig's v1_kinds (02.C1)");
    const drift_payload_kinds = b.addSystemCommand(&.{ "node", "scripts/check-payload-kinds.mjs", "--check" });
    drift_payload_kinds_step.dependOn(&drift_payload_kinds.step);
    drift_step.dependOn(&drift_payload_kinds.step);

    // docs/llms.txt <- the built CLI, run over the file's own programs.
    //
    // The fourth prose gate, and the first that runs the engine over its
    // documentation instead of scanning for spellings: docs/llms.txt is the
    // LLM-facing SJON reference, fetched whole and copied from, so every
    // ```sjon fence in it must be a complete program that `pngine validate`
    // accepts with zero diagnostics, every fence must be tagged (a fragment
    // must not pose as a program), and every raw-GitHub URL must name a file
    // the release cut ships. Its predecessor in the docs site described a
    // retired DSL for months; nothing read it (§360). The CLI is the freshly
    // built artifact — this is the one drift gate that builds something.
    const drift_llms_txt = b.addSystemCommand(&.{ "node", "scripts/check-llms-txt.mjs", "--check", "--cli" });
    drift_llms_txt.addArtifactArg(cli);
    drift_step.dependOn(&drift_llms_txt.step);

    // README.md / docs/sjon-reference.md / docs/architecture.md / CONTRIBUTING.md
    // <- the built CLI, run over every ```sjon fence.
    //
    // The fifth prose gate, the site's scripts/check-fences.mjs ported: the
    // llms.txt gate above runs three complete programs; this one runs the
    // fifty-odd fences in the engine's own prose under the site's fragment rules
    // (four diagnostics a fragment may carry, `; invalid:` negatives must be
    // refused as marked, an untagged fence that opens a form is an error). The
    // README's headline example declared a pipeline and a frame both named
    // `main` from the one-namespace commit until audit 09 read it (§8): nothing
    // had run `validate` over it. Its first run also found two pass-hook
    // defects behind the reference's feedback examples (§373). CONTRIBUTING.md
    // is held back from the release cut and is skipped there; the other three
    // ship. Same CLI artifact as the llms.txt gate.
    const drift_doc_fences = b.addSystemCommand(&.{ "node", "scripts/check-doc-fences.mjs", "--check", "--cli" });
    drift_doc_fences.addArtifactArg(cli);
    drift_step.dependOn(&drift_doc_fences.step);

    // npm/pngine/content-manifest.json + npm/pngine/{docs,examples,llms.txt}
    //
    // VGPU-16 Task 2: the installed package ships an exact, committed content
    // mirror. The checker owns the closed manifest contract, source/staged byte
    // identity, per-file sizes/hashes, the version equality (`pngine version`,
    // captured 2>&1), and validates+compiles every curated example from a fresh
    // pull of its manifest file set. It is the same script `prepublishOnly`
    // runs, so a package published without a regenerated manifest fails here
    // first. Plan-15 metadata and committed render references are derived
    // evidence: their two comparisons print a named SKIP when docs/plans/ or
    // tests/ are absent from the release cut; the rest of the gate never skips.
    const drift_package_content_step = b.step("drift_package_content", "Check the installed docs/examples subset, content manifest, versions, sizes and hashes against a fresh CLI");
    const drift_package_content = b.addSystemCommand(&.{
        "node", "npm/pngine/scripts/package-content.mjs", "--check", "--cli",
    });
    drift_package_content.addArtifactArg(cli);
    drift_package_content_step.dependOn(&drift_package_content.step);
    drift_step.dependOn(&drift_package_content.step);

    // The corpus keeps the post-overhaul SHAPE <- scripts/codemod-overhaul.mjs
    //
    // Two halves, both of which the overhaul needs and neither of which any
    // other gate reaches. The corpus half re-runs the migration's own tokenizer
    // in `--check` mode: if it would still rewrite a file, that file carries a
    // pre-overhaul spelling. The schema half proves the five retired heads
    // (`layout`, `module`, `topology`, `buffers`, `targets`) are not declarable
    // again — a document scan can only prove nobody writes them today.
    //
    // A named path that is absent is skipped, so this survives the release cut
    // stripping CLAUDE.md (plan 07 §5).
    const drift_overhaul_shape = b.addSystemCommand(&.{
        "node",      "scripts/codemod-overhaul.mjs", "--check",
        "examples",  "src",                          "tests",
        "docs",      "npm",                          "scripts",
        "README.md", "CLAUDE.md",                    "CONTRIBUTING.md",
    });
    drift_step.dependOn(&drift_overhaul_shape.step);

    // VGPU-09 Task 1's upload-recurrence table <- the compiled corpus + the
    // recording mock. The generator recompiles every named document with the
    // freshly built CLI, runs 60 frames of the real executor through the real
    // dispatcher, and compares both the JSON artifact and the Markdown table.
    // A changed upload count therefore fails until both are regenerated.
    const drift_upload_recurrence_step = b.step("drift_upload_recurrence", "Check the VGPU-09 upload-recurrence table against a fresh mock/dispatch measurement");
    const drift_upload_recurrence = b.addSystemCommand(&.{
        "node", "scripts/measure-upload-recurrence.mjs", "--check", "--cli",
    });
    drift_upload_recurrence.addArtifactArg(cli);
    drift_upload_recurrence_step.dependOn(&drift_upload_recurrence.step);
    drift_step.dependOn(&drift_upload_recurrence.step);

    // VGPU-08 Task 1's compile-time inference table <- the example corpus and
    // the cited compiler/reflection lines. A pure static scan plus file+needle
    // evidence; no CLI, no GPU. A changed declaration count, a changed
    // mechanism/escape-hatch line, or a moved cited line fails until the table
    // is regenerated and reviewed. The artifact is absent in a release cut
    // (tests/ is stripped), where the checker skips with a notice.
    const drift_compile_inference_step = b.step("drift_compile_inference", "Check the VGPU-08 compile-time inference table against a fresh corpus and evidence scan");
    const drift_compile_inference = b.addSystemCommand(&.{ "node", "scripts/measure-compile-inference.mjs", "--check" });
    drift_compile_inference_step.dependOn(&drift_compile_inference.step);
    drift_step.dependOn(&drift_compile_inference.step);

    // VGPU-11 Task 1's plain-WGSL package/substrate measurement <- the example
    // corpus, cited reader/assembler lines, and temporary-directory CLI probes.
    // The JSON artifact and plan 11's generated record must both stay current:
    // a changed corpus count, a moved citation, a reworded refusal or a changed
    // probe outcome fails until `--write` is run and reviewed. The CLI is the
    // freshly built artifact, so the probes cannot characterize a stale binary.
    // Both inputs are stripped by the release cut, where the checker skips.
    const drift_packages_measurement_step = b.step("drift_packages_measurement", "Check the VGPU-11 plain-WGSL package/substrate measurement against a fresh corpus, evidence and CLI-probe scan");
    const drift_packages_measurement = b.addSystemCommand(&.{
        "node", "scripts/measure-wgsl-packages.mjs", "--check", "--cli",
    });
    drift_packages_measurement.addArtifactArg(cli);
    drift_packages_measurement_step.dependOn(&drift_packages_measurement.step);
    drift_step.dependOn(&drift_packages_measurement.step);

    // VGPU-13 Task 1's shader-hygiene failure measurement <- checked-in
    // fixtures through the freshly built CLI. The JSON artifact and plan 13's
    // generated record quote the exact refusal, the rename boundary and the
    // origin line for every source kind; a changed message, fixture or origin
    // fails until `--write` is run and reviewed. Both inputs are stripped by
    // the release cut, where the checker skips.
    const drift_hygiene_measurement_step = b.step("drift_hygiene_measurement", "Check the VGPU-13 shader-hygiene failure measurement against fresh CLI probes");
    const drift_hygiene_measurement = b.addSystemCommand(&.{
        "node", "scripts/measure-wgsl-hygiene.mjs", "--check", "--cli",
    });
    drift_hygiene_measurement.addArtifactArg(cli);
    drift_hygiene_measurement_step.dependOn(&drift_hygiene_measurement.step);
    drift_step.dependOn(&drift_hygiene_measurement.step);

    // VGPU-15 Task 1's gallery-facts table and Task 2's gallery index <- the
    // whole valid example corpus through the freshly built CLI. A changed
    // source/payload byte or sha256, capability verdict, reflected
    // uniform/control, entry point, pipeline/shader count, committed thumbnail
    // or corpus count fails until both artifacts are regenerated and reviewed.
    // The same check rejects a missing/desynced gallery page, so `drift` covers
    // the page as well as the generated index it consumes. The executor
    // variants are staged from this build, not `zig-out/executors`, so a stale
    // disk variant cannot decide an embedded size. Both artifacts are absent in
    // a release cut (docs/plans is held back), where the checker skips with a
    // notice.
    const drift_gallery_facts_step = b.step("drift_gallery_facts", "Check the VGPU-15 gallery-facts table, gallery index and consuming page against fresh CLI measurements of the example corpus");
    const gallery_facts_executors = b.addWriteFiles();
    for (executor_artifacts) |artifact| {
        _ = gallery_facts_executors.addCopyFile(artifact.bin, b.fmt("pngine-{s}.wasm", .{artifact.name}));
    }
    const drift_gallery_facts = b.addSystemCommand(&.{
        "node", "scripts/measure-gallery-facts.mjs", "--check", "--cli",
    });
    drift_gallery_facts.addArtifactArg(cli);
    drift_gallery_facts.addArg("--executors-dir");
    drift_gallery_facts.addDirectoryArg(gallery_facts_executors.getDirectory());
    drift_gallery_facts_step.dependOn(&drift_gallery_facts.step);
    drift_step.dependOn(&drift_gallery_facts.step);

    // VGPU-16 Task 1's discoverability fact table <- the built CLI, the
    // checkout's reference docs and example index, and `npm pack --dry-run`'s
    // file list. A changed version, package allowlist, doc link graph, LLMS
    // fence count, example-index shape or CLI query output fails until the
    // table is regenerated and reviewed. The checker skips when the artifact is
    // absent (docs/plans is held back from the release cut). It runs
    // `npm pack --dry-run --ignore-scripts`, which writes no tarball.
    const drift_discoverability_facts_step = b.step("drift_discoverability_facts", "Check the VGPU-16 discoverability fact table against fresh CLI and npm-package measurements");
    const drift_discoverability_facts = b.addSystemCommand(&.{
        "node", "scripts/measure-discoverability-facts.mjs", "--check", "--cli",
    });
    drift_discoverability_facts.addArtifactArg(cli);
    drift_discoverability_facts_step.dependOn(&drift_discoverability_facts.step);
    drift_step.dependOn(&drift_discoverability_facts.step);

    // VGPU-18 Task 1's performance fact table <- the freshly built CLI over
    // the valid example corpus. Every valid document is compiled to a plain
    // PNGB and measured with two CPU/WAMR `inspect` frames; payload, WGSL,
    // data-section, command-stream and authored quality-form counts change
    // together, and the host-signal evidence is pinned by file:line. A changed
    // corpus, command stream or citation fails until the table is regenerated
    // and reviewed. The checker skips when the artifact is absent (docs/plans
    // is held back from the release cut).
    const drift_performance_facts_step = b.step("drift_performance_facts", "Check the VGPU-18 performance fact table against fresh CLI measurements of the valid example corpus");
    const drift_performance_facts = b.addSystemCommand(&.{
        "node", "scripts/measure-performance-facts.mjs", "--check", "--cli",
    });
    drift_performance_facts.addArtifactArg(cli);
    drift_performance_facts_step.dependOn(&drift_performance_facts.step);
    drift_step.dependOn(&drift_performance_facts.step);

    // VGPU-17 Task 1's shared-context measurement <- the freshly built CLI over
    // the valid example corpus, the committed executor variants instantiated in
    // Node, the plan-15 gallery index, and source lines pinned by file:line.
    // A changed corpus/resource total, executor memory, gallery count, cited
    // line, or a gallery page that starts instantiating pngine fails until the
    // fact table is regenerated and reviewed. The dated browser probe is a
    // recorded constant, not a drift run: it needs Playwright and a browser.
    // The checker skips when the artifact is absent (docs/plans is held back
    // from the release cut).
    const drift_shared_context_step = b.step("drift_shared_context", "Check the VGPU-17 shared-context measurement against fresh corpus, executor, gallery and source-citation measurements");
    const shared_context_executors = b.addWriteFiles();
    for (executor_artifacts) |artifact| {
        _ = shared_context_executors.addCopyFile(artifact.bin, b.fmt("pngine-{s}.wasm", .{artifact.name}));
    }
    const drift_shared_context = b.addSystemCommand(&.{
        "node", "scripts/measure-shared-context.mjs", "--check", "--cli",
    });
    drift_shared_context.addArtifactArg(cli);
    drift_shared_context.addArg("--executors-dir");
    drift_shared_context.addDirectoryArg(shared_context_executors.getDirectory());
    drift_shared_context_step.dependOn(&drift_shared_context.step);
    drift_step.dependOn(&drift_shared_context.step);

    // VGPU-09 Task 2's committed init-contract payload <- its .sjon source.
    //
    // The npm lane recompiles the source when the CLI exists, but the committed
    // bytes themselves were ungated: `assertCommittedContract` only ever ran
    // the payload, so a source edit with no regeneration left both lanes green
    // while the payload kept the old document. Recompile with the freshly built
    // CLI and compare byte for byte. The executor variants are staged from
    // this build's artifacts, not `zig-out/executors`, so a stale disk variant
    // cannot decide the answer.
    //
    // `tests/` is removed from the release cut, so the gate is registered only
    // when its inputs exist. One half present is a broken development checkout,
    // not a deliberate cut, and fails loudly.
    const init_contract_source = "tests/fixtures/vgpu-init-contract/init-contract.sjon";
    const init_contract_payload = "tests/fixtures/vgpu-init-contract/init-contract.pngb";
    const init_contract_source_present = buildRootFilePresent(b, init_contract_source);
    const init_contract_payload_present = buildRootFilePresent(b, init_contract_payload);
    if (init_contract_source_present != init_contract_payload_present) {
        const fail = b.addFail("tests/fixtures/vgpu-init-contract must carry both init-contract.sjon and init-contract.pngb (or neither in a release cut)");
        drift_step.dependOn(&fail.step);
    } else if (init_contract_source_present) {
        const drift_init_contract_step = b.step("drift_init_contract", "Check the VGPU-09 init-contract payload against a fresh compile of its source");
        const fresh_executors = b.addWriteFiles();
        for (executor_artifacts) |artifact| {
            _ = fresh_executors.addCopyFile(artifact.bin, b.fmt("pngine-{s}.wasm", .{artifact.name}));
        }
        const drift_init_contract = b.addSystemCommand(&.{
            "sh", "-c",
            \\"$0" compile "$1" -o "$4" --embed-executor --executors-dir "$3" || exit 1
            \\cmp -s "$4" "$2" || {
            \\  echo "tests/fixtures/vgpu-init-contract/init-contract.pngb is stale (committed != fresh compile of init-contract.sjon)." >&2
            \\  echo "Regenerate with: zig-out/bin/pngine compile tests/fixtures/vgpu-init-contract/init-contract.sjon -o tests/fixtures/vgpu-init-contract/init-contract.pngb --embed-executor" >&2
            \\  exit 1
            \\}
        });
        drift_init_contract.addArtifactArg(cli); // $0
        drift_init_contract.addFileArg(b.path(init_contract_source)); // $1
        drift_init_contract.addFileArg(b.path(init_contract_payload)); // $2
        drift_init_contract.addDirectoryArg(fresh_executors.getDirectory()); // $3
        _ = drift_init_contract.addOutputFileArg("init-contract.pngb"); // $4
        drift_init_contract_step.dependOn(&drift_init_contract.step);
        drift_step.dependOn(&drift_init_contract.step);
    }

    // VGPU-09 Task 5's committed parity payloads <- their .sjon sources. Both
    // the reference and the shipping lane run these bytes; a source edit with
    // no regeneration would leave both lanes green against the OLD document,
    // so recompile with the freshly built CLI and compare byte for byte. The
    // executor variants are staged from this build's artifacts, not
    // `zig-out/executors`, so a stale disk variant cannot decide the answer.
    // `tests/` is removed from the release cut, so each pair is registered only
    // when both halves exist; one half present is a broken checkout and fails.
    {
        const parity_dir = "tests/fixtures/vgpu-init-parity";
        const parity_stems = [_][]const u8{ "init-parity", "init-parity-recurring" };
        var parity_executors: ?*std.Build.Step.WriteFile = null;
        const drift_init_parity_step = b.step("drift_init_parity", "Check the VGPU-09 parity payloads against fresh compiles of their sources");
        for (parity_stems) |stem| {
            const source_rel = b.fmt("{s}/{s}.sjon", .{ parity_dir, stem });
            const payload_rel = b.fmt("{s}/{s}.pngb", .{ parity_dir, stem });
            const source_present = buildRootFilePresent(b, source_rel);
            const payload_present = buildRootFilePresent(b, payload_rel);
            if (source_present != payload_present) {
                const fail = b.addFail(b.fmt("{s} must carry both {s}.sjon and {s}.pngb (or neither in a release cut)", .{ parity_dir, stem, stem }));
                drift_step.dependOn(&fail.step);
                continue;
            }
            if (!source_present) continue;
            if (parity_executors == null) {
                parity_executors = b.addWriteFiles();
                for (executor_artifacts) |artifact| {
                    _ = parity_executors.?.addCopyFile(artifact.bin, b.fmt("pngine-{s}.wasm", .{artifact.name}));
                }
            }
            const drift_init_parity = b.addSystemCommand(&.{
                "sh", "-c",
                \\"$0" compile "$1" -o "$4" --embed-executor --executors-dir "$3" || exit 1
                \\cmp -s "$4" "$2" || {
                \\  echo "$2 is stale (committed != fresh compile of $1)." >&2
                \\  echo "Regenerate with: zig-out/bin/pngine compile $1 -o $2 --embed-executor" >&2
                \\  exit 1
                \\}
            });
            drift_init_parity.addArtifactArg(cli); // $0
            drift_init_parity.addFileArg(b.path(source_rel)); // $1
            drift_init_parity.addFileArg(b.path(payload_rel)); // $2
            drift_init_parity.addDirectoryArg(parity_executors.?.getDirectory()); // $3
            _ = drift_init_parity.addOutputFileArg(b.fmt("{s}.pngb", .{stem})); // $4
            drift_init_parity_step.dependOn(&drift_init_parity.step);
            drift_step.dependOn(&drift_init_parity.step);
        }
    }

    // VGPU-09 Task 6's lifecycle payloads <- their .sjon sources. Both are
    // committed because the npm lifecycle/host-write tests must run on a
    // checkout without the native CLI; a source edit with no regeneration
    // would leave those tests green against the OLD document, so recompile
    // with the freshly built CLI and compare byte for byte. The image-failure
    // fixture also reads its sibling broken.png at compile time. The executor
    // variants are staged from this build's artifacts, as above. Each pair is
    // registered only when both halves exist (`tests/` is stripped from the
    // release cut); one half present is a broken checkout and fails.
    {
        const lifecycle_dir = "tests/fixtures/vgpu-init-lifecycle";
        const lifecycle_stems = [_][]const u8{ "image-failure", "shared-write" };
        var lifecycle_executors: ?*std.Build.Step.WriteFile = null;
        const drift_init_lifecycle_step = b.step("drift_init_lifecycle", "Check the VGPU-09 lifecycle payloads against fresh compiles of their sources");
        for (lifecycle_stems) |stem| {
            const source_rel = b.fmt("{s}/{s}.sjon", .{ lifecycle_dir, stem });
            const payload_rel = b.fmt("{s}/{s}.pngb", .{ lifecycle_dir, stem });
            const source_present = buildRootFilePresent(b, source_rel);
            const payload_present = buildRootFilePresent(b, payload_rel);
            if (source_present != payload_present) {
                const fail = b.addFail(b.fmt("{s} must carry both {s}.sjon and {s}.pngb (or neither in a release cut)", .{ lifecycle_dir, stem, stem }));
                drift_step.dependOn(&fail.step);
                continue;
            }
            if (!source_present) continue;
            if (lifecycle_executors == null) {
                lifecycle_executors = b.addWriteFiles();
                for (executor_artifacts) |artifact| {
                    _ = lifecycle_executors.?.addCopyFile(artifact.bin, b.fmt("pngine-{s}.wasm", .{artifact.name}));
                }
            }
            const drift_init_lifecycle = b.addSystemCommand(&.{
                "sh", "-c",
                \\"$0" compile "$1" -o "$4" --embed-executor --executors-dir "$3" || exit 1
                \\cmp -s "$4" "$2" || {
                \\  echo "$2 is stale (committed != fresh compile of $1)." >&2
                \\  echo "Regenerate with: zig-out/bin/pngine compile $1 -o $2 --embed-executor" >&2
                \\  exit 1
                \\}
            });
            drift_init_lifecycle.addArtifactArg(cli); // $0
            drift_init_lifecycle.addFileArg(b.path(source_rel)); // $1
            drift_init_lifecycle.addFileArg(b.path(payload_rel)); // $2
            drift_init_lifecycle.addDirectoryArg(lifecycle_executors.?.getDirectory()); // $3
            _ = drift_init_lifecycle.addOutputFileArg(b.fmt("{s}.pngb", .{stem})); // $4
            drift_init_lifecycle_step.dependOn(&drift_init_lifecycle.step);
            drift_step.dependOn(&drift_init_lifecycle.step);
        }
    }

    test_step.dependOn(drift_step);

    // Regenerate minified JS fragments for --html codegen (requires Node.js + terser)
    const gen_frag_step = b.step("gen-fragments", "Regenerate minified JS fragments for --html output");
    const gen_frag_cmd = b.addSystemCommand(&.{ "node", "scripts/gen-js-fragments.js" });
    gen_frag_step.dependOn(&gen_frag_cmd.step);

    // NPM package build: cross-compile CLI for all platforms
    const npm_step = b.step("npm", "Build npm package binaries for all platforms");

    // Target platforms for npm distribution
    const NpmTarget = struct {
        query: std.Target.Query,
        name: []const u8,
        exe_name: []const u8,
    };

    const npm_targets = [_]NpmTarget{
        .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .name = "darwin-arm64", .exe_name = "pngine" },
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .macos }, .name = "darwin-x64", .exe_name = "pngine" },
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .linux }, .name = "linux-x64", .exe_name = "pngine" },
        .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .linux }, .name = "linux-arm64", .exe_name = "pngine" },
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .windows }, .name = "win32-x64", .exe_name = "pngine.exe" },
        .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .windows }, .name = "win32-arm64", .exe_name = "pngine.exe" },
    };

    for (npm_targets) |npm_target| {
        const cross_target = b.resolveTargetQuery(npm_target.query);

        // Create sub-modules for this cross-compile target
        const cross_types = stdModule(b, cross_target, .fast, "src/types/main.zig", &.{});
        const cross_payload = stdModule(b, cross_target, .fast, "src/payload/main.zig", &.{});

        const cross_bytecode = stdModule(b, cross_target, .fast, "src/bytecode/standalone.zig", &.{
            .{ .name = "types", .module = cross_types },
        });

        // `lsp = false`, same as the host build above: no wgslender SJON here.
        const cross_wgslender = b.dependency("wgslender", .{
            .target = cross_target,
            .optimize = .fast,
            .lsp = false,
        }).module("wgslender");
        const cross_reflect = stdModule(b, cross_target, .fast, "src/reflect.zig", &.{
            .{ .name = "wgslender", .module = cross_wgslender },
        });

        const cross_executor = stdModule(b, cross_target, .fast, "src/executor/standalone.zig", &.{
            .{ .name = "bytecode", .module = cross_bytecode },
            .{ .name = "plugins", .module = pluginDefaultModule(b) },
        });

        // SJON host frontend for this cross target — the SAME module the CLI
        // imports on native (line ~728) and wasm (~1240). Without it,
        // src/main.zig's `@import("dsl_sjon")` fails to resolve and no npm
        // platform binary links. The vendored sub-modules import only
        // types/std (+ mesh blobs), so no bytecode-instance skew.
        const cross_sjon = b.dependency("sjon", .{
            .target = cross_target,
            .optimize = .fast,
            .@"plugin-exec" = false,
        }).module("sjon");
        const cross_dsl_sjon = addDslSjonModule(b, cross_target, .fast, "src/dsl_sjon/Compiler.zig", .{
            .types = cross_types,
            .bytecode = cross_bytecode,
            .reflect = cross_reflect,
            .executor = cross_executor,
            .sjon = cross_sjon,
            .vendored = dslSjonVendored(b, cross_target, .fast, cross_types),
        });

        // Create library module for this target. `createModule`, not
        // `addModule`: a second `addModule("pngine", …)` REPLACES the public
        // module a path-dependency consumer receives through
        // `dep.module("pngine")`, so every consumer silently got the last
        // cross target (aarch64-windows, ReleaseFast) instead of its own.
        // Only the cross CLI below imports this one.
        const cross_lib = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = cross_target,
            .optimize = .fast,
        });
        cross_lib.addImport("types", cross_types);
        cross_lib.addImport("bytecode", cross_bytecode);
        cross_lib.addImport("reflect", cross_reflect);
        cross_lib.addImport("executor", cross_executor);
        cross_lib.addImport("payload", cross_payload);
        cross_lib.addImport("dsl_sjon", cross_dsl_sjon);

        const cross_gpu_options = b.addOptions();
        cross_gpu_options.addOption(bool, "has_zgpu", false);
        // npm cross targets never link wgpu-native (no per-target Rust libs, and
        // it would blow the ~1MB binary size budget) — the stub backend is used,
        // so `--frame` hard-errors on npm binaries. Keep in lockstep with the
        // has_wgpu_native option the host build adds above.
        cross_gpu_options.addOption(bool, "has_wgpu_native", false);
        cross_lib.addImport("gpu_build_options", cross_gpu_options.createModule());

        // Create CLI module for this target. `strip = true` drops debug info
        // and symbol tables from the released binary — these ship to users and
        // are never debugged in place, so the symbols are pure payload (linux
        // ≈19M → ~6M). The host `pngine` CLI (line ~582) keeps its symbols for
        // local debugging; only these six cross artifacts are stripped.
        const cross_cli_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = cross_target,
            .optimize = .fast,
            .strip = true,
        });
        cross_cli_module.addImport("pngine", cross_lib);

        // Embed WASM executor in cross-compiled CLI (WASM is target-independent)
        const cross_build_options = b.addOptions();
        cross_build_options.addOption([]const u8, "version", npm_version);
        cross_build_options.addOption(bool, "has_embedded_wasm", true);
        cross_build_options.addOption(bool, "has_embedded_aot", false);
        cross_build_options.addOption(bool, "has_wamr", false);
        cross_cli_module.addImport("build_options", cross_build_options.createModule());

        addExecutorBlobs(b, cross_cli_module, wasm.getEmittedBin(), executor_artifacts);

        const cross_cli = b.addExecutable(.{
            .name = "pngine",
            .root_module = cross_cli_module,
        });

        // Install to npm package directory
        const install_dir = b.fmt("npm/pngine-{s}/bin", .{npm_target.name});
        const install_cross = b.addInstallArtifact(cross_cli, .{
            .dest_dir = .{ .override = .{ .custom = install_dir } },
        });
        npm_step.dependOn(&install_cross.step);
    }

    // Also copy WASM to npm package
    const npm_wasm = b.addInstallArtifact(wasm, .{
        .dest_dir = .{ .override = .{ .custom = "npm/pngine/wasm" } },
    });
    npm_step.dependOn(&npm_wasm.step);

    // Desktop Viewer (WAMR + trace mode)
    // ========================================================================
    //
    // Standalone viewer for PNG files with embedded executors.
    // Uses WAMR to run embedded WASM executor and traces command buffers.
    // See: docs/plans/archive/embedded-executor-plan.md Phase 7
    //
    // Usage: zig build desktop-viewer -- triangle-embedded.png

    const desktop_viewer_step = b.step("desktop-viewer", "Build desktop PNG viewer with WAMR");

    // Create WAMR wrapper module (reuses CLI's WAMR wrapper)
    const wamr_wrapper_options = b.addOptions();
    wamr_wrapper_options.addOption(bool, "has_wamr", wamr_dep != null);

    const wamr_wrapper_module = stdModule(b, target, optimize, "src/cli/inspect/wamr.zig", &.{
        .{ .name = "build_options", .module = wamr_wrapper_options.createModule() },
    });

    // Link WAMR library to wrapper module
    if (wamr_lib) |lib| {
        wamr_wrapper_module.linkLibrary(lib);
        if (wamr_dep) |dep| {
            wamr_wrapper_module.addIncludePath(dep.path("core/iwasm/include"));
        }
        wamr_wrapper_module.link_libc = true;
    }

    // Create desktop viewer module
    const desktop_viewer_module = stdModule(b, target, optimize, "tools/viewers/desktop/main.zig", &.{
        .{ .name = "pngine", .module = lib_module },
        .{ .name = "wamr", .module = wamr_wrapper_module },
    });

    const desktop_viewer = b.addExecutable(.{
        .name = "desktop-viewer",
        .root_module = desktop_viewer_module,
    });

    b.installArtifact(desktop_viewer);
    desktop_viewer_step.dependOn(&b.addInstallArtifact(desktop_viewer, .{}).step);

    // Run desktop viewer step
    const run_desktop_viewer = b.addRunArtifact(desktop_viewer);
    // Interactive: writes state and reads stdin (B14).
    run_desktop_viewer.has_side_effects = true;
    run_desktop_viewer.step.dependOn(b.getInstallStep());
    run_desktop_viewer.addPassthruArgs();

    const run_desktop_viewer_step = b.step("run-desktop-viewer", "Run the desktop viewer");
    run_desktop_viewer_step.dependOn(&run_desktop_viewer.step);

    // ========================================================================
}

// Version check at comptime
comptime {
    const required = std.SemanticVersion{ .major = 0, .minor = 14, .patch = 0 };
    if (builtin.zig_version.order(required) == .lt) {
        @compileError(std.fmt.comptimePrint(
            "Zig version {} required, found {}",
            .{ required, builtin.zig_version },
        ));
    }
}

/// A named module import: the `(name, module)` pair `addImport` takes.
const ModImport = struct { name: []const u8, module: *std.Build.Module };

/// Create a source module with the standard `target`/`optimize` wiring plus a
/// list of named imports. Collapses the `b.createModule(.{...})` + `addImport`
/// boilerplate that repeats ~30 times across this file into one call. Modules
/// that also need anonymous imports append them to the returned module; modules
/// with C sources, include paths, or link flags stay inline at the call site —
/// that wiring genuinely varies and does not belong in the common helper.
/// Wire the executor payload every `pngine` CLI build embeds: the generic WASM
/// runtime plus one blob per executor variant.
///
/// Three modules need exactly this set — the host executable, the host test
/// module, and each cross-compiled npm binary — and they must not disagree: a
/// variant missing from one of them is a CLI that silently cannot run that
/// plugin set. `artifacts` is the `build()`-local ExecutorArtifact array, which
/// is why it arrives as `anytype`.
fn addExecutorBlobs(
    b: *std.Build,
    mod: *std.Build.Module,
    wasm_bin: std.Build.LazyPath,
    artifacts: anytype,
) void {
    mod.addAnonymousImport("embedded_wasm", .{ .root_source_file = wasm_bin });
    for (artifacts) |artifact| {
        mod.addAnonymousImport(b.fmt("executor_{s}", .{artifact.name}), .{
            .root_source_file = artifact.bin,
        });
    }
}

/// Link the WAMR static library into a module that runs WASM natively
/// (`pngine inspect --deep`). Shared by the CLI executable and its test module.
fn linkWamr(
    mod: *std.Build.Module,
    lib: *std.Build.Step.Compile,
    dep: ?*std.Build.Dependency,
) void {
    mod.linkLibrary(lib);
    if (dep) |d| mod.addIncludePath(d.path("core/iwasm/include"));
    mod.link_libc = true;
}

/// Every `.sjon` basename in `sub_path`, sorted, on the build arena.
///
/// Globbed rather than hand-listed: the golden gate must cover whatever
/// `examples/` actually holds. A hand-list gives a NEW example zero regression
/// coverage until someone remembers to edit build.zig — silently, because
/// nothing compares the list against the directory.
///
/// Membership is decided by NAME, never by the dirent kind: on an NFS worktree
/// `readdir` reports `DT_UNKNOWN` for part of `examples/` as `.unknown`, and the
/// old `entry.kind != .file` filter silently dropped 43 of its 156 documents
/// (113 names instead of 156, so the golden gate, `test-core`, the
/// bytecode-identity gate and the OOM corpus all covered less than the repo
/// ships). Unknown kinds are stat'ed; a `.sjon`-named directory is still
/// excluded. The count assertion in `collectSjonFixtureNames` turns any future
/// silent drop into a build error.
///
/// Sorted because `Dir.iterate()` order is filesystem-dependent and this feeds
/// a generated source file; unsorted, the build hash would change per machine.
fn sjonFixtureNames(b: *std.Build, sub_path: []const u8) []const []const u8 {
    const io = b.graph.io;
    var dir = b.root.openDir(io, sub_path, .{ .iterate = true }) catch |err|
        std.debug.panic("build: cannot open {s}: {s}", .{ sub_path, @errorName(err) });
    defer dir.close(io);

    return collectSjonFixtureNames(io, b.allocator, dir, sub_path);
}

/// The name selection `sjonFixtureNames` performs, split out so a test can
/// drive it over a directory it created and whose dirent kinds it cannot pick.
fn collectSjonFixtureNames(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    sub_path: []const u8,
) []const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var sjon_entries: usize = 0;
    var non_file_entries: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch |err|
        std.debug.panic("build: cannot iterate {s}: {s}", .{ sub_path, @errorName(err) })) |entry|
    {
        if (!std.mem.endsWith(u8, entry.name, ".sjon")) continue;
        sjon_entries += 1;
        // The name decided membership; this decides whether it is a document.
        // `unknown` means the filesystem declined to classify the entry, so ask
        // the entry itself rather than trusting an unusable kind.
        const is_file = switch (entry.kind) {
            .file => true,
            .unknown => blk: {
                const stat = dir.statFile(io, entry.name, .{}) catch |err|
                    std.debug.panic("build: cannot stat {s}/{s}: {s}", .{ sub_path, entry.name, @errorName(err) });
                break :blk stat.kind == .file;
            },
            else => false,
        };
        if (!is_file) {
            non_file_entries += 1;
            continue;
        }
        const base = std.fs.path.stem(entry.name);
        names.append(allocator, allocator.dupe(u8, base) catch @panic("OOM")) catch @panic("OOM");
    }
    if (names.items.len + non_file_entries != sjon_entries) {
        std.debug.panic(
            "build: {s}: {d} entries end in .sjon but only {d} became fixtures ({d} are not files) — the fixture glob dropped documents",
            .{ sub_path, sjon_entries, names.items.len, non_file_entries },
        );
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.order(u8, a, c) == .lt;
        }
    }.lessThan);

    std.debug.assert(names.items.len > 0); // an empty examples dir means a bad path
    return names.toOwnedSlice(allocator) catch @panic("OOM");
}

/// True when `path` exists relative to the build root.
///
/// Zig 0.17 replaced `b.build_root` (a `Cache.Directory`) with `b.root`
/// (a `Cache.Path`: `root_dir` + `sub_path`), and `Cache.Path.access`
/// does the sub-path join itself (mapping row B04).
fn buildRootFilePresent(b: *std.Build, path: []const u8) bool {
    b.root.access(b.graph.io, path, .{}) catch return false;
    return true;
}

/// The version the CLI reports, read from npm/pngine/package.json — the
/// version source of truth (sync-versions.mjs keeps the platform packages in
/// lockstep with it). Read at build time so the binary can't drift from the
/// published package the way the old hardcoded literal did.
fn npmPackageVersion(b: *std.Build) []const u8 {
    const io = b.graph.io;
    const manifest_path = "npm/pngine/package.json";
    const manifest_rooted = b.root.joinString(b.allocator, manifest_path) catch |err|
        std.debug.panic("build: cannot resolve {s}: {s}", .{ manifest_path, @errorName(err) });
    const json = std.Io.Dir.cwd().readFileAlloc(io, manifest_rooted, b.allocator, .limited(64 * 1024)) catch |err|
        std.debug.panic("build: cannot read {s}: {s}", .{ manifest_path, @errorName(err) });
    const key = "\"version\": \"";
    const at = std.mem.indexOf(u8, json, key) orelse
        std.debug.panic("build: no \"version\" field in {s}", .{manifest_path});
    const rest = json[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse
        std.debug.panic("build: unterminated version string in {s}", .{manifest_path});
    const version = rest[0..end];
    std.debug.assert(version.len >= 5); // shortest valid semver is "x.y.z"
    std.debug.assert(std.ascii.isDigit(version[0]));
    return version;
}

/// Emit the globbed fixture names as a Zig source the golden harness imports.
///
/// They stay string LITERALS, so `tests/zig/sjon_golden.zig` can keep using
/// `inline for` + `@embedFile(name ++ "_sjon")` — the reason this is generated
/// source rather than data passed some other way.
fn generateFixtureList(
    b: *std.Build,
    root: []const []const u8,
    samples: []const []const u8,
) std.Build.LazyPath {
    var src: std.ArrayList(u8) = .empty;
    src.appendSlice(b.allocator,
        \\//! GENERATED by build.zig (`sjonFixtureNames`) — do not edit.
        \\//!
        \\//! One entry per `examples/**/*.sjon`, so the golden gate cannot drift
        \\//! from the directory it is meant to cover.
        \\
        \\
    ) catch @panic("OOM");
    for ([_]struct { decl: []const u8, names: []const []const u8 }{
        .{ .decl = "root", .names = root },
        .{ .decl = "samples", .names = samples },
    }) |group| {
        src.print(b.allocator, "pub const {s} = [_][]const u8{{\n", .{group.decl}) catch @panic("OOM");
        for (group.names) |name| src.print(b.allocator, "    \"{s}\",\n", .{name}) catch @panic("OOM");
        src.appendSlice(b.allocator, "};\n\n") catch @panic("OOM");
    }
    return b.addWriteFiles().add("golden_fixtures.zig", src.items);
}

fn stdModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    path: []const u8,
    imports: []const ModImport,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
    });
    for (imports) |imp| mod.addImport(imp.name, imp.module);
    return mod;
}

/// The four `src/dsl_sjon/*` leaf modules a host root imports. They pull in
/// `types`/std (+ the mesh blobs) and nothing else, so ONE set is safe to share
/// between several hosts on the same target — no bytecode-instance skew. That
/// sharing is why they are built here rather than inside `addDslSjonModule`:
/// the native block deliberately hands the same set to both `Compiler.zig` and
/// `complete.zig`.
const DslSjonVendored = struct {
    shapes: *std.Build.Module,
    descriptor_encoder: *std.Build.Module,
    wgsl_scan: *std.Build.Module,
    wasm_data: *std.Build.Module,
};

fn dslSjonVendored(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    types: *std.Build.Module,
) DslSjonVendored {
    const shapes = stdModule(b, target, optimize, "src/dsl_sjon/shapes.zig", &.{});
    shapes.addAnonymousImport("teapot_bin", .{
        .root_source_file = b.path("src/dsl_sjon/meshes/teapot.bin"),
    });
    shapes.addAnonymousImport("dragon_bin", .{
        .root_source_file = b.path("src/dsl_sjon/meshes/dragon.bin"),
    });
    return .{
        .shapes = shapes,
        .descriptor_encoder = stdModule(b, target, optimize, "src/dsl_sjon/descriptor_encoder.zig", &.{
            .{ .name = "types", .module = types },
        }),
        .wgsl_scan = stdModule(b, target, optimize, "src/dsl_sjon/wgsl_scan.zig", &.{}),
        .wasm_data = stdModule(b, target, optimize, "src/dsl_sjon/wasm_data.zig", &.{}),
    };
}

/// The five target-sensitive modules a `dsl_sjon` host imports, plus the
/// vendored set. A struct rather than positional args so that a TENTH import
/// is a compile error at every call site — the same "the build fails until you
/// do" property `wire_schema.zig`'s `layoutOf` has for opcodes.
const DslSjonDeps = struct {
    types: *std.Build.Module,
    bytecode: *std.Build.Module,
    reflect: *std.Build.Module,
    executor: *std.Build.Module,
    sjon: *std.Build.Module,
    vendored: DslSjonVendored,
};

/// Wire a `dsl_sjon` host root (`Compiler.zig` for production, `complete.zig`
/// for the test build) with its nine sub-modules and the embedded schema.
///
/// Spelled once because a missing import here does NOT fail at the definition
/// site — it fails at `src/main.zig`'s `@import("dsl_sjon")`, in whichever
/// target forgot it. That cost the npm cross build once already (R1-04 B).
///
/// `root` and `deps` are both parameters because the callers genuinely differ:
/// the test build uses a different root AND different `bytecode`/`executor`
/// module instances than the production one.
fn addDslSjonModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    root: []const u8,
    deps: DslSjonDeps,
) *std.Build.Module {
    const mod = stdModule(b, target, optimize, root, &.{
        .{ .name = "types", .module = deps.types },
        .{ .name = "bytecode", .module = deps.bytecode },
        .{ .name = "reflect", .module = deps.reflect },
        .{ .name = "executor", .module = deps.executor },
        .{ .name = "sjon", .module = deps.sjon },
        .{ .name = "shapes", .module = deps.vendored.shapes },
        .{ .name = "descriptor_encoder", .module = deps.vendored.descriptor_encoder },
        .{ .name = "wgsl_scan", .module = deps.vendored.wgsl_scan },
        .{ .name = "wasm_data", .module = deps.vendored.wasm_data },
    });
    // Embedded the way the CLI embeds executor WASM blobs: a named anonymous
    // import resolved by `@embedFile("pngine_schema")`, which avoids any
    // cross-directory `@embedFile` path boundary.
    mod.addAnonymousImport("pngine_schema", .{
        .root_source_file = b.path("schema/pngine.sjon"),
    });
    return mod;
}

/// Wire one standalone test binary: build the test from `module`, attach its
/// run artifact to `module_step` (the `zig build test-<x>` step) and to the
/// aggregate `test-standalone` step. Module creation stays at the call site —
/// that is where the per-module import wiring genuinely varies.
fn addStandaloneTest(
    b: *std.Build,
    standalone_step: *std.Build.Step,
    module_step: *std.Build.Step,
    name: []const u8,
    module: *std.Build.Module,
) void {
    const t = b.addTest(.{ .name = name, .root_module = module });
    const run = b.addRunArtifact(t);
    // Standalone test runs must always execute (B14).
    run.has_side_effects = true;
    module_step.dependOn(&run.step);
    standalone_step.dependOn(&run.step);
}
