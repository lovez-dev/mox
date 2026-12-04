//! Cross-platform public facade for the bounded native TCP loop.
//!
//! Linux uses epoll; Windows uses IOCP. Other targets retain the API and return
//! Unsupported until their socket loop is integrated. The backends share the
//! operation and handle-lifetime contract but expose platform-specific errors.

const builtin = @import("builtin");
const windows = @import("windows_loop.zig");
const selected = if (builtin.os.tag == .windows) windows else @import("native_linux.zig");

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
    try std.testing.expect(is_supported == (builtin.os.tag == .linux or builtin.os.tag == .windows));
}
