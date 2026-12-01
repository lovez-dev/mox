//! Blocking anonymous-pipe operations. The caller owns and closes each end.

const abi = @import("abi.zig");
const protocol = @import("../../core/protocol.zig");
const errors = @import("../../error.zig");

pub const domain: errors.NativeDomain = .win32;

pub const Pair = struct { reader: usize, writer: usize };

pub const Transfer = struct { bytes: usize, eof: bool };

fn failure(code: i32) errors.Failure {
    return .{
        .kind = @import("error.zig").win32(code),
        .native = .{ .domain = domain, .code = code },
    };
}

pub fn create() errors.Outcome(Pair) {
    var reader: abi.Handle = undefined;
    var writer: abi.Handle = undefined;
    if (abi.CreatePipe(
        &reader,
        &writer,
        null,
        0,
    ) == 0) {
        return .{ .failure = failure(@bitCast(abi.GetLastError())) };
    }
    return .{ .value = .{ .reader = @intFromPtr(reader), .writer = @intFromPtr(writer) } };
}

pub fn close(native: usize) protocol.CloseResult {
    const closed = abi.CloseHandle(@ptrFromInt(native)) != 0;
    return .{ .closed = closed, .native_error = if (closed) 0 else @bitCast(abi.GetLastError()) };
}

pub fn classify(code: i32) errors.Error {
    return failure(code).kind;
}

pub fn transfer(native: usize, input: []u8, output: []const u8, reading: bool) errors.Outcome(
    Transfer,
) {
    const length = if (reading) input.len else output.len;
    if (length == 0) {
        return .{ .value = .{ .bytes = 0, .eof = false } };
    }
    var count: u32 = 0;
    const size: u32 = @intCast(@min(length, 0x7fffffff));
    const success = if (reading) abi.ReadFile(
        @ptrFromInt(native),
        input.ptr,
        size,
        &count,
        null,
    ) else abi.WriteFile(
        @ptrFromInt(native),
        output.ptr,
        size,
        &count,
        null,
    );
    if (success == 0) {
        const code: i32 = @bitCast(abi.GetLastError());
        if (reading and code == 109) {
            return .{ .value = .{ .bytes = 0, .eof = true } };
        }
        return .{ .failure = failure(code) };
    }
    return .{ .value = .{ .bytes = count, .eof = reading and count == 0 } };
}
