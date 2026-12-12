//! Backend selection metadata; this module does not initialize an OS poller.
//!
//! Selection is deterministic for the compilation target, including cross-compilation.
//! Platform eligibility is separate from implementation and runtime availability.
//! No selection here probes kernel features, allocates memory, or falls back silently.
//! All values are owned, immutable metadata and may be shared across threads.

const std = @import("std");
const builtin = @import("builtin");
const epoll = @import("backends/epoll.zig");
const uring = @import("backends/io_uring.zig");
const iocp = @import("backends/iocp.zig");
const kqueue = @import("backends/kqueue.zig");

/// Stable backend identities, independent of OS-specific declarations.
/// `unsupported` identifies a target with no native backend policy, not a fallback poller.
pub const BackendKind = enum(u8) {
    unsupported = 0,
    epoll = 1,
    uring = 2,
    kqueue = 3,
    iocp = 4,
};

/// The backend primitive's notification model, not an implemented Mox operation API.
pub const NotificationModel = enum {
    none,
    readiness,
    completion,
};

/// Exposed cancellation behavior. Even best-effort cancellation must retain operation
/// state and buffers until the operation's terminal completion has been delivered.
pub const CancellationSupport = enum {
    unsupported,
    best_effort,
};

/// Actual Mox implementation capabilities, not a list of hypothetical OS features.
/// `model` describes the named primitive even when `implemented` is false.
/// Eligibility for a target must be checked separately with `compileTimeSupported`.
/// A future initialized backend must additionally probe any optional kernel features.
pub const Capabilities = struct {
    implemented: bool = false,
    model: NotificationModel = .none,
    cancellation: CancellationSupport = .unsupported,
    /// Multiple operations can be submitted through one backend batch API.
    batch_submission: bool = false,
    /// Multiple ready events or completed operations can be collected in one poll.
    batch_completion: bool = false,
};

pub const SelectOptions = struct {
    /// Exact backend identity. Incompatible values fail instead of selecting a fallback.
    forced: ?BackendKind = null,
    /// Require implemented Mox code as well as a matching target OS. Selection alone
    /// still cannot guarantee initialization success or kernel feature availability.
    require_implemented: bool = false,
};

pub const SelectionError = error{
    /// The target OS has no native backend policy, including when a backend is forced.
    UnsupportedPlatform,
    /// The forced identity is incompatible with a supported target OS.
    BackendUnavailable,
    /// Target selection succeeded, but the requested implementation does not exist.
    BackendNotImplemented,
};

/// Desired native poller for the compilation target. This is not a running backend.
/// Linux defaults to io_uring; epoll remains available only by explicit selection.
/// Darwin uses Mox's kqueue policy, irrespective of std.Io's own implementation choice.
pub const native_kind: BackendKind = defaultForOs(builtin.os.tag);

/// Select a backend identity without executing OS calls. By default this permits
/// planning against an unimplemented backend; inspect `capabilities`, or set
/// `require_implemented` before attempting to initialize a real poller.
/// UnsupportedPlatform takes precedence over forced-backend and implementation checks.
pub fn choose(options: SelectOptions) SelectionError!BackendKind {
    return chooseForOs(builtin.os.tag, options);
}

/// Whether this backend's platform contract matches the compilation target OS.
/// This does not claim that code is implemented, linked, or permitted by the running
/// kernel. In particular, a Linux target does not establish io_uring availability.
pub fn compileTimeSupported(kind: BackendKind) bool {
    return supportedOnOs(builtin.os.tag, kind);
}

/// Reports implementations compiled for this target. This does not imply that
/// initialization succeeds, optional kernel features exist, or I/O is runtime-integrated.
pub fn capabilities(kind: BackendKind) Capabilities {
    const implementation_available = switch (kind) {
        .unsupported => false,
        .uring => uring.is_supported,
        .epoll => epoll.is_supported,
        .kqueue => kqueue.is_supported,
        .iocp => iocp.supported,
    };
    return .{
        .implemented = implementation_available,
        .model = switch (kind) {
            .unsupported => .none,
            .epoll, .kqueue => .readiness,
            .uring, .iocp => .completion,
        },
        .cancellation = if (kind == .uring) .best_effort else .unsupported,
        .batch_submission = kind == .uring,
        .batch_completion = kind != .unsupported,
    };
}

fn defaultForOs(os_tag: std.Target.Os.Tag) BackendKind {
    return switch (os_tag) {
        .linux => .uring,
        .windows => .iocp,
        .macos, .ios, .maccatalyst, .tvos, .visionos, .watchos => .kqueue,
        .freebsd, .openbsd, .netbsd, .dragonfly => .kqueue,
        // DriverKit has a different execution environment from Darwin user space.
        else => .unsupported,
    };
}

fn supportedOnOs(os_tag: std.Target.Os.Tag, kind: BackendKind) bool {
    return switch (kind) {
        .unsupported => false,
        .epoll, .uring => os_tag == .linux,
        .kqueue => defaultForOs(os_tag) == .kqueue,
        .iocp => os_tag == .windows,
    };
}

fn chooseForOs(os_tag: std.Target.Os.Tag, options: SelectOptions) SelectionError!BackendKind {
    const default_kind = defaultForOs(os_tag);
    if (default_kind == .unsupported) {
        return error.UnsupportedPlatform;
    }

    const kind = options.forced orelse default_kind;
    if (!supportedOnOs(os_tag, kind)) {
        return error.BackendUnavailable;
    }
    if (options.require_implemented and !capabilities(kind).implemented) {
        return error.BackendNotImplemented;
    }
    return kind;
}

