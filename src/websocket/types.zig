//! WebSocket callback handles and message contracts, independent of transport execution.

const std = @import("std");

/// WebSocket opcodes.
pub const WsOpcode = enum(u8) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xa,
    _,
};

/// Reassembled message or control frame. data is valid only during the current callback.
pub const WsMessage = struct {
    opcode: WsOpcode,
    data: []u8,
};

/// WebSocket connection handle, kept valid by the runtime for the duration of ws_handler.
pub const WsConn = struct {
    /// Opaque runtime Connection pointer accessed through the vtable.
    ptr: *anyopaque,
    vtable: *const WsVtable,

    /// Copy data into one queued UTF-8 text frame; data may be reused on return.
    /// Success acknowledges queueing, not transmission or peer delivery. Invalid
    /// UTF-8, byte limits, a full queue, closure, or allocation failure return an
    /// error without changing the previously queued output. Call only on the loop.
    pub fn sendText(self: WsConn, data: []const u8) WsSendError!void {
        return self.vtable.send(self.ptr, .text, data);
    }

    /// Copy data into one queued binary frame; data may be reused on return.
    /// Success acknowledges queueing, not transmission or peer delivery. Byte
    /// limits, a full queue, closure, or allocation failure leave the queue
    /// unchanged and return an error. Call only on the event-loop thread.
    pub fn sendBinary(self: WsConn, data: []const u8) WsSendError!void {
        return self.vtable.send(self.ptr, .binary, data);
    }

    /// Enqueue closure; the runtime completes the handshake asynchronously.
    /// This call does not wait for the peer and does not extend handle lifetime.
    pub fn close(self: WsConn) void {
        self.vtable.close(self.ptr);
    }
};

pub const WsSendError = error{ Closed, MessageTooLarge, QueueFull, OutOfMemory, InvalidUtf8 };

pub const WsVtable = struct {
    send: *const fn (ptr: *anyopaque, opcode: WsOpcode, data: []const u8) WsSendError!void,
    close: *const fn (ptr: *anyopaque) void,
};

/// Event-loop callback for complete text/binary messages, ping/pong, and valid peer close frames.
/// The handle must not escape the callback or cross threads. Ping is answered automatically.
pub const WsHandler = *const fn (conn: WsConn, msg: WsMessage) void;

/// Runs off the loop. The message and arena remain valid until its terminal
/// completion; never retain either or call WsConn from this callback. Errors close
/// the WebSocket with 1011. Other messages on this connection wait for completion.
pub const WsWorkHandler = *const fn (
    state: ?*anyopaque,
    arena: std.mem.Allocator,
    msg: WsMessage,
) anyerror![]const u8;
