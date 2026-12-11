//! Explicit monotonic time for native operation deadlines.
//!
//! Values are absolute nanoseconds in an arbitrary monotonic epoch. A custom clock
//! must use that same epoch for every read and remain alive through runtime deinit.

const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{ ClockUnavailable, ClockOverflow, ClockRegression };

pub const Clock = struct {
    context: ?*anyopaque = null,
    read: *const fn (?*anyopaque) Error!u64 = systemNow,

    pub fn now(self: Clock) Error!u64 {
        return self.read(self.context);
    }
};

fn systemNow(_: ?*anyopaque) Error!u64 {
    const nanoseconds: u128 = switch (builtin.os.tag) {
        .windows => windows: {
            const windows = std.os.windows;
            var frequency: windows.LARGE_INTEGER = undefined;
            var counter: windows.LARGE_INTEGER = undefined;
            if (!windows.ntdll.RtlQueryPerformanceFrequency(&frequency).toBool() or
                !windows.ntdll.RtlQueryPerformanceCounter(&counter).toBool() or
                frequency <= 0 or counter < 0)
            {
                return error.ClockUnavailable;
            }
            break :windows @as(u128, @intCast(counter)) * std.time.ns_per_s /
                @as(u128, @intCast(frequency));
        },
        .linux => linux: {
            const abi = @import("backends/linux_abi.zig");
            while (true) {
                break :linux abi.monotonicNs() catch |err| switch (err) {
                    error.Interrupted => continue,
                    else => return error.ClockUnavailable,
                };
            }
        },
        .macos,
        .ios,
        .tvos,
        .watchos,
        .visionos,
        .maccatalyst,
        .freebsd,
        .openbsd,
        .netbsd,
        .dragonfly,
        => bsd: {
            const abi = @import("backends/bsd_abi.zig");
            var time: abi.timespec = undefined;
            if (abi.clockGettime(abi.CLOCK_MONOTONIC, &time) != 0 or
                time.sec < 0 or time.nsec < 0 or time.nsec >= std.time.ns_per_s)
            {
                return error.ClockUnavailable;
            }
            break :bsd @as(u128, @intCast(time.sec)) * std.time.ns_per_s +
                @as(u128, @intCast(time.nsec));
        },
        else => return error.ClockUnavailable,
    };
    return std.math.cast(u64, nanoseconds) orelse error.ClockOverflow;
}

test "system clock reads do not go backwards" {
    const supported = switch (builtin.os.tag) {
        .windows, .linux, .macos, .freebsd, .openbsd, .dragonfly => true,
        else => false,
    };
    if (!supported) return error.SkipZigTest;
    const clock: Clock = .{};
    const first = try clock.now();
    try std.testing.expect(try clock.now() >= first);
}

test "custom clocks receive their explicit context" {
    const Fake = struct {
        fn read(context: ?*anyopaque) Error!u64 {
            const value: *u64 = @ptrCast(@alignCast(context.?));
            return value.*;
        }
    };
    var value: u64 = 42;
    const clock: Clock = .{ .context = &value, .read = Fake.read };
    try std.testing.expectEqual(@as(u64, 42), try clock.now());
    value = 43;
    try std.testing.expectEqual(@as(u64, 43), try clock.now());
}
