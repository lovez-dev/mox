//! Read build-embedded assets through the immutable filesystem API.

const std = @import("std");
const mox_io = @import("mox_io");
const assets = @import("assets");

pub fn main() !void {
    const fs = try mox_io.fs.EmbeddedFs.init(assets.image);
    const output = std.io.getStdOut().writer();
    try output.writeAll(try fs.readFile("nested/message.txt"));
    try output.print("files={d} directories={d}\n", .{ fs.stats().files, fs.stats().directories });
}
