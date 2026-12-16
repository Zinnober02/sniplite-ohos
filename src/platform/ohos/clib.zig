//
// clib.zig
//
// musl libc 中多个平台模块共用的声明。
//

pub const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

pub extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
pub extern "c" fn close(fd: c_int) c_int;
pub extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
pub extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
pub extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
pub extern "c" fn rename(old_path: [*:0]const u8, new_path: [*:0]const u8) c_int;
pub extern "c" fn unlink(path: [*:0]const u8) c_int;
pub extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
pub extern "c" fn time(t: ?*c_long) c_long;
pub extern "c" fn localtime_r(timer: *const c_long, result: *Tm) ?*Tm;
pub extern "c" fn __errno_location() *c_int;

pub fn errno() c_int {
    return __errno_location().*;
}
