# SPDX-License-Identifier: GPL-3.0-or-later
"""Audit every official STK 1.5 racing track against current engine support.

Reads only XML / license metadata (``stk2rbx fetch-meta``) and writes
``docs/track-audit.md``. Tier rules live in the ``TIER3_MECHANICS`` /
``TIER2_MECHANICS`` tables so they can be unit tested.

Upstream semantics referenced:
  - src/tracks/track.cpp:L1394-L1583 (STK 1.5): <track> static-objects become track collision
  - src/tracks/track_object.cpp:L123-L124, L312-L318 (STK 1.5): interaction defaults to
    "static"; "ghost"/"none" objects get no physics body
  - src/graphics/material.cpp:L100-L205, L370-L390 (STK 1.5): material attributes
"""

from __future__ import annotations

import argparse
import fnmatch
import re
import xml.etree.ElementTree as ET
from collections import Counter
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterable, Optional

from .xml_parser import TrackInfo, parse_track_xml

PINNED_REVISION = "18627"

# Mechanics that need new simulation code before the track can be raced faithfully.
TIER3_MECHANICS: dict[str, str] = {
    "check-sphere": "check-sphere trigger",
}
# Mechanics the simulation reproduces (listed, never tiering): CheckCannon / CannonAnimation and TrackObjectWorld
# (docs/port-map.md). The `library-*` variants are the same objects instanced from a `library/` node
# (`track_scene.resolve_track_objects` expands libraries recursively in upstream load order).
PORTED_MECHANICS: dict[str, str] = {
    "cannon": "cannon (kart launch along a curve)",
    "moving-obstacle": "animated obstacle with collision",
    "movable-physics": "movable rigid-body objects",
    "explode-object": "objects that blow karts up",
    "flatten-object": "objects that flatten karts",
    "library-moving-obstacle": "animated obstacle with collision inside a library node",
    "library-movable-physics": "movable rigid-body objects inside a library node",
    "library-explode-object": "kart-exploding objects inside a library node",
    "library-flatten-object": "kart-flattening objects inside a library node",
}
# Library-node variants of the ported mechanics. The `-disabled` markers count objects whose literal `if="false"`
# keeps them out of the race (track_object.cpp:L141-L148); they are shown next to the total, not as a mechanic.
_LIBRARY_MECHANIC_ALIASES = {
    "moving-obstacle": "library-moving-obstacle",
    "movable-physics": "library-movable-physics",
    "movable-physics-disabled": "library-movable-physics-disabled",
    "explode-object": "library-explode-object",
    "flatten-object": "library-flatten-object",
}
# Needs asset / material / sky / library support, but no new kart simulation.
TIER2_MECHANICS: dict[str, str] = {
    "weather": "weather (rain / snow / lightning)",
    "water-node": "animated <water> mesh",
    "sfx-emitter": "positional sound emitters",
    "billboard": "billboards",
    "spheremap": "sphere-map shader",
    "sky-color-only": "flat sky colour without a sky box",
    "reset-object": "reset-on-touch objects",
    "action-trigger": "action triggers",
    "scripted-events": "scripted events (scripting.as)",
}
# Visual-only effects with an existing divergence precedent (Shifting Sands). Listed, never tiering.
COSMETIC_MECHANICS: dict[str, str] = {
    "particle-emitter": "particle emitters",
    "lightshaft": "light shafts",
    "light": "point lights",
    "animated-texture": "animated textures",
    "decorative-animation": "decorative animations (placed static)",
    "displace": "water displacement shader",
}

SUPPORTED_MATERIAL_FLAGS = (
    "reset",
    "falling-effect",
    "ignore",
    "surface",
    "slowdown",
    "high-adhesion",
    "push",
    "zipper",
    "has-gravity",
)
UNSUPPORTED_MATERIAL_FLAGS = ("jump",)
_HAZARD_WORDS = ("ice", "mud", "lava")


@dataclass
class MusicInfo:
    file: str
    title: str = ""
    composer: str = ""
    license: str = ""


