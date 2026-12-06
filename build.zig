const std = @import("std");

pub const LogLevel = enum {
    off,
    err,
    warn,
    info,
    debug,
    trace,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const enable_logging = b.option(
        bool,
        "enable_logging",
        "Compile in zecs debug logging (default: true in Debug, false in Release modes)",
    ) orelse (optimize == .debug);

    const log_level = b.option(
        LogLevel,
        "log_level",
        "Initial zecs runtime log level when logging is enabled (default: off)",
    ) orelse .off;

    const options = b.addOptions();
    options.addOption(bool, "enable_logging", enable_logging);
    options.addOption(LogLevel, "log_level", if (enable_logging) log_level else .off);
    const options_mod = options.createModule();

    const mod = b.addModule("ecs", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = options_mod },
        },
    });

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = options_mod },
            },
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    const example = b.addExecutable(.{
        .name = "movers",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/movers.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ecs", .module = mod },
            },
        }),
    });
    const run_example = b.addRunArtifact(example);

    const render_example = b.addExecutable(.{
        .name = "render-observer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/render_observer.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ecs", .module = mod },
            },
        }),
    });
    const run_render_example = b.addRunArtifact(render_example);

    const combat_example = b.addExecutable(.{
        .name = "combat",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/combat.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ecs", .module = mod },
            },
        }),
    });
    const run_combat_example = b.addRunArtifact(combat_example);

    const example_step = b.step("example", "Run the movers, render-observer, and combat examples");
    example_step.dependOn(&run_example.step);
    example_step.dependOn(&run_render_example.step);
    example_step.dependOn(&run_combat_example.step);
}
