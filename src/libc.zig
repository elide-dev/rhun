// Small, explicit C ABI shared by Zig modules. OS macros and types that differ
// between Darwin and Cosmopolitan are handled at the platform boundary.
const std = @import("std");
const Str = [*c]const u8;
const Buf = [*c]u8;
const File = ?*anyopaque;

pub fn span(s: Str) []const u8 {
    return if (s == null) "" else std.mem.span(s);
}
pub fn eq(lhs: Str, rhs: Str) bool {
    return if (lhs == null or rhs == null) lhs == rhs else strcmp(lhs, rhs) == 0;
}
pub extern fn rhun_stdin() File;
pub extern fn rhun_stdout() File;
pub extern fn rhun_stderr() File;
pub extern fn rhun_is_windows() bool;
pub extern fn rhun_is_linux() bool;
pub extern fn rhun_is_xnu() bool;
pub extern fn rhun_is_amd64() bool;
pub extern fn rhun_interrupted() c_int;
pub extern fn rhun_seconds() f64;
pub const stdin = rhun_stdin;
pub const stdout = rhun_stdout;
pub const stderr = rhun_stderr;
pub const isWindows = rhun_is_windows;
pub const isLinux = rhun_is_linux;
pub const isXnu = rhun_is_xnu;
pub const isAmd64 = rhun_is_amd64;
pub const interrupted = rhun_interrupted;
pub const seconds = rhun_seconds;
pub extern fn strlen(Str) usize;
pub extern fn strcmp(Str, Str) c_int;
pub extern fn strncmp(Str, Str, usize) c_int;
pub extern fn strcasecmp(Str, Str) c_int;
pub extern fn strncasecmp(Str, Str, usize) c_int;
pub extern fn strchr(Str, c_int) Buf;
pub extern fn strrchr(Str, c_int) Buf;
pub extern fn strstr(Str, Str) Buf;
pub extern fn strspn(Str, Str) usize;
pub extern fn strcspn(Str, Str) usize;
pub extern fn getenv(Str) Buf;
pub extern fn setenv(Str, Str, c_int) c_int;
pub extern fn unsetenv(Str) c_int;
pub extern fn malloc(usize) ?*anyopaque;
pub extern fn calloc(usize, usize) ?*anyopaque;
pub extern fn free(?*anyopaque) void;
pub extern fn printf(Str, ...) c_int;
pub extern fn fprintf(File, Str, ...) c_int;
pub extern fn snprintf(Buf, usize, Str, ...) c_int;
pub extern fn fflush(File) c_int;
pub extern fn fputs(Str, File) c_int;
pub extern fn puts(Str) c_int;
pub extern fn putchar(c_int) c_int;
pub extern fn fputc(c_int, File) c_int;
pub extern fn fopen(Str, Str) File;
pub extern fn fclose(File) c_int;
pub extern fn ferror(File) c_int;
pub extern fn fgetc(File) c_int;
pub extern fn fread(?*anyopaque, usize, usize, File) usize;
pub extern fn fwrite(?*const anyopaque, usize, usize, File) usize;
pub extern fn fileno(File) c_int;
pub extern fn exit(c_int) noreturn;
pub extern fn _Exit(c_int) noreturn;
pub extern fn read(c_int, ?*anyopaque, usize) isize;
pub extern fn write(c_int, ?*const anyopaque, usize) isize;
pub extern fn close(c_int) c_int;
pub extern fn fsync(c_int) c_int;
pub extern fn isatty(c_int) c_int;
pub extern fn usleep(c_uint) c_int;
pub extern fn mkdtemp(Buf) Buf;
pub extern fn rmdir(Str) c_int;
pub extern fn rename(Str, Str) c_int;
pub extern fn unlink(Str) c_int;
pub extern fn symlink(Str, Str) c_int;
pub extern fn chdir(Str) c_int;
pub extern fn access(Str, c_int) c_int;
pub extern fn getcwd(Buf, usize) Buf;
pub extern fn geteuid() c_uint;
