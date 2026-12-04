//! Native Windows I/O completion port primitives, independent of sockets and the runtime.
//!
//! A Poller owns only its completion port; associated handles remain caller-owned.
//! Keep every submitted OVERLAPPED, its containing operation, and borrowed buffers
//! alive and at stable addresses until its completion is dequeued, even after cancel
//! or closing the associated handle. A cancellation request does not complete an I/O.
//! Do not enable completion-suppression modes or set the low bit of OVERLAPPED.hEvent
//! when expecting a packet here. Submission, cancellation, and handle closure belong
//! to the transport layer, which must account for synchronous submission failures.
//!
//! Exactly one owner may associate handles and poll. Other threads may post wakes
//! while the port is alive. Before deinit, stop submissions and wake producers,
//! cancel outstanding operations if necessary, drain their completions, and join
//! all threads using the poller. Deinit does not cancel I/O or drain the queue.
//! Do not copy a live Poller or race any method against deinit.

const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .windows;
pub const Handle = if (supported) native.HANDLE else usize;
pub const Overlapped = if (supported) native.OVERLAPPED else opaque {};

pub const Error = error{
    Unsupported,
    Closed,
    InvalidHandle,
    AccessDenied,
    SystemResources,
    Unexpected,
};

pub const Options = struct {
    /// Maximum active dequeue threads Windows permits for this port. Zero lets
    /// Windows choose its processor count. One suits a single-owner worker.
    concurrency: u32 = 1,
};

pub const Completion = struct {
    /// Identifies the associated handle, or the key supplied to postWake.
    key: usize = 0,
    /// Null denotes an application wake packet. Otherwise this is borrowed from
    /// the caller and identifies the completed operation, including failed I/O.
    overlapped: ?*Overlapped = null,
    bytes_transferred: u32 = 0,
    /// Zero means success; failures use Win32 error codes, including cancellation.
    /// Failed I/O is returned here, not as a failure of the poll operation itself.
    error_code: u32 = 0,

    pub fn isWake(self: Completion) bool {
        return self.overlapped == null;
    }
};

/// Each poll dequeues at most this many packets without heap allocation.
pub const max_batch: usize = 64;
pub const Poller = if (supported) WindowsPoller else Unsupported;

/// Unsupported targets expose the same callable API and never reference native ABI.
pub const Unsupported = struct {
    pub fn init(_: Options) Error!Unsupported {
        return error.Unsupported;
    }

    pub fn deinit(_: *Unsupported) void {}

    pub fn associate(_: *Unsupported, _: Handle, _: usize) Error!void {
        return error.Unsupported;
    }

    pub fn postWake(_: *const Unsupported, _: usize) Error!void {
        return error.Unsupported;
    }

    pub fn poll(_: *Unsupported, _: ?u64, output: []Completion) Error!usize {
        @memset(output, .{});
        return error.Unsupported;
    }
};

const WindowsPoller = struct {
    port: ?native.HANDLE,

    /// Creates one native completion port. No Winsock initialization is necessary
    /// until the transport creates sockets; this layer does not create sockets.
    pub fn init(options: Options) Error!WindowsPoller {
        const port = native.CreateIoCompletionPort(
            std.os.windows.INVALID_HANDLE_VALUE,
            null,
            0,
            options.concurrency,
        ) orelse return lastError();
        return .{ .port = port };
    }

    /// Requires exclusive access and no outstanding operations or users. Closing
    /// the port does not release associated handles. Repeated deinit is a no-op.
    pub fn deinit(self: *WindowsPoller) void {
        if (self.port) |port| {
            std.os.windows.CloseHandle(port);
            self.port = null;
        }
    }

    /// Borrows an overlapped-capable handle. Windows permits a handle to belong
    /// to only one port for its lifetime; its key cannot later be changed.
    /// Association neither transfers ownership nor changes completion modes.
    pub fn associate(self: *WindowsPoller, handle: Handle, key: usize) Error!void {
        const port = self.port orelse return error.Closed;
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) {
            return error.InvalidHandle;
        }
        _ = native.CreateIoCompletionPort(handle, port, key, 0) orelse return lastError();
    }

    /// Thread-safe while the port remains alive. Every successful call queues
    /// one wake packet with the supplied key; wakeups are not coalesced.
    pub fn postWake(self: *const WindowsPoller, key: usize) Error!void {
        const port = self.port orelse return error.Closed;
        if (native.PostQueuedCompletionStatus(port, 0, key, null) == 0) {
            return lastError();
        }
    }

    /// Returns the initialized prefix output[0..count]. All remaining elements
    /// are reset to empty values, including on timeout or error. Only the returned
    /// prefix contains events; a zeroed trailing entry is not a real wake packet.
    /// Empty output returns immediately without consuming packets.
    ///
    /// Null timeout waits indefinitely; zero is nonblocking. Positive nanoseconds
    /// round up to milliseconds and cap at 0xfffffffe ms (about 49.7 days).
    /// Windows timer granularity and scheduling may delay delivery further.
    /// Timeout returns zero. At most min(output.len, max_batch) packets are removed.
    pub fn poll(self: *WindowsPoller, timeout_ns: ?u64, output: []Completion) Error!usize {
        @memset(output, .{});
        const port = self.port orelse return error.Closed;
        if (output.len == 0) {
            return 0;
        }

        var entries: [max_batch]native.OVERLAPPED_ENTRY = undefined;
        var removed: u32 = 0;
        const capacity: u32 = @intCast(@min(output.len, max_batch));
        const succeeded = native.GetQueuedCompletionStatusEx(
            port,
            &entries,
            capacity,
            &removed,
            timeoutMilliseconds(timeout_ns),
            0,
        );
        if (succeeded == 0) {
            const code = @backingInt(std.os.windows.GetLastError());
            if (code == 258) { // WAIT_TIMEOUT
                return 0;
            }
            return mapError(code);
        }

        // Windows guarantees removed <= capacity on success. Read only the
        // initialized prefix; unused native entries intentionally remain unread.
        for (entries[0..removed], output[0..removed]) |entry, *completion| {
            completion.* = .{
                .key = entry.lpCompletionKey,
                .overlapped = entry.lpOverlapped,
                .bytes_transferred = entry.dwNumberOfBytesTransferred,
                .error_code = completionError(entry.Internal),
            };
        }
        return removed;
    }
};

