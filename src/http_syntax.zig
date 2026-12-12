//! Shared HTTP field and chunk syntax for origin and upstream message validation.

const std = @import("std");

pub const Field = struct { name: []const u8, value: []const u8 };

fn tokenByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or
        std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}

pub fn isToken(bytes: []const u8) bool {
    if (bytes.len == 0) {
        return false;
    }
    for (bytes) |c| {
        if (!tokenByte(c)) {
            return false;
        }
    }
    return true;
}

pub fn validValue(bytes: []const u8) bool {
    for (bytes) |c| {
        if ((c < 0x20 and c != '\t') or c == 0x7f) {
            return false;
        }
    }
    return true;
}

pub fn field(line: []const u8) ?Field {
    // A colon must immediately follow a nonempty token; pre-colon OWS is invalid.
    for (line, 0..) |c, colon| {
        if (c == ':') {
            const value = line[colon + 1 ..];
            if (colon == 0 or !validValue(value)) {
                return null;
            }
            return .{ .name = line[0..colon], .value = std.mem.trim(u8, value, " \t") };
        }
        if (!tokenByte(c)) {
            return null;
        }
    }
    return null;
}

test "field syntax preserves every name and value byte classification" {
    const token_bytes = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&'*+-.^_`|~";
    for (0..256) |byte| {
        const c: u8 = @intCast(byte);
        const token = std.mem.indexOfScalar(u8, token_bytes, c) != null;
        try std.testing.expectEqual(token, isToken(&.{c}));
        const value_allowed = c == '\t' or (c >= 0x20 and c != 0x7f);
        try std.testing.expectEqual(value_allowed, validValue(&.{c}));

        for (0..3) |position| {
            var name_line = "abc: value".*;
            name_line[position] = c;
            const parsed_name = field(&name_line);
            const accepted = token or (c == ':' and position != 0);
            try std.testing.expectEqual(accepted, parsed_name != null);
            if (parsed_name) |parsed| {
                const colon = if (c == ':') position else 3;
                try std.testing.expectEqualStrings(name_line[0..colon], parsed.name);
                try std.testing.expectEqualStrings(
                    std.mem.trim(u8, name_line[colon + 1 ..], " \t"),
                    parsed.value,
                );
            }

            var value_line = "X: abc".*;
            value_line[3 + position] = c;
            const parsed_value = field(&value_line);
            try std.testing.expectEqual(value_allowed, parsed_value != null);
            if (parsed_value) |parsed| {
                try std.testing.expectEqualStrings("X", parsed.name);
                try std.testing.expectEqualStrings(
                    std.mem.trim(u8, value_line[2..], " \t"),
                    parsed.value,
                );
            }
        }
    }
}

test "fields require an immediate colon and trim only value OWS" {
    for ([_][]const u8{ "", "X", ": value", " X: value", "X : value", "X\t: value" }) |line| {
        try std.testing.expect(field(line) == null);
    }
    const cases = [_]struct { line: []const u8, value: []const u8 }{
        .{ .line = "X:", .value = "" },
        .{ .line = "X: \t ", .value = "" },
        .{ .line = "X: \tvalue\t \t", .value = "value" },
        .{ .line = "X:: value", .value = ": value" },
        .{ .line = "X: a\tb\x80\xff", .value = "a\tb\x80\xff" },
    };
    for (cases) |case| {
        const parsed = field(case.line).?;
        try std.testing.expectEqualStrings("X", parsed.name);
        try std.testing.expectEqualStrings(case.value, parsed.value);
    }
}

pub fn validHost(value: []const u8) bool {
    if (value.len == 0) {
        return false;
    }
    for (value) |c| {
        if (c <= 0x20 or c >= 0x7f or std.mem.indexOfScalar(u8, ",/\\@?#", c) != null) {
            return false;
        }
    }
    return true;
}

pub fn decimal(value: []const u8) ?usize {
    if (value.len == 0) {
        return null;
    }
    for (value) |c| {
        if (!std.ascii.isDigit(c)) {
            return null;
        }
    }
    return std.fmt.parseInt(usize, value, 10) catch null;
}

pub fn chunkSize(line: []const u8) ?usize {
    var pos: usize = 0;
    while (pos < line.len and std.ascii.isHex(line[pos])) : (pos += 1) {}
    if (pos == 0) {
        return null;
    }
    const size = std.fmt.parseInt(usize, line[0..pos], 16) catch return null;
    while (pos < line.len) {
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        if (pos == line.len or line[pos] != ';') {
            return null;
        }
        pos += 1;
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        const name = pos;
        while (pos < line.len and isToken(line[pos..][0..1])) : (pos += 1) {}
        if (pos == name) {
            return null;
        }
        var equal = pos;
        while (equal < line.len and (line[equal] == ' ' or line[equal] == '\t')) : (equal += 1) {}
        if (equal == line.len or line[equal] != '=') {
            continue;
        }
        pos = equal + 1;
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        if (pos == line.len) {
            return null;
        }
        if (line[pos] == '"') {
            pos += 1;
            while (true) {
                if (pos == line.len) {
                    return null;
                }
                const c = line[pos];
                pos += 1;
                if (c == '"') {
                    break;
                }
                if (c == '\\') {
                    if (pos == line.len or !validValue(line[pos..][0..1])) {
                        return null;
                    }
                    pos += 1;
                } else if (!validValue(&.{c})) {
                    return null;
                }
            }
        } else {
            const value = pos;
            while (pos < line.len and isToken(line[pos..][0..1])) : (pos += 1) {}
            if (pos == value) {
                return null;
            }
        }
    }
    return size;
}

/// Request trailers must not change authentication or representation interpretation.
pub fn forbiddenTrailer(name: []const u8, direction: enum { request, response }) bool {
    for ([_][]const u8{
        "content-length",
        "transfer-encoding",
        "connection",
        "trailer",
    }) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) {
            return true;
        }
    }
    if (direction == .request) {
        for ([_][]const u8{
            "host",
            "expect",
            "authorization",
            "proxy-authorization",
            "cookie",
            "content-encoding",
            "content-type",
            "content-range",
        }) |reserved| {
            if (std.ascii.eqlIgnoreCase(name, reserved)) {
                return true;
            }
        }
    }
    return false;
}
