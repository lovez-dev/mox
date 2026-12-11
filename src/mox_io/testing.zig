//! Internal fixtures exported only in test compilations.

pub const Loop = @import("core/loop.zig").Engine;

pub fn Runtime(comptime Backend: type) type {
    return @import("runtime/owners.zig").Runtime(Loop(Backend));
}

pub const Stream = @import("api/stream.zig").Stream;
pub const Group = @import("api/group.zig").Group;
pub const Dispatcher = @import("api/dispatch.zig").Dispatcher;
pub const Socket = @import("api/net/socket.zig").Socket;
pub const Udp = @import("api/net/udp.zig").Udp;
pub const Dial = @import("api/net/dial.zig").Dial;
pub const File = @import("api/fs/file.zig").File;
pub const protocol = @import("core/protocol.zig");
pub const Layout = @import("mem/layout.zig").Layout;
pub const Queue = @import("core/queue.zig").Queue;
pub const ReadinessDriver = @import("native/readiness.zig").Driver;
pub const system = @import("native/system.zig");
pub const errors = @import("error.zig");
pub const error_mappings = @import("native/error_mapping.zig");

pub const drivers = struct {
    pub const Iocp = @import("native/windows/Iocp.zig");
    pub const Epoll = @import("native/linux/epoll_backend.zig").Driver;
    pub const Uring = @import("native/linux/Uring.zig");
    pub const Kqueue = @import("native/unix/bsd/kqueue_backend.zig").Driver;
};

pub const DefaultBackend = switch (@import("builtin").os.tag) {
    .windows => drivers.Iocp,
    .linux => drivers.Epoll,
    .macos, .freebsd => drivers.Kqueue,
    else => @compileError("unsupported operating system"),
};

pub const AddressCodec = @import("native/address_codec.zig").Codec;
pub const AddressProfile = @import("native/address_codec.zig").Profile;

/// One-shot poll failure injection for owner-thread tests. The fixture and observer context
/// must remain alive until the hook fires or is removed; remove an untriggered fixture before
/// destroying its Loop. A triggered fixture no longer borrows the Loop and may be deinitialized
/// after Loop teardown.
pub const PollFailure = struct {
    pub const Options = struct {
        failure: errors.Failure = .{ .kind = error.NativeFailure },
        on_poll: ?Observer = null,
    };

    pub const Observer = struct {
        context: ?*anyopaque,
        /// Observe owner-thread state without reentering the Loop or modifying this fixture.
        run: *const fn (?*anyopaque) void,
    };

    loop: ?*@import("core/loop.zig").Loop = null,
    failure: errors.Failure = .{ .kind = error.NativeFailure },
    observer: ?Observer = null,
    did_fire: bool = false,

    /// Install on an initialized Loop from its owner thread. The fixture must stay at this address
    /// until triggered or deinitialized. An occupied hook is left unchanged and returns Busy.
    pub fn install(
        self: *PollFailure,
        loop: *@import("core/loop.zig").Loop,
        options: Options,
    ) errors.Error!void {
        _ = try loop.backendInfo();
        if (self.loop != null) {
            return error.InvalidState;
        }
        if (loop.driver.test_poll_hook != null) {
            return error.Busy;
        }

        self.loop = loop;
        self.failure = options.failure;
        self.observer = options.on_poll;
        self.did_fire = false;
        loop.driver.test_poll_hook = .{ .context = self, .run = fire };
    }

    /// Report whether this fixture has supplied its configured poll failure.
    pub fn fired(self: *const PollFailure) bool {
        return self.did_fire;
    }

    /// Remove an untriggered hook from its owner thread before destroying the Loop.
    /// After firing this does not access the Loop; repeated calls have no effect.
    pub fn deinit(self: *PollFailure) void {
        if (self.did_fire) {
            return;
        }
        const loop = self.loop orelse return;
        if (loop.driver.test_poll_hook) |hook| {
            if (hook.context == @as(?*anyopaque, self)) {
                loop.driver.test_poll_hook = null;
            }
        }
        self.loop = null;
        self.observer = null;
    }

    fn fire(raw: ?*anyopaque) errors.Failure {
        const self: *PollFailure = @ptrCast(@alignCast(raw.?));
        const failure = self.failure;
        const observer = self.observer;
        self.loop = null;
        self.observer = null;
        self.did_fire = true;
        if (observer) |callback| {
            callback.run(callback.context);
        }
        return failure;
    }
};

