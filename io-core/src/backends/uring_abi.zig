//! Project-owned Linux io_uring UAPI. No standard-library OS types are used.

pub const Sqe = extern struct {
    opcode: u8 = 0,
    flags: u8 = 0,
    /// Linux sqe->ioprio; for RECV this carries recv/send modifier bits.
    priority: u16 = 0,
    fd: i32 = -1,
    offset: u64 = 0,
    address: u64 = 0,
    length: u32 = 0,
    operation_flags: u32 = 0,
    user_data: u64 = 0,
    buffer_index: u16 = 0,
    personality: u16 = 0,
    splice_fd: i32 = 0,
    address3: u64 = 0,
    reserved: u64 = 0,
};

pub const Cqe = extern struct { user_data: u64, result: i32, flags: u32 };

pub const SqOffsets = extern struct {
    head: u32 = 0,
    tail: u32 = 0,
    mask: u32 = 0,
    entries: u32 = 0,
    flags: u32 = 0,
    dropped: u32 = 0,
    array: u32 = 0,
    reserved: u32 = 0,
    user_address: u64 = 0,
};

pub const CqOffsets = extern struct {
    head: u32 = 0,
    tail: u32 = 0,
    mask: u32 = 0,
    entries: u32 = 0,
    overflow: u32 = 0,
    completions: u32 = 0,
    flags: u32 = 0,
    reserved: u32 = 0,
    user_address: u64 = 0,
};

pub const Parameters = extern struct {
    sq_entries: u32 = 0,
    cq_entries: u32 = 0,
    flags: u32 = 0,
    cpu: u32 = 0,
    idle: u32 = 0,
    features: u32 = 0,
    worker_fd: u32 = 0,
    reserved: [3]u32 = @splat(0),
    sq: SqOffsets = .{},
    cq: CqOffsets = .{},
};

pub const ProbeOp = extern struct {
    opcode: u8 = 0,
    reserved: u8 = 0,
    flags: u16 = 0,
    reserved2: u32 = 0,
};

/// The kernel fills at most 64 operations. The named TCP and wake opcodes are required.
pub const Probe = extern struct {
    last: u8 = 0,
    length: u8 = 0,
    reserved: u16 = 0,
    reserved2: [3]u32 = @splat(0),
    operations: [64]ProbeOp = @splat(.{}),
};

pub const Timespec = extern struct { seconds: i64, nanoseconds: i64 };

pub const WaitArguments = extern struct {
    signal_mask: u64 = 0,
    signal_mask_size: u32 = 0,
    reserved: u32 = 0,
    timeout: u64 = 0,
};

pub const op_nop: u8 = 0;
pub const op_poll_add: u8 = 6;
pub const op_accept: u8 = 13;
pub const op_async_cancel: u8 = 14;
pub const op_connect: u8 = 16;
pub const op_send: u8 = 26;
pub const op_recv: u8 = 27;

/// IORING_RECVSEND_POLL_FIRST (Linux 5.19+), in SQE ioprio, not msg_flags.
/// Arm internal poll before receiving; readiness still permits immediate transfer.
pub const recvsend_poll_first: u16 = 1 << 0;

pub const setup_cqsize: u32 = 1 << 3;
pub const setup_coop_taskrun: u32 = 1 << 8;
pub const setup_taskrun_flag: u32 = 1 << 9;
pub const setup_single_issuer: u32 = 1 << 12;
pub const setup_defer_taskrun: u32 = 1 << 13;
pub const sq_cq_overflow: u32 = 1 << 1;
pub const sq_taskrun: u32 = 1 << 2;
pub const feature_single_mmap: u32 = 1 << 0;
pub const feature_nodrop: u32 = 1 << 1;
pub const feature_ext_arg: u32 = 1 << 8;
/// Linux 6.15+: permits ENTER_NO_IOWAIT for network completion waits.
pub const feature_no_iowait: u32 = 1 << 17;
pub const enter_getevents: u32 = 1 << 0;
pub const enter_ext_arg: u32 = 1 << 3;
pub const enter_no_iowait: u32 = 1 << 7;
pub const register_probe: u32 = 8;
pub const probe_op_supported: u16 = 1;
pub const cqe_more: u32 = 1 << 1;
pub const offset_sq_ring: usize = 0;
pub const offset_cq_ring: usize = 0x08000000;
pub const offset_sqes: usize = 0x10000000;

comptime {
    if (@sizeOf(Sqe) != 64 or @alignOf(Sqe) != 8 or
        @offsetOf(Sqe, "priority") != 2 or
        @offsetOf(Sqe, "fd") != 4 or @offsetOf(Sqe, "offset") != 8 or
        @offsetOf(Sqe, "address") != 16 or @offsetOf(Sqe, "length") != 24 or
        @offsetOf(Sqe, "operation_flags") != 28 or @offsetOf(Sqe, "user_data") != 32 or
        @offsetOf(Sqe, "buffer_index") != 40 or @offsetOf(Sqe, "address3") != 48 or
        @offsetOf(Sqe, "reserved") != 56 or @sizeOf(Cqe) != 16 or
        @offsetOf(Cqe, "result") != 8 or @offsetOf(Cqe, "flags") != 12 or
        @sizeOf(SqOffsets) != 40 or @offsetOf(SqOffsets, "array") != 24 or
        @offsetOf(SqOffsets, "user_address") != 32 or @sizeOf(CqOffsets) != 40 or
        @offsetOf(CqOffsets, "completions") != 20 or
        @offsetOf(CqOffsets, "user_address") != 32 or @sizeOf(Parameters) != 120 or
        @offsetOf(Parameters, "features") != 20 or @offsetOf(Parameters, "sq") != 40 or
        @offsetOf(Parameters, "cq") != 80 or @sizeOf(ProbeOp) != 8 or
        @offsetOf(ProbeOp, "flags") != 2 or @sizeOf(Probe) != 528 or
        @offsetOf(Probe, "operations") != 16 or @sizeOf(Timespec) != 16 or
        @offsetOf(Timespec, "nanoseconds") != 8 or @sizeOf(WaitArguments) != 24 or
        @offsetOf(WaitArguments, "signal_mask_size") != 8 or
        @offsetOf(WaitArguments, "timeout") != 16)
    {
        @compileError("io_uring UAPI layout mismatch (64-bit Linux required)");
    }
}
