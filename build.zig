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

const zig_paths: []const []const u8 = &.{ "build.zig", "build.zig.zon", "src", "runtime", "test" };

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

    const fmt_step = b.step("fmt", "Format Zig sources in place");
    fmt_step.dependOn(&b.addFmt(.{ .paths = b.pathList(zig_paths) }).step);

    const fmt_check_step = b.step("fmt-check", "Fail if a Zig source is not formatted");
    fmt_check_step.dependOn(&b.addFmt(.{ .paths = b.pathList(zig_paths), .check = true }).step);

    const ci_step = b.step("ci", "Run every check that CI runs");
    ci_step.dependOn(fmt_check_step);
    ci_step.dependOn(b.getInstallStep());
    ci_step.dependOn(test_step);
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
