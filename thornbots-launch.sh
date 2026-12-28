#!/bin/bash
# thornbots-launch.sh: runs inside the container as admin (thornbots-start.sh
# mounts it at /opt/thornbots-startup). Waits for CUDA, sources ROS, then runs
# thornbots_pkg's auto.launch.py and the YOLO launch side by side. If either
# exits, or the TensorRT node fails or hangs while loading, both are stopped and the container
# exits, so systemd restarts it.
# The YOLO launch's serial bridge is off: auto.launch.py owns /dev/ttyTHS1.
set -uo pipefail

boot() { echo "[boot] $(cut -d' ' -f1 /proc/uptime)s $*"; }
boot "container up"

n=0
until out=$(/opt/thornbots-startup/cuda-probe 2>&1); do
    n=$((n + 1))
    if (( n > 10 )); then
        echo "[thornbots] ERROR: CUDA not usable ($out)." >&2
        echo "[thornbots] err=801 usually means /dev shadowed the CDI GPU devices." >&2
        exit 1
    fi
    echo "[thornbots] CUDA not ready ($out); retry $n"
    sleep 2
done
boot "CUDA ready ($out)"

# /etc/bash.bashrc sets these for interactive shells only. Remote DDS is off
# unless THORNBOTS_REMOTE_DDS is true/1. Off: never the image's profile (its
# Tailscale peers would reach other machines); LOCALHOST discovery only until
# thornbots_pkg's loopback profile replaces it below. Exported so auto.launch.py's
# remote_dds argument defaults to the same answer.
case "${THORNBOTS_REMOTE_DDS:-false}" in
    1|true|TRUE|True)
        export THORNBOTS_REMOTE_DDS=true
        export FASTRTPS_DEFAULT_PROFILES_FILE=/etc/fastdds/profile.xml
        unset ROS_AUTOMATIC_DISCOVERY_RANGE ;;
    *)
        export THORNBOTS_REMOTE_DDS=false
        unset FASTRTPS_DEFAULT_PROFILES_FILE
        export ROS_AUTOMATIC_DISCOVERY_RANGE=LOCALHOST ;;
esac
boot "remote DDS ${THORNBOTS_REMOTE_DDS}"
export RMW_IMPLEMENTATION=rmw_fastrtps_cpp
# Readable node-side times and no ANSI colour in the logs. These times step
# with the clock; log-stamp's uptime prefix doesn't.
export RCUTILS_CONSOLE_OUTPUT_FORMAT='[{severity}] [{date_time_with_ms}] [{name}]: {message}'
export RCUTILS_COLORIZED_OUTPUT=0
# Node log files and launch.log beside the run's text log, not in the
# container's ~/.ros, which --rm deletes.
RUN_DIR="${THORNBOTS_RUN_DIR:-/tmp/thornbots-run}"
export ROS_LOG_DIR="$RUN_DIR/ros"
# ROS setup scripts read unset variables, so -u is off while they run.
set +u
source /opt/ros/jazzy/setup.bash
if [[ "${USE_WS_OVERLAY:-true}" == true ]]; then
    source /opt/thornbots-startup/workspace-setup.sh
    thornbots_source_overlay "$ISAAC_ROS_WS" || exit 1
else
    source /workspaces/ros2_ws/install/setup.bash
fi
set -u
thornbots_pkg_prefix=$(ros2 pkg prefix thornbots_pkg)
echo "[thornbots] thornbots_pkg from $thornbots_pkg_prefix"

# Remote DDS off: everything else started here (the YOLO launch, video
# republisher, bag recorder, Foxglove) uses the loopback profile auto.launch.py
# sets for its own nodes: SHM and 127.0.0.1 UDP, peers 0-127. The LOCALHOST
# range announces only to ids 0-31, so two of its processes past id 31 never
# found each other. Without the file (an older overlay or image) the range
# stays and the robot still starts. Never both. auto.launch.py keeps the
# environment it always had and sets its nodes' DDS from remote_dds itself,
# so remote_dds:=true in AUTO_LAUNCH_ARGS still means the image's profile.
auto_env=()
if [[ "$THORNBOTS_REMOTE_DDS" == false ]]; then
    auto_env=(-u FASTRTPS_DEFAULT_PROFILES_FILE ROS_AUTOMATIC_DISCOVERY_RANGE=LOCALHOST)
    local_profile="$thornbots_pkg_prefix/share/thornbots_pkg/config/fastdds_local.xml"
    if [[ -f "$local_profile" && -r "$local_profile" ]]; then
        unset ROS_AUTOMATIC_DISCOVERY_RANGE
        export FASTRTPS_DEFAULT_PROFILES_FILE="$local_profile"
    else
        echo "[thornbots] WARNING: no $local_profile; using the LOCALHOST discovery" \
            "range, so nodes past participant id 31 may not find each other" >&2
    fi
