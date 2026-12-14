#!/usr/bin/env python3
"""Generate the save-state register chains (Pocket Memories and sleep).

Every register of the game state gets a load path from a shift chain, so the
save-state controller (rtl/savestate_ctrl.sv) can stream the whole state out
and back in, 32 bits per clock (README "Save states"). This script writes that
plumbing into the RTL between BEGIN/END markers; nothing else is touched:

  * each state module gets three ports: ss_ld (load the chain this clock),
    ss_d (next chain value) and ss_q (current chain value), all registers of
    the module and of its state-holding sub-modules concatenated;
  * every always_ff block that assigns state registers ends with
    `if (ss_ld) begin reg <= ss_d[..]; ... end` (the last assignment wins);
  * parents connect their children's chain ports;
  * ctvg_core holds the two chain roots (SS_GAME, SS_AUDIO) and the layout
    signature that a save carries.

The register lists come from the elaborated design (Verilator --json-only), so
a register added to a module is picked up by running `make savestate` again;
`make savestate-check` (part of `make sim`) fails when the generated code is
out of date.

    gen_savestate.py strip <rtl_dir> <out_dir>
        copy the RTL without generated code (input for Verilator)
    gen_savestate.py apply <json> <stripped_dir> <rtl_dir> [--check]
        write (or, with --check, compare) the RTL with generated code
"""
import json
import os
import re
import sys
import zlib

# ---------------------------------------------------------------- configuration
ROOT = "ctvg_core"
# Instances of the root and the chain each belongs to (sub-modules follow
# their parent). ctvg_core's own registers listed in ROOT_REGS join SS_GAME.
CHAINS = {
    "game": ["session_", "rally", "block", "shooting", "racing"],
    "audio": ["audio"],
}
ROOT_REGS = ["visible_before_render"]
# Registers that are not saved:
#   memories (block RAM): streamed through their own ports by the controller;
#   RAM output registers: always re-read before use;
#   audio_engine tick/index: locked to the frame (the controller saves and
#   loads at the same clock of the frame, so their values are the same).
EXCLUDE = {
    "audio_engine": {"tick", "index"},
    "shooting_mt19937": {"mem", "rdata"},
    "racing_logic": {"mt_ram", "ram_q"},
}
MEMORY_BITS = 4096   # unpacked arrays larger than this must be listed in EXCLUDE

TAG = "(tools/gen_savestate.py)"
BEGIN, END = "// BEGIN save state", "// END save state"
INLINE = "// save state " + TAG
STUB = "// save state placeholder " + TAG
STUB_DECL = ("    localparam int SS_GAME_W = 32, SS_AUDIO_W = 32; localparam logic [31:0] SS_LAYOUT = 0; "
             "logic ss_game_ld, ss_audio_ld; logic [31:0] ss_game_d, ss_game_q, ss_audio_d, ss_audio_q; ")


# ---------------------------------------------------------------- strip
def strip(text):
    out, skip = [], False
    for line in text.splitlines(keepends=True):
        s = line.strip()
        if s.startswith(BEGIN):
            skip = True
            continue
        if s.startswith(END):
            skip = False
            continue
        if skip or line.rstrip().endswith(INLINE):
            continue
        out.append(line)
    if skip:
        raise SystemExit("unterminated generated block")
    return "".join(out)


