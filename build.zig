// This Source Code Form is subject to the terms of the Lyra Public License,
// v1.0. If a copy of the Lyra Public License was not distributed with this
// file, You can obtain one here:
// www.meshiplaw.com/lyra.

const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "lyra-rpc",
        .root_module = createRootModule(b, target, optimize, false),
    });
    b.installArtifact(exe);

    // Windows opens a console window for console programs, so autostart
    // entries launch this build instead. It logs to a file.
    if (target.result.os.tag == .windows) {
        const windowless_exe = b.addExecutable(.{
            .name = "lyra-rpcw",
            .root_module = createRootModule(b, target, optimize, true),
        });
        windowless_exe.subsystem = .windows;
        b.installArtifact(windowless_exe);
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    b.step("run", "Run the app").dependOn(&run_cmd.step);

    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Only run tests whose name contains this text (repeatable)",
    ) orelse &.{};

    const exe_tests = b.addRunArtifact(b.addTest(.{
        .root_module = exe.root_module,
        .filters = test_filters,
    }));

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&exe_tests.step);
}

fn createRootModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    windowless: bool,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);
    options.addOption(bool, "windowless", windowless);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addOptions("build_options", options);
    return module;
}
