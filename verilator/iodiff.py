#!/usr/bin/env python3
"""Compare the machine's device accesses with the MAME reference's.

    iodiff.py MAME.txt OURS.txt [--context N] [--max N]

Both traces become (direction, address, data, lanes) with consecutive
repeats folded. Reads polled in a loop, timers and interrupt flags differ
in count and value between two machines, so they are left out of the
alignment; what remains is compared with difflib in windows.
"""
import argparse
import difflib
import re

VOLATILE = re.compile(r"^R 50f(00000|01a00|01400|0[01]200|01000|0[01]800|03a00|14e|1f)"
                      r"|^R 5300001[c8]|^R 50f(14f0e|14f2e|14804|2a010)|^[RW] 5[12]0")


def norm(path):
    out = []
    for text in open(path):
        p = text.split()
        if len(p) < 6 or p[2] not in "RW":
            continue
        when, pc, rw, addr, data, mask = p[:6]
        if int(addr, 16) < 0x40000000:
            continue                        # RAM probes, not in MAME's trace
        addr, tail = int(addr, 16), " " + " ".join(p[6:]) if len(p) > 6 else ""
        if len(mask) == 16:
            hi, lo = mask[:8], mask[8:]
            parts = [(addr, data[:8], hi), (addr + 4, data[8:], lo)]
        else:
            parts = [(addr, data, mask)]
        for a, d, m in parts:
            if int(m, 16):
                s = "%s %08x %s %s" % (rw, a, d, m)
                if VOLATILE.match(s):
                    continue
                if out and out[-1][0] == s:
                    continue
                out.append((s, when, pc, tail))
    return out


ap = argparse.ArgumentParser()
ap.add_argument("mame")
ap.add_argument("ours")
ap.add_argument("--context", type=int, default=3)
ap.add_argument("--max", type=int, default=12, help="differences to print")
a = ap.parse_args()
m, o = norm(a.mame), norm(a.ours)
print("%d reference accesses, %d of ours" % (len(m), len(o)))
i = j = shown = same = 0
while i < len(m) and j < len(o) and shown < a.max:
    if m[i][0] == o[j][0]:
        i += 1
        j += 1
        same += 1
        continue
    # find the nearest point where the two agree again for a while
    w = 400
    sm = difflib.SequenceMatcher(None, [x[0] for x in m[i:i + w]], [x[0] for x in o[j:j + w]], False)
    block = next((b for b in sm.get_matching_blocks() if b.size >= 4), None)
    di, dj = (block.a, block.b) if block else (min(w, len(m) - i), min(w, len(o) - j))
    print("\n-- after %d equal accesses (reference t=%s, ours t=%s)" % (same, m[i][1], o[j][1]))
    for x in o[max(0, j - a.context):j]:
        print("     %s pc %s" % (x[0], x[2]))
    for x in m[i:i + di][:12]:
        print("  M  %s pc %s" % (x[0], x[2]))
    for x in o[j:j + dj][:12]:
        print("  O  %s pc %s%s" % (x[0], x[2], x[3]))
    if not block:
        print("  (no common point within %d accesses)" % w)
        break
    i, j, shown = i + di, j + dj, shown + 1
print("\n%d equal; stopped at reference %d/%d, ours %d/%d" % (same, i, len(m), j, len(o)))
if j < len(o):
    print("ours continues:", o[j][0], "pc", o[j][2], "t", o[j][1])