fi
boot "DDS profile ${FASTRTPS_DEFAULT_PROFILES_FILE:-none}, range ${ROS_AUTOMATIC_DISCOVERY_RANGE:-unset}"

source /opt/thornbots-startup/engine-plan.sh
engine_select || exit 1
model_args=(engine_file_path:="$ENGINE_FILE")
[[ "$ENGINE_STATE" != build ]] || model_args+=(model_file_path:="$ONNX_PATH")

# Background jobs of this non-interactive shell start with SIGINT ignored,
# and ros2 launch keeps it that way, so stop()'s SIGINT would never land.
# env restores the default before exec. setsid gives each job its own process
# group (pgid == the job's pid) so stop() can signal ros2 run's wrapper and the
# real binary under it together.
# shellcheck disable=SC2086  # *_LAUNCH_ARGS are space-separated name:=value lists
setsid env --default-signal=INT "${auto_env[@]}" ros2 launch thornbots_pkg auto.launch.py \
    lidar_serial_port:="${LIDAR_SERIAL_DEVICE:-/host-dev/rplidar}" \
    localization_mode:="${LOCALIZATION_MODE:-amcl}" \
    center_weight:="${CENTER_WEIGHT:-1.0}" \
    priority_class_bonus:="${PRIORITY_CLASS_BONUS:-0.5}" \
    priority_class_ids:="${PRIORITY_CLASS_IDS:-[2,6]}" \
    ${AUTO_LAUNCH_ARGS:-} &
auto_pid=$!

# shellcheck disable=SC2086
setsid env --default-signal=INT ros2 launch realsense_yolov8_nitros_bridge isaac_ros_yolov8_realsense.launch.py \
    "${model_args[@]}" \
    decoder:="${YOLO_DECODER:-yolo26}" \
    num_keypoints:="${NUM_KEYPOINTS:-4}" \
    network_image_width:="${NETWORK_IMAGE_SIZE:-640}" \
    network_image_height:="${NETWORK_IMAGE_SIZE:-640}" \
    num_classes:="${NUM_CLASSES:-8}" \
    confidence_threshold:="${CONFIDENCE_THRESHOLD:-0.25}" \
    nms_threshold:="${NMS_THRESHOLD:-0.45}" \
    enable_serial_bridge:=False \
    camera_initial_reset:="${CAMERA_INITIAL_RESET:-True}" \
    enable_snapshot:="${ENABLE_SNAPSHOT:-False}" \
    snapshot_output_dir:=/data/realsense-captures \
    ${YOLO_LAUNCH_ARGS:-} &
yolo_pid=$!
engine_watch &
engine_pid=$!
boot "launches started (auto $auto_pid, yolo $yolo_pid)"

# ENABLE_BAG and ENABLE_VIDEO take USE_WS_OVERLAY's spellings. A typo warns and
# records: a run without its bag cannot be repeated, and must not stop the robot.
recorder_on() {
    case "${!1:-true}" in
        [Tt][Rr][Uu][Ee]|1) return 0 ;;
        [Ff][Aa][Ll][Ss][Ee]|0) return 1 ;;
        *) echo "[thornbots] WARNING: $1='${!1}' must be true or false; using true" >&2 ;;
    esac
}
enable_bag=false enable_video=false
if recorder_on ENABLE_BAG; then enable_bag=true; fi
if recorder_on ENABLE_VIDEO; then enable_video=true; fi

# Every colour frame as JPEG on /color/image_raw/compressed, for the bag.
# The RealSense node publishes raw only (55 MB/s at 640x480x60).
video_pid=
if [[ "$enable_bag" == true && "$enable_video" == true ]]; then
    setsid env --default-signal=INT ros2 run image_transport republish --ros-args \
        -r __node:=video_republisher \
        -p in_transport:=raw -p out_transport:=compressed \
        -p out.compressed.jpeg_quality:="${VIDEO_JPEG_QUALITY:-80}" \
        -r in:=/color/image_raw -r out/compressed:=/color/image_raw/compressed &
    video_pid=$!
fi