@dataclass
class TrackAudit:
    track_id: str
    name: str
    laps: int
    is_during_day: bool
    music: list[MusicInfo] = field(default_factory=list)
    material_flags: Counter = field(default_factory=Counter)
    hazard_materials: list[str] = field(default_factory=list)
    mechanics: Counter = field(default_factory=Counter)
    libraries: list[str] = field(default_factory=list)
    lod_instances: int = 0
    tier: int = 1
    reasons: list[str] = field(default_factory=list)


def is_racing_track(info: TrackInfo) -> bool:
    """Official standard racing track: not an arena, soccer field, internal map or cutscene."""
    return not (info.is_arena or info.is_soccer or info.is_internal or info.is_cutscene)


def classify(mechanics: Iterable[str]) -> tuple[int, list[str]]:
    """Tier and human-readable reasons from the set of mechanic keys found on a track."""
    found = set(mechanics)
    blockers = [TIER3_MECHANICS[k] for k in TIER3_MECHANICS if k in found]
    if blockers:
        return 3, blockers
    minor = [TIER2_MECHANICS[k] for k in TIER2_MECHANICS if k in found]
    if minor:
        return 2, minor
    return 1, []


def _truthy(value: Optional[str]) -> bool:
    return (value or "").strip().lower() in ("true", "1", "yes", "y")


def scan_materials(path: Path) -> tuple[Counter, list[str], Counter]:
    """Material flags, hazard-named materials and material-driven mechanics from materials.xml."""
    flags: Counter = Counter()
    hazards: list[str] = []
    mechanics: Counter = Counter()
    if not path.is_file():
        return flags, hazards, mechanics
    for mat in ET.parse(path).getroot().iter("material"):
        name = mat.get("name", "")
        if any(re.search(rf"(^|[_\-. ]){w}", name.lower()) for w in _HAZARD_WORDS):
            hazards.append(name)
        for attr in ("reset", "falling-effect", "ignore", "surface", "high-adhesion", "jump"):
            if _truthy(mat.get(attr)):
                flags[attr] += 1
        if _truthy(mat.get("has-gravity")):
            flags["has-gravity"] += 1
            mechanics["has-gravity"] += 1
        if float(mat.get("max-speed", "1") or 1) < 1.0:
            flags["slowdown"] += 1
        reaction = (mat.get("collision-reaction") or "").strip().lower()
        if reaction == "push":
            flags["push"] += 1
        elif reaction == "reset" or _truthy(mat.get("crash-reset")):
            flags["reset"] += 1
        if mat.find("zipper") is not None:
            flags["zipper"] += 1
            mechanics["zipper"] += 1
        shader = (mat.get("shader") or "").strip().lower()
        if shader == "spheremap" and not _truthy(mat.get("ignore")):
            mechanics["spheremap"] += 1
        elif shader == "displace":
            mechanics["displace"] += 1
    return flags, hazards, mechanics


def _object_mechanics(elem: ET.Element) -> list[str]:
    """Mechanics one scene element contributes."""
    tag = elem.tag
    if tag == "particle-emitter":
        return ["particle-emitter"]
    if tag in ("light", "lightshaft", "weather", "cannon", "check-sphere", "animated-texture", "billboard"):
        return [tag]
    if tag == "water":
        return ["water-node"]
    if tag not in ("object", "static-object"):
        return []
    found: list[str] = []
    obj_type = (elem.get("type") or "").strip()
    interaction = (elem.get("interaction") or "static").strip().lower()
    if obj_type == "sfx-emitter":
        return ["sfx-emitter"]
    if obj_type == "billboard":
        return ["billboard"]
    if obj_type == "action-trigger":
        return ["action-trigger"]
    # lod_distance entries are model definitions inside <lod>, not placed objects.
    if elem.get("lod_distance") is not None:
        return []
    if obj_type == "movable" or interaction in ("move", "movable"):
        found.append("movable-physics")
        if (elem.get("if") or "").strip().lower() == "false":
            found.append("movable-physics-disabled")
    if interaction == "explode":
        found.append("explode-object")
    elif interaction == "flatten":
        found.append("flatten-object")
    elif interaction == "reset":
        found.append("reset-object")
    if elem.find("curve") is not None:
        if interaction in ("ghost", "none"):
            found.append("decorative-animation")
        else:
            found.append("moving-obstacle")
    elif obj_type == "animation" and interaction in ("ghost", "none"):
        found.append("decorative-animation")
    return found


