#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Insert ``drivelineQuadNormals`` (and per-branch ``normals``) into existing generated ``*Data.lua`` files.

``track_emit.emit_track_data_lua`` now emits road-plane normals for every driveline quad (the rescue pose is
tilted onto them, ``src/modes/linear_world.cpp:L854-L868``). Re-converting a whole track rewrites unrelated data, so
this tool recomputes only the normals from ``quads.xml`` / ``graph.xml`` and splices them into a committed data file.
It is idempotent: a file that already has ``drivelineQuadNormals`` is left untouched.

Usage: python -m tools.stk2rbx.add_quad_normals --assets ../stk-assets/tracks src/shared/track/CocoaTempleData.lua ...
"""

from __future__ import annotations

import argparse
import re
from pathlib import Path

from .track_emit import (
    _parse_graph_branches,
    _parse_main_loop_quad_indices,
    _parse_quads,
    _quad_plane_normal,
)

CENTERS_RE = re.compile(r"^(\w+Data)\.drivelineQuadCenters = table\.freeze\(\{$")
TRACK_ID_RE = re.compile(r'^\w+Data\.trackId = "([^"]+)"$')
POINT_RE = re.compile(r"^\t\t\ttable\.freeze\(\{ x = ")


def _normal_line(nrm: list[float], indent: str) -> str:
    return f"{indent}table.freeze({{ x = {nrm[0]}, y = {nrm[1]}, z = {nrm[2]} }}),"


def patch_text(text: str, assets_root: Path) -> tuple[str, bool]:
    """Return (patched text, changed). Raises ValueError when the file does not match the generated layout."""
    if "drivelineQuadNormals" in text:
        return text, False
    lines = text.split("\n")
    track_id = next((m.group(1) for ln in lines if (m := TRACK_ID_RE.match(ln))), None)
    if track_id is None:
        raise ValueError("no <Name>Data.trackId line")
    track_dir = assets_root / track_id
    quads = _parse_quads(track_dir / "quads.xml")
    main_loop = _parse_main_loop_quad_indices(track_dir / "graph.xml", len(quads))
    branches = _parse_graph_branches(track_dir / "graph.xml", quads)

    out: list[str] = []
    i = 0
    n_centers = 0
    branch_idx = -1
    in_branches = False
    in_points = False
    points_seen = 0
    var_name = ""
    while i < len(lines):
        ln = lines[i]
        out.append(ln)
        m = CENTERS_RE.match(ln)
        if m:
            var_name = m.group(1)
            i += 1
            while lines[i] != "})":
                out.append(lines[i])
                n_centers += 1
                i += 1
            out.append("})")
            if n_centers != len(main_loop):
                raise ValueError(f"{track_id}: {n_centers} driveline centers vs {len(main_loop)} main-loop quads")
            out.append("")
            out.append(f"{var_name}.drivelineQuadNormals = table.freeze({{")
            out.extend(_normal_line(_quad_plane_normal(quads[qi]), "\t") for qi in main_loop)
            out.append("})")
            i += 1
            continue
        if ln == f"{var_name}.drivelineBranches = table.freeze({{" and var_name:
            in_branches = True
        elif in_branches:
            if ln == "\t\tpoints = table.freeze({":
                branch_idx += 1
                in_points = True
                points_seen = 0
            elif in_points and POINT_RE.match(ln):
                points_seen += 1
            elif in_points and ln == "\t\t}),":
                nrms = branches[branch_idx]["normals"]
                if points_seen != len(nrms):
                    raise ValueError(f"{track_id}: branch {branch_idx + 1} has {points_seen} points, {len(nrms)} normals")
                out.append("\t\tnormals = table.freeze({")
                out.extend(_normal_line(nrm, "\t\t\t") for nrm in nrms)
                out.append("\t\t}),")
                in_points = False
            elif ln == "})":
                in_branches = False
        i += 1
    if not var_name:
        raise ValueError(f"{track_id}: no drivelineQuadCenters block")
    if branch_idx + 1 != len(branches):
        raise ValueError(f"{track_id}: {branch_idx + 1} branches in file vs {len(branches)} from graph.xml")
    return "\n".join(out), True


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--assets", type=Path, required=True, help="stk-assets tracks directory")
    ap.add_argument("files", nargs="+", type=Path)
    args = ap.parse_args()
    status = 0
    for path in args.files:
        text = path.read_text(encoding="utf-8", newline="")
        try:
            patched, changed = patch_text(text, args.assets)
        except (ValueError, OSError) as err:
            print(f"SKIP {path}: {err}")
            status = 1
            continue
        if changed:
            path.write_text(patched, encoding="utf-8", newline="")
            print(f"PATCHED {path}")
        else:
            print(f"UNCHANGED {path}")
    return status


if __name__ == "__main__":
    raise SystemExit(main())
