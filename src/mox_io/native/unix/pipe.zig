//! Unix anonymous pipes with CLOEXEC and per-write SIGPIPE suppression.

const builtin = @import("builtin");
const abi = @import("abi.zig");
const errors = @import("../../error.zig");
const protocol = @import("../../core/protocol.zig");

pub const domain: errors.NativeDomain = switch (builtin.os.tag) {
    .linux => .linux_errno,
    .macos => .darwin_errno,
    .freebsd => .freebsd_errno,
    else => unreachable,
};

pub const Pair = struct { reader: usize, writer: usize };

pub const Transfer = struct { bytes: usize, eof: bool };

pub fn errno() i32 {
    return (if (builtin.os.tag == .linux) abi.__errno_location() else abi.__error()).*;
}

fn failure(code: i32) errors.Failure {
    return @import("../error_mapping.zig").classify(.{ .domain = domain, .code = code });
}

pub fn classify(code: i32) errors.Error {
    return failure(code).kind;
}

fn closeFailed(fds: [2]c_int, diagnostic: errors.Failure) errors.Outcome(Pair) {
    _ = abi.close(fds[0]);
    _ = abi.close(fds[1]);
    return .{ .failure = diagnostic };
}

pub fn create() errors.Outcome(Pair) {
    const gate = @import("../../core/spawn_gate.zig");
    gate.lock();
    defer gate.unlock();
    var fds: [2]c_int = undefined;
    if (builtin.os.tag == .linux or builtin.os.tag == .freebsd) {
        if (abi.pipe2(
            &fds,
            if (builtin.os.tag == .linux) 0x80000 else 0x100000,
        ) != 0) {
            return .{ .failure = failure(errno()) };
        }
    } else {
        if (abi.pipe(&fds) != 0) {
            return .{ .failure = failure(errno()) };
        }
        if (abi.fcntl(fds[0], 2, @as(c_int, 1)) < 0 or abi.fcntl(fds[1], 2, @as(c_int, 1)) < 0) {
            return closeFailed(fds, failure(errno()));
        }
    }
    // Keep stdio slots free for child redirection, even without parent stdio.
    for (&fds) |*fd| {
        if (fd.* < 3) {
            const duplicate = abi.fcntl(fd.*, 0, @as(c_int, 3));
            if (duplicate < 0) {
                return closeFailed(fds, failure(errno()));
            }
            if (abi.fcntl(duplicate, 2, @as(c_int, 1)) < 0) {
                const diagnostic = failure(errno());
                _ = abi.close(duplicate);
                return closeFailed(fds, diagnostic);
            }
            _ = abi.close(fd.*);
            fd.* = duplicate;
        }
    }
    return .{ .value = .{ .reader = @intCast(fds[0]), .writer = @intCast(fds[1]) } };
}

pub fn close(native: usize) protocol.CloseResult {
    const code = abi.close(@intCast(native));
    return .{
        .closed = code == 0 or builtin.os.tag == .linux,
        .native_error = if (code == 0) 0 else errno(),
    };
}

pub fn transfer(native: usize, input: []u8, output: []const u8, reading: bool) errors.Outcome(
    Transfer,
) {
    const length = if (reading) input.len else output.len;
    if (length == 0) {
        return .{ .value = .{ .bytes = 0, .eof = false } };
    }
    var blocked: [128]u8 align(8) = @splat(0);
    var previous: [128]u8 align(8) = undefined;
    var pending: [128]u8 align(8) = undefined;
    var already_pending = false;
    if (!reading) {
        if (abi.sigemptyset(&blocked) != 0 or abi.sigaddset(&blocked, 13) != 0) {
            return .{ .failure = failure(errno()) };
        }
        const code = abi.pthread_sigmask(
            if (builtin.os.tag == .linux) 0 else 1,
            &blocked,
            &previous,
        );
        if (code != 0) {
            return .{ .failure = failure(code) };
        }
        if (abi.sigpending(&pending) != 0) {
            const diagnostic = failure(errno());
            _ = abi.pthread_sigmask(if (builtin.os.tag == .linux) 2 else 3, &previous, null);
            return .{ .failure = diagnostic };
        }
        already_pending = abi.sigismember(&pending, 13) == 1;
    }
    defer if (!reading) {
        if (!already_pending and abi.sigpending(&pending) == 0 and
            abi.sigismember(&pending, 13) == 1)
        {
            var signal: c_int = 0;
            _ = abi.sigwait(&blocked, &signal);
        }
        _ = abi.pthread_sigmask(if (builtin.os.tag == .linux) 2 else 3, &previous, null);
    };
    while (true) {
        const count = if (reading) abi.read(
            @intCast(native),
            input.ptr,
            @min(length, 0x7ffff000),
        ) else abi.write(@intCast(native), output.ptr, @min(length, 0x7ffff000));
        if (count >= 0) {
            return .{ .value = .{ .bytes = @intCast(count), .eof = reading and count == 0 } };
        }
        const code = errno();
        if (code != 4) {
            return .{ .failure = failure(code) };
        }
    }
}
