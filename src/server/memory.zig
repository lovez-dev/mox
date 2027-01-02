//! Synchronized allocation budget shared by connection buffers and request arenas.

const std = @import("std");

pub const Budget = struct {
    backing: std.mem.Allocator,
    limit: usize,
    used: usize = 0,
    // Only a retention hint; admission and backing allocation stay serialized by locked.
    published_used: std.atomic.Value(usize) = .init(0),
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(self: *Budget) void {
        while (self.locked.swap(true, .acquire)) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Budget) void {
        self.locked.store(false, .release);
    }

    pub fn allocator(self: *Budget) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    /// Keep room for live work instead of retaining idle request storage.
    /// A fresh usage snapshot can race an in-flight allocation; the hard limit is checked
    /// under the allocation lock regardless of this retention decision.
    pub fn isUnderPressure(self: *Budget) bool {
        if (self.limit == 0) {
            return false;
        }
        return self.published_used.load(.acquire) >= self.limit - self.limit / 4;
    }

    fn fits(self: *Budget, amount: usize) bool {
        return amount <= std.math.maxInt(usize) - self.used and
            (self.limit == 0 or amount <= self.limit -| self.used);
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        self.lock();
        defer self.unlock();
        if (!self.fits(len)) {
            return null;
        }
        const bytes = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.used += len;
        self.published_used.store(self.used, .release);
        return bytes;
    }

    fn resize(
        ptr: *anyopaque,
        bytes: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) bool {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        self.lock();
        defer self.unlock();
        if (len > bytes.len and !self.fits(len - bytes.len)) {
            return false;
        }
        if (!self.backing.rawResize(bytes, alignment, len, ra)) {
            return false;
        }
        self.used = self.used - bytes.len + len;
        self.published_used.store(self.used, .release);
        return true;
    }

    fn remap(
        ptr: *anyopaque,
        bytes: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        self.lock();
        defer self.unlock();
        if (len > bytes.len and !self.fits(len - bytes.len)) {
            return null;
        }
        const result = self.backing.rawRemap(bytes, alignment, len, ra) orelse return null;
        self.used = self.used - bytes.len + len;
        self.published_used.store(self.used, .release);
        return result;
    }

    fn free(ptr: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        self.lock();
        defer self.unlock();
        self.backing.rawFree(bytes, alignment, ra);
        self.used -= bytes.len;
        self.published_used.store(self.used, .release);
    }
};

/// Called only after response I/O and request cleanup finish on the loop thread.
/// A failed consolidation may leave a larger arena, so release it on failure.
pub fn resetRequestArena(
    arena: *std.heap.ArenaAllocator,
    budget: *Budget,
    retain_bytes: usize,
) void {
    if (retain_bytes == 0 or budget.isUnderPressure()) {
        _ = arena.reset(.free_all);
    } else if (!arena.reset(.{ .retain_with_limit = retain_bytes })) {
        _ = arena.reset(.free_all);
    }
}

test "request arena reuses bounded storage charged through connection retirement" {
    var tracking = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var budget: Budget = .{ .backing = tracking.allocator(), .limit = 16 * 1024 };
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    const first = try arena.allocator().alloc(u8, 128);
    @memset(first, 0xa5);
    resetRequestArena(&arena, &budget, 1024);
    try std.testing.expect(arena.queryCapacity() > 0 and arena.queryCapacity() <= 1024);
    try std.testing.expect(budget.used > 0);
    const before = tracking.allocations;
    _ = try arena.allocator().alloc(u8, 128);
    try std.testing.expectEqual(before, tracking.allocations);
    resetRequestArena(&arena, &budget, 1024);
    arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), budget.used);
    try std.testing.expectEqual(tracking.allocated_bytes, tracking.freed_bytes);
}

