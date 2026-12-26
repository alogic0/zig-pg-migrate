const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const pg_migrate = b.addModule("pg_migrate", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib_tests = b.addTest(.{
        .name = "pg-migrate-unit-tests",
        .root_module = pg_migrate,
    });
    const suite_tests = b.addTest(.{
        .name = "pg-migrate-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pg_migrate", .module = pg_migrate }},
        }),
    });

    const check = b.step("check", "Compile the pg_migrate module and test suites");
    const obj = b.addObject(.{
        .name = "pg_migrate",
        .root_module = pg_migrate,
    });
    check.dependOn(&obj.step);
    check.dependOn(&lib_tests.step);
    check.dependOn(&suite_tests.step);
    b.default_step = check;

    const test_step = b.step("test", "Run offline pg_migrate unit tests");
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);
    test_step.dependOn(&b.addRunArtifact(suite_tests).step);
}
