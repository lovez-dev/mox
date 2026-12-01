//! Optional standalone startup, panic hooks and compiler memory routines.

const builtin = @import("builtin");
const os = @import("../system.zig");

/// POSIX uses the system C startup with our C entry. Windows uses our own entry.
pub fn Boot(comptime run: fn () u8) type {
    return struct {
        pub fn main(_: c_int, _: [*][*:0]u8) callconv(.c) c_int {
            return run();
        }

        pub fn WinMainCRTStartup() callconv(.winapi) noreturn {
            os.exit(run());
        }

        pub fn exportEntry() void {
            // Export only when the consumer explicitly selects this standalone runtime.
            memory.install();
            if (builtin.os.tag == .windows) {
                @export(&WinMainCRTStartup, .{ .name = "mox_io_start" });
            } else {
                @export(&main, .{ .name = "main" });
            }
        }
    };
}

/// Minimal panic hooks terminate standalone programs without unwinding.
pub const panic = struct {
    pub fn call(message: []const u8, _: ?usize) noreturn {
        @branchHint(.cold);
        os.writeStderr("panic: ");
        os.writeStderr(message);
        os.writeStderr("\n");
        os.exit(255);
    }

    pub fn sentinelMismatch(expected: anytype, _: @TypeOf(expected)) noreturn {
        call("sentinel mismatch", null);
    }

    pub fn unwrapError(_: anyerror) noreturn {
        call("error unwrapped", null);
    }

    pub fn outOfBounds(_: usize, _: usize) noreturn {
        call("index out of bounds", null);
    }

    pub fn startGreaterThanEnd(_: usize, _: usize) noreturn {
        call("invalid slice bounds", null);
    }

    pub fn inactiveUnionField(active: anytype, _: @TypeOf(active)) noreturn {
        call("inactive union field", null);
    }

    pub fn sliceCastLenRemainder(_: usize) noreturn {
        call("invalid slice cast", null);
    }

    pub fn unexpectedErrorCode(_: anyerror) noreturn {
        call("unexpected error code", null);
    }

    pub fn reachedUnreachable() noreturn {
        call("reached unreachable", null);
    }

    pub fn unwrapNull() noreturn {
        call("unwrap null", null);
    }

    pub fn castToNull() noreturn {
        call("cast to null", null);
    }

    pub fn incorrectAlignment() noreturn {
        call("incorrect alignment", null);
    }

    pub fn invalidErrorCode() noreturn {
        call("invalid error code", null);
    }

    pub fn integerOutOfBounds() noreturn {
        call("integer out of bounds", null);
    }

    pub fn castTruncatedData() noreturn {
        call("integer cast truncated data", null);
    }

    pub fn negativeToUnsigned() noreturn {
        call("negative value cast to unsigned", null);
    }

    pub fn integerOverflow() noreturn {
        call("integer overflow", null);
    }

    pub fn shlOverflow() noreturn {
        call("shl overflow", null);
    }

    pub fn shrOverflow() noreturn {
        call("shr overflow", null);
    }

    pub fn divideByZero() noreturn {
        call("divide by zero", null);
    }

    pub fn exactDivisionRemainder() noreturn {
        call("exact division remainder", null);
    }

    pub fn integerPartOutOfBounds() noreturn {
        call("integer part out of bounds", null);
    }

    pub fn corruptSwitch() noreturn {
        call("corrupt switch", null);
    }

    pub fn shiftRhsTooBig() noreturn {
        call("shift rhs too big", null);
    }

    pub fn invalidEnumValue() noreturn {
        call("invalid enum value", null);
    }

    pub fn forLenMismatch() noreturn {
        call("for len mismatch", null);
    }

    pub fn copyLenMismatch() noreturn {
        call("copy len mismatch", null);
    }

    pub fn memcpyAlias() noreturn {
        call("memcpy alias", null);
    }

    pub fn memcpyLenMismatch() noreturn {
        call("memcpy length mismatch", null);
    }

    pub fn noreturnReturned() noreturn {
        call("noreturn returned", null);
    }

    pub fn loadUninstantiableType() noreturn {
        call("load uninstantiable type", null);
    }
};

