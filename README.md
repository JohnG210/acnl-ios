# acnl-ios

An experimental iOS host for the [ACNLRecomp](https://github.com/VHBC/ACNLRecomp) static recompilation of
Animal Crossing: New Leaf. **It is a proof of concept and is not maintained.**

This repository contains **no game files, no translated game code, no saves and no keys**. You need your own dumps,
and whatever you build from them contains game code: do not share it.

Not affiliated with or endorsed by Nintendo or the upstream projects.

## Status

- Runs on an arm64 iOS device: a town loads from an existing save.
- In the Simulator: title screen, buttons, Circle Pad, lower-screen touch, saving and reloading, pause and resume,
  rotation.
- Layouts: 3DS-style (half-folded foldable) and a stacked/landscape fallback.
- No JIT: all code is translated ahead of time. Some functions are only discovered at run time; a menu or action that
  stops responding usually means one is missing (see "Missing functions").
- Little tested on hardware: speed, sound, controllers, fold/unfold, long play. No app icon.
- Upstream's mods, patches and hooks are disabled: they depend on addresses of a different build of the game.

## Which game version

The port was made for the original New Leaf (USA, `0004000000086300`) with its update v6.3.0
(`0004000E00086300`), both decrypted. Upstream itself targets the standalone Welcome amiibo release; this repository
maps upstream's function list onto the updated original instead. Other regions and versions are untested.

## Build

Needs an Apple silicon Mac with Xcode, CMake, Python 3, and an Apple Development identity. Run from the repo root.

1. Fetch upstream at the versions this was made against:

       git clone --recursive https://github.com/VHBC/ACNLRecomp && git -C ACNLRecomp checkout 6b874b4 && git -C ACNLRecomp submodule update --init --recursive
       git clone https://github.com/VHBC/acnl-recomp upstream/acnl-recomp && git -C upstream/acnl-recomp checkout 63da771

   Download the `v2026.12.12` release zip of ACNLRecomp, then:

       unzip ACNL-Recomp-*.zip '*/builder/recomp/*' -d upstream/rel
       cp "$(find upstream/rel -name funcs_main.tsv)" upstream/funcs_main.tsv

2. Translate your game:

       python3 port/map_addresses.py update.cia
       python3 port/prep_own.py base.cci update.cia
       (cd own && mkdir -p gen && RECOMP_CODE=$PWD/code.bin RECOMP_CRO_DIR=$PWD/romfs RECOMP_FUNCS=$PWD/funcs.tsv \
           RECOMP_DISABLED=$PWD/disabled.tsv python3 recomp/gen_all.py $PWD/gen)

3. Build and sign:

       python3 port/apply.py ACNLRecomp
       bash port/cfg.sh build-ios iphoneos
       bash port/build.sh build-ios
       bash port/compile_ios.sh
       python3 port/build_host.py device
       TEAM_ID=... SIGN_IDENTITY=... PROFILE=... bash port/sign_device.sh

   For the Simulator use `build-sim iphonesimulator`, `port/compile_sim.sh` and `port/build_host.py sim`.

4. Prepare the game files, then copy the three results into the app's Documents folder (Finder > your device > Files):

       python3 port/stage_game.py base.cci update.cia staged upstream/acnl-recomp/builder

## Saves

Back up your save first and only use copies. To import, put the exported files (`garden_plus.dat` and the others) in
a folder named `Import Save` in the app's Documents folder. The app keeps up to 10 backups in `Save Backups`.

## Missing functions

The log at `Documents/runtime/log/runtime.log` names each one (`code at XXXXXXXX has no recompiled copy`);
`runtime/log/jit_calls.txt` may list more. Copy the log to the Mac and run
`ACNL_DEVICE=1 python3 port/refine_own.py runtime.log`, then `build_host.py device` and sign again.

## Licence and credits

GPL-2.0-or-later, as upstream (see `LICENSE`). The runtime is VHBC's ACNLRecomp, which grew from Azahar and Citra.
MoltenVK provides Vulkan on Metal.
