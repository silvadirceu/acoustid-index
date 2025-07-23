const std = @import("std");

// Although this function looks imperative, note that its job is to
// declaratively construct a build graph that will be executed by an external
// runner.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const httpz = b.dependency("httpz", .{
        .target = target,
        .optimize = optimize,
    });

    const metrics = b.dependency("metrics", .{
        .target = target,
        .optimize = optimize,
    });

    const zul = b.dependency("zul", .{
        .target = target,
        .optimize = optimize,
    });

    const msgpack = b.dependency("msgpack", .{
        .target = target,
        .optimize = optimize,
    });

    // ======================
    // Executável principal
    // ======================
    const main_exe = b.addExecutable(.{
        .name = "fpindex",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (optimize == .ReleaseFast) {
        main_exe.linkLibC();
    }

    main_exe.root_module.addImport("httpz", httpz.module("httpz"));
    main_exe.root_module.addImport("metrics", metrics.module("metrics"));
    main_exe.root_module.addImport("zul", zul.module("zul"));
    main_exe.root_module.addImport("msgpack", msgpack.module("msgpack"));

    b.installArtifact(main_exe);

    const run_cmd = b.addRunArtifact(main_exe);
    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // ======================
    // Testes
    // ======================
    const main_tests = b.addTest(.{
        .name = "aindex-tests",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    main_tests.root_module.addImport("httpz", httpz.module("httpz"));
    main_tests.root_module.addImport("metrics", metrics.module("metrics"));
    main_tests.root_module.addImport("zul", zul.module("zul"));
    main_tests.root_module.addImport("msgpack", msgpack.module("msgpack"));

    const run_unit_tests = b.addRunArtifact(main_tests);
    run_unit_tests.has_side_effects = true;

    const run_integration_tests = b.addSystemCommand(&[_][]const u8{ "uv", "run", "pytest", "-vv", "tests/" });
    run_integration_tests.step.dependOn(b.getInstallStep());
    run_integration_tests.has_side_effects = true;

    var unit_tests_step = b.step("unit-tests", "Run unit tests");
    unit_tests_step.dependOn(&run_unit_tests.step);

    var e2e_tests_step = b.step("e2e-tests", "Run e2e tests");
    e2e_tests_step.dependOn(&run_integration_tests.step);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(unit_tests_step);
    test_step.dependOn(e2e_tests_step);

    // ======================
    // Nova etapa: `app.zig`
    // ======================
    const app_exe = b.addExecutable(.{
        .name = "app",
        .root_source_file = b.path("src/app.zig"),
        .target = target,
        .optimize = optimize,
    });

    app_exe.root_module.addImport("httpz", httpz.module("httpz"));
    app_exe.root_module.addImport("metrics", metrics.module("metrics"));
    app_exe.root_module.addImport("zul", zul.module("zul"));
    app_exe.root_module.addImport("msgpack", msgpack.module("msgpack"));

    b.installArtifact(app_exe);

    const run_app = b.addRunArtifact(app_exe);
    run_app.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_app.addArgs(args);
    }

    const app_step = b.step("app", "Compila e executa app.zig");
    app_step.dependOn(&run_app.step);
}
