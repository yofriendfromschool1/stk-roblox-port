# SPDX-License-Identifier: GPL-3.0-or-later
"""Resolve a track's scene.xml (plus referenced library nodes) into placed models.

Rules ported from STK 1.5:
  - src/tracks/track.cpp:L1394-L1583: every ``<static-object>`` inside ``<track>`` becomes track
    collision (materials flagged ``ignore`` excluded); ``interaction="physics-only"`` ones are not drawn.
  - src/tracks/track.cpp:L954-L963: a LOD instance collides with its first (highest detail) node.
  - src/tracks/model_definition_loader.cpp:L61-L169: LOD groups are built from ``<lod>`` model definitions.
  - src/tracks/track_object.cpp:L123-L124, L312-L318: ``<object>`` defaults to ``interaction="static"``;
    ``ghost`` and ``none`` get no physics body.
  - src/physics/physical_object.cpp:L93-L103: collision shape comes from ``shape``; a missing shape
    yields no body.
  - src/tracks/track_object_presentation.cpp:L531-L553: ``physicsonly`` objects are collision-only.
"""

from __future__ import annotations

import math
import re
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterator, Optional

Vec3 = tuple[float, float, float]


def irr_rotate_vect(hpr_deg: Vec3, v: Vec3) -> Vec3:
    """Irrlicht ``CMatrix4::setRotationDegrees`` + ``rotateVect`` (lib/irrlicht matrix4.h:L828-L855, L1104-L1110)."""
    if hpr_deg == (0.0, 0.0, 0.0):
        return v
    rx, ry, rz = (math.radians(a) for a in hpr_deg)
    cr, sr = math.cos(rx), math.sin(rx)
    cp, sp = math.cos(ry), math.sin(ry)
    cy, sy = math.cos(rz), math.sin(rz)
    m0, m1, m2 = cp * cy, cp * sy, -sp
    m4, m5, m6 = sr * sp * cy - cr * sy, sr * sp * sy + cr * cy, sr * cp
    m8, m9, m10 = cr * sp * cy + sr * sy, cr * sp * sy - sr * cy, cr * cp
    return (
        v[0] * m0 + v[1] * m4 + v[2] * m8,
        v[0] * m1 + v[1] * m5 + v[2] * m9,
        v[0] * m2 + v[1] * m6 + v[2] * m10,
    )


def compose_stk_transforms(
    parent: tuple[Vec3, Vec3, Vec3], child: tuple[Vec3, Vec3, Vec3]
) -> tuple[Vec3, Vec3, Vec3]:
    """(pos, hpr, scale) of ``child`` placed inside ``parent`` as one STK transform."""
    p_pos, p_hpr, p_scl = parent
    c_pos, c_hpr, c_scl = child
    if c_pos == (0.0, 0.0, 0.0) and c_hpr == (0.0, 0.0, 0.0) and c_scl == (1.0, 1.0, 1.0):
        return parent
    scaled = (c_pos[0] * p_scl[0], c_pos[1] * p_scl[1], c_pos[2] * p_scl[2])
    rot = irr_rotate_vect(p_hpr, scaled)
    pos = (p_pos[0] + rot[0], p_pos[1] + rot[1], p_pos[2] + rot[2])
    if c_hpr == (0.0, 0.0, 0.0):
        hpr = p_hpr
    elif p_hpr == (0.0, 0.0, 0.0):
        hpr = c_hpr
    else:
        cols = [
            irr_rotate_vect(p_hpr, irr_rotate_vect(c_hpr, e))
            for e in ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))
        ]
        m0, m1, m2 = cols[0]
        m6 = cols[1][2]
        m10 = cols[2][2]
        ry = -math.asin(max(-1.0, min(1.0, m2)))
        c = math.cos(ry)
        if abs(c) > 1e-6:
            rx = math.atan2(m6 / c, m10 / c)
            rz = math.atan2(m1 / c, m0 / c)
        else:
            rx = 0.0
            rz = math.atan2(-cols[1][0], cols[1][1])
        hpr = (math.degrees(rx), math.degrees(ry), math.degrees(rz))
    scl = (p_scl[0] * c_scl[0], p_scl[1] * c_scl[1], p_scl[2] * c_scl[2])
    return pos, hpr, scl

_TRUE = ("true", "1", "yes", "y")


def _truthy(raw: Optional[str]) -> bool:
    return (raw or "").strip().lower() in _TRUE


def stk_bool(raw: Optional[str]) -> bool:
    """XMLNode bool parsing: true when the value starts with t/T/y/Y or is "1" (src/io/xml_node.cpp:L432)."""
    value = (raw or "").strip()
    return value[:1] in ("t", "T", "y", "Y") or value == "1"


def _vec3(raw: Optional[str], default: Vec3) -> Vec3:
    if not raw or not raw.strip():
        return default
    parts = [float(p) for p in re.split(r"[\s,]+", raw.strip()) if p]
    if len(parts) < 3:
        return default
    return (parts[0], parts[1], parts[2])


def _xyz(elem: ET.Element) -> Vec3:
    if elem.get("xyz") is not None:
        return _vec3(elem.get("xyz"), (0.0, 0.0, 0.0))
    return (float(elem.get("x", "0")), float(elem.get("y", "0")), float(elem.get("z", "0")))


def _hpr(elem: ET.Element) -> Vec3:
    if elem.get("hpr") is not None:
        return _vec3(elem.get("hpr"), (0.0, 0.0, 0.0))
    return (float(elem.get("h", "0")), float(elem.get("p", "0")), float(elem.get("r", "0")))


