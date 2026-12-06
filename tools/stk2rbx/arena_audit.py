# SPDX-License-Identifier: GPL-3.0-or-later
"""Audit every official STK 1.5 battle arena, CTF arena and soccer field.

Reads only XML / license metadata (``stk2rbx fetch-meta``, which also pulls ``navmesh.xml``) and
writes ``docs/arena-audit.md``. Arena flags come from ``track.xml`` (``arena="Y"``, ``soccer="Y"``,
``ctf="Y"``; track.cpp:L572-L574). Mirrors ``track_audit.py`` (same header and music columns).
"""

from __future__ import annotations

import argparse
import re
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Optional

from .arena_scene import classify_track, parse_arena_scene
from .navmesh import parse_navmesh
from .track_audit import UNVERIFIED_MUSIC_FALLBACKS, MusicInfo, read_music

PINNED_REVISION = "18627"


@dataclass
class ArenaAudit:
    track_id: str
    name: str
    kind: str  # "battle" | "ctf" | "soccer"
    is_ctf: bool
    max_players: Optional[int]
    designer: str
    battle_starts: int
    ctf_starts: int
    flags: dict[str, list[float]] = field(default_factory=dict)
    goals: list[dict[str, Any]] = field(default_factory=list)
    ball: Optional[dict[str, Any]] = None
    nav_quads: Optional[int] = None
    music: list[MusicInfo] = field(default_factory=list)
    music_present: dict[str, bool] = field(default_factory=dict)
    port_status: str = "not ported"


def _kind(flags: dict[str, Any]) -> Optional[str]:
    if flags["isSoccer"]:
        return "soccer"
    if flags["isArena"]:
        return "battle"
    if flags["isCtf"]:
        return "ctf"
    return None


def audit_arena(assets_root: Path, track_dir: Path) -> Optional[ArenaAudit]:
    flags = classify_track(track_dir / "track.xml")
    kind = _kind(flags)
    if kind is None:
        return None
    scene = parse_arena_scene(track_dir / "scene.xml")
    nav_path = track_dir / "navmesh.xml"
    nav_quads = len(parse_navmesh(nav_path)["quads"]) if nav_path.is_file() else None
    music_files = flags["music"]
    return ArenaAudit(
        track_id=track_dir.name,
        name=flags["name"],
        kind=kind,
        is_ctf=flags["isCtf"],
        max_players=flags["maxPlayers"],
        designer=flags["designer"],
        battle_starts=len(scene["battleStarts"]),
        ctf_starts=len(scene["ctfStarts"]),
        flags={k: v["pos"] for k, v in scene["flags"].items()},
        goals=scene["goals"],
        ball=scene["ball"],
        nav_quads=nav_quads,
        music=read_music(assets_root, music_files),
        music_present={m: (assets_root / "music" / m).is_file() for m in music_files},
    )


def collect(assets_root: Path) -> list[ArenaAudit]:
    audits: list[ArenaAudit] = []
    for track_dir in sorted((assets_root / "tracks").iterdir()):
        if not (track_dir / "track.xml").is_file() or not (track_dir / "scene.xml").is_file():
            continue
        a = audit_arena(assets_root, track_dir)
        if a is not None:
            audits.append(a)
    return audits


def _ported_ids(repo_root: Path, rel: str) -> set[str]:
    p = repo_root / rel
    if not p.is_file():
        return set()
    return set(re.findall(r'"([a-z0-9_]+)"', p.read_text(encoding="utf-8")))


def apply_port_status(audits: list[ArenaAudit], repo_root: Path) -> None:
    arena = _ported_ids(repo_root, "src/shared/track/arena/ArenaIndex.lua")
    racing = _ported_ids(repo_root, "src/shared/track/TrackIndex.lua")
    for a in audits:
        if a.track_id in arena and a.track_id in racing:
            a.port_status = "arena data emitted; track already ported"
        elif a.track_id in arena:
            a.port_status = "arena data emitted (track meshes not uploaded)"
        elif a.track_id in racing:
            a.port_status = "track ported, no arena data"


def _music_cell(a: ArenaAudit) -> tuple[str, str]:
    if not a.music:
        return "none", "n/a"
    names = ", ".join(f"`{m.file}`" for m in a.music)
    lic: list[str] = []
    for m in a.music:
        if not a.music_present.get(m.file, False):
            lic.append("`.music` missing from checkout")
        elif m.license:
            lic.append(m.license)
        else:
            lic.append("**NOT FOUND in `music/licenses.txt`**")
    return names, "; ".join(lic)


def _ball_cell(b: Optional[dict[str, Any]]) -> str:
    if b is None:
        return "-"
    return (
        f"`{b['shape']}` `{b['model']}` mass {b['mass']:g}, restitution {b['restitution']:g}, "
        f"friction {b['friction']:g}, damping {b['linearDamping']:g}/{b['angularDamping']:g}, "
        f"angular-factor {' '.join(f'{x:g}' for x in b['angularFactor'])}"
    )


