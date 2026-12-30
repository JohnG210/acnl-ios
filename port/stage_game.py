#!/usr/bin/env python3
"""Stage owner-provided decrypted files and extract the update overlay. Never edits originals.
Usage: stage_game.py base.cci update.cia output-directory path/to/upstream/builder
"""
import pathlib, shutil, sys
base, update, out, builder = map(pathlib.Path, sys.argv[1:])
sys.path.insert(0, str(builder))
import dump
out.mkdir(parents=True, exist_ok=True)
for source, name in ((base, 'game.cci'), (update, 'game.cci.update.cia')):
    dest = out / name
    if dest.exists():
        assert dest.stat().st_size == source.stat().st_size, 'existing copy differs'
    else:
        shutil.copyfile(source, dest)
romfs = dump.open_dump(str(update)).romfs()
root = (out / 'game.cci.update-romfs').resolve()
root.mkdir(exist_ok=True)
for name in romfs.files:
    p = (root / name).resolve()
    assert p.is_relative_to(root)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(romfs.read(name))
print(f'overlay files={len(romfs.files)}; staged={out}')
