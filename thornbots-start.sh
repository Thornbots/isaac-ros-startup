#!/bin/bash
# /usr/local/bin/thornbots-start.sh: run the robot stack in a container.
# Called by thornbots.service: systemd -> this script -> docker run ->
# workspace-entrypoint.sh (creates admin) -> gosu admin thornbots-launch.sh.
# Config: /etc/thornbots/launch.env. Blank ISAAC_ROS_WS_HOST, HOST_USER_UID/GID
# and THORNBOTS_IMAGE are auto-detected. Prints [boot] lines with
# /proc/uptime so each stage's boot time is in the journal.
# see README.md for design rationale
set -euo pipefail

boot() { echo "[boot] $(cut -d' ' -f1 /proc/uptime)s $*"; }
boot "thornbots-start.sh"

ENV_FILE=/etc/thornbots/launch.env
LIB_DIR=/usr/local/lib/thornbots
[[ -f "$ENV_FILE" ]] || { echo "ERROR: $ENV_FILE not found" >&2; exit 1; }
# Exported, so the bare `-e VAR` flags below pass them into the container.
set -a
# shellcheck source=/dev/null
source "$ENV_FILE"
set +a

# ── Clock: rtc0 (nvvrs-pseq-rtc on the sentry, no battery) loads as a module
# ~10 s into boot and sets the clock to 1970, undoing timesyncd's restore of
# its saved time. Wait for that (up to 20 s uptime), then redo the restore.
until [[ "$(cat /sys/class/rtc/rtc0/hctosys 2>/dev/null)" == 1 ]] ||
      (( $(cut -d. -f1 /proc/uptime) >= 20 )); do sleep 0.2; done
saved=$(stat -c %Y /var/lib/systemd/timesync/clock 2>/dev/null || echo 0)
if (( $(date +%s) < saved )); then
    boot "clock $(date -u '+%F %T') UTC is behind timesyncd's saved time; restoring"
    date -s "@$saved" >/dev/null || echo "WARNING: date -s failed" >&2
fi
# No NTP step under a running stack: Wi-Fi mid-match would jump the clock by
# however stale it is. thornbots.service's ExecStopPost starts it again.
systemctl stop systemd-timesyncd || echo "WARNING: could not stop timesyncd" >&2

