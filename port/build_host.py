#!/usr/bin/env python3
"""Build the private ACNL iOS app from the built runtime and the generated game objects (on an Apple silicon Mac).
usage: build_host.py [sim|device]
  sim     -> <repo>/ACNLTest.app, dev.acnlport.simtest, arm64 Simulator, ad-hoc signed
  device  -> <repo>/device/ACNL.app, dev.acnlport.dev ("ACNL Dev"), arm64 iOS, UNSIGNED (sign_device.sh)
"""
import json, pathlib, plistlib, shlex, subprocess, sys
kind = sys.argv[1] if len(sys.argv) > 1 else 'sim'
assert kind in ('sim', 'device')
root = pathlib.Path(__file__).resolve().parent.parent
VERSION = '13'
if kind == 'sim':
    sdk, target, build, objdir = 'iphonesimulator', 'arm64-apple-ios17.0-simulator', root / 'build-sim', root / 'own/obj-sim'
    app, exe, bundle_id, name = root / 'ACNLTest.app', 'ACNLTest', 'dev.acnlport.simtest', 'ACNL Test'
    mvk_glob = '**/ios-arm64_x86_64-simulator/libMoltenVK.a'
else:
    sdk, target, build, objdir = 'iphoneos', 'arm64-apple-ios17.0', root / 'build-ios', root / 'own/obj-ios'
    app, exe, bundle_id, name = root / 'device/ACNL.app', 'ACNL', 'dev.acnlport.dev', 'ACNL Dev'
    mvk_glob = '**/ios-arm64/libMoltenVK.a'
app.mkdir(parents=True, exist_ok=True)
host_o = root / f'host-{kind}.o'
flags = dict(line.split(' = ', 1) for line in (build / 'src/core/CMakeFiles/acnl_core.dir/flags.make').read_text().splitlines() if ' = ' in line)
args = ['xcrun', '--sdk', sdk, 'clang++']
for key in ('CXX_DEFINES', 'CXX_INCLUDES', 'CXX_FLAGS'): args += shlex.split(flags[key])
args += ['-I' + str(root / 'ACNLRecomp/externals/vulkan-headers/include'), '-x', 'objective-c++', '-fobjc-arc', '-c', str(root / 'port/host.mm'), '-o', str(host_o)]
subprocess.run(args, check=True)
objects = [str(o) for o in build.glob('src/**/*.o') if not (o.name.startswith('apple_') and 'acnl_common.dir' not in str(o)) and 'acnl_recomp.dir' not in str(o)]
game = list(objdir.glob('*.o'))
gen = list((root / 'own/gen').glob('*.c'))
assert len(game) == len(gen), f'game compilation incomplete: {len(game)}/{len(gen)}'
stale = [c.name for c in gen if not (objdir / (c.stem + '.o')).exists() or (objdir / (c.stem + '.o')).stat().st_mtime < c.stat().st_mtime]
assert not stale, f'game objects older than their generated C: {stale[:5]}'
objects += [str(o) for o in game]
libs = [str(a) for a in build.rglob('*.a') if 'MoltenVK' not in a.parts and not a.name.startswith('libacnl_')]
mvk = next((build / 'externals/MoltenVK').glob(mvk_glob))
cmd = ['xcrun', '--sdk', sdk, 'clang++', '-target', target, str(host_o), *objects, *libs, '-Wl,-force_load,' + str(mvk), '-Wl,-export_dynamic', '-lz', '-llzma', '-liconv', '-lobjc', '-o', str(app / exe)]
if kind == 'device': cmd += ['-Wl,-dead_strip']
for fw in 'Foundation UIKit GameController AVFoundation AudioToolbox Security CoreGraphics Metal QuartzCore CoreFoundation IOSurface CoreVideo CoreMedia'.split(): cmd += ['-framework', fw]
(root / f'host-link-{kind}.json').write_text(json.dumps(cmd, indent=2))
subprocess.run(cmd, check=True)
info = dict(
    CFBundleIdentifier=bundle_id, CFBundleExecutable=exe, CFBundleName=name, CFBundleDisplayName=name,
    CFBundleVersion=VERSION, CFBundleShortVersionString='0.2', CFBundlePackageType='APPL', CFBundleInfoDictionaryVersion='6.0',
    CFBundleSupportedPlatforms=['iPhoneSimulator' if kind == 'sim' else 'iPhoneOS'], MinimumOSVersion='17.0', UIDeviceFamily=[1, 2],
    UIApplicationSceneManifest={'UIApplicationSupportsMultipleScenes': False, 'UISceneConfigurations': {'UIWindowSceneSessionRoleApplication': [{'UISceneConfigurationName': 'Default', 'UISceneDelegateClassName': 'HostScene'}]}},
    UILaunchScreen={}, UIRequiresFullScreen=True, UIStatusBarHidden=True,
    UISupportedInterfaceOrientations=['UIInterfaceOrientationPortrait', 'UIInterfaceOrientationLandscapeLeft', 'UIInterfaceOrientationLandscapeRight'],
    # the save, its backups and the game files are visible in Finder / the Files app (export, import)
    UIFileSharingEnabled=True, LSSupportsOpeningDocumentsInPlace=True,
    GCSupportsControllerUserInteraction=True, GCSupportedGameControllers=[{'ProfileName': 'ExtendedGamepad'}],
    ITSAppUsesNonExemptEncryption=False,
)
if kind == 'device':
    sdk_ver = subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-version'], text=True).strip()
    info.update(DTPlatformName='iphoneos', DTSDKName=f'iphoneos{sdk_ver}', DTPlatformVersion=sdk_ver)
with (app / 'Info.plist').open('wb') as f:
    plistlib.dump(info, f)
if kind == 'sim':
    subprocess.run(['codesign', '--force', '--sign', '-', str(app)], check=True)
print(app)
