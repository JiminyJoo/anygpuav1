#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
python3 tools/solo_av2_tables.py --snapshot-only
"${CXX:-g++}" -std=c++17 -O2 -fPIC -Wall -Wextra -Werror -Isrc \
    ${VULKAN_SDK:+-isystem "$VULKAN_SDK/include"} -c src/solo_av2_core.cpp -o build/solo_av2_core.o
"${CXX:-g++}" -std=c++17 -O2 -fPIC -Wall -Wextra -Werror -Isrc \
    ${VULKAN_SDK:+-isystem "$VULKAN_SDK/include"} -c src/solo_av2_dec.cpp -o build/solo_av2_dec.o
"${AR:-ar}" rcs build/libsolo_av2_core.a build/solo_av2_core.o build/solo_av2_dec.o
"${CC:-gcc}" -std=c11 -O2 -Wall -Wextra -Werror -Isrc -c tools/test_solo_av2_core.c -o build/test_solo_av2_core.o
"${CXX:-g++}" build/test_solo_av2_core.o build/libsolo_av2_core.a \
    ${VULKAN_SDK:+-L"$VULKAN_SDK/lib"} -lvulkan -ldl -pthread -o build/test_solo_av2_core
"${CXX:-g++}" -std=c++17 -O2 -Wall -Wextra -Werror -Isrc tools/test_solo_av2_dec.cpp build/libsolo_av2_core.a \
    ${VULKAN_SDK:+-L"$VULKAN_SDK/lib"} -lvulkan -ldl -pthread -o build/test_solo_av2_dec
