#!/bin/bash
set -euo pipefail
src=$(dirname "$(readlink -f "$0")")
destination=${1:-"$src/build"}
mkdir -p "$destination"
"${CXX:-c++}" -std=c++17 -O2 -Wall -Wextra -Wpedantic "$src/src/log_stamp.cpp" -o "$destination/log-stamp"
"${CXX:-c++}" -std=c++17 -O2 -Wall -Wextra -Wpedantic "$src/src/model_size.cpp" -o "$destination/model-size"
"${CXX:-c++}" -std=c++17 -O2 -Wall -Wextra -Wpedantic "$src/src/cuda_probe.cpp" -ldl -o "$destination/cuda-probe"
"${CXX:-c++}" -std=c++17 -O2 -Wall -Wextra -Wpedantic "$src/src/mmm_poweroff.cpp" -o "$destination/mmm-poweroff"
"${CXX:-c++}" -std=c++17 -O2 -Wall -Wextra -Wpedantic "$src/src/match_wifi_off.cpp" -o "$destination/match-wifi-off"