# Collision shapes this converter reproduces; the others fall back to the model's bounding box.
EXACT_SHAPES = frozenset({"exact"})
BOX_SHAPES = frozenset({"box", "sphere", "cone", "coneY", "coneX", "coneZ", "cylinder", "cylinderY", "cylinderX", "cylinderZ"})


@dataclass
class PlacedModel:
    """One mesh placed in the track (or inside a library node)."""

    model: str  # file name, e.g. "bridge_LOD50.spm"
    source_dir: Path  # directory that holds the file
    pos_stk: Vec3
    hpr_deg: Vec3
    scale: Vec3
    interaction: str = "static"
    collide: str = "none"  # "none" | "exact" | "box"
    visual: bool = True
    lod_group: str = ""
    library: str = ""  # owning library name, "" for the track itself
    library_index: int = 0  # 1-based index of the <library> node in scene.xml
    object_id: str = ""  # TrackObjectWorld id when the object is a mover / movable, else ""
    mode_cond: str = ""  # lower-case race-mode `if=` predicate (see MODE_GATED_CONDITIONS); "" = always present
    soccer_ball: bool = False  # soccer_ball="true": simulated by SoccerBall, its mesh is exported but never placed


@dataclass
class SceneResolution:
    main_model: str = ""
    track_models: list[PlacedModel] = field(default_factory=list)
    # One entry per <library> node: (index, library name, id, pos, hpr, scale, children).
    library_nodes: list[dict] = field(default_factory=list)
    library_children: dict[str, list[PlacedModel]] = field(default_factory=dict)
    nested_libraries: list[str] = field(default_factory=list)
    unsupported: list[str] = field(default_factory=list)


def parse_lod_groups(scene_root: ET.Element) -> dict[str, list[tuple[str, float]]]:
    """LOD group name -> [(model file, lod_distance)] sorted from highest to lowest detail."""
    groups: dict[str, list[tuple[str, float]]] = {}
    for lod in scene_root.findall("lod"):
        for node in lod:
            for model_def in node:
                group = model_def.get("lod_group", node.get("name", ""))
                model = model_def.get("model")
                if not model:
                    continue
                groups.setdefault(group, []).append((model, float(model_def.get("lod_distance", "-1"))))
    for entries in groups.values():
        entries.sort(key=lambda e: e[1])
    return groups


def _collision_for(interaction: str, shape: str) -> str:
    if interaction in ("ghost", "none"):
        return "none"
    if shape in EXACT_SHAPES:
        return "exact"
    if shape in BOX_SHAPES:
        return "box"
    return "none"  # STK logs "Unknown shape type" and creates no body


def _resolve_model(elem: ET.Element, groups: dict[str, list[tuple[str, float]]]) -> tuple[str, str]:
    """(model file, lod group) for a placed element; LOD instances use their first node."""
    model = elem.get("model", "")
    group = elem.get("lod_group", "")
    if _truthy(elem.get("lod_instance")) or (not model and group):
        entries = groups.get(group, [])
        if entries:
            return entries[0][0], group
    return model, group


def classify_track_object(el: ET.Element) -> str:
    """"movable", "mover", "visual" or "" for a top-level ``<object>``.

    A physics body exists unless ``interaction`` is ghost/none (track_object.cpp:L312-L318, default static,
    L123-L124); only ``type="movable"`` is dynamic (L315), everything else is kinematic. The kart effects come
    from the ``explode`` / ``flatten`` / ``reset`` booleans, not from ``interaction``
    (physical_object.cpp:L84-L86). Objects with a ``<curve>`` are animated (track_object.cpp:L363-L375);
    ghost/none animated objects are emitted as ``"visual"`` so their IPO curves still play without physics.
    """
    if el.get("lod_distance") is not None:
        return ""
    interaction = (el.get("interaction") or "static").strip().lower()
    has_curve = el.find("curve") is not None
    if interaction in ("ghost", "none"):
        return "visual" if has_curve else ""
    if (el.get("type") or "").strip() == "movable":
        return "movable"
    driveable = stk_bool(el.get("driveable"))
    shape = (el.get("shape") or "").strip().lower().lower()
    if driveable and shape == "exact" and has_curve:
        # Animated exact-shape driveable floor/zipper surfaces (e.g. the-valley-of-liquorice Zippers*FNetw)
        # cannot be safely collapsed to a single enclosing solid AABB without trapping karts across the map.
        return "visual"
    flagged = stk_bool(el.get("explode")) or stk_bool(el.get("flatten")) or stk_bool(el.get("reset"))
    if has_curve or flagged:
        return "mover"
    return ""


def track_object_id(el: ET.Element, index: int) -> str:
    return el.get("id") or f"object_{index}"


# `if=` predicates that are false in a forward, networked OpenKart race (scripting.as of the shipped
# tracks; mirrors TrackObjectWorld.evalCondition): reverse-only objects, single-player-only
# objects, temple flooding (disabled by tracks/temple/scripting.as whenever AI karts or CTF are
# active; waterdeath.spm is also a 400x400 exact-shape reset plane), and the literal "false".
_FALSE_IN_FORWARD_RACE = frozenset(
    {
        "istrackreverse",
        "isreverse",
        "istreverse",
        "isnotnetworking",
        "isnetworkingr",
        "maybelater",
        "hasflooding",
        "false",
    }
)

