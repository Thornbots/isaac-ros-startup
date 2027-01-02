#!/bin/bash
set -euo pipefail

WS="" RESET=0 MMM_SHUTDOWN=0 MATCH_WIFI_OFF=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ws) WS="$2"; shift 2 ;;
        --enable-match-wifi-off) MATCH_WIFI_OFF=1; shift ;;
        --enable-mmm-shutdown) MMM_SHUTDOWN=1; shift ;;
        --reset-config) RESET=1; shift ;;
        *) echo "unknown argument: $1" >&2; exit 1 ;;
    esac
done
[[ "$(id -u)" == 0 ]] || { echo "run with sudo" >&2; exit 1; }
SRC="$(dirname "$(readlink -f "$0")")"

if [[ -z "$WS" ]]; then
    ws=(/home/*/workspaces/isaac_ros-dev)
    [[ -d "${ws[0]}" ]] || { echo "no /home/*/workspaces/isaac_ros-dev; pass --ws" >&2; exit 1; }
    (( ${#ws[@]} == 1 )) || { echo "several workspaces (${ws[*]}); pass --ws" >&2; exit 1; }
    WS="${ws[0]}"
fi
WS="$(readlink -f "$WS")"
OWNER=$(stat -c %U "$WS")
HOME_DIR=$(getent passwd "$OWNER" | cut -d: -f6)
echo "workspace $WS, owner $OWNER ($(stat -c %u:%g "$WS"))"

# The download and the build come first, so a failure changes nothing that is installed.
if ! command -v cargo >/dev/null; then
    echo "installing the Rust toolchain (apt package cargo)"
    apt_install() {
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y --no-install-recommends cargo
    }
    apt_install || { apt-get update || true; apt_install; } || {
        echo "cannot install cargo, which builds the host helpers: connect the robot to the internet and re-run." \
             "The installed helpers are unchanged." >&2
        exit 1
    }
fi
LIB=/usr/local/lib/thornbots
HELPERS=$(mktemp -d)
STAGE=""
trap 'rm -rf "$HELPERS" ${STAGE:+"$STAGE"}' EXIT
bash "$SRC/build-helpers.sh" "$HELPERS" || {
    echo "the host helpers did not build; the installed ones are unchanged" >&2
    exit 1
}

install -d /etc/thornbots "$LIB"
# Staged on the same filesystem and synced, so each rename is whole even if the battery is pulled.
STAGE=$(mktemp -d "$LIB/.install.XXXXXX")
install -m 755 "$SRC/eduroam.sh" "$SRC/camera-power-cycle.sh" "$SRC/thornbots-launch.sh" "$SRC/engine-plan.sh" "$SRC/workspace-setup.sh" "$HELPERS/cuda-probe" "$HELPERS/log-stamp" "$HELPERS/model-size" "$HELPERS/mmm-poweroff" "$HELPERS/match-wifi-off" "$STAGE/"
install -m 644 "$SRC/mcap-storage.yaml" "$STAGE/"
sync "$STAGE"/*
mv -f "$STAGE"/* "$LIB/"
install -m 755 "$SRC/thornbots-start.sh" /usr/local/bin/thornbots-start.sh
install -m 644 "$SRC/thornbots.service" /etc/systemd/system/thornbots.service
# Applies RemoveIPC=no.
install -D -m 644 "$SRC/logind-thornbots.conf" /etc/systemd/logind.conf.d/thornbots.conf
systemctl restart systemd-logind

CFG=/etc/thornbots/launch.env
if [[ -f "$CFG" && "$RESET" == 0 ]]; then
    echo "kept $CFG (--reset-config rewrites it)"
else
    sed -e "s|^ISAAC_ROS_WS_HOST=.*|ISAAC_ROS_WS_HOST=$WS|" \
        -e "s|^HOST_USER_UID=.*|HOST_USER_UID=$(stat -c %u "$WS")|" \
        -e "s|^HOST_USER_GID=.*|HOST_USER_GID=$(stat -c %g "$WS")|" \
        -e "s|^LOG_DIR=.*|LOG_DIR=$HOME_DIR/logs|" \
        "$SRC/launch.env" > "$CFG"
    chmod 644 "$CFG"
    echo "wrote $CFG"
fi
install -d -o "$OWNER" -g "$(stat -c %g "$WS")" "$HOME_DIR/logs"

if [[ "$MMM_SHUTDOWN" == 1 ]]; then
    # Read the preserved config, as startup does, so a reinstall keeps the group aligned.
    # shellcheck source=/dev/null
    source "$CFG"
    mmm_ws="${ISAAC_ROS_WS_HOST:-$WS}"
    mmm_gid="${HOST_USER_GID:-$(stat -c %g "$mmm_ws")}"
    [[ "$mmm_gid" =~ ^[0-9]+$ ]] || { echo "invalid HOST_USER_GID" >&2; exit 1; }
    install -m 644 "$SRC/thornbots-mmm-poweroff.path" "$SRC/thornbots-mmm-poweroff.service" /etc/systemd/system/
    echo "d /run/thornbots-mmm 0730 root $mmm_gid -" > /etc/tmpfiles.d/thornbots-mmm.conf
    chmod 644 /etc/tmpfiles.d/thornbots-mmm.conf
    systemd-tmpfiles --create /etc/tmpfiles.d/thornbots-mmm.conf
    install -m 644 /dev/null /etc/thornbots/mmm-shutdown.enabled
fi
if [[ "$MATCH_WIFI_OFF" == 1 ]]; then
    # shellcheck source=/dev/null
    source "$CFG"
    wifi_ws="${ISAAC_ROS_WS_HOST:-$WS}"
    wifi_gid="${HOST_USER_GID:-$(stat -c %g "$wifi_ws")}"
    [[ "$wifi_gid" =~ ^[0-9]+$ ]] || { echo "invalid HOST_USER_GID" >&2; exit 1; }
    install -m 644 "$SRC/thornbots-match-wifi-off.path" "$SRC/thornbots-match-wifi-off.service" /etc/systemd/system/
    echo "d /run/thornbots-net 0730 root $wifi_gid -" > /etc/tmpfiles.d/thornbots-net.conf
    chmod 644 /etc/tmpfiles.d/thornbots-net.conf
    systemd-tmpfiles --create /etc/tmpfiles.d/thornbots-net.conf
    install -m 644 /dev/null /etc/thornbots/match-wifi-off.enabled
fi
systemctl daemon-reload
if [[ "$MMM_SHUTDOWN" == 1 ]]; then
    systemctl enable --now thornbots-mmm-poweroff.path
fi
if [[ "$MATCH_WIFI_OFF" == 1 ]]; then
    systemctl enable --now thornbots-match-wifi-off.path
fi
systemctl enable thornbots.service
echo "enabled. start now: sudo systemctl start thornbots; logs: journalctl -u thornbots -f"
