# shellcheck shell=bash
# engine-plan.sh: reuse only a TensorRT plan known to be complete. Sourced by
# thornbots-launch.sh; uses ENGINE_PATH, ONNX_PATH and ROS_LOG_DIR.
# TensorRTNode saves a plan with no rename or fsync, so it builds into
# <plan>.building, renamed once loaded. <plan>.sha256 marks a plan that loaded.
# README.md, "Engine plan" has the rationale.

engine_sum() { sha256sum < "$1" | cut -d' ' -f1; }

engine_set_aside() {
    echo "[thornbots] moving $ENGINE_PATH to $ENGINE_PATH.rejected: $1" >&2
    rm -f "$ENGINE_PATH.sha256"
    mv -f "$ENGINE_PATH" "$ENGINE_PATH.rejected"
}

# Sets ENGINE_STATE (verified, unverified or build) and ENGINE_FILE, the path
# to give the node. Fails when there is neither a usable plan nor an ONNX.
engine_select() {
    ENGINE_STATE=build ENGINE_FILE="$ENGINE_PATH.building"
    # A leftover from an interrupted build would be loaded as finished.
    rm -f "$ENGINE_FILE" || return 1
    if [[ -s "$ENGINE_PATH" ]]; then
        if [[ ! -e "$ENGINE_PATH.sha256" ]]; then
            ENGINE_STATE=unverified
        elif [[ "$(cat "$ENGINE_PATH.sha256")" == "$(engine_sum "$ENGINE_PATH")" ]]; then
            ENGINE_STATE=verified
        fi
    fi
    if [[ "$ENGINE_STATE" != build ]]; then
        ENGINE_FILE="$ENGINE_PATH"
    elif [[ ! -s "$ONNX_PATH" ]]; then
        echo "[thornbots] ERROR: $ENGINE_PATH is missing, empty or differs from its .sha256, and there is no ONNX at $ONNX_PATH to rebuild it" >&2
        return 1
    elif [[ -e "$ENGINE_PATH" ]]; then
        engine_set_aside "empty, or differs from its .sha256"
    fi
    echo "[thornbots] engine plan: $ENGINE_STATE ($ENGINE_FILE)"
}

engine_log() { grep -qsF -- "$1" "$ROS_LOG_DIR"/*/launch.log; }

# True once per host boot, so a hang that repeats can't keep restarting the stack.
engine_may_restart() {
    local flag="$ENGINE_PATH.timedout" id
    id=$(cat "${ENGINE_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" 2>/dev/null)
    [[ -n "$id" && "$(cat "$flag" 2>/dev/null)" != "$id" ]] && echo "$id" > "$flag"
}

# Blocks until launch_ros reports the TensorRT component. 0: loaded, plan kept.
# 1: failed. 2: hung past the limit; the plan is not judged.
# Limits are in seconds, 0 for none. README.md, "Engine plan" explains them.
engine_watch() {
    local name=ENGINE_LOAD_TIMEOUT_S fallback=300 limit waited=0
    [[ "$ENGINE_STATE" != build ]] || { name=ENGINE_BUILD_TIMEOUT_S fallback=0; }
    limit=${!name:-$fallback}
    if [[ ! "$limit" =~ ^[0-9]+$ ]]; then
        echo "[thornbots] WARNING: $name='$limit' is not whole seconds; using $fallback" >&2
        limit=$fallback
    fi
    limit=$((10#$limit))
    until engine_log "Loaded node '/tensor_rt'"; do
        engine_log "Failed to load node 'tensor_rt'" && return 1
        sleep 1
        # Counted, not read from the clock, which NTP can step.
        (( ++waited ))
        if (( limit && waited % limit == 0 )); then
            if engine_may_restart; then
                echo "[thornbots] ERROR: TensorRT neither loaded nor failed in ${waited} s; restarting the stack" >&2
                return 2
            fi
            echo "[thornbots] ERROR: TensorRT still not loaded after ${waited} s; running without detections, no further restart this boot" >&2
        elif (( !limit && waited % 600 == 0 )); then
            echo "[thornbots] WARNING: TensorRT still not loaded after ${waited} s" >&2
        fi
    done
    engine_accept || echo "[thornbots] WARNING: engine plan not saved; the next start handles it as unfinished" >&2
    return 0
}

# The node ignores write errors, so a new plan must have the size it logged.
# Its log file is flushed every few seconds.
engine_accept() {
    local size='' i
    [[ "$ENGINE_STATE" == verified ]] && return 0
    if [[ "$ENGINE_STATE" == build ]]; then
        for (( i = 0; i < 30; i++ )); do
            size=$(grep -rhos 'Serialized engine size: [0-9]*' "$ROS_LOG_DIR" | tail -1 | tr -dc 0-9)
            [[ -n "$size" ]] && break
            sleep 1
        done
        [[ -n "$size" && "$(stat -c %s "$ENGINE_FILE")" == "$size" ]] || return 1
    fi
    sync "$ENGINE_FILE" &&
        engine_sum "$ENGINE_FILE" > "$ENGINE_PATH.sha256.tmp" &&
        sync "$ENGINE_PATH.sha256.tmp" || return 1
    if [[ "$ENGINE_STATE" == build ]]; then
        rm -f "$ENGINE_PATH.sha256" && mv -f "$ENGINE_FILE" "$ENGINE_PATH" || return 1
    fi
    mv -f "$ENGINE_PATH.sha256.tmp" "$ENGINE_PATH.sha256" &&
        sync "$(dirname "$ENGINE_PATH")" &&
        echo "[thornbots] engine plan loaded and marked complete: $ENGINE_PATH"
}

# After a failed load. A plan that has loaded before gets one more start, in
# case the GPU was at fault, before it is rebuilt. $1 is engine_watch's status:
# a hang (2) says nothing about the plan.
engine_reject() {
    [[ "${1:-}" != 2 ]] || return 0
    case "$ENGINE_STATE" in
        verified)
            echo "[thornbots] ERROR: TensorRT could not load $ENGINE_PATH, which loaded before; trying once more" >&2
            rm -f "$ENGINE_PATH.sha256" ;;
        unverified)
            if [[ -s "$ONNX_PATH" ]]; then
                engine_set_aside "TensorRT could not load it; the next start rebuilds it"
            else
                echo "[thornbots] ERROR: TensorRT could not load $ENGINE_PATH and there is no ONNX at $ONNX_PATH to rebuild it" >&2
            fi ;;
        build) echo "[thornbots] ERROR: TensorRT could not build an engine from $ONNX_PATH" >&2 ;;
    esac
}

# A damaged plan can also crash the container instead of failing the load.
engine_crashed() {
    [[ "$ENGINE_STATE" == unverified ]] && ! engine_log "Loaded node '/tensor_rt'" &&
        grep -qs 'component_container_mt.*process has died' "$ROS_LOG_DIR"/*/launch.log
}