# `if=` predicates that depend on the race mode, not on the track: the object is exported with a `modeCond`
# tag and shown/collided only when the runtime race mode satisfies it (olivermath/scripting.as isEasterEgg() is
# `getMinorRaceMode() == EASTER_EGG`; arena scripting.as isCTF() / isNotCTF() check `MINOR_MODE_CAPTURE_THE_FLAG`;
# track_object.cpp:L142-L145, L387-L443 evaluates it once at world start).
MODE_GATED_CONDITIONS = frozenset({
    "iseasteregg",
    "isnoteasteregg",
    "egg-hunt",
    "isctf",
    "isnotctf",
    "ctf",
    "isbattle",
    "isnotbattle",
    "battle",
    "issoccer",
    "isnotsoccer",
    "soccer",
    "is3strikes",
    "isnot3strikes",
    "3strikes",
    "isffa",
    "isnotffa",
    "ffa",
    "during-race",
    "isduringrace",
})

_MODE_ATOM_RE = re.compile(r"[a-z0-9_-]+")


def is_mode_gated_condition(raw: str) -> bool:
    """True when ``if="..."`` is a race-mode predicate (single token, negation, or boolean expression)."""
    s = raw.strip().lower()
    if not s or s in _FALSE_IN_FORWARD_RACE:
        return False
    if s in MODE_GATED_CONDITIONS:
        return True
    # Strip boolean operators and check that at least one mode atom is present and all atoms are known.
    cleaned = s.replace("&&", " ").replace("||", " ").replace("!", " ").replace("(", " ").replace(")", " ")
    tokens = _MODE_ATOM_RE.findall(cleaned)
    if not tokens:
        return False
    has_mode_atom = False
    for tok in tokens:
        if tok in ("and", "or", "not"):
            continue
        if tok in MODE_GATED_CONDITIONS:
            has_mode_atom = True
        elif tok not in _FALSE_IN_FORWARD_RACE and tok not in ("istracknotreverse", "isnotreverse", "isnetworking", "true"):
            return False
    return has_mode_atom


_PHASE1_BLUE_OBJECTS = frozenset({"BarrierBlue", "CrystalsCave2Blue", "CrystalsEdgesCave2Blue", "ZippersBlueF"})


def _skip_for_forward_track(elem: ET.Element) -> bool:
    cond = (elem.get("if") or "").strip().lower()
    if cond == "maybelater" and (elem.get("id") or "") in _PHASE1_BLUE_OBJECTS:
        # the-valley-of-liquorice/scripting.as:onStart() enables the Blue barrier, crystal & zipper set at race start.
        return False
    return cond in _FALSE_IN_FORWARD_RACE


def _mode_cond(elem: ET.Element) -> str:
    cond = (elem.get("if") or "").strip().lower()
    return cond if is_mode_gated_condition(cond) else ""


def is_soccer_ball(el: ET.Element) -> bool:
    """``soccer_ball="true"`` (track_object.cpp:L134): the object is the match ball / puck of a soccer field."""
    return (el.get("soccer_ball") or "").strip().lower() in ("true", "y", "yes", "1")


def resolve_track_models(track_dir: Path, scene_root: ET.Element) -> list[PlacedModel]:
    """Models placed by the track's own scene.xml (everything except <library> nodes)."""
    groups = parse_lod_groups(scene_root)
    placed: list[PlacedModel] = []
    track_el = scene_root.find("track")
    if track_el is not None:
        for el in track_el:
            if el.tag != "static-object" or _skip_for_forward_track(el):
                continue
            model, group = _resolve_model(el, groups)
            if not model:
                continue
            interaction = (el.get("interaction") or "static").strip().lower()
            placed.append(
                PlacedModel(
                    model=model,
                    source_dir=track_dir,
                    pos_stk=_xyz(el),
                    hpr_deg=_hpr(el),
                    scale=_vec3(el.get("scale"), (1.0, 1.0, 1.0)),
                    interaction=interaction,
                    collide="exact",
                    visual=interaction != "physics-only",
                    lod_group=group,
                    mode_cond=_mode_cond(el),
                )
            )
    for obj_index, el in enumerate(scene_root.findall("object")):
        kind = classify_track_object(el)
        # Movers and movables are bodies of the TrackObjectWorld, not baked track collision, and carry
        # their `if=` condition to runtime instead of being dropped for one orientation.
        if kind == "":
            if _skip_for_forward_track(el):
                continue
        model, group = _resolve_model(el, groups)
        if not model:
            continue
        interaction = (el.get("interaction") or "static").strip().lower()
        placed.append(
            PlacedModel(
                model=model,
                source_dir=track_dir,
                pos_stk=_xyz(el),
                hpr_deg=_hpr(el),
                scale=_vec3(el.get("scale"), (1.0, 1.0, 1.0)),
                interaction=interaction,
                collide="none" if kind else _collision_for(interaction, (el.get("shape") or "").strip()),
                visual=interaction != "physicsonly",
                lod_group=group,
                object_id=track_object_id(el, obj_index) if kind else "",
                mode_cond=_mode_cond(el),
                soccer_ball=is_soccer_ball(el),
            )
        )
    for el in scene_root.findall("water"):
        if _skip_for_forward_track(el):
            continue
        model = el.get("model", "")
        if not model:
            continue
        placed.append(
            PlacedModel(
                model=model,
                source_dir=track_dir,
                pos_stk=_xyz(el),
                hpr_deg=_hpr(el),
                scale=_vec3(el.get("scale"), (1.0, 1.0, 1.0)),
                interaction="ghost",
                collide="none",
                visual=True,
                lod_group="",
            )
        )
    return placed


