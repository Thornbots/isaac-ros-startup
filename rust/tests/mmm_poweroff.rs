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

mod common;

use std::env;
use std::fs;
use std::path::Path;
use std::process::Command;

use common::{present, refuses_bad_requests, write, Helper, TempDir};
use thornbots_host::mmm_poweroff::poweroff_request;

const EXPECTED: &str = "MMM_READY_SAVE_COMPLETE\n";

/// The helper replaces its process, so `run` starts this in one of its own.
#[test]
#[ignore = "the body of the child process"]
fn child() {
    let (Some(directory), Some(command)) =
        (env::var_os("TEST_DIRECTORY"), env::var_os("TEST_COMMAND"))
    else {
        return;
    };
    let status = poweroff_request(Path::new(&directory), Path::new(&command));
    std::process::exit(status.into());
}

fn run(directory: &Path, command: &Path) -> i32 {
    let status = Command::new(env::current_exe().unwrap())
        .args(["--ignored", "--exact", "child", "--nocapture"])
        .env("TEST_DIRECTORY", directory)
        .env("TEST_COMMAND", command)
        .status();
    status.unwrap().code().expect("child was killed")
}

#[test]
fn only_a_valid_request_powers_off_once() {
    let root = TempDir::new("mmm-test");
    let root = root.0.as_path();
    let requests = root.join("requests");
    let (request, called) = (requests.join("poweroff.request"), root.join("called"));
    let fake = root.join("fake-systemctl");
    fs::create_dir(&requests).unwrap();
    let script = format!(
        "#!/bin/sh\n[ \"$#\" = 1 ] && [ \"$1\" = poweroff ] || exit 9\n\
         [ ! -e '{}' ] || exit 8\nprintf called > '{}'\n",
        request.display(),
        called.display()
    );
    write(&fake, script, 0o700);
    refuses_bad_requests(&Helper {
        root,
        request: &request,
        expected: EXPECTED,
        called: &called,
        fake: &fake,
        run: &run,
    });

    write(&request, EXPECTED, 0o600);
    assert_eq!(run(&requests, &fake), 0);
    assert!(called.exists() && !present(&request));
    fs::remove_file(&called).unwrap();
    assert!(
        run(&requests, &fake) == 0 && !called.exists(),
        "request replayed"
    );
}
