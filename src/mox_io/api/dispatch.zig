//! Fixed-capacity owner-thread fanout for completion-driven adapters and groups.

const t = @import("../core/values.zig");
const Error = @import("../error.zig").Error;
const system = @import("../native/system.zig");

/// Bind long-lived adapter state once instead of manually forwarding every result.
/// Receivers may observe the same operation (for example, a Stream and a Group).
/// Scanning costs O(subscription capacity) per completion, with one callback per
/// bound receiver. Use direct Loop.poll for large indexed connection tables. The
/// dispatcher itself allocates no polling storage; callbacks control their own costs.
pub fn Dispatcher(comptime LoopType: type) type {
    return struct {
        const Self = @This();

        /// Scoped to one initialized dispatcher lifetime; invalid after unbind/deinit.
        /// Tokens are not interchangeable between dispatcher instances.
        pub const Subscription = struct { index: usize, generation: u64 };

        /// Caller-owned subscription backing. Do not modify it directly while bound.
        pub const Entry = struct {
            receiver: ?Receiver = null,
            generation: u64 = 0,
        };

        const Receiver = struct {
            context: *anyopaque,
            complete: *const fn (*anyopaque, t.Completion) Error!bool,
        };

        pub const Failure = struct {
            subscription: Subscription,
            completion: t.Completion,
            cause: Error,
        };

        pub const Result = struct {
            matched: bool = false,
            failures: usize = 0,
            first_failure: ?Failure = null,
        };

        pub const Batch = struct {
            received: usize = 0,
            handled: usize = 0,
            /// Unmatched results and any result whose receiver failed, in input order.
            /// Borrows the poll output buffer until its next reuse.
            unhandled: []t.Completion,
            /// Number of failed receiver calls, not necessarily failed completions.
            failures: usize = 0,
            first_failure: ?Failure = null,

            /// Check receiver errors, not the semantic status of handled operations.
            /// Inspect unhandled too; failed events remain there even after this error.
            pub fn check(self: Batch) Error!void {
                if (self.first_failure) |failure| {
                    return failure.cause;
                }
            }
        };

        loop: *LoopType,
        entries: []Entry,
        owner: u64,
        active: usize = 0,
        initialized: bool = true,
        dispatching: bool = false,

        /// Borrow storage and the initialized Loop on its owner thread. Both remain
        /// valid until deinit; storage must not overlap another live dispatcher's entries.
        pub fn init(loop: *LoopType, storage: []Entry) Error!Self {
            _ = try loop.backendInfo();
            for (storage) |*entry| {
                entry.* = .{};
            }
            return .{ .loop = loop, .entries = storage, .owner = system.threadId() };
        }

        fn checkIdle(self: *const Self) Error!void {
            if (!self.initialized) {
                return error.InvalidState;
            }
            if (self.owner != system.threadId()) {
                return error.WrongThread;
            }
            if (self.dispatching) {
                return error.Busy;
            }
        }

        /// state must provide complete(Completion), returning bool or Error!bool.
        /// Keep state stable until unbind, and longer if admitted native work borrows it.
        /// Callbacks may submit/cancel I/O, but cannot bind/unbind, poll recursively or
        /// destroy this dispatcher. Duplicate bindings of the same state are rejected.
        /// Do not assume other observers have processed this event inside a callback;
        /// their states are collectively up to date only after dispatch/poll returns.
        pub fn bind(self: *Self, state: anytype) Error!Subscription {
            try self.checkIdle();
            const State = @TypeOf(state.*);
            const adapter = struct {
                fn complete(context: *anyopaque, completion: t.Completion) Error!bool {
                    const receiver: *State = @ptrCast(@alignCast(context));
                    return receiver.complete(completion);
                }
            };
            const receiver: Receiver = .{ .context = state, .complete = adapter.complete };
            for (self.entries) |entry| {
                if (entry.receiver) |bound| {
                    if (bound.context == receiver.context and bound.complete == receiver.complete) {
                        return error.Busy;
                    }
                }
            }
            for (self.entries, 0..) |*entry, index| {
                if (entry.receiver != null or entry.generation == ~@as(u64, 0)) {
                    continue;
                }
                // Never wrap a subscription generation onto an ancient token.
                entry.generation += 1;
                entry.receiver = receiver;
                self.active += 1;
                return .{ .index = index, .generation = entry.generation };
            }
            return error.Capacity;
        }

        /// Stop forwarding only: this does not cancel operations, end buffer borrowing
        /// or release state retained by a resolver/worker. Stale tokens change nothing.
        pub fn unbind(self: *Self, subscription: Subscription) Error!void {
            try self.checkIdle();
            if (subscription.index >= self.entries.len) {
                return error.InvalidState;
            }
            const entry = &self.entries[subscription.index];
            if (entry.receiver == null or entry.generation != subscription.generation) {
                return error.InvalidState;
            }
            entry.receiver = null;
            self.active -= 1;
        }

        fn deliver(self: *Self, completion: t.Completion) Result {
            var result: Result = .{};
            for (self.entries, 0..) |entry, index| {
                const receiver = entry.receiver orelse continue;
                const matched = receiver.complete(receiver.context, completion) catch |err| {
                    result.failures += 1;
                    if (result.first_failure == null) {
                        result.first_failure = .{
                            .subscription = .{ .index = index, .generation = entry.generation },
                            .completion = completion,
                            .cause = err,
                        };
                    }
                    // A failed composite may already have consumed this event. Keep
                    // forwarding to other observers and preserve it for caller recovery.
                    continue;
                };
                result.matched = result.matched or matched;
            }
            return result;
        }

        /// Forward an already-consumed result to every bound receiver. The caller must
        /// not deliver the same result twice; unrelated events are explicitly unmatched.
        pub fn dispatch(self: *Self, completion: t.Completion) Error!Result {
            try self.checkIdle();
            self.dispatching = true;
            defer self.dispatching = false;
            return self.deliver(completion);
        }

        /// Consume one Loop batch, fan out all events, then compact unhandled events
        /// into output. Callback failures never discard later events in the same batch.
        /// Empty output drives the Loop but consumes no results. Only Loop polling
        /// errors are returned directly; receiver failures are retained in Batch.
        pub fn poll(self: *Self, output: []t.Completion, wait: t.Wait) Error!Batch {
            try self.checkIdle();
            self.dispatching = true;
            defer self.dispatching = false;
            const count = try self.loop.poll(output, wait);
            var batch: Batch = .{ .received = count, .unhandled = output[0..0] };
            var remaining: usize = 0;
            for (output[0..count]) |completion| {
                const result = self.deliver(completion);
                batch.failures += result.failures;
                if (batch.first_failure == null) {
                    batch.first_failure = result.first_failure;
                }
                if (!result.matched or result.failures != 0) {
                    output[remaining] = completion;
                    remaining += 1;
                } else {
                    batch.handled += 1;
                }
            }
            batch.unhandled = output[0..remaining];
            return batch;
        }

        /// Unbind every receiver first. This releases no Loop/native resources and
        /// does not make pending adapter state or buffers safe to destroy.
        pub fn deinit(self: *Self) Error!void {
            try self.checkIdle();
            if (self.active != 0) {
                return error.Busy;
            }
            self.entries = &.{};
            self.initialized = false;
        }
    };
}
