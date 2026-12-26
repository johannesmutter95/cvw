#!/usr/bin/env python3
"""Turns the hex files of a program into the three binary files for aws/host/run_f2.

The program and its start code go to the end of the MRAM image, from where Wally starts (see sw/boot.S).
"""
import argparse
import os

ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument("dir", help="directory with mram.hex, l2.hex, l2_expect.hex; receives mram.bin, l2.bin, l2_expect.bin")
ap.add_argument("--boot", required=True, help="start code, raw binary")
ap.add_argument("--program", required=True, help="program linked for 0x80000000, raw binary")
a = ap.parse_args()

MRAM, BOOT_AT, RAM = 4 << 20, 0x3C0000, 128 << 10


def words(name):
    """$readmemh files hold one word per line, highest byte first."""
    with open(os.path.join(a.dir, name)) as f:
        return b"".join(bytes.fromhex(line)[::-1] for line in f)


mram = bytearray(words("mram.hex").ljust(MRAM, b"\0"))
boot, program = open(a.boot, "rb").read(), open(a.program, "rb").read()
program += bytes(-len(program) % 8)
if len(boot) > 0x38: ap.error("start code too long")
if len(program) > RAM: ap.error("program does not fit into the program RAM")
if any(mram[BOOT_AT:]): ap.error("the weights reach into the area of the program")
image = boot.ljust(0x38, b"\0") + len(program).to_bytes(8, "little") + program
mram[BOOT_AT : BOOT_AT + len(image)] = image
for name, data in ("mram", mram), ("l2", words("l2.hex")), ("l2_expect", words("l2_expect.hex")):
    with open(os.path.join(a.dir, name + ".bin"), "wb") as f:
        f.write(data)
print(f"{a.dir}: mram.bin with a program of {len(program)} bytes, l2.bin, l2_expect.bin")
