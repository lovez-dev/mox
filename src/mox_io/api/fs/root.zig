//! Filesystem APIs and portable file values.

const types = @import("../../core/file_types.zig");

pub const Kind = types.Kind;
pub const DirectoryEntry = types.DirectoryEntry;
pub const Access = types.Access;
pub const Creation = types.Creation;
pub const OpenOptions = types.OpenOptions;
pub const Timestamp = types.Timestamp;
pub const Info = types.Info;

pub const File = @import("file.zig").File(@import("../../core/loop.zig").Loop);
pub const native = @import("native.zig");
pub const path = @import("../../core/path.zig");
pub const EmbeddedFs = @import("EmbeddedFs.zig");
pub const MemoryFs = @import("MemoryFs.zig");
pub const Image = @import("Image.zig");
