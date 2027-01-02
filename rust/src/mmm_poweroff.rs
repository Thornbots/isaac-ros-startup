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

use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::Command;

use crate::complain;
use crate::host_request::{consume, Request};

/// Becomes `systemctl poweroff` on a valid request; otherwise returns the exit status.
pub fn poweroff_request(directory: &Path, systemctl: &Path) -> u8 {
    match consume(directory, "poweroff.request", b"MMM_READY_SAVE_COMPLETE\n") {
        Request::Absent => 0,
        Request::Rejected => 1,
        Request::Consumed => {
            let error = Command::new(systemctl).arg("poweroff").exec();
            complain("systemctl poweroff", &error);
            1
        }
    }
}
