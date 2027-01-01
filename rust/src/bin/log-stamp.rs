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

//! Copies stdin to stdout and to a log file, stamping each line with uptime and wall time.

use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::{self, ErrorKind, Read, Write};
use std::os::fd::AsFd;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::ExitCode;
use std::sync::mpsc::{sync_channel, Receiver, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use thornbots_host::sys::{local_time, uptime, LocalTime};
use thornbots_host::{reason, say};

/// s
const TICK: f64 = 1.0;

/// Seconds since the epoch.
fn wall() -> f64 {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(since) => since.as_secs_f64(),
        Err(before) => -before.duration().as_secs_f64(),
    }
}

fn local() -> LocalTime {
    local_time(wall().floor() as i64)
}

fn full_wall() -> String {
    let now = local();
    format!("{} {} {}", now.date, now.time, now.zone)
}

fn synced() -> bool {
    Path::new("/run/systemd/timesync/synchronized").exists()
}

struct Output {
    path: OsString,
    log: Option<File>,
    last_sync: Instant,
    /// Held back until `flush`, so a burst of lines is one write to the journal.
    journal: Vec<u8>,
}

impl Output {
    fn open(path: OsString) -> Self {
        let mut output = Self {
            log: None,
            path,
            last_sync: Instant::now(),
            journal: Vec::new(),
        };
        match OpenOptions::new()
            .append(true)
            .create(true)
            .open(&output.path)
        {
            Ok(log) => output.log = Some(log),
            Err(error) => output.journal_only("cannot open ", "", &error),
        }
        output
    }

    fn journal_only(&mut self, before: &str, after: &str, error: &io::Error) {
        self.journal.extend(b"[log-stamp] ");
        self.journal.extend(before.bytes());
        self.journal.extend(self.path.as_bytes());
        let end = format!("{after} ({}); journal only\n", reason(error));
        self.journal.extend(end.bytes());
    }

    fn emit(&mut self, line: &str) {
        let now = wall();
        let text = format!(
            "[{:9.3} {}.{:03}{}] {line}\n",
            uptime(),
            local().time,
            ((now - now.floor()) * 1000.0) as u32,
            if synced() { "" } else { "?" },
        );
        self.journal.extend(text.bytes());
        if let Some(Err(error)) = self.log.as_mut().map(|log| log.write_all(text.as_bytes())) {
            self.journal_only("", " write failed", &error);
            self.log = None;
        }
    }

    fn flush(&mut self) {
        let mut stdout = io::stdout().lock();
        let _ = stdout
            .write_all(&self.journal)
            .and_then(|()| stdout.flush());
        self.journal.clear();
    }

    fn sync(&mut self) {
        if let Some(log) = &self.log {
            let _ = log.sync_all();
        }
        self.last_sync = Instant::now();
    }
}

struct ClockWatch {
    was_synced: bool,
    /// Wall time minus uptime, s.
    offset: f64,
}

impl ClockWatch {
    fn start(output: &mut Output) -> Self {
        let watch = Self {
            was_synced: synced(),
            offset: wall() - uptime(),
        };
        if watch.was_synced {
            output.emit(&format!("[clock] NTP synced, wall {}", full_wall()));
        } else {
            output.emit("[clock] NTP not synced: wall times marked ? until it is");
        }
        watch
    }

    fn check(&mut self, output: &mut Output) {
        let offset = wall() - uptime();
        if !self.was_synced && synced() {
            self.was_synced = true;
            output.emit(&format!(
                "[clock] NTP synced, wall {} (stepped {:+.1} s)",
                full_wall(),
                offset - self.offset
            ));
            self.offset = offset;
        }
        if (offset - self.offset).abs() > 0.5 {
            output.emit(&format!(
                "[clock] wall clock stepped {:+.1} s",
                offset - self.offset
            ));
            self.offset = offset;
        }
    }
}

/// Stdin, read on its own thread so the clock is checked even while nothing arrives.
fn read_stdin() -> Receiver<Vec<u8>> {
    let (chunks, receiver) = sync_channel(0);
    thread::spawn(move || {
        let Ok(stdin) = io::stdin().as_fd().try_clone_to_owned() else {
            return;
        };
        let mut stdin = File::from(stdin);
        let mut chunk = vec![0; 65536];
        loop {
            match stdin.read(&mut chunk) {
                Ok(count @ 1..) => {
                    if chunks.send(chunk[..count].to_vec()).is_err() {
                        return;
                    }
                }
                // Another holder of the pipe can make it non-blocking.
                Err(error) if error.kind() == ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(20));
                }
                Err(error) if error.kind() == ErrorKind::Interrupted => {}
                Ok(0) | Err(_) => return,
            }
        }
    });
    receiver
}

fn main() -> ExitCode {
    let mut args = std::env::args_os().skip(1);
    let (Some(path), None) = (args.next(), args.next()) else {
        say(io::stderr(), "Usage: log-stamp LOG_FILE");
        return ExitCode::from(2);
    };
    let mut output = Output::open(path);
    let mut clock = ClockWatch::start(&mut output);
    let chunks = read_stdin();
    let mut partial = Vec::new();
    loop {
        let chunk = match chunks.recv_timeout(Duration::from_secs_f64(TICK)) {
            Ok(chunk) => Some(chunk),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => break,
        };
        clock.check(&mut output);
        if let Some(chunk) = chunk {
            partial.extend(chunk);
            let complete = partial
                .iter()
                .rposition(|&b| b == b'\n')
                .map_or(0, |i| i + 1);
            for line in partial[..complete].split_inclusive(|&b| b == b'\n') {
                let line = String::from_utf8_lossy(&line[..line.len() - 1]);
                output.emit(line.trim_end_matches('\r'));
            }
            partial.drain(..complete);
        }
        output.flush();
        if output.last_sync.elapsed().as_secs_f64() >= TICK {
            output.sync();
        }
    }
    clock.check(&mut output);
    if !partial.is_empty() {
        output.emit(&String::from_utf8_lossy(&partial));
    }
    output.flush();
    output.sync();
    ExitCode::SUCCESS
}
