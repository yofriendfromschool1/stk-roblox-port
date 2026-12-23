#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Add the kart selection clip (`selection-start` .. `selection-end`) to the committed skeleton tables.

`player_kart_widget.cpp:L212-L225` loops this clip in the kart selection screen. The tables in
`src/shared/kart/skeleton/` were exported before the preview was animated. A full re-export would also rebuild the kart
meshes and need new uploads, so this appends the clip's keys to the existing tables: only for joints whose name, parent
and bind pose are those of the table, which is what the uploaded meshes are bound to. New exports (add-on karts) carry
the clip through `kart_skin.played_ranges`.

    python -m tools.stk2rbx.kart_selection_clip
"""

from __future__ import annotations

import argparse
import re
from pathlib import Path
from typing import Any, Optional

from . import kart_skin
from .kart_emit import read_spm_mesh

SKELETON_DIR = Path("src/shared/kart/skeleton")
IDENTITY = [0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0]
BIND_EPS = 2e-3

Rows = list[list[float]]


def to_rows(flat: list[float]) -> Rows:
    return [flat[i : i + 8] for i in range(0, len(flat), 8)]


def merge_rows(existing: Rows, clip: Optional[Rows], start: int, end: int, last_frame: float) -> Rows:
    """`existing` keys up to the clip, then the clip. A joint the clip leaves alone rests during it, and one that only the
    clip moves rests before it."""
    before = [r for r in existing if r[0] < start]
    if clip is None:
        clip = [[float(start), *IDENTITY], [float(end), *IDENTITY]]
    if not before:
        before = [[0.0, *IDENTITY]]
        if 0.0 < last_frame < start:
            before.append([last_frame, *IDENTITY])
    return before + clip


def parse_table(text: str) -> tuple[dict[str, int], list[list[Any]], dict[int, list[float]]]:
    def section(name: str, nxt: str) -> str:
        i = text.index(f"\t{name} = {{")
        return text[i : text.index(f"\t{nxt} = {{", i)]

    frames = {k: int(v) for k, v in re.findall(r'\["([\w-]+)"\] = (-?\d+)', section("frames", "joints"))}
    joints = []
    for name, rest in re.findall(r'\{ "([^"]*)", ([^}]*) \}', section("joints", "parts")):
        values = [float(v) for v in rest.split(",")]
        joints.append([name, int(values[0]), *values[1:]])
    tracks = {
        int(j): [float(v) for v in flat.split(",") if v.strip()]
        for j, flat in re.findall(r"\[(\d+)\] = \{ ([^}]*) \}", text[text.index("\ttracks = {") :])
    }
    return frames, joints, tracks


def clip_tracks(kart_dir: Path, kart_id: str, start: int, end: int) -> tuple[list[list[Any]], dict[int, Rows]]:
    """Every joint of the kart (same layout as a table) and the keys of the clip per moving joint."""
    model = re.search(r'model-file\s*=\s*"([^"]+)"', (kart_dir / "kart.xml").read_text(encoding="utf-8")).group(1)
    mesh = read_spm_mesh(kart_dir / model)
    counts = [len(s.positions_stk) for s in mesh.submeshes]
    rig = kart_skin.analyze_rig(kart_dir, model, kart_id, counts, [s.texture_1 for s in mesh.submeshes])
    if rig is None:
        raise ValueError(f"{kart_id}: no driver animation")
    whole = kart_skin.played_ranges
    kart_skin.played_ranges = lambda _frames: [(start, end)]  # keep the clip's own first and last key
    try:
        table = kart_skin.build_skeleton_table(rig, {"all": list(range(rig.joints.count))}, [], None)
    finally:
        kart_skin.played_ranges = whole
    joints = [[n, p, *rot, *loc] for n, p, (rot, loc) in zip(table.joint_names, table.joint_parent, table.joint_rest)]
    return joints, {j: to_rows(flat) for j, flat in table.tracks.items()}


def same_bind(a: list[Any], b: list[Any]) -> bool:
    qa, qb = a[2:6], b[2:6]
    if sum(x * y for x, y in zip(qa, qb)) < 0:
        qb = [-v for v in qb]
    return all(abs(x - y) < BIND_EPS for x, y in zip([*qa, *a[6:9]], [*qb, *b[6:9]]))


def joint_paths(joints: list[list[Any]]) -> list[tuple[str, ...]]:
    """Names from the root down to each joint (tables may list children before their parents)."""
    out = []
    for joint in joints:
        path = [joint[0]]
        while joint[1] != 0:
            joint = joints[joint[1] - 1]
            path.append(joint[0])
        out.append(tuple(reversed(path)))
    return out


def match_joints(table: list[list[Any]], source: list[list[Any]]) -> dict[int, int]:
    """Table joint -> source joint (1-based): same names all the way up and the same bind pose."""
    paths, source_paths = joint_paths(table), joint_paths(source)
    out: dict[int, int] = {}
    for i, joint in enumerate(table, 1):
        for k, other in enumerate(source, 1):
            if k not in out.values() and source_paths[k - 1] == paths[i - 1] and same_bind(joint, other):
                out[i] = k
                break
    return out


def update(path: Path, kart_dir: Path) -> Optional[str]:
    text = path.read_text(encoding="utf-8")
    frames, joints, tracks = parse_table(text)
    start, end = frames.get("selection-start", -1), frames.get("selection-end", -1)
    if start < 0 or end <= start:
        return None
    source, clip = clip_tracks(kart_dir, path.stem, start, end)
    matched = match_joints(joints, source)
    last = max((flat[-8] for flat in tracks.values()), default=0.0)
    merged: dict[int, Rows] = {}
    for j in range(1, len(joints) + 1):
        old = to_rows(tracks.get(j, []))
        rows = clip.get(matched[j]) if j in matched else None
        if not old and rows is None:
            continue
        merged[j] = merge_rows(old, rows, start, end, last)
    lines = [f"\t\t[{j}] = {{ {', '.join(kart_skin._g(v) for r in rows for v in r)} }}," for j, rows in merged.items()]
    i = text.index("\ttracks = {\n") + len("\ttracks = {\n")
    k = text.index("\n\t},", i - 1)
    path.write_text(text[:i] + "\n".join(lines) + text[k:], encoding="utf-8", newline="\n")
    missing = [joints[j - 1][0] for j in range(1, len(joints) + 1) if j not in matched]
    return f"frames {start}-{end}, {sum(1 for j in matched.values() if j in clip)} joints move" + (
        f", unmatched joints at rest: {missing}" if missing else ""
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--karts-dir", type=Path, default=Path("../stk-assets/karts"))
    parser.add_argument("--skeleton-dir", type=Path, default=SKELETON_DIR)
    args = parser.parse_args()
    for path in sorted(args.skeleton_dir.glob("*.lua")):
        result = update(path, args.karts_dir / path.stem)
        if result is not None:
            print(f"{path.stem}: {result}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
