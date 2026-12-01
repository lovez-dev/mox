//! Native DNS allocation is released before returning caller-owned endpoints.

const abi = @import("abi.zig");
const t = @import("../../core/values.zig");
const Result = @import("../../core/values.zig").ResolveResult;
const Outcome = @import("../../error.zig").Outcome;
const sockaddr = @import("../socket_address.zig");

pub fn resolve(
    hostname: [:0]const u8,
    port: u16,
    output: []t.Address,
    family: ?t.Address.Family,
) Outcome(Result) {
    var result: Result = .{};
    var hints: abi.AddrInfo = .{
        .flags = 0,
        .family = if (family) |value| (if (value == .ipv4) 2 else sockaddr.family6) else 0,
        .socket_type = 1,
        .protocol = 6,
        .length = 0,
        .address = null,
        .name = null,
        .next = null,
    };
    var head: ?*abi.AddrInfo = null;
    const code = abi.getaddrinfo(
        hostname.ptr,
        null,
        &hints,
        &head,
    );
    if (code != 0) {
        return .{ .failure = @import("../error_mapping.zig").classify(
            .{ .domain = .resolver, .code = code },
        ) };
    }
    defer if (head) |first| {
        abi.freeaddrinfo(first);
    };
    var cursor = head;
    while (cursor) |item| : (cursor = item.next) {
        if (item.family != 2 and item.family != sockaddr.family6) {
            continue;
        }
        const address = item.address orelse continue;
        var value = sockaddr.decodeSlice(address[0..item.length]) orelse continue;
        if ((value.family() == .ipv4) != (item.family == 2)) {
            continue;
        }
        value.ip.port = port;
        var duplicate = false;
        for (output[0..result.count]) |existing| {
            if (@import("std").meta.eql(existing, value)) {
                duplicate = true;
            }
        }
        if (duplicate) {
            continue;
        }
        if (result.count == output.len) {
            result.truncated = true;
            continue;
        }
        output[result.count] = value;
        result.count += 1;
    }
    if (result.count == 0) {
        return .{ .failure = .{ .kind = error.NativeFailure } };
    }
    return .{ .value = result };
}
