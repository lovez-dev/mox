//! Per-connection state groups. Each group has a single owner and may be reset
//! independently once every operation borrowing it has reached its terminal result.

const std = @import("std");
const io = @import("mox_io");

const t = io.types;
const response_types = @import("../response.zig");
const websocket_types = @import("../websocket/types.zig");
const context_types = @import("../context.zig");
const http = @import("../http.zig");
const routing = @import("../router.zig");
const ws = @import("../websocket/protocol.zig");
const Observation = @import("observation.zig").Observation;
const memory = @import("memory.zig");

const Budget = memory.Budget;

pub const Mode = enum { reading, response, stream, file, websocket, sse, proxy };

pub const Transport = struct {
    handle: ?t.Handle,
    pending: usize = 0,
    closing: bool = false,
    receiving: bool = false,
    sending: bool = false,
    /// One speculative read uses scratch independently of the copied response batch.
    read_ahead: bool = false,
    read_ahead_id: ?t.OpId = null,
    read_ahead_timed_out: bool = false,
    /// Its idle deadline starts only after the preceding send completes.
    read_ahead_deadline: ?u64 = null,
    read_eof: bool = false,
    input: std.ArrayListUnmanaged(u8) = .empty,
    input_offset: usize = 0,
    output: std.ArrayListUnmanaged(u8) = .empty,
    tx: std.ArrayListUnmanaged(u8) = .empty,
    scratch: [16 * 1024]u8 = undefined,
    /// Headers, file reads and upstream reads share this stable buffer, never concurrently.
    response_buffer: [64 * 1024]u8 = undefined,
};

/// Deferred observations own their path bytes; no request-arena slices survive here.
pub const ResponseBatch = struct {
    pub const max_requests = 16;
    pub const max_bytes = 64 * 1024;

    pub const Entry = struct {
        /// When inactive, only observation.active is initialized and may be read.
        observation: Observation,
        admitted: bool,
    };

    entries: [max_requests]Entry = undefined,
    len: usize = 0,
    deadline: ?u64 = null,
    close_after: bool = false,
};

pub const RequestState = struct {
    arena: std.heap.ArenaAllocator,
    request: ?http.Request = null,
    params: context_types.Params = .{},
    /// Borrows immutable router storage; the server retires requests before Router.deinit.
    entry: ?*const routing.Entry = null,
    body_state: ?*anyopaque = null,
    body_initialized: bool = false,
    body_stream_complete: bool = false,
    body_received: usize = 0,
    consumed: usize = 0,
    /// Complete loop-owned requests borrow the original input until copying or retirement.
    borrowed_head: bool = false,
    /// Complex dispatches retain the original allocation, including response aliases.
    pinned_input: std.ArrayListUnmanaged(u8) = .empty,
    chunk_decoder: http.ChunkedDecoder = .{},
    chunk_stream_decoder: http.ChunkedStreamDecoder = .{},
    admitted: bool = false,
    observation: Observation = .{},
    response: response_types.Response = .{},
    keep_alive: bool = false,

    pub fn deinit(self: *RequestState, budget: *Budget) void {
        self.pinned_input.deinit(budget.allocator());
        self.arena.deinit();
    }

    /// Keeps one request's allocations alive for the arena's retain limit; callers
    /// must first retire streams, body feeds and handler work that point into it.
    pub fn reset(self: *RequestState, budget: *Budget, retain: usize) void {
        self.pinned_input.deinit(budget.allocator());
        self.pinned_input = .empty;
        self.borrowed_head = false;
        memory.resetRequestArena(&self.arena, budget, retain);
        self.request = null;
        self.entry = null;
        self.params.len = 0;
        self.body_state = null;
        self.body_initialized = false;
        self.body_stream_complete = false;
        self.body_received = 0;
        self.consumed = 0;
        self.response = .{};
        self.chunk_decoder = .{};
        self.chunk_stream_decoder.reset();
    }
};

pub const Worker = struct {
    /// Selects how the completed callback routes the result; it is not a protocol state.
    const Kind = enum { http, websocket };

    kind: Kind = .http,
    response: response_types.Response = .{},
    failure: ?anyerror = null,
    active: bool = false,
    id: ?t.OpId = null,
    result: []const u8 = "",
    message: websocket_types.WsMessage = .{
        .opcode = .text,
        .data = &.{},
    },
    arena: ?std.heap.ArenaAllocator = null,

    pub fn resetResponse(self: *Worker) void {
        self.failure = null;
        self.response = .{};
    }
};

pub const FileTransfer = struct {
    handle: ?t.Handle = null,
    /// Number of bytes sent for the selected representation (the full file unless a range is used).
    size: u64 = 0,
    /// Original file size, used for range validation and Content-Range.
    total_size: u64 = 0,
    offset: u64 = 0,
    start_offset: u64 = 0,
};

pub const WebSocketSession = struct {
    admitted: bool = false,
    handler: ?websocket_types.WsHandler = null,
    fragments: std.ArrayListUnmanaged(u8) = .empty,
    fragment_opcode: ?websocket_types.WsOpcode = null,
    utf8: ws.Utf8 = .{},
    closing: bool = false,
    deadline: u64 = 0,
};

pub const EventStream = struct {
    tick: u32 = 1000,
    due: u64 = 0,
    finished: bool = false,
};

pub const Upstream = struct {
    handle: ?t.Handle = null,
    input: std.ArrayListUnmanaged(u8) = .empty,
    request: []const u8 = "",
    deadline: ?u64 = null,
};