def resolve_library(library_dir: Path, name: str) -> tuple[list[PlacedModel], list[str]]:
    """Children of one library node.xml in library-local coordinates, plus nested library names."""
    node_path = library_dir / "node.xml"
    root = ET.parse(node_path).getroot()
    groups = parse_lod_groups(root)
    children: list[PlacedModel] = []
    nested: list[str] = []
    obj_index = 0
    for el in root:
        if el.tag == "library":
            nested.append(el.get("name", ""))
            continue
        if el.tag != "object":
            continue
        cur_index = obj_index
        obj_index += 1
        obj_type = (el.get("type") or "").strip()
        if obj_type in ("sfx-emitter", "billboard", "action-trigger"):
            continue
        kind = classify_track_object(el)
        if kind == "" and _skip_for_forward_track(el):
            # Static library children hidden by `if=` get no mesh and no body (track_object.cpp:L142-L145);
            # movers/movables keep their condition (`ifCond`) and are disabled at runtime instead.
            continue
        model, group = _resolve_model(el, groups)
        if not model:
            continue
        interaction = (el.get("interaction") or "static").strip().lower()
        children.append(
            PlacedModel(
                model=model,
                source_dir=library_dir,
                pos_stk=_xyz(el),
                hpr_deg=_hpr(el),
                scale=_vec3(el.get("scale"), (1.0, 1.0, 1.0)),
                interaction=interaction,
                collide="none" if kind else _collision_for(interaction, (el.get("shape") or "").strip()),
                visual=interaction != "physicsonly",
                lod_group=group,
                library=name,
                object_id=track_object_id(el, cur_index) if kind else "",
                mode_cond=_mode_cond(el),
            )
        )
    return children, nested


def resolve_scene(
    track_dir: Path,
    scene_root: ET.Element,
    library_root: Optional[Path],
    ignored_libraries: frozenset[str] = frozenset(),
) -> SceneResolution:
    result = SceneResolution()
    track_el = scene_root.find("track")
    result.main_model = track_el.get("model", "") if track_el is not None else ""
    result.track_models = resolve_track_models(track_dir, scene_root)

    if library_root is None:
        return result
    for idx, el in enumerate(scene_root.findall("library"), 1):
        name = el.get("name", "")
        if name in ignored_libraries:
            continue
        if name not in result.library_children:
            lib_dir = library_root / name
            if not (lib_dir / "node.xml").is_file():
                lib_dir = track_dir / name
            if not (lib_dir / "node.xml").is_file():
                result.unsupported.append(f"library {name}: node.xml not found")
                result.library_children[name] = []
            else:
                children, nested = resolve_library(lib_dir, name)
                result.library_children[name] = children
                result.nested_libraries.extend(nested)
        result.library_nodes.append(
            {
                "index": idx,
                "name": name,
                "id": el.get("id", f"{name}_{idx}"),
                "pos_stk": _xyz(el),
                "hpr_deg": _hpr(el),
                "scale": _vec3(el.get("scale"), (1.0, 1.0, 1.0)),
                "mode_cond": _mode_cond(el),
            }
        )
    return result


def camel_prefix(model_file: str) -> str:
    """``bridge_LOD50.spm`` -> ``BridgeLod50`` (valid, readable Roblox instance-name stem)."""
    stem = Path(model_file).stem
    return "".join(part[:1].upper() + part[1:].lower() for part in re.split(r"[^A-Za-z0-9]+", stem) if part)


def _parse_curve(curve: ET.Element) -> dict[str, Any]:
    """One object ``<curve>``: scalar channel with ``<p c="frame value" h1="f v" h2="f v">`` keys (ipo.cpp:L95-L133)."""
    points: list[list[float]] = []
    for key in curve:
        c = [float(v) for v in (key.get("c") or "").split()]
        if len(c) < 2:
            continue
        h1 = [float(v) for v in (key.get("h1") or "").split()]
        h2 = [float(v) for v in (key.get("h2") or "").split()]
        # Only the handle *value* is used; its frame is ignored (ipo.cpp:L123-L127).
        points.append([c[0], c[1], h1[1] if len(h1) >= 2 else c[1], h2[1] if len(h2) >= 2 else c[1]])
    return {
        "channel": curve.get("channel", ""),
        "interpolation": curve.get("interpolation", "bezier"),
        "extend": curve.get("extend", "const"),
        "points": points,
    }