# ---------------------------------------------------------------- design
class Design:
    def __init__(self, path):
        d = json.load(open(path))
        self.types = {}
        self._collect_types(d)
        self.modules = {m["name"]: m for m in d["modulesp"]}

    def _collect_types(self, n):
        if isinstance(n, dict):
            if n.get("type", "").endswith("DTYPE") and "addr" in n:
                self.types[n["addr"]] = n
            for v in n.values():
                self._collect_types(v)
        elif isinstance(n, list):
            for v in n:
                self._collect_types(v)

    def dtype(self, addr):
        """(width, enum typedef name or None, unpacked range or None)"""
        t = self.types[addr]
        k = t["type"]
        if k == "BASICDTYPE":
            r = t.get("range")
            if r:
                a, b = map(int, r.split(":"))
                return abs(a - b) + 1, None, None
            return {"int": 32, "integer": 32}.get(t.get("keyword"), 1), None, None
        if k == "REFDTYPE":
            w, e, u = self.dtype(t.get("refDTypep") or t["dtypep"])
            if self.types[t.get("refDTypep") or t["dtypep"]]["type"] in ("ENUMDTYPE",):
                e = t["name"]
            return w, e, u
        if k == "ENUMDTYPE":
            w, _, _ = self.dtype(t.get("refDTypep") or t.get("childDTypep"))
            return w, "?", None
        if k == "PACKARRAYDTYPE":
            a, b = map(int, (t.get("range") or t["declRange"].strip("[]")).split(":"))
            w, _, _ = self.dtype(t["refDTypep"])
            return (abs(a - b) + 1) * w, None, None
        if k == "UNPACKARRAYDTYPE":
            a, b = map(int, t["declRange"].strip("[]").split(":"))
            w, e, _ = self.dtype(t["refDTypep"])
            return w, e, (min(a, b), max(a, b))
        raise SystemExit("unsupported type " + json.dumps(t)[:200])


def find(n, typ, out):
    if isinstance(n, dict):
        if n.get("type") == typ:
            out.append(n)
        for v in n.values():
            find(v, typ, out)
    elif isinstance(n, list):
        for v in n:
            find(v, typ, out)
    return out


def written(n, out):
    if isinstance(n, dict):
        if n.get("type") == "VARREF" and n.get("access") == "WR":
            out.add(n["name"])
        for v in n.values():
            written(v, out)
    elif isinstance(n, list):
        for v in n:
            written(v, out)
    return out


def line_of(loc):
    return int(loc.split(",")[1].split(":")[0])


class Module:
    """State registers of one elaborated module, per always_ff block."""

    def __init__(self, design, m):
        self.name = m.get("origName", m["name"])
        self.elab = m["name"]
        # module-level declarations only: a function's or block's local may share a register's name
        variables = {v["name"]: v for v in m.get("stmtsp", []) if v.get("type") == "VAR"}
        exclude = EXCLUDE.get(self.name, set())
        self.blocks = []   # (line, [reg])
        self.regs = []     # (name, width, enum, unpacked range)
        seen = set()
        for a in find(m, "ALWAYS", []):
            if a.get("keyword") != "always_ff":
                continue
            names = set()
            for ad in find(a, "ASSIGNDLY", []):
                written(ad.get("lhsp"), names)
            if self.name == ROOT:
                names &= set(ROOT_REGS)
            names -= exclude
            block = []
            for r in sorted(names):
                if r in seen:
                    raise SystemExit(f"{self.name}.{r} assigned in two always_ff blocks")
                seen.add(r)
                w, e, u = design.dtype(variables[r]["dtypep"])
                if e == "?":
                    raise SystemExit(f"{self.name}.{r}: anonymous enum, give it a typedef")
                if u and (u[1] - u[0] + 1) * w > MEMORY_BITS:
                    raise SystemExit(f"{self.name}.{r} is a memory: add it to EXCLUDE")
                self.regs.append((r, w, e, u))
                block.append(r)
            if block:
                self.blocks.append((line_of(a["loc"]), block))
        self.own_width = sum(w * ((u[1] - u[0] + 1) if u else 1) for _, w, _, u in self.regs)
        self.cells = [(c["name"], c["modName"] if "modName" in c else None, c) for c in find(m, "CELL", [])]


# ---------------------------------------------------------------- generation
def elements(reg):
    name, w, e, u = reg
    if u:
        return [(f"{name}[{i}]", w, e) for i in range(u[0], u[1] + 1)]
    return [(name, w, e)]


def own_layout(mod):
    """[(lvalue, lo, width, enum)] in chain order (first register at bit 0)."""
    out, lo = [], 0
    for reg in mod.regs:
        for lv, w, e in elements(reg):
            out.append((lv, lo, w, e))
            lo += w
    return out


