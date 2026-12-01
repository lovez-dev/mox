//! A typed file handle; payload buffers remain owned by the caller.

const t = @import("../../core/types.zig");
const Error = @import("../../error.zig").Error;

/// Owner-thread file view. Copies alias one handle and must not close it twice.
/// Offset operations may overlap; caller buffers remain borrowed through completion.
pub fn File(comptime LoopType: type) type {
    return struct {
        const Self = @This();

        loop: *LoopType,
        handle: t.Handle,

        /// Open during setup; the Loop owns the descriptor until close completion.
        pub fn open(loop: *LoopType, path: []const u8, options: t.FileOpenOptions) Error!Self {
            return .{ .loop = loop, .handle = try loop.openFile(path, options) };
        }

        /// One positioned read, independent of a native cursor; successful completion may
        /// be short or EOF. Keep bytes writable and alive until terminal completion.
        pub fn readAt(self: Self, bytes: []u8, offset: u64, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.readAt(self.handle, bytes, offset, options);
        }

        /// Repeat positioned reads into one borrowed buffer until full or terminal status.
        /// EOF preserves partial progress and does not imply that the buffer was filled.
        pub fn readExactAt(
            self: Self,
            bytes: []u8,
            offset: u64,
            options: t.SubmitOptions,
        ) Error!t.OpId {
            return self.loop.readExactAt(self.handle, bytes, offset, options);
        }

        /// One positioned write, possibly short; keep bytes immutable through completion.
        pub fn writeAt(
            self: Self,
            bytes: []const u8,
            offset: u64,
            options: t.SubmitOptions,
        ) Error!t.OpId {
            return self.loop.writeAt(self.handle, bytes, offset, options);
        }

        /// Continue short writes at increasing offsets. Partial progress on failure is
        /// reported, not rolled back; retain bytes until the terminal completion.
        pub fn writeAllAt(
            self: Self,
            bytes: []const u8,
            offset: u64,
            options: t.SubmitOptions,
        ) Error!t.OpId {
            return self.loop.writeAllAt(self.handle, bytes, offset, options);
        }

        /// Submit a durability barrier only after earlier write completions; concurrent
        /// file operations do not supply implicit ordering between writes and sync.
        pub fn sync(self: Self, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.sync(self.handle, options);
        }

        pub fn stat(self: Self, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.stat(self.handle, options);
        }

        /// Begin Loop-managed release. Outstanding operations must retire and the close
        /// result must be consumed before the Loop backing can be destroyed.
        pub fn close(self: Self, options: t.CloseOptions) Error!void {
            return self.loop.close(self.handle, options);
        }

        /// Borrow this handle with an adapter-local cursor; no descriptor is duplicated.
        /// Feed results to the adapter before submitting another cursor-based operation.
        pub fn stream(self: Self, offset: u64) @import("../stream.zig").Stream(LoopType) {
            return .file(self.loop, self.handle, offset);
        }
    };
}
