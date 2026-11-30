//! Public I/O values and Loop configuration.

const values = @import("core/values.zig");

pub const Address = values.Address;
pub const IpAddress = @import("net/address.zig").IpAddress;
pub const IpEndpoint = @import("net/address.zig").IpEndpoint;

pub const Peer = values.Peer;
pub const FileOpenOptions = values.FileOpenOptions;
pub const FileInfo = values.FileInfo;
pub const none = values.none;
pub const invalid_native = values.invalid_native;
pub const Handle = values.Handle;
pub const OpId = values.OpId;
pub const invalid_handle = values.invalid_handle;
pub const ResourceKind = values.ResourceKind;
pub const Kind = values.Kind;
pub const Work = values.Work;
pub const Status = values.Status;
pub const Connection = values.Connection;
pub const SubmitOptions = values.SubmitOptions;
pub const Wait = values.Wait;
pub const CancelResult = values.CancelResult;
pub const CloseMode = values.CloseMode;
pub const Completion = values.Completion;

/// Selection is resolved once during initialization; explicit backends never fall back.
pub const Backend = enum { auto, iocp, epoll, uring, kqueue };

pub const BackendInfo = struct {
    selected: Backend,
    fallback: ?enum { unavailable, capacity_limit } = null,
};

/// Disabled by default. Loop-owned threads use its arena; shared executors outlive the Loop.
pub const ExecutorSelection = union(enum) {
    disabled,
    threads: u32,
    shared: *@import("executor/Executor.zig"),
};

/// Backlog is a positive, signed-32-bit native queue bound.
pub const ListenOptions = struct { backlog: u32 = 128 };
/// cancel requests termination of borrowers; drain lets admitted work finish.
/// Both defer native release and handle reuse until retirement and close delivery.
pub const CloseOptions = struct { mode: CloseMode = .cancel, tag: usize = 0 };

/// Adoption transfers native ownership only after attachment succeeds.
pub const AdoptOptions = struct { connected: bool = false };

/// Fixed capacities are chosen at initialization and never grow implicitly.
/// Larger pools trade reserved memory for admission capacity; saturation returns an
/// error rather than allocating on the hot path. events bounds each scratch batch.
pub const Options = struct {
    backend: Backend = .auto,
    operations: u32 = 1024,
    resources: u32 = 256,
    events: u32 = 64,
    inbox: u32 = 256,
    executor: ExecutorSelection = .disabled,
    path_capacity: u32 = 4096,

    /// io_uring only: register resource descriptors; unsupported kernels fall back.
    /// Fixed registration adds a kernel reference per attached descriptor and a bounded
    /// table; detach must remove that reference after all borrowers retire.
    uring_fixed_files: bool = false,
};
