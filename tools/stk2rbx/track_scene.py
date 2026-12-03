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

import re
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Optional

Vec3 = tuple[float, float, float]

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
    """"movable", "mover" or "" for a top-level ``<object>``.

    A physics body exists unless ``interaction`` is ghost/none (track_object.cpp:L312-L318, default static,
    L123-L124); only ``type="movable"`` is dynamic (L315), everything else is kinematic. The kart effects come
    from the ``explode`` / ``flatten`` / ``reset`` booleans, not from ``interaction``
    (physical_object.cpp:L84-L86). Objects with a ``<curve>`` are animated (track_object.cpp:L363-L375).
    """
    interaction = (el.get("interaction") or "static").strip().lower()
    if interaction in ("ghost", "none"):
        return ""
    if el.get("lod_distance") is not None:
        return ""
    if (el.get("type") or "").strip() == "movable":
        return "movable"
    has_curve = el.find("curve") is not None
    flagged = stk_bool(el.get("explode")) or stk_bool(el.get("flatten")) or stk_bool(el.get("reset"))
    if has_curve or flagged:
        return "mover"
    return ""


def track_object_id(el: ET.Element, index: int) -> str:
    return el.get("id") or f"object_{index}"


# `if=` predicates that are false in a forward, networked, non-CTF OpenKart race (scripting.as of the shipped
# tracks; mirrors TrackObjectWorld.evalCondition): reverse-only objects, easter eggs, CTF-only and
# single-player-only objects, and the literal "false".
_FALSE_IN_FORWARD_RACE = frozenset({"istrackreverse", "isreverse", "iseasteregg", "isctf", "isnotnetworking", "false"})


def _skip_for_forward_track(elem: ET.Element) -> bool:
    cond = (elem.get("if") or "").strip().lower()
    return cond in _FALSE_IN_FORWARD_RACE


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
    for el in root:
        if el.tag == "library":
            nested.append(el.get("name", ""))
            continue
        if el.tag != "object":
            continue
        obj_type = (el.get("type") or "").strip()
        if obj_type in ("sfx-emitter", "billboard", "action-trigger", "movable"):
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
                collide=_collision_for(interaction, (el.get("shape") or "").strip()),
                visual=interaction != "physicsonly",
                lod_group=group,
                library=name,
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


def resolve_track_objects(
    track_dir: Path,
    scene_root: ET.Element,
    bounds_of: Callable[[Path], Optional[tuple[Vec3, Vec3]]],
) -> tuple[list[dict[str, Any]], list[str]]:
    """Movers and movables of the track's own ``<object>`` nodes, in STK metres, plus unsupported-shape notes.

    ``bounds_of(mesh_path)`` returns the mesh's (min, max) bounding box. Sizes follow
    physical_object.cpp:L288-L302: extend = (max - min) * scale, box half = extend / 2, sphere radius = the
    ``radius`` attribute or half the largest extent (L351-L359), and the body is centred on the mesh's bounding
    box centre. Cones, cylinders and exact meshes fall back to their bounding box (docs/divergences.md).
    """
    groups = parse_lod_groups(scene_root)
    out: list[dict[str, Any]] = []
    notes: list[str] = []
    for index, el in enumerate(scene_root.findall("object")):
        kind = classify_track_object(el)
        if not kind:
            continue
        model, _ = _resolve_model(el, groups)
        obj_id = track_object_id(el, index)
        bounds = bounds_of(track_dir / model) if model else None
        if bounds is None:
            notes.append(f"object {obj_id}: no mesh bounds for {model!r}; skipped")
            continue
        scale = _vec3(el.get("scale"), (1.0, 1.0, 1.0))
        lo = [bounds[0][i] * scale[i] for i in range(3)]
        hi = [bounds[1][i] * scale[i] for i in range(3)]
        # A negative scale flips min and max.
        lo, hi = [min(a, b) for a, b in zip(lo, hi)], [max(a, b) for a, b in zip(lo, hi)]
        extend = [hi[i] - lo[i] for i in range(3)]
        center = [0.5 * (hi[i] + lo[i]) for i in range(3)]
        shape = (el.get("shape") or "").strip()
        if shape == "sphere":
            radius = float(el.get("radius", "-1"))
            if radius <= 0.0:
                radius = 0.5 * max(extend)
            half = [radius, radius, radius]
            out_shape = "sphere"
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
            "pos": [round(v, 5) for v in _xyz(el)],
            "hpr": [round(v, 5) for v in _hpr(el)],
            "scale": [round(v, 5) for v in scale],
        }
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
        out.append(entry)
    return out, notes
