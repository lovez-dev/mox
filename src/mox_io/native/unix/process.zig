//! Unix spawn actions, inherited environment, waitpid and explicit SIGKILL.

const builtin = @import("builtin");
const posix_abi = @import("abi.zig");
const errors = @import("../../error.zig");
const Options = @import("../../core/process_types.zig").Options;
const Termination = @import("../../core/process_types.zig").Termination;
const Pipe = @import("../../core/pipe.zig");

const Error = errors.Error;
const native_error = @import("../error_mapping.zig");

pub const domain = @import("pipe.zig").domain;
pub const no_child_errno = @intFromEnum(@import("std").posix.E.CHILD);

fn failed(code: i32) errors.Failure {
    return native_error.classify(.{ .domain = domain, .code = code });
}

pub fn spawn(options: Options) errors.Outcome(usize) {
    if (options.windows_command_line != null) {
        return .{ .failure = .{ .kind = error.InvalidOptions } };
    }
    var code: i32 = 0;
    const value = spawnImpl(options, &code) catch |err| return .{ .failure = native_error.capture(
        code,
        err,
        domain,
    ) };
    return .{ .value = value };
}

fn spawnImpl(options: Options, failure_code: *i32) Error!usize {
    const gate = @import("../../core/spawn_gate.zig");

    gate.lock();
    defer gate.unlock();
    // Opaque platform objects are initialized/destroyed by libc, never copied.
    var actions: [256]u8 align(16) = undefined;
    var code = posix_abi.posix_spawn_file_actions_init(&actions);
    if (code != 0) {
        failure_code.* = code;
        return error.NativeFailure;
    }
    defer _ = posix_abi.posix_spawn_file_actions_destroy(&actions);
    const ends = [_]?*Pipe.End{ options.stdin, options.stdout, options.stderr };
    for (ends, 0..) |end, index| {
        if (end) |value| {
            // Duplicating stdio descriptors would make redirection order ambiguous.
            if (value.native < 3) {
                return error.InvalidResource;
            }
            code = posix_abi.posix_spawn_file_actions_adddup2(
                &actions,
                @intCast(value.native),
                @intCast(index),
            );
            if (code != 0) {
                failure_code.* = code;
                return error.NativeFailure;
            }
        }
    }
    if (options.cwd) |cwd| {
        code = posix_abi.posix_spawn_file_actions_addchdir_np(&actions, cwd.ptr);
        if (code != 0) {
            failure_code.* = code;
            return error.NativeFailure;
        }
    }
    var arguments: [128:null]?[*:0]const u8 = @splat(null);
    for (options.argv, 0..) |arg, index| {
        arguments[index] = arg.ptr;
    }
    var pid: c_int = 0;
    const environment = if (builtin.os.tag == .macos)
        posix_abi._NSGetEnviron().*
    else
        posix_abi.environ;
    code = posix_abi.posix_spawnp(
        &pid,
        options.argv[0].ptr,
        &actions,
        null,
        arguments[0..options.argv.len :null].ptr,
        environment,
    );
    if (code != 0) {
        failure_code.* = code;
        return error.NativeFailure;
    }
    return @intCast(pid);
}

pub fn poll(native: usize) errors.Outcome(?Termination) {
    var status: c_int = 0;
    const pid = posix_abi.waitpid(@intCast(native), &status, 1);
    if (pid == 0) {
        return .{ .value = null };
    }
    if (pid < 0) {
        const code = @import("pipe.zig").errno();
        if (code == 4) {
            return .{ .value = null };
        }
        return .{ .failure = failed(code) };
    }

    const termination: Termination = if (status & 0x7f == 0)
        .{ .exited = @intCast((status >> 8) & 0xff) }
    else
        .{ .signal = @intCast(status & 0x7f) };
    return .{ .value = termination };
}

pub fn pause() void {
    const delay: @import("system.zig").Timespec = .{ .sec = 0, .nsec = 1_000_000 };
    _ = posix_abi.nanosleep(&delay, null);
}

pub fn kill(native: usize) errors.Outcome(void) {
    if (posix_abi.kill(@intCast(native), 9) != 0) {
        return .{ .failure = failed(@import("pipe.zig").errno()) };
    }
    return .{ .value = {} };
}

pub fn close(_: usize) errors.Outcome(void) {
    return .{ .value = {} };
}