fn cleanupTestLoop(loop: *@import("core/loop.zig").Loop) void {
    if (!loop.initialized) {
        return;
    }
    loop.shutdown() catch @panic("test Loop shutdown failed");
    const deadline = loop.now() + 5_000_000_000;
    var completions: [4]@import("core/types.zig").Completion = undefined;
    while (loop.stats().active_operations != 0 or loop.stats().active_resources != 0 or
        loop.stats().completions_queued != 0)
    {
        if (loop.now() >= deadline) {
            @panic("test Loop cleanup timed out");
        }
        _ = loop.poll(&completions, .{ .until = deadline }) catch
            @panic("test Loop cleanup poll failed");
    }
    loop.deinit() catch @panic("test Loop cleanup failed");
    const memory = loop.stats().memory;
    @import("std").testing.expectEqual(@as(usize, 0), memory.live_bytes) catch
        @panic("test Loop retained live bytes");
    @import("std").testing.expectEqual(@as(usize, 0), memory.live_reserved_bytes) catch
        @panic("test Loop retained backing bytes");
}

test "poll failure is one shot, preserves diagnostics and leaves queued timer results" {
    const std = @import("std");
    const NativeLoop = @import("core/loop.zig").Loop;
    var loop: NativeLoop = undefined;
    try loop.init(@import("mem/page_allocator.zig").allocator(), .{
        .operations = 1,
        .resources = 1,
        .events = 1,
        .executor = .disabled,
    });
    defer cleanupTestLoop(&loop);

    const timer_id = try loop.sleepUntil(loop.now(), 41);
    var ignored: [1]@import("core/types.zig").Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try loop.poll(&.{}, .none));
    try std.testing.expectEqual(@as(usize, 1), loop.stats().completions_queued);
    const capabilities = loop.capabilities();

    const Observation = struct {
        fixture: *PollFailure,
        calls: usize = 0,
        saw_fired: bool = false,

        fn observe(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.saw_fired = self.fixture.fired();
        }
    };
    var fixture: PollFailure = .{};
    var observed: Observation = .{ .fixture = &fixture };
    defer fixture.deinit();
    const expected: errors.Failure = .{
        .kind = error.NativeFailure,
        .native = .{ .domain = .linux_errno, .code = 5 },
    };
    try fixture.install(&loop, .{
        .failure = expected,
        .on_poll = .{ .context = &observed, .run = Observation.observe },
    });
    try std.testing.expectEqualDeep(capabilities, loop.capabilities());
    try std.testing.expectError(error.NativeFailure, loop.poll(&ignored, .none));
    try std.testing.expect(fixture.fired());
    try std.testing.expectEqual(@as(usize, 1), observed.calls);
    try std.testing.expect(observed.saw_fired);
    try std.testing.expectEqualDeep(expected, loop.failure().?);
    try std.testing.expectEqual(@as(usize, 1), loop.stats().completions_queued);

    try std.testing.expectEqual(@as(usize, 1), try loop.poll(&ignored, .none));
    try std.testing.expectEqualDeep(timer_id, ignored[0].id.?);
    try std.testing.expectEqual(.ok, ignored[0].status);
    try std.testing.expectEqual(@as(usize, 1), observed.calls);
    try loop.deinit();
    const memory = loop.stats().memory;
    try std.testing.expectEqual(@as(usize, 0), memory.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), memory.live_reserved_bytes);
}