test "request arena frees oversized requests and honors disabled retention" {
    var budget: Budget = .{ .backing = std.testing.allocator, .limit = 0 };
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    _ = try arena.allocator().alloc(u8, 32 * 1024);
    resetRequestArena(&arena, &budget, 1024);
    try std.testing.expect(arena.queryCapacity() <= 1024);
    _ = try arena.allocator().alloc(u8, 64);
    resetRequestArena(&arena, &budget, 0);
    try std.testing.expectEqual(@as(usize, 0), arena.queryCapacity());
    try std.testing.expectEqual(@as(usize, 0), budget.used);
}

test "request arena retention failure releases remaining backing storage" {
    var failing = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 1, .resize_fail_index = 0 },
    );
    var budget: Budget = .{ .backing = failing.allocator(), .limit = 0 };
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    _ = try arena.allocator().alloc(u8, 4096);
    resetRequestArena(&arena, &budget, 128);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), arena.queryCapacity());
    try std.testing.expectEqual(@as(usize, 0), budget.used);
}

test "request arena retention yields to the shared memory budget" {
    var budget: Budget = .{ .backing = std.testing.allocator, .limit = 4096 };
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    _ = try arena.allocator().alloc(u8, 64);
    resetRequestArena(&arena, &budget, 512);
    try std.testing.expect(!budget.isUnderPressure());
    const active = try budget.allocator().alloc(u8, budget.limit - budget.used);
    try std.testing.expect(budget.isUnderPressure());
    resetRequestArena(&arena, &budget, 512);
    try std.testing.expectEqual(@as(usize, 0), arena.queryCapacity());
    try std.testing.expectEqual(active.len, budget.used);
    budget.allocator().free(active);
    try std.testing.expect(!budget.isUnderPressure());
}

test "budget pressure starts at three quarters and ignores unlimited budgets" {
    var budget: Budget = .{ .backing = std.testing.allocator, .limit = 4096 };
    const below = try budget.allocator().alloc(u8, 3071);
    defer budget.allocator().free(below);
    try std.testing.expect(!budget.isUnderPressure());
    const edge = try budget.allocator().alloc(u8, 1);
    defer budget.allocator().free(edge);
    try std.testing.expect(budget.isUnderPressure());
    budget.limit = 0;
    try std.testing.expect(!budget.isUnderPressure());
}

test "budget rejects growth and restores capacity after release" {
    var budget: Budget = .{ .backing = std.testing.allocator, .limit = 32 };
    const allocator = budget.allocator();
    const bytes = try allocator.alloc(u8, 24);
    try std.testing.expect(budget.isUnderPressure());
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 9));
    try std.testing.expect(budget.isUnderPressure());
    allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), budget.used);
    try std.testing.expect(!budget.isUnderPressure());
}

test "budget resize and remap charge only committed size changes" {
    var storage: [64]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var budget: Budget = .{ .backing = fixed.allocator(), .limit = 32 };
    const allocator = budget.allocator();
    var bytes = try allocator.alloc(u8, 16);
    try std.testing.expect(!budget.isUnderPressure());
    @memset(bytes, 0xa5);

    try std.testing.expect(allocator.resize(bytes, 24));
    bytes = bytes.ptr[0..24];
    try std.testing.expectEqual(@as(usize, 24), budget.used);
    try std.testing.expect(budget.isUnderPressure());
    try std.testing.expect(!allocator.resize(bytes, 33));
    try std.testing.expect(allocator.remap(bytes, 33) == null);
    try std.testing.expectEqual(@as(usize, 24), budget.used);
    try std.testing.expect(budget.isUnderPressure());

    bytes = allocator.remap(bytes, 32).?;
    try std.testing.expectEqual(@as(usize, 32), budget.used);
    try std.testing.expect(budget.isUnderPressure());
    try std.testing.expectEqualSlices(u8, &(@as([16]u8, @splat(0xa5))), bytes[0..16]);
    bytes = allocator.remap(bytes, 8).?;
    try std.testing.expectEqual(@as(usize, 8), budget.used);
    try std.testing.expect(!budget.isUnderPressure());

    try std.testing.expect(allocator.resize(bytes, 24));
    bytes = bytes.ptr[0..24];
    try std.testing.expect(budget.isUnderPressure());
    try std.testing.expect(allocator.resize(bytes, 8));
    bytes = bytes.ptr[0..8];
    try std.testing.expectEqual(@as(usize, 8), budget.used);
    try std.testing.expect(!budget.isUnderPressure());
    allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), budget.used);
    try std.testing.expect(!budget.isUnderPressure());
}