# ── Workspace: first ~/workspaces/isaac_ros-dev, else ISAAC_ROS_WS in dotfiles
if [[ -z "${ISAAC_ROS_WS_HOST:-}" ]]; then
    for c in /home/*/workspaces/isaac_ros-dev; do
        [[ -d "$c" ]] && { ISAAC_ROS_WS_HOST="$c"; break; }
    done
fi
if [[ -z "${ISAAC_ROS_WS_HOST:-}" ]]; then
    while IFS= read -r cfg; do
        ws=$(grep -E '^\s*(export\s+)?ISAAC_ROS_WS=' "$cfg" 2>/dev/null | head -1 |
             sed "s|.*ISAAC_ROS_WS=[\"']*||; s|[\"' \t].*||; s|\${ISAAC_ROS_WS:-||; s|}\$||" || true)  # no match: next file
        [[ -z "$ws" ]] && continue
        home=$(getent passwd "$(stat -c %U "$cfg")" | cut -d: -f6 || true)
        ws="${ws/\$\{HOME\}/$home}"; ws="${ws/\$HOME/$home}"; ws="${ws/\~/$home}"
        [[ -d "$ws" ]] && { ISAAC_ROS_WS_HOST="$ws"; break; }
    done < <(find /home -maxdepth 2 \( -name .bashrc -o -name .profile \) 2>/dev/null | sort)
fi
[[ -d "${ISAAC_ROS_WS_HOST:-}" ]] || {
    echo "ERROR: no workspace found; set ISAAC_ROS_WS_HOST in $ENV_FILE" >&2; exit 1; }
ISAAC_ROS_WS_HOST="${ISAAC_ROS_WS_HOST%/}"
HOST_USER_UID="${HOST_USER_UID:-$(stat -c %u "$ISAAC_ROS_WS_HOST")}"
HOST_USER_GID="${HOST_USER_GID:-$(stat -c %g "$ISAAC_ROS_WS_HOST")}"

# ── ROS domain: one per robot, so robots on one network never mix topics.
if [[ -z "${ROS_DOMAIN_ID:-}" ]]; then
    case "$(hostname)" in
        *sentry*) ROS_DOMAIN_ID=7 ;;
        *standard*) ROS_DOMAIN_ID=3 ;;
        *) ROS_DOMAIN_ID=1 ;;
    esac
fi
boot "ROS_DOMAIN_ID ${ROS_DOMAIN_ID}"

# Only the explicit installer opt-in exposes the fixed request directory.
mmm_mount=()
if [[ -f /etc/thornbots/mmm-shutdown.enabled ]]; then
    [[ -d /run/thornbots-mmm && ! -L /run/thornbots-mmm ]] || {
        echo "ERROR: MMM request directory missing; check systemd-tmpfiles" >&2; exit 1; }
    mmm_mount=(--mount "type=bind,src=/run/thornbots-mmm,dst=/run/thornbots-mmm")
    export AUTO_LAUNCH_ARGS="${AUTO_LAUNCH_ARGS:-} mmm_shutdown_after_save:=true"
fi

wifi_mount=()
if [[ -f /etc/thornbots/match-wifi-off.enabled ]]; then
    [[ -d /run/thornbots-net && ! -L /run/thornbots-net ]] || {
        echo "ERROR: Wi-Fi request directory missing; check systemd-tmpfiles" >&2; exit 1; }
    wifi_mount=(--mount "type=bind,src=/run/thornbots-net,dst=/run/thornbots-net")
    export AUTO_LAUNCH_ARGS="${AUTO_LAUNCH_ARGS:-} match_wifi_off:=true"
fi

# ── Overlay switch: a typo must not silently run the baked application.
case "${USE_WS_OVERLAY:-true}" in
    [Tt][Rr][Uu][Ee]|1) USE_WS_OVERLAY=true ;;
    [Ff][Aa][Ll][Ss][Ee]|0) USE_WS_OVERLAY=false ;;
    *) echo "ERROR: USE_WS_OVERLAY='$USE_WS_OVERLAY' in $ENV_FILE must be true or false" >&2; exit 1 ;;
esac

# ── Image: the explicit pin, or the last successfully prepared registry image.
if [[ -z "${THORNBOTS_IMAGE:-}" && -f "$ISAAC_ROS_WS_HOST/.robot-image" ]]; then
    THORNBOTS_IMAGE=$(cat "$ISAAC_ROS_WS_HOST/.robot-image")
fi
# Baked-image mode remains an explicit recovery path for existing installations.
if [[ -z "${THORNBOTS_IMAGE:-}" && "$USE_WS_OVERLAY" == false ]]; then
    THORNBOTS_IMAGE=$(docker images --format '{{.Repository}}:{{.Tag}}' nvcr.io/nvidia/isaac/ros |
                      grep -m1 -E ':isaac_ros-realsense-thornbots_[0-9a-f]+-arm64-jetpack$' || true)
fi
[[ -n "${THORNBOTS_IMAGE:-}" ]] && docker image inspect "$THORNBOTS_IMAGE" >/dev/null 2>&1 || {
    echo "ERROR: prepared image missing; run src/isaac_ros_common/scripts/pull_robot_image.sh" >&2
    exit 1; }
image_id=$(docker image inspect --format '{{.Id}}' "$THORNBOTS_IMAGE")
if [[ "$USE_WS_OVERLAY" == true ]]; then
    [[ -f "$ISAAC_ROS_WS_HOST/install/local_setup.bash" &&
       -f "$ISAAC_ROS_WS_HOST/.robot-overlay-image" &&
       "$(cat "$ISAAC_ROS_WS_HOST/.robot-overlay-image")" == "$image_id" ]] || {
        echo "ERROR: overlay missing or built against another image; run build_robot_overlay.sh" >&2
        exit 1; }
fi
# Pin this run even if a mutable tag moves while startup is in progress.
THORNBOTS_IMAGE=$image_id

# ── Model: the engine, or the ONNX TensorRT builds it from on first start
ENGINE_HOST="${ISAAC_ROS_WS_HOST}/${ENGINE_REL_PATH}"
ONNX_HOST="${ISAAC_ROS_WS_HOST}/${ONNX_REL_PATH}"
# (engine-plan.sh, in the container, decides whether an existing one is reused).
if [[ ! -s "$ENGINE_HOST" && ! -s "$ONNX_HOST" ]]; then
    echo "ERROR: $ENGINE_HOST and $ONNX_HOST are both missing or empty" >&2; exit 1
fi
[[ -s "$ENGINE_HOST" ]] || echo "No engine yet: TensorRT builds it from the ONNX (minutes)."

# ── Log: named by a run counter, never the date: the wall clock can be
# wrong until NTP syncs (README.md, "Logs survive a bad clock").
LOG_DIR="${LOG_DIR:-/var/log/thornbots}"
mkdir -p "$LOG_DIR" /var/lib/thornbots
# Snapshots are written in the container as the WS owner. An existing directory
# keeps its owner; ownership problems warn, since the robot runs without them.
if [[ ! -d "$SNAPSHOT_OUTPUT_HOST" ]]; then
    mkdir -p "$SNAPSHOT_OUTPUT_HOST"
    chown "$HOST_USER_UID:$HOST_USER_GID" "$SNAPSHOT_OUTPUT_HOST" ||
        echo "WARNING: could not give $SNAPSHOT_OUTPUT_HOST to uid $HOST_USER_UID" >&2
fi
# The YOLO launch refuses other spellings, which would restart the stack in a loop.
case "${ENABLE_SNAPSHOT:-false}" in
    [Tt][Rr][Uu][Ee]|1) ENABLE_SNAPSHOT=True ;;
    [Ff][Aa][Ll][Ss][Ee]|0) ENABLE_SNAPSHOT=False ;;
    *) echo "WARNING: ENABLE_SNAPSHOT='$ENABLE_SNAPSHOT' in $ENV_FILE must be true or false; using false" >&2
       ENABLE_SNAPSHOT=False ;;
esac
export ENABLE_SNAPSHOT
if [[ "$ENABLE_SNAPSHOT" == True ]] && command -v setpriv >/dev/null &&
   ! setpriv --reuid "$HOST_USER_UID" --regid "$HOST_USER_GID" --clear-groups \
       test -w "$SNAPSHOT_OUTPUT_HOST" -a -x "$SNAPSHOT_OUTPUT_HOST"; then
    echo "WARNING: uid $HOST_USER_UID can't write snapshots to $SNAPSHOT_OUTPUT_HOST; run: sudo chown $HOST_USER_UID:$HOST_USER_GID $SNAPSHOT_OUTPUT_HOST" >&2
fi
RUN=$(( $(cat /var/lib/thornbots/run-count 2>/dev/null || echo 0) + 1 ))
echo "$RUN" > /var/lib/thornbots/run-count
RUN_NAME="thornbots-run$(printf %05d "$RUN")"
LOG_FILE="${LOG_DIR}/${RUN_NAME}.log"
ln -sfn "$(basename "$LOG_FILE")" "${LOG_DIR}/latest.log"
# The run's bag and ROS node logs, written in the container as the WS owner.
install -d -o "$HOST_USER_UID" -g "$HOST_USER_GID" "${LOG_DIR}/${RUN_NAME}"
ln -sfn "$RUN_NAME" "${LOG_DIR}/latest"

# ── Prune: oldest runs first while the disk has under LOG_MIN_FREE_GB free,
# always keeping the newest LOG_KEEP_RUNS.
pruned=()
mapfile -t old < <(cd "$LOG_DIR" && ls -d thornbots-run[0-9]*.log 2>/dev/null |
                   sed 's/\.log$//' | sort | head -n "-${LOG_KEEP_RUNS:-5}")
for r in "${old[@]}"; do
    [[ "$r" == "$RUN_NAME" ]] && continue
    (( $(df --output=avail -BG "$LOG_DIR" | tail -1 | tr -dc 0-9) < ${LOG_MIN_FREE_GB:-20} )) || break
    rm -rf "${LOG_DIR:?}/${r}" "${LOG_DIR:?}/${r}.log"
    pruned+=("$r")
done

# Flags follow isaac-ros-cli's run_dev.py for aarch64, minus X11 and the TTY.
# /dev stays the one --privileged gives; the host's is at /host-dev for the
# hotplugging lidar (README.md, "Why /host-dev").
{
    echo "Run     : ${RUN}, boot $(cut -c1-8 /proc/sys/kernel/random/boot_id), uptime $(cut -d' ' -f1 /proc/uptime)s"
    echo "Image   : ${THORNBOTS_IMAGE}"
    echo "WS host : ${ISAAC_ROS_WS_HOST} (uid/gid ${HOST_USER_UID}/${HOST_USER_GID}), src at $(git -c safe.directory='*' -C "${ISAAC_ROS_WS_HOST}/src" describe --always --dirty 2>/dev/null || echo '?')"
    echo "Log     : ${LOG_FILE}, bag and ROS logs in ${LOG_DIR}/${RUN_NAME}/"
    if (( ${#pruned[@]} )); then
        echo "Pruned  : ${pruned[*]} (under ${LOG_MIN_FREE_GB:-20} GB free)"
    fi
    # nvidia-cdi-refresh runs at boot before the GPU nodes are all there, or
    # before udev gives them group video. Either spec breaks CUDA in the
    # container, err=100 (sentry, 2026-10-01 and 2026-10-04 with `quiet`).
    # So wait for nvgpu's last nodes and regenerate it every start (0.2 s).
    until [[ -e /dev/nvgpu/igpu0/tsg && -e /dev/nvidia0 ]] ||
          (( $(cut -d. -f1 /proc/uptime) >= 30 )); do
        dmesg | grep -q 'Bootstrap HS ACR failed' && break
        sleep 0.1
    done
    # Some boots the GPU's firmware fails to load (ACR bootstrap failed, ~1 in
    # 12 on the sentry, 2026-10-04) and only a reboot brings CUDA back. Reboot,
    # at most 2 times in a row (counted in /var/lib/thornbots/gpu-reboots).
    gpu_reboots=/var/lib/thornbots/gpu-reboots
    if [[ -e /dev/nvgpu/igpu0/tsg ]]; then
        rm -f "$gpu_reboots"
    elif (( $(cat "$gpu_reboots" 2>/dev/null || echo 0) < 2 )); then
        echo $(( $(cat "$gpu_reboots" 2>/dev/null || echo 0) + 1 )) > "$gpu_reboots"
        boot "GPU failed to start ($(dmesg | grep -m1 -o 'Bootstrap HS ACR failed' || echo 'no nodes')); rebooting"
        sync; systemctl reboot; exit 1
    else
        echo "ERROR: GPU failed to start after 2 reboots; not rebooting again" >&2
    fi
    nvidia-ctk cdi generate --output=/var/run/cdi/nvidia.yaml >/dev/null 2>&1 ||
        echo "WARNING: nvidia-ctk cdi generate failed"
    boot "CDI spec generated"
    # Some cameras never enumerate after power-up until their hub port loses
    # power (hero's D435i, 2026-10-30). Opt-in per robot: CAMERA_POWER_HUBS.
    if [[ -n "${CAMERA_POWER_HUBS:-}" ]] && ! "$LIB_DIR/camera-power-cycle.sh" --check; then
        if "$LIB_DIR/camera-power-cycle.sh" $CAMERA_POWER_HUBS; then
            boot "camera enumerated after power-cycling hubs ${CAMERA_POWER_HUBS}"
        else
            echo "WARNING: no RealSense after power-cycling hubs ${CAMERA_POWER_HUBS}"
        fi
    fi
    # The RealSense USB reset costs ~5 s. A camera fresh from boot doesn't
    # need it; a restart in the same boot may follow a wedged camera.
    CAMERA_INITIAL_RESET=True
    [[ -e /run/thornbots-started ]] || { CAMERA_INITIAL_RESET=False; touch /run/thornbots-started; }
    # A wall-clock step breaks every node's stamps: the camera container
    # aborts on negative times, amcl drops out. With timesyncd stopped none
    # should come; on one, stop the stack and the exit code below restarts it.
    # Started right before docker run: an earlier step reaches no node. If the
    # container isn't registered yet, docker stop fails and is tried again.
    # Also saves the time every 60 s, as timesyncd would, for the next boot.
    step_flag=/run/thornbots-clock-step
    rm -f "$step_flag"
    offset() { awk -v w="$(date +%s.%N)" '{ printf "%.1f", w - $1 }' /proc/uptime; }
    base=$(offset)
    (
        n=0
        while sleep 1; do
            (( ++n % 60 )) || touch -c /var/lib/systemd/timesync/clock
            now=$(offset) || continue
            step=$(awk -v a="$now" -v b="$base" 'BEGIN { d = a - b; if (d > 1 || d < -1) printf "%+.1f", d }')
            [[ -z "$step" ]] && continue
            echo "[clock] wall clock stepped ${step} s; restarting the stack"
            touch "$step_flag"
            if docker stop --time 15 thornbots-runtime >/dev/null; then base=$now; fi
        done
    ) &
    watch_pid=$!
    boot "docker run (camera reset ${CAMERA_INITIAL_RESET})"
    set +e
    docker run --rm \
        --name thornbots-runtime \
        --privileged --network host --ipc=host --pid=host \
        --gpus all \
        "${mmm_mount[@]}" "${wifi_mount[@]}" \
        -e NVIDIA_VISIBLE_DEVICES=all \
        -e NVIDIA_DRIVER_CAPABILITIES=all \
        -e USERNAME=admin \
        -e HOST_USER_UID="${HOST_USER_UID}" \
        -e HOST_USER_GID="${HOST_USER_GID}" \
        -e ISAAC_ROS_WS=/workspaces/isaac_ros-dev \
        -e ROS_DOMAIN_ID="${ROS_DOMAIN_ID}" \
        -e USE_WS_OVERLAY="$USE_WS_OVERLAY" \
        -e ENGINE_PATH="/workspaces/isaac_ros-dev/${ENGINE_REL_PATH}" \
        -e ONNX_PATH="/workspaces/isaac_ros-dev/${ONNX_REL_PATH}" \
        -e ENGINE_LOAD_TIMEOUT_S -e ENGINE_BUILD_TIMEOUT_S \
        -e CONFIDENCE_THRESHOLD -e NMS_THRESHOLD -e NUM_CLASSES \
        -e YOLO_DECODER -e NUM_KEYPOINTS -e NETWORK_IMAGE_SIZE \
        -e CENTER_WEIGHT -e PRIORITY_CLASS_BONUS -e PRIORITY_CLASS_IDS \
        -e LIDAR_SERIAL_DEVICE \
        -e LOCALIZATION_MODE -e ENABLE_SNAPSHOT \
        -e AUTO_LAUNCH_ARGS -e YOLO_LAUNCH_ARGS -e ENABLE_BAG \
        -e ENABLE_VIDEO -e VIDEO_JPEG_QUALITY \
        -e THORNBOTS_FOXGLOVE -e ENABLE_FOXGLOVE -e FOXGLOVE_PORT -e FOXGLOVE_ADDRESS \
        -e THORNBOTS_REMOTE_DDS \
        -e CAMERA_INITIAL_RESET="${CAMERA_INITIAL_RESET}" \
        -e THORNBOTS_RUN_DIR="/data/thornbots-logs/${RUN_NAME}" \
        -v "${ISAAC_ROS_WS_HOST}:/workspaces/isaac_ros-dev" \
        -v "${LOG_DIR}:/data/thornbots-logs" \
        -v "${SNAPSHOT_OUTPUT_HOST}:/data/realsense-captures" \
        -v "${LIB_DIR}:/opt/thornbots-startup:ro" \
        -v /etc/localtime:/etc/localtime:ro \
        -v /usr/bin/tegrastats:/usr/bin/tegrastats \
        -v /sys/kernel/debug:/sys/kernel/debug:ro \
        -v /usr/lib/aarch64-linux-gnu/tegra:/usr/lib/aarch64-linux-gnu/tegra \
        -v /usr/src/jetson_multimedia_api:/usr/src/jetson_multimedia_api \
        -v /usr/share/vpi3:/usr/share/vpi3 \
        -v /dev/bus/usb:/dev/bus/usb \
        -v /dev:/host-dev \
        --workdir /workspaces/isaac_ros-dev \
        --entrypoint /usr/local/bin/scripts/workspace-entrypoint.sh \
        "${THORNBOTS_IMAGE}" \
        /opt/thornbots-startup/thornbots-launch.sh
    rc=$?
    set -e
    kill "$watch_pid" 2>/dev/null || true
    [[ -e "$step_flag" ]] && rc=75  # EX_TEMPFAIL: Restart=on-failure fires
    boot "container exited with code ${rc}"
    exit "$rc"
} 2>&1 | "${LIB_DIR}/log-stamp" "$LOG_FILE"
exit "${PIPESTATUS[0]}"
