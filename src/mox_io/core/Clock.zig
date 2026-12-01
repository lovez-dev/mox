//! Owner-local monotonic clock sampling.

const Native = @import("../native/system.zig").native.ClockState;

const Clock = @This();

native: Native,
cached: u64 = 0,

pub fn init() Clock {
    var self: Clock = .{ .native = Native.init() };
    _ = self.sample();
    return self;
}

/// Return fresh monotonic nanoseconds without modifying the cached owner sample.
pub fn now(self: *const Clock) u64 {
    return self.native.now();
}

/// Refresh only on the owner thread. Deadline decisions require fresh samples,
/// whereas cached reads avoid repeated platform calls within an owner iteration.
pub fn sample(self: *Clock) u64 {
    self.cached = self.now();
    return self.cached;
}
