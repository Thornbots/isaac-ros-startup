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

use std::fs;
use std::io::Write;
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Command, Stdio};

use common::TempDir;

fn stamp(log: &Path, input: &[u8]) -> String {
    let mut child = Command::new(env!("CARGO_BIN_EXE_log-stamp"))
        .arg(log)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(input).unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    String::from_utf8(output.stdout).unwrap()
}

/// The text after `[ 12345.678 12:34:56.789?] `.
fn unstamped(line: &str) -> &str {
    let (stamp, text) = line
        .strip_prefix('[')
        .and_then(|rest| rest.split_once("] "))
        .unwrap_or_else(|| panic!("no stamp: {line:?}"));
    let (uptime, wall) = stamp.trim_start().split_once(' ').unwrap();
    let shape = |text: &str| text.replace(|c: char| c.is_ascii_digit(), "0");
    let whole = shape(uptime).trim_start_matches('0').to_owned();
    assert!(whole == ".000" && !uptime.starts_with('.'), "{line:?}");
    assert_eq!(
        shape(wall.strip_suffix('?').unwrap_or(wall)),
        "00:00:00.000",
        "{line:?}"
    );
    text
}

#[test]
fn lines_are_stamped_and_mirrored_to_the_log() {
    let root = TempDir::new("log-mirror");
    let log = root.0.join("run.log");
    let output = stamp(&log, b"first\r\nsecond\npartial");
    assert_eq!(fs::read_to_string(&log).unwrap(), output);
    let lines: Vec<_> = output.lines().map(unstamped).collect();
    assert!(lines[0].starts_with("[clock] NTP "), "{output}");
    assert_eq!(lines[1..], ["first", "second", "partial"]);
    assert!(output.ends_with('\n'));
}

#[test]
fn an_existing_log_is_appended_to_and_bad_utf8_replaced() {
    let root = TempDir::new("log-append");
    let log = root.0.join("run.log");
    fs::write(&log, "previous run\n").unwrap();
    let output = stamp(&log, b"bad \xff byte\n");
    assert_eq!(
        fs::read_to_string(&log).unwrap(),
        format!("previous run\n{output}")
    );
    assert!(output.contains("bad \u{fffd} byte\n"));
}

#[test]
fn an_unwritable_log_keeps_the_journal() {
    let root = TempDir::new("log-missing");
    let log = root.0.join("missing/run.log");
    let output = stamp(&log, b"keep the journal\n");
    let complaint = format!(
        "[log-stamp] cannot open {} (No such file or directory); journal only\n",
        log.display()
    );
    assert!(output.starts_with(&complaint), "{output}");
    assert!(output.contains("keep the journal\n") && !log.exists());
}

#[test]
fn a_full_disk_keeps_the_journal() {
    let output = stamp(Path::new("/dev/full"), b"keep the journal\n");
    let complaint = "[log-stamp] /dev/full write failed (No space left on device); journal only\n";
    assert_eq!(output.matches(complaint).count(), 1, "{output}");
    assert!(output.contains("keep the journal\n"));
}

#[test]
fn an_empty_non_blocking_stdin_is_not_the_end() {
    let root = TempDir::new("log-nonblocking");
    let log = root.0.join("run.log");
    let (mut writer, reader) = UnixStream::pair().unwrap();
    reader.set_nonblocking(true).unwrap();
    let child = Command::new(env!("CARGO_BIN_EXE_log-stamp"))
        .arg(&log)
        .stdin(OwnedFd::from(reader))
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    std::thread::sleep(std::time::Duration::from_millis(200));
    writer.write_all(b"late\n").unwrap();
    drop(writer);
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    assert!(String::from_utf8(output.stdout)
        .unwrap()
        .ends_with("] late\n"));
}
