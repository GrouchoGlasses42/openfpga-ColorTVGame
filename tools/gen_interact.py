"""Generates pkg/Cores/core/interact.json: the Pocket "Core Settings" menu.

Each entry is a list or a slider written to bridge address 0x10000000 + 4 *
index (see rtl/settings_regs.sv); rtl/ctvg_core.sv decodes the values. A list's
value 0 is always the simulator's default, because the registers read 0 until
the Pocket writes saved values; the slider is write-only (the Pocket keeps its
value) and the core reads an out-of-range value, such as 0, as its default. The Pocket shows at most 16 entries and 16 options per list, with
names up to 23 characters, so related options share a list.

usage: python3 tools/gen_interact.py
"""
import json
from pathlib import Path

BASE = 0x10000000

# (index, menu name, [(option name, value), ...]); keep in step with ctvg_core.sv.
# The simulator's frontend options that apply on the Pocket (core_options.h);
# the game options themselves are in each game's launch menu, as in the simulator.
SETTINGS = [
    (0, "Color", [("On", 0), ("Off (Grayscale)", 1)]),
    (1, "Demo Sounds", [("On", 0), ("Off", 1)]),
    (2, "Stereo", [("No", 0), ("Yes", 1)]),
    (3, "Shooting Fire Sound", [("On", 0), ("Off", 1)]),
    (4, "Original Features Mode", [("Off", 0), ("On", 1)]),
    (5, "Rebound Behavior", [("Hit Position", 0), ("Paddle Movement", 1)]),
    (6, "Anti-Stalemate", [("On", 0), ("Off", 1)]),
]

variables = []
for index, name, options in SETTINGS:
    assert len(name) <= 23 and len(options) <= 16, name
    assert all(len(option) <= 23 for option, _ in options), name
    assert options[0][1] == 0, f"{name}: the default must be value 0"
    variables.append({
        "name": name,
        "id": index + 1,
        "type": "list",
        "enabled": True,
        "persist": True,
        "address": f"0x{BASE + 4 * index:08X}",
        "defaultval": 0,
        "options": [{"value": value, "name": option} for option, value in options],
    })

# The simulator's "D-pad sensitivity" (25%..400% in steps of 5, default 100%).
SLIDERS = [(7, "D-Pad Sensitivity", 25, 400, 100, 5, 25)]
for index, name, low, high, default, small, large in SLIDERS:
    assert len(name) <= 23, name
    variables.append({
        "name": name,
        "id": index + 1,
        "type": "slider_u32",
        "enabled": True,
        "persist": True,
        "writeonly": True,
        "address": f"0x{BASE + 4 * index:08X}",
        "defaultval": default,
        "graphical": {"signed": False, "min": low, "max": high, "adjust_small": small, "adjust_large": large},
    })
assert len(variables) <= 16

out = Path(__file__).resolve().parent.parent / "pkg/Cores/core/interact.json"
out.write_text(json.dumps({"interact": {"magic": "APF_VER_1", "variables": variables, "messages": []}}, indent=2) + "\n")
print(f"{out}: {len(variables)} settings")
