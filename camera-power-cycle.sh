#!/bin/bash
# camera-power-cycle.sh HUB...: if no RealSense is on the bus, switch off every
# port of each listed hub (sysfs names, e.g. 2-1 1-2), switch them back on and
# wait for the camera. Exit 0 once it is present.
# camera-power-cycle.sh --check: only report whether one is present.
# A USB3 port's power drops only with its USB2 companion's, so list both hubs.
# see README.md, "Camera power cycle"
set -uo pipefail

sysfs="${THORNBOTS_USB_SYSFS:-/sys/bus/usb/devices}"
off_s="${CAMERA_POWER_OFF_S:-5}"
wait_s="${CAMERA_POWER_WAIT_S:-15}"
# Intel makes other USB devices too, so vendor 8086 alone is not a camera: match
# the product name, or a product ID in librealsense's 99-realsense-libusb.rules.
ids=' 04b4 0a66 0a80 0aa2 0aa3 0aa5 0ab3 0abf 0acb 0ad0 0ad1 0ad2 0ad3 0ad4 0ad5 0ad6
 0adb 0adc 0add 0ade 0af2 0af6 0afe 0aff 0b00 0b01 0b03 0b07 0b0c 0b0d 0b3a 0b3d 0b48
 0b49 0b4b 0b4d 0b52 0b55 0b56 0b5b 0b5c 0b64 0b68 0b6a 0b6b 1155 1156 '
present() {
    local dev id
    for dev in "$sysfs"/*/; do
        [[ "$(cat "$dev/idVendor" 2>/dev/null)" == 8086 ]] || continue
        id=$(cat "$dev/idProduct" 2>/dev/null)
        [[ -n "$id" && "$ids" == *[[:space:]]"$id"[[:space:]]* ]] && return 0
        grep -qi realsense "$dev/product" 2>/dev/null && return 0
    done
    return 1
}

present && exit 0
[[ "${1:-}" == --check ]] && exit 1
ports=()
for hub in "$@"; do
    for p in "$sysfs/$hub/$hub:1.0/$hub"-port*/disable; do
        [[ -w "$p" ]] && ports+=("$p")
    done
done
(( ${#ports[@]} )) || { echo "camera-power-cycle: no switchable ports on: $*" >&2; exit 1; }
for p in "${ports[@]}"; do echo 1 > "$p"; done
sleep "$off_s"
for p in "${ports[@]}"; do echo 0 > "$p"; done
for (( i = 0; i < wait_s; i++ )); do present && exit 0; sleep 1; done
present || exit 1
