// Stable views of OS-specific types in os_abi.h.
const Str = [*c]const u8;
pub const Stat = extern struct {
    device: u64,
    inode: u64,
    size: u64,
    links: u64,
    directory: bool,
    regular: bool,
    owner: bool,
    mode: u32,
};
pub extern fn os_lstat(Str, *Stat) bool;
pub extern fn os_fstat(c_int, *Stat) bool;
pub extern fn os_lstatat(c_int, Str, *Stat) bool;
pub extern fn os_open_dir(c_int, Str) c_int;
pub extern fn os_mkdirat(c_int, Str, c_uint) c_int;
pub extern fn os_open_profile(c_int, Str, bool, c_uint) c_int;
pub extern fn os_lock(c_int, bool) c_int;
pub extern fn os_create_exclusive(Str, c_uint) c_int;
pub extern fn os_create_at(c_int, Str, c_uint) c_int;
pub extern fn os_dir_open(c_int) ?*anyopaque;
pub extern fn os_dir_next(*anyopaque) Str;
pub extern fn os_dir_close(*anyopaque) void;
pub extern fn os_renameat(c_int, Str, c_int, Str) c_int;
pub extern fn os_unlinkat(c_int, Str, bool) c_int;
pub extern fn os_symlinkat(Str, c_int, Str) c_int;
pub extern fn os_readlinkat(c_int, Str, [*]u8, usize) c_long;
pub extern fn os_exchange(Str, Str) c_int;
pub extern fn os_errno() c_int;
// Shared between Darwin and Cosmopolitan.
pub const ENOENT = 2;
pub const EINTR = 4;

pub const Signals = extern struct {
    hup: c_int,
    interrupt: c_int,
    term: c_int,
    segv: c_int,
    abrt: c_int,
    ill: c_int,
    fpe: c_int,
    bus: c_int,
};

pub fn signals() Signals {
    var sig: Signals = undefined;
    os_signals(&sig);
    return sig;
}
extern fn os_signals(*Signals) void;
pub extern fn os_wait(c_int, bool, *c_int, *c_int) c_int;
pub extern fn kill(c_int, c_int) c_int;
pub extern fn os_utf8to16(Str, usize, ?*usize) [*c]u16;
pub extern fn os_utf16to8([*c]const u16, usize, ?*usize) [*c]u8;
