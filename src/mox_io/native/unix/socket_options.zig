//! Unix socket configuration; errno is captured before returning to the Loop.

const builtin = @import("builtin");
const abi = @import("abi.zig");
const options = @import("../../core/socket_options.zig");
const errors = @import("../../error.zig");

const linux = builtin.os.tag == .linux;
const level: i32 = if (linux) 1 else 0xffff;

fn failed() errors.Failure {
    return @import("../error_mapping.zig").classify(.{
        .domain = @import("pipe.zig").domain,
        .code = @import("pipe.zig").errno(),
    });
}

fn number(option: options.Option) i32 {
    return switch (option) {
        .keep_alive => if (linux) 9 else 8,
        .reuse_address => if (linux) 2 else 4,
        .reuse_port => if (linux) 15 else 0x200,
        .send_buffer => if (linux) 7 else 0x1001,
        .receive_buffer => if (linux) 8 else 0x1002,
    };
}

pub fn perform(native: usize, command: options.Command) errors.Outcome(i32) {
    switch (command) {
        .set => |value| {
            options.validate(value.option, value.value) catch |err| return .{
                .failure = .{ .kind = err },
            };
            if (abi.setsockopt(
                @intCast(native),
                level,
                number(value.option),
                &value.value,
                4,
            ) != 0) {
                return .{ .failure = failed() };
            }
        },
        .get => |option| {
            var value: i32 = 0;
            var size: u32 = 4;
            if (abi.getsockopt(
                @intCast(native),
                level,
                number(option),
                &value,
                &size,
            ) != 0) {
                return .{ .failure = failed() };
            }
            return .{ .value = value };
        },
        .shutdown => |how| {
            const direction: i32 = switch (how) {
                .read => 0,
                .write => 1,
                .both => 2,
            };
            if (abi.shutdown(@intCast(native), direction) != 0) {
                return .{ .failure = failed() };
            }
        },
        .listen => |value| {
            var storage: [128]u8 align(8) = undefined;
            const codec = if (linux)
                @import("../linux/address.zig")
            else
                @import("bsd/address.zig");
            const length = codec.encode(value.address, &storage) catch |err| return .{
                .failure = .{ .kind = err },
            };
            if (abi.bind(@intCast(native), &storage, length) != 0 or abi.listen(
                @intCast(native),
                @intCast(value.backlog),
            ) != 0) {
                return .{ .failure = failed() };
            }
        },
    }
    return .{ .value = 0 };
}
