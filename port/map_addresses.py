#!/usr/bin/env python3
"""Map upstream's addresses (Welcome amiibo build) onto the update 1.5 code, and check the map independently.
The map: one offset per known function start, chosen (Viterbi) so most land on a push while the offset rarely changes.
The check: patches.txt records the stock bytes it expects; the map never saw them.
usage: map_addresses.py <update.cia>   -> upstream/addr_map.tsv (old new)"""
import bisect, pathlib, struct, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "upstream/acnl-recomp/builder"))
import dump  # noqa: E402

code = dump.open_dump(sys.argv[1]).code()
words = struct.unpack(f"<{len(code) // 4}I", code[:len(code) // 4 * 4])
pushes = {0x100000 + 4 * i for i, w in enumerate(words) if w & 0xFFFF4000 == 0xE92D4000}
starts = sorted(int(line.split()[0], 16) for line in (ROOT / "upstream/funcs_main.tsv").read_text().splitlines()
                if line.split()[1] == "0")

OFFSETS = list(range(-0x400, 0x1800, 4))
SWITCH = 3.0  # cost of changing offset
score = [0.0] * len(OFFSETS)
back = []
for a in starts:
    best = max(range(len(OFFSETS)), key=score.__getitem__)
    floor = score[best] - SWITCH
    row = [k if score[k] >= floor else best for k in range(len(OFFSETS))]
    score = [(s if s >= floor else floor) + ((a + d) in pushes) for s, d in zip(score, OFFSETS)]
    back.append(row)
k = max(range(len(OFFSETS)), key=score.__getitem__)
offs = []
for row in reversed(back):
    offs.append(OFFSETS[k])
    k = row[k]
offs.reverse()

(ROOT / "upstream/addr_map.tsv").write_text("".join(f"{a:x}\t{a + d:x}\n" for a, d in zip(starts, offs)))
landed = sum((a + d) in pushes for a, d in zip(starts, offs))
changes = sum(x != y for x, y in zip(offs, offs[1:]))
print(f"{len(starts)} function starts: {landed} land on a push ({100 * landed / len(starts):.1f}%), "
      f"offset changes {changes} times, range {min(offs):+#x} to {max(offs):+#x}")

recomp = next((ROOT / "upstream/rel").rglob("patches.txt"))
total = same = unshifted = 0
for line in recomp.read_text().splitlines():
    f = line.split("#")[0].split()
    if len(f) != 4 or f[0] != "patch":
        continue
    a, stock = int(f[1], 16), bytes.fromhex(f[2])
    i = bisect.bisect_right(starts, a) - 1
    if a - 0x100000 >= len(code) or i < 0:
        continue
    total += 1
    same += code[a + offs[i] - 0x100000:][:len(stock)] == stock
    unshifted += code[a - 0x100000:][:len(stock)] == stock
print(f"patches.txt stock bytes found at the mapped address: {same}/{total}; at the unmapped address: {unshifted}/{total}")
