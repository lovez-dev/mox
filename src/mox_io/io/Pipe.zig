//! Anonymous byte pipes. Transfers run on workers and retain caller-owned endpoints.

const t = @import("../types.zig");
const Error = @import("../error.zig").Error;

const native_pipe = if (@import("builtin").os.tag == .windows)
    @import("../windows/pipe.zig")
else
    @import("../unix/pipe.zig");
const Pipe = @This();

pub const Direction = enum { read, write };

pub const End = struct {
    native: usize = t.invalid_native,
    direction: Direction,
    pending: ?t.OpId = null,
    borrowers: usize = 0,

    /// Close child-side ends in the parent after spawning to permit EOF delivery.
    pub fn close(self: *End) Error!void {
        if (self.pending != null or self.borrowers != 0) {
            return error.Busy;
        }
        if (self.native == t.invalid_native) {
            return error.InvalidState;
        }
        const result = native_pipe.close(self.native);
        if (result.closed) {
            self.native = t.invalid_native;
        }
        if (result.native_error != 0) {
            return native_pipe.classify(result.native_error);
        }
        if (!result.closed) {
            return error.NativeFailure;
        }
    }
};

reader: End = .{ .direction = .read },
writer: End = .{ .direction = .write },

/// Synchronously create both owned endpoints. Keep their addresses stable while
/// transfers or redirected process spawning borrow them; close both after use.
pub fn init(self: *Pipe) Error!void {
    if (self.reader.native != t.invalid_native or self.writer.native != t.invalid_native) {
        return error.InvalidState;
    }
    const pair = try native_pipe.create().unwrap();
    self.reader.native = pair.reader;
    self.writer.native = pair.writer;
}

/// Return Busy before any close if endpoints are borrowed. Otherwise attempt both
/// closes and preserve the first error; unreleased native ends remain available for retry.
pub fn deinit(self: *Pipe) Error!void {
    if (self.reader.pending != null or self.writer.pending != null or self.reader.borrowers != 0 or
        self.writer.borrowers != 0)
    {
        return error.Busy;
    }
    var failure: ?Error = null;
    if (self.reader.native != t.invalid_native) {
        self.reader.close() catch |err| {
            failure = err;
        };
    }
    if (self.writer.native != t.invalid_native) {
        self.writer.close() catch |err| {
            if (failure == null) {
                failure = err;
            }
        };
    }
    if (failure) |err| {
        return err;
    }
}

pub const Transfer = struct {
    end: *End,
    read_buffer: []u8 = &.{},
    write_buffer: []const u8 = &.{},
    eof: bool = false,
    native_error: i32 = 0,
    id: ?t.OpId = null,

    /// Keep this request, endpoint and buffer stable through complete(), including cancellation.
    /// Running blocking transfers cannot be preempted by Loop cancellation. Arrange
    /// peer EOF or data delivery to unblock the worker before attempting final teardown.
    pub fn submit(self: *Transfer, loop: anytype, options: t.SubmitOptions) Error!t.OpId {
        if (self.id != null or self.end.pending != null or self.end.borrowers != 0) {
            return error.Busy;
        }
        if (self.end.native == t.invalid_native) {
            return error.InvalidState;
        }
        if ((self.end.direction == .read and
            self.write_buffer.len != 0) or
            (self.end.direction == .write and
                self.read_buffer.len != 0))
        {
            return error.InvalidOptions;
        }
        self.eof = false;
        self.native_error = 0;
        const id = try loop.work(
            .{
                .context = self,
                .run = run,
                .native_error = &self.native_error,
                .native_domain = native_pipe.domain,
            },
            options,
        );
        self.id = id;
        self.end.pending = id;
        return id;
    }

    /// Release owner-side borrowing only after the worker's terminal result is delivered.
    pub fn complete(self: *Transfer, result: t.Completion) bool {
        const expected = self.id orelse return false;
        const actual = result.id orelse return false;
        if (expected.index != actual.index or expected.generation != actual.generation) {
            return false;
        }
        self.id = null;
        self.end.pending = null;
        return true;
    }

    fn run(context: ?*anyopaque, _: usize) Error!usize {
        const self: *Transfer = @ptrCast(@alignCast(context.?));
        const outcome = native_pipe.transfer(
            self.end.native,
            self.read_buffer,
            self.write_buffer,
            self.end.direction == .read,
        );
        return switch (outcome) {
            .value => |value| {
                self.eof = value.eof;
                return value.bytes;
            },
            .failure => |diagnostic| {
                self.native_error = if (diagnostic.native) |native| native.code else 0;
                return diagnostic.kind;
            },
        };
    }
};
