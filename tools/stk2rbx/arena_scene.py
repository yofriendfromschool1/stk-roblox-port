# SPDX-License-Identifier: GPL-3.0-or-later
"""Arena / soccer scene extraction: battle + CTF starts, flag bases, goal lines, soccer ball / puck.

ported from src/tracks/track.cpp:L2419-L2550 (start / ctf-start / red-flag / blue-flag),
src/tracks/check_goal.cpp (goal ``p1`` / ``p2`` / ``first_goal``) and
src/physics/physical_object.cpp:L72-L130 + L300-L362 (movable attributes, shape sizing)
(STK 1.5 rev 18627).

Every position goes through ``stk_to_rbx_pos`` (``S = diag(1, 1, -1)``). STK headings are kept as
``yawRad = radians(h)`` (same convention as ``startTransforms``: ``atan2(fwd.x, fwd.z)`` in the STK
frame, converted at runtime).
"""

from __future__ import annotations

import math
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Callable, Optional

from .coords import stk_to_rbx_pos
from .xml_parser import parse_track_xml

Bbox = tuple[tuple[float, float, float], tuple[float, float, float]]

# physical_object.cpp:L116-L130 (Settings::init defaults)
BALL_DEFAULTS = {
    "friction": 0.5,
    "restitution": 0.0,
    "linearDamping": 0.0,
    "angularDamping": 0.5,
    "mass": 0.0,
}

SUPPORTED_BALL_SHAPES = ("sphere", "cylinderY")


def _bool(raw: Optional[str], default: bool = False) -> bool:
    if raw is None:
        return default
    return raw.strip().lower() in ("y", "yes", "true", "1")


def _floats(raw: Optional[str], n: int, default: float) -> list[float]:
    if raw is None:
        return [default] * n
    parts = [float(p) for p in raw.replace(",", " ").split()]
    if len(parts) != n:
        raise ValueError(f"expected {n} numbers, got {raw!r}")
    return parts


def _xyz(el: ET.Element) -> tuple[float, float, float]:
    if "xyz" in el.attrib:
        x, y, z = _floats(el.get("xyz"), 3, 0.0)
        return (x, y, z)
    return (float(el.get("x", "0")), float(el.get("y", "0")), float(el.get("z", "0")))


def _placement(el: ET.Element) -> dict[str, Any]:
    x, y, z = _xyz(el)
    h = float(el.get("h", "0"))
    return {"pos": stk_to_rbx_pos(x, y, z), "yawRad": round(math.radians(h), 6)}


def classify_track(track_xml: Path) -> dict[str, Any]:
    """Flags + counts from ``track.xml`` (is_arena / is_soccer / is_ctf; ``max-arena-players``)."""
    info = parse_track_xml(track_xml)
    root = ET.parse(track_xml).getroot()
    max_players = root.get("max-arena-players")
    return {
        "name": info.name,
        "isArena": info.is_arena,
        "isSoccer": info.is_soccer,
        "isCtf": info.is_ctf,
        "maxPlayers": int(max_players) if max_players else (8 if info.is_soccer else None),
        "music": list(info.music),
        "designer": info.designer,
    }


def ball_geometry(
    shape: str, scale: tuple[float, float, float], bbox: Bbox, radius_attr: float, height_attr: float
) -> dict[str, Any]:
    """Collision geometry for a soccer ball (physical_object.cpp:L300-L362).

    ``extend`` is the model AABB size times the object scale. A sphere's radius is half the largest
    extent. A ``cylinderY`` is ``btCylinderShape(0.5 * extend)`` with ``extend.y = height`` when given;
    STK's ``m_radius`` (used only by the soccer AI, soccer_world.cpp:L309-L315) is
    ``0.5 * length_2d(extend)`` for it.
    """
    lo, hi = bbox
    ext = [abs(hi[i] - lo[i]) * scale[i] for i in range(3)]
    center = [0.5 * (hi[i] + lo[i]) * scale[i] for i in range(3)]
    if shape == "sphere":
        radius = radius_attr if radius_attr >= 0 else 0.5 * max(ext)
        half = [radius, radius, radius]
        stk_radius = radius
    elif shape == "cylinderY":
        if height_attr > 0:
            ext[1] = height_attr
        half = [0.5 * ext[0], 0.5 * ext[1], 0.5 * ext[2]]
        stk_radius = radius_attr if radius_attr >= 0 else 0.5 * math.hypot(ext[0], ext[2])
    else:
        raise ValueError(f"unsupported soccer ball shape {shape!r} (supported: {SUPPORTED_BALL_SHAPES})")
    # physical_object.cpp:L300: m_graphical_offset = -0.5 * (max + min): where the visual mesh sits
    # relative to the physics body centre.
    return {
        "halfExtentsM": [round(h, 6) for h in half],
        "stkRadiusM": round(stk_radius, 6),
        "meshOffsetM": stk_to_rbx_pos(-center[0], -center[1], -center[2]),
    }


