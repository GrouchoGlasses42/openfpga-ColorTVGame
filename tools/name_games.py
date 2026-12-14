"""Copies the game files for the Pocket's file browser: one .ctg file per sport,
taken from the simulator's content folder (the simulator's CTG1 files, byte for
byte) and named "YEAR. TITLE.ctg".

The rally games ship one file per sport (the Original singles game, Ping-Pong
singles); their launch menu's VERSION and PLAYERS rows switch to the other
versions (rtl/session.sv).

usage: python3 tools/name_games.py SOURCE_DIR DEST_DIR
"""
import shutil
import sys
from pathlib import Path

# content ID -> file name on the Pocket
GAMES = {
    2: "1977. Tennis.ctg",
    6: "1977. Hockey.ctg",
    10: "1977. Volleyball.ctg",
    12: "1977. Ping-Pong.ctg",
    14: "1977. Shooting Game.ctg",
    15: "1978. Racing 112.ctg",
    16: "1979. Block Kuzushi.ctg",
}

source, dest = Path(sys.argv[1]), Path(sys.argv[2])
dest.mkdir(parents=True, exist_ok=True)
by_id = {}
for path in sorted(source.glob("*.ctg")):
    data = path.read_bytes()
    if len(data) != 5 or data[:4] != b"CTG1":
        sys.exit(f"unexpected game file: {path.name}")
    by_id[data[4]] = path
for game_id, name in GAMES.items():
    if game_id not in by_id:
        sys.exit(f"no simulator file with content ID {game_id}")
    shutil.copyfile(by_id[game_id], dest / name)
print(f"{len(GAMES)} game files -> {dest}")