# Read-only Foxglove websocket on FOXGLOVE_ADDRESS:FOXGLOVE_PORT: viewers can't
# publish, call services or set parameters. Started with the stack, so it sees
# every node. Not watched: if the address is missing it exits, the robot runs.
# On unless THORNBOTS_FOXGLOVE=false; an old launch.env's ENABLE_FOXGLOVE is
# honoured when THORNBOTS_FOXGLOVE is unset.
foxglove_pid=
foxglove="${THORNBOTS_FOXGLOVE:-${ENABLE_FOXGLOVE:-true}}"
if [[ "${foxglove,,}" == true || "$foxglove" == 1 ]]; then
    if ros2 pkg prefix foxglove_bridge >/dev/null 2>&1; then
        setsid env --default-signal=INT ros2 run foxglove_bridge foxglove_bridge --ros-args \
            -p port:="${FOXGLOVE_PORT:-8765}" -p address:="${FOXGLOVE_ADDRESS:-0.0.0.0}" \
            -p "capabilities:=[connectionGraph, assets]" &
        foxglove_pid=$!
        boot "foxglove bridge on ${FOXGLOVE_ADDRESS:-0.0.0.0}:${FOXGLOVE_PORT:-8765} (pid $foxglove_pid)"
    else
        echo "[thornbots] Foxglove is on but foxglove_bridge isn't in this image" >&2
    fi
fi

# One MCAP bag per run: /rosout, the colour video (above) and what judging
# localization and CV after a match needs. No cache and small chunks
# (mcap-storage.yaml), so a battery pull loses about a second. Not watched
# below: a recorder failure must not stop the robot.
bag_topics=(
    /rosout /diagnostics /tf /tf_static /map
    /scan /scan_odom /scan_odom/quality /odom /pose /amcl_pose
    /localization/odom /localization/map_odom
    /dji_serial_bridge/pose /dji_serial_bridge/ref_sys /dji_serial_bridge/relocalize
    /dji_serial_bridge/cv_target /dji_serial_bridge/debug
    /cv/armor_keypoints /detections_output  # yolo26, yolov8 detector output
    /cv/panel_detections /cv/panel_detection
    /cv/robot_panels /cv/panel_polygon /cv/target_state /cv/target
    /cv/tracker/measurement
)
[[ -n "$video_pid" ]] && bag_topics+=(/color/image_raw/compressed /color/camera_info)
bag_pid=
if [[ "$enable_bag" == true ]]; then
    setsid env --default-signal=INT ros2 bag record -s mcap \
        --storage-config-file /opt/thornbots-startup/mcap-storage.yaml \
        --max-bag-duration 60 --max-cache-size 0 \
        -o "$RUN_DIR/bag" --topics "${bag_topics[@]}" &
    bag_pid=$!
    boot "bag recording to $RUN_DIR/bag (pid $bag_pid)"
fi

# docker stop sends SIGTERM here; ros2 launch and the recorder shut down
# cleanly on SIGINT. Each job's whole group gets SIGINT, then SIGKILL after
# STOP_TIMEOUT_S: a node ignoring SIGINT must not keep the container alive,
# or systemd never restarts it. Group signals go to the pgid, not the pid.
STOP_TIMEOUT_S="${STOP_TIMEOUT_S:-8}"
stop() {
    local pids=() p i
    kill "$engine_pid" 2>/dev/null
    for p in "$auto_pid" "$yolo_pid" "$bag_pid" "$video_pid" "$foxglove_pid"; do
        [[ -n "$p" ]] && pids+=("$p")
    done
    for p in "${pids[@]}"; do kill -INT -- "-$p" 2>/dev/null; done
    for (( i = 0; i < STOP_TIMEOUT_S * 10; i++ )); do
        sleep 0.1
        for p in "${pids[@]}"; do
            kill -0 -- "-$p" 2>/dev/null && continue 2
        done
        break
    done
    for p in "${pids[@]}"; do
        if kill -0 -- "-$p" 2>/dev/null; then
            echo "[thornbots] group $p ignored SIGINT for ${STOP_TIMEOUT_S}s; SIGKILL" >&2
            kill -KILL -- "-$p" 2>/dev/null
        fi
    done
    wait
}
trap 'trap "" TERM INT; stop; exit 0' TERM INT
wait -n -p ended "$auto_pid" "$yolo_pid" "$engine_pid"
rc=$?
if [[ "$ended" == "$engine_pid" && "$rc" == 0 ]]; then
    wait -n -p ended "$auto_pid" "$yolo_pid"
    rc=$?
fi
if [[ "$ended" == "$engine_pid" ]]; then
    echo "[thornbots] the TensorRT node did not load; stopping the launches" >&2
    engine_reject "$rc"
else
    echo "[thornbots] a launch exited ($rc); stopping the other"
    if [[ "$ended" == "$yolo_pid" ]] && engine_crashed; then engine_reject; fi
fi
stop
exit $(( rc == 0 ? 1 : rc ))
