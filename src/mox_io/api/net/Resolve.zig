//! System resolver executed on bounded workers, with caller-owned output storage.

const t = @import("../../core/values.zig");
const Error = @import("../../error.zig").Error;
const native_system = @import("../../native/system.zig").native;

const Resolve = @This();

pub const Result = @import("../../core/values.zig").ResolveResult;

hostname: [:0]const u8,
port: u16,
output: []t.Address,
family: ?t.Address.Family = null,

// The owner reads these results only after the worker has retired.
count: usize = 0,
truncated: bool = false,
native_error: i32 = 0,
id: ?t.OpId = null,

/// Borrow the hostname, output slice and request through complete(); DNS runs on a worker.
pub fn submit(self: *Resolve, loop: anytype, options: t.SubmitOptions) Error!t.OpId {
    if (self.id != null) {
        return error.Busy;
    }
    if (self.hostname.len == 0 or self.output.len == 0) {
        return error.InvalidOptions;
    }
    for (self.hostname) |byte| {
        if (byte == 0) {
            return error.InvalidOptions;
        }
    }
    // DNS resolves names to IP endpoints only; AF_UNIX has no resolver record.
    if (self.family == .unix) {
        return error.InvalidOptions;
    }
    self.count = 0;
    self.truncated = false;
    self.native_error = 0;
    const id = try loop.work(
        .{
            .context = self,
            .run = run,
            .native_error = &self.native_error,
            .native_domain = .resolver,
        },
        options,
    );
    self.id = id;
    return id;
}

/// Match a result from the submitting Loop and end this request's active state.
/// Only after retirement may the owner inspect/reuse output or release the hostname.
pub fn complete(self: *Resolve, result: t.Completion) bool {
    const expected = self.id orelse return false;
    const actual = result.id orelse return false;
    if (expected.index != actual.index or expected.generation != actual.generation) {
        return false;
    }
    self.id = null;
    return true;
}

fn run(context: ?*anyopaque, _: usize) Error!usize {
    const self: *Resolve = @ptrCast(@alignCast(context.?));
    switch (native_system.resolve(self.hostname, self.port, self.output, self.family)) {
        .value => |result| {
            self.count = result.count;
            self.truncated = result.truncated;
            return result.count;
        },
        .failure => |failure| {
            self.native_error = if (failure.native) |native| native.code else 0;
            return failure.kind;
        },
    }
}
