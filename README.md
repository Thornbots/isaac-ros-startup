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

`install.sh` installs the helpers and unit and writes `/etc/thornbots/launch.env`,
keeping an existing one unless `--reset-config`. Re-run it after pulling changes here.
It builds the helpers on the robot and **installs apt's `cargo` if there is none, which
needs the internet once**. If that or the build fails, the installed helpers stay as they were.

Build and test without the service (needs CMake, Python and Rust 1.75 or newer, no CUDA):

```bash
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel 2
ctest --test-dir build --output-on-failure
```

## Use

- Logs: `journalctl -u thornbots -f`; per run `$LOG_DIR/thornbots-run<N>.log`, bag
  (MCAP) and node logs in `$LOG_DIR/thornbots-run<N>/{bag,ros}/`; newest at
  `$LOG_DIR/latest.log` and `$LOG_DIR/latest/`.
- Foxglove: `ws://<robot IP>:8765`, read-only. `THORNBOTS_FOXGLOVE=false` turns
  it off (so does an old `ENABLE_FOXGLOVE=false` when that line is absent).
- After editing `launch.env`: `sudo systemctl restart thornbots`.
- Shell in the stack: `docker exec -it -u admin thornbots-runtime bash`.
- Development: `sudo systemctl stop thornbots` (`disable` keeps it off across
  boots). **Stop it before `isaac-ros activate`**: both want the camera, lidar and
  `/dev/ttyTHS1`.
- By hand: `sudo /usr/local/bin/thornbots-start.sh`, then
  `sudo systemctl start systemd-timesyncd`.

