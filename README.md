# isaac-ros-startup

Starts the robot stack at boot: a systemd service that runs our Isaac ROS
image (ROS 2 Jazzy, JetPack 7.2.1) with `thornbots_pkg`'s `auto.launch.py`
and the YOLO launch from `realsense-yolov8-nitros-bridge`. The Humble
version is on the `humble` branch.

## Install

Prepare the registry image and build the robot overlay using the
[image workflow](../isaac_ros_common/docker/README.md#building-the-robots-image), then:

```bash
sudo bash install.sh            # or: --ws /path/to/isaac_ros-dev
sudo systemctl start thornbots
journalctl -u thornbots -f
```

`install.sh` builds the C++17 helpers with the host's `c++` compiler, then
copies the scripts and binaries to `/usr/local/lib/thornbots` and
`/usr/local/bin`, enables the unit, and writes `/etc/thornbots/launch.env`
from `launch.env` with the workspace, UID and GID filled in. It keeps an
existing `launch.env`; `--reset-config` rewrites it. Re-run it after
pulling changes here.

The helpers require only the standard C++ library and POSIX APIs; `cuda-probe`
loads CUDA at runtime, so neither CUDA headers nor a CUDA development library
is needed on the host. Build and test without starting the service:

```bash
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel 2
ctest --test-dir build --output-on-failure
```

## MMM shutdown (opt-in)

The default installation exposes no MMM request mount and enables no shutdown
watcher. On the robot host, `sudo bash install.sh --enable-mmm-shutdown`
installs and enables `thornbots-mmm-poweroff.path` and its oneshot service.
Restart `thornbots` to add the mount and enable `mmm_shutdown_after_save:=true`
through `AUTO_LAUNCH_ARGS`, after any arguments in `launch.env`.
Reinstalling without the flag preserves
an existing opt-in; `--reset-config` only resets launch settings.

The installer adds a tmpfiles rule creating `/run/thornbots-mmm` as root,
mode `0730`, with the configured `HOST_USER_GID` (workspace group if blank).
Only root and that group can traverse/write it; choose a group restricted to
trusted robot processes. The startup script bind-mounts only this directory
at the same container path when `/etc/thornbots/mmm-shutdown.enabled` exists.
The standard aarch64 Isaac ROS CLI container flags remain unchanged; this
mechanism adds no host socket, command channel or new container privileges.
The existing privileged container is trusted, not a security boundary.

**Request contract:** after successful map saving and durable completion of
its required outputs, the in-container C++ mapping node writes exactly the
24 bytes `MMM_READY_SAVE_COMPLETE\n` to a new regular file (one hard link,
mode `0600`) under `/run/thornbots-mmm`, closes it, then atomically renames
it to `/run/thornbots-mmm/poweroff.request`. Use a different temporary name
in that directory; never write the final name incrementally. The node must
make this request only when shutdown is intended. No request ID, arguments,
paths or additional bytes are accepted. A missing mount means shutdown is
disabled; the node must report that rather than create another directory.

The host watcher invokes `mmm-poweroff`, which opens without following
symlinks, rejects nonregular files, hard links and modes other than `0600`,
unlinks the request,
validates the exact contents, then executes `/usr/bin/systemctl poweroff`
with no shell. It has no runtime path or executable overrides. Invalid files
are consumed without shutdown (directories cannot be unlinked and must be
removed manually); failures are logged in
`journalctl -u thornbots-mmm-poweroff.service`. A failed shutdown is not retried:
submit a new request after investigating. If repeated invalid requests (or a
directory at the request path) hit systemd’s start limit, remove the invalid
entry, run `sudo systemctl reset-failed thornbots-mmm-poweroff.service
thornbots-mmm-poweroff.path`, then `sudo systemctl restart
thornbots-mmm-poweroff.path`. `/run` is volatile, so no request
survives a host reboot. Requests left during watcher downtime in the same
boot are processed when it starts; remove them before re-enabling if unwanted.

To disable, first stop `thornbots`, then run on the robot host:

```bash
sudo systemctl disable --now thornbots-mmm-poweroff.path
sudo rm -f /etc/thornbots/mmm-shutdown.enabled /etc/tmpfiles.d/thornbots-mmm.conf
sudo rm -f /run/thornbots-mmm/poweroff.request
```

The next `thornbots` start has no request mount. Installed inactive unit/helper
files are harmless. Host tests exercise the consumer with temporary paths and
a fake executable; they never install units or request real shutdown.

## Match Wi-Fi disconnect (opt-in)

On the sentry host, after updating the image or building the workspace overlay:

```bash
sudo bash install.sh --enable-match-wifi-off --ws /home/blaise/workspaces/isaac_ros-dev
sudo /usr/local/lib/thornbots/eduroam.sh
sudo systemctl restart thornbots
```

Use the actual host workspace path for `--ws`. Reinstalling without the flag,
including `--reset-config`, preserves this opt-in. `eduroam.sh` reuses every
NetworkManager Wi-Fi profile whose SSID is `eduroam`, enables autoconnect and
sets its priority above other Wi-Fi profiles (at least 10). It makes those
profiles system-wide. If none exists, it prints exact interactive `nmcli
--ask` commands to add and activate it: substitute your personal identity.
Register the robot's Wi-Fi MAC in ClearPass first; until then eduroam gives only
a captive portal, which also cuts Tailscale. NetworkManager stores passwords in root-only system profiles;
never put them in this repository or `launch.env`. Re-run the script after
adding a profile. It does not connect or disconnect the current network.

The installer creates `/run/thornbots-net` with mode `0730`, root ownership
and configured `HOST_USER_GID` (workspace group if blank), and enables
`thornbots-match-wifi-off.path`. The marker
`/etc/thornbots/match-wifi-off.enabled` gates the startup bind mount and appends
`match_wifi_off:=true` after the configured `AUTO_LAUNCH_ARGS`. Default installs
and simulation do not enable it. The existing privileged container is trusted;
choose a group restricted to trusted robot processes, as for MMM shutdown.

The [guard node](../thornbots_pkg/README.md#match_wifi_guard) atomically publishes
exactly `MATCH_BATTLE_WIFI_OFF\n` in `wifi-off.request`, a regular file with
one hard link and mode `0600`. It uses a temporary name in the same directory,
never creates the directory and reports write failures without retrying.
The host helper shares MMM's strict validation: no symlinks, extra bytes,
hard links or other modes. It consumes the request before acting, enumerates
`nmcli -t -f DEVICE,TYPE device` and executes `/usr/bin/nmcli device disconnect`
for **every** device of type `wifi`, including RHIT-OPEN connections. No shell,
radio toggle or rfkill is used. Device disconnect suppresses NetworkManager
autoconnect until reboot or an explicit manual connection; the stack never
reconnects at match end. Normal operation restores Wi-Fi only on the next reboot.
Foxglove and SSH over Wi-Fi disappear at battle, including the current session.

The root oneshot uses MMM's filesystem sandbox and permits AF_UNIX for
NetworkManager's system D-Bus socket at `/run/dbus/system_bus_socket`;
`ProtectSystem=strict` does not prevent connecting to that socket. It does not
use `PrivateNetwork` or hide `/run/dbus`. Logs are in
`journalctl -u thornbots-match-wifi-off.service`. Failed disconnects are reported,
and remaining devices are still attempted. Requests are not retried; fix the
cause before submitting another. Requests left while the watcher was stopped
are consumed when it starts. Remove stale requests before re-enabling if unwanted.
Invalid directories at the request path need manual removal; after start-limit
failures, remove the entry, reset both units with `systemctl reset-failed`, then
restart the path unit. `/run` is volatile, so requests do not survive reboot.

To disable, stop the stack first, then run on the host:

```bash
sudo systemctl stop thornbots
sudo systemctl disable --now thornbots-match-wifi-off.path
sudo rm -f /etc/thornbots/match-wifi-off.enabled /etc/tmpfiles.d/thornbots-net.conf
sudo rm -f /run/thornbots-net/wifi-off.request
sudo systemctl start thornbots
```

Disabling does not reconnect Wi-Fi during this boot. Reboot to restore normal
autoconnect. Host tests use fake `nmcli` executables only; hardware acceptance
remains on the [robot checklist](../docs/ROBOT_TESTS.md#robot-acceptance).

## Use

| | |
|---|---|
| Logs, live | `journalctl -u thornbots -f` |
| Logs, per run | `$LOG_DIR/thornbots-run<N>.log`, newest at `$LOG_DIR/latest.log` |
| Bag and node logs, per run | `$LOG_DIR/thornbots-run<N>/bag/` (MCAP) and `ros/`, newest at `$LOG_DIR/latest/` |
| Read the bag | `ros2 bag info <dir>/bag`, or open its `.mcap` files in Foxglove |
| Watch live | Foxglove is on by default (`THORNBOTS_FOXGLOVE=false` in `launch.env` turns it off; an old `ENABLE_FOXGLOVE=false` line still does until removed), then Foxglove → `ws://<robot IP>:8765` (read-only); `FOXGLOVE_ADDRESS=192.168.55.1` limits it to the USB tether |
| Restart after editing `launch.env` | `sudo systemctl restart thornbots` |
| Shell in the running stack | `docker exec -it -u admin thornbots-runtime bash` |
| Stop for development | `sudo systemctl stop thornbots` (and `disable` to keep it off across boots) |

Stop the service before `isaac-ros activate`: both want the camera, the
lidar and `/dev/ttyTHS1`.

New installations default to `USE_WS_OVERLAY=true`. The service uses the
immutable image ID in the host workspace's `.robot-image` and requires a
successful overlay build against that ID (`.robot-overlay-image`). It never
pulls or builds at boot, so startup works without internet. A missing overlay
or an image mismatch fails before launching the stack; rebuild with
`build_robot_overlay.sh` after preparing a different base.

The launcher sources `/opt/ros/jazzy` and the overlay's `local_setup.bash`,
then verifies that all eight application packages resolve inside the overlay.
It never sources the image-baked application workspace in this mode. This
avoids the two-workspace shadowing trap, including stale chained underlays.
Existing `launch.env` files are preserved by installation: set
`USE_WS_OVERLAY=true` after the first successful overlay build. For recovery,
`USE_WS_OVERLAY=false` explicitly runs the tested image snapshot at
`/workspaces/ros2_ws`; an explicit `THORNBOTS_IMAGE` overrides the saved pin.
`true`/`false` work in any case, as do `1`/`0`; any other value stops the start
with an error instead of picking an application.

The service boots with `LOCALIZATION_MODE=amcl`; `AUTO_LAUNCH_ARGS` adds
space-separated `name:=value` arguments to `auto.launch.py`. Set independent
`red_start_x`, `red_start_y`, `blue_start_x` and `blue_start_y` coordinates there
for surveyed starts; omitted coordinates use the defaults in `auto.launch.py`. See the
[launch.env comments](launch.env) and the
[field-day and room workflow](../thornbots_pkg/README.md#field-day-and-room-workflow).

## Boot time

Each stage prints a `[boot] <uptime>s` line to the journal:

```bash
journalctl -b -u thornbots | grep '\[boot\]'
```

`thornbots-start.sh`, `docker run`, `container up`, `CUDA ready` and
`launches started` mark the stages. The first start without
the `ENGINE_REL_PATH` plan builds the TensorRT engine from the ONNX, which takes
minutes; later starts load the saved [engine](#design-notes) once it is known to be complete.

The first start after boot skips the RealSense USB reset (about 5 s,
`camera_initial_reset:=False`); a restart in the same boot does the reset,
in case the camera is what failed. `/run/thornbots-started` marks it.

If the GPU's firmware fails to load at boot (`Bootstrap HS ACR failed` in
`dmesg`), CUDA stays dead until a reboot, so `thornbots-start.sh` reboots,
at most twice in a row (`/var/lib/thornbots/gpu-reboots`).

## Design notes

**Match Wi-Fi and time.** `systemd-timesyncd` is already stopped for the run
(see clock handling below), so losing or restoring Wi-Fi does not cause an NTP
clock step under the stack.

**No `network-online.target`.** The robot runs air-gapped in a match, and
waiting for Wi-Fi costs boot time. Fast DDS picks its interfaces when a
participant starts, so nodes started before Wi-Fi or tailscale are up
aren't reachable from other machines (with remote DDS on) until the service restarts.

**Camera power cycle.** Hero's D435i, on the Orin Nano carrier's on-board
Realtek hub, did not enumerate after cold or warm boots until replugged; udev
rules, autosuspend and the RealSense reset were ruled out, since the host never
saw the device (2026-10-30). Switching every hub port off for 5 s through
sysfs (`.../<hub>-portN/disable`, the hub has per-port power switching)
brought it back. `CAMERA_POWER_HUBS` names the hubs; a USB3 port loses power
only with its USB2 companion, and the kernel doesn't pair these hubs' ports,
so list both halves. A camera counts as present by its RealSense product name
or ID, not Intel's vendor ID alone. It runs only when none is present, before the
container starts. Other devices on those hubs drop for about 5 s.

**Why /host-dev.** `--privileged` gives the container a copy of `/dev` at
start. The lidar (CP210x) can re-enumerate mid-run, so it is read through
the host's live `/dev` mounted at `/host-dev`. Don't mount the host's
`/dev` over `/dev`: that shadows the NVIDIA runtime's CDI GPU devices, the
container user gets `cudaErrorNotSupported` (801) on its first CUDA call,
and NITROS segfaults. `cuda-probe` makes the same CUDA calls NITROS makes
and fails fast with the real error instead.

**Two launches, one container.** The YOLO launch's own serial bridge is off
(`enable_serial_bridge:=False`), because `auto.launch.py` starts
`dji_serial_bridge_node` on `/dev/ttyTHS1`. If either launch exits,
`thornbots-launch.sh` stops the other and the container exits, so systemd
restarts the whole stack. Stopping signals every background job's process
group (SIGINT, then SIGKILL after `STOP_TIMEOUT_S`, default 8 s), so a node
that ignores SIGINT can't keep the container, and the restart, hanging.

**Engine plan.** TensorRTNode saves a new plan without a rename or fsync, so
a battery pull can leave a short file that it would then fail to load on every
boot. So `engine-plan.sh` has it build into `<plan>.building` and, once the
node has loaded and the file has the size the node logged, syncs it, renames
it and records its hash in `<plan>.sha256`. At start:

| Plan | Action |
| --- | --- |
| Matches its `.sha256` | Loaded |
| No `.sha256` (from an older install, or copied in) | Loaded; marked if that works, else moved to `<plan>.rejected` and rebuilt on the restart |
| Empty, or differs from its `.sha256` | Moved to `<plan>.rejected`; rebuilt |

If TensorRT fails to load, the whole stack now stops and restarts instead of
running without detections. A plan that loaded before gets one more try, then
is rebuilt. Without the ONNX nothing can be rebuilt, so the service keeps
restarting with an error naming both files. After copying in a plan by hand,
delete its `.sha256`.

A TensorRT that logs neither success nor failure also restarts the stack,
without touching the plan, once per host boot (recorded in `<plan>.timedout`).
If it hangs again the stack stays up without detections, since a restart mid-run
costs navigation. `launch.env` sets the limits, `0` for none:

| Setting | Default | Why |
| --- | --- | --- |
| `ENGINE_LOAD_TIMEOUT_S` | 300 | A saved plan loaded about 4 s after the launches started (sentry, 2026-10-01, before the 960×960 model) |
| `ENGINE_BUILD_TIMEOUT_S` | 0 | No build time has been measured, and a limit shorter than the build would cut it off. A warning repeats every 10 min |

**Logs survive a bad clock.** The Jetsons boot on the RTC's time, and NTP
can step it by a minute or more once Wi-Fi is up, after the stack has
started (sentry, 2026-10-01: back once, forward ~80 s the next boot). So
`log-stamp` prefixes every line with seconds since boot
(`CLOCK_BOOTTIME`, never stepped) and the wall time, marked `?` until NTP
syncs, and writes a `[clock]` line at the sync and any later step. ROS's own
per-line time (`{date_time_with_ms}`) steps with the clock. Files are named
by a run counter (`/var/lib/thornbots/run-count`), never the date, and sort
in run order; each starts with its boot ID, image and workspace commit. The file is fsynced every second,
because a battery pull is how most runs end.

**Clock steps restart the stack.** A wall-clock step mid-run breaks every
node's stamps: on the sentry (2026-10-03) the camera's
`component_container_mt` aborted (`cannot store a negative time point in
rclcpp::Time`), and on 2026-10-01 a 50 s step took amcl down without
crashing anything. Two steps happen at boot. The sentry's `rtc0`
(`nvvrs-pseq-rtc`) has no battery and loads as a module ~10 s in; as the
kernel's hctosys RTC it then sets the clock to 1970, undoing timesyncd's
restore of its saved time. So `thornbots-start.sh` waits for that (up to
20 s uptime) and restores the saved time itself before `docker run`. The
second is NTP's first sync once Wi-Fi is up, at boot or mid-match, by
however stale the clock is. So the script stops `systemd-timesyncd` for
the run, and the unit's `ExecStopPost` starts it again: the clock syncs
between runs, never under one. A run started air-gapped keeps the
restored time, off by however long the robot was off. The script saves
the time every 60 s as timesyncd would (`touch` on its clock file), so
the next boot restores it. A watcher compares wall time to
`/proc/uptime` every second from just before `docker run`; on a step over
1 s anyway it stops the container, retrying until that works, and the script
exits 75, so systemd restarts the stack. Run by hand, the
script leaves timesyncd stopped: `sudo systemctl start systemd-timesyncd`.

**Per-run bag.** `thornbots-launch.sh` records one MCAP bag per run:
`/rosout` (every node's log, with severity, node and stamp as fields) and
the localization, lidar, referee and CV topics (`/cv/target` and
`/dji_serial_bridge/cv_target` included), opaque MCB debug bytes on
`/dji_serial_bridge/debug` in both normal and match runs, and every colour frame as JPEG on
`/color/image_raw/compressed`. The RealSense node publishes raw only, so an
`image_transport republish` node encodes it (`VIDEO_JPEG_QUALITY`, default
80; `ENABLE_VIDEO=false` drops it). It is split
into 60 s files, written without a cache in 256 KiB zstd chunks
(`mcap-storage.yaml`), so a battery pull loses about a second. That bag has
no `metadata.yaml`; `ros2 bag reindex <dir>/bag -s mcap` rebuilds it (Foxglove
opens the `.mcap` files without it). The recorder is stopped with SIGINT
(`env --default-signal=INT` undoes the ignore a background job of a
non-interactive shell starts with). It isn't watched: if it dies, the stack keeps running.
`ENABLE_BAG=false` turns it off. `ENABLE_BAG`, `ENABLE_VIDEO` and
`ENABLE_SNAPSHOT` take the spellings of `USE_WS_OVERLAY`, but a typo only warns:
the bag and video stay on, snapshots off.

**Pruning.** At each start, `thornbots-start.sh` deletes the oldest runs
(text log and directory) while the log disk has under `LOG_MIN_FREE_GB`
(20) free, always keeping the newest `LOG_KEEP_RUNS` (5). The active
`RUN_NAME` is never deleted, even with `LOG_KEEP_RUNS=0`. The CTest
`log_pruning` exercises the production pruning block with simulated free-space
readings: oldest-first deletion, stopping once space recovers, retention and
active-run protection (including its bag and latest symlinks).

**RemoveIPC.** The stack runs as the workspace owner's UID, the same one
you ssh in as. logind's default `RemoveIPC=yes` deletes that UID's
`/dev/shm` files 10 s after its last session ends, Fast DDS's shared-memory
segments included. Mapped segments keep working, but a sender opens a
receiver's port by name, so after the delete it writes to a new segment
nobody reads: nodes on the robot stop hearing each other without an error.
On the sentry (2026-10-01) the lifecycle manager then lost amcl's or
map_server's heartbeat in 6 of 7 runs, and never brought them back. install.sh
installs `logind-thornbots.conf` (`RemoveIPC=no`).

**Environment.** The image exports `ROS_DOMAIN_ID`, the Fast DDS profile
and `RMW_IMPLEMENTATION` from `/etc/bash.bashrc`, which a non-interactive
shell never reads, so `thornbots-launch.sh` sets them itself.

**Remote DDS is off by default.** `THORNBOTS_REMOTE_DDS=false` in `launch.env`
makes the stack send no discovery to other machines. `auto.launch.py` picks its
nodes' DDS from its `remote_dds` argument: off means `thornbots_pkg`'s
`config/fastdds_local.xml` (shared memory and 127.0.0.1 UDP, peers 127.0.0.1
with participant ids 0-127). Everything else `thornbots-launch.sh` starts (the
YOLO launch, video republisher, bag recorder and Foxglove) now gets that same
file, with no `ROS_AUTOMATIC_DISCOVERY_RANGE` and never the image's Tailscale
profile. They used to get the LOCALHOST range, which announces only to
participant ids 0-31: two of its processes both past id 31 never found each
other, and the stack has more than 32 participants. `auto.launch.py` itself is
started with the environment it always had, so `remote_dds:=true` in
`AUTO_LAUNCH_ARGS` still gives its nodes the image's profile. If the overlay
(or image snapshot) has no `fastdds_local.xml` (`thornbots_pkg` before
2026-11-06), the launcher warns and keeps the LOCALHOST range, as before; the
robot still starts. `[boot] DDS profile ...` in the journal says which applied.
Attached shells get the same transports from the image's `fastdds_shell.xml`
(images built since isaac_ros_common PR 38). `ros2 topic list` from a laptop
shows nothing; use Foxglove. `THORNBOTS_REMOTE_DDS=true` plus
`sudo systemctl restart thornbots` restores the image's peer profile and
cross-machine `ros2`, exactly as before; the robot must also be on the
laptop's `ROS_DOMAIN_ID`. Existing `launch.env` files lack the key and so get
the default (off); they keep an explicit `ENABLE_FOXGLOVE=false`.

**Domain per robot.** Each robot's stack runs on its own `ROS_DOMAIN_ID`
(sentry 7, standard 3, hero 1; `launch.env`), because the profile's
tailscale peers let one robot's TF and `ref_sys` reach another on the same
domain (sentry's flipped standard's team colour, 2026-10-26). A laptop
joining a robot needs `export ROS_DOMAIN_ID=<robot's>`: the image's
`/etc/bash.bashrc` defaults to 1. A shell in the robot's container inherits its
domain, except in images built before common #38, which set 1.