test "Linux defaults to uring and permits explicitly forced epoll" {
    try std.testing.expectEqual(BackendKind.uring, try chooseForOs(.linux, .{}));
    try std.testing.expectEqual(
        BackendKind.uring,
        try chooseForOs(.linux, .{ .forced = .uring }),
    );
    try std.testing.expectEqual(
        BackendKind.epoll,
        try chooseForOs(.linux, .{ .forced = .epoll }),
    );
}

test "Windows selects IOCP without importing platform-specific constants" {
    try std.testing.expectEqual(BackendKind.iocp, try chooseForOs(.windows, .{}));
    try std.testing.expectEqual(
        BackendKind.iocp,
        try chooseForOs(.windows, .{ .forced = .iocp }),
    );
}

test "Darwin user space selects kqueue rather than a standard library backend" {
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.macos, .{}));
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.ios, .{}));
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.maccatalyst, .{}));
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.tvos, .{}));
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.visionos, .{}));
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.watchos, .{}));
}

test "BSD targets select kqueue" {
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.freebsd, .{}));
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.openbsd, .{}));
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.netbsd, .{}));
    try std.testing.expectEqual(BackendKind.kqueue, try chooseForOs(.dragonfly, .{}));
    try std.testing.expectEqual(
        BackendKind.kqueue,
        try chooseForOs(.macos, .{ .forced = .kqueue }),
    );
}

test "forcing a backend for another platform fails without fallback" {
    try std.testing.expectError(
        error.BackendUnavailable,
        chooseForOs(.windows, .{ .forced = .uring }),
    );
    try std.testing.expectError(
        error.BackendUnavailable,
        chooseForOs(.linux, .{ .forced = .iocp }),
    );
    try std.testing.expectError(
        error.BackendUnavailable,
        chooseForOs(.macos, .{ .forced = .epoll }),
    );
    try std.testing.expectError(
        error.BackendUnavailable,
        chooseForOs(.linux, .{ .forced = .kqueue }),
    );
}

test "unsupported is not a selectable fallback on a supported platform" {
    try std.testing.expectError(
        error.BackendUnavailable,
        chooseForOs(.linux, .{ .forced = .unsupported }),
    );
}

test "unsupported targets fail including forced selections" {
    try std.testing.expectError(error.UnsupportedPlatform, chooseForOs(.freestanding, .{}));
    try std.testing.expectError(error.UnsupportedPlatform, chooseForOs(.wasi, .{}));
    try std.testing.expectError(error.UnsupportedPlatform, chooseForOs(.driverkit, .{}));
    try std.testing.expectError(
        error.UnsupportedPlatform,
        chooseForOs(.freestanding, .{ .forced = .epoll, .require_implemented = true }),
    );
}

test "implemented backend selection requires compiled poller code" {
    if (uring.is_supported) {
        try std.testing.expectEqual(BackendKind.uring, try chooseForOs(.linux, .{
            .forced = .uring,
            .require_implemented = true,
        }));
    } else {
        try std.testing.expectError(error.BackendNotImplemented, chooseForOs(.linux, .{
            .forced = .uring,
            .require_implemented = true,
        }));
    }
    if (capabilities(native_kind).implemented) {
        try std.testing.expectEqual(native_kind, try choose(.{ .require_implemented = true }));
    } else {
        try std.testing.expectError(error.BackendNotImplemented, choose(.{ .require_implemented = true }));
    }
}

test "platform mismatch takes precedence over implementation availability" {
    try std.testing.expectError(
        error.BackendUnavailable,
        chooseForOs(.windows, .{ .forced = .epoll, .require_implemented = true }),
    );
}

test "capabilities report compiled pollers without overstating integration" {
    try std.testing.expectEqualDeep(
        Capabilities{ .implemented = epoll.is_supported, .model = .readiness, .batch_completion = true },
        capabilities(.epoll),
    );
    try std.testing.expectEqualDeep(
        Capabilities{ .implemented = kqueue.is_supported, .model = .readiness, .batch_completion = true },
        capabilities(.kqueue),
    );
    try std.testing.expectEqualDeep(
        Capabilities{
            .implemented = uring.is_supported,
            .model = .completion,
            .cancellation = .best_effort,
            .batch_submission = true,
            .batch_completion = true,
        },
        capabilities(.uring),
    );
    try std.testing.expectEqualDeep(
        Capabilities{ .implemented = iocp.supported, .model = .completion, .batch_completion = true },
        capabilities(.iocp),
    );
    try std.testing.expectEqualDeep(Capabilities{}, capabilities(.unsupported));
}

test "native policy and support predicates are evaluated for the compilation target" {
    try std.testing.expectEqual(defaultForOs(builtin.os.tag), native_kind);
    try std.testing.expectEqual(builtin.os.tag == .linux, compileTimeSupported(.epoll));
    try std.testing.expectEqual(builtin.os.tag == .linux, compileTimeSupported(.uring));
    try std.testing.expectEqual(builtin.os.tag == .windows, compileTimeSupported(.iocp));
    try std.testing.expectEqual(native_kind == .kqueue, compileTimeSupported(.kqueue));
    try std.testing.expect(!compileTimeSupported(.unsupported));
}

test "public selection agrees with compile-time policy on native and unsupported targets" {
    const selected = choose(.{});
    const expected = chooseForOs(builtin.os.tag, .{});

    try std.testing.expectEqual(expected, selected);
    try std.testing.expectEqual(
        chooseForOs(builtin.os.tag, .{ .forced = .uring }),
        choose(.{ .forced = .uring }),
    );
    try std.testing.expectEqual(
        chooseForOs(builtin.os.tag, .{ .require_implemented = true }),
        choose(.{ .require_implemented = true }),
    );
}