def _decompose_exact_mover_boxes(spm_path: Path, scale: Vec3) -> Optional[list[dict[str, list[float]]]]:
    """Decompose a sparse/multi-part ``shape="exact"`` mover mesh into tight local AABBs.

    Fixes movers like ``in-the-lair-of-the-volcano``'s ``anim3`` (spinning cross), ``anim7``, and
    ``anim8`` (L-shaped wooden door) whose single enclosing AABB fills open driving space.
    Returns ``None`` when the mesh is already well-approximated by a single box.
    """
    if not spm_path.is_file():
        return None
    try:
        from .kart_emit import read_spm_mesh

        spm = read_spm_mesh(spm_path)
    except Exception:
        return None
    if not spm.submeshes:
        return None

    def _box_from_pts(pts: Sequence[tuple[float, float, float]]) -> tuple[list[float], list[float]]:
        xs = [p[0] * scale[0] for p in pts]
        ys = [p[1] * scale[1] for p in pts]
        zs = [p[2] * scale[2] for p in pts]
        lo = [min(xs), min(ys), min(zs)]
        hi = [max(xs), max(ys), max(zs)]
        c = [0.5 * (lo[i] + hi[i]) for i in range(3)]
        h = [max(0.1, 0.5 * (hi[i] - lo[i])) for i in range(3)]
        return c, h

    def _vol(h: Sequence[float]) -> float:
        return 8.0 * h[0] * h[1] * h[2]

    all_pts: list[tuple[float, float, float]] = []
    raw_comps: list[list[tuple[float, float, float]]] = []
    for sub in spm.submeshes:
        pos = sub.positions_stk
        idx = sub.indices_stk
        if not pos or len(idx) < 3:
            continue
        all_pts.extend(pos)
        pos_map: dict[tuple[float, float, float], int] = {}
        vid_to_k: list[int] = []
        keys: list[tuple[float, float, float]] = []
        for p in pos:
            k = (round(p[0], 3), round(p[1], 3), round(p[2], 3))
            ki = pos_map.get(k)
            if ki is None:
                ki = len(keys)
                pos_map[k] = ki
                keys.append(k)
            vid_to_k.append(ki)
        parent = list(range(len(keys)))

        def _find(a: int) -> int:
            while parent[a] != a:
                parent[a] = parent[parent[a]]
                a = parent[a]
            return a

        for t in range(0, len(idx) - 2, 3):
            ra, rb, rc = _find(vid_to_k[idx[t]]), _find(vid_to_k[idx[t + 1]]), _find(vid_to_k[idx[t + 2]])
            if ra != rb:
                parent[rb] = ra
            if ra != rc:
                parent[rc] = ra
        groups: dict[int, list[tuple[float, float, float]]] = {}
        for ki, k in enumerate(keys):
            groups.setdefault(_find(ki), []).append(k)
        raw_comps.extend(groups.values())

    if not all_pts:
        return None
    _, whole_h = _box_from_pts(all_pts)
    whole_vol = _vol(whole_h)
    if whole_vol <= 1e-6:
        return None

    boxes: list[tuple[list[float], list[float]]] = []
    for comp in raw_comps:
        c, h = _box_from_pts(comp)
        comp_vol = _vol(h)
        # If a component spans a large cross/L in XZ (wide in both X and Z), split out arms along X vs Z.
        if h[0] > 4.0 and h[2] > 4.0:
            x_pts = [p for p in comp if abs(p[0]) > 1.5 and abs(p[2]) <= 1.5]
            z_pts = [p for p in comp if abs(p[2]) > 1.5 and abs(p[0]) <= 1.5]
            core_pts = [p for p in comp if abs(p[0]) <= 1.5 and abs(p[2]) <= 1.5]
            split_boxes: list[tuple[list[float], list[float]]] = []
            for group in (x_pts, z_pts, core_pts):
                if group:
                    split_boxes.append(_box_from_pts(group))
            if len(split_boxes) >= 2 and sum(_vol(bh) for _, bh in split_boxes) < 0.65 * comp_vol:
                boxes.extend(split_boxes)
                continue
        boxes.append((c, h))

    if len(boxes) < 2 or len(boxes) > 16:
        return None
    if sum(_vol(bh) for _, bh in boxes) >= 0.7 * whole_vol:
        return None
    return [{"pos": [round(v, 5) for v in bc], "half": [round(v, 5) for v in bh]} for bc, bh in boxes]


_TELEPORT_FUNC_RE = re.compile(r"void\s+(\w+)\s*\([^)]*\)\s*\{(.*?)\n\}", re.S)
_TELEPORT_SPOT_RE = re.compile(r'Track::getTrackObject\(\s*""\s*,\s*"([^"]+)"\s*\)\s*\.getCenterPosition')
_TELEPORT_CALL_RE = re.compile(r"Kart::teleportExact\s*\(")


def teleport_spots(track_dir: Path) -> dict[str, list[float]]:
    """`on-kart-collision` callbacks of a track's scripting.as that only move the kart, as name -> spot centre.

    A callback qualifies when its body calls `Kart::teleportExact` with the centre of a scene object it looks up with
    `Track::getTrackObject("", "<id>").getCenterPosition()` (script_kart.cpp teleportExact, script_track.cpp).
    The spot centre is that object's scene `xyz` (STK metres). Anything else a script does is not exported.
    """
    script = track_dir / "scripting.as"
    scene = track_dir / "scene.xml"
    if not script.is_file() or not scene.is_file():
        return {}
    try:
        text = script.read_text(encoding="utf-8", errors="replace")
        root = ET.fromstring(scene.read_bytes())
    except (OSError, ET.ParseError):
        return {}
    positions = {el.get("id"): _xyz(el) for el in root.iter("object") if el.get("id")}
    out: dict[str, list[float]] = {}
    for name, body in _TELEPORT_FUNC_RE.findall(text):
        spot = _TELEPORT_SPOT_RE.search(body)
        if spot is None or not _TELEPORT_CALL_RE.search(body) or spot.group(1) not in positions:
            continue
        out[name] = [round(v, 5) for v in positions[spot.group(1)]]
    return out



