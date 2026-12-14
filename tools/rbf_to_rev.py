"""Convert a Quartus .rbf into the Pocket's .rev format (bits of every byte reversed).

usage: python3 rbf_to_rev.py IN.rbf OUT.rev
"""
import sys

table = bytes(int(f"{i:08b}"[::-1], 2) for i in range(256))
with open(sys.argv[1], "rb") as src:
    data = src.read()
with open(sys.argv[2], "wb") as dst:
    dst.write(data.translate(table))
print(f"{sys.argv[2]}: {len(data)} bytes")
