const std = @import("std");

pub fn build(b: *std.Build) void {
    if (b.option(bool, "source-only", "Expose source files without resolving SDK dependencies") orelse false) return;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.lazyDependency("zengy", .{ .target = target, .optimize = optimize, .@"sdk-only" = true }) orelse return;

    const module = b.addModule("gameplay_attributes", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize, .link_libc = false });
    module.addImport("engine", sdk.module("engine"));

    const test_mod = b.createModule(.{ .root_source_file = b.path("tests/attributes_tests.zig"), .target = target, .optimize = optimize, .link_libc = false });
    test_mod.addImport("gameplay_attributes", module);
    test_mod.addImport("engine", sdk.module("engine"));
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const test_step = b.step("test", "Run package tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
}

/// Consumer-owned composition uses one shared SDK module graph.
pub fn createZengyModule(b: *std.Build, package: *std.Build.Dependency, sdk: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, selected: *const std.StringHashMapUnmanaged(*std.Build.Module)) *std.Build.Module {
    _ = selected;
    const module = b.createModule(.{ .root_source_file = package.path("src/root.zig"), .target = target, .optimize = optimize, .link_libc = false });
    module.addImport("engine", sdk.module("engine"));
    return module;
}
