// Empty Landlock allowlist. Reading files and listing directories remain
// unhandled so a dry run can still check the destination and shell profile.
const linux = @import("std").os.linux;
const c = @import("libc.zig");
const options = @import("options");

// Cosmo 5.0 exposes the initial filesystem field. Linux ABI 4 extends that
// prefix with network rights. Only pass fields understood by the kernel.
const Rules = extern struct {
    handled_access_fs: u64,
    handled_access_net: u64 = 0,
};

extern fn landlock_create_ruleset(?*const Rules, usize, u32) c_int;
extern fn landlock_restrict_self(c_int, u32) c_int;
extern fn prctl(c_int, ...) c_int;
extern fn pledge([*c]const u8, [*c]const u8) c_int;
extern fn os_pledge_penalty(c_int) void;
extern fn closefrom(c_int) void;
const os = @import("os.zig");

const version = 1; // LANDLOCK_CREATE_RULESET_VERSION
const return_eperm = 2; // PLEDGE_PENALTY_RETURN_EPERM

// Stable Linux UAPI bits from linux/landlock.h.
const execute = 1 << 0;
const write_file = 1 << 1;
const remove_dir = 1 << 4;
const remove_file = 1 << 5;
const make_char = 1 << 6;
const make_dir = 1 << 7;
const make_reg = 1 << 8;
const make_sock = 1 << 9;
const make_fifo = 1 << 10;
const make_block = 1 << 11;
const make_sym = 1 << 12;
const refer = 1 << 13;
const truncate = 1 << 14;
const ioctl_dev = 1 << 15;
const resolve_unix = 1 << 16;
const bind_tcp = 1 << 0;
const connect_tcp = 1 << 1;
const bind_udp = 1 << 2;
const connect_send_udp = 1 << 3;

// Also called by the isolated kernel test, without the pledge filter.
pub export fn restrict_plan(abi: c_int) c_int {
    if (options.macos or abi < 1) return -1;
    var rules = Rules{ .handled_access_fs = execute | write_file | remove_dir | remove_file |
        make_char | make_dir | make_reg | make_sock | make_fifo | make_block | make_sym };
    if (abi >= 2) rules.handled_access_fs |= refer;
    if (abi >= 3) rules.handled_access_fs |= truncate;
    if (abi >= 4) rules.handled_access_net |= bind_tcp | connect_tcp;
    if (abi >= 5) rules.handled_access_fs |= ioctl_dev;
    if (abi >= 9) rules.handled_access_fs |= resolve_unix;
    if (abi >= 10) rules.handled_access_net |= bind_udp | connect_send_udp;
    const size: usize = if (abi >= 4) @sizeOf(Rules) else @sizeOf(u64);
    const fd = landlock_create_ruleset(&rules, size, 0);
    if (fd < 0) return -1;
    defer _ = c.close(fd);
    return landlock_restrict_self(fd, 0);
}

fn unavailable(allow_invalid: bool) bool {
    const reason: linux.E = @enumFromInt(os.os_errno());
    return switch (reason) {
        .NOSYS, .OPNOTSUPP, .PERM, .ACCES => true,
        .INVAL => allow_invalid,
        else => false,
    };
}

pub export fn sandbox_plan(require: bool) [*c]const u8 {
    const fallback: [*c]const u8 = if (require) null else "unavailable";
    if (options.macos or !c.isLinux()) return fallback;
    // A non-null pledge may silently succeed on unsupported hosts.
    if (pledge(null, null) != 0) return if (unavailable(true)) fallback else null;
    const abi = landlock_create_ruleset(null, 0, version);
    if (abi < 1 and (require or abi == 0 or !unavailable(false))) return null;

    // Landlock cannot revoke writes to files already open. Keep stdout and
    // stderr only. Once confinement starts, any failure aborts the plan.
    closefrom(3);
    _ = c.close(0);
    const zero: c_long = 0;
    if (prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), @as(c_long, 1), zero, zero, zero) != 0) return null;
    if (abi > 0 and restrict_plan(abi) != 0) return null;

    // Seccomp via Cosmo pledge also blocks socket creation, chmod and other
    // operations outside the filesystem rules. Preflight takes a shared lock.
    os_pledge_penalty(return_eperm);
    if (pledge("stdio rpath flock", null) != 0) return null;
    return if (abi > 0) "landlock" else "pledge";
}
