#!/bin/bash
# Compile the generated game C for iOS DEVICE (arm64-apple-ios17.0) into own/obj-ios, incrementally (a file is
# recompiled when its .c is newer). Same flags as compile_sim.sh / compile_own.sh. Delete obj-ios after flag/header changes.
set -eu
cd "$(dirname "$0")/../own"
mkdir -p obj-ios
export SDK=$(xcrun --sdk iphoneos --show-sdk-path) CLANG=$(xcrun --sdk iphoneos -f clang)
start=$(date +%s)
: > compile-ios.log
printf '%s\n' gen/*.c | xargs -P 12 -n 1 sh -c 'out="obj-ios/$(basename "$1" .c).o"; [ -f "$out" ] && [ "$out" -nt "$1" ] && exit 0; "$CLANG" -isysroot "$SDK" -target arm64-apple-ios17.0 -DRECOMP_FASTMEM -O1 -g0 -fno-lto -fno-stack-protector -fno-stack-clash-protection -frounding-math -ffp-contract=off -fno-strict-aliasing -w -I ../ACNLRecomp/src/core/arm/recomp -c "$1" -o "$out" 2>>compile-ios.log || echo "FAIL $1"' _ > fail-ios.log
python3 -c 'from pathlib import Path; a=len(list(Path("gen").glob("*.c"))); b=len(list(Path("obj-ios").glob("*.o"))); print(f"objects={b}/{a}"); assert a==b and not Path("fail-ios.log").read_text()'
echo "seconds=$(($(date +%s) - start))"
