//! Set MOX_DEMO_TOKEN to 32 random hex digits, then run zig build run-middleware.
//! curl -i http://127.0.0.1:8080/private  ->  401
//! curl -H "Authorization: Bearer $MOX_DEMO_TOKEN" http://127.0.0.1:8080/private  ->  Welcome

const std = @import("std");
const mox = @import("mox");

const Token = [32]u8;

fn verify(ctx: *mox.server.Context, token: []const u8) !bool {
    const expected = try ctx.state(Token);
    if (token.len != expected.len) return false;
    return std.crypto.timing_safe.eql(Token, expected.*, token[0..32].*);
}

fn welcome(_: *mox.server.Context) !mox.response.Response {
    return .{ .body = "Welcome\n" };
}

pub fn main(init: std.process.Init) !void {
    const value = init.environ_map.get("MOX_DEMO_TOKEN") orelse return error.MissingDemoToken;
    if (value.len != 32) return error.InvalidDemoToken;
    for (value) |byte| {
        if (!std.ascii.isHex(byte)) return error.InvalidDemoToken;
    }
    var token: Token = value[0..32].*;

    // The outer middleware also adds headers to the 401 response.
    const guarded = mox.middleware.compose(.{
        mox.middleware.securityHeaders(.{}),
        mox.middleware.bearerAuth(verify),
    }, welcome);
    const config: mox.server.Config = .{
        .gpa = std.heap.page_allocator,
        .address = mox.io.Address.loopback(8080),
        .max_requests_per_second = 20,
        .routes = &.{mox.router.route(.GET, "/private", guarded)},
    };
    try mox.server.serve(config.withState(&token));
}