test "backing allocator rejection leaves budget and live data unchanged" {
    var storage: [32]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var failing = std.testing.FailingAllocator.init(
        fixed.allocator(),
        .{ .fail_index = 1, .resize_fail_index = 0 },
    );
    var budget: Budget = .{ .backing = failing.allocator(), .limit = 16 };
    const allocator = budget.allocator();
    const bytes = try allocator.dupe(u8, "still valid");
    try std.testing.expect(!budget.isUnderPressure());
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 1));
    try std.testing.expect(!budget.isUnderPressure());
    try std.testing.expect(!allocator.resize(bytes, 16));
    try std.testing.expect(!budget.isUnderPressure());
    try std.testing.expect(allocator.remap(bytes, 16) == null);
    try std.testing.expect(!budget.isUnderPressure());
    try std.testing.expectEqual(bytes.len, budget.used);
    try std.testing.expectEqualStrings("still valid", bytes);
    allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), budget.used);
    try std.testing.expect(!budget.isUnderPressure());
}

test "unlimited budget still prevents accounting overflow before backing allocation" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var budget: Budget = .{
        .backing = failing.allocator(),
        .limit = 0,
        .used = std.math.maxInt(usize) - 1,
    };
    const allocator = budget.allocator();
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 2));
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    budget.used = 0;
    const bytes = try allocator.alloc(u8, 64);
    try std.testing.expectEqual(@as(usize, 64), budget.used);
    allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), budget.used);
}

test "concurrent budget admission preserves the limit and publishes pressure" {
    const sync = @import("iobolt").sync;
    const Workers = struct {
        budget: *Budget,
        mutex: sync.Mutex = .{},
        condition: sync.Condition = .{},
        arrived: usize = 0,
        admitted: usize = 0,
        released: bool = false,

        fn run(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const allocator = self.budget.allocator();
            const bytes = allocator.alloc(u8, 32) catch null;
            defer if (bytes) |allocation| allocator.free(allocation);

            self.mutex.lock();
            defer self.mutex.unlock();
            self.arrived += 1;
            if (bytes != null) self.admitted += 1;
            self.condition.broadcast();
            while (!self.released) self.condition.wait(&self.mutex);
        }
    };

    // The backing allocator itself is unsynchronized; Budget must serialize it too.
    var storage: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var budget: Budget = .{ .backing = fixed.allocator(), .limit = 96 };
    var workers: Workers = .{ .budget = &budget };
    try workers.mutex.init();
    defer workers.mutex.deinit();
    try workers.condition.init();
    defer workers.condition.deinit();

    {
        var threads: [4]sync.Thread = undefined;
        var started: usize = 0;
        defer {
            workers.mutex.lock();
            workers.released = true;
            workers.condition.broadcast();
            workers.mutex.unlock();
            for (threads[0..started]) |*thread| thread.join();
        }
        for (&threads) |*thread| {
            try thread.start(Workers.run, &workers);
            started += 1;
        }

        workers.mutex.lock();
        defer workers.mutex.unlock();
        while (workers.arrived != threads.len) workers.condition.wait(&workers.mutex);
        try std.testing.expectEqual(@as(usize, 3), workers.admitted);
        try std.testing.expectEqual(budget.limit, budget.used);
        try std.testing.expect(budget.isUnderPressure());
        try std.testing.expectError(error.OutOfMemory, budget.allocator().alloc(u8, 1));
    }

    try std.testing.expectEqual(@as(usize, 0), budget.used);
    try std.testing.expect(!budget.isUnderPressure());
    const recovered = try budget.allocator().alloc(u8, budget.limit);
    defer budget.allocator().free(recovered);
    try std.testing.expect(budget.isUnderPressure());
}
