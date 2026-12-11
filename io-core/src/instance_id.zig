//! Process-local monotonic identities for resource handles that outlive an instance.

const std = @import("std");

pub const Error = error{IdentityExhausted};

var next_identity = std.atomic.Value(u64).init(1);

/// Returns a never-reused identity. Exhaustion is permanent instead of wrapping.
pub fn next() Error!u64 {
    return claim(&next_identity);
}

fn claim(counter: *std.atomic.Value(u64)) Error!u64 {
    var candidate = counter.load(.monotonic);
    while (true) {
        if (candidate == std.math.maxInt(u64)) return error.IdentityExhausted;
        if (counter.cmpxchgWeak(candidate, candidate + 1, .monotonic, .monotonic)) |observed| {
            candidate = observed;
        } else {
            return candidate;
        }
    }
}

test "identity allocation is monotonic and saturates without reuse" {
    var counter = std.atomic.Value(u64).init(std.math.maxInt(u64) - 1);
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, try claim(&counter));
    try std.testing.expectError(error.IdentityExhausted, claim(&counter));
    try std.testing.expectError(error.IdentityExhausted, claim(&counter));
}

test "concurrent identity allocation never repeats" {
    const count = 256;
    var values: [count]u64 = undefined;
    var threads: [count]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| {
        thread.* = std.Thread.spawn(.{}, struct {
            fn run(output: *u64) void {
                output.* = next() catch unreachable;
            }
        }.run, .{&values[index]}) catch |err| {
            for (threads[0..index]) |started| started.join();
            return err;
        };
    }
    for (threads) |thread| thread.join();
    for (&values, 0..) |value, index| {
        for (values[0..index]) |previous| {
            try std.testing.expect(value != previous);
        }
    }
}
