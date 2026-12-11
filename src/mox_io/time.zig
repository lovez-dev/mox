//! Synchronous wall-clock and backoff helpers; neither owns a provider or threads.

const builtin = @import("builtin");

const Windows = struct {
    const FileTime = extern struct { low: u32, high: u32 };
    extern "kernel32" fn GetSystemTimeAsFileTime(*FileTime) callconv(.winapi) void;
};

/// UTC milliseconds since 1970-01-01, for human-readable diagnostics only.
pub fn wallTimeMs() i64 {
    if (comptime builtin.os.tag == .windows) {
        var time: Windows.FileTime = undefined;
        Windows.GetSystemTimeAsFileTime(&time);
        const ticks = (@as(u64, time.high) << 32) | time.low;
        return @intCast(@divFloor(@as(i128, ticks) - 116444736000000000, 10000));
    } else {
        const abi = @import("native/unix/abi.zig");
        var time: abi.Timespec = undefined;
        // CLOCK_REALTIME is 0 on all currently supported Unix targets.
        if (abi.clock_gettime(0, &time) != 0) @panic("wall clock failed");
        return @as(i64, @intCast(time.sec)) * 1000 + @divFloor(time.nsec, 1_000_000);
    }
}

/// Blocking owner-thread backoff. Interrupted Unix waits resume the remainder.
pub fn sleepMs(milliseconds: u32) void {
    if (comptime builtin.os.tag == .windows) {
        @import("native/windows/abi.zig").Sleep(milliseconds);
    } else {
        const Sleep = struct {
            const Timespec = @import("native/unix/abi.zig").Timespec;
            extern "c" fn nanosleep(*const Timespec, *Timespec) c_int;
        };
        var remaining: Sleep.Timespec = .{
            .sec = @intCast(milliseconds / 1000),
            .nsec = @intCast((milliseconds % 1000) * 1_000_000),
        };
        while (Sleep.nanosleep(&remaining, &remaining) != 0) {
            // The duration is valid, so EINTR is the only recoverable result.
            const code = @import("native/unix/pipe.zig").errno();
            if (code != 4) @panic("backoff sleep failed");
        }
    }
}

test "wall clock reports current Unix milliseconds and bounded backoff returns" {
    const std = @import("std");
    const before = wallTimeMs();
    try std.testing.expect(before > 1_700_000_000_000);
    sleepMs(1);
    try std.testing.expect(wallTimeMs() >= before);
}
