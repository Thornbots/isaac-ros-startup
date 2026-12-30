# isaac-ros-startup

Starts the robot stack at boot: a systemd service that runs our Isaac ROS image
with `thornbots_pkg`'s `auto.launch.py` and the YOLO launch from
`realsense-yolov8-nitros-bridge`.

## Install

Prepare the registry image and build the robot overlay using the
[image workflow](../isaac_ros_common/docker/README.md#building-the-robots-image), then:

```bash
sudo bash install.sh            # or: --ws /path/to/isaac_ros-dev
sudo systemctl start thornbots
journalctl -u thornbots -f
```

`install.sh` builds the C++ helpers, copies scripts and binaries to
`/usr/local/lib/thornbots` and `/usr/local/bin`, enables the unit and writes
`/etc/thornbots/launch.env`. It keeps an existing `launch.env`; `--reset-config`
rewrites it. Re-run it after pulling changes here.

Build and test without starting the service (no CUDA needed):

```bash
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel 2
ctest --test-dir build --output-on-failure
```

## Use

| | |
|---|---|
| Logs, live | `journalctl -u thornbots -f` |
| Logs, per run | `$LOG_DIR/thornbots-run<N>.log`, newest at `$LOG_DIR/latest.log` |
| Bag and node logs, per run | `$LOG_DIR/thornbots-run<N>/bag/` (MCAP) and `ros/`, newest at `$LOG_DIR/latest/` |
| Read the bag | `ros2 bag info <dir>/bag`, or open its `.mcap` files in Foxglove |
| Watch live | Foxglove → `ws://<robot IP>:8765` (read-only). `THORNBOTS_FOXGLOVE=false` turns it off; without that line, an old `ENABLE_FOXGLOVE=false` does too |
| Restart after editing `launch.env` | `sudo systemctl restart thornbots` |
| Shell in the running stack | `docker exec -it -u admin thornbots-runtime bash` |
| Stop for development | `sudo systemctl stop thornbots` (and `disable` to keep it off across boots) |
| Run the start script by hand | `sudo /usr/local/bin/thornbots-start.sh`, then `sudo systemctl start systemd-timesyncd` |

Stop the service before `isaac-ros activate`: both want the camera, the
lidar and `/dev/ttyTHS1`.

Settings are in [`launch.env`](launch.env). `AUTO_LAUNCH_ARGS` adds `name:=value`
arguments to `auto.launch.py`, such as surveyed team starts; see the
[field-day and room workflow](../thornbots_pkg/README.md#field-day-and-room-workflow).

**Application source.** With `USE_WS_OVERLAY=true`, the default, the service runs the
workspace overlay and requires that it was built against the image in the workspace's
`.robot-image`. A missing overlay or an image mismatch stops the start; rebuild with
`build_robot_overlay.sh`. It never pulls or builds at boot, so it works without
internet. For recovery, `USE_WS_OVERLAY=false` runs the applications baked into the
image. An explicit `THORNBOTS_IMAGE` overrides the saved pin.

## Boot time

`journalctl -b -u thornbots | grep '\[boot\]'` shows each stage with its uptime. The
first start without a TensorRT plan builds it from the ONNX, which takes minutes.

If the GPU's firmware fails to load at boot (`Bootstrap HS ACR failed` in `dmesg`),
only a reboot brings CUDA back, so `thornbots-start.sh` reboots, at most twice in a row
(`/var/lib/thornbots/gpu-reboots`).

## Host requests

Two opt-ins let the container ask the host for one fixed action. Both are off by
default, and reinstalling keeps an opt-in, even with `--reset-config`.

- **Contract:** write the exact bytes to a new temporary file in the request directory,
  mode `0600` with one hard link, close it, then rename it to the final name. Never
  write the final name directly or create the directory; a missing directory means the
  feature is off.
- The host helper refuses symlinks, hard links, other modes and extra bytes. It removes
  the request before acting and never retries, so fix the cause and submit a new one.
- The request directory is root-owned, mode `0730`, with group `HOST_USER_GID` (the
  workspace's group if blank). Choose a group restricted to trusted robot processes.
- A request left while the watcher was stopped runs when it starts. Remove unwanted ones
  before re-enabling. `/run` is cleared at reboot.
- After repeated invalid requests, systemd's start limit stops the watcher: remove the
  entry (a directory needs `rmdir`), run `sudo systemctl reset-failed` on its `.service`
  and `.path`, then restart the `.path`.

### MMM shutdown (opt-in)

Powers the Jetson off after a validated map save. The
[mapping node](../thornbots_pkg/README.md#mcb-mapping-machine) writes
`MMM_READY_SAVE_COMPLETE\n` to `/run/thornbots-mmm/poweroff.request`, only once the
map's files are durable.

```bash
sudo bash install.sh --enable-mmm-shutdown
sudo systemctl restart thornbots
journalctl -u thornbots-mmm-poweroff.service      # what the helper did
```

To disable, stop `thornbots`, then:

```bash
sudo systemctl disable --now thornbots-mmm-poweroff.path
sudo rm -f /etc/thornbots/mmm-shutdown.enabled /etc/tmpfiles.d/thornbots-mmm.conf
sudo rm -f /run/thornbots-mmm/poweroff.request
```

### Match Wi-Fi disconnect (opt-in)

Disconnects every Wi-Fi device when the battle starts. The
[guard node](../thornbots_pkg/README.md#match_wifi_guard) writes
`MATCH_BATTLE_WIFI_OFF\n` to `/run/thornbots-net/wifi-off.request`. **Wi-Fi stays off
until a reboot or a manual connection**, so Foxglove and SSH over Wi-Fi drop too.

On the sentry host, after updating the image or building the overlay, with the real
workspace path:

```bash
sudo bash install.sh --enable-match-wifi-off --ws /home/blaise/workspaces/isaac_ros-dev
sudo /usr/local/lib/thornbots/eduroam.sh
sudo systemctl restart thornbots
journalctl -u thornbots-match-wifi-off.service    # what the helper did
```

`eduroam.sh` makes existing eduroam profiles system-wide, autoconnecting and preferred.
If there are none, it prints the `nmcli --ask` commands to add one. Register the robot's
Wi-Fi MAC in ClearPass first: until then eduroam gives only a captive portal, which also
cuts Tailscale. Never put passwords in this repository or `launch.env`.

To disable, then reboot to get Wi-Fi back:

```bash
sudo systemctl stop thornbots
sudo systemctl disable --now thornbots-match-wifi-off.path
sudo rm -f /etc/thornbots/match-wifi-off.enabled /etc/tmpfiles.d/thornbots-net.conf
sudo rm -f /run/thornbots-net/wifi-off.request
sudo systemctl start thornbots
```

## Design notes

**Restarts.** If either launch exits, `thornbots-launch.sh` stops the other and the
container exits, so systemd restarts the whole stack.

**Clock.** The Jetsons have no usable clock at boot, and a wall-clock step under a
running stack breaks every node's stamps: the camera container aborts and amcl drops out.
So `thornbots-start.sh` waits for the RTC to load, restores the last saved time and stops
`systemd-timesyncd` for the run; `ExecStopPost` starts it again. The clock therefore syncs
only between runs, and an air-gapped run is off by however long the robot was off. If the
clock still steps by more than 1 s, a watcher restarts the stack.

**Logs.** Runs are numbered by a counter, not the date. `log-stamp` prefixes each line with
seconds since boot, which never step, and the wall time, marked `?` until NTP syncs.
At each start the oldest runs are deleted while the disk has under `LOG_MIN_FREE_GB`
free, always keeping the newest `LOG_KEEP_RUNS`.

**Per-run bag.** `thornbots-launch.sh` lists the topics; colour frames are recorded as
JPEG. A battery pull loses about a second and leaves no `metadata.yaml`:
`ros2 bag reindex <dir>/bag -s mcap` rebuilds it, and Foxglove opens the `.mcap` files
without it. If the recorder or Foxglove dies, the stack keeps running.

**Engine plan.** TensorRT saves a plan without a rename or fsync, so a battery pull can
leave a broken file. `engine-plan.sh` builds into `<plan>.building` and renames it once it
has loaded, with its hash in `<plan>.sha256`. At start:

| Plan | Action |
| --- | --- |
| Matches its `.sha256` | Loaded |
| No `.sha256` (copied in) | Loaded; marked if that works, else moved to `<plan>.rejected` and rebuilt on the restart |
| Empty, or differs from its `.sha256` | Moved to `<plan>.rejected`; rebuilt |

- After copying in a plan by hand, delete its `.sha256`.
- Without the ONNX nothing can be rebuilt, so the service keeps restarting with an error
  naming both files.
- A TensorRT that hangs past `ENGINE_LOAD_TIMEOUT_S` restarts the stack once per boot. If it
  hangs again the stack stays up without detections, because a restart costs navigation.
  Builds have no limit by default: too short a limit would cut one off.

**Camera power cycle.** Hero's D435i does not enumerate at boot until its hub port loses
power. `CAMERA_POWER_HUBS` names the hubs to switch off for 5 s when no RealSense is
present. List both the USB3 and USB2 hub: a port loses power only when both are off. Other
devices on those hubs drop too.

**DDS.** `THORNBOTS_REMOTE_DDS=false`, the default, sends no discovery to other machines, so
`ros2 topic list` from a laptop shows nothing; use Foxglove. Everything the launcher starts
uses `thornbots_pkg`'s `fastdds_local.xml`. Set it to `true` and restart to use `ros2` from a
laptop, which must be on the robot's `ROS_DOMAIN_ID`. `[boot] DDS profile` in the journal says
which profile applied. Shells: [shell discovery](../isaac_ros_common/docker/README.md#shell-discovery).

**Domain per robot.** Each robot has its own `ROS_DOMAIN_ID` (sentry 7, standard 3, hero 1).
On a shared one, a robot can receive another's TF and team colour.

## Constraints

- `thornbots-start.sh`, `docker run`: keep the flags aligned with aarch64 isaac-ros-cli
  `run_dev.py`. Never mount the host's `/dev` over `/dev`: it hides the GPU devices, CUDA fails
  with error 801 and NITROS segfaults. The hotplugging lidar is read through `/host-dev`.
- `thornbots.service`: don't add `network-online.target`. The robot runs air-gapped in a match.
  With remote DDS on, nodes started before Wi-Fi is up are unreachable from other machines until
  the service restarts.
- `logind-thornbots.conf`: keep `RemoveIPC=no`. The default deletes Fast DDS's shared memory 10 s
  after the last SSH logout, and nodes silently stop hearing each other.
- `thornbots-launch.sh`, DDS: never use `ROS_AUTOMATIC_DISCOVERY_RANGE=LOCALHOST` when
  `fastdds_local.xml` exists, and never set both. LOCALHOST reaches only participant ids 0-31 and
  the stack has more than 32 participants.
- `thornbots-launch.sh`, jobs: keep `setsid env --default-signal=INT`. Without it SIGINT is ignored
  and the bag and launches are killed instead of closed.
- `enable_serial_bridge:=False` on the YOLO launch: `auto.launch.py` owns `/dev/ttyTHS1`.
- Tests slice the scripts at comments such as `# ── Image:` and `# One MCAP bag per run`. Search
  `tests/` and `isaac_ros_common/tests/` before changing those lines.
- Don't disable `nv-tee-supplicant` on the host: GPU firmware loading depends on it.
