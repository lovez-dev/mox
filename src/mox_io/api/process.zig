//! Owned child processes with selective pipe redirection and worker-backed waits.

const builtin = @import("builtin");
const t = @import("../core/values.zig");
const Error = @import("../error.zig").Error;
const Mutex = @import("../native/sync.zig").Mutex;
const Pipe = @import("Pipe.zig");

const native_process = @import("../native/system.zig").native.process;

pub const Options = @import("../core/process_types.zig").Options;
pub const Termination = @import("../core/process_types.zig").Termination;

/// Keep the child at a stable address; the owner and wait worker share its mutex.
pub const Child = struct {
    native: usize = t.invalid_native,
    mutex: Mutex = .{},
    pending: ?t.OpId = null,
    spawning: bool = false,
    /// True once the child no longer needs waiting, even if Unix lost its exit status.
    reaped: bool = false,
    termination: ?Termination = null,
    native_error: i32 = 0,

    /// Spawn is a setup call. Use Spawn.submit() to perform it on a worker.
    pub fn spawn(self: *Child, options: Options) Error!void {
        if (self.spawning) {
            return error.Busy;
        }
        for ([_]?*Pipe.End{ options.stdin, options.stdout, options.stderr }) |end| {
            if (end) |value| {
                if (value.borrowers != 0) {
                    return error.Busy;
                }
            }
        }
        return self.spawnOwned(options);
    }

    fn nativeValue(
        self: *Child,
        comptime T: type,
        outcome: @import("../error.zig").Outcome(T),
    ) Error!T {
        return switch (outcome) {
            .value => |value| value,
            .failure => |diagnostic| {
                self.native_error = if (diagnostic.native) |native| native.code else 0;
                return diagnostic.kind;
            },
        };
    }

    fn spawnOwned(self: *Child, options: Options) Error!void {
        if (self.native != t.invalid_native or self.pending != null) {
            return error.InvalidState;
        }
        if (options.argv.len == 0 or options.argv.len >= 128 or options.argv[0].len == 0) {
            return error.InvalidOptions;
        }
        for (options.argv) |arg| {
            for (arg) |byte| {
                if (byte == 0) {
                    return error.InvalidOptions;
                }
            }
        }
        if (options.cwd) |cwd| {
            for (cwd) |byte| {
                if (byte == 0) {
                    return error.InvalidOptions;
                }
            }
        }

        const ends = [_]?*Pipe.End{ options.stdin, options.stdout, options.stderr };
        for (ends, 0..) |end, index| {
            if (end) |value| {
                if (value.pending != null) {
                    return error.Busy;
                }
                if (value.native == t.invalid_native or value.direction != (if (index == 0)
                    Pipe.Direction.read
                else
                    .write))
                {
                    return error.InvalidResource;
                }
            }
        }
        try self.mutex.init();
        errdefer self.mutex.deinit();
        self.reaped = false;
        self.termination = null;
        self.native_error = 0;
        self.native = try self.nativeValue(usize, native_process.spawn(options));
    }

    /// Run a bounded-worker wait and keep Child stable until complete consumes its
    /// result. Cancel/deadline do not kill the child or interrupt a running wait callback.
    /// On Unix, ECHILD retires the child without setting termination. Further waits
    /// return InvalidState once the failed completion has been consumed.
    pub fn wait(self: *Child, loop: anytype, options: t.SubmitOptions) Error!t.OpId {
        if (self.spawning) {
            return error.Busy;
        }
        if (self.native == t.invalid_native) {
            return error.InvalidState;
        }
        if (self.pending != null) {
            return error.Busy;
        }
        if (self.reaped and self.termination == null) {
            return error.InvalidState;
        }
        self.native_error = 0;
        const id = try loop.work(
            .{
                .context = self,
                .run = waitWork,
                .native_error = &self.native_error,
                .native_domain = native_process.domain,
            },
            options,
        );
        self.pending = id;
        return id;
    }

    /// Match a result from the submitting Loop before inspecting termination or freeing
    /// child state; clearing pending here does not replace checking the result status.
    pub fn complete(self: *Child, result: t.Completion) bool {
        const expected = self.pending orelse return false;
        const actual = result.id orelse return false;
        if (expected.index != actual.index or expected.generation != actual.generation) {
            return false;
        }
        self.pending = null;
        return true;
    }

    fn waitWork(context: ?*anyopaque, _: usize) Error!usize {
        const self: *Child = @ptrCast(@alignCast(context.?));
        while (true) {
            self.mutex.lock();
            if (self.reaped) {
                self.mutex.unlock();
                return 0;
            }

            const termination = self.nativeValue(
                ?Termination,
                native_process.poll(self.native),
            ) catch |err| {
                if (builtin.os.tag != .windows and
                    self.native_error == native_process.no_child_errno)
                {
                    // Stop signaling the PID as soon as waitpid reports lost ownership.
                    self.reaped = true;
                }
                self.mutex.unlock();
                return err;
            };
            if (termination) |value| {
                self.termination = value;
                self.reaped = true;
            }

            const done = self.reaped;
            self.mutex.unlock();
            if (done) {
                return 0;
            }
            native_process.pause();
        }
    }

    /// Terminate explicitly; canceling a wait alone does not kill the child.
    /// To signal safely on Unix, prevent external and automatic reaping until wait
    /// observes termination or ECHILD. Checking a PID first cannot stop its reuse.
    pub fn kill(self: *Child) Error!void {
        if (self.spawning) {
            return error.Busy;
        }
        if (self.native == t.invalid_native) {
            return error.InvalidState;
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.reaped) {
            return;
        }
        try self.nativeValue(void, native_process.kill(self.native));
    }

    /// Release the child after wait retires it and its completion is consumed.
    pub fn deinit(self: *Child) Error!void {
        if (self.spawning) {
            return error.Busy;
        }
        if (self.pending != null) {
            return error.Busy;
        }
        if (self.native == t.invalid_native) {
            return error.InvalidState;
        }
        if (!self.reaped) {
            return error.Busy;
        }
        try self.nativeValue(void, native_process.close(self.native));
        self.native = t.invalid_native;
        self.mutex.deinit();
    }
};