def _table(audits: list[ArenaAudit], soccer: bool) -> list[str]:
    if soccer:
        head = (
            "| Track ID | Name | Starts | Goals (first_goal) | Ball / puck | Navmesh quads | Music | Music license | Port status |\n"
            "|---|---|---|---|---|---|---|---|---|"
        )
    else:
        head = (
            "| Track ID | Name | Max players | Battle starts | CTF | Flag bases (red / blue) | Navmesh quads | Music | Music license | Port status |\n"
            "|---|---|---|---|---|---|---|---|---|---|"
        )
    lines = [head]
    for a in audits:
        music, lic = _music_cell(a)
        nav = str(a.nav_quads) if a.nav_quads is not None else "**none upstream**"
        if soccer:
            goals = ", ".join(
                ("first " if g["firstGoal"] else "second ") + f"z={g['p1'][2]:g}" for g in a.goals
            )
            lines.append(
                f"| `{a.track_id}` | {a.name} | {a.battle_starts} | {goals} | {_ball_cell(a.ball)} | {nav} | {music} | {lic} | {a.port_status} |"
            )
        else:
            if a.is_ctf:
                r = a.flags.get("red")
                b = a.flags.get("blue")
                fl = f"({r[0]:g}, {r[1]:g}, {r[2]:g}) / ({b[0]:g}, {b[1]:g}, {b[2]:g})" if r and b else "-"
                ctf = f"yes ({a.ctf_starts} ctf-starts)"
            else:
                fl, ctf = "-", "no"
            maxp = str(a.max_players) if a.max_players is not None else "-"
            lines.append(
                f"| `{a.track_id}` | {a.name} | {maxp} | {a.battle_starts} | {ctf} | {fl} | {nav} | {music} | {lic} | {a.port_status} |"
            )
    return lines


def render_markdown(audits: list[ArenaAudit], revision: str) -> str:
    battle = [a for a in audits if a.kind in ("battle", "ctf")]
    soccer = [a for a in audits if a.kind == "soccer"]
    ctf_n = sum(1 for a in audits if a.is_ctf)
    lines = [
        "<!-- Generated by `python -m tools.stk2rbx.arena_audit`. Do not edit by hand. -->",
        "# STK 1.5 battle arena and soccer field audit",
        "",
        f"Source: `stk-assets` SVN revision **{revision}** (`stk2rbx fetch-meta`, which also pulls `navmesh.xml`). "
        "Included: every `tracks/*` directory whose `track.xml` sets `arena`, `soccer` or `ctf` to `Y`. "
        "Racing tracks are in `docs/track-audit.md`.",
        "",
        "## Summary",
        "",
        f"- {len(battle)} battle / CTF tracks ({ctf_n} support Capture the Flag), {len(soccer)} soccer fields.",
        "- Modes: 3-Strikes Battle and Free For All run on every `arena` track; Capture the Flag needs `ctf=\"Y\"` "
        "(`ctf-start` x16, `red-flag`, `blue-flag`); Soccer needs `soccer=\"Y\"`, two `<goal>` check lines and one "
        "`soccer_ball=\"true\"` movable.",
        "- A track without `navmesh.xml` loads but has no AI karts and no minimap (track.cpp:L654-L660).",
        "",
        "## Battle arenas (3-Strikes, Free For All, Capture the Flag)",
        "",
        *_table(battle, soccer=False),
        "",
        "## Soccer fields",
        "",
        *_table(soccer, soccer=True),
        "",
        "## Notes",
        "",
    ]
    notes: list[str] = []
    for a in audits:
        for m in a.music:
            if not a.music_present.get(m.file, False):
                notes.append(f"- `{a.track_id}`: `{m.file}` is not in the local `music/` checkout; its license cannot be verified here.")
            elif m.license and not re.search(r"\d", m.license):
                notes.append(
                    f"- `{a.track_id}`: `{m.file}` license is `{m.license.strip()}` with no version; "
                    "do not upload it until the grant is pinned down, use a verified fallback."
                )
            elif not m.license:
                fb = UNVERIFIED_MUSIC_FALLBACKS.get(m.file)
                tail = f" Use already-licensed {fb} instead of uploading it." if fb else " Do not upload; pick a verified fallback."
                notes.append(f"- `{a.track_id}`: `{m.file}` has no stanza in `music/licenses.txt`.{tail}")
    for a in soccer:
        if a.ball and a.ball["shape"] == "cylinderY":
            notes.append(
                f"- `{a.track_id}`: hockey puck (`cylinderY`, angular-factor `0 1 0`): it slides, it cannot roll. "
                "Other soccer fields use a `sphere` ball."
            )
    for a in audits:
        if a.nav_quads is None:
            notes.append(f"- `{a.track_id}`: no `navmesh.xml` upstream, so no AI karts and no minimap (STK behaviour).")
    lines.extend(sorted(set(notes)) or ["- none"])
    lines.append("")
    return "\n".join(lines)


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="stk2rbx.arena_audit", description=__doc__.split("\n")[0])
    parser.add_argument("--assets-root", required=True, type=Path)
    parser.add_argument("--repo-root", type=Path, default=Path("."))
    parser.add_argument("--out", type=Path, default=Path("docs/arena-audit.md"))
    parser.add_argument("--revision", default=PINNED_REVISION)
    args = parser.parse_args(argv)
    audits = collect(args.assets_root)
    apply_port_status(audits, args.repo_root)
    args.out.write_text(render_markdown(audits, args.revision), encoding="utf-8", newline="\n")
    print(f"Wrote {args.out} ({len(audits)} tracks)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
