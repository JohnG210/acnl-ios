#!/bin/bash
set -eu
cd "$(dirname "$0")/../own"
mkdir -p obj-sim
export SDK=$(xcrun --sdk iphonesimulator --show-sdk-path) CLANG=$(xcrun --sdk iphonesimulator -f clang)
: > compile-sim.log
: > fail-sim.log
printf '%s\n' gen/*.c | xargs -P 10 -n 1 sh -c 'out="obj-sim/$(basename "$1" .c).o"; [ -f "$out" ] && [ "$out" -nt "$1" ] && exit 0; "$CLANG" -isysroot "$SDK" -target arm64-apple-ios17.0-simulator -DRECOMP_FASTMEM -O1 -g0 -fno-lto -fno-stack-protector -fno-stack-clash-protection -frounding-math -ffp-contract=off -fno-strict-aliasing -w -I ../ACNLRecomp/src/core/arm/recomp -c "$1" -o "obj-sim/$(basename "$1" .c).o" 2>>compile-sim.log || echo "FAIL $1"' _ > fail-sim.log
python3 -c 'from pathlib import Path; a=len(list(Path("gen").glob("*.c"))); b=len(list(Path("obj-sim").glob("*.o"))); print(f"objects={b}/{a}"); assert a==b and not Path("fail-sim.log").read_text()'
