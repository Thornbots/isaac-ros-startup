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

#![allow(dead_code)]

use std::fs::{self, Permissions};
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;

/// A directory that is removed when dropped.
pub struct TempDir(pub PathBuf);

impl TempDir {
    pub fn new(name: &str) -> Self {
        let path = std::env::temp_dir().join(format!("thornbots-{name}-{}", std::process::id()));
        fs::create_dir(&path).unwrap();
        Self(path)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub fn write(path: &Path, data: impl AsRef<[u8]>, mode: u32) {
    fs::write(path, data).unwrap();
    fs::set_permissions(path, Permissions::from_mode(mode)).unwrap();
}

/// A symlink counts, even a broken one.
pub fn present(path: &Path) -> bool {
    path.symlink_metadata().is_ok()
}

pub struct Helper<'a> {
    pub root: &'a Path,
    pub request: &'a Path,
    pub expected: &'a str,
    /// Written by the fake command.
    pub called: &'a Path,
    pub fake: &'a Path,
    /// (request directory, command) -> exit status
    pub run: &'a dyn Fn(&Path, &Path) -> i32,
}

/// Everything a helper must refuse, without running its command.
pub fn refuses_bad_requests(helper: &Helper) {
    let Helper {
        root,
        request,
        expected,
        called,
        fake,
        run,
    } = *helper;
    let requests = request.parent().unwrap();
    assert!(
        run(requests, fake) == 0 && !called.exists(),
        "missing request ran the command"
    );

    let cut = &expected[..expected.len() - 1];
    for data in [
        String::new(),
        cut.into(),
        format!("{expected}extra"),
        format!("{expected}\0"),
        format!("{cut}X"),
    ] {
        write(request, &data, 0o600);
        assert!(run(requests, fake) != 0, "accepted {data:?}");
        assert!(!present(request) && !called.exists(), "{data:?}");
    }

    let target = root.join("target");
    write(&target, expected, 0o600);
    symlink(&target, request).unwrap();
    assert!(
        run(requests, fake) != 0 && !called.exists(),
        "symlink accepted"
    );
    assert!(target.exists() && !present(request), "symlink not consumed");

    fs::hard_link(&target, request).unwrap();
    assert!(
        run(requests, fake) != 0 && !called.exists(),
        "hard link accepted"
    );
    assert!(!present(request));

    let mkfifo = Command::new("mkfifo")
        .args(["-m", "600"])
        .arg(request)
        .status();
    assert!(mkfifo.unwrap().success());
    assert!(
        run(requests, fake) != 0 && !called.exists(),
        "FIFO accepted"
    );
    assert!(!present(request));

    fs::create_dir(request).unwrap();
    assert!(
        run(requests, fake) != 0 && !called.exists(),
        "directory accepted"
    );
    fs::remove_dir(request).unwrap();

    write(request, expected, 0o644);
    assert!(
        run(requests, fake) != 0 && !called.exists(),
        "broad permissions accepted"
    );

    write(request, expected, 0o600);
    assert!(run(requests, &root.join("missing-command")) != 0);
    assert!(!present(request), "failed exec replayed the request");

    let linked = root.join("linked-directory");
    symlink(requests, &linked).unwrap();
    write(request, expected, 0o600);
    assert!(
        run(&linked, fake) != 0 && !called.exists(),
        "directory symlink accepted"
    );
    fs::remove_file(request).unwrap();
}
