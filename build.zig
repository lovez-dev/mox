//! HTTP packaging and verification on the shared Zig 0.17 I/O core.

const std = @import("std");
const io_embed = @import("build/embed.zig");

pub const EmbedOptions = io_embed.Options;
pub const TemplateOptions = @import("build/templates.zig").Options;

pub fn templates(b: *std.Build, options: TemplateOptions) *std.Build.Module {
    return @import("build/templates.zig").add(b, options);
}

/// Build an immutable directory image for a consumer of mox.io.fs.EmbeddedFs.
pub fn embed(b: *std.Build, options: EmbedOptions) *std.Build.Module {
    const dependency = b.dependencyFromBuildZig(@This(), .{});
    return io_embed.addModule(dependency.builder, ioEmbedTool(dependency.builder), options);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mox = frameworkModule(b, target, optimize);
    b.modules.put(b.allocator, b.dupe("mox"), mox) catch @panic("Out of memory");
    const io = mox.import_table.get("mox_io").?;
    b.modules.put(b.allocator, b.dupe("mox_io"), io) catch @panic("Out of memory");

    const check = b.step("check", "Check formatting and compile HTTP tests and examples");
    b.default_step = check;
    const fmt = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"), b.path("build.zig.zon"), b.path("build"),
            b.path("src"),       b.path("examples"),      b.path("tools"),
            b.path("tests"),
        },
        .check = true,
    });
    check.dependOn(&fmt.step);
    const test_step = b.step("test", "Run HTTP, template and application tests");
    const unit_tests = b.addTest(.{ .name = "mox-tests", .root_module = mox });
    check.dependOn(&unit_tests.step);
    test_step.dependOn(&runTests(b, unit_tests).step);
    const protocol_tests = b.addTest(.{
        .name = "protocol-roundtrip-tests",
        .root_module = mox,
        .filters = &.{"protocol round trips"},
        // Zig 0.17.1's x86_64 Debug backend omits the coverage tables required by --fuzz.
        .use_llvm = true,
    });
    b.step("test-protocols", "Replay generated HTTP and WebSocket messages").dependOn(
        &runTests(b, protocol_tests).step,
    );
    const compile_tests = b.step("test-compile", "Compile HTTP tests without running them");
    compile_tests.dependOn(&unit_tests.step);
    const transport_tests = b.addTest(.{ .name = "http-transport-tests", .root_module = io });
    test_step.dependOn(&runTests(b, transport_tests).step);
    compile_tests.dependOn(&transport_tests.step);
    const helpers = b.addTest(.{
        .name = "io-helper-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mox_io/helpers_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    test_step.dependOn(&runTests(b, helpers).step);
    compile_tests.dependOn(&helpers.step);
    const template_negative = b.step("test-template-errors", "Verify rejected template syntax and models");
    @import("build/template_tests.zig").add(b, mox, target, optimize, template_negative);
    test_step.dependOn(template_negative);

    addExample(b, mox, target, optimize, check, "example", "run", "examples/basic.zig");
    addExample(b, mox, target, optimize, check, "example-board", "run-board", "examples/board/main.zig");
    const board_module = consumerModule(b, "examples/board/app.zig", mox, target, optimize);
    const board_tests = b.addTest(.{ .name = "board-tests", .root_module = board_module });
    check.dependOn(&board_tests.step);
    test_step.dependOn(&runTests(b, board_tests).step);

    const models = consumerModule(b, "examples/templates/models.zig", mox, target, optimize);
    const views = templates(b, .{
        .directory = b.path("examples/templates/views"),
        .models = models,
        .mox = mox,
        .entries = &.{.{ .path = "home.html", .model = "Home" }},
    });
    const template_module = consumerModule(b, "examples/templates/main.zig", mox, target, optimize);
    template_module.addImport("views", views);
    template_module.addImport("view_models", models);
    const template_example = b.addExecutable(.{ .name = "mox-templates", .root_module = template_module });
    b.step("example-templates", "Build the template server").dependOn(
        &b.addInstallArtifact(template_example, .{}).step,
    );
    check.dependOn(&template_example.step);
    const run_templates = b.addRunArtifact(template_example);
    b.step("run-templates", "Run the bookmark template example").dependOn(&run_templates.step);

    const bookmark_tests = b.addTest(.{
        .name = "bookmark-example-tests",
        .root_module = template_module,
    });
    check.dependOn(&bookmark_tests.step);
    test_step.dependOn(&runTests(b, bookmark_tests).step);

    const path_tests = b.addTest(.{
        .name = "embed-path-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/io/output_path.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&runTests(b, path_tests).step);
    const file_tests = b.addTest(.{
        .name = "embed-file-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/io/files.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&runTests(b, file_tests).step);

    // Exercise the host generator and its target-side consumer in the normal build graph.
    const embedded_assets = io_embed.addModule(b, ioEmbedTool(b), .{
        .directory = b.path("examples/io/embed/assets"),
    });
    const embed_consumer = b.createModule(.{
        .root_source_file = b.path("tests/embed.zig"),
        .target = target,
        .optimize = optimize,
    });
    embed_consumer.addImport("mox_io", io);
    embed_consumer.addImport("assets", embedded_assets);
    const embed_tests = b.addTest(.{ .name = "embed-consumer-tests", .root_module = embed_consumer });
    check.dependOn(&embed_tests.step);
    compile_tests.dependOn(&embed_tests.step);
    const run_embed_tests = runTests(b, embed_tests);
    test_step.dependOn(&run_embed_tests.step);
    b.step("test-embed", "Generate and verify embedded assets").dependOn(&run_embed_tests.step);
    compile_tests.dependOn(&board_tests.step);
    const smoke = b.addExecutable(.{
        .name = "mox-http-smoke",
        .root_module = consumerModule(b, "tests/http/server.zig", mox, target, optimize),
    });
    b.step("http-smoke-server", "Build the HTTP protocol regression server").dependOn(
        &b.addInstallArtifact(smoke, .{}).step,
    );
    check.dependOn(&smoke.step);

    const http_bench = b.addExecutable(.{
        .name = "mox-bench-mox",
        .root_module = consumerModule(b, "bench/http/mox.zig", mox, target, optimize),
    });
    b.step("http-bench-server", "Build the HTTP benchmark server for GitHub Actions").dependOn(
        &b.addInstallArtifact(http_bench, .{}).step,
    );
}

fn runTests(b: *std.Build, tests: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    return run;
}

fn frameworkModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const core = b.dependency("io_core", .{ .target = target, .optimize = optimize }).module("mox");
    const io = b.createModule(.{
        .root_source_file = b.path("src/mox_io/mox_io.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    io.addImport("io_core", core);
    const mox = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mox.addImport("mox_io", io);
    return mox;
}

fn ioEmbedTool(b: *std.Build) *std.Build.Step.Compile {
    const framework = frameworkModule(b, b.graph.host, .ReleaseSafe);
    const tool = b.createModule(.{
        .root_source_file = b.path("tools/io/embed.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    tool.addImport("mox_io", framework.import_table.get("mox_io").?);
    return b.addExecutable(.{ .name = "mox-io-embed", .root_module = tool });
}

fn consumerModule(
    b: *std.Build,
    source: []const u8,
    mox: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(source),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("mox", mox);
    return module;
}

fn addExample(
    b: *std.Build,
    mox: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    check: *std.Build.Step,
    build_step: []const u8,
    run_step: []const u8,
    source: []const u8,
) void {
    const exe = b.addExecutable(.{
        .name = if (std.mem.eql(u8, build_step, "example")) "mox-example" else "mox-board",
        .root_module = consumerModule(b, source, mox, target, optimize),
    });
    b.step(build_step, "Build the HTTP example").dependOn(&b.addInstallArtifact(exe, .{}).step);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step(run_step, "Run the HTTP example on loopback").dependOn(&run.step);
    check.dependOn(&exe.step);
}
