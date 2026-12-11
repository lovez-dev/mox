//! A typed datagram socket; empty datagrams remain successful messages.

const t = @import("../../core/types.zig");
const Error = @import("../../error.zig").Error;
const socket_options = @import("../../core/socket_options.zig");

/// Owner-thread view of one Loop handle; copies alias the same socket. Close once
/// through the Loop and consume its close result before releasing Loop backing.
pub fn Udp(comptime LoopType: type) type {
    return struct {
        const Self = @This();

        loop: *LoopType,
        handle: t.Handle,

        /// Borrow writable bytes until one datagram completion. Empty payloads are OK;
        /// inspect truncated independently of status, since excess bytes are not retried.
        pub fn recvFrom(self: Self, bytes: []u8, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.recvFrom(self.handle, bytes, options);
        }

        /// Borrow immutable bytes until one terminal result. The destination is copied,
        /// and a datagram is never resubmitted as several stream-style fragments.
        pub fn sendTo(
            self: Self,
            bytes: []const u8,
            address: t.Address,
            options: t.SubmitOptions,
        ) Error!t.OpId {
            return self.loop.sendTo(self.handle, bytes, address, options);
        }

        pub fn localAddress(self: Self) Error!t.Address {
            return self.loop.localAddress(self.handle);
        }

        pub fn setOption(self: Self, option: socket_options.Option, value: i32) Error!void {
            return self.loop.socketOption(self.handle, option, value);
        }

        pub fn getOption(self: Self, option: socket_options.Option) Error!i32 {
            return self.loop.getSocketOption(self.handle, option);
        }

        /// Begin Loop-managed cancellation or draining, not synchronous descriptor release.
        pub fn close(self: Self, options: t.CloseOptions) Error!void {
            return self.loop.close(self.handle, options);
        }
    };
}
