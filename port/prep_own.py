#!/usr/bin/env python3
"""Set up upstream's recompiler for your own code (base game + update 1.5), with none of the address-specific
extras (patches, mod hooks, JIT sightings). Output is game code: keep it under upstream/ (ignored), never publish.
usage: prep_own.py <base.cci> <update.cia>   -> own/{code.bin,romfs/,recomp/,funcs.tsv}"""
import pathlib, re, shutil, struct, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "upstream/acnl-recomp/builder"))
import dump  # noqa: E402

base, update = dump.open_dump(sys.argv[1]), dump.open_dump(sys.argv[2])
own = ROOT / "own"
shutil.rmtree(own, ignore_errors=True)
(own / "romfs").mkdir(parents=True)

code = update.code()
(own / "code.bin").write_bytes(code)
for dumped in (base, update):  # the update's modules replace the base game's
    romfs = dumped.romfs()
    for name in romfs.files:
        if "/" not in name and name.endswith((".cro", ".crs")):
            (own / "romfs" / name).write_bytes(romfs.read(name))

address, _pages, size = struct.unpack_from("<III", update.exheader(), 0x10)
recomp = own / "recomp"
shutil.copytree(next((ROOT / "upstream/rel").rglob("gen_all.py")).parent, recomp)
for name in ("patches.txt", "hooks.txt", "jit_seen.txt"):
    (recomp / name).write_text("")
gen = (recomp / "gen_all.py").read_text()
gen, n = re.subn(r"(BASE, TEXT_END = 0x100000, )0x839000", rf"\g<1>{(address + size + 0xFFF) & ~0xFFF:#x}", gen)
assert n == 1
(recomp / "gen_all.py").write_text(gen)

words = struct.unpack(f"<{len(code) // 4}I", code[:len(code) // 4 * 4])
starts = {0x100000 + 4 * i for i, w in enumerate(words) if w & 0xFFFF4000 == 0xE92D4000}
mapped = ROOT / "upstream/addr_map.tsv"
starts |= {int(line.split()[1], 16) for line in mapped.read_text().splitlines()}
starts = sorted(a for a in starts if address <= a < address + size)
(own / "funcs.tsv").write_text("".join(f"{a:x}\t0\n" for a in starts))
print(f"{len(starts)} entry points, {len(list((own / 'romfs').iterdir()))} code modules, text ends {address + size:#x}")
