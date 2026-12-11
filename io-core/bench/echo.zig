//! Single-threaded, fixed-capacity TCP echo benchmark using the native loop.
//!
//! Usage: echo <port> <max_connections> <buffer_bytes>. Port zero selects an
//! ephemeral port. The harness terminates the process after collecting measurements.

const std = @import("std");
const native = @import("mox").native;

const Client = struct {
    stream: ?native.Stream = null,
    operation: ?native.OperationId = null,
    phase: enum { reading, writing } = .reading,
    buffer: []u8,
    write_end: usize = 0,
    write_offset: usize = 0,
    next_free: ?usize,
};

const Server = struct {
    loop: *native.Loop,
    clients: []Client,
    listener: ?native.Listener = null,
    accept_operation: ?native.OperationId = null,
    free_client: ?usize = 0,

    fn run(self: *Server) !void {
        try self.submitAccept();
        while (true) {
            _ = try self.loop.runOnce(null);
            while (try self.loop.takeCompleted()) |completion| {
                // Results are values; release ends the buffer borrow before any
                // state transition, suffix submission, close, or buffer reuse.
                try self.loop.release(completion.id);
                try self.complete(completion);
            }
        }
    }

    fn submitAccept(self: *Server) !void {
        if (self.accept_operation == null and self.free_client != null) {
            self.accept_operation = try self.loop.submitAccept(
                self.listener.?,
                self.clients.len,
            );
        }
    }

    fn submitRead(self: *Server, index: usize) !void {
        const client = &self.clients[index];
        client.phase = .reading;
        client.operation = try self.loop.submitRead(client.stream.?, client.buffer, index);
    }

    fn submitWrite(self: *Server, index: usize) !void {
        const client = &self.clients[index];
        client.phase = .writing;
        client.operation = try self.loop.submitWrite(
            client.stream.?,
            client.buffer[client.write_offset..client.write_end],
            index,
        );
    }

    fn complete(self: *Server, completion: native.Completion) !void {
        if (completion.user_data == self.clients.len) {
            return self.completeAccept(completion);
        }
        const index = completion.user_data;
        if (index >= self.clients.len) {
            return error.UnexpectedCompletion;
        }
        const client = &self.clients[index];
        const operation = client.operation orelse return error.UnexpectedCompletion;
        if (!std.meta.eql(operation, completion.id)) {
            return error.UnexpectedCompletion;
        }
        client.operation = null;

        switch (completion.result) {
            .read => |result| {
                if (client.phase != .reading) {
                    return error.UnexpectedCompletion;
                }
                switch (result) {
                    .bytes => |count| {
                        if (count == 0 or count > client.buffer.len) {
                            return error.InvalidReadCount;
                        }
                        client.write_offset = 0;
                        client.write_end = count;
                        try self.submitWrite(index);
                    },
                    // Reads resume only after the preceding prefix is fully echoed.
                    .eof => try self.closeClient(index),
                }
            },
            .write => |count| {
                if (client.phase != .writing or
                    count > client.write_end - client.write_offset)
                {
                    return error.InvalidWriteCount;
                }
                if (count == 0) {
                    try self.closeClient(index);
                } else {
                    client.write_offset += count;
                    if (client.write_offset < client.write_end) {
                        try self.submitWrite(index);
                    } else {
                        try self.submitRead(index);
                    }
                }
            },
            .failure => |err| {
                if (err == error.Interrupted) {
                    switch (client.phase) {
                        .reading => try self.submitRead(index),
                        .writing => try self.submitWrite(index),
                    }
                } else {
                    try self.closeClient(index);
                }
            },
            .accepted, .connected, .cancelled => return error.UnexpectedCompletion,
        }
        try self.submitAccept();
    }

    fn completeAccept(self: *Server, completion: native.Completion) !void {
        const operation = self.accept_operation orelse return error.UnexpectedCompletion;
        if (!std.meta.eql(operation, completion.id)) {
            return error.UnexpectedCompletion;
        }
        self.accept_operation = null;
        switch (completion.result) {
            .accepted => |accepted| {
                const index = self.free_client orelse {
                    try self.loop.close(accepted.stream);
                    return error.ConnectionLimitExceeded;
                };
                const client = &self.clients[index];
                self.free_client = client.next_free;
                client.next_free = null;
                // Retain ownership before submitting so error cleanup sees the stream.
                client.stream = accepted.stream;
                try self.submitRead(index);
            },
            .failure => |err| switch (err) {
                error.Interrupted, error.ConnectionAborted, error.TransientNetworkError => {},
                else => return err,
            },
            else => return error.UnexpectedCompletion,
        }
        try self.submitAccept();
    }

    fn closeClient(self: *Server, index: usize) !void {
        const client = &self.clients[index];
        try self.loop.close(client.stream.?);
        client.stream = null;
        client.next_free = self.free_client;
        self.free_client = index;
    }

    fn cancelForShutdown(self: *Server, operation: native.OperationId) !void {
        self.loop.cancel(operation) catch |err| switch (err) {
            // A terminal operation can still be waiting in the completion queue.
            error.InvalidHandle => {},
            else => return err,
        };
    }

    fn shutdown(self: *Server) !void {
        var first_error: ?native.Error = null;
        if (self.accept_operation) |operation| {
            self.cancelForShutdown(operation) catch |err| {
                first_error = first_error orelse err;
            };
        }
        for (self.clients) |client| {
            if (client.operation) |operation| {
                self.cancelForShutdown(operation) catch |err| {
                    first_error = first_error orelse err;
                };
            }
        }

        // close also cancels requests if explicit cancellation failed. Client
        // buffers stay allocated until every terminal completion is released.
        if (self.listener) |listener| {
            self.loop.close(listener) catch |err| {
                first_error = first_error orelse err;
            };
        }
        for (self.clients) |client| {
            if (client.stream) |stream| {
                self.loop.close(stream) catch |err| {
                    first_error = first_error orelse err;
                };
            }
        }
        while (true) {
            const completion = (self.loop.takeCompleted() catch |err| {
                first_error = first_error orelse err;
                break;
            }) orelse break;
            self.loop.release(completion.id) catch |err| {
                first_error = first_error orelse err;
            };
            // An accept may have completed before an unrelated error stopped run().
            if (completion.result == .accepted) {
                self.loop.close(completion.result.accepted.stream) catch |err| {
                    first_error = first_error orelse err;
                };
            }
        }
        self.loop.deinit() catch |err| {
            first_error = first_error orelse err;
        };
        if (first_error) |err| {
            return err;
        }
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;
    const args = try init.args.toSlice(std.heap.page_allocator);
    if (args.len != 4) {
        std.debug.print("usage: echo <port> <max_connections> <buffer_bytes>\n", .{});
        return error.InvalidArguments;
    }
    const port = try std.fmt.parseInt(u16, args[1], 10);
    const max_connections = try std.fmt.parseInt(usize, args[2], 10);
    const buffer_bytes = try std.fmt.parseInt(usize, args[3], 10);
    if (max_connections == 0 or max_connections > std.math.maxInt(u32) - 3 or
        buffer_bytes == 0)
    {
        return error.InvalidArguments;
    }
    const capacity = max_connections + 2;
    const total_buffer_bytes = try std.math.mul(usize, max_connections, buffer_bytes);
    const clients = try allocator.alloc(Client, max_connections);
    defer allocator.free(clients);
    const buffers = try allocator.alloc(u8, total_buffer_bytes);
    defer allocator.free(buffers);
    for (clients, 0..) |*client, index| {
        const start = index * buffer_bytes;
        client.* = .{
            .buffer = buffers[start..][0..buffer_bytes],
            .next_free = if (index + 1 < clients.len) index + 1 else null,
        };
    }

    var loop = try native.Loop.init(allocator, .{
        .max_sockets = capacity,
        .max_operations = capacity,
        .event_batch = @min(capacity, 128),
    });
    var server: Server = .{ .loop = &loop, .clients = clients };
    defer server.shutdown() catch |err| {
        std.debug.print("echo cleanup failed: {s}\n", .{@errorName(err)});
    };
    server.listener = try loop.listen(
        .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } },
        .{ .backlog = 128 },
    );
    const bound = try loop.localAddress(server.listener.?);
    // Preserve the kernel's TCP_NODELAY=false default, matching the Tokio baseline.
    std.debug.print("READY {d}\n", .{bound.ip4.port});
    try server.run();
}
