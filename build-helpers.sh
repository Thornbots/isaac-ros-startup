#!/bin/bash
set -euo pipefail
src=$(dirname "$(readlink -f "$0")")
destination=$(realpath -m "${1:-"$src/build"}")
mkdir -p "$destination"
# cargo takes its configuration from the working directory.
cd "$src/rust"
cargo build --locked --offline --release --bins --target-dir "$destination/cargo"
for helper in log-stamp model-size cuda-probe mmm-poweroff match-wifi-off; do
    install -m 755 "$destination/cargo/release/$helper" "$destination/$helper"
done
