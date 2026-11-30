//! Portable socket configuration commands; native controls remain platform-local.

const t = @import("../types.zig");
const Error = @import("../error.zig").Error;

const native_options = if (@import("builtin").os.tag == .windows)
    @import("../windows/socket_options.zig")
else
    @import("../unix/socket_options.zig");

pub const Option = enum { keep_alive, reuse_address, reuse_port, send_buffer, receive_buffer };

pub const Shutdown = enum { read, write, both };

pub const Command = union(enum) {
    set: struct { option: Option, value: i32 },
    get: Option,
    shutdown: Shutdown,
    listen: struct { address: t.Address, backlog: u32 },
};

pub const perform = native_options.perform;

pub fn validate(option: Option, value: i32) Error!void {
    switch (option) {
        .keep_alive, .reuse_address, .reuse_port => if (value != 0 and value != 1) {
            return error.InvalidOptions;
        },
        .send_buffer, .receive_buffer => if (value <= 0) {
            return error.InvalidOptions;
        },
    }
}
