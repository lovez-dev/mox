//! Windows process handles, CRT command quoting and selective inheritance.

const w = @import("abi.zig");

const Win = w;
const StartupEx = w.StartupEx;
const ProcessInfo = w.ProcessInfo;
const errors = @import("../../error.zig");
const Options = @import("../../core/process_types.zig").Options;
const Termination = @import("../../core/process_types.zig").Termination;
const Pipe = @import("../../core/pipe.zig");

const Error = errors.Error;
const native_error = @import("../error_mapping.zig");

pub const domain: errors.NativeDomain = .win32;

fn failed(code: i32) errors.Failure {
    return native_error.classify(.{ .domain = domain, .code = code });
}

fn captureError(code: *i32) Error {
    code.* = @bitCast(w.GetLastError());
    return error.NativeFailure;
}

pub fn spawn(options: Options) errors.Outcome(usize) {
    var code: i32 = 0;
    const value = spawnImpl(options, &code) catch |err| return .{ .failure = native_error.capture(
        code,
        err,
        domain,
    ) };
    return .{ .value = value };
}

fn spawnImpl(options: Options, failure_code: *i32) Error!usize {
    var command: [32768]u8 = undefined;
    var used: usize = 0;
    for (options.argv, 0..) |arg, index| {
        if (index != 0) {
            try append(&command, &used, ' ');
        }
        try append(&command, &used, '"');
        var slashes: usize = 0;
        for (arg) |byte| {
            if (byte == '\\') {
                slashes += 1;
                continue;
            }
            for (0..(if (byte == '"') slashes * 2 + 1 else slashes)) |_| {
                try append(&command, &used, '\\');
            }
            slashes = 0;
            try append(&command, &used, byte);
        }
        for (0..slashes * 2) |_| {
            try append(&command, &used, '\\');
        }
        try append(&command, &used, '"');
    }
    var wide_command: [32768]u16 = undefined;
    const wide = try @import("../../core/path.zig").utf16(
        options.windows_command_line orelse command[0..used],
        &wide_command,
    );
    var wide_cwd: [32768]u16 = undefined;
    const cwd: ?[*:0]const u16 = if (options.cwd) |value|
        (try @import("../../core/path.zig").utf16(value, &wide_cwd)).ptr
    else
        null;
    var duplicates: [3]w.Handle = undefined;
    var count: usize = 0;
    defer for (duplicates[0..count]) |handle| {
        _ = w.CloseHandle(handle);
    };
    var standard: [3]?w.Handle = @splat(null);
    const ends = [_]?*Pipe.End{ options.stdin, options.stdout, options.stderr };
    for (ends, 0..) |end, index| {
        const original: ?w.Handle = if (end) |value|
            @ptrFromInt(value.native)
        else
            w.GetStdHandle(@as(u32, 0xfffffff6) - @as(u32, @intCast(index)));
        if (original == null or original == w.invalid_handle) {
            continue;
        }
        if (Win.DuplicateHandle(
            Win.GetCurrentProcess(),
            original.?,
            Win.GetCurrentProcess(),
            &duplicates[count],
            0,
            1,
            2,
        ) == 0) {
            return captureError(failure_code);
        }
        standard[index] = duplicates[count];
        count += 1;
    }
    var attributes: [512]u8 align(16) = undefined;
    var startup: StartupEx = .{ .startup = .{
        .size = @sizeOf(StartupEx),
        .flags = 0x100,
        .input = standard[0],
        .output = standard[1],
        .err = standard[2],
    } };
    var attribute_size: usize = 0;
    if (count != 0) {
        _ = Win.InitializeProcThreadAttributeList(
            null,
            1,
            0,
            &attribute_size,
        );
        if (attribute_size > attributes.len) {
            return error.Capacity;
        }
        if (Win.InitializeProcThreadAttributeList(&attributes, 1, 0, &attribute_size) == 0) {
            return captureError(failure_code);
        }
        startup.attributes = &attributes;
    }
    defer if (startup.attributes) |list| {
        Win.DeleteProcThreadAttributeList(list);
    };
    if (startup.attributes) |list| {
        if (Win.UpdateProcThreadAttribute(
            list,
            0,
            0x20002,
            @ptrCast(&duplicates),
            count * @sizeOf(w.Handle),
            null,
            null,
        ) == 0) {
            return captureError(failure_code);
        }
    }
    var info: ProcessInfo = undefined;
    if (Win.CreateProcessW(
        null,
        wide.ptr,
        null,
        null,
        @intFromBool(count != 0),
        0x80000,
        null,
        cwd,
        &startup.startup,
        &info,
    ) == 0) {
        failure_code.* = @bitCast(w.GetLastError());
        return captureError(failure_code);
    }
    _ = w.CloseHandle(info.thread);
    return @intFromPtr(info.process);
}

fn append(output: []u8, used: *usize, byte: u8) Error!void {
    if (used.* == output.len) {
        return error.Capacity;
    }
    output[used.*] = byte;
    used.* += 1;
}

pub fn poll(native: usize) errors.Outcome(?Termination) {
    const state = w.WaitForSingleObject(@ptrFromInt(native), 0);
    if (state == 258) {
        return .{ .value = null };
    }
    if (state != 0) {
        return .{ .failure = failed(@bitCast(w.GetLastError())) };
    }
    var code: u32 = 0;
    if (w.GetExitCodeProcess(@ptrFromInt(native), &code) == 0) {
        return .{ .failure = failed(@bitCast(w.GetLastError())) };
    }
    return .{ .value = .{ .exited = code } };
}

pub fn pause() void {
    w.Sleep(1);
}

pub fn kill(native: usize) errors.Outcome(void) {
    if (w.TerminateProcess(@ptrFromInt(native), 137) == 0) {
        return .{ .failure = failed(@bitCast(w.GetLastError())) };
    }
    return .{ .value = {} };
}

pub fn close(native: usize) errors.Outcome(void) {
    if (w.CloseHandle(@ptrFromInt(native)) == 0) {
        return .{ .failure = failed(@bitCast(w.GetLastError())) };
    }
    return .{ .value = {} };
}
