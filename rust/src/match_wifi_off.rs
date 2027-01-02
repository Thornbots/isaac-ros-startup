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

use std::ffi::{OsStr, OsString};
use std::io;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::Path;
use std::process::{Command, Stdio};

use crate::host_request::{consume, Request};
use crate::{complain, say};

/// Disconnects every Wi-Fi device on a valid request. Returns the exit status.
pub fn match_wifi_off(directory: &Path, nmcli: &Path) -> u8 {
    match consume(directory, "wifi-off.request", b"MATCH_BATTLE_WIFI_OFF\n") {
        Request::Absent => return 0,
        Request::Rejected => return 1,
        Request::Consumed => {}
    }
    let Some(devices) = wifi_devices(nmcli) else {
        say(io::stderr(), "nmcli device enumeration failed");
        return 1;
    };
    let mut status = 0;
    for device in devices {
        let mut line = b"battle: disconnecting Wi-Fi device ".to_vec();
        line.extend(device.as_bytes());
        say(io::stderr(), line);
        if !disconnect(nmcli, &device) {
            status = 1;
        }
    }
    status
}

fn disconnect(nmcli: &Path, device: &OsStr) -> bool {
    let run = Command::new(nmcli)
        .args(["device", "disconnect"])
        .arg(device)
        .status();
    match run {
        Ok(status) => status.success(),
        Err(error) => {
            complain("nmcli disconnect", &error);
            false
        }
    }
}

fn wifi_devices(nmcli: &Path) -> Option<Vec<OsString>> {
    let listing = Command::new(nmcli)
        .args(["-t", "-f", "DEVICE,TYPE", "device"])
        .stdin(Stdio::inherit())
        .stderr(Stdio::inherit())
        .output()
        .map_err(|error| complain("nmcli enumerate", &error))
        .ok()?;
    if !listing.status.success() {
        return None;
    }
    parse_wifi_devices(&listing.stdout)
}

/// None if any row is malformed.
fn parse_wifi_devices(listing: &[u8]) -> Option<Vec<OsString>> {
    let rows = listing.strip_suffix(b"\n").unwrap_or(listing);
    if listing.is_empty() {
        return Some(Vec::new());
    }
    let mut devices = Vec::new();
    for row in rows.split(|&byte| byte == b'\n') {
        let [device, kind] = <[Vec<u8>; 2]>::try_from(fields(row)?).ok()?;
        if device.is_empty() {
            return None;
        }
        if kind == b"wifi" {
            devices.push(OsString::from_vec(device));
        }
    }
    Some(devices)
}

/// nmcli's terse output escapes colons and backslashes. None if it ends inside an escape.
fn fields(row: &[u8]) -> Option<Vec<Vec<u8>>> {
    let mut fields = vec![Vec::new()];
    let mut bytes = row.iter();
    while let Some(&byte) = bytes.next() {
        if byte == b':' {
            fields.push(Vec::new());
            continue;
        }
        let literal = if byte == b'\\' { *bytes.next()? } else { byte };
        fields.last_mut()?.push(literal);
    }
    Some(fields)
}

#[cfg(test)]
mod tests {
    use super::parse_wifi_devices;

    #[test]
    fn rows_are_unescaped_and_malformed_ones_reject_the_listing() {
        let listing = b"eth0:ethernet\nwlan0:wifi\na\\:b\\\\c:wifi\np2p0:wifi-p2p\n";
        assert_eq!(
            parse_wifi_devices(listing).unwrap(),
            ["wlan0", "a:b\\c"].map(std::ffi::OsString::from)
        );
        assert_eq!(parse_wifi_devices(b"wlan0:wifi").unwrap().len(), 1);
        assert_eq!(parse_wifi_devices(b"").unwrap().len(), 0);
        for bad in [
            "\n",
            "wlan0\n",
            ":wifi\n",
            "wlan0:wifi:x\n",
            "wlan0:wifi\\\n",
            "wlan0:wifi\n\n",
        ] {
            assert!(parse_wifi_devices(bad.as_bytes()).is_none(), "{bad:?}");
        }
    }
}
