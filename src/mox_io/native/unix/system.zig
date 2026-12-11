//! POSIX page mapping, process output, clock and thread primitives.

const posix_abi = @import("abi.zig");
const builtin = @import("builtin");

pub const sync = @import("sync.zig");
pub const pipe = @import("pipe.zig");
pub const process = @import("process.zig");
pub const fs = @import("fs.zig");
pub const socket_options = @import("socket_options.zig");

pub const Timespec = posix_abi.Timespec;
pub const getpagesize = posix_abi.getpagesize;
pub const mmap = posix_abi.mmap;
pub const munmap = posix_abi.munmap;
pub const write = posix_abi.write;
pub const _exit = posix_abi._exit;
pub const clock_gettime = posix_abi.clock_gettime;
pub const pthread_self = posix_abi.pthread_self;

pub fn pageSize() usize {
    return @intCast(getpagesize());
}

pub fn mapPages(length: usize) ?[]u8 {
    const anonymous: c_int = if (builtin.os.tag == .linux) 0x20 else 0x1000;
    const pointer = mmap(
        null,
        length,
        3,
        2 | anonymous,
        -1,
        0,
    ) orelse return null;
    if (@intFromPtr(pointer) == ~@as(usize, 0)) {
        return null;
    }
    const bytes: [*]u8 = @ptrCast(pointer);
    return bytes[0..length];
}

pub fn unmapPages(bytes: []u8) void {
    if (munmap(bytes.ptr, bytes.len) != 0) {
        @panic("munmap failed");
    }
}

pub fn writeStderr(bytes: []const u8) void {
    writeHandle(2, bytes) catch {};
}

pub fn writeStdout(bytes: []const u8) void {
    writeStdoutAll(bytes) catch {};
}

pub fn writeStdoutAll(bytes: []const u8) error{NativeFailure}!void {
    try writeHandle(1, bytes);
}

fn writeHandle(stream: c_int, bytes: []const u8) error{NativeFailure}!void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = write(stream, bytes[offset..].ptr, bytes.len - offset);
        if (count < 0) {
            const code = (if (builtin.os.tag == .linux) posix_abi.__errno_location() else posix_abi.__error()).*;
            if (code == 4) continue; // EINTR leaves the unwritten suffix owned by this call.
            return error.NativeFailure;
        }
        if (count == 0) return error.NativeFailure;
        offset += @intCast(count);
    }
}

pub fn exit(code: u8) noreturn {
    _exit(code);
}

pub fn now() u64 {
    const monotonic: c_int = switch (builtin.os.tag) {
        .linux => 1,
        .macos => 6,
        .freebsd => 4,
        else => unreachable,
    };
    var value: Timespec = undefined;
    if (clock_gettime(monotonic, &value) != 0) {
        @panic("clock_gettime failed");
    }
    return @as(u64, @intCast(value.sec)) * 1_000_000_000 + @as(u64, @intCast(value.nsec));
}

pub fn threadId() u64 {
    return pthread_self();
}

pub const ClockState = struct {
    pub fn init() ClockState {
        return .{};
    }

    pub fn now(_: *const ClockState) u64 {
        return @This().sample();
    }

    fn sample() u64 {
        return @import("system.zig").now();
    }
};

pub fn cpuCount() @import("../../error.zig").Error!u32 {
    switch (builtin.os.tag) {
        .linux => {
            // Fixed storage supports 8192 CPU IDs on the supported 64-bit targets.
            var mask: [128]usize = @splat(0);
            if (posix_abi.sched_getaffinity(0, @sizeOf(@TypeOf(mask)), &mask) != 0) {
                return error.NativeFailure;
            }
            var result: u32 = 0;
            for (mask) |word| {
                result += @popCount(word);
            }
            return if (result == 0) error.NativeFailure else result;
        },
        .macos, .freebsd => {
            var result: u32 = 0;
            var length: usize = @sizeOf(u32);
            const name = if (builtin.os.tag == .macos) "hw.logicalcpu" else "hw.ncpu";
            if (posix_abi.sysctlbyname(
                name,
                &result,
                &length,
                null,
                0,
            ) != 0 or
                length != @sizeOf(u32) or
                result == 0)
            {
                return error.NativeFailure;
            }
            return result;
        },
        else => return error.BackendUnavailable,
    }
}

pub const resolve = @import("resolve.zig").resolve;
