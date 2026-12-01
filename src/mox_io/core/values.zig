//! Portable I/O identities, operation values and completion records.

pub const Address = @import("address.zig").Address;
pub const Peer = @import("address.zig").Peer;
pub const FileOpenOptions = @import("file_types.zig").OpenOptions;
pub const FileInfo = @import("file_types.zig").Info;

pub const ResolveResult = struct { count: usize = 0, truncated: bool = false };

pub const none = ~@as(u32, 0);
pub const invalid_native = ~@as(usize, 0);

/// Generation checks reject references to recycled resource slots.
/// Identity is scoped to its originating Loop, not globally unique. Native numbers
/// and handles from another Loop must not be substituted even if indices happen to match.
pub const Handle = struct { index: u32, generation: u64 };

/// Valid until the operation's terminal completion is consumed.
pub const OpId = struct { index: u32, generation: u64 };

/// Compare operation identities within one Loop; resource handles use a separate scope.
pub fn sameOperation(a: OpId, b: OpId) bool {
    return a.index == b.index and a.generation == b.generation;
}

pub const invalid_handle: Handle = .{ .index = none, .generation = 0 };

pub const ResourceKind = enum { listener, tcp, udp, file };

pub const Kind = enum {
    accept,
    connect,
    recv,
    send,
    recv_from,
    send_to,
    open,
    read,
    write,
    sync,
    stat,
    timer,
    close,
    work,
};

/// Borrowed context; a running callback retires before cancellation is delivered.
/// run executes on a worker, not the Loop owner. native_error, when supplied, points
/// to callback-written storage valid through retirement; it is not read before run returns.
pub const Work = struct {
    context: ?*anyopaque,
    run: *const fn (?*anyopaque, usize) @import("../error.zig").Error!usize,
    native_error: ?*const i32 = null,
    native_domain: ?@import("../error.zig").NativeDomain = null,
};

pub const Status = enum { ok, eof, canceled, timed_out, failed };

pub const Connection = enum { unconnected, connecting, connected, failed };

pub const SubmitOptions = struct {
    tag: usize = 0,

    /// Absolute monotonic nanoseconds. Null means no deadline.
    deadline: ?u64 = null,
};

/// until uses the Loop monotonic clock, not wall time. A wait limit bounds polling,
/// not operation lifetime; use SubmitOptions.deadline to request timeout cancellation.
pub const Wait = union(enum) { none, forever, until: u64 };

pub const CancelResult = enum { requested, already_completed };

pub const CloseMode = enum { cancel, drain };

/// The payload buffer can be reused when this result is delivered.
/// accepted/opened transfer responsibility for closing the new handle to the caller.
/// bytes counts progress even on failure; truncation is independent of failure status.
pub const Completion = struct {
    id: ?OpId,
    handle: Handle,
    kind: Kind,
    status: Status,
    tag: usize = 0,

    bytes: usize = 0,
    failure: ?@import("../error.zig").Failure = null,
    truncated: bool = false,

    accepted: ?Handle = null,
    opened: ?Handle = null,
    file_info: FileInfo = .{},
    peer: Peer = .unknown,

    /// EOF is a successful stream termination; canceled, timed-out and failed
    /// operations return a semantic error without exposing driver internals.
    pub fn check(self: Completion) @import("../error.zig").Error!void {
        switch (self.status) {
            .ok, .eof => {},
            .canceled => return error.Canceled,
            .timed_out => return error.TimedOut,
            .failed => return if (self.failure) |failure| failure.kind else error.NativeFailure,
        }
    }

    /// Enforce a transfer length in addition to semantic success. EOF with fewer bytes
    /// becomes UnexpectedEof; other successful length mismatches become NoProgress.
    pub fn requireBytes(self: Completion, expected: usize) @import("../error.zig").Error!void {
        try self.check();
        if (self.bytes != expected) {
            return if (self.status == .eof) error.UnexpectedEof else error.NoProgress;
        }
    }
};
