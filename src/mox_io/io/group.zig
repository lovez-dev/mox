//! Caller-owned operation groups; unrelated completions remain visible to callers.

const t = @import("../types.zig");
const Error = @import("../error.zig").Error;

pub const Mode = enum { all, any };

pub const Entry = struct { id: t.OpId, result: ?t.Completion = null };

pub fn Group(comptime LoopType: type) type {
    return struct {
        const Self = @This();

        loop: *LoopType,
        storage: []Entry,
        mode: Mode,
        count: usize = 0,
        completed: usize = 0,
        winner: ?usize = null,
        sealed: bool = false,

        /// Borrow caller storage and Loop until all members retire; readiness in any mode
        /// does not end losing operations or release their input buffers.
        pub fn init(loop: *LoopType, storage: []Entry, mode: Mode) Self {
            return .{ .loop = loop, .storage = storage, .mode = mode };
        }

        /// Construct and seal an all-of group in one call. Failure does not cancel
        /// supplied operations or modify storage; the caller still owns their retirement.
        pub fn all(loop: *LoopType, storage: []Entry, ids: []const t.OpId) Error!Self {
            return fromOperations(loop, storage, .all, ids);
        }

        /// Select the first terminal completion, not necessarily the first success.
        /// Losers are not canceled implicitly: call cancelRemaining and continue
        /// dispatching until settled before reusing storage or borrowed buffers.
        pub fn race(loop: *LoopType, storage: []Entry, ids: []const t.OpId) Error!Self {
            if (ids.len == 0) {
                return error.InvalidOptions;
            }
            return fromOperations(loop, storage, .any, ids);
        }

        fn fromOperations(
            loop: *LoopType,
            storage: []Entry,
            mode: Mode,
            ids: []const t.OpId,
        ) Error!Self {
            _ = try loop.backendInfo();
            if (ids.len > storage.len) {
                return error.Capacity;
            }
            // Validate the complete membership before touching caller storage. A
            // constructor failure must not disturb another group's saved results.
            for (ids, 0..) |id, index| {
                _ = try loop.operations.get(id);
                for (ids[0..index]) |previous| {
                    if (same(previous, id)) {
                        return error.InvalidOptions;
                    }
                }
            }
            for (ids, storage[0..ids.len]) |id, *entry| {
                entry.* = .{ .id = id };
            }
            return .{
                .loop = loop,
                .storage = storage,
                .mode = mode,
                .count = ids.len,
                .sealed = true,
            };
        }

        /// Add admitted operations from this group's Loop before sealing.
        pub fn add(self: *Self, id: t.OpId) Error!void {
            if (self.sealed) {
                return error.InvalidState;
            }
            _ = try self.loop.operations.get(id);
            for (self.storage[0..self.count]) |entry| {
                if (same(entry.id, id)) {
                    return error.InvalidOptions;
                }
            }
            if (self.count == self.storage.len) {
                return error.Capacity;
            }
            self.storage[self.count] = .{ .id = id };
            self.count += 1;
        }

        pub fn seal(self: *Self) void {
            self.sealed = true;
        }

        /// Any-mode readiness selects a result; losing members still require retirement.
        pub fn ready(self: *const Self) bool {
            if (!self.sealed) {
                return false;
            }
            return switch (self.mode) {
                .all => self.completed == self.count,
                .any => self.winner != null,
            };
        }

        /// True only after every member's terminal result has been delivered, including
        /// race losers. Unlike ready, this permits retiring the group's borrowed storage.
        pub fn settled(self: *const Self) bool {
            return self.sealed and self.completed == self.count;
        }

        /// All-of checks every member in membership order; race checks only its winner.
        /// Readiness is not semantic success and race success does not retire losers.
        pub fn check(self: *const Self) Error!void {
            if (!self.ready()) {
                return error.Busy;
            }
            switch (self.mode) {
                .all => for (self.storage[0..self.count]) |entry| {
                    try entry.result.?.check();
                },
                .any => try self.storage[self.winner.?].result.?.check(),
            }
        }

        /// Feed every consumed result, including canceled race losers.
        pub fn complete(self: *Self, result: t.Completion) bool {
            const id = result.id orelse return false;
            for (self.storage[0..self.count], 0..) |*entry, index| {
                if (!same(entry.id, id)) {
                    continue;
                }
                if (entry.result == null) {
                    entry.result = result;
                    self.completed += 1;
                    if (self.winner == null) {
                        self.winner = index;
                    }
                }
                return true;
            }
            return false;
        }

        /// Poll once, preserving all results for normal application dispatch.
        pub fn poll(self: *Self, output: []t.Completion, wait: t.Wait) Error!usize {
            if (!self.sealed) {
                return error.InvalidState;
            }
            const count = try self.loop.poll(output, wait);
            for (output[0..count]) |result| {
                _ = self.complete(result);
            }
            return count;
        }

        /// Request all unfinished members to stop and keep consuming their results. Return
        /// the first request error only after attempting every member; no member is removed.
        pub fn cancelRemaining(self: *Self) Error!void {
            var first_error: ?Error = null;
            for (self.storage[0..self.count]) |entry| {
                if (entry.result != null) {
                    continue;
                }
                _ = self.loop.cancel(entry.id) catch |err| {
                    if (first_error == null) {
                        first_error = err;
                    }
                    continue;
                };
            }
            if (first_error) |err| {
                return err;
            }
        }

        /// A race being ready does not mean its losing operations have retired.
        pub fn reset(self: *Self, mode: Mode) Error!void {
            if (self.completed != self.count) {
                return error.Busy;
            }
            self.count = 0;
            self.completed = 0;
            self.winner = null;
            self.sealed = false;
            self.mode = mode;
        }

        fn same(a: t.OpId, b: t.OpId) bool {
            return a.index == b.index and a.generation == b.generation;
        }
    };
}