test "deinitializing an untriggered fixture restores normal polling" {
    const std = @import("std");
    const NativeLoop = @import("core/loop.zig").Loop;
    var loop: NativeLoop = undefined;
    try loop.init(@import("mem/page_allocator.zig").allocator(), .{
        .operations = 1,
        .resources = 1,
        .events = 1,
        .executor = .disabled,
    });
    defer cleanupTestLoop(&loop);

    var fixture: PollFailure = .{};
    defer fixture.deinit();
    try fixture.install(&loop, .{});
    fixture.deinit();
    fixture.deinit();
    try std.testing.expect(!fixture.fired());
    try std.testing.expectEqual(@as(usize, 0), try loop.poll(&.{}, .none));

    try loop.deinit();
    const memory = loop.stats().memory;
    try std.testing.expectEqual(@as(usize, 0), memory.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), memory.live_reserved_bytes);
}

test "a second fixture cannot replace an installed poll failure" {
    const std = @import("std");
    const NativeLoop = @import("core/loop.zig").Loop;
    var loop: NativeLoop = undefined;
    try loop.init(@import("mem/page_allocator.zig").allocator(), .{
        .operations = 1,
        .resources = 1,
        .events = 1,
        .executor = .disabled,
    });
    defer cleanupTestLoop(&loop);

    var first: PollFailure = .{};
    defer first.deinit();
    var second: PollFailure = .{};
    defer second.deinit();
    try first.install(&loop, .{});
    try std.testing.expectError(error.InvalidState, first.install(&loop, .{
        .failure = .{ .kind = error.NotSupported },
    }));
    try std.testing.expectError(error.Busy, second.install(&loop, .{}));
    try std.testing.expectError(error.NativeFailure, loop.poll(&.{}, .none));
    try std.testing.expect(first.fired());
    try std.testing.expect(!second.fired());

    try loop.deinit();
    const memory = loop.stats().memory;
    try std.testing.expectEqual(@as(usize, 0), memory.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), memory.live_reserved_bytes);
}

test "late deinit after firing does not remove a later installation" {
    const std = @import("std");
    const NativeLoop = @import("core/loop.zig").Loop;
    var loop: NativeLoop = undefined;
    try loop.init(@import("mem/page_allocator.zig").allocator(), .{
        .operations = 1,
        .resources = 1,
        .events = 1,
        .executor = .disabled,
    });
    defer cleanupTestLoop(&loop);

    var first: PollFailure = .{};
    defer first.deinit();
    try first.install(&loop, .{});
    try std.testing.expectError(error.NativeFailure, loop.poll(&.{}, .none));
    try std.testing.expect(first.fired());

    var second: PollFailure = .{};
    defer second.deinit();
    try second.install(&loop, .{});
    first.deinit();
    try std.testing.expectError(error.NativeFailure, loop.poll(&.{}, .none));
    try std.testing.expect(second.fired());

    try loop.deinit();
    const memory = loop.stats().memory;
    try std.testing.expectEqual(@as(usize, 0), memory.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), memory.live_reserved_bytes);
}

test "a fired fixture can be installed again with a fresh failure" {
    const std = @import("std");
    const NativeLoop = @import("core/loop.zig").Loop;
    var loop: NativeLoop = undefined;
    try loop.init(@import("mem/page_allocator.zig").allocator(), .{
        .operations = 1,
        .resources = 1,
        .events = 1,
        .executor = .disabled,
    });
    defer cleanupTestLoop(&loop);

    var fixture: PollFailure = .{};
    defer fixture.deinit();
    try fixture.install(&loop, .{});
    try std.testing.expectError(error.NativeFailure, loop.poll(&.{}, .none));
    try std.testing.expect(fixture.fired());

    try fixture.install(&loop, .{ .failure = .{ .kind = error.NotSupported } });
    try std.testing.expect(!fixture.fired());
    try std.testing.expectError(error.NotSupported, loop.poll(&.{}, .none));
    try std.testing.expect(fixture.fired());
    try std.testing.expectEqual(@as(usize, 0), try loop.poll(&.{}, .none));
}
