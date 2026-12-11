//! Portable process setup and termination values shared with native launchers.

const pipe = @import("pipe.zig");

pub const Options = struct {
    argv: []const [:0]const u8,
    cwd: ?[:0]const u8 = null,
    stdin: ?*pipe.End = null,
    stdout: ?*pipe.End = null,
    stderr: ?*pipe.End = null,

    /// Explicit Windows command line for programs with non-CRT parsing, such as cmd.exe.
    windows_command_line: ?[:0]const u8 = null,
};

pub const Termination = union(enum) { exited: u32, signal: u32 };
