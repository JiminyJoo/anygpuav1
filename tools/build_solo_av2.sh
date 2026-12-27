#!/usr/bin/env bash
# Builds build/solo_av2, build/solo_av2.spv and build/av2_tables.bin on Linux.
# Needs g++, python3, glslc, spirv-val and the Vulkan headers and loader.
# Extra arguments go to the table generator, for example --snapshot-only.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
python3 tools/solo_av2_tables.py "$@"
"${CXX:-g++}" -std=c++17 -O3 -Wall -Wextra -Werror ${VULKAN_SDK:+-isystem "$VULKAN_SDK/include"} \
    tools/solo_av2.cpp -o build/solo_av2 ${VULKAN_SDK:+-L"$VULKAN_SDK/lib"} -lvulkan -ldl -pthread
