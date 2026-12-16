const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zjit = b.dependency("zjit", .{ .target = target, .optimize = optimize, .bc2jit = false, .targets = "x86_64,aarch64" });
    const exe = b.addExecutable(.{ .name = "zjit_host", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    exe.root_module.addImport("pyrlyn_jit", zjit.module("pyrlyn_jit"));
    exe.root_module.addCSourceFile(.{ .file = b.path("../rt.c"), .flags = &.{"-O2"} });
    b.installArtifact(exe);
}