def matching_end(lines, start):
    """Index of the line holding the `end` that closes the always_ff at `start`."""
    depth = 0
    tok = re.compile(r"\b(begin|end|case|casez|casex|endcase|fork|join)\b")
    for i in range(start, len(lines)):
        code = lines[i].split("//")[0]
        for t in tok.finditer(code):
            w = t.group(1)
            if w in ("begin", "case", "casez", "casex", "fork"):
                depth += 1
            else:
                depth -= 1
                if depth == 0:
                    return i
    raise SystemExit("always_ff block without end at line %d" % (start + 1))


def insert_after_port_open(text, module, port_lines):
    m = re.search(r"^module\s+%s\b" % re.escape(module), text, re.M)
    if not m:
        raise SystemExit("module %s not found" % module)
    i = m.end()
    # skip a parameter list #( ... )
    j = text.find("(", i)
    if text[i:j].strip() == "#":
        depth, k = 0, j
        while True:
            if text[k] == "(":
                depth += 1
            elif text[k] == ")":
                depth -= 1
                if depth == 0:
                    break
            k += 1
        j = text.find("(", k + 1)
    nl = text.find("\n", j) + 1
    block = "    %s ports %s\n%s    %s ports\n" % (BEGIN, TAG, "".join(port_lines), END)
    return text[:nl] + block + text[nl:]


def connect_instance(text, module, inst, conn, parent):
    """Add `conn` as the first connection of instance `inst` (of `module`) in `parent`."""
    hdr = re.search(r"^module\s+%s\b" % re.escape(parent), text, re.M)
    lo, hi = hdr.start(), text.index("endmodule", hdr.start())
    pat = re.compile(r"^([ \t]*)%s\b\s*(#\s*\((?:[^()]|\([^()]*\))*\)\s*)?%s\s*\(\s*\n" % (re.escape(module), re.escape(inst)), re.M)
    m = pat.search(text, lo, hi)
    if not m:
        raise SystemExit("instance %s %s not found in %s" % (module, inst, parent))
    indent = m.group(1) + "    "
    return text[:m.end()] + indent + conn + " " + INLINE + "\n" + text[m.end():]


def generate(design, stripped_dir):
    root = Module(design, design.modules[ROOT])
    mods = {}

    def state_tree(elab_name):
        """Module object and its state children [(inst, elab)], or None if stateless."""
        m = design.modules[elab_name]
        mod = Module(design, m)
        children = []
        for c in find(m, "CELL", []):
            sub = state_tree(c["modName"])
            if sub:
                children.append((c["name"], sub))
        width = mod.own_width + sum(s["width"] for _, s in children)
        if width == 0:
            return None
        return {"mod": mod, "children": children, "width": width}

    root_cells = {c["name"]: c["modName"] for c in find(design.modules[ROOT], "CELL", [])}
    trees = {}
    for chain, insts in CHAINS.items():
        for inst in insts:
            t = state_tree(root_cells[inst])
            if t is None:
                raise SystemExit("instance %s holds no state" % inst)
            trees[inst] = t

    # One code fragment per source module; parameterised variants must agree.
    files = {}

    def emit(tree):
        mod = tree["mod"]
        frag = {"width": tree["width"], "layout": own_layout(mod), "blocks": mod.blocks,
                "children": [(inst, s["mod"].name, s["width"]) for inst, s in tree["children"]]}
        prev = files.get(mod.name)
        if prev and prev != frag:
            raise SystemExit("parameterised instances of %s differ in state; not supported" % mod.name)
        files[mod.name] = frag
        for _, s in tree["children"]:
            emit(s)

    for t in trees.values():
        emit(t)

    signature = []
    for name, frag in sorted(files.items()):
        signature.append((name, frag["width"], [(lv, w) for lv, _, w, _ in frag["layout"]]))

    root_layout = own_layout(root)
    widths = {}
    for chain, insts in CHAINS.items():
        widths[chain] = sum(trees[i]["width"] for i in insts) + (sum(w for _, _, w, _ in root_layout) if chain == "game" else 0)
    signature.append(("root", root_layout and [(lv, w) for lv, _, w, _ in root_layout]))
    layout_id = zlib.crc32(json.dumps(signature).encode()) & 0xFFFFFFFF
    return files, trees, root, root_layout, widths, layout_id


