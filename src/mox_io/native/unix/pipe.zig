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
    const descriptor: c_int = @intCast(native);
    if (!reading) {
        return if (builtin.os.tag == .macos)
            writeDarwin(descriptor, output)
        else
            writeWithMaskedSignal(descriptor, output, abi.write);
    }
    while (true) {
        const count = abi.read(descriptor, input.ptr, @min(length, max_transfer));
        if (count >= 0) {
            return .{ .value = .{ .bytes = @intCast(count), .eof = count == 0 } };
        }
        const code = errno();
        if (code != 4) return .{ .failure = failure(code) };
    }
}

const max_transfer = 0x7ffff000;
const sigpipe = 13;
const sig_block = if (builtin.os.tag == .linux) 0 else 1;
const sig_setmask = if (builtin.os.tag == .linux) 2 else 3;

fn writeOnce(
    descriptor: c_int,
    output: []const u8,
    comptime write: anytype,
) errors.Outcome(Transfer) {
    while (true) {
        const count = write(descriptor, output.ptr, output.len);
        if (count >= 0) {
            return .{ .value = .{ .bytes = @intCast(count), .eof = false } };
        }
        const code = errno();
        if (code != 4) return .{ .failure = failure(code) };
    }
}

fn writeDarwin(descriptor: c_int, output: []const u8) errors.Outcome(Transfer) {
    // Darwin can send a pipe's SIGPIPE to the process, not just this worker.
    const get_nosigpipe = 74;
    const set_nosigpipe = 73;
    const previous = abi.fcntl(descriptor, get_nosigpipe);
    if (previous < 0) return .{ .failure = failure(errno()) };
    if (previous == 0 and abi.fcntl(descriptor, set_nosigpipe, @as(c_int, 1)) < 0) {
        return .{ .failure = failure(errno()) };
    }
    // Do not leave suppression enabled on descriptors also used by a child.
    defer if (previous == 0) {
        _ = abi.fcntl(descriptor, set_nosigpipe, @as(c_int, 0));
    };
    return writeOnce(descriptor, output[0..@min(output.len, max_transfer)], abi.write);
}

fn writeWithMaskedSignal(
    descriptor: c_int,
    output: []const u8,
    comptime write: anytype,
) errors.Outcome(Transfer) {
    var blocked: [128]u8 align(8) = @splat(0);
    var previous: [128]u8 align(8) = undefined;
    var pending: [128]u8 align(8) = undefined;
    if (abi.sigemptyset(&blocked) != 0 or abi.sigaddset(&blocked, sigpipe) != 0) {
        return .{ .failure = failure(errno()) };
    }
    const mask_error = abi.pthread_sigmask(sig_block, &blocked, &previous);
    if (mask_error != 0) return .{ .failure = failure(mask_error) };
    defer _ = abi.pthread_sigmask(sig_setmask, &previous, null);
    if (abi.sigpending(&pending) != 0) return .{ .failure = failure(errno()) };
    const already_pending = abi.sigismember(&pending, sigpipe) == 1;

    // Linux can raise SIGPIPE even when a large write reports positive progress.
    // A PIPE_BUF-sized write is atomic, so any generated signal accompanies EPIPE.
    const limit = if (builtin.os.tag == .linux) 4096 else max_transfer;
    const result = writeOnce(descriptor, output[0..@min(output.len, limit)], write);
    if (result == .failure and result.failure.kind == error.BrokenPipe and !already_pending) {
        // Both kernels dequeue the writing thread's signal ahead of process-wide signals.
        // Never block if there is no signal (for example when SIGPIPE is ignored).
        const no_wait: abi.Timespec = .{ .sec = 0, .nsec = 0 };
        while (abi.sigtimedwait(&blocked, null, &no_wait) < 0 and errno() == 4) {}
    }
    return result;
}

test "successful Linux pipe write preserves an unrelated pending SIGPIPE" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = @import("std").testing;
    const Stub = struct {
        fn write(_: c_int, _: [*]const u8, length: usize) isize {
            if (abi.pthread_kill(abi.pthread_self(), sigpipe) != 0) @panic("pthread_kill failed");
            return @intCast(length);
        }
    };
    var blocked: [128]u8 align(8) = @splat(0);
    var previous: [128]u8 align(8) = undefined;
    try testing.expectEqual(0, abi.sigemptyset(&blocked));
    try testing.expectEqual(0, abi.sigaddset(&blocked, sigpipe));
    try testing.expectEqual(0, abi.pthread_sigmask(sig_block, &blocked, &previous));
    defer _ = abi.pthread_sigmask(sig_setmask, &previous, null);

    const result = writeWithMaskedSignal(-1, "ok", Stub.write);
    const no_wait: abi.Timespec = .{ .sec = 0, .nsec = 0 };
    try testing.expectEqual(sigpipe, abi.sigtimedwait(&blocked, null, &no_wait));
    try testing.expectEqual(@as(usize, 2), (try result.unwrap()).bytes);
}
