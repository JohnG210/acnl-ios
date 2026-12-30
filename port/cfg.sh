#!/bin/bash
# usage: cfg.sh <builddir> <sysroot>
cd "$(dirname "$0")/.." && export PATH=/opt/homebrew/bin:$PATH
cmake -S ACNLRecomp -B "$1" -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$2" -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew -DENABLE_QT=OFF -DENABLE_SDL2=OFF \
  -DENABLE_WEB_SERVICE=OFF -DENABLE_BUILTIN_KEYBLOB=OFF -DENABLE_LTO=OFF -DCITRA_WARNINGS_AS_ERRORS=OFF -DCITRA_USE_PRECOMPILED_HEADERS=OFF > "configure-$1.log" 2>&1 || exit 1
# upstream downloads MoltenVK v1.2.9 without a checksum: fail if it is not the archive first built with
echo "3430941f9f5c4526da9a2c8527d57897fff7f7352740584bcec6a7f7a4504f50  $1/externals/MoltenVK.tar" \
  | shasum -a 256 -c - >/dev/null || { echo "MoltenVK.tar checksum mismatch"; exit 1; }
