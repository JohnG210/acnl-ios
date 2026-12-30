#!/bin/bash
# usage: build.sh <builddir>; full output in <builddir>.log
set -eu
cd "$(dirname "$0")/.."
export PATH=/opt/homebrew/bin:$PATH
if cmake --build "$1" --target acnl_common acnl_core acnl_video acnl_audio acnl_input acnl_settings acnl_recomp -j 14 -- -k > "$1.log" 2>&1; then
    echo build=0
else
    rc=$?
    echo "build=$rc (see $1.log)"
    exit "$rc"
fi
