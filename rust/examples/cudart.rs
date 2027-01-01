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

//! A stand-in for libcudart.so that fails at stage `FAKE_CUDA_STAGE`.

use std::ffi::{c_char, c_int, c_void};

const POOL: usize = 1;

fn result(stage: c_int) -> c_int {
    let failing = std::env::var("FAKE_CUDA_STAGE").ok();
    if failing.and_then(|value| value.parse().ok()) == Some(stage) {
        801
    } else {
        0
    }
}

/// # Safety
/// `value` must be writable.
#[no_mangle]
pub unsafe extern "C" fn cudaDriverGetVersion(value: *mut c_int) -> c_int {
    *value = 13000;
    0
}

/// # Safety
/// `value` must be writable.
#[no_mangle]
pub unsafe extern "C" fn cudaRuntimeGetVersion(value: *mut c_int) -> c_int {
    *value = 13000;
    0
}

/// # Safety
/// `value` must be writable.
#[no_mangle]
pub unsafe extern "C" fn cudaGetDeviceCount(value: *mut c_int) -> c_int {
    *value = 1;
    result(1)
}

#[no_mangle]
pub extern "C" fn cudaFree(_: *mut c_void) -> c_int {
    result(2)
}

/// # Safety
/// `pool` must be writable.
#[no_mangle]
pub unsafe extern "C" fn cudaDeviceGetDefaultMemPool(
    pool: *mut *mut c_void,
    device: c_int,
) -> c_int {
    if device != 0 {
        return 999;
    }
    *pool = POOL as *mut c_void;
    result(3)
}

/// # Safety
/// `value` must point to a `u64`.
#[no_mangle]
pub unsafe extern "C" fn cudaMemPoolSetAttribute(
    pool: *mut c_void,
    attribute: c_int,
    value: *mut c_void,
) -> c_int {
    if pool as usize != POOL || attribute != 4 || *value.cast::<u64>() != 1 << 30 {
        return 999;
    }
    result(4)
}

#[no_mangle]
pub extern "C" fn cudaGetLastError() -> c_int {
    0
}

#[no_mangle]
pub extern "C" fn cudaGetErrorString(_: c_int) -> *const c_char {
    b"operation not supported\0".as_ptr().cast()
}