def scan_scene(path: Path) -> tuple[Counter, list[str], int, bool, bool]:
    """(mechanics, library names, LOD instance count, has sky box, has sky colour) of one XML scene."""
    mechanics: Counter = Counter()
    libraries: list[str] = []
    lod_instances = 0
    root = ET.parse(path).getroot()
    for elem in root.iter():
        if elem.tag == "library" and elem.get("name"):
            libraries.append(elem.get("name", ""))
        if _truthy(elem.get("lod_instance")):
            lod_instances += 1
        mechanics.update(_object_mechanics(elem))
    return mechanics, libraries, lod_instances, root.find("sky-box") is not None, root.find("sky-color") is not None


def parse_license_stanzas(path: Path) -> list[tuple[list[str], str]]:
    """Debian copyright-format stanzas as (file patterns, license) pairs."""
    stanzas: list[tuple[list[str], str]] = []
    if not path.is_file():
        return stanzas
    text = path.read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n")
    for block in re.split(r"\n\s*\n", text):
        patterns: list[str] = []
        license_name = ""
        key = ""
        for line in block.split("\n"):
            match = re.match(r"([A-Za-z-]+):\s*(.*)", line)
            if match:
                key = match.group(1).lower()
                value = match.group(2).strip()
                if key == "files":
                    patterns.extend(value.split())
                elif key == "license":
                    license_name = value
            elif key == "files" and line[:1].isspace():
                patterns.extend(line.split())
        if patterns:
            stanzas.append((patterns, license_name))
    return stanzas


def license_for(stanzas: list[tuple[list[str], str]], file_name: str) -> str:
    # Later stanzas override earlier ones (Debian copyright format).
    found = ""
    for patterns, license_name in stanzas:
        if any(fnmatch.fnmatchcase(file_name, p) for p in patterns):
            found = license_name
    if found:
        return found
    # Many track stanzas list extension-less stems ("grass grassroad"); match them case-insensitively.
    stem = Path(file_name).stem.lower()
    for patterns, license_name in stanzas:
        if any("." not in pattern and "*" not in pattern and pattern.lower() == stem for pattern in patterns):
            found = f"{license_name} (stem match)"
    if found:
        return found
    # Upstream sometimes spells a file differently in the stanza; report that rather than hide it.
    for patterns, license_name in stanzas:
        for pattern in patterns:
            if pattern.lower() == file_name.lower():
                return f"{license_name} (listed as {pattern})"
    return ""


def read_music(assets_root: Path, music_files: list[str]) -> list[MusicInfo]:
    music_dir = assets_root / "music"
    stanzas = parse_license_stanzas(music_dir / "licenses.txt")
    result: list[MusicInfo] = []
    for name in music_files:
        info = MusicInfo(file=name)
        desc = music_dir / name
        if desc.is_file():
            root = ET.parse(desc).getroot()
            info.title = root.get("title", "")
            info.composer = root.get("composer", "")
            info.license = license_for(stanzas, root.get("file", ""))
        result.append(info)
    return result