Settings are in [`launch.env`](launch.env). `AUTO_LAUNCH_ARGS` adds `name:=value`
arguments to `auto.launch.py`, such as surveyed team starts
([field-day workflow](../thornbots_pkg/README.md#field-day-and-room-workflow)).

**The overlay must match the image.** With `USE_WS_OVERLAY=true` (default) the
service runs the workspace overlay and refuses to start if it is missing or was
built against an image other than the workspace's `.robot-image`; rebuild with
`build_robot_overlay.sh`. It never pulls or builds at boot. For recovery,
`USE_WS_OVERLAY=false` runs the applications baked into the image. It accepts
`true`/`false` in any case or `1`/`0`; empty means `true`, and anything else stops startup. Older versions read
`True` and `1` as off, so check existing robots before upgrading. An explicit
`THORNBOTS_IMAGE` overrides the pin.

## Boot time

`journalctl -b -u thornbots | grep '\[boot\]'` shows each stage with its uptime.
The first start without a TensorRT plan builds it from the ONNX, which takes
minutes. If GPU firmware fails to load (`Bootstrap HS ACR failed` in `dmesg`),
`thornbots-start.sh` reboots, at most twice in a row (`/var/lib/thornbots/gpu-reboots`).

## Host requests

Opt-ins let the container ask the host for one fixed action. They are off by
default and survive reinstalling, even with `--reset-config`. `install.sh` always
installs the unused mapping-mode `mmm-poweroff` helper; `--enable-mmm-shutdown`
also enables its power-off unit (`thornbots-mmm-poweroff.path`): don't.

- Writers create a `0600` temporary file in the request directory and rename it
  to the final name; never create the directory (missing means off). The helper
  refuses anything else, removes the request before acting and never retries.
- The directory is root-owned `0730`, group `HOST_USER_GID` (else the
  workspace's): only trusted robot processes may be in that group.
- A request left while the watcher was stopped runs when it starts: remove it
  before re-enabling.
- Repeated invalid requests trip systemd's start limit: remove the entry,
  `sudo systemctl reset-failed` the `.service` and `.path`, restart the `.path`.

### Match Wi-Fi disconnect (opt-in)

Disconnects every Wi-Fi device when the battle starts: the
[guard node](../thornbots_pkg/README.md#match_wifi_guard) writes
`MATCH_BATTLE_WIFI_OFF\n` to `/run/thornbots-net/wifi-off.request`. **Wi-Fi stays
off until a reboot or manual connection**, so Foxglove and SSH over Wi-Fi drop too.

On the sentry host, after updating the image or building the overlay, with the
real workspace path:

```bash
sudo bash install.sh --enable-match-wifi-off --ws /home/blaise/workspaces/isaac_ros-dev
sudo /usr/local/lib/thornbots/eduroam.sh
sudo systemctl restart thornbots
journalctl -u thornbots-match-wifi-off.service    # what the helper did
```

`eduroam.sh` makes existing eduroam profiles system-wide, autoconnecting and
preferred, or prints the `nmcli --ask` commands to add one. Register the robot's
Wi-Fi MAC in ClearPass first: until then eduroam is a captive portal, which also
cuts Tailscale. **Never put passwords in this repository or `launch.env`.**

To disable, then reboot to get Wi-Fi back:

```bash
sudo systemctl stop thornbots
sudo systemctl disable --now thornbots-match-wifi-off.path
sudo rm -f /etc/thornbots/match-wifi-off.enabled /etc/tmpfiles.d/thornbots-net.conf
sudo rm -f /run/thornbots-net/wifi-off.request
sudo systemctl start thornbots
```

## Design notes

**Clock.** A clock step under a running stack breaks stamps, so the service
restores the last saved time and stops `systemd-timesyncd` while it runs: the
clock syncs only between runs, and an air-gapped run is off by however long the
robot was off. A step over 1 s restarts the stack. If either launch exits, the
whole stack restarts.

**Logs.** Runs are numbered; lines carry uptime and wall time (`?` until NTP).
**At start the oldest runs are deleted** while under `LOG_MIN_FREE_GB` is free,
keeping the newest `LOG_KEEP_RUNS`.

**Per-run bag.** `thornbots-launch.sh` lists the topics; colour frames are JPEG.
**A battery pull loses about a second** and leaves no `metadata.yaml`:
`ros2 bag reindex <dir>/bag -s mcap` rebuilds it (Foxglove opens the `.mcap`
without it). The stack keeps running if the recorder or Foxglove dies.

**Model size.** `NETWORK_IMAGE_WIDTH` and `NETWORK_IMAGE_HEIGHT` must be the ONNX's input size.
The service reads it from the file and refuses to start on a mismatch, before any engine build.
Changing models is five `launch.env` lines: the plan, the ONNX, the width, the height and
`CONFIDENCE_THRESHOLD`. The log's `vision:` line shows them beside the panel size the depth node uses.

**Clocks.** `LOCK_CLOCKS=true` runs `jetson_clocks` at each start; the governors otherwise add about
4 ms a frame at 960x544. It lasts until reboot and leaves the power mode alone; the log names that mode.

**Engine plan.** `engine-plan.sh` records a plan's hash in `<plan>.sha256` once
it loads; an empty or mismatched plan moves to `<plan>.rejected` and is rebuilt
from the ONNX (without it, the service keeps restarting). **After copying in a
plan by hand, delete its `.sha256`.** A load hanging past `ENGINE_LOAD_TIMEOUT_S`
restarts the stack once per boot, then runs without detections.

**Camera power cycle.** Hero's D435i doesn't enumerate at boot until its hub port
loses power. `CAMERA_POWER_HUBS` names hubs to switch off for 5 s when no
RealSense is present; list both the USB3 and USB2 hub. Other devices on them drop too.

**DDS.** With `THORNBOTS_REMOTE_DDS=false` (default, `fastdds_local.xml`) other
machines see nothing: use Foxglove, or set `true` and restart to use `ros2` from a
laptop on the robot's `ROS_DOMAIN_ID`. `[boot] DDS profile` says which applied.
Shells: [shell discovery](../isaac_ros_common/docker/README.md#shell-discovery).

**Domain per robot.** `ROS_DOMAIN_ID` defaults by hostname: sentry 7, standard 3,
otherwise (hero) 1. On a shared domain a robot can receive another's TF and team colour.

## Constraints

- `rust/`: no dependencies and `rust-version` 1.75, Ubuntu 24.04's. Robots rebuild the
  helpers offline, and two run as root. The libc calls std lacks are declared in
  `rust/src/sys.rs`, whose flag values differ between x86-64 and arm64.
- `thornbots-start.sh`, `docker run`: keep flags aligned with aarch64
  isaac-ros-cli `run_dev.py`. Never mount the host's `/dev` over `/dev`: it hides
  the GPU, CUDA fails with error 801 and NITROS segfaults. The lidar is read
  through `/host-dev`.
- `thornbots.service`: don't add `network-online.target`; matches are air-gapped.
  With remote DDS on, nodes started before Wi-Fi are unreachable remotely until
  a restart.
- `logind-thornbots.conf`: keep `RemoveIPC=no`, or Fast DDS shared memory is
  deleted 10 s after the last SSH logout and nodes silently stop hearing each other.
- `thornbots-launch.sh`: never set `ROS_AUTOMATIC_DISCOVERY_RANGE=LOCALHOST` with
  `fastdds_local.xml`; LOCALHOST reaches only participants 0-31 and the stack has more.
- `thornbots-launch.sh` jobs: keep `setsid env --default-signal=INT`, or the bag
  and launches are killed instead of closed.
- `enable_serial_bridge:=False` on the YOLO launch: `auto.launch.py` owns `/dev/ttyTHS1`.
- Tests slice the scripts at comments such as `# ── Image:` and
  `# One MCAP bag per run`; search `tests/` and `isaac_ros_common/tests/` first.
- Don't disable `nv-tee-supplicant` on the host: GPU firmware loading needs it.

## Licence

[GPL 3.0](LICENSE) or later. `rust/src/bin/cuda-probe.rs` is under Apache 2.0, because it loads NVIDIA's closed library.
