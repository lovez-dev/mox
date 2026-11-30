//! Shared diagnostics, completion collection and orderly example cleanup.

const mox_io = @import("mox_io");

pub fn number(prefix: []const u8, value: u64) void {
    var buffer: [20]u8 = undefined;
    mox_io.console.write(prefix);
    mox_io.console.write(mox_io.fmt.decimal(value, &buffer));
    mox_io.console.write("\n");
}

pub fn report(err: anyerror) void {
    mox_io.console.writeError("Example failed: ");
    mox_io.console.writeError(@errorName(err));
    mox_io.console.writeError("\n");
}

/// Report a secondary cleanup failure without replacing the original error.
/// operation is a compile-time identifier, not caller-controlled log content.
pub fn reportCleanup(
    comptime operation: enum { kill_child, join_runtime, deinit_pipe },
    err: anyerror,
) void {
    var timestamp_buffer: [20]u8 = undefined;
    const timestamp_ms = mox_io.now() / 1_000_000;
    mox_io.console.writeError("{\"timestamp_monotonic_ms\":");
    mox_io.console.writeError(mox_io.fmt.decimal(timestamp_ms, &timestamp_buffer));
    mox_io.console.writeError(
        ",\"level\":\"error\",\"event\":\"example_cleanup_failed\",\"operation\":\"" ++
            @tagName(operation) ++ "\",\"code\":\"",
    );
    mox_io.console.writeError(@errorName(err));
    mox_io.console.writeError("\"}\n");
}

pub fn success(result: mox_io.types.Completion) !void {
    if (result.status != .ok) {
        mox_io.console.writeError("I/O result: ");
        mox_io.console.writeError(@tagName(result.status));
        if (result.failure) |failure| {
            mox_io.console.writeError(" (");
            mox_io.console.writeError(@errorName(failure.kind));
            mox_io.console.writeError(")");
        }
        mox_io.console.writeError("\n");
        return error.OperationFailed;
    }
}

pub fn gather(loop: anytype, output: []mox_io.types.Completion) !void {
    const deadline = loop.now() + 5_000_000_000;
    var count: usize = 0;
    while (count < output.len) {
        if (loop.now() >= deadline) {
            return error.CompletionTimeout;
        }
        count += try loop.poll(output[count..], .{ .until = deadline });
    }
}

pub fn one(loop: anytype) !mox_io.types.Completion {
    var output: [1]mox_io.types.Completion = undefined;
    try gather(loop, &output);
    return output[0];
}

/// Cleanup runs before caller buffers and producer contexts leave their scope.
pub fn drain(loop: anytype) !void {
    loop.shutdown() catch |err| {
        if (err != error.NativeFailure) {
            return err;
        }
    };

    const deadline = loop.now() + 5_000_000_000;
    var results: [64]mox_io.types.Completion = undefined;
    while (true) {
        const stats = loop.stats();
        if (stats.active_operations == 0 and
            stats.active_resources == 0 and
            stats.inbox.queued == 0 and
            stats.inbox.active_producers == 0)
        {
            break;
        }
        if (loop.now() >= deadline) {
            return error.ShutdownTimeout;
        }
        _ = try loop.poll(&results, .{ .until = deadline });
    }
    try loop.deinit();
}