def audit_track(assets_root: Path, track_dir: Path) -> TrackAudit:
    info = parse_track_xml(track_dir / "track.xml")
    audit = TrackAudit(
        track_id=track_dir.name,
        name=info.name,
        laps=info.default_laps,
        is_during_day=info.is_during_day,
        music=read_music(assets_root, info.music),
    )
    flags, hazards, mechanics = scan_materials(track_dir / "materials.xml")
    scene_mech, libs, lod_count, has_box, has_color = scan_scene(track_dir / "scene.xml")
    mechanics.update(scene_mech)
    if has_color and not has_box:
        mechanics["sky-color-only"] += 1

    pending = list(libs)
    seen: set[str] = set()
    while pending:
        lib = pending.pop()
        if lib in seen:
            continue
        seen.add(lib)
        lib_dir = assets_root / "library" / lib
        if not (lib_dir / "node.xml").is_file():
            lib_dir = track_dir / lib  # track-local library folder
        if not (lib_dir / "node.xml").is_file():
            continue
        lib_mech, nested, nested_lod, _, _ = scan_scene(lib_dir / "node.xml")
        lib_flags, lib_hazards, lib_mat_mech = scan_materials(lib_dir / "materials.xml")
        # A library is instanced once per <library> node; count its contents per instance.
        times = max(1, libs.count(lib))
        for _ in range(times):
            for key, count in lib_mech.items():
                mechanics[_LIBRARY_MECHANIC_ALIASES.get(key, key)] += count
        mechanics.update(lib_mat_mech)
        flags.update(lib_flags)
        hazards.extend(lib_hazards)
        lod_count += nested_lod * times
        pending.extend(nested)

    script = track_dir / "scripting.as"
    if script.is_file():
        funcs = re.findall(
            r"^\s*(?:void|bool|int|float|string)\s+(\w+)\s*\(", script.read_text(encoding="utf-8"), re.M
        )
        # is*() functions only decide object visibility (reverse signs, game mode).
        if any(not f.startswith("is") for f in funcs):
            mechanics["scripted-events"] += 1

    audit.material_flags = flags
    audit.hazard_materials = sorted(set(hazards))
    audit.mechanics = mechanics
    audit.libraries = sorted(seen)
    audit.lod_instances = lod_count
    audit.tier, audit.reasons = classify(mechanics)
    return audit


def audit_all(assets_root: Path) -> list[TrackAudit]:
    results: list[TrackAudit] = []
    for track_dir in sorted((assets_root / "tracks").iterdir()):
        if not (track_dir / "track.xml").is_file():
            continue
        if is_racing_track(parse_track_xml(track_dir / "track.xml")):
            results.append(audit_track(assets_root, track_dir))
    return results


def cross_check(assets_root: Path, installed_data: Path, audits: list[TrackAudit]) -> list[str]:
    """Differences between the SVN metadata and an installed STK 1.5 data directory."""
    problems: list[str] = []
    installed: dict[str, TrackInfo] = {}
    for track_dir in sorted((installed_data / "tracks").iterdir()):
        if (track_dir / "track.xml").is_file():
            info = parse_track_xml(track_dir / "track.xml")
            if is_racing_track(info):
                installed[track_dir.name] = info
    svn_ids = {a.track_id for a in audits}
    for track_id in sorted(svn_ids ^ set(installed)):
        problems.append(f"{track_id}: present only in {'SVN' if track_id in svn_ids else 'installed data'}")
    for a in audits:
        other = installed.get(a.track_id)
        if other is None:
            continue
        if other.default_laps != a.laps:
            problems.append(f"{a.track_id}: laps SVN {a.laps} vs installed {other.default_laps}")
        if other.music != [m.file for m in a.music]:
            problems.append(f"{a.track_id}: music SVN {[m.file for m in a.music]} vs installed {other.music}")
        for xml_name in ("scene.xml", "materials.xml"):
            mine = assets_root / "tracks" / a.track_id / xml_name
            theirs = installed_data / "tracks" / a.track_id / xml_name
            if mine.is_file() and theirs.is_file():
                if mine.read_bytes().replace(b"\r\n", b"\n") != theirs.read_bytes().replace(b"\r\n", b"\n"):
                    problems.append(f"{a.track_id}: {xml_name} differs from the installed copy")
    return problems


def _cell(text: str) -> str:
    return text.replace("|", "\\|") or "—"


def _flag_cells(audit: TrackAudit) -> tuple[str, str]:
    unsupported = [f"{k}×{audit.material_flags[k]}" for k in UNSUPPORTED_MATERIAL_FLAGS if audit.material_flags[k]]
    handled = [f"{k}×{audit.material_flags[k]}" for k in SUPPORTED_MATERIAL_FLAGS if audit.material_flags[k]]
    if audit.hazard_materials:
        handled.append("named: " + ", ".join(audit.hazard_materials))
    return ", ".join(unsupported), ", ".join(handled)


