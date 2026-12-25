//! Cross-platform public facade for the bounded native TCP loop.
//!
//! Linux uses io_uring, Windows uses IOCP, and supported BSD targets use kqueue.
//! The backends share operation and handle lifetimes and active-connect APIs,
//! but expose platform-specific errors. Other targets return Unsupported.

const builtin = @import("builtin");
const bsd = @import("native_bsd.zig");
const selected = switch (builtin.os.tag) {
    .windows => @import("windows_loop.zig"),
    .linux => @import("native_uring.zig"),
    else => bsd,
};

pub const is_supported = selected.is_supported;
pub const Address = selected.Address;
pub const ListenOptions = selected.ListenOptions;
pub const Socket = selected.Socket;
pub const Listener = selected.Listener;
pub const Stream = selected.Stream;
pub const ReadResult = selected.ReadResult;
pub const Result = selected.Result;
pub const OperationId = selected.OperationId;
pub const Completion = selected.Completion;
/// event_batch limits native events per drive, not socket or operation capacity.
/// All supported targets accept 1 through maxInt(i32) and default to 128.
pub const Options = selected.Options;
pub const Error = selected.Error;
pub const InitError = selected.InitError;
pub const Loop = selected.Loop;

test "native facade exports the selected platform loop types" {
    const std = @import("std");
    try std.testing.expect(Loop == selected.Loop);
    try std.testing.expect(Address == selected.Address);
    try std.testing.expect(is_supported == (builtin.os.tag == .linux or
        builtin.os.tag == .windows or bsd.is_supported));
}

test "native event batch has portable defaults and bounds independent of socket capacity" {
    const std = @import("std");
    if (!is_supported) return error.SkipZigTest;
    const limit = std.math.maxInt(i32);
    try std.testing.expectEqual(128, (Options{}).event_batch);
    for ([_]usize{ 0, limit + 1 }) |batch| {
        try std.testing.expectError(error.InvalidOptions, Loop.init(.failing, .{
            .event_batch = batch,
        }));
    }
    for ([_]usize{ 1, 128, limit }) |batch| {
        var loop = try Loop.init(std.testing.allocator, .{
            .max_sockets = 2,
            .max_operations = 2,
            .event_batch = batch,
        });
        defer loop.deinit() catch unreachable;
        try std.testing.expectEqual(0, try loop.runOnce(0));
    }
}
