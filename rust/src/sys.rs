// Copyright 2026 Thornbots
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

//! The libc calls that std lacks, declared here because the crate has no dependencies.

use std::ffi::{c_char, c_int, c_long, CStr, CString};
use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd};
use std::ptr;

#[cfg(not(all(target_os = "linux", target_pointer_width = "64")))]
compile_error!("these declarations are for 64-bit Linux");

#[cfg(target_arch = "aarch64")]
mod arch {
    pub const O_DIRECTORY: i32 = 0o40000;
    pub const O_NOFOLLOW: i32 = 0o100000;
}
#[cfg(target_arch = "x86_64")]
mod arch {
    pub const O_DIRECTORY: i32 = 0o200000;
    pub const O_NOFOLLOW: i32 = 0o400000;
}
pub use arch::{O_DIRECTORY, O_NOFOLLOW};

const O_NONBLOCK: c_int = 0o4000;
const O_CLOEXEC: c_int = 0o2000000;
pub const ENOENT: i32 = 2;
pub const ELOOP: i32 = 40;
const CLOCK_BOOTTIME: c_int = 7;

#[repr(C)]
struct Timespec {
    sec: i64,
    nsec: c_long,
}

#[repr(C)]
struct Tm {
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
    zone: *const c_char,
}

extern "C" {
    fn openat(dir: c_int, name: *const c_char, flags: c_int, ...) -> c_int;
    fn unlinkat(dir: c_int, name: *const c_char, flags: c_int) -> c_int;
    fn clock_gettime(clock: c_int, out: *mut Timespec) -> c_int;
    fn localtime_r(time: *const i64, out: *mut Tm) -> *mut Tm;
}

/// Opens `name` in `dir` for reading, never through a symlink and never waiting for a FIFO.
pub fn open_in(dir: &File, name: &str) -> io::Result<File> {
    let name = CString::new(name)?;
    let flags = O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC;
    // SAFETY: `name` is NUL-terminated, and a non-negative result is a descriptor only we own.
    unsafe {
        match openat(dir.as_raw_fd(), name.as_ptr(), flags) {
            -1 => Err(io::Error::last_os_error()),
            fd => Ok(File::from_raw_fd(fd)),
        }
    }
}

pub fn unlink_in(dir: &File, name: &str) -> io::Result<()> {
    let name = CString::new(name)?;
    // SAFETY: `name` is NUL-terminated.
    match unsafe { unlinkat(dir.as_raw_fd(), name.as_ptr(), 0) } {
        0 => Ok(()),
        _ => Err(io::Error::last_os_error()),
    }
}

/// Seconds since boot, suspend included.
pub fn uptime() -> f64 {
    let mut now = Timespec { sec: 0, nsec: 0 };
    // SAFETY: `now` is a valid timespec.
    unsafe { clock_gettime(CLOCK_BOOTTIME, &mut now) };
    now.sec as f64 + now.nsec as f64 * 1e-9
}

pub struct LocalTime {
    pub date: String,
    pub time: String,
    pub zone: String,
}

/// `time` is in seconds since the epoch.
pub fn local_time(time: i64) -> LocalTime {
    let mut tm = Tm {
        sec: 0,
        min: 0,
        hour: 0,
        mday: 0,
        mon: 0,
        year: 0,
        wday: 0,
        yday: 0,
        isdst: 0,
        gmtoff: 0,
        zone: ptr::null(),
    };
    // SAFETY: both pointers are valid; `zone` is null or a string that libc keeps.
    let zone = unsafe {
        localtime_r(&time, &mut tm);
        if tm.zone.is_null() {
            String::new()
        } else {
            CStr::from_ptr(tm.zone).to_string_lossy().into_owned()
        }
    };
    LocalTime {
        date: format!("{}-{:02}-{:02}", tm.year + 1900, tm.mon + 1, tm.mday),
        time: format!("{:02}:{:02}:{:02}", tm.hour, tm.min, tm.sec),
        zone,
    }
}