def _mechanic_cell(audit: TrackAudit, table: dict[str, str]) -> str:
    cells = []
    for key in table:
        count = audit.mechanics[key]
        if not count:
            continue
        text = f"{key}×{count}"
        hidden = audit.mechanics[f"{key}-disabled"]
        if hidden:
            text += f" ({hidden} disabled by `if=false`)"
        cells.append(text)
    return ", ".join(cells)


_FITCH_BARREL_NOTE = (
    "Every `stklib_fitchBarrel_a` debris part is `if=\"false\"` (`library/stklib_fitchBarrel_a/node.xml:L4-L17`) and "
    "could only be enabled by the barrel's `on-kart-collision=\"onFitchBarrelCollision\"` callback; no script in "
    "`stk-assets` or `stk-code` at rev 18627 defines that function, so upstream never shows the debris and the "
    "converter keeps `ifCond=\"false\"`. The live library movables are the `stklib_aztekVase_a` instances."
)

_PORTED_NOTE = "**Ported** (`convert-track`, `TrackIndex`, menu catalog, music uploaded or fallback). "

# Facts a reader needs that the counts alone do not show. Keep each one checkable upstream.
TRACK_NOTES: dict[str, str] = {
    "candela_city": _PORTED_NOTE + "Its 2 library moving obstacles are the kinematic `Circle` flame box of "
    "`gfx_fireworkTubeBlueSparks_a` (`library/gfx_fireworkTubeBlueSparks_a/node.xml:L12-L42`: default `static` "
    "interaction, Loc/Scale curves), ported as library movers. Upstream moves only the body's position and rotation "
    "(`track_object.cpp:L592-L626`), so the hitbox size stays constant while the visual scale animates.",
    "cocoa_temple": _PORTED_NOTE + _FITCH_BARREL_NOTE,
    "cornfield_crossing": _PORTED_NOTE + _FITCH_BARREL_NOTE + " No library movable is live on this track.",
    "gran_paradiso_island": _PORTED_NOTE + _FITCH_BARREL_NOTE,
}

# Tracks whose music has no license stanza: an already-uploaded track with a verified per-file grant
# (`assets/CREDITS.md`, `src/shared/audio/MusicCatalog.lua`) to use instead of uploading the unverified audio.
UNVERIFIED_MUSIC_FALLBACKS: dict[str, str] = {
    "theGreatFair.music": "`SkyVibe-HighFrequency` (Speedsound, CC-BY-SA 3.0, `music/licenses.txt:L86-L88`)",
    "cocoa_river.music": "`hacienda` (Claude Werner, CC-BY-SA 3.0, `music/licenses.txt` hacienda.ogg stanza)",
}


def _notes(audits: list[TrackAudit]) -> list[str]:
    notes = [f"- `{a.track_id}`: {TRACK_NOTES[a.track_id]}" for a in audits if a.track_id in TRACK_NOTES]
    for a in audits:
        for m in a.music:
            if not m.license:
                fallback = UNVERIFIED_MUSIC_FALLBACKS.get(m.file)
                notes.append(
                    f"- `{a.track_id}`: no license stanza for `{m.file}`'s audio in `music/licenses.txt` (only the "
                    "`*.music` description files are covered, as `NA`), none in the root `licenses.txt`, and the "
                    "track's own `licenses.txt` wildcard (`Files: *`, Jean-Manuel Clémençon) is scoped to the track "
                    "directory, not `music/`. Do not upload it until a grant is found."
                    + (f" Use {fallback} instead." if fallback else "")
                )
    return notes


