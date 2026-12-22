# SPDX-License-Identifier: GPL-3.0-or-later
"""Emit ``src/shared/track/arena/<Module>ArenaData.lua`` + ``ArenaIndex.lua`` for arena / soccer / CTF tracks.

This is separate from ``emit_track_data_lua`` on purpose: arena data never rewrites a racing track's
committed ``<Id>Data.lua`` (olivermath keeps its file and only gains an ``OlivermathArenaData``).
(STK 1.5 rev 18627; sources cited in ``arena_scene.py`` and ``navmesh.py``.)
"""

from __future__ import annotations

import json
import math
from pathlib import Path
from typing import Any, Callable, Optional

from .arena_scene import Bbox, classify_track, parse_arena_scene
from .navmesh import navmesh_to_rbx, parse_navmesh
from .track_emit import track_module_name

REVISION = "18627"
ARENA_DIR = Path("src") / "shared" / "track" / "arena"


def arena_kind(flags: dict[str, Any]) -> Optional[str]:
    """``soccer`` / ``battle`` / ``ctf`` (CTF-only track) / None for a racing track."""
    if flags["isSoccer"]:
        return "soccer"
    if flags["isArena"]:
        return "battle"
    if flags["isCtf"]:
        return "ctf"
    return None


def _spm_bbox_loader(track_dir: Path) -> Callable[[str], Bbox]:
    from .mesh_inspect import audit_mesh

    def load(model: str) -> Bbox:
        path = track_dir / model
        if not path.is_file():
            raise FileNotFoundError(f"soccer ball mesh {model} not found in {track_dir} (run `stk2rbx fetch`)")
        audit = audit_mesh(path)
        return (audit.bbox_min_m, audit.bbox_max_m)

    return load


def _minimap_bounds(data: dict[str, Any]) -> dict[str, float]:
    xs: list[float] = []
    zs: list[float] = []
    nav = data.get("navmesh")
    if nav:
        for v in nav["vertices"]:
            xs.append(v[0])
            zs.append(v[2])
    else:
        for key in ("battleStarts", "ctfStarts"):
            for s in data[key]:
                xs.append(s["pos"][0])
                zs.append(s["pos"][2])
        for f in data["flags"].values():
            xs.append(f["pos"][0])
            zs.append(f["pos"][2])
    if not xs:
        return {"minX": -50.0, "maxX": 50.0, "minZ": -50.0, "maxZ": 50.0}
    return {
        "minX": round(min(xs), 3),
        "maxX": round(max(xs), 3),
        "minZ": round(min(zs), 3),
        "maxZ": round(max(zs), 3),
    }


def ball_visual(track_id: str, ball: dict[str, Any], repo_root: Path) -> Optional[dict[str, Any]]:
    """The uploaded mesh and texture of a ball whose look is its own: ``glow`` set, or a texture other than the shared
    ``soccer_ball.png`` (xr_soccer: ``ball.png`` on its own ``soccer_ball.spm``). None for a puck or a stock ball."""
    if ball["shape"] != "sphere":
        return None
    manifest_path = repo_root / "assets" / "tracks" / track_id / "roblox_assets.json"
    if not manifest_path.is_file():
        return None
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    for name, sub in manifest.get("submeshes", {}).items():
        if not name.startswith("AuxSoccerBall_"):
            continue
        texture = sub.get("texture", "")
        if "glow" not in ball and texture == "soccer_ball.png":
            return None
        tex_id = manifest.get("textures", {}).get(texture)
        mesh_id = sub.get("meshId")
        size = sub.get("meshSize")
        if not (tex_id and mesh_id and size):
            return None
        return {"meshId": mesh_id, "textureId": tex_id, "meshSize": [round(float(v), 6) for v in size]}
    return None


def build_arena_data(track_id: str, assets_root: Path, repo_root: Optional[Path] = None) -> dict[str, Any]:
    track_dir = assets_root / "tracks" / track_id
    flags = classify_track(track_dir / "track.xml")
    kind = arena_kind(flags)
    if kind is None:
        raise ValueError(f"{track_id} is not an arena, soccer or CTF track")
    scene = parse_arena_scene(track_dir / "scene.xml", _spm_bbox_loader(track_dir))
    nav_path = track_dir / "navmesh.xml"
    navmesh = navmesh_to_rbx(parse_navmesh(nav_path)) if nav_path.is_file() else None
    if kind == "soccer":
        if scene["ball"] is None:
            raise ValueError(f"{track_id}: soccer track without a soccer_ball object (soccer_world.cpp:L305 is fatal)")
        if len(scene["goals"]) != 2:
            raise ValueError(f"{track_id}: soccer track needs exactly 2 goal lines, found {len(scene['goals'])}")
        if sum(1 for g in scene["goals"] if g["firstGoal"]) != 1:
            raise ValueError(f"{track_id}: exactly one goal must carry first_goal")
    if flags["isCtf"]:
        # STK eligibility is the ctf flag alone; a flag node the scene does not have stays at the identity transform
        # (track.cpp:L187-L188, L2002-L2017).
        for color in ("red", "blue"):
            scene["flags"].setdefault(color, {"pos": [0.0, 0.0, 0.0], "yawRad": 0.0})
    data: dict[str, Any] = {
        "trackId": track_id,
        "name": flags["name"],
        "kind": kind,
        "isCtf": flags["isCtf"],
        "maxPlayers": flags["maxPlayers"],
        **scene,
        "navmesh": navmesh,
    }
    data["minimapBounds"] = _minimap_bounds(data)
    if repo_root is not None and data.get("ball") is not None:
        visual = ball_visual(track_id, data["ball"], repo_root)
        if visual is not None:
            data["ball"]["visual"] = visual
    return data


