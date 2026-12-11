//! HTTP transport and utility exports on the Zig 0.17 I/O core.

pub const core = @import("io_core");
pub const IoRuntime = core.IoRuntime;
pub const NativeLoop = core.NativeLoop;
pub const Scheduler = core.Scheduler;
pub const Clock = core.Clock;
pub const Runtime = core.Runtime;
pub const Loop = @import("http_loop.zig").Loop;
pub const types = @import("core/types.zig");
pub const Address = types.Address;
pub const IpAddress = types.IpAddress;
pub const IpEndpoint = types.IpEndpoint;
pub const Peer = types.Peer;
pub const Handle = types.Handle;
pub const OpId = types.OpId;
pub const Completion = types.Completion;
pub const SubmitOptions = types.SubmitOptions;
pub const ListenOptions = types.ListenOptions;
pub const CloseOptions = types.CloseOptions;
pub const Backend = types.Backend;
pub const BackendInfo = types.BackendInfo;
pub const Options = types.Options;
pub const ExecutorSelection = types.ExecutorSelection;
pub const Executor = @import("runtime/Executor.zig");
pub const Error = @import("error.zig").Error;
pub const Failure = @import("error.zig").Failure;
pub const NativeError = @import("error.zig").NativeError;
pub const NativeDomain = @import("error.zig").NativeDomain;
pub const sync = @import("native/sync.zig");
pub const fs = struct {
    pub const EmbeddedFs = @import("api/fs/EmbeddedFs.zig");
    pub const MemoryFs = @import("api/fs/MemoryFs.zig");
    pub const Image = @import("api/fs/Image.zig");
    pub const path = @import("core/path.zig");
    pub const Kind = @import("core/file_types.zig").Kind;
    pub const OpenOptions = @import("core/file_types.zig").OpenOptions;
    pub const Info = @import("core/file_types.zig").Info;
};
pub const fmt = @import("fmt.zig");
pub const runtime = @import("native/startup.zig");
pub const now = @import("native/system.zig").now;
pub const wallTimeMs = @import("time.zig").wallTimeMs;
pub const sleepMs = @import("time.zig").sleepMs;
pub const mem = struct {
    pub const Allocator = @import("mem/allocator.zig").Allocator;
    pub const page_allocator = @import("mem/page_allocator.zig");
    pub const bytes = @import("mem/bytes.zig");
};
pub const console = struct {
    pub const write = @import("native/system.zig").writeStdout;
    pub const writeAll = @import("native/system.zig").writeStdoutAll;
    pub const writeError = @import("native/system.zig").writeStderr;
};
pub const testing = struct {
    pub const PollFailure = @import("http_loop.zig").PollFailure;
};

test {
    _ = @import("http_loop.zig");
    _ = @import("time.zig");
}
