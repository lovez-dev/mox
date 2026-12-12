//! Windows declarations used by the HTTP adapter's synchronous helpers.

pub const Handle = *anyopaque;
pub const invalid_handle: Handle = @ptrFromInt(~@as(usize, 0));
pub const Bool = i32;

pub const SystemInfo = extern struct {
    architecture: u16,
    reserved: u16,
    page_size: u32,
    minimum_address: ?*anyopaque,
    maximum_address: ?*anyopaque,
    active_processor_mask: usize,
    processor_count: u32,
    processor_type: u32,
    allocation_granularity: u32,
    processor_level: u16,
    processor_revision: u16,
};

// ReadFile and WriteFile retain the documented pointer type, even for synchronous calls.
pub const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    event: ?Handle = null,
};

// Virtual memory, process output, clocks, and handle cleanup.
pub extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) Bool;
pub extern "kernel32" fn GetSystemInfo(*SystemInfo) callconv(.winapi) void;
pub extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?Handle;
pub extern "kernel32" fn WriteFile(
    Handle,
    [*]const u8,
    u32,
    ?*u32,
    ?*Overlapped,
) callconv(.winapi) Bool;
pub extern "kernel32" fn ExitProcess(u32) callconv(.winapi) noreturn;
pub extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) Bool;
pub extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) Bool;
pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
pub extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) Bool;
pub extern "kernel32" fn Sleep(u32) callconv(.winapi) void;

// Synchronous pipes and socket configuration; asynchronous transport belongs to io-core.
pub extern "kernel32" fn ReadFile(Handle, [*]u8, u32, ?*u32, ?*Overlapped) callconv(.winapi) Bool;
pub extern "kernel32" fn CreatePipe(*Handle, *Handle, ?*anyopaque, u32) callconv(.winapi) Bool;
pub extern "ws2_32" fn setsockopt(usize, i32, i32, ?*const anyopaque, i32) callconv(.winapi) i32;

// Threads, synchronization, and CPU discovery.
pub extern "kernel32" fn CreateThread(
    ?*anyopaque,
    usize,
    *const fn (?*anyopaque) callconv(.winapi) u32,
    ?*anyopaque,
    u32,
    ?*u32,
) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn SwitchToThread() callconv(.winapi) i32;
pub extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
pub extern "kernel32" fn InitializeSRWLock(*anyopaque) callconv(.winapi) void;
pub extern "kernel32" fn AcquireSRWLockExclusive(*anyopaque) callconv(.winapi) void;
pub extern "kernel32" fn ReleaseSRWLockExclusive(*anyopaque) callconv(.winapi) void;
pub extern "kernel32" fn InitializeConditionVariable(*anyopaque) callconv(.winapi) void;
pub extern "kernel32" fn SleepConditionVariableSRW(
    *anyopaque,
    *anyopaque,
    u32,
    u32,
) callconv(.winapi) i32;
pub extern "kernel32" fn WakeConditionVariable(*anyopaque) callconv(.winapi) void;
pub extern "kernel32" fn WakeAllConditionVariable(*anyopaque) callconv(.winapi) void;
pub extern "kernel32" fn GetActiveProcessorCount(u16) callconv(.winapi) u32;
pub extern "kernel32" fn GetActiveProcessorGroupCount() callconv(.winapi) u16;
pub extern "kernel32" fn GetProcessAffinityMask(*anyopaque, *usize, *usize) callconv(.winapi) i32;
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;

comptime {
    const wide = @sizeOf(usize) == 8;
    if (@sizeOf(Overlapped) != (if (wide) @as(usize, 32) else 20) or
        @offsetOf(Overlapped, "event") != (if (wide) @as(usize, 24) else 16))
    {
        @compileError("Windows OVERLAPPED ABI layout mismatch");
    }
}
