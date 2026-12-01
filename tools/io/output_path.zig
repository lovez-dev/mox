//! Resolve output destinations without creating paths in the asset tree.

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const path = std.fs.path;

pub const Kind = enum { image, module };

/// Returns an owned absolute path for writing, checking both lexical and actual locations.
/// `source` must be the directory opened from `input` relative to `cwd`.
pub fn resolve(
    allocator: Allocator,
    cwd: std.fs.Dir,
    source: std.fs.Dir,
    input: []const u8,
    output: []const u8,
    kind: Kind,
) ![]u8 {
    if (output.len == 0) {
        return error.InvalidArguments;
    }

    const cwd_path = try cwd.realpathAlloc(allocator, ".");
    defer allocator.free(cwd_path);
    const lexical_input = try path.resolve(allocator, &.{ cwd_path, input });
    defer allocator.free(lexical_input);
    const lexical_output = try path.resolve(allocator, &.{ cwd_path, output });
    defer allocator.free(lexical_output);
    try checkOutside(allocator, lexical_input, lexical_output);

    const actual_input = try source.realpathAlloc(allocator, ".");
    defer allocator.free(actual_input);
    // Preserve POSIX traversal of `..` after a symlink. Windows normalizes DOS paths first.
    const requested = if (builtin.os.tag == .windows) lexical_output else output;
    const directory = switch (kind) {
        .image => path.dirname(requested) orelse ".",
        .module => requested,
    };
    const actual_directory = try resolveDirectory(allocator, cwd, directory);
    const actual_output = switch (kind) {
        .image => blk: {
            defer allocator.free(actual_directory);
            // Atomic replacement does not follow a symlink at the final file name.
            break :blk try path.join(allocator, &.{ actual_directory, path.basename(requested) });
        },
        .module => actual_directory,
    };
    errdefer allocator.free(actual_output);
    try checkOutside(allocator, actual_input, actual_output);
    return actual_output;
}

fn checkOutside(allocator: Allocator, input: []const u8, output: []const u8) !void {
    const relative = try path.relative(allocator, input, output);
    defer allocator.free(relative);
    const outside = std.mem.eql(u8, relative, "..") or
        std.mem.startsWith(u8, relative, ".." ++ path.sep_str) or path.isAbsolute(relative);
    if (!outside) {
        return error.OutputInsideInput;
    }
}

fn resolveDirectory(allocator: Allocator, cwd: std.fs.Dir, directory: []const u8) ![]u8 {
    if (try realpathIfExists(allocator, cwd, directory)) |existing| {
        return existing;
    }

    // A missing destination can still have a symlink in one of its existing parents.
    var parts = try path.componentIterator(directory);
    var resolved = try cwd.realpathAlloc(allocator, parts.root() orelse ".");
    errdefer allocator.free(resolved);
    while (parts.next()) |part| {
        const candidate = try path.resolve(allocator, &.{ resolved, part.name });
        errdefer allocator.free(candidate);
        const existing = try realpathIfExists(allocator, cwd, candidate);
        allocator.free(resolved);
        if (existing) |canonical| {
            allocator.free(candidate);
            resolved = canonical;
        } else {
            resolved = candidate;
        }
    }
    return resolved;
}

fn realpathIfExists(allocator: Allocator, cwd: std.fs.Dir, name: []const u8) !?[]u8 {
    return cwd.realpathAlloc(allocator, name) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

test "rejects image output through a directory symlink into input" {
    if (builtin.os.tag == .windows) {
        // Creating directory symlinks can require extra privileges on Windows.
        return error.SkipZigTest;
    }
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var input = try temp.dir.makeOpenPath("input/nested", .{});
    defer input.close();
    try temp.dir.symLink("input/nested", "alias", .{ .is_directory = true });

    try std.testing.expectError(error.OutputInsideInput, resolve(
        std.testing.allocator,
        temp.dir,
        input,
        "input/nested",
        "alias/image.lzfs",
        .image,
    ));
}

test "rejects module output at an alias of an input directory" {
    if (builtin.os.tag == .windows) {
        return error.SkipZigTest;
    }
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var input = try temp.dir.makeOpenPath("input", .{});
    defer input.close();
    try input.makeDir("nested");
    try temp.dir.symLink("input/nested", "alias", .{ .is_directory = true });

    try std.testing.expectError(error.OutputInsideInput, resolve(
        std.testing.allocator,
        temp.dir,
        input,
        "input",
        "alias",
        .module,
    ));
}

test "rejects a missing module path reached by traversing dot-dot after a symlink" {
    if (builtin.os.tag == .windows) {
        // Windows resolves dot-dot before following the symlink.
        return error.SkipZigTest;
    }
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var input = try temp.dir.makeOpenPath("input", .{});
    defer input.close();
    try input.makeDir("nested");
    try temp.dir.symLink("input/nested", "alias", .{ .is_directory = true });

    try std.testing.expectError(error.OutputInsideInput, resolve(
        std.testing.allocator,
        temp.dir,
        input,
        "input",
        "alias/../missing/module",
        .module,
    ));
    try std.testing.expectError(error.FileNotFound, input.access("missing", .{}));
}

test "allows missing output parents in a sibling with a common name prefix" {
    const allocator = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var input = try temp.dir.makeOpenPath("input", .{});
    defer input.close();
    const temp_path = try temp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(temp_path);
    const expected = try path.resolve(allocator, &.{ temp_path, "input-output/nested/image.lzfs" });
    defer allocator.free(expected);

    const output = try resolve(
        allocator,
        temp.dir,
        input,
        "input",
        "input-output/nested/image.lzfs",
        .image,
    );
    defer allocator.free(output);

    try std.testing.expectEqualStrings(expected, output);
    try std.testing.expectError(error.FileNotFound, temp.dir.access("input-output", .{}));
}
