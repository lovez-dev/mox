//! Native synchronization and joinable threads. Objects stay at their final address.

const abi = @import("abi.zig");
const Error = @import("../../error.zig").Error;

pub const Mutex = struct {
    storage: usize = 0,

    pub fn init(self: *Mutex) Error!void {
        self.storage = 0;
        abi.InitializeSRWLock(&self.storage);
    }

    pub fn deinit(_: *Mutex) void {}

    pub fn lock(self: *Mutex) void {
        abi.AcquireSRWLockExclusive(&self.storage);
    }

    pub fn unlock(self: *Mutex) void {
        abi.ReleaseSRWLockExclusive(&self.storage);
    }
};

pub const Condition = struct {
    storage: usize = 0,

    pub fn init(self: *Condition) Error!void {
        self.storage = 0;
        abi.InitializeConditionVariable(&self.storage);
    }

    pub fn deinit(_: *Condition) void {}

    /// Atomically releases and reacquires the mutex; recheck the predicate.
    pub fn wait(self: *Condition, mutex: *Mutex) void {
        if (abi.SleepConditionVariableSRW(
            &self.storage,
            &mutex.storage,
            0xffffffff,
            0,
        ) == 0) {
            @panic("condition wait failed");
        }
    }

    pub fn signal(self: *Condition) void {
        abi.WakeConditionVariable(&self.storage);
    }

    pub fn broadcast(self: *Condition) void {
        abi.WakeAllConditionVariable(&self.storage);
    }
};

pub const Thread = struct {
    native: usize = 0,
    callback: *const fn (*anyopaque) void = undefined,
    context: *anyopaque = undefined,
    pub const currentId = @import("system.zig").threadId;

    pub fn yield() void {
        _ = abi.SwitchToThread();
    }

    /// The descriptor and callback context must remain valid until join returns.
    pub fn start(
        self: *Thread,
        callback: *const fn (
            *anyopaque,
        ) void,
        context: *anyopaque,
    ) Error!void {
        self.* = .{ .callback = callback, .context = context };
        // Reserve a large stack lazily for deep filesystem callbacks in Debug.
        self.native = @intFromPtr(abi.CreateThread(
            null,
            16 * 1024 * 1024,
            entry,
            self,
            0x10000,
            null,
        ) orelse return error.NativeFailure);
    }

    pub fn join(self: *Thread) void {
        if (abi.WaitForSingleObject(@ptrFromInt(self.native), 0xffffffff) != 0) {
            @panic("thread join failed");
        }
        if (abi.CloseHandle(@ptrFromInt(self.native)) == 0) {
            @panic("thread handle close failed");
        }
        self.native = 0;
    }

    fn entry(context: ?*anyopaque) callconv(.winapi) u32 {
        const self: *Thread = @ptrCast(@alignCast(context.?));
        self.callback(self.context);
        return 0;
    }
};
