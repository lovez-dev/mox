//! Shared backend capabilities, statistics and execution protocol.

const t = @import("values.zig");

/// Borrowed arguments and native identity remain stable until retirement.
pub const Request = struct {
    id: t.OpId,
    handle: t.Handle,
    native: usize,
    kind: t.Kind,
    options: t.SubmitOptions,

    read_buffer: []u8 = &.{},
    write_buffer: []const u8 = &.{},
    offset: u64 = 0,
    address: t.Address = t.Address.any(0),
    full: bool = false,

    path: []const u8 = &.{},
    file_options: t.FileOpenOptions = .{},
    work: ?t.Work = null,
};

/// Emitting an event guarantees that native code no longer touches the request.
pub const Event = struct {
    id: t.OpId,
    status: t.Status = .ok,
    bytes: usize = 0,
    native_error: i32 = 0,
    native_domain: ?@import("../error.zig").NativeDomain = null,
    library_error: ?@import("../error.zig").Error = null,

    file_info: t.FileInfo = .{},
    truncated: bool = false,
    accepted_native: usize = t.invalid_native,
    peer: t.Peer = .unknown,
    wake: bool = false,

    /// Close requests use resource reservations instead of ordinary operation slots.
    closed_handle: ?t.Handle = null,
    close_released: bool = true,
};

pub const Capabilities = struct {
    ipv4: bool = false,
    ipv6: bool = false,
    unix_stream: bool = false,
    registered_files: bool = false,
    native_files: bool = false,
    file_workers: bool = false,
    registered_buffers: bool = false,
    multishot: bool = false,
    zero_copy: bool = false,
};

pub const NativeStats = struct {
    submissions: u64 = 0,
    completions: u64 = 0,
    polls: u64 = 0,
    wakeups: u64 = 0,
    worker_jobs: u64 = 0,
    workers: u32 = 0,
    cancellations: u64 = 0,
    native_cqes: u64 = 0,

    /// Active io_uring table capacity, retained file references and SQE usage.
    fixed_file_capacity: u32 = 0,
    registered_files: u32 = 0,
    fixed_file_submissions: u64 = 0,
    kernel_mapped_bytes: usize = 0,
    shared_executor: bool = false,
};

pub const CloseResult = struct {
    closed: bool = true,
    pending: bool = false,
    native_error: i32 = 0,
};

/// Run portable blocking work using the same retirement and wake protocol as files.
pub fn performWork(request: *Request) Event {
    const task = request.work.?;
    const count = task.run(task.context, request.native) catch |err|
        return .{
            .id = request.id,
            .status = .failed,
            .library_error = err,
            .native_error = if (task.native_error) |code| code.* else 0,
            .native_domain = task.native_domain,
        };
    return .{ .id = request.id, .bytes = count };
}

/// File closes need worker records even when every ordinary operation slot is occupied.
pub fn workerCapacity(operations: u32, resources: u32) @import("../error.zig").Error!u32 {
    const count = @addWithOverflow(operations, resources);
    if (count[1] != 0) {
        return error.InvalidOptions;
    }
    return count[0];
}

const testing = @import("std").testing;

test "worker capacity sums reservations and rejects overflow" {
    try testing.expectEqual(@as(u32, 12), try workerCapacity(8, 4));

    const max_capacity = ~@as(u32, 0);
    try testing.expectEqual(max_capacity, try workerCapacity(max_capacity - 1, 1));
    try testing.expectError(error.InvalidOptions, workerCapacity(max_capacity, 1));
}