/// Compiler memory helpers are installed explicitly by standalone entry points.
pub const memory = struct {
    // Windows commits stack pages lazily; compiler-generated probes must touch each guard.
    fn probeStack() callconv(.naked) void {
        asm volatile (
            \\pushq %rcx
            \\pushq %rax
            \\leaq 24(%rsp), %rcx
            \\cmpq $4096, %rax
            \\jb 2f
            \\1:
            \\subq $4096, %rcx
            \\testq %rcx, (%rcx)
            \\subq $4096, %rax
            \\cmpq $4096, %rax
            \\jae 1b
            \\2:
            \\subq %rax, %rcx
            \\testq %rcx, (%rcx)
            \\popq %rax
            \\popq %rcx
            \\retq
        );
    }

    /// Called at comptime by standalone consumers that do not bundle compiler-rt.
    pub fn install() void {
        @export(&memcpy, .{ .name = "memcpy" });
        @export(&memmove, .{ .name = "memmove" });
        @export(&memset, .{ .name = "memset" });
        if (builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
            @export(&probeStack, .{ .name = "___chkstk_ms" });
            @export(&probeStack, .{ .name = "__chkstk" });
        }
    }

    pub fn memcpy(destination: [*]u8, source: [*]const u8, length: usize) callconv(.c) [*]u8 {
        if (builtin.cpu.arch == .x86_64) {
            var output = destination;
            var input = source;
            var count = length;
            asm volatile ("rep movsb"
                : [output] "={rdi}" (output),
                  [input] "={rsi}" (input),
                  [count] "={rcx}" (count),
                : [destination] "0" (destination),
                  [source] "1" (source),
                  [length] "2" (length),
                : "memory"
            );
            return destination;
        }
        // Volatile byte accesses prevent lowering this fallback back into a memcpy call.
        const output: [*]volatile u8 = destination;
        const input: [*]const volatile u8 = source;
        var index: usize = 0;
        while (index < length) : (index += 1) {
            output[index] = input[index];
        }
        return destination;
    }

    pub fn memset(destination: [*]u8, value: c_int, length: usize) callconv(.c) [*]u8 {
        if (builtin.cpu.arch == .x86_64) {
            var output = destination;
            var count = length;
            asm volatile ("rep stosb"
                : [output] "={rdi}" (output),
                  [count] "={rcx}" (count),
                : [destination] "0" (destination),
                  [length] "1" (length),
                  [value] "{eax}" (value),
                : "memory"
            );
            return destination;
        }

        const output: [*]volatile u8 = destination;
        var index: usize = 0;
        while (index < length) : (index += 1) {
            output[index] = @truncate(@as(u32, @bitCast(value)));
        }
        return destination;
    }

    pub fn memmove(destination: [*]u8, source: [*]const u8, length: usize) callconv(.c) [*]u8 {
        if (length == 0) {
            return destination;
        }
        if (@intFromPtr(destination) <= @intFromPtr(source) or
            @intFromPtr(destination) - @intFromPtr(source) >= length)
        {
            return memcpy(destination, source, length);
        }
        if (builtin.cpu.arch == .x86_64) {
            var output = destination + length - 1;
            var input = source + length - 1;
            var count = length;
            // Copy overlapping ranges backward, then restore the ABI's clear direction flag.
            asm volatile (
                \\std
                \\rep movsb
                \\cld
                : [output] "={rdi}" (output),
                  [input] "={rsi}" (input),
                  [count] "={rcx}" (count),
                : [destination] "0" (output),
                  [source] "1" (input),
                  [length] "2" (length),
                : "memory"
            );
            return destination;
        }

        const output: [*]volatile u8 = destination;
        const input: [*]const volatile u8 = source;
        if (@intFromPtr(destination) <= @intFromPtr(source)) {
            var index: usize = 0;
            while (index < length) : (index += 1) {
                output[index] = input[index];
            }
        } else {
            var index = length;
            while (index != 0) {
                index -= 1;
                output[index] = input[index];
            }
        }
        return destination;
    }
};
