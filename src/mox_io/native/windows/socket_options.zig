//! Winsock configuration operations, returned with in-band diagnostics.

const abi = @import("abi.zig");
const options = @import("../../core/socket_options.zig");
const errors = @import("../../error.zig");

fn failure(code: i32) errors.Failure {
    return .{
        .kind = @import("error.zig").winsock(code),
        .native = .{ .domain = .winsock, .code = code },
    };
}

fn number(option: options.Option) errors.Error!i32 {
    return switch (option) {
        .keep_alive => 8,
        .reuse_address => 4,
        .reuse_port => error.NotSupported,
        .send_buffer => 0x1001,
        .receive_buffer => 0x1002,
    };
}

pub fn perform(native: usize, command: options.Command) errors.Outcome(i32) {
    switch (command) {
        .set => |value| {
            options.validate(value.option, value.value) catch |err| return .{
                .failure = .{ .kind = err },
            };
            const name = number(value.option) catch |err| return .{ .failure = .{ .kind = err } };
            if (abi.setsockopt(
                native,
                0xffff,
                name,
                &value.value,
                4,
            ) != 0) {
                return .{ .failure = failure(abi.WSAGetLastError()) };
            }
        },
        .get => |option| {
            const name = number(option) catch |err| return .{ .failure = .{ .kind = err } };
            var value: i32 = 0;
            var size: i32 = 4;
            if (abi.getsockopt(native, 0xffff, name, &value, &size) != 0) {
                return .{ .failure = failure(abi.WSAGetLastError()) };
            }
            return .{ .value = value };
        },
        .shutdown => |how| {
            const direction: i32 = switch (how) {
                .read => 0,
                .write => 1,
                .both => 2,
            };
            if (abi.shutdown(native, direction) != 0) {
                return .{ .failure = failure(abi.WSAGetLastError()) };
            }
        },
        .listen => |value| {
            if (value.address.family() == .unix) {
                return .{ .failure = .{ .kind = error.NotSupported } };
            }
            var storage: [128]u8 align(8) = undefined;
            const length = @import("address.zig").encode(value.address, &storage) catch |err|
                return .{
                    .failure = .{ .kind = err },
                };
            if (abi.bind(native, &storage, @intCast(length)) != 0 or
                abi.listen(native, @intCast(value.backlog)) != 0)
            {
                return .{ .failure = failure(abi.WSAGetLastError()) };
            }
        },
    }
    return .{ .value = 0 };
}
