//! Platform-independent failures and native diagnostic values.

pub const Error = error{
    OutOfMemory,
    InvalidAlignment,
    SizeOverflow,
    InvalidOptions,
    InvalidAddress,
    Capacity,
    StaleHandle,
    StaleOperation,
    Closing,
    DirectionBusy,
    InvalidResource,
    InvalidState,
    QueueFull,
    WrongThread,
    Busy,
    NativeFailure,
    AddressInUse,
    AddressNotAvailable,
    PermissionDenied,
    TooManyOpenFiles,
    ConnectionRefused,
    ConnectionReset,
    BrokenPipe,
    NotFound,
    AlreadyExists,
    NotSupported,
    BackendUnavailable,
    ExecutorUnavailable,
    Canceled,
    TimedOut,
    UnexpectedEof,
    NoProgress,
};

pub const NativeDomain = enum {
    linux_errno,
    darwin_errno,
    freebsd_errno,
    winsock,
    win32,
    resolver,
};

pub const NativeError = struct { domain: NativeDomain, code: i32 };

/// Native codes are optional: validation and capacity failures have no OS code.
pub const Failure = struct {
    kind: Error,
    native: ?NativeError = null,
};

/// Private driver controls return diagnostics in-band, before cleanup can alter
/// errno or a thread-local Windows last-error value.
pub fn Outcome(comptime T: type) type {
    return union(enum) {
        value: T,
        failure: Failure,

        pub fn unwrap(self: @This()) Error!T {
            return switch (self) {
                .value => |value| value,
                .failure => |failure| failure.kind,
            };
        }
    };
}