def _build_track_object_entry(
    el: ET.Element,
    obj_id: str,
    kind: str,
    model_dir: Path,
    groups: dict[str, list[tuple[float, str]]],
    bounds_of: Callable[[Path], Optional[tuple[Vec3, Vec3]]],
    notes: list[str],
    parent_transform: Optional[tuple[Vec3, Vec3, Vec3]] = None,
) -> Optional[dict[str, Any]]:
    model, _ = _resolve_model(el, groups)
    bounds = bounds_of(model_dir / model) if model else None
    if bounds is None:
        notes.append(f"object {obj_id}: no mesh bounds for {model!r}; skipped")
        return None
    pos = _xyz(el)
    hpr = _hpr(el)
    scale = _vec3(el.get("scale"), (1.0, 1.0, 1.0))
    if parent_transform is not None and kind == "movable":
        # track_object.cpp:L268-L305: unparent movables from parent library via absolute transform.
        pos, hpr, scale = compose_stk_transforms(parent_transform, (pos, hpr, scale))
    eff_scale = scale
    if parent_transform is not None and kind != "movable":
        eff_scale = (
            scale[0] * parent_transform[2][0],
            scale[1] * parent_transform[2][1],
            scale[2] * parent_transform[2][2],
        )
    lo = [bounds[0][i] * eff_scale[i] for i in range(3)]
    hi = [bounds[1][i] * eff_scale[i] for i in range(3)]
    # A negative scale flips min and max.
    lo, hi = [min(a, b) for a, b in zip(lo, hi)], [max(a, b) for a, b in zip(lo, hi)]
    extend = [hi[i] - lo[i] for i in range(3)]
    center = [0.5 * (hi[i] + lo[i]) for i in range(3)]
    shape = (el.get("shape") or "").strip().lower()
    if shape == "sphere":
        radius = float(el.get("radius", "-1"))
        if radius <= 0.0:
            radius = 0.5 * max(extend)
        half = [radius, radius, radius]
        out_shape = "sphere"
    elif shape in ("cylindery", "cylinder"):
        radius = 0.5 * max(extend[0], extend[2])
        half = [radius, 0.5 * extend[1], radius]
        out_shape = "cylinder"
    else:
        half = [0.5 * e for e in extend]
        out_shape = "box"
        if shape not in ("box", ""):
            notes.append(f"object {obj_id}: shape {shape!r} approximated by its bounding box")
    entry: dict[str, Any] = {
        "id": obj_id,
        "kind": kind,
        "shape": out_shape,
        "half": [round(v, 5) for v in half],
        "center": [round(v, 5) for v in center],
        "pos": [round(v, 5) for v in pos],
        "hpr": [round(v, 5) for v in hpr],
        "scale": [round(v, 5) for v in scale],
    }
    if parent_transform is not None and kind != "movable":
        entry["parentPos"] = [round(v, 5) for v in parent_transform[0]]
        entry["parentHpr"] = [round(v, 5) for v in parent_transform[1]]
        entry["parentScale"] = [round(v, 5) for v in parent_transform[2]]
    if shape == "exact" and kind == "mover" and model:
        sub_boxes = _decompose_exact_mover_boxes(model_dir / model, eff_scale)
        if sub_boxes:
            entry["subBoxes"] = sub_boxes
    curves = [_parse_curve(c) for c in el.findall("curve")]
    if curves:
        entry["curves"] = curves
        entry["fps"] = float(el.get("fps", "25"))
    for flag in ("explode", "flatten", "reset"):
        if stk_bool(el.get(flag)):
            entry[flag] = True
    if kind == "movable":
        entry["mass"] = float(el.get("mass", "0"))
    for attr, key in (
        ("friction", "friction"),
        ("restitution", "restitution"),
        ("linear-damping", "linearDamping"),
        ("angular-damping", "angularDamping"),
        ("reset-when-below", "resetWhenBelow"),
    ):
        if el.get(attr) is not None:
            entry[key] = float(el.get(attr, "0"))
    cond = (el.get("if") or "").strip()
    if cond:
        entry["ifCond"] = cond
    callback = (el.get("on-kart-collision") or "").strip()
    if callback and kind == "movable" and parent_transform is None:
        spot = teleport_spots(model_dir).get(callback)
        if spot is not None:
            entry["teleportTo"] = spot
    return entry


# Maximum `<library>` nesting followed (STK has no explicit limit; this only guards a malformed cycle).
_MAX_LIBRARY_DEPTH = 8


@dataclass
class LibraryNode:
    """One expanded ``<library>`` instance.

    ``tag`` is the zero-padded index path used in object ids: ``"001"`` for the first ``<library>`` of the scene,
    ``"001_002"`` for the second ``<library>`` nested in it. ``parent_tf`` is the library's transform composed with
    every enclosing library, i.e. what Irrlicht's parent scene-node chain yields as the absolute transform
    (track_object_presentation.cpp:L281-L290 parents the children to the library node; nested libraries are
    re-parented the same way, track.cpp:L2177-L2188). The composition assumes a uniform scale per library.
    """

    tag: str
    name: str
    lib_id: str
    lib_dir: Path
    root: ET.Element
    parent_tf: tuple[Vec3, Vec3, Vec3]


