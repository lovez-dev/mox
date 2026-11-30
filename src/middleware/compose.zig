//! Compile-time middleware composition.

const context = @import("../context.zig");

const Handler = context.Handler;

/// Middleware receives the next handler at compile time.
pub const Middleware = fn (comptime next: Handler) Handler;

/// Wrap terminal at compile time; the first tuple entry runs outermost.
pub fn compose(comptime middlewares: anytype, comptime terminal: Handler) Handler {
    comptime var handler: Handler = terminal;
    comptime var i: usize = middlewares.len;
    inline while (i > 0) : (i -= 1) {
        handler = @call(.compile_time, middlewares[i - 1], .{handler});
    }
    return handler;
}
