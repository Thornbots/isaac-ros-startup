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

//! What the robot host helpers share. They run on the host, outside the ROS image.

pub mod host_request;
pub mod match_wifi_off;
pub mod mmm_poweroff;
pub mod onnx;
pub mod sys;

use std::io::{self, Write};

/// Writes a line, ignoring a closed stream: `println!` would panic.
pub fn say(mut out: impl Write, line: impl AsRef<[u8]>) {
    let _ = out.write_all(&[line.as_ref(), b"\n"].concat());
    let _ = out.flush();
}

/// strerror's text, without the code that std appends.
pub fn reason(error: &io::Error) -> String {
    let text = error.to_string();
    match error.raw_os_error() {
        Some(code) => text.replace(&format!(" (os error {code})"), ""),
        None => text,
    }
}

pub fn complain(what: &str, error: &io::Error) {
    say(io::stderr(), format!("{what}: {}", reason(error)));
}
