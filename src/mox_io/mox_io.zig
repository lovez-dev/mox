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

pub const runtime = struct {
    pub const panic = @import("bootstrap/panic.zig");
    pub const Boot = @import("bootstrap/entry.zig").Boot;
    pub const memory = @import("bootstrap/builtins.zig");
};

pub const types = @import("types.zig");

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
pub const probeBackend = @import("platform.zig").probe;

pub const BackendInfo = types.BackendInfo;
pub const Stats = @import("stats.zig").Stats;

pub const Options = types.Options;
pub const Executor = @import("executor/Executor.zig");

pub const ExecutorSelection = types.ExecutorSelection;
pub const Loop = @import("loop.zig").Loop;
pub const Runtime = @import("runtime/pool.zig").Runtime(Loop);
pub const Clock = @import("time/Clock.zig");

/// Fresh monotonic nanoseconds, suitable for absolute operation deadlines.
pub const now = @import("system.zig").now;

pub const console = struct {
    pub const write = @import("system.zig").writeStdout;
    pub const writeError = @import("system.zig").writeStderr;
};

pub const sync = struct {
    pub const Thread = @import("sync/thread.zig").Thread;
    pub const Mutex = @import("sync/mutex.zig").Mutex;
    pub const Condition = @import("sync/condition.zig").Condition;
};

pub const fs = @import("fs/root.zig");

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
pub const Stream = @import("io/stream.zig").Stream(Loop);
pub const Group = @import("io/group.zig").Group(Loop);
pub const Dispatcher = @import("io/dispatch.zig").Dispatcher(Loop);
pub const GroupEntry = @import("io/group.zig").Entry;
pub const GroupMode = @import("io/group.zig").Mode;
pub const Pipe = @import("io/Pipe.zig");
pub const process = @import("process.zig");

pub const net = struct {
    pub const Resolve = @import("net/Resolve.zig");
    pub const Dial = @import("net/dial.zig").Dial(Loop);
    pub const SocketOption = @import("net/options.zig").Option;
    pub const Shutdown = @import("net/options.zig").Shutdown;
    pub const Socket = @import("net/socket.zig").Socket(Loop);
    pub const Udp = @import("net/udp.zig").Udp(Loop);
};

pub const fmt = @import("fmt/number.zig");

/// Deterministic driver injection and white-box fixtures are not a production API.
pub const testing = if (@import("builtin").is_test) @import("testing.zig") else struct {};

test {
    _ = @import("loop.zig");
    _ = @import("testing.zig");
}