def module_file(stripped_dir, module):
    for f in sorted(os.listdir(stripped_dir)):
        if f.endswith(".sv") and re.search(r"^module\s+%s\b" % re.escape(module),
                                           open(os.path.join(stripped_dir, f)).read(), re.M):
            return f
    raise SystemExit("no file for module " + module)


def load_lines(layout, regs_in_block, indent, src="ss_d"):
    lines = [indent + "%s %s\n" % (BEGIN, TAG), indent + "if (ss_ld) begin\n"]
    for lv, lo, w, e in layout:
        base = lv.split("[")[0]
        if base not in regs_in_block:
            continue
        rhs = "%s[%d:%d]" % (src, lo + w - 1, lo)
        if e:
            rhs = "%s'(%s)" % (e, rhs)
        lines.append(indent + "    %s <= %s;\n" % (lv, rhs))
    lines.append(indent + "end\n")
    lines.append(indent + END + "\n")
    return lines


def add_block_loads(text, blocks):
    """blocks: [(line, regs, layout, src, ld)], line numbers of `text`."""
    lines = text.splitlines(keepends=True)
    # bottom-up so earlier line numbers stay valid
    for line, regs, layout, src, ld in sorted(blocks, key=lambda b: -b[0]):
        start = line - 1
        if "always_ff" not in lines[start]:
            raise SystemExit("expected always_ff at line %d: %s" % (line, lines[start]))
        e = matching_end(lines, start)
        indent = re.match(r"\s*", lines[start]).group(0) + "    "
        body = load_lines(layout, set(regs), indent, src)
        if ld != "ss_ld":
            body = [b.replace("if (ss_ld)", "if (%s)" % ld) for b in body]
        lines[e:e] = body
    return "".join(lines)


