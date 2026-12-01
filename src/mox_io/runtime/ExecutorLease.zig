//! Per-Loop executor lease. Owned and shared workers use the same engine.

const t = @import("../core/types.zig");
const c = @import("../core/protocol.zig");
const Arena = @import("../mem/Arena.zig");
const Layout = @import("../mem/layout.zig").Layout;
const Error = @import("../error.zig").Error;
const Executor = @import("Executor.zig");

const ExecutorLease = @This();

pub const Perform = Executor.Perform;

owned: Executor = .{},
client: ?Executor.Client = null,
external: bool = false,
// Owner-only; completed jobs remain borrowed until poll consumes them.
pending: usize = 0,

fn ownedOptions(options: t.Options) Error!Executor.Options {
    return .{
        .jobs = try c.workerCapacity(options.operations, options.resources),
        .clients = 1,
        .threads = switch (options.executor) {
            .threads => |count| count,
            else => unreachable,
        },
        .path_capacity = options.path_capacity,
    };
}

/// Disabled and shared selections allocate no executor backing in the Loop arena.
/// A shared lease instead reserves its capacity in the external executor at init.
pub fn layout(sizer: *Layout, options: t.Options) Error!void {
    switch (options.executor) {
        .disabled, .shared => {},
        .threads => try Executor.layout(sizer, try ownedOptions(options)),
    }
}

/// Borrow arena storage or an external executor at a stable address. The owner
/// retains wake/context until deinit; initialization failures detach/stop owned work.
pub fn init(
    self: *ExecutorLease,
    arena: *Arena,
    options: t.Options,
    perform: Perform,
    context: *anyopaque,
    wake: *const fn (*anyopaque) void,
) Error!void {
    self.* = .{};
    switch (options.executor) {
        .disabled => {},
        .shared => |executor| {
            self.client = try executor.attach(
                try c.workerCapacity(options.operations, options.resources),
                options.path_capacity,
                perform,
                context,
                wake,
            );
            self.external = true;
        },
        .threads => {
            const configuration = try ownedOptions(options);
            try self.owned.initBorrowed(arena, configuration);
            errdefer self.owned.deinit() catch @panic("owned executor cleanup failed");
            self.client = try self.owned.attach(
                configuration.jobs,
                options.path_capacity,
                perform,
                context,
                wake,
            );
        },
    }
}

/// Owner-only teardown after poll consumed every admitted job; pending work panics
/// rather than releasing memory still borrowed by a worker. Shared threads stay alive.
pub fn deinit(self: *ExecutorLease) void {
    if (self.pending != 0) {
        @panic("executor lease detached before native retirement");
    }
    if (self.client) |*client| {
        client.deinit();
    }
    self.client = null;
    if (self.owned.initialized) {
        self.owned.deinit() catch @panic("owned executor cleanup failed");
    }
}

/// Disabled execution rejects native admission with ExecutorUnavailable; the Loop
/// converts that error into the terminal completion of its already-admitted operation.
pub fn submit(self: *ExecutorLease, request: *c.Request) Error!void {
    const client = if (self.client) |*value| value else return error.ExecutorUnavailable;
    try client.submit(request);
    self.pending += 1;
}

pub fn cancel(self: *ExecutorLease, id: t.OpId) void {
    if (self.client) |*client| {
        client.cancel(id);
    }
}

/// Owner-side check includes completed jobs whose retirement events are not yet consumed.
pub fn hasPending(self: *const ExecutorLease) bool {
    return self.pending != 0;
}

pub fn poll(self: *ExecutorLease, output: []c.Event) usize {
    if (self.pending == 0 or output.len == 0) {
        return 0;
    }
    const client = if (self.client) |*value| value else @panic(
        "pending work without executor lease",
    );
    const count = client.poll(output);
    self.pending -= count;
    return count;
}

pub fn workerCount(self: *const ExecutorLease) u32 {
    return @intCast(if (self.client) |client| client.executor.started else 0);
}

pub fn isShared(self: *const ExecutorLease) bool {
    return self.external;
}
