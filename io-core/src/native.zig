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
