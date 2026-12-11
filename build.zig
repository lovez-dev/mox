//! Library packaging, downstream embedding and verification targets.

const std = @import("std");
const io_embed = @import("build/embed.zig");

pub const EmbedOptions = io_embed.Options;
pub const TemplateOptions = @import("build/templates.zig").Options;

/// Compile application-controlled HTML with a concrete model for every entry.
pub fn templates(b: *std.Build, options: TemplateOptions) *std.Build.Module {
    return @import("build/templates.zig").add(b, options);
}

/// Attach this module to a consumer and read its image with EmbeddedFs.
pub fn embed(b: *std.Build, options: EmbedOptions) *std.Build.Module {
    const dependency = b.dependencyFromBuildZig(@This(), .{});
    return io_embed.addModule(dependency.builder, ioEmbedTool(dependency.builder), options);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const io = b.addModule("mox_io", .{
        .root_source_file = b.path("src/mox_io/mox_io.zig"),
        .target = target,
        .optimize = optimize,
    });
    linkIoSystem(io, target.result.os.tag);
    const mox = b.addModule("mox", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mox.addImport("mox_io", io);

    const check = b.step("check", "Check formatting and compile the library, tests and examples");
    b.default_step = check;
    const check_extras = b.step("check-extras", "Compile advanced I/O examples");
    const fmt = b.addFmt(.{
        .paths = &.{ "build.zig", "build.zig.zon", "build", "src", "tests", "examples", "tools" },
        .check = true,
    });
    check.dependOn(&fmt.step);
    check_extras.dependOn(&fmt.step);
    const unit_tests = b.addTest(.{ .name = "mox-tests", .root_module = mox });
    const test_step = b.step("test", "Run unit, I/O integration and template tests");
    const template_negative = b.step(
        "test-template-errors",
        "Verify rejected template syntax, models and HTML contexts",
    );
    @import("build/template_tests.zig").add(b, mox, target, optimize, template_negative);
    test_step.dependOn(template_negative);
    const run_unit = b.addRunArtifact(unit_tests);
    run_unit.has_side_effects = true;
    test_step.dependOn(&run_unit.step);
    const io_tests = b.addTest(.{ .name = "mox-io-tests", .root_module = io });
    const run_io_tests = b.addRunArtifact(io_tests);
    run_io_tests.has_side_effects = true;
    test_step.dependOn(&run_io_tests.step);
    const embed_path_tests = b.addTest(.{
        .name = "mox-io-embed-path-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/io/output_path.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_embed_path_tests = b.addRunArtifact(embed_path_tests);
    run_embed_path_tests.has_side_effects = true;
    test_step.dependOn(&run_embed_path_tests.step);
    // Separate semantic checks avoid linking cross-target test executables.
    check.dependOn(&b.addTest(.{ .name = "check-mox-io-tests", .root_module = io }).step);
    check.dependOn(&b.addTest(.{ .name = "check-mox-tests", .root_module = mox }).step);
    @import("build/io_tests.zig").add(b, io, target, optimize, check, test_step);

    const example = b.addExecutable(.{
        .name = "mox-example",
        .root_module = consumerModule(b, "examples/basic.zig", mox, target, optimize),
    });
    const example_install = b.addInstallArtifact(example, .{});
    b.step("example", "Build the example server").dependOn(&example_install.step);
    const run_example = b.addRunArtifact(example);
    run_example.setCwd(b.path("."));
    b.step("run", "Run the example server").dependOn(&run_example.step);
    const example_object = b.addObject(
        .{ .name = "check-example", .root_module = example.root_module },
    );
    check.dependOn(&example_object.step);

    const view_models = consumerModule(b, "examples/templates/models.zig", mox, target, optimize);
    const views = templates(b, .{
        .directory = b.path("examples/templates/views"),
        .models = view_models,
        .mox = mox,
        .entries = &.{.{ .path = "home.html", .model = "Home" }},
    });
    const template_example_module = consumerModule(
        b,
        "examples/templates/main.zig",
        mox,
        target,
        optimize,
    );
    template_example_module.addImport("views", views);
    template_example_module.addImport("view_models", view_models);
    const template_example = b.addExecutable(
        .{ .name = "mox-templates", .root_module = template_example_module },
    );
    b.step(
        "example-templates",
        "Build the HTML template server",
    ).dependOn(&b.addInstallArtifact(template_example, .{}).step);
    check.dependOn(&b.addObject(.{
        .name = "check-template-example",
        .root_module = template_example_module,
    }).step);

    const board_module = consumerModule(b, "examples/board/main.zig", mox, target, optimize);
    const board = b.addExecutable(.{ .name = "mox-board", .root_module = board_module });
    b.step("example-board", "Build the in-memory task board").dependOn(
        &b.addInstallArtifact(board, .{}).step,
    );
    const run_board = b.addRunArtifact(board);
    if (b.args) |args| {
        run_board.addArgs(args);
    }
    b.step("run-board", "Run the task board on loopback; optional port argument").dependOn(
        &run_board.step,
    );
    check.dependOn(&b.addObject(.{ .name = "check-board", .root_module = board_module }).step);
    const board_tests = b.addTest(.{
        .name = "board-tests",
        .root_module = consumerModule(b, "examples/board/app.zig", mox, target, optimize),
    });
    check.dependOn(
        &b.addTest(.{ .name = "check-board-tests", .root_module = board_tests.root_module }).step,
    );
    const run_board_tests = b.addRunArtifact(board_tests);
    run_board_tests.has_side_effects = true;
    test_step.dependOn(&run_board_tests.step);

    const io_fixtures = b.addWriteFiles();
    _ = io_fixtures.add("out/.keep", "");
    const io_examples = b.step("io-examples", "Run mox_io file, TCP and inbox examples");
    for ([_][]const u8{ "framed_service", "pipeline", "runtime" }) |name| {
        const program = b.addExecutable(.{
            .name = b.fmt("mox-io-{s}", .{name}),
            .root_module = ioRootModule(
                b,
                b.fmt("examples/io/{s}.zig", .{name}),
                io,
                target,
                optimize,
            ),
        });
        b.step(
            b.fmt("io-{s}-build", .{name}),
            b.fmt("Install the {s} mox_io consumer example", .{name}),
        ).dependOn(&b.addInstallArtifact(program, .{}).step);
        const run = b.addRunArtifact(program);
        if (b.args) |args| {
            run.addArgs(args);
        }
        b.step(
            b.fmt("io-{s}", .{name}),
            b.fmt("Run the {s} mox_io consumer example", .{name}),
        ).dependOn(&run.step);
        check_extras.dependOn(&b.addObject(.{
            .name = b.fmt("check-io-{s}", .{name}),
            .root_module = program.root_module,
        }).step);
    }

    const io_programs = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "file", .source = "examples/io/file.zig" },
        .{ .name = "tcp", .source = "examples/io/tcp.zig" },
        .{ .name = "inbox", .source = "examples/io/inbox.zig" },
    };
    for (io_programs) |program| {
        const module = ioRootModule(b, program.source, io, target, optimize);
        module.sanitize_c = false;
        module.stack_check = false;
        module.stack_protector = false;
        module.valgrind = false;
        check_extras.dependOn(&b.addObject(.{
            .name = b.fmt("check-io-{s}", .{program.name}),
            .root_module = module,
        }).step);
        const exe = b.addExecutable(
            .{
                .name = b.fmt("mox-io-{s}", .{program.name}),
                .root_module = module,
            },
        );
        exe.bundle_compiler_rt = false;
        exe.bundle_ubsan_rt = false;
        if (target.result.os.tag == .windows) {
            exe.entry = .{ .symbol_name = "mox_io_start" };
        }
        const run = b.addRunArtifact(exe);
        run.has_side_effects = true;
        run.setCwd(io_fixtures.getDirectory());
        io_examples.dependOn(&run.step);
    }
}

fn ioRootModule(
    b: *std.Build,
    source: []const u8,
    io: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(source),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "mox_io", .module = io }},
    });
}

fn ioEmbedTool(b: *std.Build) *std.Build.Step.Compile {
    const host_io = b.createModule(.{
        .root_source_file = b.path("src/mox_io/mox_io.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const tool = b.addExecutable(.{
        .name = "mox-io-embed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/io/embed.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "mox_io", .module = host_io }},
        }),
    });
    return tool;
}

fn linkIoSystem(module: *std.Build.Module, os: std.Target.Os.Tag) void {
    switch (os) {
        .windows => {
            module.linkSystemLibrary("kernel32", .{});
            module.linkSystemLibrary("ws2_32", .{});
            module.linkSystemLibrary("ntdll", .{});
        },
        .linux, .macos, .freebsd => {
            module.link_libc = true;
            module.linkSystemLibrary("pthread", .{});
        },
        else => {},
    }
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
