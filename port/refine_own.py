#!/usr/bin/env python3
"""Add observed missing static entry points from runtime logs, regenerate and incrementally compile for Simulator.
Does not invent an interpreter/JIT fallback or use upstream address patches.
Usage: refine_own.py runtime.log [...]
"""
import os, pathlib, re, subprocess, sys
root = pathlib.Path(__file__).resolve().parent.parent
own = root / 'own'
p = own / 'funcs.tsv'
entries = {(int(row[0], 16) & ~1) | int(row[1]) for line in p.read_text().splitlines() if line.strip() for row in [line.split()]}
missing = set()
for log in sys.argv[1:]: missing |= {int(a,16) for a in re.findall(r'code at ([0-9a-fA-F]+) has no recompiled copy', pathlib.Path(log).read_text())}
new = missing - entries
assert all(0x100000 <= (a & ~1) < 0x83a000 for a in new), 'module entry requires separate mapping'
print('new entries', ' '.join(f'{a:08x}' for a in sorted(new)), flush=True)
if new:
    p.write_text(''.join(f'{a & ~1:x}\t{a & 1}\n' for a in sorted(entries | new)))
    env = os.environ | dict(RECOMP_CODE=str(own/'code.bin'), RECOMP_CRO_DIR=str(own/'romfs'), RECOMP_FUNCS=str(p), RECOMP_DISABLED=str(own/'disabled.tsv'))
    with (own/'refine-gen.log').open('w') as f:
        subprocess.run(['python3', str(own/'recomp/gen_all.py'),str(own/'gen')],env=env,stdout=f,stderr=subprocess.STDOUT,check=True)
    script = 'compile_ios.sh' if os.environ.get('ACNL_DEVICE') else 'compile_sim.sh'
    subprocess.run(['bash',str(root/'port'/script)],check=True)
