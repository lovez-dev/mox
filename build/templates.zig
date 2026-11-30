//! Discover source templates and attach immutable inputs to the build graph.

const std = @import("std");

pub const Entry = struct { path: []const u8, model: []const u8 };

pub const Options = struct {
    directory: std.Build.LazyPath,
    models: *std.Build.Module,
    mox: *std.Build.Module,
    entries: []const Entry,
};

pub fn add(b: *std.Build, options: Options) *std.Build.Module {
    return generate(b, options) catch |err| std.process.fatal(
        "cannot compile templates from {}: {}",
        .{ options.directory, err },
    );
}

fn generate(b: *std.Build, options: Options) !*std.Build.Module {
    const gpa = b.allocator;
    if (options.directory == .generated) {
        return error.GeneratedTemplateDirectoriesUnsupported;
    }
    var root = try std.fs.cwd().openDir(
        options.directory.getPath(b),
        .{ .iterate = true, .no_follow = true },
    );
    defer root.close();
    const files = b.addWriteFiles();
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    var count: usize = 0;
    try discover(b, &files.step, options.directory, root, "", &paths, &count, 0);
    std.mem.sort(
        []const u8,
        paths.items,
        {},
        struct {
            fn less(_: void, a: []const u8, c: []const u8) bool {
                return std.mem.lessThan(u8, a, c);
            }
        }.less,
    );
    var text: std.ArrayListUnmanaged(u8) = .empty;
    try text.appendSlice(
        gpa,
        "const t = @import(\"mox\").template;\nconst models = @import(\"models\");\nconst Views = t.Bundle(&.{\n",
    );
    for (paths.items) |path| {
        const copied = b.fmt("views/{s}", .{path});
        _ = files.addCopyFile(options.directory.path(b, path), copied);
        try text.appendSlice(
            gpa,
            try std.fmt.allocPrint(
                gpa,
                ".{{ .path = \"{}\", .text = @embedFile(\"{}\") }},\n",
                .{ std.zig.fmtEscapes(path), std.zig.fmtEscapes(copied) },
            ),
        );
    }
    try text.appendSlice(gpa, "}, &.{\n");
    if (options.entries.len > 1024) {
        return error.TooManyEntries;
    }
    for (options.entries) |entry| {
        try text.appendSlice(
            gpa,
            try std.fmt.allocPrint(
                gpa,
                ".{{ .path = \"{}\", .Model = @field(models, \"{}\") }},\n",
                .{ std.zig.fmtEscapes(entry.path), std.zig.fmtEscapes(entry.model) },
            ),
        );
    }
    try text.appendSlice(gpa, "});\ncomptime { _ = Views; }\npub const get = Views.get;\n");
    const module = b.createModule(.{ .root_source_file = files.add("views.zig", text.items) });
    module.addImport("mox", options.mox);
    module.addImport("models", options.models);
    return module;
}

fn discover(
    b: *std.Build,
    step: *std.Build.Step,
    directory: std.Build.LazyPath,
    dir: std.fs.Dir,
    prefix: []const u8,
    paths: *std.ArrayListUnmanaged([]const u8),
    count: *usize,
    depth: usize,
) !void {
    if (depth > 32) {
        return error.DirectoryDepthExceeded;
    }
    _ = try step.addDirectoryWatchInput(
        if (prefix.len == 0) directory else directory.path(b, prefix),
    );
    var iterator = dir.iterate();
    while (try iterator.next()) |item| {
        count.* += 1;
        if (count.* > 4096) {
            return error.TooManyDirectoryEntries;
        }
        const kind = if (item.kind == .unknown)
            (try @import("../tools/io/files.zig").stat(dir, item.name)).kind
        else
            item.kind;
        const path = if (prefix.len == 0) b.dupe(item.name) else b.fmt(
            "{s}/{s}",
            .{ prefix, item.name },
        );
        if (std.mem.indexOfAny(u8, item.name, "\\:\x00\r\n") != null) {
            return error.InvalidTemplatePath;
        }
        switch (kind) {
            .directory => {
                var child = try dir.openDir(item.name, .{ .iterate = true, .no_follow = true });
                defer child.close();
                try discover(b, step, directory, child, path, paths, count, depth + 1);
            },
            .file => {
                if (std.mem.endsWith(u8, item.name, ".html")) {
                    if (paths.items.len == 1024) {
                        return error.TooManyTemplates;
                    }
                    try paths.append(b.allocator, path);
                }
            },
            else => return error.TemplateFilesystemLinksUnsupported,
        }
    }
}
