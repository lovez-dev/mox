//! Winsock and Win32 codes are separate diagnostic domains.

const Error = @import("../../error.zig").Error;

pub fn winsock(code: i32) Error {
    return switch (code) {
        10013 => error.PermissionDenied,
        10024 => error.TooManyOpenFiles,
        10048 => error.AddressInUse,
        10049 => error.AddressNotAvailable,
        10061 => error.ConnectionRefused,
        10054 => error.ConnectionReset,
        10058 => error.BrokenPipe,
        10043, 10045, 10047 => error.NotSupported,
        else => error.NativeFailure,
    };
}

pub fn win32(code: i32) Error {
    return switch (code) {
        4 => error.TooManyOpenFiles,
        5 => error.PermissionDenied,
        2, 3 => error.NotFound,
        80, 183 => error.AlreadyExists,
        109, 232, 233 => error.BrokenPipe,
        50 => error.NotSupported,
        1225 => error.ConnectionRefused,
        64 => error.ConnectionReset,
        else => error.NativeFailure,
    };
}