def _walk_scene(
    track_dir: Path,
    scene_root: ET.Element,
    library_root: Optional[Path],
    ignored_libraries: frozenset[str],
) -> Iterator[tuple[Optional[LibraryNode], int, ET.Element]]:
    """Every ``<object>`` of the scene and of its (nested) libraries, in upstream load order.

    Yields ``(owner, index, element)``. ``owner`` is ``None`` for the track's own objects and the
    :class:`LibraryNode` otherwise; ``index`` counts the ``<object>`` children of that container. A
    ``<library>`` element yields ``(node, -1, <library element>)`` before its children. Upstream's
    ``Track::loadObjects`` visits the children of a scene node in document order and expands a library in place
    (track.cpp:L2422-L2501, track_object_presentation.cpp:L288-L290), so ``TrackObjectManager::init`` sees the
    objects in exactly this order (track_object_manager.cpp:L48-L55, L71-L102) and its networking cap disables
    whichever come last.
    """
    cache: dict[str, Optional[tuple[Path, ET.Element]]] = {}

    def load(name: str) -> Optional[tuple[Path, ET.Element]]:
        if name not in cache:
            lib_dir = (library_root / name) if library_root is not None else track_dir / name
            if not (lib_dir / "node.xml").is_file():
                lib_dir = track_dir / name
            cache[name] = (
                (lib_dir, ET.parse(lib_dir / "node.xml").getroot()) if (lib_dir / "node.xml").is_file() else None
            )
        return cache[name]

    def walk(
        container: ET.Element,
        owner: Optional[LibraryNode],
        tag_prefix: str,
        outer_tf: Optional[tuple[Vec3, Vec3, Vec3]],
        chain: tuple[str, ...],
    ) -> Iterator[tuple[Optional[LibraryNode], int, ET.Element]]:
        obj_index = 0
        lib_index = 0
        for el in container:
            if el.tag == "object":
                yield owner, obj_index, el
                obj_index += 1
            elif el.tag == "library" and library_root is not None:
                lib_index += 1  # ignored / unresolved libraries still consume an index
                name = el.get("name", "")
                if not name or name in ignored_libraries or name in chain or len(chain) >= _MAX_LIBRARY_DEPTH:
                    continue
                loaded = load(name)
                if loaded is None:
                    continue
                lib_dir, lib_root_el = loaded
                local_tf = (_xyz(el), _hpr(el), _vec3(el.get("scale"), (1.0, 1.0, 1.0)))
                parent_tf = local_tf if outer_tf is None else compose_stk_transforms(outer_tf, local_tf)
                tag = f"{tag_prefix}{lib_index:03d}"
                node = LibraryNode(tag, name, el.get("id", f"{name}_{lib_index}"), lib_dir, lib_root_el, parent_tf)
                yield node, -1, el
                yield from walk(lib_root_el, node, tag + "_", parent_tf, chain + (name,))

    yield from walk(scene_root, None, "", None, ())


def _iter_library_nodes(
    track_dir: Path,
    scene_root: ET.Element,
    library_root: Optional[Path],
    ignored_libraries: frozenset[str],
) -> list[tuple[str, str, str, Path, ET.Element, tuple[Vec3, Vec3, Vec3]]]:
    """Expanded library instances (nested ones included) as ``(tag, name, id, dir, node.xml root, parent_tf)``."""
    if library_root is None:
        return []
    return [
        (node.tag, node.name, node.lib_id, node.lib_dir, node.root, node.parent_tf)
        for node, index, _el in _walk_scene(track_dir, scene_root, library_root, ignored_libraries)
        if node is not None and index == -1
    ]


def resolve_track_objects(
    track_dir: Path,
    scene_root: ET.Element,
    bounds_of: Callable[[Path], Optional[tuple[Vec3, Vec3]]],
    library_root: Optional[Path] = None,
    ignored_libraries: frozenset[str] = frozenset(),
) -> tuple[list[dict[str, Any]], list[str]]:
    """Movers and movables of the track's ``<object>`` and ``<library>`` nodes, in STK metres, plus notes.

    ``bounds_of(mesh_path)`` returns the mesh's (min, max) bounding box. Sizes follow
    physical_object.cpp:L288-L302: extend = (max - min) * scale, box half = extend / 2, sphere radius = the
    ``radius`` attribute or half the largest extent (L351-L359), and the body is centred on the mesh's bounding
    box centre. Cones, cylinders and exact meshes fall back to their bounding box (docs/divergences.md).
    Objects come out in upstream load order (see :func:`_walk_scene`), libraries expanded in place, recursively.
    Library-nested movables are unparented via ``parent * child`` (track_object.cpp:L268-L305); their body takes
    the parent library's rotation composed with its own (physical_object.cpp:L568-L584) and sits half its height
    above the composed origin (L561-L565). Library-nested movers keep their local IPO pose and carry the composed
    parent transform (``parentPos`` / ``parentHpr`` / ``parentScale``), which the runtime applies each tick like
    Irrlicht's parent chain does (track_object.cpp:L592-L626).
    """
    scene_groups = parse_lod_groups(scene_root)
    lib_groups: dict[int, dict[str, list[tuple[float, str]]]] = {}
    out: list[dict[str, Any]] = []
    notes: list[str] = []
    for owner, index, el in _walk_scene(track_dir, scene_root, library_root, ignored_libraries):
        if el.tag != "object":
            continue
        kind = classify_track_object(el)
        if not kind or is_soccer_ball(el):
            continue
        if owner is None:
            entry = _build_track_object_entry(
                el, track_object_id(el, index), kind, track_dir, scene_groups, bounds_of, notes
            )
        else:
            groups = lib_groups.setdefault(id(owner.root), parse_lod_groups(owner.root))
            entry = _build_track_object_entry(
                el,
                f"Lib_{owner.tag}_{track_object_id(el, index)}",
                kind,
                owner.lib_dir,
                groups,
                bounds_of,
                notes,
                parent_transform=owner.parent_tf,
            )
        if entry is not None:
            out.append(entry)
    return out, notes


