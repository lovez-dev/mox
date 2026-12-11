//! Stable completion-based I/O, runtime, filesystem and allocation interfaces.

pub const mem = struct {
    pub const Allocator = @import("mem/allocator.zig").Allocator;
    pub const Allocation = @import("mem/allocator.zig").Allocation;
    pub const TrackingAllocator = @import("mem/Tracking.zig");
    pub const SharedTrackingAllocator = @import("mem/SharedTracking.zig");
    pub const page_allocator = @import("mem/page_allocator.zig");
    pub const Arena = @import("mem/Arena.zig");
    pub const bytes = @import("mem/bytes.zig");
};

pub const runtime = @import("native/startup.zig");

pub const types = @import("core/types.zig");

pub const Address = types.Address;
pub const IpAddress = types.IpAddress;
pub const IpEndpoint = types.IpEndpoint;
pub const Peer = types.Peer;
pub const Error = @import("error.zig").Error;
pub const Failure = @import("error.zig").Failure;
pub const NativeError = @import("error.zig").NativeError;
pub const NativeDomain = @import("error.zig").NativeDomain;
pub const Capabilities = @import("core/protocol.zig").Capabilities;

pub const Backend = types.Backend;

/// Probe support without suppressing allocation or other resource failures.
pub const probeBackend = @import("native/selection.zig").probe;

pub const BackendInfo = types.BackendInfo;
pub const Stats = @import("core/stats.zig").Stats;

pub const Options = types.Options;
pub const Executor = @import("runtime/Executor.zig");

pub const ExecutorSelection = types.ExecutorSelection;
pub const Loop = @import("core/loop.zig").Loop;
pub const Runtime = @import("runtime/owners.zig").Runtime(Loop);
pub const Clock = @import("core/Clock.zig");

/// Fresh monotonic nanoseconds, suitable for absolute operation deadlines.
pub const now = @import("native/system.zig").now;

pub const console = struct {
    pub const write = @import("native/system.zig").writeStdout;
    pub const writeError = @import("native/system.zig").writeStderr;
};

pub const sync = @import("native/sync.zig");

pub const fs = @import("api/fs/root.zig");

pub const Handle = types.Handle;
pub const OpId = types.OpId;
pub const Completion = types.Completion;
pub const SubmitOptions = types.SubmitOptions;
pub const ListenOptions = types.ListenOptions;
pub const CloseOptions = types.CloseOptions;
pub const AdoptOptions = types.AdoptOptions;
pub const Socket = net.Socket;
pub const File = fs.File;
pub const Dial = net.Dial;
pub const Udp = net.Udp;
pub const Stream = @import("api/stream.zig").Stream(Loop);
pub const Group = @import("api/group.zig").Group(Loop);
pub const Dispatcher = @import("api/dispatch.zig").Dispatcher(Loop);
pub const GroupEntry = @import("api/group.zig").Entry;
pub const GroupMode = @import("api/group.zig").Mode;
pub const Pipe = @import("api/Pipe.zig");
pub const process = @import("api/process.zig");

pub const net = struct {
    pub const Resolve = @import("api/net/Resolve.zig");
    pub const Dial = @import("api/net/dial.zig").Dial(Loop);
    pub const SocketOption = @import("core/socket_options.zig").Option;
    pub const Shutdown = @import("core/socket_options.zig").Shutdown;
    pub const Socket = @import("api/net/socket.zig").Socket(Loop);
    pub const Udp = @import("api/net/udp.zig").Udp(Loop);
};

pub const fmt = @import("fmt.zig");

/// Deterministic driver injection and white-box fixtures are not a production API.
pub const testing = if (@import("builtin").is_test) @import("testing.zig") else struct {};

test {
    _ = @import("core/inbox.zig");
    _ = @import("core/loop.zig");
    _ = @import("testing.zig");
    if (@import("builtin").os.tag == .linux) _ = @import("native/unix/pipe.zig");
}
