//! Minimal declarations for documented Windows APIs.

const win_abi = @import("abi.zig");

pub const sync = @import("sync.zig");
pub const pipe = @import("pipe.zig");
pub const process = @import("process.zig");
pub const fs = @import("fs.zig");
pub const socket_options = @import("socket_options.zig");

pub const Handle = win_abi.Handle;
pub const invalid_handle = win_abi.invalid_handle;
pub const Bool = win_abi.Bool;
pub const VirtualAlloc = win_abi.VirtualAlloc;
pub const VirtualFree = win_abi.VirtualFree;
pub const GetSystemInfo = win_abi.GetSystemInfo;
pub const GetStdHandle = win_abi.GetStdHandle;
pub const WriteFile = win_abi.WriteFile;
pub const ExitProcess = win_abi.ExitProcess;
pub const QueryPerformanceCounter = win_abi.QueryPerformanceCounter;
pub const QueryPerformanceFrequency = win_abi.QueryPerformanceFrequency;
pub const GetCurrentThreadId = win_abi.GetCurrentThreadId;
pub const GetLastError = win_abi.GetLastError;
pub const CloseHandle = win_abi.CloseHandle;
pub const Sleep = win_abi.Sleep;
pub const SystemInfo = win_abi.SystemInfo;

pub fn pageSize() usize {
    var info: SystemInfo = undefined;
    GetSystemInfo(&info);
    return info.page_size;
}

pub fn mapPages(length: usize) ?[]u8 {
    const pointer: [*]u8 = @ptrCast(VirtualAlloc(
        null,
        length,
        0x3000,
        4,
    ) orelse return null);
    return pointer[0..length];
}

pub fn unmapPages(bytes: []u8) void {
    if (VirtualFree(bytes.ptr, 0, 0x8000) == 0) {
        @panic("VirtualFree failed");
    }
}

pub fn writeStderr(bytes: []const u8) void {
    writeHandle(0xfffffff4, bytes) catch {};
}

pub fn writeStdout(bytes: []const u8) void {
    writeStdoutAll(bytes) catch {};
}

pub fn writeStdoutAll(bytes: []const u8) error{NativeFailure}!void {
    try writeHandle(0xfffffff5, bytes);
}

fn writeHandle(stream: u32, bytes: []const u8) error{NativeFailure}!void {
    const handle = GetStdHandle(stream) orelse return error.NativeFailure;
    var offset: usize = 0;
    while (offset < bytes.len) {
        var count: u32 = 0;
        const length: u32 = @intCast(@min(bytes.len - offset, 0xffffffff));
        if (WriteFile(
            handle,
            bytes[offset..].ptr,
            length,
            &count,
            null,
        ) == 0 or count == 0) {
            return error.NativeFailure;
        }
        offset += count;
    }
}

pub fn exit(code: u8) noreturn {
    ExitProcess(code);
}

pub fn now() u64 {
    var counter: i64 = 0;
    var frequency: i64 = 0;
    if (QueryPerformanceCounter(&counter) == 0 or QueryPerformanceFrequency(&frequency) == 0) {
        @panic("performance counter unavailable");
    }
    const ticks: u64 = @intCast(counter);
    const hz: u64 = @intCast(frequency);
    return (ticks / hz) * 1_000_000_000 + (ticks % hz) * 1_000_000_000 / hz;
}

pub fn threadId() u64 {
    return GetCurrentThreadId();
}

/// Windows caches the counter frequency once per Loop.
pub const ClockState = struct {
    frequency: u64,

    pub fn init() ClockState {
        var frequency: i64 = 0;
        if (QueryPerformanceFrequency(&frequency) == 0 or frequency <= 0) {
            @panic("performance counter unavailable");
        }
        return .{ .frequency = @intCast(frequency) };
    }

    pub fn now(self: *const ClockState) u64 {
        var counter: i64 = 0;
        if (QueryPerformanceCounter(&counter) == 0) {
            @panic("performance counter unavailable");
        }
        const ticks: u64 = @intCast(counter);
        return (ticks / self.frequency) * 1_000_000_000 +
            (ticks % self.frequency) * 1_000_000_000 / self.frequency;
    }
};

pub fn cpuCount() @import("../../error.zig").Error!u32 {
    const active = win_abi.GetActiveProcessorCount(0xffff);
    if (active == 0) {
        return error.NativeFailure;
    }
    if (win_abi.GetActiveProcessorGroupCount() == 1) {
        var process_mask: usize = 0;
        var system_mask: usize = 0;
        if (win_abi.GetProcessAffinityMask(
            win_abi.GetCurrentProcess(),
            &process_mask,
            &system_mask,
        ) != 0 and process_mask != 0) {
            return @intCast(@popCount(process_mask));
        }
    }
    return active;
}

pub const resolve = @import("resolve.zig").resolve;