def render_markdown(audits: list[TrackAudit], revision: str, problems: Optional[list[str]]) -> str:
    tiers = Counter(a.tier for a in audits)
    lines = [
        "<!-- Generated by `python -m tools.stk2rbx.track_audit`. Do not edit by hand. -->",
        "# STK 1.5 racing track audit",
        "",
        f"Source: `stk-assets` SVN revision **{revision}** (`stk2rbx fetch-meta`). Included: every "
        "`tracks/*` directory whose `track.xml` is not `arena`, `soccer`, `internal` or `cutscene`.",
        "",
        f"**{len(audits)} tracks** — Tier 1: {tiers[1]}, Tier 2: {tiers[2]}, Tier 3: {tiers[3]}.",
        "",
        "- **Tier 1:** drop-in ready with the current engine and converter.",
        "- **Tier 2:** needs minor material, sky or library/asset support.",
        "- **Tier 3:** needs new simulation mechanics.",
        "",
        "Cannons, IPO-animated obstacles, movable physics objects and explode / flatten objects placed by "
        "the track's own `scene.xml` or by `library/` nodes (expanded recursively, in upstream load order) are "
        "ported (`CheckCannon`, `CannonAnimation`, `TrackObjectWorld`) and listed under *Ported scene mechanics* "
        "(`library-*` for the library variants).",
        "",
        "Visual-only effects (particles, light shafts, point lights, animated textures, ghost "
        "animations, water displacement) never raise a tier: they are omitted or placed static, as "
        "already logged for Shifting Sands in `divergences.md`.",
        "",
        "## Summary",
        "",
        "| Track ID | Display name | Laps | Time | Music | Music license | Tier |",
        "|---|---|---:|---|---|---|---:|",
    ]
    for a in audits:
        music = "; ".join(f"`{m.file}` “{m.title}” ({m.composer})" for m in a.music)
        license_text = "; ".join(m.license or "NOT FOUND" for m in a.music)
        day = "day" if a.is_during_day else "night"
        lines.append(
            f"| `{a.track_id}` | {_cell(a.name)} | {a.laps} | {day} | {_cell(music)} | "
            f"{_cell(license_text)} | {a.tier} |"
        )
    lines += [
        "",
        "## Material flags and scene mechanics",
        "",
        "Counts include referenced `library/` nodes (once per instance).",
        "",
        "| Track ID | Tier | Unsupported material flags | Handled material flags | Ported scene mechanics | "
        "Tier 3 mechanics | Tier 2 mechanics | Cosmetic only |",
        "|---|---:|---|---|---|---|---|---|",
    ]
    for a in audits:
        unsupported, handled = _flag_cells(a)
        lines.append(
            f"| `{a.track_id}` | {a.tier} | {_cell(unsupported)} | {_cell(handled)} | "
            f"{_cell(_mechanic_cell(a, PORTED_MECHANICS))} | "
            f"{_cell(_mechanic_cell(a, TIER3_MECHANICS))} | {_cell(_mechanic_cell(a, TIER2_MECHANICS))} | "
            f"{_cell(_mechanic_cell(a, COSMETIC_MECHANICS))} |"
        )
    lines += [
        "",
        "## Library dependencies",
        "",
        "| Track ID | LOD instances | Libraries | `library/` directories |",
        "|---|---:|---:|---|",
    ]
    for a in audits:
        libs = ", ".join(f"`{n}`" for n in a.libraries)
        lines.append(f"| `{a.track_id}` | {a.lod_instances} | {len(a.libraries)} | {_cell(libs)} |")
    notes = _notes(audits)
    if notes:
        lines += ["", "## Notes", ""] + notes
    if problems is not None:
        lines += ["", "## Cross-check against installed STK 1.5 data", ""]
        lines += [f"- {p}" for p in problems] if problems else ["No differences in track set, laps, music or XML."]
    return "\n".join(lines) + "\n"


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="stk2rbx.track_audit", description=__doc__.split("\n")[0])
    parser.add_argument("--assets-root", required=True, type=Path)
    parser.add_argument("--out", type=Path, default=Path("docs/track-audit.md"))
    parser.add_argument("--installed-data", type=Path, default=None, help="Installed STK 1.5 data/ to cross-check")
    parser.add_argument("--revision", default=PINNED_REVISION)
    args = parser.parse_args(argv)

    audits = audit_all(args.assets_root)
    problems = cross_check(args.assets_root, args.installed_data, audits) if args.installed_data else None
    args.out.write_text(render_markdown(audits, args.revision, problems), encoding="utf-8", newline="\n")
    for a in audits:
        print(f"{a.track_id:22s} tier {a.tier}  {', '.join(a.reasons)}")
    print(f"{len(audits)} racing tracks -> {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
