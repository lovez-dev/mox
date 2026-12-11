//! An owned IP or Unix stream socket; close retires it through its Loop.

const t = @import("../../core/types.zig");
const Error = @import("../../error.zig").Error;
const socket_options = @import("../../core/socket_options.zig");

/// Owner-thread wrapper, not an independently reference-counted resource. Copies
/// alias one Loop handle; close it once and keep the Loop alive through its close result.
pub fn Socket(comptime LoopType: type) type {
    return struct {
        const Self = @This();

        loop: *LoopType,
        handle: t.Handle,

        /// The Loop outlives the socket and its close completion.
        pub fn open(loop: *LoopType, family: t.Address.Family) Error!Self {
            return .{ .loop = loop, .handle = try loop.openStream(family) };
        }

        /// Bind and listen synchronously. The address is copied; Unix pathname removal
        /// remains the application's responsibility, separate from closing the socket.
        pub fn listen(loop: *LoopType, address: t.Address, options: t.ListenOptions) Error!Self {
            return .{ .loop = loop, .handle = try loop.listen(address, options) };
        }

        /// Reserve one child handle at admission. A successful completion transfers that
        /// accepted handle to the caller, who must eventually close it through the same Loop.
        pub fn accept(self: Self, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.accept(self.handle, options);
        }

        /// Return an owned address value; it does not borrow native sockaddr storage.
        pub fn localAddress(self: Self) Error!t.Address {
            return self.loop.localAddress(self.handle);
        }

        /// Query the connected peer, including a Unix endpoint; no resource is created.
        pub fn peerAddress(self: Self) Error!t.Address {
            return self.loop.peerAddress(self.handle);
        }

        /// Admit one connection attempt on an unconnected stream socket. Await its terminal
        /// result before sending/receiving; cancellation does not reset it for another attempt.
        pub fn connect(self: Self, address: t.Address, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.connect(self.handle, address, options);
        }

        /// Borrow mutable bytes until terminal completion. One receive may complete short;
        /// EOF is a successful end of input, not an instruction to close the handle automatically.
        pub fn recv(self: Self, bytes: []u8, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.recv(self.handle, bytes, options);
        }

        /// Accumulate short receives in one operation; EOF/cancel can still return a partial
        /// byte count. Keep the entire buffer alive until the terminal result is consumed.
        pub fn recvExact(self: Self, bytes: []u8, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.recvExact(self.handle, bytes, options);
        }

        /// Borrow immutable bytes through completion; a successful send may be short.
        pub fn send(self: Self, bytes: []const u8, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.send(self.handle, bytes, options);
        }

        /// Accumulate short sends without allocating another operation record. Progress
        /// before failure remains visible; do not modify bytes until terminal completion.
        pub fn sendAll(self: Self, bytes: []const u8, options: t.SubmitOptions) Error!t.OpId {
            return self.loop.sendAll(self.handle, bytes, options);
        }

        pub fn noDelay(self: Self, enabled: bool) Error!void {
            return self.loop.noDelay(self.handle, enabled);
        }

        /// Half-close native directions synchronously, without releasing the Loop handle
        /// or retiring outstanding requests. Use close for resource release.
        pub fn shutdown(self: Self, how: socket_options.Shutdown) Error!void {
            return self.loop.shutdownSocket(self.handle, how);
        }

        pub fn setOption(self: Self, option: socket_options.Option, value: i32) Error!void {
            return self.loop.socketOption(self.handle, option, value);
        }

        pub fn getOption(self: Self, option: socket_options.Option) Error!i32 {
            return self.loop.getSocketOption(self.handle, option);
        }

        /// Stop admission and follow the Loop close policy for pending requests. Successful
        /// return starts closure; consume the close completion before releasing Loop storage.
        pub fn close(self: Self, options: t.CloseOptions) Error!void {
            return self.loop.close(self.handle, options);
        }

        /// Create a borrowed view, not a second socket owner. Route its operation results
        /// through Stream.complete before reusing the view's pending directions.
        pub fn stream(self: Self) @import("../stream.zig").Stream(LoopType) {
            return .socket(self.loop, self.handle);
        }
    };
}
