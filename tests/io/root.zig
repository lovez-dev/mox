//! Real backend contracts exercised only through the public mox_io API.

const std = @import("std");
const builtin = @import("builtin");
const support = @import("support.zig");

test "explicit backend selection does not fall back" {
    var loop: support.io.Loop = undefined;
    try support.init(&loop, .{ .operations = 2, .resources = 1, .events = 1 });
    defer support.deinit(&loop);

    const selected = try loop.backendInfo();
    try std.testing.expectEqual(support.backend, selected.selected);
    try std.testing.expectEqual(null, selected.fallback);
}

comptime {
    _ = @import("network.zig");
    _ = @import("lifecycle.zig");
    _ = @import("file.zig");
    _ = @import("coordination.zig");
    _ = @import("runtime_startup.zig");
    if (builtin.os.tag == .windows) {
        _ = @import("windows_network.zig");
    } else {
        _ = @import("process.zig");
        _ = @import("pipe.zig");
    }
}
