//! Semantic classification for this platform's errno values.

const Error = @import("../../error.zig").Error;

pub fn classify(code: i32) Error {
    return switch (code) {
        1, 13 => error.PermissionDenied,
        23, 24 => error.TooManyOpenFiles,
        98 => error.AddressInUse,
        99 => error.AddressNotAvailable,
        111 => error.ConnectionRefused,
        104 => error.ConnectionReset,
        32 => error.BrokenPipe,
        2 => error.NotFound,
        17 => error.AlreadyExists,
        95 => error.NotSupported,
        else => error.NativeFailure,
    };
}
