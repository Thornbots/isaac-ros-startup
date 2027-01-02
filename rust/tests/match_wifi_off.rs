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
use std::path::Path;

use common::{present, refuses_bad_requests, write, Helper, TempDir};
use thornbots_host::match_wifi_off::match_wifi_off;

const EXPECTED: &str = "MATCH_BATTLE_WIFI_OFF\n";

// One test, so that no other thread forks while a fake command is open for writing (ETXTBSY).
#[test]
fn only_a_valid_request_disconnects_every_wifi_device_once() {
    let root = TempDir::new("wifi-test");
    let root = root.0.as_path();
    let requests = root.join("requests");
    let (request, called) = (requests.join("wifi-off.request"), root.join("called"));
    let fake = root.join("fake-nmcli");
    fs::create_dir(&requests).unwrap();
    let run = |directory: &Path, command: &Path| i32::from(match_wifi_off(directory, command));

    let script = format!(
        r#"#!/bin/sh
[ ! -e '{}' ] || exit 8
if [ "$*" = '-t -f DEVICE,TYPE device' ]; then
  printf '%s\n' 'eth0:ethernet' 'wlan0:wifi' 'wl\:an1:wifi' 'p2p0:wifi-p2p'; exit 0
fi
[ "$#" = 3 ] && [ "$1" = device ] && [ "$2" = disconnect ] || exit 9
printf '%s\n' "$3" >> '{}'
"#,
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
    assert!(!present(&request));
    assert_eq!(fs::read_to_string(&called).unwrap(), "wlan0\nwl:an1\n");
    fs::remove_file(&called).unwrap();
    assert!(
        run(&requests, &fake) == 0 && !called.exists(),
        "request replayed"
    );

    for (mode, status, disconnected) in [
        ("enumerate-fail", 1, None),
        ("disconnect-fail", 1, Some("wlan0\nwlan1\n")),
        ("no-wifi", 0, None),
    ] {
        let script = format!(
            r#"#!/bin/sh
if [ "$1" = -t ]; then
  [ '{mode}' != enumerate-fail ] || exit 6
  [ '{mode}' != no-wifi ] || {{ echo eth0:ethernet; exit 0; }}
  printf '%s\n' wlan0:wifi wlan1:wifi; exit 0
fi
echo "$3" >> '{}'
[ "$3" != wlan0 ]
"#,
            called.display()
        );
        write(&fake, script, 0o700);
        write(&request, EXPECTED, 0o600);
        assert_eq!(run(&requests, &fake), status, "{mode}");
        assert!(!present(&request), "{mode} replayed the request");
        assert_eq!(
            fs::read_to_string(&called).ok().as_deref(),
            disconnected,
            "{mode}"
        );
        let _ = fs::remove_file(&called);
    }
}