fn timeoutMilliseconds(timeout_ns: ?u64) u32 {
    const nanoseconds = timeout_ns orelse return 0xffffffff;
    const milliseconds = nanoseconds / std.time.ns_per_ms +
        @intFromBool(nanoseconds % std.time.ns_per_ms != 0);
    return @intCast(@min(milliseconds, 0xfffffffe));
}

fn lastError() Error {
    return mapError(@backingInt(std.os.windows.GetLastError()));
}

fn mapError(code: u32) Error {
    return switch (code) {
        5 => error.AccessDenied,
        6 => error.InvalidHandle,
        8, 14, 1450, 1816 => error.SystemResources,
        735 => error.Closed, // ERROR_ABANDONED_WAIT_0
        else => error.Unexpected,
    };
}

fn completionError(status: usize) u32 {
    const ntstatus: u32 = @truncate(status);
    if (ntstatus == 0) {
        return 0;
    }
    return native.RtlNtStatusToDosError(@bitCast(ntstatus));
}

// Keep missing Win32 declarations private and at the platform boundary. This
// container is empty on other targets, so even its types do not instantiate
// Windows-only declarations when building an unsupported target.
const native = if (supported) struct {
    const HANDLE = std.os.windows.HANDLE;
    const DWORD = u32;
    const ULONG_PTR = usize;
    const BOOL = c_int;

    const OVERLAPPED = extern struct {
        Internal: ULONG_PTR = 0,
        InternalHigh: ULONG_PTR = 0,
        position: extern union {
            offset: extern struct {
                Offset: DWORD,
                OffsetHigh: DWORD,
            },
            Pointer: ?*anyopaque,
        } = .{ .Pointer = null },
        hEvent: ?HANDLE = null,
    };

    const OVERLAPPED_ENTRY = extern struct {
        lpCompletionKey: ULONG_PTR,
        lpOverlapped: ?*OVERLAPPED,
        Internal: ULONG_PTR,
        dwNumberOfBytesTransferred: DWORD,
    };

    extern "kernel32" fn CreateIoCompletionPort(
        FileHandle: HANDLE,
        ExistingCompletionPort: ?HANDLE,
        CompletionKey: ULONG_PTR,
        NumberOfConcurrentThreads: DWORD,
    ) callconv(.winapi) ?HANDLE;

    extern "kernel32" fn GetQueuedCompletionStatusEx(
        CompletionPort: HANDLE,
        lpCompletionPortEntries: [*]OVERLAPPED_ENTRY,
        ulCount: DWORD,
        ulNumEntriesRemoved: *DWORD,
        dwMilliseconds: DWORD,
        fAlertable: BOOL,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn PostQueuedCompletionStatus(
        CompletionPort: HANDLE,
        dwNumberOfBytesTransferred: DWORD,
        dwCompletionKey: ULONG_PTR,
        lpOverlapped: ?*OVERLAPPED,
    ) callconv(.winapi) BOOL;

    extern "ntdll" fn RtlNtStatusToDosError(Status: i32) callconv(.winapi) u32;
} else struct {};

test "timeout conversion rounds up without overflow or accidental infinite wait" {
    try std.testing.expectEqual(@as(u32, 0xffffffff), timeoutMilliseconds(null));
    try std.testing.expectEqual(@as(u32, 0), timeoutMilliseconds(0));
    try std.testing.expectEqual(@as(u32, 1), timeoutMilliseconds(1));
    try std.testing.expectEqual(@as(u32, 1), timeoutMilliseconds(std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u32, 2), timeoutMilliseconds(std.time.ns_per_ms + 1));
    try std.testing.expectEqual(@as(u32, 0xfffffffe), timeoutMilliseconds(std.math.maxInt(u64)));
}

test "native port delivers wake keys and initializes unused output" {
    if (!supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(.{});
    defer poller.deinit();
    var output: [4]Completion = undefined;
    const key = std.math.maxInt(usize);

    try poller.postWake(key);
    const count = try poller.poll(std.time.ns_per_s, &output);

    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(output[0].isWake());
    try std.testing.expectEqual(key, output[0].key);
    try std.testing.expectEqual(@as(u32, 0), output[0].bytes_transferred);
    try std.testing.expectEqual(@as(u32, 0), output[0].error_code);
    try std.testing.expectEqual(Completion{}, output[1]);
    try std.testing.expectEqual(Completion{}, output[2]);
    try std.testing.expectEqual(Completion{}, output[3]);
}

test "bounded output leaves additional packets queued and empty output consumes none" {
    if (!supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(.{});
    defer poller.deinit();
    var output: [1]Completion = undefined;

    try poller.postWake(11);
    try poller.postWake(22);
    try std.testing.expectEqual(@as(usize, 0), try poller.poll(null, &.{}));
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
    try std.testing.expectEqual(@as(usize, 11), output[0].key);
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
    try std.testing.expectEqual(@as(usize, 22), output[0].key);
    try std.testing.expectEqual(@as(usize, 0), try poller.poll(0, &output));
    try std.testing.expectEqual(Completion{}, output[0]);
}

test "native completion preserves operation pointer and byte count" {
    if (!supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(.{});
    defer poller.deinit();
    var operation: Overlapped = .{};
    var output: [1]Completion = undefined;

    const posted = native.PostQueuedCompletionStatus(poller.port.?, 123, 456, &operation);
    try std.testing.expect(posted != 0);
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
    try std.testing.expect(!output[0].isWake());
    try std.testing.expectEqual(&operation, output[0].overlapped.?);
    try std.testing.expectEqual(@as(usize, 456), output[0].key);
    try std.testing.expectEqual(@as(u32, 123), output[0].bytes_transferred);
    try std.testing.expectEqual(@as(u32, 0), output[0].error_code);
}

test "batch limit leaves excess completions queued" {
    if (!supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(.{});
    defer poller.deinit();
    var output: [max_batch + 1]Completion = undefined;

    for (0..max_batch + 1) |key| {
        try poller.postWake(key);
    }
    try std.testing.expectEqual(max_batch, try poller.poll(0, &output));
    try std.testing.expectEqual(@as(usize, max_batch - 1), output[max_batch - 1].key);
    try std.testing.expectEqual(Completion{}, output[max_batch]);
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
    try std.testing.expectEqual(max_batch, output[0].key);
}

test "wake posted from another thread reaches the polling owner" {
    if (!supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(.{});
    defer poller.deinit();
    var wake_error: ?Error = null;
    var output: [1]Completion = undefined;
    const Producer = struct {
        fn run(port: *const Poller, result: *?Error) void {
            port.postWake(12345) catch |err| {
                result.* = err;
            };
        }
    };

    const thread = try std.Thread.spawn(.{}, Producer.run, .{ &poller, &wake_error });
    const count = poller.poll(5 * std.time.ns_per_s, &output) catch |err| {
        thread.join();
        return err;
    };
    thread.join();

    try std.testing.expectEqual(@as(?Error, null), wake_error);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 12345), output[0].key);
    try std.testing.expect(output[0].isWake());
}

test "deinitialized poller rejects methods and clears poll output" {
    if (!supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(.{});
    poller.deinit();
    poller.deinit();
    var output = [_]Completion{.{ .key = 77 }};

    try std.testing.expectError(error.Closed, poller.postWake(1));
    try std.testing.expectError(error.Closed, poller.poll(0, &output));
    try std.testing.expectError(
        error.Closed,
        poller.associate(std.os.windows.INVALID_HANDLE_VALUE, 1),
    );
    try std.testing.expectEqual(Completion{}, output[0]);
}

test "native status conversion reports cancellation as Win32 operation aborted" {
    if (!supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectEqual(@as(u32, 0), completionError(0));
    try std.testing.expectEqual(@as(u32, 995), completionError(0xc0000120));
}

test "invalid native association is rejected without closing port" {
    if (!supported) {
        return error.SkipZigTest;
    }
    var poller = try Poller.init(.{});
    defer poller.deinit();
    var output: [1]Completion = undefined;

    try std.testing.expectError(
        error.InvalidHandle,
        poller.associate(std.os.windows.INVALID_HANDLE_VALUE, 1),
    );
    try poller.postWake(9);
    try std.testing.expectEqual(@as(usize, 1), try poller.poll(0, &output));
    try std.testing.expectEqual(@as(usize, 9), output[0].key);
}

test "unsupported targets provide callable APIs with initialized error output" {
    if (supported) {
        return error.SkipZigTest;
    }
    try std.testing.expectError(error.Unsupported, Poller.init(.{}));
    var poller: Poller = .{};
    defer poller.deinit();
    var output = [_]Completion{.{ .key = 99 }};

    try std.testing.expectError(error.Unsupported, poller.associate(0, 0));
    try std.testing.expectError(error.Unsupported, poller.postWake(0));
    try std.testing.expectError(error.Unsupported, poller.poll(0, &output));
    try std.testing.expectEqual(Completion{}, output[0]);
}
