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

//! A request is a file with fixed contents that the robot's container leaves for a root helper.

use std::fs::{File, OpenOptions};
use std::io::{self, Read};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;

use crate::{complain, say, sys};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Request {
    /// Valid, and already removed.
    Consumed,
    Absent,
    Rejected,
}

pub fn consume(directory: &Path, name: &str, expected: &[u8]) -> Request {
    let dir = match OpenOptions::new()
        .read(true)
        .custom_flags(sys::O_DIRECTORY | sys::O_NOFOLLOW)
        .open(directory)
    {
        Ok(dir) => dir,
        Err(error) => {
            complain("open request directory", &error);
            return Request::Rejected;
        }
    };
    let file = match sys::open_in(&dir, name) {
        Ok(file) => file,
        Err(error) => {
            match error.raw_os_error() {
                Some(sys::ENOENT) => return Request::Absent,
                // Remove a rejected symlink, or PathExists triggers on it forever.
                Some(sys::ELOOP) => drop(sys::unlink_in(&dir, name)),
                _ => {}
            }
            complain("open request", &error);
            return Request::Rejected;
        }
    };
    let trusted = is_private_file(&file, expected.len());
    // Consume before validating: a failure must never replay a request.
    let consumed = sys::unlink_in(&dir, name).is_ok();
    if trusted && consumed && holds(file, expected) {
        return Request::Consumed;
    }
    say(io::stderr(), "rejected host request");
    Request::Rejected
}

fn is_private_file(file: &File, length: usize) -> bool {
    file.metadata().is_ok_and(|info| {
        info.is_file()
            && info.nlink() == 1
            && info.mode() & 0o7777 == 0o600
            && info.len() == length as u64
    })
}

fn holds(file: File, expected: &[u8]) -> bool {
    let mut data = Vec::new();
    // One byte more than expected shows a file that grew.
    file.take(expected.len() as u64 + 1)
        .read_to_end(&mut data)
        .is_ok()
        && data == expected
}
