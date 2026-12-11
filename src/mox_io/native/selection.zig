//! Target-specific driver factories and initialization-only backend selection.
//!
//! A prepared selection fixes both the memory layout and the driver identity.
//! Drivers are initialized inside the Loop's backing allocation and never move.

const builtin = @import("builtin");
const t = @import("../core/types.zig");
const Driver = @import("../core/driver.zig").Driver;
const protocol = @import("../core/protocol.zig");
const Arena = @import("../mem/Arena.zig");
const Layout = @import("../mem/layout.zig").Layout;
const Error = @import("../error.zig").Error;

const Factory = struct {
    kind: t.Backend,
    layout: *const fn (*Layout, t.Options) Error!void,
    init: *const fn (*Arena, t.Options, []protocol.Request) Error!Driver,
};

fn factory(comptime Native: type, comptime kind: t.Backend) *const Factory {
    const adapter = struct {
        fn layout(sizer: *Layout, options: t.Options) Error!void {
            try sizer.add(Native, 1);
            try Native.layout(sizer, options);
        }

        fn init(arena: *Arena, options: t.Options, requests: []protocol.Request) Error!Driver {
            const native = &(try arena.allocate(Native, 1))[0];
            try native.init(arena, options, requests);
            return Driver.bind(Native, native);
        }

        const value: Factory = .{ .kind = kind, .layout = layout, .init = init };
    };
    return &adapter.value;
}

pub const Backend = struct {
    selected: *const Factory,
    driver: Driver = undefined,
    info: t.BackendInfo,

    /// Resolve the target backend before sizing backing storage. Only auto may select
    /// a fallback; runtime I/O failures never migrate active requests to another driver.
    pub fn prepare(options: t.Options) Error!Backend {
        const selection = switch (builtin.os.tag) {
            .windows => blk: {
                if (options.backend != .auto and options.backend != .iocp) {
                    return error.BackendUnavailable;
                }
                break :blk factory(@import("windows/Iocp.zig"), .iocp);
            },
            .linux => blk: {
                const Epoll = @import("linux/epoll_backend.zig").Driver;
                const Uring = @import("linux/Uring.zig");
                switch (options.backend) {
                    .epoll => break :blk factory(Epoll, .epoll),
                    .uring => {
                        if (!Uring.supportsCapacity(options)) {
                            return error.Capacity;
                        }
                        break :blk factory(Uring, .uring);
                    },
                    .auto => {
                        if (!Uring.supportsCapacity(options)) {
                            return .{
                                .selected = factory(Epoll, .epoll),
                                .info = .{ .selected = .epoll, .fallback = .capacity_limit },
                            };
                        }
                        if (try Uring.probe()) {
                            break :blk factory(Uring, .uring);
                        }
                        return .{
                            .selected = factory(Epoll, .epoll),
                            .info = .{ .selected = .epoll, .fallback = .unavailable },
                        };
                    },
                    else => return error.BackendUnavailable,
                }
            },
            .macos, .freebsd => blk: {
                if (options.backend != .auto and options.backend != .kqueue) {
                    return error.BackendUnavailable;
                }
                break :blk factory(@import("unix/bsd/kqueue_backend.zig").Driver, .kqueue);
            },
            else => return error.BackendUnavailable,
        };
        return .{
            .selected = selection,
            .info = .{ .selected = selection.kind },
        };
    }

    pub fn layout(sizer: *Layout, options: t.Options) Error!void {
        const prepared = try prepare(options);
        try prepared.layoutPrepared(sizer, options);
    }

    pub fn layoutPrepared(self: *const Backend, sizer: *Layout, options: t.Options) Error!void {
        try self.selected.layout(sizer, options);
    }

    /// Allocate native state in the caller arena using the prepared factory. Backend,
    /// request slices and arena bytes remain stable through driver destruction.
    pub fn init(
        self: *Backend,
        arena: *Arena,
        options: t.Options,
        requests: []protocol.Request,
    ) Error!void {
        self.driver = try self.selected.init(arena, options, requests);
    }
};

/// Probe only availability; an explicit selection is still validated at init.
pub fn probe(kind: t.Backend) Error!bool {
    return switch (builtin.os.tag) {
        .windows => kind == .auto or kind == .iocp,
        .linux => switch (kind) {
            .auto, .epoll => true,
            .uring => try @import("linux/Uring.zig").probe(),
            else => false,
        },
        .macos, .freebsd => kind == .auto or kind == .kqueue,
        else => false,
    };
}
