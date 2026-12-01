//! Pthread synchronization and joinable threads for supported Unix platforms.

const abi = @import("abi.zig");
const Error = @import("../../error.zig").Error;

pub const Mutex = struct {
    // Covers Linux, Darwin and FreeBSD pthread_mutex_t storage and alignment.
    storage: [64]u8 align(8) = @splat(0),

    pub fn init(self: *Mutex) Error!void {
        self.storage = @splat(0);
        if (abi.pthread_mutex_init(&self.storage, null) != 0) {
            return error.NativeFailure;
        }
    }

    pub fn deinit(self: *Mutex) void {
        if (abi.pthread_mutex_destroy(&self.storage) != 0) {
            @panic("mutex destroy failed");
        }
    }

    pub fn lock(self: *Mutex) void {
        if (abi.pthread_mutex_lock(&self.storage) != 0) {
            @panic("mutex lock failed");
        }
    }

    pub fn unlock(self: *Mutex) void {
        if (abi.pthread_mutex_unlock(&self.storage) != 0) {
            @panic("mutex unlock failed");
        }
    }
};

pub const Condition = struct {
    storage: [64]u8 align(8) = @splat(0),

    pub fn init(self: *Condition) Error!void {
        self.storage = @splat(0);
        if (abi.pthread_cond_init(&self.storage, null) != 0) {
            return error.NativeFailure;
        }
    }

    pub fn deinit(self: *Condition) void {
        if (abi.pthread_cond_destroy(&self.storage) != 0) {
            @panic("condition destroy failed");
        }
    }

    /// Atomically releases and reacquires the mutex; recheck the predicate.
    pub fn wait(self: *Condition, mutex: *Mutex) void {
        if (abi.pthread_cond_wait(&self.storage, &mutex.storage) != 0) {
            @panic("condition wait failed");
        }
    }

    pub fn signal(self: *Condition) void {
        if (abi.pthread_cond_signal(&self.storage) != 0) {
            @panic("condition signal failed");
        }
    }

    pub fn broadcast(self: *Condition) void {
        if (abi.pthread_cond_broadcast(&self.storage) != 0) {
            @panic("condition broadcast failed");
        }
    }
};

pub const Thread = struct {
    native: usize = 0,
    callback: *const fn (*anyopaque) void = undefined,
    context: *anyopaque = undefined,
    pub const currentId = @import("system.zig").threadId;

    pub fn yield() void {
        _ = abi.sched_yield();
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
        var attributes: [64]u8 align(8) = undefined;
        if (abi.pthread_attr_init(&attributes) != 0) {
            return error.NativeFailure;
        }
        defer _ = abi.pthread_attr_destroy(&attributes);
        if (abi.pthread_attr_setstacksize(&attributes, 16 * 1024 * 1024) != 0) {
            return error.NativeFailure;
        }
        if (abi.pthread_create(&self.native, &attributes, entry, self) != 0) {
            return error.NativeFailure;
        }
    }

    pub fn join(self: *Thread) void {
        if (abi.pthread_join(self.native, null) != 0) {
            @panic("thread join failed");
        }
        self.native = 0;
    }

    fn entry(context: ?*anyopaque) callconv(.c) ?*anyopaque {
        const self: *Thread = @ptrCast(@alignCast(context.?));
        self.callback(self.context);
        return null;
    }
};