/// Cancellation cannot undo a successful native spawn; inspect and reap the child.
pub const Spawn = struct {
    child: *Child,
    options: Options,
    id: ?t.OpId = null,

    /// Borrow argv/cwd strings, Child and redirected endpoints through complete. Even
    /// a canceled result can leave a successfully spawned child that must be killed/waited.
    pub fn submit(self: *Spawn, loop: anytype, options: t.SubmitOptions) Error!t.OpId {
        if (self.id != null or self.child.spawning or self.child.native != t.invalid_native or
            self.child.pending != null)
        {
            return error.Busy;
        }
        const ends = [_]?*Pipe.End{ self.options.stdin, self.options.stdout, self.options.stderr };
        for (ends) |end| {
            if (end) |value| {
                var uses: usize = 0;
                for (ends) |other| {
                    if (other == end) {
                        uses += 1;
                    }
                }
                if (value.pending != null or value.native == t.invalid_native or
                    value.borrowers > ~@as(usize, 0) - uses)
                {
                    return error.Busy;
                }
            }
        }

        const id = try loop.work(
            .{
                .context = self,
                .run = run,
                .native_error = &self.child.native_error,
                .native_domain = native_process.domain,
            },
            options,
        );
        // Pins prevent owner-side endpoint closure while the spawn worker uses them.
        self.child.spawning = true;
        for ([_]?*Pipe.End{ self.options.stdin, self.options.stdout, self.options.stderr }) |end| {
            if (end) |value| {
                value.borrowers += 1;
            }
        }
        self.id = id;
        return id;
    }

    pub fn complete(self: *Spawn, result: t.Completion) bool {
        const expected = self.id orelse return false;
        const actual = result.id orelse return false;
        if (expected.index != actual.index or expected.generation != actual.generation) {
            return false;
        }
        self.id = null;
        self.child.spawning = false;
        for ([_]?*Pipe.End{ self.options.stdin, self.options.stdout, self.options.stderr }) |end| {
            if (end) |value| {
                value.borrowers -= 1;
            }
        }
        return true;
    }

    fn run(context: ?*anyopaque, _: usize) Error!usize {
        const self: *Spawn = @ptrCast(@alignCast(context.?));
        try self.child.spawnOwned(self.options);
        return 0;
    }
};
