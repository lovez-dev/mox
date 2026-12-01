//! Pipe endpoint identity and borrowing shared by transfers and process spawning.

const t = @import("values.zig");
const Error = @import("../error.zig").Error;
const native_pipe = @import("../native/system.zig").native.pipe;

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