def resolve_action_triggers(
    track_dir: Path,
    scene_root: ET.Element,
    library_root: Optional[Path] = None,
    ignored_libraries: frozenset[str] = frozenset(),
) -> list[dict[str, Any]]:
    """Parse ``type="action-trigger"`` nodes (track_object_presentation.cpp:L1103-L1174)."""
    out: list[dict[str, Any]] = []

    def _parse(
        el: ET.Element,
        trig_id: str,
        parent_tf: Optional[tuple[Vec3, Vec3, Vec3]] = None,
        lib_id: str = "",
        lib_name: str = "",
    ) -> None:
        action = (el.get("action") or "").strip()
        if not action:
            return
        raw_type = (el.get("trigger-type") or "").strip().lower()
        trig_type = "cylinder" if raw_type == "cylinder" else "point"
        pos = _xyz(el)
        triggered_object = (el.get("triggered-object") or "").strip()
        if parent_tf is not None and lib_id and triggered_object and lib_name:
            # track_object_presentation.cpp:L1136-L1155: abs_trans.transformVect(m_init_xyz)
            pos, _, _ = compose_stk_transforms(parent_tf, (pos, (0.0, 0.0, 0.0), (1.0, 1.0, 1.0)))
        entry: dict[str, Any] = {
            "id": trig_id,
            "triggerType": trig_type,
            "pos": [round(v, 5) for v in pos],
            "action": action,
            "reenableTimeoutSec": float(el.get("reenable-timeout", "999999.9")),
        }
        if trig_type == "cylinder":
            entry["radius"] = float(el.get("radius", "1.0"))
            entry["height"] = float(el.get("height", "0.0"))
        else:
            entry["distance"] = float(el.get("distance", "1.0"))
        if lib_id:
            entry["libraryId"] = lib_id
        if lib_name:
            entry["libraryName"] = lib_name
        if triggered_object:
            entry["triggeredObject"] = triggered_object
        out.append(entry)

    for idx, el in enumerate(scene_root.findall("object")):
        if (el.get("type") or "").strip() == "action-trigger":
            _parse(el, track_object_id(el, idx))

    for lib_idx, lname, lib_id, _lib_dir, lib_root, parent_tf in _iter_library_nodes(
        track_dir, scene_root, library_root, ignored_libraries
    ):
        for child_idx, el in enumerate(lib_root.findall("object")):
            if (el.get("type") or "").strip() == "action-trigger":
                _parse(el, f"Lib_{lib_idx}_{track_object_id(el, child_idx)}", parent_tf, lib_id, lname)
    return out


def resolve_sfx_emitters(
    track_dir: Path,
    scene_root: ET.Element,
    library_root: Optional[Path] = None,
    ignored_libraries: frozenset[str] = frozenset(),
) -> list[dict[str, Any]]:
    """Parse ``type="sfx-emitter"`` nodes (track_object_presentation.cpp:L658-L727)."""
    out: list[dict[str, Any]] = []

    def _parse(el: ET.Element, emitter_id: str, parent_tf: Optional[tuple[Vec3, Vec3, Vec3]] = None) -> None:
        sound = (el.get("sound") or "").strip()
        if not sound:
            return
        pos = _xyz(el)
        if parent_tf is not None:
            pos, _, _ = compose_stk_transforms(parent_tf, (pos, (0.0, 0.0, 0.0), (1.0, 1.0, 1.0)))
        entry: dict[str, Any] = {
            "id": emitter_id,
            "sound": sound,
            "pos": [round(v, 5) for v in pos],
            "rolloff": float(el.get("rolloff", "0.5")),
            "volume": float(el.get("volume", "1.0")),
            "maxDist": float(el.get("max_dist", "390.0")),
            "playWhenNear": stk_bool(el.get("play-when-near")),
            "distance": float(el.get("distance", "1.0")),
        }
        cond = (el.get("conditions") or "").strip()
        if cond:
            entry["conditions"] = cond
        out.append(entry)

    for idx, el in enumerate(scene_root.findall("object")):
        if (el.get("type") or "").strip() == "sfx-emitter":
            _parse(el, track_object_id(el, idx))

    for lib_idx, _lname, _lib_id, _lib_dir, lib_root, parent_tf in _iter_library_nodes(
        track_dir, scene_root, library_root, ignored_libraries
    ):
        for child_idx, el in enumerate(lib_root.findall("object")):
            if (el.get("type") or "").strip() == "sfx-emitter":
                _parse(el, f"Lib_{lib_idx}_{track_object_id(el, child_idx)}", parent_tf)
    return out


def resolve_billboards(
    track_dir: Path,
    scene_root: ET.Element,
    library_root: Optional[Path] = None,
    ignored_libraries: frozenset[str] = frozenset(),
) -> list[dict[str, Any]]:
    """Parse ``type="billboard"`` nodes (track_object_presentation.cpp:L802-L828)."""
    out: list[dict[str, Any]] = []

    def _parse(el: ET.Element, bb_id: str, parent_tf: Optional[tuple[Vec3, Vec3, Vec3]] = None) -> None:
        tex = (el.get("texture") or "").strip()
        if not tex:
            return
        pos = _xyz(el)
        w = float(el.get("width", "1.0"))
        h = float(el.get("height", "1.0"))
        if parent_tf is not None:
            pos, _, scl = compose_stk_transforms(parent_tf, (pos, (0.0, 0.0, 0.0), (1.0, 1.0, 1.0)))
            w *= abs(scl[0])
            h *= abs(scl[1])
        fadeout = stk_bool(el.get("fadeout"))
        entry: dict[str, Any] = {
            "id": bb_id,
            "texture": tex,
            "pos": [round(v, 5) for v in pos],
            "width": round(w, 5),
            "height": round(h, 5),
            "fadeout": fadeout,
            "fadeStart": float(el.get("start", "50.0")),
            "fadeEnd": float(el.get("end", "150.0")),
        }
        out.append(entry)

    for idx, el in enumerate(scene_root.findall("object")):
        if (el.get("type") or "").strip() == "billboard":
            _parse(el, track_object_id(el, idx))

    for lib_idx, _lname, _lib_id, _lib_dir, lib_root, parent_tf in _iter_library_nodes(
        track_dir, scene_root, library_root, ignored_libraries
    ):
        for child_idx, el in enumerate(lib_root.findall("object")):
            if (el.get("type") or "").strip() == "billboard":
                _parse(el, f"Lib_{lib_idx}_{track_object_id(el, child_idx)}", parent_tf)
    return out