def build(json_path, stripped_dir):
    design = Design(json_path)
    files, trees, root, root_layout, widths, layout_id = generate(design, stripped_dir)
    result = {}
    per_file = {}
    for name, frag in files.items():
        per_file.setdefault(module_file(stripped_dir, name), []).extend(
            (line, regs, frag["layout"], "ss_d", "ss_ld") for line, regs in frag["blocks"])
    per_file.setdefault(module_file(stripped_dir, ROOT), []).extend(
        (line, regs, root_layout, "ss_game_d", "ss_game_ld") for line, regs in root.blocks)
    for fname, blocks in per_file.items():
        result[fname] = add_block_loads(open(os.path.join(stripped_dir, fname)).read(), blocks)
    for fname in os.listdir(stripped_dir):
        if fname.endswith(".sv"):
            text = result.get(fname) or open(os.path.join(stripped_dir, fname)).read()
            result[fname] = "".join(l for l in text.splitlines(keepends=True) if not l.rstrip().endswith(STUB))
    for name, frag in files.items():
        fname = module_file(stripped_dir, name)
        text = result[fname]
        w = frag["width"]
        own = sum(x[2] for x in frag["layout"])
        # children
        lo = own
        for inst, child, cw in frag["children"]:
            text = connect_instance(text, child, inst,
                                    ".ss_ld, .ss_d(ss_d[%d:%d]), .ss_q(ss_q[%d:%d])," % (lo + cw - 1, lo, lo + cw - 1, lo), name)
            lo += cw
        ports = ["    input  logic           ss_ld,   // load the chain from ss_d this clock\n",
                 "    input  logic [%4d:0]  ss_d,\n" % (w - 1),
                 "    output logic [%4d:0]  ss_q,\n" % (w - 1)]
        text = insert_after_port_open(text, name, ports)
        tail = ["    %s chain %s\n" % (BEGIN, TAG)]
        if own:
            regs = [lv for lv, _, _, _ in reversed(frag["layout"])]
            tail.append("    assign ss_q[%d:0] = {%s};\n" % (own - 1, wrap(", ".join(regs), 8)))
        tail.append("    %s chain\n" % END)
        # endmodule of this module: the first endmodule after its header
        hdr = re.search(r"^module\s+%s\b" % re.escape(name), text, re.M).start()
        i = text.index("endmodule", hdr)
        text = text[:i] + "".join(tail) + text[i:]
        result[fname] = text

    # root: block loads first (line numbers of the stripped file), then text edits
    fname = module_file(stripped_dir, ROOT)
    text = result[fname]
    own = sum(x[2] for x in root_layout)
    lo = {"game": own, "audio": 0}
    for chain, insts in CHAINS.items():
        for inst in insts:
            t = trees[inst]
            cw, l = t["width"], lo[chain]
            text = connect_instance(text, t["mod"].name, inst,
                                    ".ss_ld(ss_%s_ld), .ss_d(ss_%s_d[%d:%d]), .ss_q(ss_%s_q[%d:%d]),"
                                    % (chain, chain, l + cw - 1, l, chain, l + cw - 1, l), ROOT)
            lo[chain] += cw
    decl = ["    %s chains %s\n" % (BEGIN, TAG),
            "    // Chain roots for rtl/savestate_ctrl.sv: SS_GAME (session, games and\n",
            "    // visible_before_render) and SS_AUDIO (audio_engine). SS_LAYOUT changes\n",
            "    // whenever the saved registers change, so older saves are refused.\n",
            "    localparam int SS_GAME_W = %d, SS_AUDIO_W = %d;\n" % (widths["game"], widths["audio"]),
            "    localparam logic [31:0] SS_LAYOUT = 32'h%08x;\n" % layout_id,
            "    logic                  ss_game_ld, ss_audio_ld;\n",
            "    logic [SS_GAME_W-1:0]  ss_game_d, ss_game_q;\n",
            "    logic [SS_AUDIO_W-1:0] ss_audio_d, ss_audio_q;\n"]
    if own:
        regs = [lv for lv, _, _, _ in reversed(root_layout)]
        decl.append("    assign ss_game_q[%d:0] = {%s};\n" % (own - 1, ", ".join(regs)))
    decl.append("    %s chains\n" % END)
    hdr = re.search(r"^module\s+%s\b" % re.escape(ROOT), text, re.M).start()
    j = text.index("\n);", hdr) + 4
    text = text[:j] + "".join(decl) + text[j:]
    result[fname] = text
    return result, widths, layout_id


def wrap(s, indent):
    parts, line, out = s.split(", "), "", []
    for p in parts:
        if len(line) + len(p) > 90:
            out.append(line.rstrip())
            line = ""
        line += p + ", "
    out.append(line.rstrip(", "))
    return ("\n" + " " * indent).join(out)


def main():
    cmd = sys.argv[1]
    if cmd == "strip":
        src, dst = sys.argv[2], sys.argv[3]
        os.makedirs(dst, exist_ok=True)
        for f in os.listdir(src):
            if f.endswith(".sv"):
                text = strip(open(os.path.join(src, f)).read())
                # the root refers to the chain constants: declare stand-ins
                m = re.search(r"^module\s+%s\b" % ROOT, text, re.M)
                if m:
                    j = text.index("\n);", m.start()) + 4
                    text = text[:j] + STUB_DECL + STUB + "\n" + text[j:]
                open(os.path.join(dst, f), "w").write(text)
    elif cmd == "apply":
        json_path, stripped_dir, rtl_dir = sys.argv[2:5]
        check = "--check" in sys.argv
        result, widths, layout_id = build(json_path, stripped_dir)
        stale = []
        for f in sorted(os.listdir(stripped_dir)):
            if not f.endswith(".sv"):
                continue
            want = result[f]
            path = os.path.join(rtl_dir, f)
            have = open(path).read()
            if have != want:
                if check:
                    stale.append(f)
                else:
                    open(path, "w").write(want)
        words = {k: (v + 31) // 32 for k, v in widths.items()}
        if check and stale:
            raise SystemExit("save-state code out of date in %s: run `make savestate`" % ", ".join(stale))
        print("save state: game chain %d bits (%d words), audio chain %d bits (%d words), layout %08x"
              % (widths["game"], words["game"], widths["audio"], words["audio"], layout_id))
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
