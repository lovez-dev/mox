//! C and POSIX declarations used by the HTTP adapter's synchronous helpers.

pub const Timespec = extern struct { sec: isize, nsec: isize };

// Virtual memory, process output, and clocks.
pub extern "c" fn getpagesize() c_int;
pub extern "c" fn mmap(?*anyopaque, usize, c_int, c_int, c_int, i64) ?*anyopaque;
pub extern "c" fn munmap(*anyopaque, usize) c_int;
pub extern "c" fn write(c_int, [*]const u8, usize) isize;
pub extern "c" fn _exit(c_int) noreturn;
pub extern "c" fn clock_gettime(c_int, *Timespec) c_int;
pub extern "c" fn pthread_self() usize;

// Socket configuration stays here while asynchronous transport belongs to io-core.
pub extern "c" fn setsockopt(c_int, c_int, c_int, *const anyopaque, u32) c_int;

// Descriptors, pipes, and signal masking.
pub extern "c" fn __error() *c_int;
pub extern "c" fn __errno_location() *c_int;
pub extern "c" fn close(c_int) c_int;
pub extern "c" fn fcntl(c_int, c_int, ...) c_int;
pub extern "c" fn read(c_int, [*]u8, usize) isize;
pub extern "c" fn pipe(*[2]c_int) c_int;
pub extern "c" fn pipe2(*[2]c_int, c_int) c_int;
pub extern "c" fn sigemptyset(*anyopaque) c_int;
pub extern "c" fn sigaddset(*anyopaque, c_int) c_int;
pub extern "c" fn sigismember(*const anyopaque, c_int) c_int;
pub extern "c" fn sigpending(*anyopaque) c_int;
pub extern "c" fn pthread_sigmask(c_int, *const anyopaque, ?*anyopaque) c_int;
pub extern "c" fn sigtimedwait(*const anyopaque, ?*anyopaque, *const Timespec) c_int;
pub extern "c" fn pthread_kill(usize, c_int) c_int;

// Threads, synchronization, and CPU discovery.
pub extern "c" fn pthread_create(
    *usize,
    ?*const anyopaque,
    *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    ?*anyopaque,
) c_int;
pub extern "c" fn pthread_join(usize, ?*?*anyopaque) c_int;
pub extern "c" fn pthread_attr_init(*anyopaque) c_int;
pub extern "c" fn pthread_attr_setstacksize(*anyopaque, usize) c_int;
pub extern "c" fn pthread_attr_destroy(*anyopaque) c_int;
pub extern "c" fn sched_yield() c_int;
pub extern "c" fn pthread_mutex_init(*anyopaque, ?*const anyopaque) c_int;
pub extern "c" fn pthread_mutex_destroy(*anyopaque) c_int;
pub extern "c" fn pthread_mutex_lock(*anyopaque) c_int;
pub extern "c" fn pthread_mutex_unlock(*anyopaque) c_int;
pub extern "c" fn pthread_cond_init(*anyopaque, ?*const anyopaque) c_int;
pub extern "c" fn pthread_cond_destroy(*anyopaque) c_int;
pub extern "c" fn pthread_cond_wait(*anyopaque, *anyopaque) c_int;
pub extern "c" fn pthread_cond_signal(*anyopaque) c_int;
pub extern "c" fn pthread_cond_broadcast(*anyopaque) c_int;
pub extern "c" fn sched_getaffinity(c_int, usize, *anyopaque) c_int;
pub extern "c" fn sysctlbyname([*:0]const u8, *anyopaque, *usize, ?*anyopaque, usize) c_int;

comptime {
    if (@sizeOf(usize) == 8 and @sizeOf(Timespec) != 16) {
        @compileError("POSIX timespec ABI layout mismatch");
    }
}
