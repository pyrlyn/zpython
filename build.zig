const std = @import("std");
const builtin = @import("builtin");
const manifest = @import("build.zig.zon");

// Zig changes between releases, so building with another one would fail
// later in a less obvious way.
comptime {
    const pinned = manifest.minimum_zig_version;
    if (!std.mem.eql(u8, builtin.zig_version_string, pinned)) {
        @compileError("zpython needs Zig " ++ pinned ++ ", but this is Zig " ++
            builtin.zig_version_string ++ "; run `mise install`");
    }
}

/// The version of the Python language that zpython compiles (PLAN.md, D12).
const python_version = "3.15";

const zig_paths: []const []const u8 = &.{ "build.zig", "build.zig.zon", "src", "runtime", "test", "spikes/values", "spikes/exits" };

pub fn build(b: *std.Build) void {
    // No -Dtarget: LLVM is found on the host.
    const target = b.graph.host;
    const optimize = b.standardOptimizeOption(.{});

    // The LLVM version comes from a tool on PATH, which the build system
    // cannot track, so the configuration must not be reused from its cache.
    b.graph.poisonCache();
    const zpython_version: []const u8 = manifest.version;
    const llvm_version = std.mem.trim(u8, b.run(&.{ "llvm-config", "--version" }), " \r\n");

    const versions = b.addOptions();
    versions.addOption([]const u8, "zpython", zpython_version);
    versions.addOption([]const u8, "llvm", llvm_version);
    versions.addOption([]const u8, "python", python_version);

    const exe = b.addExecutable(.{
        .name = "zpython",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "versions", .module = versions.createModule() }},
        }),
    });
    b.installArtifact(exe);

    const test_step = b.step("test", "Run all tests");
    const unit_tests = b.addTest(.{ .root_module = exe.root_module });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    const version_test = b.addRunArtifact(exe);
    version_test.setName("zpython version");
    version_test.addArg("version");
    version_test.expectStdOutEqual(b.fmt("zpython {s}\nzig {s}\nllvm {s}\npython {s}\n", .{
        zpython_version, builtin.zig_version_string, llvm_version, python_version,
    }));
    test_step.dependOn(&version_test.step);

    const unknown_test = b.addRunArtifact(exe);
    unknown_test.setName("zpython with an unknown command");
    unknown_test.addArg("frob");
    unknown_test.expectStdErrEqual("zpython: unknown command \"frob\"; run \"zpython help\" for the list\n");
    unknown_test.expectExitCode(2);
    test_step.dependOn(&unknown_test.step);

    // CPython is the reference for every later test, so it must be the
    // release whose language zpython claims to compile.
    const reference_test = b.addSystemCommand(&.{
        "python3", "-c", "import sys; print('%d.%d' % sys.version_info[:2])",
    });
    reference_test.setName("the reference CPython");
    // python3 comes from PATH, so a cached result could describe another one.
    reference_test.has_side_effects = true;
    reference_test.expectStdOutEqual(python_version ++ "\n");
    test_step.dependOn(&reference_test.step);

    const harness_tests = b.addSystemCommand(&.{"python3"});
    harness_tests.setName("the differential harness's own tests");
    harness_tests.addFileArg(b.path("test/differential_test.py"));
    harness_tests.has_side_effects = true;
    harness_tests.step.dependOn(&reference_test.step);
    test_step.dependOn(&harness_tests.step);

    const parser_test_step = b.step("test-parser", "Compare syntax trees with CPython's over its library");
    const parser_test = b.addSystemCommand(&.{"python3"});
    parser_test.setName("syntax trees against CPython");
    parser_test.addFileArg(b.path("test/parser.py"));
    parser_test.addArgs(&.{ "--random", "2000", "--zpython" });
    parser_test.addArtifactArg(exe);
    // The library belongs to the CPython on PATH.
    parser_test.has_side_effects = true;
    parser_test.step.dependOn(&reference_test.step);
    parser_test_step.dependOn(&parser_test.step);
    test_step.dependOn(parser_test_step);

    const scopes_test_step = b.step("test-scopes", "Compare scopes with CPython's over its library");
    const scopes_test = b.addSystemCommand(&.{"python3"});
    scopes_test.setName("scopes against CPython");
    scopes_test.addFileArg(b.path("test/scopes.py"));
    scopes_test.addArgs(&.{ "--random", "1000", "--zpython" });
    scopes_test.addArtifactArg(exe);
    // The library belongs to the CPython on PATH.
    scopes_test.has_side_effects = true;
    scopes_test.step.dependOn(&reference_test.step);
    scopes_test_step.dependOn(&scopes_test.step);
    test_step.dependOn(scopes_test_step);

    // Damaged programs and damaged trees of the reference: a fixed number of
    // them in every test run, and for as long as it takes with `fuzz-parser`.
    const fuzz_exe = b.addExecutable(.{
        .name = "ast_fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontend/ast_fuzz.zig"),
            .target = target,
            .optimize = .safe,
        }),
    });
    const fuzz_seconds = b.option(u32, "fuzz-seconds", "How long fuzz-parser runs (default: 600)") orelse 600;
    const fuzz_test = b.addRunArtifact(fuzz_exe);
    fuzz_test.addArgs(&.{ "iterations", "200000" });
    const fuzz = b.addRunArtifact(fuzz_exe);
    fuzz.addArgs(&.{ "seconds", b.fmt("{d}", .{fuzz_seconds}) });
    fuzz.has_side_effects = true;
    for ([_][]const u8{
        "test/parser/grammar.py",
        "test/parser/invalid/never_closed.py",
        "test/run/hello.py",
        "test/run/uncaught_exception.py",
    }) |path| {
        const tree = b.addSystemCommand(&.{ "python3", "-I", "-S" });
        tree.addFileArg(b.path("src/frontend/ast_export.py"));
        tree.addArg(python_version);
        tree.addFileArg(b.path(path));
        tree.step.dependOn(&reference_test.step);
        const file = tree.captureStdOut(.{});
        for ([_]*std.Build.Step.Run{ fuzz_test, fuzz }) |run| {
            run.addFileArg(file);
            run.addFileArg(b.path(path));
        }
    }
    for ([_]*std.Build.Step.Run{ fuzz_test, fuzz }) |run| {
        // More of them than of the trees: the parser is what everyone runs.
        for ([_][]const u8{ "test/parser.py", "test/scopes.py", "src/frontend/unicode.py", "test/parser/grammar.py", "test/parser/grammar.py" }) |path| run.addFileArg(b.path(path));
    }
    fuzz_test.expectExitCode(0);
    parser_test_step.dependOn(&fuzz_test.step);
    b.step("fuzz-parser", "Parse damaged programs for ten minutes").dependOn(&fuzz.step);

    // Each program in test/run under CPython and under every configuration
    // that this zpython has. The arguments after `--` select programs by name.
    const differential = b.addSystemCommand(&.{"python3"});
    differential.setName("test/run against CPython");
    differential.addFileArg(b.path("test/differential.py"));
    differential.addArg("--zpython");
    differential.addArtifactArg(exe);
    differential.addDirectoryArg(b.path("test/run"));
    differential.addPassthruArgs();
    differential.has_side_effects = true;
    differential.step.dependOn(&reference_test.step);
    test_step.dependOn(&differential.step);

    const zjit_test_step = b.step("test-zjit", "Run the tests of what zpython needs from zjit");
    const zjit_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/codegen/zjit/constructs.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "pyrlyn_jit", .module = zjitModule(b, optimize) }},
    }) });
    zjit_test_step.dependOn(&b.addRunArtifact(zjit_tests).step);
    test_step.dependOn(zjit_test_step);

    // The tests build it too, so it cannot fall behind.
    const zjit_measure = b.addExecutable(.{
        .name = "zjit-measure",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/codegen/zjit/measure.zig"),
            .target = target,
            .optimize = .fast,
            .imports = &.{.{ .name = "pyrlyn_jit", .module = zjitModule(b, .fast) }},
        }),
    });
    zjit_test_step.dependOn(&zjit_measure.step);
    const zjit_bench_step = b.step("bench-zjit", "Measure 10,000 small functions in zjit, five times each");
    const zjit_bench = b.addSystemCommand(&.{
        "sh", "-c",
        \\echo memory,shape,build_us,compile_us,install_us,release_us,code_bytes,mapped_bytes,resident_bytes
        \\for run in 1 2 3 4 5; do for memory in runtime pool; do for shape in small generic; do
        \\"$0" $memory $shape || exit; done; done; done
    });
    zjit_bench.addArtifactArg(zjit_measure);
    zjit_bench.has_side_effects = true;
    zjit_bench_step.dependOn(&zjit_bench.step);

    // Nothing here links libLLVM: the binding loads the file named below when
    // something needs it.
    const llvm_options = b.addOptions();
    llvm_options.addOption([]const u8, "library", llvmLibrary(b));
    llvm_options.addOption([]const u8, "version", llvm_version);
    llvm_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);

    const llvm_test_step = b.step("test-llvm", "Run the tests of the LLVM binding");
    const llvm_tests = b.addTest(.{ .root_module = llvmModule(b, "src/codegen/llvm/binding.zig", optimize, llvm_options) });
    llvm_test_step.dependOn(&b.addRunArtifact(llvm_tests).step);

    const on_demand = b.addRunArtifact(b.addExecutable(.{
        .name = "llvm-on-demand",
        .root_module = llvmModule(b, "src/codegen/llvm/on_demand.zig", optimize, llvm_options),
    }));
    on_demand.setName("libLLVM is loaded on demand");
    on_demand.expectStdOutEqual("before: false\nafter: true\n");
    llvm_test_step.dependOn(&on_demand.step);
    test_step.dependOn(llvm_test_step);

    // The spike of T7 (docs/spikes/exits.md).
    const exits_test_step = b.step("test-spike-exits", "Test exits from optimised code into baseline code");
    const exits_tests = b.addTest(.{ .root_module = exitsModule(b, optimize, llvm_options) });
    exits_test_step.dependOn(&b.addRunArtifact(exits_tests).step);
    test_step.dependOn(exits_test_step);
    const exits_bench_step = b.step("bench-exits", "Measure guards and exits");
    const exits_bench = b.addRunArtifact(b.addExecutable(.{ .name = "exits", .root_module = exitsModule(b, .fast, llvm_options) }));
    exits_bench.has_side_effects = true;
    exits_bench_step.dependOn(&exits_bench.step);

    const gc_test_step = b.step("test-gc", "Test the object contract with zgc; -Dmemory selects one mode");
    test_step.dependOn(gc_test_step);
    const memory = b.option(Memory, "memory", "The memory mode that test-gc runs (default: both)");
    for (std.enums.values(Memory)) |mode| {
        if (memory != null and memory != mode) continue;
        const zgc = b.dependency("zgc", .{ .target = target, .gc = mode.collector(), .leakcheck = true });
        const options = b.addOptions();
        options.addOption(bool, "gc", mode == .gc);
        const module = memoryModule(b, "runtime/memory_test.zig", zgc.module("zgc"), optimize);
        module.addOptions("options", options);
        module.linkLibrary(zgc.artifact(b.fmt("gc-{s}", .{mode.collector()})));
        // The leak check reports on stderr when the program ends, which a run
        // with addRunArtifact would take for a failure.
        const run = std.Build.Step.Run.create(b, b.fmt("the object contract in {s} mode", .{@tagName(mode)}));
        run.addArtifactArg(b.addTest(.{ .name = b.fmt("test-{s}", .{@tagName(mode)}), .root_module = module }));
        run.expectExitCode(0);
        run.expectStdErrMatch("outside-trace=0\n");
        gc_test_step.dependOn(&run.step);
    }

    const other_zgc = b.addWriteFiles().add("zgc.zig", "pub const api_version: u32 = 2;\n");
    const version_check = b.addObject(.{
        .name = "zgc-version-check",
        .root_module = memoryModule(b, "runtime/memory.zig", b.createModule(.{ .root_source_file = other_zgc }), optimize),
    });
    version_check.expect_errors = .{ .contains = "zpython needs ZGC_API_VERSION 1, but the pinned zgc has 2; review runtime/memory.zig and docs/zgc.md" };
    gc_test_step.dependOn(&version_check.step);

    // The spike of T6 (docs/spikes/values.md). The tests build it too.
    const values_bench_step = b.step("bench-values", "Compare ways to represent a value, and the cost of counts");
    const values_bench = b.addSystemCommand(&.{ "python3", "spikes/values/compare.py" });
    for ([_]struct { Memory, bool }{ .{ .gc, true }, .{ .arc, true }, .{ .gc, false } }) |case| {
        const mode, const pool = case;
        const zgc = b.dependency("zgc", .{ .target = target, .optimize = std.builtin.OptimizeMode.fast, .gc = mode.collector(), .pool = pool });
        const module = memoryModule(b, "spikes/values/values.zig", zgc.module("zgc"), .fast);
        module.addImport("memory", memoryModule(b, "runtime/memory.zig", zgc.module("zgc"), .fast));
        module.linkLibrary(zgc.artifact(b.fmt("gc-{s}", .{mode.collector()})));
        values_bench.addArtifactArg(b.addExecutable(.{ .name = b.fmt("values-{s}", .{@tagName(mode)}), .root_module = module }));
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }
    values_bench.has_side_effects = true;
    values_bench_step.dependOn(&values_bench.step);

    const fmt_step = b.step("fmt", "Format Zig sources in place");
    fmt_step.dependOn(&b.addFmt(.{ .paths = b.pathList(zig_paths) }).step);

    const fmt_check_step = b.step("fmt-check", "Fail if a Zig source is not formatted");
    fmt_check_step.dependOn(&b.addFmt(.{ .paths = b.pathList(zig_paths), .check = true }).step);

    const ci_step = b.step("ci", "Run every check that CI runs");
    ci_step.dependOn(fmt_check_step);
    ci_step.dependOn(b.getInstallStep());
    ci_step.dependOn(test_step);
}

