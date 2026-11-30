//! Serialize native descriptor setup against library-managed process creation.
//! This process-wide lock spans independent loops: a per-loop gate would allow
//! posix_spawn to inherit a descriptor before another thread sets close-on-exec.
//! Acquire/release atomics protect the only shared byte; callers do not own it.
//! This is the documented exception to instance-owned runtime state in README.md.

const Thread = @import("../sync/thread.zig").Thread;

var held: u8 = 0;

// Covers the non-atomic interval between descriptor creation and inheritance setup.
pub fn lock() void {
    while (@cmpxchgWeak(u8, &held, 0, 1, .acquire, .monotonic) != null) {
        Thread.yield();
    }
}

pub fn unlock() void {
    @atomicStore(u8, &held, 0, .release);
}
