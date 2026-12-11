//! Bounded JSON formatting and complete console lines without an I/O singleton.

const std = @import("std");
const io = @import("mox_io");

/// The writer must use fixed caller storage; preserve the logging overflow contract.
pub fn json(
    value: anytype,
    options: std.json.Stringify.Options,
    writer: *std.Io.Writer,
) error{NoSpaceLeft}!void {
    std.json.Stringify.value(value, options, writer) catch return error.NoSpaceLeft;
}

/// Append a newline in reserved caller storage and synchronously emit the complete line.
/// Bytes before length must already contain the record; one spare byte is required.
pub fn writeLine(buffer: []u8, length: usize) error{ NoSpaceLeft, NativeFailure }!void {
    if (length >= buffer.len) return error.NoSpaceLeft;
    buffer[length] = '\n';
    try io.console.writeAll(buffer[0 .. length + 1]);
}

test "bounded JSON retains exact capacity and reports overflow" {
    var buffer: [4]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try json("ok", .{}, &writer);
    try std.testing.expectEqualStrings("\"ok\"", writer.buffered());
    try std.testing.expectError(error.NoSpaceLeft, json(0, .{}, &writer));

    var empty = std.Io.Writer.fixed(&.{});
    try std.testing.expectError(error.NoSpaceLeft, json(null, .{}, &empty));
}
