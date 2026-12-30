#!/usr/bin/env python3
"""Does a dump's program code match what upstream's recompiler was written for? Read-only.
usage: check_update.py <.cci|.cia|.cxi> ...
"""
import hashlib, pathlib, struct, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "upstream/acnl-recomp/builder"))
import dump  # noqa: E402  (upstream's stdlib-only dump reader)

WANT = "99c993f5581b204d1496d8df3efec4f7fecc10b2c0f0dfb84e28bd5f447a5b6b"  # builder/build_game.py
TSV = ROOT / "upstream/funcs_main.tsv"

entries = [int(line.split()[0], 16) for line in TSV.read_text().splitlines()
           if line.strip() and not line.startswith("#") and len(line.split()[0]) >= 6]

for path in sys.argv[1:]:
    n = dump.open_dump(path)
    code = n.code()
    digest = hashlib.sha256(code).hexdigest()
    # how many known function starts begin with an ARM "push {..., lr}" (STMDB sp!): a measure of address alignment
    pushes = sum(1 for a in entries
                 if 0 <= a - 0x100000 <= len(code) - 4
                 and struct.unpack_from("<I", code, a - 0x100000)[0] & 0xFFFF4000 == 0xE92D4000)
    print(f"{pathlib.Path(path).name}\n  program id {n.program_id:016X}, code {len(code)} bytes\n  sha256 {digest}"
          f"\n  exact match for upstream: {digest == WANT}"
          f"\n  known function starts that are a push: {pushes}/{len(entries)} ({100 * pushes / len(entries):.1f}%)")
