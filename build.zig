//! HTTP packaging and verification on the iobolt I/O runtime.

const std = @import("std");
const iobolt_build = @import("iobolt");
const benchmarks = @import("build/benchmarks.zig");

pub const EmbedOptions = iobolt_build.EmbedOptions;

pub const TemplateOptions = @import("build/templates.zig").Options;

pub fn templates(b: *std.Build, options: TemplateOptions) *std.Build.Module {
    return @import("build/templates.zig").add(b, options);
}

/// Build an immutable directory image for a consumer of mox.io.fs.EmbeddedFs.
pub fn embed(b: *std.Build, options: EmbedOptions) *std.Build.Module {
    // Resolve through mox's own dependency graph so consumers only declare mox.
    const dependency = b.dependencyFromBuildZig(@This(), .{});
    return iobolt_build.embed(dependency.builder, options);
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const io = ioModule(b, target, optimize);
    b.modules.put(b.allocator, b.dupe("iobolt"), io) catch @panic("Out of memory");
    const mox = b.addModule("mox", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mox.addImport("iobolt", io);

    const include_benchmarks = try hasBenchmarkSources(b);
    const check = b.step("check", "Check formatting and compile HTTP tests and examples");
    b.default_step = check;
    const fmt = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("build.zig.zon"),
            b.path("build"),
            b.path("benchmarks"),
            b.path("src"),
            b.path("examples"),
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

    const api_module = consumerModule(b, "src/application_test.zig", mox, target, optimize);
    const api_tests = b.addTest(.{ .name = "application-api-tests", .root_module = api_module });
    const test_api = b.step("test-api", "Test public interfaces as a Mox application");
    check.dependOn(&api_tests.step);
    compile_tests.dependOn(&api_tests.step);
    test_api.dependOn(&runTests(b, api_tests).step);
    test_step.dependOn(test_api);

    const fixtures = b.addWriteFiles();
    _ = fixtures.add("nested/message.txt", "Hello from embedded assets.\n");
    const assets = iobolt_build.embed(b, .{ .directory = fixtures.getDirectory() });
    const embedded = consumerModule(b, "src/embedded_test.zig", mox, target, optimize);
    embedded.addImport("iobolt", io);
    embedded.addImport("assets", assets);
    const embed_tests = b.addTest(.{ .name = "embedded-api-tests", .root_module = embedded });
    check.dependOn(&embed_tests.step);
    compile_tests.dependOn(&embed_tests.step);
    test_api.dependOn(&runTests(b, embed_tests).step);

    const template_negative = b.step(
        "test-template-errors",
        "Verify rejected template syntax and models",
    );
    @import("build/template_tests.zig").add(b, mox, target, optimize, template_negative);
    test_step.dependOn(template_negative);

    if (b.isRoot()) {
        for ([_][]const u8{
            "hello",
            "routing",
            "json",
            "middleware",
            "state",
            "upload",
            "websocket",
            "sse",
            "proxy",
        }) |name| {
            const path = b.fmt("examples/{s}.zig", .{name});
            addExample(b, check, name, consumerModule(b, path, mox, target, optimize));
        }

        const page = consumerModule(b, "examples/templates/main.zig", mox, target, optimize);
        page.addImport("views", templates(b, .{
            .directory = b.path("examples/templates/views"),
            .models = b.createModule(.{
                .root_source_file = b.path("examples/templates/models.zig"),
            }),
            .mox = mox,
            .entries = &.{.{ .path = "home.html", .model = "Home" }},
        }));
        addExample(b, check, "templates", page);
        if (include_benchmarks) benchmarks.addSteps(b, mox, target, optimize);
    }
}

fn runTests(b: *std.Build, tests: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    return run;
}
// Reconfigure when optional benchmark sources appear or disappear.
fn hasBenchmarkSources(b: *std.Build) !bool {
    b.dependOnDirectoryContents(b.path("."));
    b.root.access(b.graph.io, "benchmarks", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}
fn ioModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.dependency("iobolt", .{ .target = target, .optimize = optimize }).module("iobolt");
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
    check: *std.Build.Step,
    name: []const u8,
    module: *std.Build.Module,
) void {
    const exe = b.addExecutable(.{
        .name = b.fmt("mox-{s}", .{name}),
        .root_module = module,
    });
    check.dependOn(&exe.step);
    const install = b.addInstallArtifact(exe, .{});
    const build_step = b.step(b.fmt("example-{s}", .{name}), b.fmt("Build {s}", .{name}));
    build_step.dependOn(&install.step);

    const run = b.addRunArtifact(exe);
    const run_step = b.step(b.fmt("run-{s}", .{name}), b.fmt("Run {s}", .{name}));
    run_step.dependOn(&run.step);
    if (std.mem.eql(u8, name, "hello")) {
        b.step("example", "Build the hello server").dependOn(build_step);
        b.step("run", "Run the hello server").dependOn(run_step);
    }
}