def parse_ball(
    el: ET.Element, mesh_bbox: Optional[Callable[[str], Bbox]] = None
) -> dict[str, Any]:
    """One ``soccer_ball="true"`` movable (track_object.cpp:L134)."""
    shape = el.get("shape", "")
    if shape in ("cylinder", "cylinderY"):
        shape = "cylinderY"
    if shape not in SUPPORTED_BALL_SHAPES:
        raise ValueError(f"unsupported soccer ball shape {el.get('shape')!r}")
    scale = tuple(_floats(el.get("scale"), 3, 1.0))
    model = el.get("model", "")
    ball: dict[str, Any] = {
        "id": el.get("id", ""),
        "shape": shape,
        "model": model,
        "mass": float(el.get("mass", BALL_DEFAULTS["mass"])),
        "friction": float(el.get("friction", BALL_DEFAULTS["friction"])),
        "restitution": float(el.get("restitution", BALL_DEFAULTS["restitution"])),
        "linearDamping": float(el.get("linear-damping", BALL_DEFAULTS["linearDamping"])),
        "angularDamping": float(el.get("angular-damping", BALL_DEFAULTS["angularDamping"])),
        "linearFactor": _floats(el.get("linear-factor"), 3, 1.0),
        "angularFactor": _floats(el.get("angular-factor"), 3, 1.0),
        "pos": stk_to_rbx_pos(*_xyz(el)),
    }
    # track_object.cpp: ``glow="r g b"`` (0-255) makes the object emit that colour (xr_soccer's green ball).
    if el.get("glow"):
        ball["glow"] = [int(round(c)) for c in _floats(el.get("glow"), 3, 0.0)]
    if mesh_bbox is not None and model:
        ball.update(
            ball_geometry(
                shape,
                scale,  # type: ignore[arg-type]
                mesh_bbox(model),
                float(el.get("radius", "-1")),
                float(el.get("height", "-1")),
            )
        )
    return ball


def parse_goals(root: ET.Element) -> list[dict[str, Any]]:
    """``<checks><goal p1 p2 first_goal/>`` (check_goal.cpp, check_manager.cpp:L57-L59)."""
    goals: list[dict[str, Any]] = []
    for checks in root.findall("checks"):
        for g in checks.findall("goal"):
            p1 = _floats(g.get("p1"), 3, 0.0)
            p2 = _floats(g.get("p2"), 3, 0.0)
            goals.append(
                {
                    "p1": stk_to_rbx_pos(*p1),
                    "p2": stk_to_rbx_pos(*p2),
                    "firstGoal": _bool(g.get("first_goal")),
                }
            )
    return goals


def parse_arena_scene(
    scene_path: Path, mesh_bbox: Optional[Callable[[str], Bbox]] = None
) -> dict[str, Any]:
    """Extract everything arena / soccer modes need from ``scene.xml`` (document order kept)."""
    root = ET.parse(scene_path).getroot()
    battle_starts = [_placement(e) for e in root.findall("start")]
    ctf_starts = [_placement(e) for e in root.findall("ctf-start")]
    flags: dict[str, Any] = {}
    for color in ("red", "blue"):
        el = root.find(f"{color}-flag")
        if el is not None:
            flags[color] = _placement(el)

    balls = [
        parse_ball(o, mesh_bbox)
        for o in root.iter("object")
        if _bool(o.get("soccer_ball")) and o.get("type") == "movable"
    ]
    if len(balls) > 1:
        # soccer_world.cpp:L291-L304 handles one ball only (first in document order).
        balls = balls[:1]

    items: list[dict[str, Any]] = []
    item_tags = {"item": "item", "banana": "banana", "small-nitro": "small-nitro", "big-nitro": "big-nitro"}
    for el in root:
        item_type = item_tags.get(el.tag)
        if item_type is None:
            continue
        x, y, z = _xyz(el)
        items.append(
            {
                "itemType": item_type,
                "pos": stk_to_rbx_pos(x, y, z),
                # track.cpp:L2755-L2790: an item with ctf="true" exists only in CTF mode.
                "ctfOnly": _bool(el.get("ctf")),
                "drop": _bool(el.get("drop"), True),
            }
        )

    # Objects gated by if="isCTF" / "isNotCTF": the runtime reuses applyModeGates for visuals.
    return {
        "battleStarts": battle_starts,
        "ctfStarts": ctf_starts,
        "flags": flags,
        "goals": parse_goals(root),
        "ball": balls[0] if balls else None,
        "items": items,
    }
