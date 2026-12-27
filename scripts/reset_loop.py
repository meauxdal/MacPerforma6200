#!/usr/bin/env python3
"""Reset the Performa from the OSD again and again, on the MiSTer itself.

    python3 reset_loop.py LIMIT_S WATCH_S WAIT[,WAIT...]

After each WAIT (seconds) it presses F12, up, up, Enter: "Apply and reset" is
the item above "exit". Then it watches for WATCH_S (6 is enough; the ROM first
draws 4.6 s after the reset). A reset passes if the ROM draws in the frame
buffer, the scaler still gets frames, and the picture is no longer dark. At
the first failure it stops and leaves the machine as it is.

Mount copies of the disks: the resets do not wait for Mac OS to shut down.
Only for a core with the video memory at 28000000. Keys go out through mrext
Remote's keyboard, so Remote has to be running.
"""
import mmap
import os
import struct
import sys
import time
import zlib

F12, UP, ENTER = 88, 103, 28
VRAM_SHOWN = 320 * 1024


def keyboard():
    for block in open('/proc/bus/input/devices').read().split('\n\n'):
        if 'Name="mrext"\n' in block:
            for word in block.replace('=', ' ').split():
                if word.startswith('event'):
                    return os.open('/dev/input/' + word, os.O_WRONLY)
    sys.exit('no mrext keyboard: is Remote running?')


def press(kbd, code, gap):
    for value in (1, 0):
        os.write(kbd, struct.pack('llHHi', 0, 0, 1, code, value) +
                 struct.pack('llHHi', 0, 0, 0, 0, 0))
        time.sleep(0.08)
    time.sleep(gap)


def main():
    limit, watch = float(sys.argv[1]), float(sys.argv[2])
    waits = [float(x) for x in sys.argv[3].split(',')]
    kbd = keyboard()
    mem = os.open('/dev/mem', os.O_RDONLY | os.O_SYNC)
    vram = mmap.mmap(mem, 1 << 20, mmap.MAP_SHARED, mmap.PROT_READ,
                     offset=0x28000000)
    # The scaler's buffer: a header with a frame counter, then pixels
    scaler = mmap.mmap(mem, 1 << 21, mmap.MAP_SHARED, mmap.PROT_READ,
                       offset=0x20000000)

    def screen():
        return zlib.crc32(vram[:VRAM_SHOWN])

    def lit():
        at = range(8192, 8192 + 200 * 7001, 7001)
        return sum(any(scaler[i:i + 12]) for i in at) // 2

    began = time.time()
    for n, wait in enumerate(waits, 1):
        if time.time() - began > limit:
            break
        time.sleep(wait)
        press(kbd, F12, 0.6)
        press(kbd, UP, 0.25)
        press(kbd, UP, 0.25)
        press(kbd, ENTER, 0)

        start = counted = time.time()
        last, count, dark = screen(), scaler[5], lit()
        drawn, sizes = [], []
        while time.time() - start < watch:
            now, crc = time.time(), screen()
            if crc != last:
                drawn.append(now - start)
                last = crc
            head = scaler[:16]
            if head[5] != count:
                count, counted = head[5], now
            size = '%dx%d' % (head[6] << 8 | head[7], head[8] << 8 | head[9])
            if sizes[-1:] != [size]:
                sizes.append(size)
            dark = min(dark, lit())
            time.sleep(0.03)
        light = lit()
        # Part of the sampled buffer lies outside a small picture and keeps
        # old pixels, so "lit" means more than at the darkest moment.
        ok = (bool(drawn) and drawn[-1] > 3 and
              time.time() - counted < 1 and light > dark + 20)
        print('%3d wait %5.2f drew %s lit %d..%d%% sizes %s end %08x %s' % (
            n, wait, '%.2f..%.2f' % (drawn[0], drawn[-1]) if drawn else '-',
            dark, light, ','.join(sizes), last, 'ok' if ok else 'FAIL'),
            flush=True)
        if not ok:
            sys.exit(1)


main()