fn zjitModule(b: *std.Build, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.dependency("zjit", .{ .target = b.graph.host, .optimize = optimize, .bc2jit = false }).module("pyrlyn_jit");
}

fn llvmModule(b: *std.Build, root: []const u8, optimize: std.builtin.OptimizeMode, options: *std.Build.Step.Options) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(root),
        .target = b.graph.host,
        .optimize = optimize,
        // dlopen, which also loads the libraries that libLLVM needs.
        .link_libc = true,
    });
    module.addOptions("llvm_options", options);
    return module;
}

fn exitsModule(b: *std.Build, optimize: std.builtin.OptimizeMode, options: *std.Build.Step.Options) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("spikes/exits/exits.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("pyrlyn_jit", zjitModule(b, optimize));
    module.addImport("llvm", llvmModule(b, "src/codegen/llvm/binding.zig", optimize, options));
    return module;
}

/// The path of the shared libLLVM that `llvm-config` describes.
fn llvmLibrary(b: *std.Build) []const u8 {
    const files = std.mem.trim(u8, b.run(&.{ "llvm-config", "--link-shared", "--libfiles" }), " \r\n");
    if (files.len == 0 or std.mem.findScalar(u8, files, ' ') != null)
        std.process.fatal("zpython needs LLVM as one shared library, but llvm-config names \"{s}\"", .{files});
    return files;
}

/// The memory modes of PLAN.md, section 8.
const Memory = enum {
    gc,
    arc,

    fn collector(memory: Memory) []const u8 {
        return switch (memory) {
            .gc => "perceus",
            .arc => "rc",
        };
    }
};

fn memoryModule(b: *std.Build, root: []const u8, zgc: *std.Build.Module, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(root),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zgc", .module = zgc }},
    });
}
