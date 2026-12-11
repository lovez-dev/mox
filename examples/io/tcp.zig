//! A TCP transfer with automatic adapter fanout and an all-of operation group.

const mox_io = @import("mox_io");
const support = @import("support.zig");

const Loop = mox_io.Loop;
const t = mox_io.types;
const Boot = mox_io.runtime.Boot(run);
pub const panic = mox_io.runtime.panic;
pub const main = Boot.main;
pub const WinMainCRTStartup = Boot.WinMainCRTStartup;

comptime {
    Boot.exportEntry();
}

fn run() u8 {
    work() catch |err| {
        support.report(err);
        return 1;
    };
    return 0;
}

/// The wait limit does not retire work; work() drains the Loop on every exit path.
fn finish(dispatcher: *mox_io.Dispatcher, group: *mox_io.Group) !void {
    const deadline = dispatcher.loop.now() + 5_000_000_000;
    var output: [8]t.Completion = undefined;
    while (!group.ready()) {
        if (dispatcher.loop.now() >= deadline) {
            return error.ExampleTimeout;
        }
        const batch = try dispatcher.poll(&output, .{ .until = deadline });
        try batch.check();
        if (batch.unhandled.len != 0) {
            return error.UnexpectedCompletion;
        }
    }
    try group.check();
}

fn unbindOrPanic(
    dispatcher: *mox_io.Dispatcher,
    subscription: mox_io.Dispatcher.Subscription,
) void {
    dispatcher.unbind(subscription) catch |err| {
        support.report(err);
        @panic("dispatcher unbind failed");
    };
}

fn work() !void {
    const message = "TCP completion through an independent native backend.\n";
    var buffer: [128]u8 = undefined;
    var loop: Loop = undefined;
    try loop.init(
        mox_io.mem.page_allocator.allocator(),
        .{ .operations = 8, .resources = 4, .executor = .disabled },
    );
    defer support.drain(&loop) catch @panic("example cleanup failed");

    var subscriptions: [3]mox_io.Dispatcher.Entry = undefined;
    var dispatcher = try mox_io.Dispatcher.init(&loop, &subscriptions);
    defer dispatcher.deinit() catch @panic("dispatcher still bound");
    const listener = try loop.listen(t.Address.loopback(0), .{ .backlog = 16 });
    const client = try loop.openStream(.ipv4);
    var members: [2]mox_io.GroupEntry = undefined;
    var phase = try mox_io.Group.all(&loop, &members, &.{
        try loop.accept(listener, .{}),
        try loop.connect(client, try loop.localAddress(listener), .{}),
    });
    const phase_binding = try dispatcher.bind(&phase);
    defer unbindOrPanic(&dispatcher, phase_binding);
    try finish(&dispatcher, &phase);

    const sender: mox_io.Socket = .{ .loop = &loop, .handle = client };
    const receiver: mox_io.Socket = .{
        .loop = &loop,
        .handle = members[0].result.?.accepted orelse return error.AcceptMissing,
    };
    try sender.noDelay(true);
    try receiver.noDelay(true);
    var reader = receiver.stream();
    var writer = sender.stream();
    const reader_binding = try dispatcher.bind(&reader);
    defer unbindOrPanic(&dispatcher, reader_binding);
    const writer_binding = try dispatcher.bind(&writer);
    defer unbindOrPanic(&dispatcher, writer_binding);

    // Reuse the settled group at its stable bound address. Both Stream views and
    // the group now observe each result; no OpId switch or manual complete calls.
    phase = try mox_io.Group.all(&loop, &members, &.{
        try reader.readExact(buffer[0..message.len], .{}),
        try writer.writeAll(message, .{}),
    });
    try finish(&dispatcher, &phase);
    try members[0].result.?.requireBytes(message.len);
    try members[1].result.?.requireBytes(message.len);
    if (!mox_io.mem.bytes.equal(message, buffer[0..message.len])) {
        return error.DataMismatch;
    }
    mox_io.console.write(buffer[0..message.len]);
    support.number("Payload bytes received: ", loop.stats().bytes_read);
    support.number("Steady-state allocations: ", loop.stats().memory.allocations - 1);
}
