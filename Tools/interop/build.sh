#!/bin/bash
# Builds ngpeer against JugglucoNG's vendored libjuice.
#   JUGGLUCONG_SRC=~/Dev/Android/JugglucoNG Tools/interop/build.sh
# Then: NGPEER=/tmp/ngpeer/ngpeer swift test --filter HybridInteropTests
set -euo pipefail
SRC="${JUGGLUCONG_SRC:?set JUGGLUCONG_SRC to a JugglucoNG checkout}/Common/src/main/cpp"
OUT="${OUT:-/tmp/ngpeer}"
mkdir -p "$OUT"
cmake -S "$SRC/libjuice" -B "$OUT/juice" -DCMAKE_BUILD_TYPE=Release -DNO_TESTS=ON >/dev/null
cmake --build "$OUT/juice" -j8 >/dev/null
clang++ -x c++ -std=c++20 -O1 -I"$SRC/libjuice/include" -I"$SRC/net/ICE" "$(dirname "$0")/ngpeer.c" \
    -L"$OUT/juice" -ljuice -Wl,-rpath,"$OUT/juice" -o "$OUT/ngpeer"
echo "$OUT/ngpeer"