# --- Luau serialisation ------------------------------------------------------------------------------


def _num(v: float) -> str:
    if isinstance(v, bool):
        raise TypeError("bool is not a number")
    if isinstance(v, int):
        return str(v)
    if math.isfinite(v) and v == int(v) and abs(v) < 1e12:
        return str(int(v))
    return repr(round(v, 6))


def _is_flat_numbers(v: Any) -> bool:
    return isinstance(v, (list, tuple)) and all(isinstance(x, (int, float)) and not isinstance(x, bool) for x in v)


def _lua(v: Any, indent: int) -> str:
    pad = "\t" * indent
    inner = "\t" * (indent + 1)
    if v is None:
        return "nil"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return _num(v)
    if isinstance(v, str):
        return '"' + v.replace("\\", "\\\\").replace('"', '\\"') + '"'
    if isinstance(v, (list, tuple)):
        if not v:
            return "{}"
        if _is_flat_numbers(v):
            return "{ " + ", ".join(_num(x) for x in v) + " }"
        lines = [f"{inner}{_lua(x, indent + 1)}," for x in v]
        return "{\n" + "\n".join(lines) + f"\n{pad}}}"
    if isinstance(v, dict):
        items = [(k, x) for k, x in v.items() if x is not None]
        if not items:
            return "{}"
        lines = [f"{inner}{k} = {_lua(x, indent + 1)}," for k, x in items]
        return "{\n" + "\n".join(lines) + f"\n{pad}}}"
    raise TypeError(f"cannot serialise {type(v)}")


def arena_module_name(track_id: str) -> str:
    return track_module_name(track_id) + "ArenaData"


def emit_arena_lua(data: dict[str, Any], out_lua: Path, revision: str = REVISION) -> None:
    body = _lua(data, 0)
    text = (
        "--!strict\n"
        f"-- {ARENA_DIR.as_posix()}/{out_lua.name}\n"
        "-- SPDX-License-Identifier: GPL-3.0-or-later\n"
        f"-- AUTO-GENERATED by tools/stk2rbx/arena_emit_data.py from STK 1.5 rev {revision} "
        f"tracks/{data['trackId']}/{{scene,track,navmesh}}.xml. Do not edit by hand.\n"
        "-- Coordinates are Roblox studs (S = diag(1, 1, -1) applied); yawRad is the STK heading in radians.\n"
        "\n"
        'local ArenaTypes = require("../ArenaTypes")\n'
        "\n"
        f"local data: ArenaTypes.ArenaData = {body}\n"
        "\n"
        "return table.freeze(data)\n"
    )
    out_lua.parent.mkdir(parents=True, exist_ok=True)
    out_lua.write_text(text, encoding="utf-8", newline="\n")


def emit_arena_index(track_ids: list[str], out_lua: Path) -> None:
    ids = sorted(track_ids)
    requires = "\n".join(f'\t{tid} = require("./{arena_module_name(tid)}"),' for tid in ids)
    order = "\n".join(f'\t\t"{tid}",' for tid in ids)
    text = (
        "--!strict\n"
        f"-- {ARENA_DIR.as_posix()}/ArenaIndex.lua\n"
        "-- SPDX-License-Identifier: GPL-3.0-or-later\n"
        "-- AUTO-GENERATED by tools/stk2rbx/arena_emit_data.py: arena, soccer and CTF track data.\n"
        "\n"
        "local data: { [string]: any } = {\n"
        f"{requires}\n"
        "}\n"
        "\n"
        "return table.freeze({\n"
        "\torder = table.freeze({\n"
        f"{order}\n"
        "\t}),\n"
        "\tdata = data,\n"
        "})\n"
    )
    out_lua.parent.mkdir(parents=True, exist_ok=True)
    out_lua.write_text(text, encoding="utf-8", newline="\n")


def existing_arena_ids(repo_root: Path) -> list[str]:
    """Track ids that already have a generated ``*ArenaData.lua`` (read back from ArenaIndex)."""
    out: list[str] = []
    d = repo_root / ARENA_DIR
    if not d.is_dir():
        return out
    for p in d.glob("*ArenaData.lua"):
        for line in p.read_text(encoding="utf-8").splitlines():
            if line.startswith("\ttrackId = "):
                out.append(line.split('"')[1])
                break
    return out


def run_emit_arena(track_id: str, repo_root: Path, assets_root: Path) -> dict[str, Any]:
    data = build_arena_data(track_id, assets_root, repo_root)
    out = repo_root / ARENA_DIR / f"{arena_module_name(track_id)}.lua"
    emit_arena_lua(data, out)
    ids = sorted(set(existing_arena_ids(repo_root)) | {track_id})
    emit_arena_index(ids, repo_root / ARENA_DIR / "ArenaIndex.lua")
    nav = data["navmesh"]
    return {
        "trackId": track_id,
        "kind": data["kind"],
        "battleStarts": len(data["battleStarts"]),
        "ctfStarts": len(data["ctfStarts"]),
        "goals": len(data["goals"]),
        "navQuads": len(nav["quads"]) if nav else 0,
        "file": str(out),
    }
