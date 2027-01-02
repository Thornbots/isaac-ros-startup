// Copyright 2026 Thornbots
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Reports whether CUDA starts. Apache 2.0 and free of the GPL library, as it loads a closed one.
//! It loads CUDA at run time, so building needs no SDK.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::fmt::Display;
use std::io::{self, Write};
use std::mem::transmute;
use std::process::ExitCode;
use std::ptr::{null, null_mut};

const LIBRARIES: [&str; 4] = [
    "libcudart.so",
    "libcudart.so.13",
    "libcudart.so.12",
    "/usr/local/cuda/lib64/libcudart.so",
];
const RTLD_LAZY: c_int = 1;
/// cudaMemPoolAttrReleaseThreshold
const RELEASE_THRESHOLD: c_int = 4;
/// What a missing symbol reports.
const MISSING: c_int = -1;

extern "C" {
    fn dlopen(name: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(library: *mut c_void, name: *const c_char) -> *mut c_void;
    fn dlclose(library: *mut c_void) -> c_int;
}

/// `println!` would panic on a closed stdout.
fn say(line: impl Display) {
    let _ = writeln!(io::stdout(), "{line}");
}

struct Library {
    handle: *mut c_void,
    name: &'static str,
}

impl Library {
    fn open(name: &'static str) -> Option<Self> {
        let path = CString::new(name).ok()?;
        // SAFETY: `path` is NUL-terminated.
        let handle = unsafe { dlopen(path.as_ptr(), RTLD_LAZY) };
        (!handle.is_null()).then_some(Self { handle, name })
    }

    fn symbol(&self, name: &str) -> Option<*mut c_void> {
        let name = CString::new(name).ok()?;
        // SAFETY: the library is open and `name` is NUL-terminated.
        let symbol = unsafe { dlsym(self.handle, name.as_ptr()) };
        (!symbol.is_null()).then_some(symbol)
    }
}

impl Drop for Library {
    fn drop(&mut self) {
        // SAFETY: opened once, closed once.
        unsafe { dlclose(self.handle) };
    }
}

/// Calls `int name(args)` from the CUDA runtime.
macro_rules! cuda {
    ($library:expr, $name:literal $(, $arg:expr => $kind:ty)*) => {
        $library.symbol($name).map_or(MISSING, |symbol| {
            // SAFETY: the types are those of the CUDA runtime API, and every pointer outlives the call.
            unsafe { transmute::<*mut c_void, unsafe extern "C" fn($($kind),*) -> c_int>(symbol)($($arg),*) }
        })
    };
}

fn describe(library: &Library, code: c_int) -> String {
    let text = library
        .symbol("cudaGetErrorString")
        .map_or(null(), |symbol| {
            // SAFETY: the types are those of the CUDA runtime API.
            unsafe {
                transmute::<*mut c_void, unsafe extern "C" fn(c_int) -> *const c_char>(symbol)(code)
            }
        });
    if text.is_null() {
        return "?".into();
    }
    // SAFETY: CUDA returns a static NUL-terminated string, and the library is still open.
    unsafe { CStr::from_ptr(text) }
        .to_string_lossy()
        .into_owned()
}

/// The report line, or the failed stage, its CUDA error and our exit status.
fn probe(library: &Library) -> Result<String, (String, c_int, u8)> {
    let (mut driver, mut run, mut devices) = (-1, -1, -1);
    let _ = cuda!(library, "cudaDriverGetVersion", &mut driver => *mut c_int);
    let _ = cuda!(library, "cudaRuntimeGetVersion", &mut run => *mut c_int);
    let check = |stage: String, code: c_int, status: u8| match code {
        0 => Ok(()),
        _ => Err((stage, code, status)),
    };

    let code = cuda!(library, "cudaGetDeviceCount", &mut devices => *mut c_int);
    let versions = format!("drv={driver} run={run}");
    check(format!("DEVICE_COUNT_FAIL {versions}"), code, 6)?;

    let code = cuda!(library, "cudaFree", null_mut() => *mut c_void);
    check(format!("CTX_INIT_FAIL {versions} ndev={devices}"), code, 3)?;

    let mut pool: *mut c_void = null_mut();
    let code = cuda!(library, "cudaDeviceGetDefaultMemPool",
        &mut pool => *mut *mut c_void, 0 => c_int);
    check("GET_POOL_FAIL".into(), code, 4)?;

    let mut threshold: u64 = 1 << 30;
    let code = cuda!(library, "cudaMemPoolSetAttribute",
        pool => *mut c_void, RELEASE_THRESHOLD => c_int, (&mut threshold as *mut u64).cast() => *mut c_void);
    check("SET_ATTR_FAIL".into(), code, 5)?;

    Ok(format!("OK {versions} ndev={devices} lib={}", library.name))
}

fn main() -> ExitCode {
    let Some(library) = LIBRARIES.into_iter().find_map(Library::open) else {
        say("NO_CUDART");
        return ExitCode::from(2);
    };
    match probe(&library) {
        Ok(report) => {
            say(report);
            ExitCode::SUCCESS
        }
        Err((stage, code, status)) => {
            let _ = cuda!(library, "cudaGetLastError");
            let error = describe(&library, code);
            let name = library.name;
            say(format!("{stage} err={code}({error}) lib={name}"));
            ExitCode::from(status)
        }
    }
}
