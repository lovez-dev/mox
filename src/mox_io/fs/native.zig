//! Native filesystem commands on bounded workers; paths are borrowed UTF-8 strings.

const t = @import("../types.zig");
const Error = @import("../error.zig").Error;

const native_fs = if (@import("builtin").os.tag == .windows)
    @import("../windows/fs.zig")
else
    @import("../unix/fs.zig");

/// Owned directory state. Keep it stable and feed each command's completion.
pub const Directory = struct {
    native: ?*anyopaque = null,
    pending: ?t.OpId = null,
    first: bool = false,
    ended: bool = false,
    current: ?[*]const u8 = null,
    data: native_fs.DirectoryData = undefined,
};

pub const Action = union(enum) {
    make_dir: struct { path: [:0]const u8, permissions: u16 = 0o755 },
    delete_file: [:0]const u8,
    remove_dir: [:0]const u8,
    rename: struct { from: [:0]const u8, to: [:0]const u8 },
    set_size: u64,
    set_permissions: u16,
    open_dir: struct { path: [:0]const u8, directory: *Directory },
    read_dir: struct { directory: *Directory, name: []u8 },
    close_dir: *Directory,
};

pub const Request = struct {
    action: Action,

    /// File commands retain this Loop handle through native retirement.
    handle: ?t.Handle = null,
    entry: ?@import("types.zig").DirectoryEntry = null,
    native_error: i32 = 0,
    id: ?t.OpId = null,

    fn directory(self: *Request) ?*Directory {
        return switch (self.action) {
            .open_dir => |a| a.directory,
            .read_dir => |a| a.directory,
            .close_dir => |a| a,
            else => null,
        };
    }

    /// Borrow paths, output buffers and directory state until complete() accepts the result.
    pub fn submit(self: *Request, loop: anytype, options: t.SubmitOptions) Error!t.OpId {
        if (self.id != null) {
            return error.Busy;
        }
        if (self.directory()) |dir| {
            if (dir.pending != null) {
                return error.Busy;
            }
            switch (self.action) {
                .open_dir => if (dir.native != null) {
                    return error.InvalidState;
                },
                .read_dir, .close_dir => if (dir.native == null) {
                    return error.InvalidState;
                },
                else => unreachable,
            }
        }

        const file_command = switch (self.action) {
            .set_size, .set_permissions => true,
            else => false,
        };
        if (file_command != (self.handle != null)) {
            return error.InvalidOptions;
        }
        switch (self.action) {
            .set_size => |size| if (size > 0x7fffffffffffffff) {
                return error.InvalidOptions;
            },
            else => {},
        }
        self.entry = null;
        self.native_error = 0;
        const task: t.Work = .{
            .context = self,
            .run = run,
            .native_error = &self.native_error,
            .native_domain = native_fs.domain,
        };
        const id = if (self.handle) |handle|
            try loop.workOn(handle, task, options)
        else
            try loop.work(task, options);
        self.id = id;
        if (self.directory()) |dir| {
            dir.pending = id;
        }
        return id;
    }

    pub fn complete(self: *Request, result: t.Completion) bool {
        const expected = self.id orelse return false;
        const actual = result.id orelse return false;
        if (expected.index != actual.index or expected.generation != actual.generation) {
            return false;
        }
        self.id = null;
        if (self.directory()) |dir| {
            dir.pending = null;
        }
        return true;
    }

    fn run(context: ?*anyopaque, native: usize) Error!usize {
        const self: *Request = @ptrCast(@alignCast(context.?));
        return native_fs.run(self, native);
    }
};
