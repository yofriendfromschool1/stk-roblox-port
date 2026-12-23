# SPDX-License-Identifier: GPL-3.0-or-later
"""Convert STK 1.5 track `.spm` geometry and XML data into Roblox `.glb` + `.rbxmx` + Luau data."""

from __future__ import annotations

from collections import defaultdict
import dataclasses
import json
import math
import os
import re
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Callable, Optional, Sequence

from .coords import METERS_PER_STUD, STUDS_PER_METER, _mat3_mul, stk_hpr_to_rbx_matrix, stk_to_rbx_pos, stk_to_rbx_size
from .kart_emit import (
    FLIP_Y180_MAT3,
    GlbNodeSpec,
    RbxSubmeshGeom,
    SpmSubmeshGeom,
    _encode_rbx_attrs_binary,
    _xml_cf,
    _xml_escape,
    convert_submesh_to_rbx,
    read_spm_mesh,
    rebuild_opposed_normals,
    write_glb_scene,
)
from .mesh_split import split_by_triangle_limit, split_by_tint
from .mesh_inspect import ROBLOX_MAX_PART_SIZE_STUDS
from .mesh_tiling import TILE_MAX_STUDS, split_by_transparency, tile_oversized_submesh
from .open_cloud_upload import upload_glb_model
from .rbx_emit import IDENTITY_MAT3
from .splat_baker import bake_decal_submesh, bake_splatting_submesh
from .substitute_textures import write_png
from .track_profiles import ChunkRules, TrackProfile, get_profile
from .track_scene import (
    MODE_GATED_CONDITIONS,
    PlacedModel,
    _skip_for_forward_track,
    camel_prefix,
    resolve_action_triggers,
    resolve_billboards,
    resolve_scene,
    resolve_sfx_emitters,
    resolve_track_objects,
    stk_bool,
)
from .xml_parser import parse_materials_xml

Vec3 = tuple[float, float, float]


def _sub(a: Vec3, b: Vec3) -> Vec3:
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def _add(a: Vec3, b: Vec3) -> Vec3:
    return (a[0] + b[0], a[1] + b[1], a[2] + b[2])


def _scale(a: Vec3, s: float) -> Vec3:
    return (a[0] * s, a[1] * s, a[2] * s)


def _norm_len(a: Vec3) -> tuple[Vec3, float]:
    ln = math.sqrt(a[0] ** 2 + a[1] ** 2 + a[2] ** 2)
    if ln < 1e-9:
        return (0.0, 0.0, 1.0), 0.0
    return (a[0] / ln, a[1] / ln, a[2] / ln), ln


def _lower_center(q: list[Vec3]) -> Vec3:
    return _scale(_add(q[0], q[1]), 0.5)


def _upper_center(q: list[Vec3]) -> Vec3:
    return _scale(_add(q[2], q[3]), 0.5)


def _parse_quads(quads_path: Path) -> list[list[Vec3]]:
    root = ET.parse(quads_path).getroot()
    quads: list[list[Vec3]] = []
    for q in root.findall("quad"):
        pts: list[Vec3] = []
        for k in ("p0", "p1", "p2", "p3"):
            val = q.attrib[k].strip()
            if ":" in val:
                qi, pi = map(int, val.split(":"))
                pts.append(quads[qi][pi])
            else:
                coords = tuple(float(v) for v in val.split())
                pts.append((coords[0], coords[1], coords[2]))
        quads.append(pts)
    return quads


def has_driveline(track_dir: Path) -> bool:
    """False for arenas: no quads.xml, or one that declares no quad (the graph is then a navmesh)."""
    path = track_dir / "quads.xml"
    return path.is_file() and ET.parse(path).getroot().find("quad") is not None


def _quad_height_windows(quads_path: Path) -> list[dict[str, float]]:
    """Per quad, the `<height-testing>` window in force where it is declared, as extra driveline point fields.

    drive_graph.cpp:L104-L121 reads the element in document order and gives its min / max to every quad after it;
    quad.cpp:L125-L128 tests karts against them. Empty for quads at the graph.cpp:L44-L45 defaults (-1 .. 5).
    """
    lo, hi = -1.0, 5.0
    windows: list[dict[str, float]] = []
    for el in ET.parse(quads_path).getroot():
        if el.tag == "height-testing":
            lo, hi = float(el.get("min", lo)), float(el.get("max", hi))
        elif el.tag == "quad":
            windows.append({} if (lo, hi) == (-1.0, 5.0) else {"heightMin": lo, "heightMax": hi})
    return windows


def _parse_main_loop_quad_indices(graph_path: Path, total_quads: int) -> list[int]:
    if not graph_path.exists():
        return list(range(total_quads))
    root = ET.parse(graph_path).getroot()
    loop = root.find("edge-loop")
    if loop is not None:
        start_idx = int(loop.attrib.get("from", "0"))
        end_idx = int(loop.attrib.get("to", str(total_quads - 1)))
        return list(range(start_idx, end_idx + 1))
    return list(range(total_quads))


def compute_start_transforms(
    quads: list[list[Vec3]],
    main_loop_indices: list[int],
    scene_root: ET.Element,
    num_slots: int = 6,
) -> list[dict[str, Any]]:
    """Reproduce DriveGraph::setDefaultStartPositions (drive_graph.cpp:L401-L475)."""
    ds = scene_root.find("default-start")
    karts_per_row = int(ds.attrib.get("karts-per-row", "2")) if ds is not None else 2
    forwards_dist = float(ds.attrib.get("forwards-distance", "1.5")) if ds is not None else 1.5
    sidewards_dist = float(ds.attrib.get("sidewards-distance", "3.0")) if ds is not None else 3.0
    upwards_dist = float(ds.attrib.get("upwards-distance", "0.1")) if ds is not None else 0.1

    multiplier = 1.0
    if sidewards_dist < 0:
        sidewards_dist = -sidewards_dist
        multiplier = -1.0

    loop_pos = len(main_loop_indices) - 1  # predecessor of start node 0
    dist_from_start = 0.75 + forwards_dist
    max_x_dist = 0.5 * (karts_per_row - 0.5) * sidewards_dist
    x_pos = -max_x_dist + sidewards_dist * 0.5
    row_number = 0

    transforms: list[dict[str, Any]] = []
    for slot in range(num_slots):
        while True:
            qi = main_loop_indices[loop_pos]
            q = quads[qi]
            lc, uc = _lower_center(q), _upper_center(q)
            _, node_len = _norm_len(_sub(uc, lc))
            if dist_from_start > node_len and loop_pos > 0:
                dist_from_start -= node_len
                loop_pos -= 1
            else:
                break

        qi = main_loop_indices[loop_pos]
        q = quads[qi]
        lc, uc = _lower_center(q), _upper_center(q)
        center_line, _ = _norm_len(_sub(lc, uc))
        horiz_line, _ = _norm_len(_sub(q[2], q[3]))
        start_stk = _add(_add(uc, _scale(center_line, dist_from_start)), _scale(horiz_line, x_pos * multiplier))
        origin_stk = (start_stk[0], start_stk[1] + upwards_dist, start_stk[2])

        succ_loop_pos = (loop_pos + 1) % len(main_loop_indices)
        qs = quads[main_loop_indices[succ_loop_pos]]
        c_cur = _scale(_add(lc, uc), 0.5)
        c_suc = _scale(_add(_lower_center(qs), _upper_center(qs)), 0.5)
        fwd = _sub(c_suc, c_cur)
        yaw_stk_rad = math.atan2(fwd[0], fwd[2])

        transforms.append(
            {
                "slot": slot,
                "quadIndex": qi,
                "posStk": [round(origin_stk[0], 4), round(origin_stk[1], 4), round(origin_stk[2], 4)],
                "yawStkRad": round(yaw_stk_rad, 6),
            }
        )

        if x_pos >= max_x_dist - sidewards_dist * 0.5:
            x_pos = -max_x_dist
            row_number += 1
            if row_number % 2 == 0:
                x_pos += sidewards_dist * 0.5
        else:
            x_pos += sidewards_dist
        dist_from_start += forwards_dist

    return transforms


def _quad_flags(quads_path: Path) -> list[dict[str, Any]]:
    """Per-quad ``direction`` and ``ai-ignore`` flags from quads.xml."""
    if not quads_path.exists():
        return []
    root = ET.parse(quads_path).getroot()
    out: list[dict[str, Any]] = []
    for q in root.findall("quad"):
        direction = (q.get("direction") or "").strip().lower()
        ai_ignore = (q.get("ai-ignore") or "").strip().lower() in ("true", "y", "yes", "1")
        out.append({"direction": direction, "ai_ignore": ai_ignore})
    return out


def _parse_graph_branches(
    graph_path: Path,
    quads: list[list[Vec3]],
    windows: Optional[list[dict[str, float]]] = None,
    quad_flags: Optional[list[dict[str, Any]]] = None,
) -> list[dict[str, Any]]:
    """Extract secondary forward driveline branches (e.g. temple shortcut) from graph.xml.

    Matches DriveGraph::getSuccessors(..., /*for_ai=*/true) and skips unreachable/off-main branches:
      - Multi-edge incoming/outgoing adjacency lists preferring main-loop endpoints (fixes B05 overwrite).
      - Rejects branches whose entry quad (or all interior quads) are reverse or ai-ignore.
      - Rejects off-main sub-branches whose fromQuad/toQuad is outside the main edge-loop.
      - Rejects unclimbable vertical cliff-jump entries (dy > 4.0 m and slope > 35 deg, e.g.
        the-valley-of-liquorice DrivelineJumpCut2 q17->q572 +30.40 m / +54 deg)."""
    if not graph_path.exists():
        return []
    root = ET.parse(graph_path).getroot()
    main_loop_set: set[int] = set(_parse_main_loop_quad_indices(graph_path, len(quads)))
    incoming: dict[int, list[int]] = {}
    outgoing: dict[int, list[int]] = {}
    for edge in root.findall("edge"):
        f_idx = int(edge.attrib["from"])
        t_idx = int(edge.attrib["to"])
        incoming.setdefault(t_idx, []).append(f_idx)
        outgoing.setdefault(f_idx, []).append(t_idx)

    def _quad_center(qi: int) -> tuple[float, float, float]:
        q = quads[qi]
        return (
            0.25 * sum(p[0] for p in q),
            0.25 * sum(p[1] for p in q),
            0.25 * sum(p[2] for p in q),
        )

    def _is_rev_or_ignore(qi: int) -> bool:
        return bool(
            quad_flags
            and 0 <= qi < len(quad_flags)
            and (quad_flags[qi]["direction"] == "reverse" or quad_flags[qi]["ai_ignore"])
        )

    branches: list[dict[str, Any]] = []
    for b_idx, line in enumerate(root.findall("edge-line"), 1):
        a = int(line.attrib["from"])
        b = int(line.attrib["to"])
        step = 1 if b >= a else -1
        interior = list(range(a, b + step, step))
        if not interior:
            continue
        if quad_flags:
            if _is_rev_or_ignore(interior[0]) or all(_is_rev_or_ignore(qi) for qi in interior):
                continue
        in_cands = incoming.get(a, [])
        out_cands = outgoing.get(b, [])
        # Prefer endpoints on the main loop when a branch node has multiple edges (e.g. liquorice B05 q466->q283).
        in_main = [c for c in in_cands if c in main_loop_set]
        out_main = [c for c in out_cands if c in main_loop_set]
        from_q = in_main[0] if in_main else (in_cands[0] if in_cands else None)
        to_q = out_main[0] if out_main else (out_cands[0] if out_cands else None)
        if main_loop_set and (from_q is None or to_q is None or from_q not in main_loop_set or to_q not in main_loop_set):
            continue
        if from_q is not None and _is_rev_or_ignore(from_q):
            continue
        if to_q is not None and _is_rev_or_ignore(to_q):
            continue
        # Reject unclimbable vertical cliff jumps (e.g. DrivelineJumpCut2 q17->q572: +30.4 m / +54 deg).
        if from_q is not None:
            fx, fy, fz = _quad_center(from_q)
            ix, iy, iz = _quad_center(interior[0])
            dy = iy - fy
            dxz = math.hypot(ix - fx, iz - fz)
            if dy > 4.0 and math.degrees(math.atan2(dy, max(dxz, 1e-4))) > 35.0:
                continue
        seq: list[int] = []
        if from_q is not None:
            seq.append(from_q)
        seq.extend(interior)
        if to_q is not None:
            seq.append(to_q)

        pts: list[dict[str, float]] = []
        for qi in seq:
            cx, cy, cz = _quad_center(qi)
            pts.append({"x": round(cx, 4), "y": round(cy, 4), "z": round(cz, 4), **(windows[qi] if windows else {})})
        branch_normals = [_quad_plane_normal(quads[qi]) for qi in seq]
        branches.append(
            {
                "id": b_idx,
                "fromQuad": seq[0],
                "toQuad": seq[-1],
                "quadIndices": seq,
                "points": pts,
                "normals": branch_normals,
            }
        )
    return branches


# Check structures that are not lines (check_manager.cpp:L40-L67); see parse_scene_cannons.
NON_LINE_CHECK_TAGS = frozenset({"cannon", "check-sphere", "check-cylinder", "goal"})


def _floats(raw: str, count: int) -> list[float]:
    vals = [float(v) for v in raw.replace(",", " ").split()]
    if len(vals) < count:
        raise ValueError(f"expected {count} numbers, got {raw!r}")
    return [round(v, 6) for v in vals[:count]]


def _road_normal_at(center: Vec3, quads: list[list[Vec3]]) -> list[float]:
    """Unit normal of the road quad under ``center`` (Graph::findRoadSector, check_line.cpp:L77-L81).

    Uses STK's height window around the quad (Graph::MIN/MAX_HEIGHT_TESTING = -1 / 5 m,
    graph.cpp:L44-L45); (0, 1, 0) when no quad matches.
    """
    best: Optional[list[float]] = None
    best_dy = float("inf")
    for q in quads:
        min_h = min(p[1] for p in q)
        max_h = max(p[1] for p in q)
        if center[1] - max_h > 5.0 or center[1] - min_h < -1.0:
            continue
        inside = True
        sign = 0.0
        for i in range(4):
            a, b = q[i], q[(i + 1) % 4]
            cross = (b[0] - a[0]) * (center[2] - a[2]) - (b[2] - a[2]) * (center[0] - a[0])
            if abs(cross) < 1e-9:
                continue
            if sign == 0.0:
                sign = cross
            elif cross * sign < 0.0:
                inside = False
                break
        if not inside:
            continue
        u = _sub(q[1], q[0])
        v = _sub(q[3], q[0])
        n = (u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0])
        n, length = _norm_len(n)
        if length < 1e-9:
            continue
        if n[1] < 0.0:
            n = (-n[0], -n[1], -n[2])
        dy = abs(center[1] - 0.5 * (min_h + max_h))
        if dy < best_dy:
            best_dy = dy
            best = [round(n[0], 6), round(n[1], 6), round(n[2], 6)]
    return best if best is not None else [0.0, 1.0, 0.0]


def _quad_plane_normal(q: list[Vec3]) -> list[float]:
    """Unit plane normal of one driveline quad (Quad::getNormal, src/tracks/drive_node.cpp:L81), p1-p0 x p3-p0.

    Which side it points to follows STK: minus the average of the triangle normals (p0 p1 p2) and (p0 p2 p3)
    (Graph::createQuad, src/tracks/graph.cpp:L603-L612), so a road that twists upside down points down. (0, 1, 0)
    for a degenerate quad.
    """
    u = _sub(q[1], q[0])
    v = _sub(q[3], q[0])
    n = (u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0])
    n, length = _norm_len(n)
    if length < 1e-9:
        return [0.0, 1.0, 0.0]
    a, b, c = u, _sub(q[2], q[0]), v
    stk = tuple(
        -((a[j] * b[k] - a[k] * b[j]) + (b[j] * c[k] - b[k] * c[j])) for j, k in ((1, 2), (2, 0), (0, 1))
    )
    if sum(n[i] * stk[i] for i in range(3)) < 0.0:
        n = (-n[0], -n[1], -n[2])
    # `+ 0.0` turns -0.0 into 0.0 so generated data has no negative zeros
    return [round(n[0], 4) + 0.0, round(n[1], 4) + 0.0, round(n[2], 4) + 0.0]


def parse_scene_cannons(scene_root: ET.Element, quads: list[list[Vec3]]) -> list[dict[str, Any]]:
    """Extract ``<cannon>`` check structures in canonical STK meters (check_cannon.cpp:L42-L57).

    ``id`` is the child's index inside ``<checks>``, i.e. the check structure index that networked cannon
    animations refer to. Start and target lines are kept in file order; reverse mode swaps them at runtime
    (CheckCannon.build). The curve keeps the Blender handles (``h1``/``h2``) for ipo.cpp:L147-L214.
    """
    checks_el = scene_root.find("checks")
    if checks_el is None:
        return []
    out: list[dict[str, Any]] = []
    for idx, el in enumerate(checks_el):
        if el.tag != "cannon":
            continue
        curve_el = el.find("curve")
        if curve_el is None:
            raise ValueError(f"<cannon> {idx} has no <curve> (check_cannon.cpp:L55-L57)")
        for key in ("p1", "p2", "target-p1", "target-p2"):
            if key not in el.attrib:
                raise ValueError(f"<cannon> {idx} is missing {key} (check_cannon.cpp:L51-L53)")
        p1 = _floats(el.attrib["p1"], 3)
        p2 = _floats(el.attrib["p2"], 3)
        t1 = _floats(el.attrib["target-p1"], 3)
        t2 = _floats(el.attrib["target-p2"], 3)
        points: list[list[float]] = []
        for pt in curve_el:
            c = _floats(pt.attrib["c"], 3)
            h1 = _floats(pt.attrib.get("h1", pt.attrib["c"]), 3)
            h2 = _floats(pt.attrib.get("h2", pt.attrib["c"]), 3)
            points.append(c + h1 + h2)
        mid_a = ((p1[0] + p2[0]) / 2, (p1[1] + p2[1]) / 2, (p1[2] + p2[2]) / 2)
        mid_b = ((t1[0] + t2[0]) / 2, (t1[1] + t2[1]) / 2, (t1[2] + t2[2]) / 2)
        out.append(
            {
                "id": idx,
                "p1": p1,
                "p2": p2,
                "target1": t1,
                "target2": t2,
                "normal": _road_normal_at(mid_a, quads),
                "targetNormal": _road_normal_at(mid_b, quads),
                "curve": {
                    "channel": curve_el.attrib.get("channel", "LocXYZ"),
                    "interpolation": curve_el.attrib.get("interpolation", "bezier"),
                    "extend": curve_el.attrib.get("extend", "const"),
                    "speed": round(float(curve_el.attrib.get("speed", "30")), 4),
                    "points": points,
                },
            }
        )
    return out


LAP_LINE_GROUND_PROBE_UP_M = 6.0  # downward probe starts this far above the quad edge's highest corner
LAP_LINE_GROUND_MAX_DELTA_M = 8.0  # a hit further than this from the quad edge is another surface: keep the quad height


LAP_LINE_MAX_WIDEN_M = 3.0  # most a synthesized lap line grows past each end of the first quad's start edge
ROAD_PROBE_STEP_M = 0.25
ROAD_PROBE_MAX_STEP_M = 0.3  # a height change above this between two probes is an edge or a wall, not the road
ROAD_END_BAND_M = 1.5  # floor under a line end within this of the line's height is the road (banked roads)


def road_reach(
    probe: Callable[[float, float, float], Optional[float]],
    start: Sequence[float],
    direction: tuple[float, float],
    cap: float = LAP_LINE_MAX_WIDEN_M,
) -> float:
    """Metres of continuous floor past ``start`` (STK x, y, z) along the XZ unit ``direction``, at most ``cap``.

    ``probe(x, y_from, z)`` returns the highest floor at or below ``y_from``. 0 when ``start`` is not over the road."""
    ground = probe(start[0], start[1] + ROAD_END_BAND_M, start[2])
    if ground is None or abs(ground - start[1]) > ROAD_END_BAND_M:
        return 0.0
    y, reach, d = ground, 0.0, ROAD_PROBE_STEP_M
    while d <= cap + 1e-9:
        hit = probe(start[0] + direction[0] * d, y + 1.0, start[2] + direction[1] * d)
        if hit is None or abs(hit - y) > ROAD_PROBE_MAX_STEP_M:
            break
        y, reach, d = hit, d, d + ROAD_PROBE_STEP_M
    return reach


def widen_lap_line_to_road(
    p1: list[float], p2: list[float], track_tris: Sequence[tuple[Vec3, Vec3, Vec3, str]]
) -> tuple[list[float], list[float]]:
    """Grow a ground-snapped lap line to the edges of the drivable road.

    STK's lap check is not a finite line: it accepts a kart anywhere on road within the first tenth of the track
    (check_lap.cpp:L56-L75). A line only as wide as the first quad let a kart pass beside it (waphin: road 13.3 m,
    line 12.2 m) and then no lap counted."""
    dx, dz = p2[0] - p1[0], p2[2] - p1[2]
    length = math.hypot(dx, dz)
    if length < 1e-6:
        return p1, p2
    ux, uz = dx / length, dz / length

    def probe(x: float, y_from: float, z: float) -> Optional[float]:
        hit = _raycast_down_stk(x, y_from, z, track_tris)
        return None if hit is None else hit[0]

    out = []
    for end, sign in ((p1, -1.0), (p2, 1.0)):
        reach = road_reach(probe, end, (sign * ux, sign * uz))
        out.append([round(end[0] + sign * ux * reach, 4), end[1], round(end[2] + sign * uz * reach, 4)])
    return out[0], out[1]


def floor_near_stk(
    x: float, y_ref: float, z: float, tris: Sequence[tuple[Vec3, Vec3, Vec3, str]]
) -> Optional[float]:
    """The floor a driveline height ``y_ref`` belongs to, or None.

    The highest surface within ROAD_END_BAND_M of ``y_ref`` (the top of a road slab), else the highest one below it,
    else the lowest one above. Taking the first hit under LAP_LINE_GROUND_PROBE_UP_M found ceilings, pipe roofs and
    overpasses instead."""
    hits: list[float] = []
    y_from = y_ref + LAP_LINE_GROUND_PROBE_UP_M
    while True:
        hit = _raycast_down_stk(x, y_from, z, tris)
        if hit is None or hit[0] < y_ref - LAP_LINE_GROUND_MAX_DELTA_M:
            break
        hits.append(hit[0])
        y_from = hit[0] - 1e-3
    for wanted in (lambda y: abs(y - y_ref) <= ROAD_END_BAND_M, lambda y: y < y_ref):
        found = [y for y in hits if wanted(y)]
        if found:
            return max(found)
    return min(hits, default=None)


def snap_lap_line_to_ground(
    p1: list[float], p2: list[float], track_tris: Sequence[tuple[Vec3, Vec3, Vec3, str]]
) -> tuple[list[float], list[float]]:
    """Move a synthesized lap line onto the road surface under its midpoint.

    ``<check-lap>`` carries no ``p1``/``p2`` (all 23 upstream ones), so the line is the first driveline quad's start
    edge. STK's own ``CheckLap::isTriggered`` is height-less (check_lap.cpp:L56-L75: distance down track < 10 % of the
    track and on road), but ``CheckManager.crossesCheckLine`` keeps the [-1 m, +4 m] ``CheckLine`` window
    (check_line.cpp:L86-L90). A quad plane can sit metres above the mesh a kart really drives on (altura-geohatia:
    quad edge y=102.08, road y=99.9, kart y=100.1), which put every kart under the window so the lap never counted.
    """
    mid_x, mid_z = 0.5 * (p1[0] + p2[0]), 0.5 * (p1[2] + p2[2])
    edge_y = 0.5 * (p1[1] + p2[1])
    floor = floor_near_stk(mid_x, edge_y, mid_z, track_tris)
    if floor is None or abs(floor - edge_y) > LAP_LINE_GROUND_MAX_DELTA_M:
        return p1, p2
    ground = round(floor, 4)
    return [p1[0], ground, p1[2]], [p2[0], ground, p2[2]]


def parse_scene_checkpoints(
    scene_root: ET.Element,
    quads: list[list[Vec3]],
    track_tris: Optional[Sequence[tuple[Vec3, Vec3, Vec3, str]]] = None,
) -> list[dict[str, Any]]:
    """Extract <checks> checkpoint lines in canonical STK meters.

    ``track_tris`` (STK-space collision triangles) opts in to snapping a synthesized lap line to the road
    (``snap_lap_line_to_ground``); built-in tracks leave it unset so their committed data stays byte-identical.
    """
    checks_el = scene_root.find("checks")
    if checks_el is None:
        return []
    out: list[dict[str, Any]] = []
    for idx, el in enumerate(checks_el):
        # Cannons, check-spheres and goals share the check index space but are not check lines
        # (check_manager.cpp:L40-L67); the index of every later line must still match STK's.
        if el.tag in NON_LINE_CHECK_TAGS:
            continue
        kind = el.attrib.get("kind", "activate")
        other_ids = [int(v) for v in el.attrib.get("other-ids", "").split() if v]
        same_group = [int(v) for v in el.attrib.get("same-group", "").split() if v]
        if "p1" in el.attrib and "p2" in el.attrib:
            min_h = round(float(el.attrib.get("min-height", "0")), 4)
            v1 = [round(float(v), 4) for v in el.attrib["p1"].split()[:3]]
            v2 = [round(float(v), 4) for v in el.attrib["p2"].split()[:3]]
            p1 = [v1[0], min_h, v1[1]] if len(v1) == 2 else v1
            p2 = [v2[0], min_h, v2[1]] if len(v2) == 2 else v2
        elif quads:
            p1 = [round(v, 4) for v in quads[0][0]]
            p2 = [round(v, 4) for v in quads[0][1]]
            if track_tris is not None and kind == "lap":
                p1, p2 = snap_lap_line_to_ground(p1, p2, track_tris)
                p1, p2 = widen_lap_line_to_road(p1, p2, track_tris)
        else:
            p1 = [0.0, 0.0, 0.0]
            p2 = [0.0, 0.0, 0.0]
        out.append(
            {
                "id": idx,
                "kind": kind,
                "otherIds": other_ids,
                "sameGroup": same_group,
                "p1": p1,
                "p2": p2,
            }
        )
    return out


def _raycast_down_stk(
    x: float,
    y_start: float,
    z: float,
    tris: Sequence[tuple[Vec3, Vec3, Vec3, str]],
) -> Optional[tuple[float, str]]:
    """Vertical downward raycast against STK triangles (Track::itemCommand, track.cpp:L2813-L2837)."""
    best_y: Optional[float] = None
    best_mat = ""
    for p0, p1, p2, mat in tris:
        if x < min(p0[0], p1[0], p2[0]) - 1e-5 or x > max(p0[0], p1[0], p2[0]) + 1e-5:
            continue
        if z < min(p0[2], p1[2], p2[2]) - 1e-5 or z > max(p0[2], p1[2], p2[2]) + 1e-5:
            continue
        d00 = (p1[0] - p0[0]) * (p2[2] - p0[2]) - (p1[2] - p0[2]) * (p2[0] - p0[0])
        if abs(d00) < 1e-9:
            continue
        u = ((x - p0[0]) * (p2[2] - p0[2]) - (z - p0[2]) * (p2[0] - p0[0])) / d00
        v = ((p1[0] - p0[0]) * (z - p0[2]) - (p1[2] - p0[2]) * (x - p0[0])) / d00
        if u >= -1e-5 and v >= -1e-5 and (u + v) <= 1.0 + 1e-5:
            hy = p0[1] + u * (p1[1] - p0[1]) + v * (p2[1] - p0[1])
            if hy <= y_start and (best_y is None or hy > best_y):
                best_y = hy
                best_mat = mat
    if best_y is None:
        return None
    return best_y, best_mat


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
    """(pos, hpr, scale) of ``child`` placed inside ``parent`` as one transform, hpr recovered from the matrix.

    Only valid when the parent scale is uniform (library nodes are placed with uniform scale).
    """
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
        # Rotate the basis vectors and re-extract Irrlicht Euler angles (getRotationDegrees).
        cols = [irr_rotate_vect(p_hpr, irr_rotate_vect(c_hpr, e)) for e in ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))]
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
        hpr = (math.degrees(rx) % 360.0, math.degrees(ry) % 360.0, math.degrees(rz) % 360.0)
    scl = (p_scl[0] * c_scl[0], p_scl[1] * c_scl[1], p_scl[2] * c_scl[2])
    return pos, hpr, scl


def _transform_sub_stk(sub: SpmSubmeshGeom, pos: Vec3, hpr: Vec3, scale: Vec3) -> SpmSubmeshGeom:
    """Scale, rotate and translate one submesh in STK space (Irrlicht order: R * (S * v) + T)."""
    out: list[Vec3] = []
    for vp in sub.positions_stk:
        s = (vp[0] * scale[0], vp[1] * scale[1], vp[2] * scale[2])
        r = irr_rotate_vect(hpr, s)
        out.append((r[0] + pos[0], r[1] + pos[1], r[2] + pos[2]))
    return dataclasses.replace(sub, positions_stk=out)


def _aabb_box_sub(meshes: Sequence[SpmSubmeshGeom], material: str) -> SpmSubmeshGeom:
    """12-triangle box over a model's bounding box (PhysicalObject MP_BOX, physical_object.cpp:L101)."""
    xs = [p[0] for m in meshes for p in m.positions_stk]
    ys = [p[1] for m in meshes for p in m.positions_stk]
    zs = [p[2] for m in meshes for p in m.positions_stk]
    x0, x1, y0, y1, z0, z1 = min(xs), max(xs), min(ys), max(ys), min(zs), max(zs)
    corners: list[Vec3] = [
        (x0, y0, z0), (x1, y0, z0), (x1, y1, z0), (x0, y1, z0),
        (x0, y0, z1), (x1, y0, z1), (x1, y1, z1), (x0, y1, z1),
    ]  # fmt: skip
    # Outward faces for STK (left-handed): convert_submesh_to_rbx flips the winding afterwards.
    quads = [(0, 3, 2, 1), (4, 5, 6, 7), (0, 1, 5, 4), (3, 7, 6, 2), (0, 4, 7, 3), (1, 2, 6, 5)]
    idx: list[int] = []
    for a, b, c, d in quads:
        idx.extend([a, b, c, a, c, d])
    return SpmSubmeshGeom(
        submesh_index=0,
        material_id=0,
        texture_1=material,
        texture_2="",
        positions_stk=corners,
        normals_stk=[(0.0, 1.0, 0.0)] * 8,
        uv1=[(0.0, 0.0)] * 8,
        indices_stk=idx,
        bbox_min_stk=(x0, y0, z0),
        bbox_max_stk=(x1, y1, z1),
    )


PHYSICS_ONLY_MATERIAL = "physics-only"
UNTEXTURED_MATERIAL = "untextured"


def _main_mesh_name(track_dir: Path, scene_root: ET.Element) -> str:
    track_el = scene_root.find("track")
    named = track_el.get("model", "") if track_el is not None else ""
    return named or f"{track_dir.name}_track.spm"


def load_material_flags(
    track_dir: Path, assets_root: Optional[Path], library_names: Sequence[str] = ()
) -> dict[str, Any]:
    """Merged materials.xml table: global textures < library < track (STK Material lookup order).

    A material is matched by the texture's full path (material_manager.cpp:L100-L124), and a model loads the file
    beside it when there is one (sp_mesh_loader.cpp:L147-L153). So the shared textures/materials.xml entry does not
    apply to a track that ships its own file of that name: the `usc19` add-on's own snow.png road is not slow snow.

    One exception to that rule (docs/divergences.md): a shared entry that rescues the kart (lava, sea, water: `reset`)
    stays in force for a track's own copy too, so a custom hazard texture cannot silently become solid ground.
    """
    table: dict[str, Any] = {}
    local = {f.name.lower() for f in track_dir.iterdir() if f.is_file()} if track_dir.is_dir() else set()
    sources: list[tuple[Path, set[str]]] = []
    if assets_root is not None:
        sources.append((assets_root / "textures" / "materials.xml", local))
        sources.extend((assets_root / "library" / n / "materials.xml", set()) for n in library_names)
    sources.append((track_dir / "materials.xml", set()))
    for src, shadowed in sources:
        if src.is_file():
            for m in parse_materials_xml(src):
                if m.name.lower() not in shadowed or m.reset or m.collision_reaction == "reset":
                    table[m.name.lower()] = m
    return table


def _combine_mode_cond(parent_cond: str, child_cond: str) -> str:
    if parent_cond and child_cond and parent_cond != child_cond:
        return f"({parent_cond}) && ({child_cond})"
    return parent_cond or child_cond


def collision_submeshes(
    track_dir: Path,
    scene_root: ET.Element,
    profile: TrackProfile,
    assets_root: Optional[Path],
    gate: Optional[str] = None,
) -> list[tuple[SpmSubmeshGeom, str]]:
    """Every physical triangle source as (STK-space submesh, collision material name), in emit order.

    Mirrors Track::convertTrackToBullet (track.cpp:L948-L1130): main mesh and every static-object
    under <track>, minus materials flagged ``ignore``; ``<object>`` and library children only
    when their interaction/shape creates a physics body.

    ``gate=None`` returns the always-present geometry (race-mode-gated objects excluded). ``gate="iseasteregg"``
    returns only the objects carrying that `if=` predicate (their collision is built into separate chunks that the
    server instantiates only in the matching race mode).
    """
    library_root = assets_root / "library" if assets_root is not None else None
    scene = resolve_scene(track_dir, scene_root, library_root, profile.ignored_libraries)
    lib_names = sorted(scene.library_children)
    mats = load_material_flags(track_dir, assets_root, lib_names)

    def ignored(texture: str) -> bool:
        flags = mats.get(texture.lower())
        if flags is None:
            return False
        # A `surface` material (water planes) goes to STK's effects-only mesh, never the physics mesh
        # (track.cpp:L1088-L1095). One that also rescues the kart stays: our rescue trigger is a collision hit.
        if flags.surface:
            return not (flags.reset or flags.collision_reaction == "reset")
        return bool(flags.ignore)

    out: list[tuple[SpmSubmeshGeom, str]] = []
    cache: dict[Path, Any] = {}

    def mesh_of(path: Path) -> Any:
        if path not in cache:
            cache[path] = read_spm_mesh(path)
        return cache[path]

    if gate is None:
        main = mesh_of(track_dir / _main_mesh_name(track_dir, scene_root))
        for sub in main.submeshes:
            if not ignored(sub.texture_1):
                out.append((sub, sub.texture_1 or UNTEXTURED_MATERIAL))

    def add_placed(placed: PlacedModel, pos: Vec3, hpr: Vec3, scl: Vec3, cond: Optional[str] = None) -> None:
        eff_cond = cond if cond is not None else placed.mode_cond
        if (eff_cond or None) != gate:
            return
        if placed.collide == "none" or placed.model in profile.non_collidable_models:
            return
        mesh = mesh_of(placed.source_dir / placed.model)
        override = profile.collision_material_override.get(placed.model)
        if placed.collide == "box":
            box = _aabb_box_sub(mesh.submeshes, PHYSICS_ONLY_MATERIAL)
            out.append((_transform_sub_stk(box, pos, hpr, scl), PHYSICS_ONLY_MATERIAL))
            return
        for sub in mesh.submeshes:
            if ignored(sub.texture_1):
                continue
            out.append((_transform_sub_stk(sub, pos, hpr, scl), override or sub.texture_1 or UNTEXTURED_MATERIAL))

    for placed in scene.track_models:
        add_placed(placed, placed.pos_stk, placed.hpr_deg, placed.scale)
    for node in scene.library_nodes:
        node_cond = node.get("mode_cond", "")
        for child in scene.library_children.get(node["name"], []):
            pos, hpr, scl = compose_stk_transforms(
                (node["pos_stk"], node["hpr_deg"], node["scale"]),
                (child.pos_stk, child.hpr_deg, child.scale),
            )
            add_placed(child, pos, hpr, scl, _combine_mode_cond(node_cond, child.mode_cond))
    return out


def _collect_track_collision_tris_stk(
    track_dir: Path,
    scene_root: ET.Element,
    profile: TrackProfile,
    assets_root: Optional[Path],
    include_gates: Sequence[str] = (),
) -> list[tuple[Vec3, Vec3, Vec3, str]]:
    """Collect all physical track triangles in canonical STK meter coordinates.

    ``include_gates`` adds race-mode-gated objects (e.g. ``"iseasteregg"``) that exist in the mode being placed for.
    """
    tris: list[tuple[Vec3, Vec3, Vec3, str]] = []
    sources = list(collision_submeshes(track_dir, scene_root, profile, assets_root))
    for gate_name in include_gates:
        sources.extend(collision_submeshes(track_dir, scene_root, profile, assets_root, gate=gate_name))
    for sub, material in sources:
        for k in range(0, len(sub.indices_stk) - 2, 3):
            tris.append(
                (
                    sub.positions_stk[sub.indices_stk[k]],
                    sub.positions_stk[sub.indices_stk[k + 1]],
                    sub.positions_stk[sub.indices_stk[k + 2]],
                    material,
                )
            )
    return tris


def parse_scene_items(
    scene_root: ET.Element,
    track_tris: Optional[Sequence[tuple[Vec3, Vec3, Vec3, str]]] = None,
    strict: bool = True,
    is_ctf: bool = False,
) -> list[dict[str, Any]]:
    """Extract track items from scene.xml (src/tracks/track.cpp:L2333-L2344, L2751-L2838; xml_node.cpp:L432)."""
    tag_map = {
        "item": "item",
        "banana": "banana",
        "small-nitro": "small-nitro",
        "big-nitro": "big-nitro",
        "nitro-small": "small-nitro",
        "nitro-big": "big-nitro",
        "bubblegum": "bubblegum",
    }
    items: list[dict[str, Any]] = []
    idx = 0
    for el in scene_root:
        # Easter eggs are only spawned in Easter Egg Hunt mode (track.cpp:L2782-L2787).
        if el.tag == "easter-egg":
            continue
        item_type = tag_map.get(el.tag)
        if not item_type:
            continue
        if _skip_for_forward_track(el):
            continue
        ctf = stk_bool(el.attrib.get("ctf"))
        if (is_ctf and not ctf) or (not is_ctf and ctf):
            continue
        idx += 1
        if "xyz" in el.attrib:
            sx, sy, sz = _floats(el.attrib["xyz"], 3)
        else:
            sx = float(el.attrib.get("x", "0"))
            # Default Y=1000 when omitted so drop raycast lands on track (track.cpp:L2771).
            sy = float(el.attrib.get("y", "1000"))
            sz = float(el.attrib.get("z", "0"))
        drop = stk_bool(el.attrib["drop"]) if "drop" in el.attrib else True
        if drop and track_tris is not None:
            hit = _raycast_down_stk(sx, sy + 0.1, sz, track_tris)
            if hit is None:
                if strict:
                    raise RuntimeError(f"Item #{idx} ({item_type}) at ({sx}, {sy}, {sz}) missed track ground")
                # Track::itemCommand (track.cpp:L2815-L2830): a missed ray leaves the item where it was placed.
            else:
                sy = hit[0]
        items.append(
            {
                "id": idx,
                "itemType": item_type,
                "pos": stk_to_rbx_pos(sx, sy, sz),
                "drop": drop,
            }
        )
    return items


def sanitize_tex_stem(tex: str) -> str:
    stem = Path(tex).stem
    return re.sub(r"[^A-Za-z0-9_]+", "_", stem).strip("_") or "submesh"


def _bake_untextured_vcolor_submesh(
    sub: SpmSubmeshGeom,
    part_name: str,
    vcolor_tex_dir: Optional[Path],
) -> tuple[SpmSubmeshGeom, Optional[list[int]], Optional[str]]:
    """Bake SPM vertex colors of an untextured submesh into either uniform RGB or a CC0 palette PNG."""
    if sub.texture_1 or not sub.vcolors_srgb:
        return sub, None, None
    vcols = sub.vcolors_srgb
    if all(c == (255, 255, 255) for c in vcols):
        return sub, None, None

    tri_colors: list[tuple[int, int, int]] = []
    idxs = sub.indices_stk
    for k in range(0, len(idxs) - 2, 3):
        c0 = vcols[idxs[k]]
        c1 = vcols[idxs[k + 1]]
        c2 = vcols[idxs[k + 2]]
        if c0 == c1 == c2:
            tri_colors.append(c0)
        else:
            tri_colors.append(
                (
                    (c0[0] + c1[0] + c2[0] + 1) // 3,
                    (c0[1] + c1[1] + c2[1] + 1) // 3,
                    (c0[2] + c1[2] + c2[2] + 1) // 3,
                )
            )
    if not tri_colors:
        return sub, None, None

    palette = sorted(set(tri_colors))
    if len(palette) == 1:
        return sub, list(palette[0]), None
    if vcolor_tex_dir is None:
        return sub, None, None

    cols = 1
    while cols * cols < len(palette):
        cols *= 2
    swatch = 8
    img_size = cols * swatch
    pixels: list[tuple[int, int, int, int]] = [(255, 255, 255, 255)] * (img_size * img_size)
    color_to_idx: dict[tuple[int, int, int], int] = {}
    for ci, (r, g, b) in enumerate(palette):
        color_to_idx[(r, g, b)] = ci
        row, col = ci // cols, ci % cols
        rgba = (r, g, b, 255)
        for py in range(row * swatch, (row + 1) * swatch):
            base = py * img_size + col * swatch
            for px_off in range(swatch):
                pixels[base + px_off] = rgba

    tex_name = f"{part_name.lower()}_vcol_cc0.png"
    vcolor_tex_dir.mkdir(parents=True, exist_ok=True)
    write_png(vcolor_tex_dir / tex_name, img_size, img_size, pixels)

    uv_by_ci = [
        ((ci % cols * swatch + 4.0) / img_size, (ci // cols * swatch + 4.0) / img_size)
        for ci in range(len(palette))
    ]
    new_pos: list[Vec3] = []
    new_norm: list[Vec3] = []
    new_uv: list[tuple[float, float]] = []
    new_idx: list[int] = []
    remap: dict[tuple[int, int], int] = {}
    for t_idx, col_rgb in enumerate(tri_colors):
        ci = color_to_idx[col_rgb]
        uv = uv_by_ci[ci]
        base = t_idx * 3
        for j in range(3):
            orig_v = idxs[base + j]
            key = (orig_v, ci)
            nv = remap.get(key)
            if nv is None:
                nv = len(new_pos)
                remap[key] = nv
                new_pos.append(sub.positions_stk[orig_v])
                new_norm.append(sub.normals_stk[orig_v])
                new_uv.append(uv)
            new_idx.append(nv)

    remapped = dataclasses.replace(
        sub,
        positions_stk=new_pos,
        normals_stk=new_norm,
        uv1=new_uv,
        indices_stk=new_idx,
    )
    return remapped, None, tex_name


def _uniform_vcolor_tint(sub: SpmSubmeshGeom) -> Optional[list[int]]:
    """Return [r, g, b] when a textured submesh carries a near-uniform non-white vertex-color tint."""
    if not sub.texture_1 or not sub.vcolors_srgb:
        return None
    vcols = sub.vcolors_srgb
    rs = [c[0] for c in vcols]
    gs = [c[1] for c in vcols]
    bs = [c[2] for c in vcols]
    if max(rs) - min(rs) > 8 or max(gs) - min(gs) > 8 or max(bs) - min(bs) > 8:
        return None
    n = len(vcols)
    avg_r = round(sum(rs) / n)
    avg_g = round(sum(gs) / n)
    avg_b = round(sum(bs) / n)
    if max(255 - avg_r, 255 - avg_g, 255 - avg_b) < 12:
        return None
    return [avg_r, avg_g, avg_b]


# Leaves painted only in greys carry wind weights for the `grass` shader, whatever shader the map gives them now.
GREY_PAINT_CHROMA = 16


def is_grey_paint(sub: SpmSubmeshGeom) -> bool:
    return all(max(c) - min(c) <= GREY_PAINT_CHROMA for c in sub.vcolors_srgb or [])


# A vertex colour this close to white leaves the texture as it is.
VCOLOR_WHITE_TOLERANCE = 12


def linear_tint_to_srgb(rgb: Sequence[float]) -> tuple[int, int, int]:
    """STK multiplies the (linear) texture colour by the raw vertex colour byte / 255 (sp_solid.frag, sp_alpha_test.frag,
    sp_transparent.frag); Roblox reads vertex colours and SurfaceAppearance.Color as sRGB, so the byte is re-encoded."""
    from .splat_baker import _linear_to_srgb_byte

    return tuple(_linear_to_srgb_byte(c / 255.0) for c in rgb)  # type: ignore[return-value]


def textured_vertex_tint(sub: SpmSubmeshGeom) -> Optional[list[tuple[int, int, int]]]:
    """Per-vertex sRGB tint of a textured submesh; None when its paint is (nearly) white everywhere."""
    if not sub.texture_1 or not sub.vcolors_srgb:
        return None
    if min(min(c) for c in sub.vcolors_srgb) >= 255 - VCOLOR_WHITE_TOLERANCE:
        return None
    encoded = {c: linear_tint_to_srgb(c) for c in set(sub.vcolors_srgb)}
    return [encoded[c] for c in sub.vcolors_srgb]


def _find_tex_in_dirs(name: str, search_dirs: Sequence[Path]) -> Optional[Path]:
    low = name.lower()
    for folder in search_dirs:
        if not folder.is_dir():
            continue
        direct = folder / name
        if direct.is_file():
            return direct
        for f in folder.iterdir():
            if f.is_file() and f.name.lower() == low:
                return f
    return None


def _export_spm_submeshes(
    spm_path: Path,
    out_glb_dir: Path,
    prefix: str,
    only_textures: Optional[Sequence[str]] = None,
    skip_textures: Optional[Sequence[str]] = None,
    vcolor_tex_dir: Optional[Path] = None,
    mats: Optional[dict[str, Any]] = None,
    tex_search_dirs: Optional[Sequence[Path]] = None,
    tile_oversized: bool = False,
    alpha_rows: Optional[Callable[[str], Optional[list[list[int]]]]] = None,
    max_triangles: Optional[int] = None,
    keep_vertex_colors: bool = False,
    repair_normals: Optional[list[str]] = None,
    placed_scale: float = 0.0,
    is_cutout: Optional[Callable[[str], bool]] = None,
    takes_tint: Optional[Callable[[str], bool]] = None,
) -> list[dict[str, Any]]:
    """``placed_scale`` (add-on placed models) is the largest instance scale: a mesh is tiled only when a placed copy
    would exceed the BasePart size cap."""
    mesh = read_spm_mesh(spm_path)

    def tiles_of(piece: RbxSubmeshGeom) -> list[tuple[tuple[int, int, int], RbxSubmeshGeom]]:
        if tile_oversized:
            return tile_oversized_submesh(piece)
        extent = max(piece.bbox_max_studs[a] - piece.bbox_min_studs[a] for a in range(3))
        if extent * placed_scale > ROBLOX_MAX_PART_SIZE_STUDS:
            return tile_oversized_submesh(piece, TILE_MAX_STUDS / placed_scale)
        return [((0, 0, 0), piece)]

    only_set = {t.lower() for t in only_textures} if only_textures is not None else None
    skip_set = {t.lower() for t in skip_textures} if skip_textures is not None else set()
    out_glb_dir.mkdir(parents=True, exist_ok=True)
    results: list[dict[str, Any]] = []
    for sub in mesh.submeshes:
        tl = sub.texture_1.lower()
        if only_set is not None and tl not in only_set:
            continue
        stem = sanitize_tex_stem(sub.texture_1)
        part_name = f"{prefix}_{sub.submesh_index:02d}_{stem}"
        # An untextured vertex-painted mesh keeps its colours on the mesh itself (STK draws it that way, sp_solid)
        painted = keep_vertex_colors and not sub.texture_1 and bool(sub.vcolors_srgb)
        gradient = painted and len(set(sub.vcolors_srgb or [])) > 1
        baked_sub, uniform_rgb, baked_tex = (
            (sub, None, None) if gradient else _bake_untextured_vcolor_submesh(sub, part_name, vcolor_tex_dir)
        )
        if painted and not gradient:
            uniform_rgb = list((sub.vcolors_srgb or [])[0])
        if baked_tex is None and vcolor_tex_dir is not None and mats is not None and tex_search_dirs is not None:
            mat = mats.get(tl)
            if mat is not None and mat.shader == "splatting":
                mask_name = mat.uv_two_tex or sub.texture_2
                mask_path = _find_tex_in_dirs(mask_name, tex_search_dirs) if mask_name else None
                layer_names = [
                    mat.tex_layer_2 or sub.texture_1,
                    mat.tex_layer_3 or sub.texture_1,
                    mat.tex_layer_4 or sub.texture_1,
                    mat.tex_layer_5 or sub.texture_1,
                ]
                layer_paths = [_find_tex_in_dirs(n, tex_search_dirs) for n in layer_names]
                if mask_path is not None and all(p is not None for p in layer_paths):
                    baked_sub, baked_tex = bake_splatting_submesh(
                        sub, part_name, mask_path, [p for p in layer_paths if p is not None], vcolor_tex_dir
                    )
            elif mat is not None and mat.shader == "decal" and mat.uv_two_tex and sub.uv2 is not None:
                base_path = _find_tex_in_dirs(sub.texture_1, tex_search_dirs) if sub.texture_1 else None
                decal_path = _find_tex_in_dirs(mat.uv_two_tex, tex_search_dirs)
                if base_path is not None and decal_path is not None:
                    baked_sub, baked_tex = bake_decal_submesh(sub, part_name, base_path, decal_path, vcolor_tex_dir)
        tint_rgb = _uniform_vcolor_tint(sub) if baked_tex is None and uniform_rgb is None else None
        sub_rbx = convert_submesh_to_rbx(baked_sub)
        sub_rbx = rebuild_opposed_normals(sub_rbx, repair_normals, max_opposed_ratio=0.15)
        wants_tint = keep_vertex_colors and baked_tex is None and (takes_tint is None or takes_tint(sub.texture_1))
        tints = textured_vertex_tint(sub) if wants_tint else None
        if gradient:
            sub_rbx = dataclasses.replace(sub_rbx, colors=list(sub.vcolors_srgb or []))
        elif tints is not None:
            sub_rbx = dataclasses.replace(sub_rbx, colors=tints)

        rows = alpha_rows(baked_tex or sub.texture_1) if alpha_rows is not None and sub_rbx.uv1 else None
        pieces = split_by_transparency(sub_rbx, rows) if rows is not None else [("", False, sub_rbx)]
        cutout = tints is not None and is_cutout is not None and is_cutout(sub.texture_1)
        if cutout and is_grey_paint(sub):
            tints, cutout = None, False
            pieces = [(name, flag, dataclasses.replace(piece, colors=None)) for name, flag, piece in pieces]
        tinted: list[tuple[str, bool, Optional[tuple[int, int, int]], RbxSubmeshGeom]] = []
        for cut_suffix, opaque_uvs, piece in pieces:
            if cutout and not opaque_uvs:
                groups = split_by_tint(piece)
                for n, (tint, group) in enumerate(groups, 1):
                    name = cut_suffix + (f"_c{n}" if len(groups) > 1 else "")
                    tinted.append((name, opaque_uvs, tint, dataclasses.replace(group, colors=None)))
            else:
                tinted.append((cut_suffix, opaque_uvs, None, piece))
        tiles = [
            (cut_suffix, opaque_uvs, tint, cell, tile, len(cells) > 1)
            for cut_suffix, opaque_uvs, tint, piece in tinted
            for cells in [tiles_of(piece)]
            for cell, tile in cells
        ]
        parts: list[tuple[str, bool, Optional[tuple[int, int, int]], int, bool, RbxSubmeshGeom]] = []
        for cut_suffix, opaque_uvs, tint, cell, tile, tiled in tiles:
            tile_suffix = cut_suffix + (f"_t{cell[0]}_{cell[1]}_{cell[2]}" if tiled else "")
            chunks = split_by_triangle_limit(tile, max_triangles) if max_triangles is not None else [tile]
            for n, chunk in enumerate(chunks, 1):
                # chunk 0 = not split (no suffix): names, and so uploaded glbs, stay as before
                number = n if len(chunks) > 1 else 0
                parts.append((tile_suffix + (f"_p{number}" if number else ""), opaque_uvs, tint, number, tiled, chunk))
        for tile_suffix, opaque_uvs, tint, chunk_number, was_tiled, tile_rbx in parts:
            tile_name = part_name + tile_suffix
            bmin = tile_rbx.bbox_min_studs
            bmax = tile_rbx.bbox_max_studs
            cx = 0.5 * (bmin[0] + bmax[0])
            cy = 0.5 * (bmin[1] + bmax[1])
            cz = 0.5 * (bmin[2] + bmax[2])
            size_studs = [
                round(bmax[0] - bmin[0], 4),
                round(bmax[1] - bmin[1], 4),
                round(bmax[2] - bmin[2], 4),
            ]
            glb_rel = ""
            if tl not in skip_set:
                centered_positions = [(p[0] - cx, p[1] - cy, p[2] - cz) for p in tile_rbx.positions_studs]
                cmin = (bmin[0] - cx, bmin[1] - cy, bmin[2] - cz)
                cmax = (bmax[0] - cx, bmax[1] - cy, bmax[2] - cz)
                centered_sub = dataclasses.replace(
                    tile_rbx,
                    positions_studs=centered_positions,
                    bbox_min_studs=cmin,
                    bbox_max_studs=cmax,
                )
                glb_name = f"{prefix.lower()}_{sub.submesh_index:02d}_{stem}{tile_suffix}.glb"
                glb_path = out_glb_dir / glb_name
                write_glb_scene(
                    [GlbNodeSpec(name=tile_name, translation_studs=(0.0, 0.0, 0.0), submeshes=[centered_sub])],
                    glb_path,
                    root_name=tile_name,
                )
                glb_rel = f"{out_glb_dir.as_posix().rstrip('/')}/{glb_name}"

            entry: dict[str, Any] = {
                "part_name": tile_name,
                "submesh_index": sub.submesh_index,
                "texture_1": baked_tex or sub.texture_1,
                "vertex_count": len(tile_rbx.positions_studs),
                "triangle_count": len(tile_rbx.indices_rbx) // 3,
                "world_center_studs": [round(cx, 5), round(cy, 5), round(cz, 5)],
                "size_studs": size_studs,
                "glb_file": glb_rel,
            }
            if chunk_number:
                entry["chunk"] = chunk_number
            if sub.uv1:
                span_uvs = tile_rbx.uv1 if (chunk_number or was_tiled) else sub.uv1
                us, vs = [uv[0] for uv in span_uvs], [uv[1] for uv in span_uvs]
                entry["uv_span"] = [round(max(us) - min(us), 4), round(max(vs) - min(vs), 4)]
                entry["sheet_cover"] = round(sheet_cover(tile_rbx.positions_studs, tile_rbx.indices_rbx), 3)
            if opaque_uvs:
                entry["opaque_uvs"] = True  # never samples a non-opaque texel: not a cutout (addon_sync)
            if uniform_rgb is not None:
                entry["vertex_color_rgb"] = uniform_rgb
            if gradient:
                entry["vertex_colors"] = True  # painted into the glb (COLOR_0)
            if tint is not None:
                entry["surface_tint"] = list(tint)  # SurfaceAppearance.Color of a cutout
            elif tints is not None:
                entry["textured_vertex_colors"] = True  # COLOR_0, multiplied with the texture
            if tint_rgb is not None:
                entry["vertex_color_tint"] = tint_rgb
            results.append(entry)
    return results


def sheet_cover(positions: Sequence[Vec3], indices: Sequence[int]) -> float:
    """Triangle area over the area of the two longest bounding-box sides: about 1 (or 2, both faces) for a filled sheet,
    near 0 for small pieces scattered through a large box."""
    if not positions:
        return 0.0
    sides = sorted(max(p[a] for p in positions) - min(p[a] for p in positions) for a in range(3))
    box = sides[1] * sides[2]
    if box <= 0.0:
        return 0.0
    area = 0.0
    for k in range(0, len(indices) - 2, 3):
        a, b, c = (positions[i] for i in indices[k : k + 3])
        u, v = _sub(b, a), _sub(c, a)
        area += 0.5 * math.hypot(u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0])
    return area / box


def _parse_vec3_attr(raw: str, default: tuple[float, float, float]) -> tuple[float, float, float]:
    parts = [float(v) for v in raw.strip().split()] if raw else []
    if len(parts) >= 3:
        return (parts[0], parts[1], parts[2])
    return default


def mesh_bounds(path: Path) -> Optional[tuple[Vec3, Vec3]]:
    """Bounding box of an .spm (physical_object.cpp:L288-L298 uses the mesh's own bounding box)."""
    if not path.is_file():
        return None
    mesh = read_spm_mesh(path)
    lo, hi = mesh.header_bbox_min_stk, mesh.header_bbox_max_stk
    if all(h > l for l, h in zip(lo, hi)):
        return tuple(lo), tuple(hi)  # type: ignore[return-value]
    if not mesh.submeshes:
        return None
    los = [sub.bbox_min_stk for sub in mesh.submeshes]
    his = [sub.bbox_max_stk for sub in mesh.submeshes]
    return (
        (min(v[0] for v in los), min(v[1] for v in los), min(v[2] for v in los)),
        (max(v[0] for v in his), max(v[1] for v in his), max(v[2] for v in his)),
    )


def parse_scene_track_objects(
    track_dir: Path,
    scene_root: ET.Element,
    library_root: Optional[Path] = None,
    ignored_libraries: frozenset[str] = frozenset(),
) -> tuple[list[dict[str, Any]], list[str]]:
    """Movers and movables for the TrackObjectWorld (see track_scene.resolve_track_objects)."""
    return resolve_track_objects(
        track_dir, scene_root, mesh_bounds, library_root=library_root, ignored_libraries=ignored_libraries
    )


def _instance_record(placed: PlacedModel) -> dict[str, Any]:
    return {
        "model": placed.model,
        "interaction": placed.interaction,
        "posStk": list(placed.pos_stk),
        "hprDeg": list(placed.hpr_deg),
        "scale": list(placed.scale),
        "visual": placed.visual,
        "lodGroup": placed.lod_group,
        "objectId": placed.object_id,
        "modeCond": placed.mode_cond,
    }


def _largest_placed_scale(models: Sequence[PlacedModel], model: str) -> float:
    """Largest scale component any instance of ``model`` is drawn at; a zero-scale (IPO) instance counts as 1
    (`addon_sync._track_visuals` sizes it at unit scale)."""
    largest = 0.0
    for placed in models:
        if placed.model != model:
            continue
        axes = [abs(c) for c in placed.scale]
        largest = max(largest, max(axes), 1.0 if min(axes) <= 1e-4 else 0.0)
    return largest or 1.0


def export_track_glbs(
    track_dir: Path,
    out_glb_dir: Path,
    only_textures: Optional[Sequence[str]] = None,
    include_aux: bool = False,
    library_root: Optional[Path] = None,
    profile: Optional[TrackProfile] = None,
    assets_root: Optional[Path] = None,
    vcolor_tex_dir: Optional[Path] = None,
    snap_lap_line: bool = False,
    alpha_rows: Optional[Callable[[str], Optional[list[list[int]]]]] = None,
    max_triangles: Optional[int] = None,
    keep_vertex_colors: bool = False,
    repair_normals: Optional[list[str]] = None,
    tile_aux: bool = False,
    is_cutout: Optional[Callable[[str], bool]] = None,
    takes_tint: Optional[Callable[[str], bool]] = None,
) -> dict[str, Any]:
    """Export track `.spm` submeshes (+ placed models & library meshes) to centered `.glb` files.

    ``library_root`` defaults to ``<assets_root>/library``; pass ``assets_root`` so the global
    ``textures/materials.xml`` participates in collision (STK material lookup order).
    """
    track_id = track_dir.name
    profile = profile or get_profile(track_id)
    if library_root is None and assets_root is not None:
        library_root = assets_root / "library"
    scene_root = ET.parse(track_dir / "scene.xml").getroot()
    main_name = _main_mesh_name(track_dir, scene_root)
    mats = load_material_flags(track_dir, assets_root)
    tex_search_dirs: list[Path] = [track_dir]
    if vcolor_tex_dir is not None:
        tex_search_dirs.insert(0, vcolor_tex_dir)
    if assets_root is not None:
        tex_search_dirs.append(assets_root / "textures")
    skip_tex = sorted(profile.invisible_textures) if only_textures is None else []
    sub_reports = _export_spm_submeshes(
        track_dir / main_name,
        out_glb_dir,
        prefix="Submesh",
        only_textures=only_textures,
        skip_textures=skip_tex,
        vcolor_tex_dir=vcolor_tex_dir,
        mats=mats,
        tex_search_dirs=tex_search_dirs,
        alpha_rows=alpha_rows,
        tile_oversized=True,
        max_triangles=max_triangles,
        keep_vertex_colors=keep_vertex_colors,
        repair_normals=repair_normals,
        is_cutout=is_cutout,
        takes_tint=takes_tint,
    )
    # Keep already-uploaded glb file names (profile.glb_name_overrides) stable.
    for sp in sub_reports:
        override = profile.glb_name_overrides.get(sp["part_name"])
        if override and sp["glb_file"]:
            old_glb = Path(sp["glb_file"])
            new_glb = out_glb_dir / override
            if old_glb.exists() and old_glb != new_glb:
                new_glb.write_bytes(old_glb.read_bytes())
                sp["glb_file"] = f"{out_glb_dir.as_posix().rstrip('/')}/{override}"

    scene = resolve_scene(track_dir, scene_root, library_root, profile.ignored_libraries)
    aux_meshes: list[dict[str, Any]] = []
    aux_instances: list[dict[str, Any]] = []
    lib_meshes: list[dict[str, Any]] = []
    lib_proxies: list[dict[str, Any]] = []

    if include_aux:
        if profile.aux_models is not None:
            aux_specs = list(profile.aux_models)
        else:
            seen_models: dict[str, str] = {}
            for placed in scene.track_models:
                if placed.visual and placed.model not in seen_models:
                    seen_models[placed.model] = "Aux" + camel_prefix(placed.model)
            aux_specs = list(seen_models.items())
        aux_names = {m for m, _ in aux_specs}
        for aux_spm, aux_prefix in aux_specs:
            p = track_dir / aux_spm
            if p.exists():
                parts = _export_spm_submeshes(
                    p, out_glb_dir, prefix=aux_prefix, skip_textures=skip_tex if profile.material_culling else [],
                    vcolor_tex_dir=vcolor_tex_dir, mats=mats, tex_search_dirs=tex_search_dirs, alpha_rows=alpha_rows,
                    max_triangles=max_triangles,
                    keep_vertex_colors=keep_vertex_colors,
                    repair_normals=repair_normals,
                    is_cutout=is_cutout,
                    takes_tint=takes_tint,
                    placed_scale=_largest_placed_scale(scene.track_models, aux_spm) if tile_aux else 0.0,
                )
                for sp in parts:
                    sp["model"] = aux_spm
                    sp["prefix"] = aux_prefix
                aux_meshes.extend(parts)
        for placed in scene.track_models:
            # the soccer ball / puck mesh is exported (and uploaded) but placed by SoccerBallPresenter, not here
            if placed.model in aux_names and not placed.soccer_ball:
                aux_instances.append(_instance_record(placed))

    if library_root is not None:
        exported: dict[tuple[str, str], list[str]] = {}
        for lname in sorted(scene.library_children):
            first_visual = True
            for child in scene.library_children[lname]:
                if not child.visual or (lname, child.model) in exported:
                    continue
                prefix = f"Lib_{lname}" if first_visual else f"Lib_{lname}_{camel_prefix(child.model)}"
                first_visual = False
                parts = _export_spm_submeshes(
                    child.source_dir / child.model,
                    out_glb_dir,
                    prefix=prefix,
                    vcolor_tex_dir=vcolor_tex_dir,
                    mats=mats,
                    tex_search_dirs=tex_search_dirs,
                    alpha_rows=alpha_rows,
                    max_triangles=max_triangles,
                    keep_vertex_colors=keep_vertex_colors,
                    repair_normals=repair_normals,
                    is_cutout=is_cutout,
                    takes_tint=takes_tint,
                )
                for sp in parts:
                    sp["library_name"] = lname
                    sp["model"] = child.model
                lib_meshes.extend(parts)
                exported[(lname, child.model)] = [sp["part_name"] for sp in parts]
        for node in scene.library_nodes:
            for child in scene.library_children.get(node["name"], []):
                if not child.visual:
                    continue
                lod = {"library_name": node["name"], "model": child.model}
                lib_proxies.append(
                    {
                        "index": node["index"],
                        "library_name": node["name"],
                        "id": node["id"],
                        "model": child.model,
                        "posStk": list(node["pos_stk"]),
                        "hprDeg": list(node["hpr_deg"]),
                        "scale": list(node["scale"]),
                        "childPosStk": list(child.pos_stk),
                        "childHprDeg": list(child.hpr_deg),
                        "childScale": list(child.scale),
                        "objectId": f"Lib_{node['index']:03d}_{child.object_id}" if child.object_id else "",
                        "modeCond": _combine_mode_cond(node.get("mode_cond", ""), child.mode_cond),
                        **lod,
                    }
                )

    is_arena_track = not has_driveline(track_dir)
    if is_arena_track:
        # Battle / soccer arenas have no driveline (no quads.xml / graph.xml): starts come from the scene's
        # <start> elements and the race-only data (driveline, checkpoints, cannons) is neutral.
        quads, main_loop, driveline_branches = [], [], []
        start_transforms, driveline_centers, driveline_normals, (min_x, max_x, min_z, max_z) = _arena_start_data(
            track_dir, scene_root
        )
    else:
        quads = _parse_quads(track_dir / "quads.xml")
        main_loop = _parse_main_loop_quad_indices(track_dir / "graph.xml", len(quads))
        windows = _quad_height_windows(track_dir / "quads.xml")
        quad_flags = _quad_flags(track_dir / "quads.xml")
        driveline_branches = _parse_graph_branches(track_dir / "graph.xml", quads, windows, quad_flags)
        start_transforms = compute_start_transforms(quads, main_loop, scene_root)

        driveline_centers = []
        driveline_normals = []
        min_x, max_x = float("inf"), float("-inf")
        min_z, max_z = float("inf"), float("-inf")
        for qi in main_loop:
            q = quads[qi]
            cx = 0.25 * sum(p[0] for p in q)
            cy = 0.25 * sum(p[1] for p in q)
            cz = 0.25 * sum(p[2] for p in q)
            driveline_centers.append({"x": round(cx, 4), "y": round(cy, 4), "z": round(cz, 4), **windows[qi]})
            driveline_normals.append(_quad_plane_normal(q))
        # Include ALL quads (main loop + shortcut branches) in minimapBounds
        for q in quads:
            for p in q:
                min_x = min(min_x, p[0])
                max_x = max(max_x, p[0])
                min_z = min(min_z, p[2])
                max_z = max(max_z, p[2])

    pad = 24.0
    min_x -= pad
    max_x += pad
    min_z -= pad
    max_z += pad
    span = max(max_x - min_x, max_z - min_z)
    mid_x = 0.5 * (min_x + max_x)
    mid_z = 0.5 * (min_z + max_z)

    track_tris = _collect_track_collision_tris_stk(track_dir, scene_root, profile, assets_root)
    items = parse_scene_items(scene_root, track_tris=track_tris, strict=track_id == "sandtrack")
    # An arena's <checks> hold goal lines (and an unused lap line), not race checkpoints.
    checkpoints = (
        []
        if is_arena_track
        else parse_scene_checkpoints(scene_root, quads, track_tris if snap_lap_line else None)
    )
    # Road height under every main-loop quad centre: only the add-on lap-walk validator reads it (not emitted).
    driveline_ground_y: list[Optional[float]] = []
    for c in driveline_centers:
        g = floor_near_stk(c["x"], c["y"], c["z"], track_tris)
        driveline_ground_y.append(
            round(g, 4) if g is not None and abs(g - c["y"]) <= LAP_LINE_GROUND_MAX_DELTA_M else None
        )
    cannons = parse_scene_cannons(scene_root, quads)
    track_objects, object_notes = parse_scene_track_objects(
        track_dir, scene_root, library_root=library_root, ignored_libraries=profile.ignored_libraries
    )
    action_triggers = resolve_action_triggers(
        track_dir, scene_root, library_root=library_root, ignored_libraries=profile.ignored_libraries
    )
    sfx_emitters = resolve_sfx_emitters(
        track_dir, scene_root, library_root=library_root, ignored_libraries=profile.ignored_libraries
    )
    billboards = resolve_billboards(
        track_dir, scene_root, library_root=library_root, ignored_libraries=profile.ignored_libraries
    )
    # Checkpoint lines can extend past the padded driveline box (e.g. volcano_island's lap line); grow the
    # square only when needed so bounds of tracks whose checkpoints already fit stay unchanged.
    half = 0.5 * span
    lo_x, hi_x, lo_z, hi_z = mid_x - half, mid_x + half, mid_z - half, mid_z + half
    for chk in checkpoints:
        for p in (chk["p1"], chk["p2"]):
            lo_x, hi_x = min(lo_x, p[0]), max(hi_x, p[0])
            lo_z, hi_z = min(lo_z, p[2]), max(hi_z, p[2])
    span = max(hi_x - lo_x, hi_z - lo_z)
    mid_x, mid_z = 0.5 * (lo_x + hi_x), 0.5 * (lo_z + hi_z)
    lowest_y = min((min(t[0][1], t[1][1], t[2][1]) for t in track_tris), default=0.0)
    void_reset = profile.void_reset_y_m if profile.void_reset_y_m is not None else math.floor(lowest_y) - 50.0

    return {
        "track_id": track_id,
        "submeshes": sub_reports,
        "auxMeshes": aux_meshes,
        "auxInstances": aux_instances,
        "libraryMeshes": lib_meshes,
        "libraryProxies": lib_proxies,
        "startTransforms": start_transforms,
        "drivelineQuadCenters": driveline_centers,
        "drivelineQuadNormals": driveline_normals,
        "drivelineBranches": driveline_branches,
        "checkpoints": checkpoints,
        "drivelineGroundY": driveline_ground_y,
        "cannons": cannons,
        "trackObjects": track_objects,
        "actionTriggers": action_triggers,
        "sfxEmitters": sfx_emitters,
        "billboards": billboards,
        "minimapBounds": {
            "minX": round(mid_x - span * 0.5, 4),
            "maxX": round(mid_x + span * 0.5, 4),
            "minZ": round(mid_z - span * 0.5, 4),
            "maxZ": round(mid_z + span * 0.5, 4),
            "range": round(span, 4),
        },
        "items": items,
        "voidResetYMeters": void_reset,
        "unsupported": scene.unsupported
        + [f"nested library {n}" for n in scene.nested_libraries]
        + object_notes,
    }


def _arena_start_data(
    track_dir: Path, scene_root: ET.Element
) -> tuple[list[dict[str, Any]], list[dict[str, float]], list[list[float]], tuple[float, float, float, float]]:
    """Start transforms + a neutral loop "driveline" + bounds for a track without quads.xml (arena / soccer).

    Starts are the scene's ``<start x y z h>`` elements in STK space (``yawStkRad`` = heading in radians, same
    convention as ``compute_start_transforms``); battle karts spawn 0.1 m above the point
    (``default-start`` upwards-distance, track.cpp:L2042-L2056). The runtime never follows this loop: arena AI
    uses navmesh.xml. It exists so the race-only code paths (progress, minimap) always have points to read.
    """
    starts: list[dict[str, Any]] = []
    for i, el in enumerate(scene_root.findall("start")):
        x, y, z = float(el.get("x", "0")), float(el.get("y", "0")), float(el.get("z", "0"))
        starts.append(
            {
                "slot": i,
                "quadIndex": -1,
                "posStk": [round(x, 4), round(y + 0.1, 4), round(z, 4)],
                "yawStkRad": round(math.radians(float(el.get("h", "0"))), 6),
            }
        )
    if not starts:
        raise ValueError(f"{track_dir.name}: arena without <start> elements")
    xs = [s["posStk"][0] for s in starts]
    zs = [s["posStk"][2] for s in starts]
    nav = track_dir / "navmesh.xml"
    if nav.is_file():
        from .navmesh import parse_navmesh

        verts = parse_navmesh(nav)["vertices"]
        xs += [v[0] for v in verts]
        zs += [v[2] for v in verts]
    min_x, max_x, min_z, max_z = min(xs), max(xs), min(zs), max(zs)
    cx, cz = 0.5 * (min_x + max_x), 0.5 * (min_z + max_z)
    y0 = starts[0]["posStk"][1]
    half = 0.25 * max(max_x - min_x, max_z - min_z)
    ring = [(1, 0), (0, 1), (-1, 0), (0, -1)]
    centers = [{"x": round(cx + dx * half, 4), "y": y0, "z": round(cz + dz * half, 4)} for dx, dz in ring]
    return starts, centers, [[0.0, 1.0, 0.0] for _ in centers], (min_x, max_x, min_z, max_z)


def _build_road_grid(
    col_subs: Sequence[tuple[SpmSubmeshGeom, str]],
    mats: dict[str, Any],
    cell_m: float = 8.0,
) -> dict[tuple[int, int], list[tuple[Vec3, Vec3, Vec3]]]:
    """2D XZ spatial grid of upward-facing full-speed road triangles in STK space."""
    grid: dict[tuple[int, int], list[tuple[Vec3, Vec3, Vec3]]] = defaultdict(list)
    for sub, mat in col_subs:
        mf = mats.get(mat.lower())
        if mf is not None and (mf.max_speed_fraction < 1.0 or mf.reset or mf.ignore):
            continue
        pos = sub.positions_stk
        idxs = sub.indices_stk
        for k in range(0, len(idxs) - 2, 3):
            p0, p1, p2 = pos[idxs[k]], pos[idxs[k + 1]], pos[idxs[k + 2]]
            e1 = (p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2])
            e2 = (p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2])
            nx = e1[1] * e2[2] - e1[2] * e2[1]
            ny = e1[2] * e2[0] - e1[0] * e2[2]
            nz = e1[0] * e2[1] - e1[1] * e2[0]
            nlen = math.sqrt(nx * nx + ny * ny + nz * nz)
            if nlen <= 1e-6 or (ny / nlen) <= 0.35:
                continue
            ix0 = math.floor(min(p0[0], p1[0], p2[0]) / cell_m)
            ix1 = math.floor(max(p0[0], p1[0], p2[0]) / cell_m)
            iz0 = math.floor(min(p0[2], p1[2], p2[2]) / cell_m)
            iz1 = math.floor(max(p0[2], p1[2], p2[2]) / cell_m)
            tri = (p0, p1, p2)
            for ix in range(ix0, ix1 + 1):
                for iz in range(iz0, iz1 + 1):
                    grid[(ix, iz)].append(tri)
    return grid


def _road_y_above(
    x: float,
    y: float,
    z: float,
    road_grid: dict[tuple[int, int], list[tuple[Vec3, Vec3, Vec3]]],
    cell_m: float = 8.0,
) -> Optional[float]:
    """Return road Y if an upward-facing full-speed road lies within [-0.05, 1.0] m vertically of (x, y, z)."""
    tris = road_grid.get((math.floor(x / cell_m), math.floor(z / cell_m)))
    if not tris:
        return None
    best_hy: Optional[float] = None
    best_dist = float("inf")
    for p0, p1, p2 in tris:
        if x < min(p0[0], p1[0], p2[0]) - 1e-4 or x > max(p0[0], p1[0], p2[0]) + 1e-4:
            continue
        if z < min(p0[2], p1[2], p2[2]) - 1e-4 or z > max(p0[2], p1[2], p2[2]) + 1e-4:
            continue
        d00 = (p1[0] - p0[0]) * (p2[2] - p0[2]) - (p1[2] - p0[2]) * (p2[0] - p0[0])
        if abs(d00) < 1e-9:
            continue
        u = ((x - p0[0]) * (p2[2] - p0[2]) - (z - p0[2]) * (p2[0] - p0[0])) / d00
        v = ((p1[0] - p0[0]) * (z - p0[2]) - (p1[2] - p0[2]) * (x - p0[0])) / d00
        if u >= -1e-4 and v >= -1e-4 and (u + v) <= 1.0 + 1e-4:
            hy = p0[1] + u * (p1[1] - p0[1]) + v * (p2[1] - p0[1])
            dy = hy - y
            if -0.05 <= dy <= 1.0 and abs(dy) < best_dist:
                best_dist = abs(dy)
                best_hy = hy
    return best_hy


def _excise_buried_slow_triangles(
    sub: SpmSubmeshGeom,
    road_grid: dict[tuple[int, int], list[tuple[Vec3, Vec3, Vec3]]],
    max_depth: int = 3,
    max_edge_m: float = 2.5,
) -> SpmSubmeshGeom:
    """Adaptively subdivide and drop slowdown triangles buried beneath full-speed road surfaces."""
    if not road_grid or not sub.indices_stk:
        return sub
    pos = list(sub.positions_stk)
    norms = list(sub.normals_stk)
    uvs = list(sub.uv1)
    edge_mid: dict[tuple[int, int], int] = {}
    kept_indices: list[int] = []

    def is_buried(pt: Vec3) -> bool:
        return _road_y_above(pt[0], pt[1], pt[2], road_grid) is not None

    def get_mid(a: int, b: int) -> int:
        key = (a, b) if a < b else (b, a)
        existing = edge_mid.get(key)
        if existing is not None:
            return existing
        pa, pb = pos[a], pos[b]
        na, nb = norms[a], norms[b]
        ua, ub = uvs[a], uvs[b]
        idx = len(pos)
        pos.append((0.5 * (pa[0] + pb[0]), 0.5 * (pa[1] + pb[1]), 0.5 * (pa[2] + pb[2])))
        nx, ny, nz = 0.5 * (na[0] + nb[0]), 0.5 * (na[1] + nb[1]), 0.5 * (na[2] + nb[2])
        nlen = math.sqrt(nx * nx + ny * ny + nz * nz)
        norms.append((nx / nlen, ny / nlen, nz / nlen) if nlen > 1e-9 else (0.0, 1.0, 0.0))
        uvs.append((0.5 * (ua[0] + ub[0]), 0.5 * (ua[1] + ub[1])))
        edge_mid[key] = idx
        return idx

    def process(i0: int, i1: int, i2: int, depth: int) -> None:
        p0, p1, p2 = pos[i0], pos[i1], pos[i2]
        c = ((p0[0] + p1[0] + p2[0]) / 3.0, (p0[1] + p1[1] + p2[1]) / 3.0, (p0[2] + p1[2] + p2[2]) / 3.0)
        b0, b1, b2, bc = is_buried(p0), is_buried(p1), is_buried(p2), is_buried(c)
        if b0 and b1 and b2 and bc:
            return
        m01 = (0.5 * (p0[0] + p1[0]), 0.5 * (p0[1] + p1[1]), 0.5 * (p0[2] + p1[2]))
        m12 = (0.5 * (p1[0] + p2[0]), 0.5 * (p1[1] + p2[1]), 0.5 * (p1[2] + p2[2]))
        m20 = (0.5 * (p2[0] + p0[0]), 0.5 * (p2[1] + p0[1]), 0.5 * (p2[2] + p0[2]))
        if not (b0 or b1 or b2 or bc or is_buried(m01) or is_buried(m12) or is_buried(m20)):
            kept_indices.extend((i0, i1, i2))
            return
        longest = max(math.dist(p0, p1), math.dist(p1, p2), math.dist(p2, p0))
        if depth < max_depth and longest > max_edge_m:
            a = get_mid(i0, i1)
            b = get_mid(i1, i2)
            c_idx = get_mid(i2, i0)
            process(i0, a, c_idx, depth + 1)
            process(a, i1, b, depth + 1)
            process(c_idx, b, i2, depth + 1)
            process(a, b, c_idx, depth + 1)
            return
        if bc or (int(b0) + int(b1) + int(b2) >= 2):
            return
        kept_indices.extend((i0, i1, i2))

    idxs = sub.indices_stk
    for k in range(0, len(idxs) - 2, 3):
        process(idxs[k], idxs[k + 1], idxs[k + 2], 0)
    return dataclasses.replace(sub, positions_stk=pos, normals_stk=norms, uv1=uvs, indices_stk=kept_indices)


def _split_connected_components(
    tri_list: list[tuple[int, int, int]],
    pos: Sequence[Vec3],
) -> list[list[tuple[int, int, int]]]:
    """Split triangles in one cell into vertex-connected components (separates opposite embankments)."""
    if len(tri_list) <= 1:
        return [tri_list] if tri_list else []
    q_to_tris: dict[tuple[float, float, float], list[int]] = defaultdict(list)
    tri_keys: list[tuple[tuple[float, float, float], tuple[float, float, float], tuple[float, float, float]]] = []
    for t_idx, (i0, i1, i2) in enumerate(tri_list):
        ks = (
            (round(pos[i0][0], 3), round(pos[i0][1], 3), round(pos[i0][2], 3)),
            (round(pos[i1][0], 3), round(pos[i1][1], 3), round(pos[i1][2], 3)),
            (round(pos[i2][0], 3), round(pos[i2][1], 3), round(pos[i2][2], 3)),
        )
        tri_keys.append(ks)
        for k in ks:
            q_to_tris[k].append(t_idx)

    visited = [False] * len(tri_list)
    components: list[list[tuple[int, int, int]]] = []
    for start in range(len(tri_list)):
        if visited[start]:
            continue
        visited[start] = True
        queue = [start]
        comp_indices: list[int] = []
        head = 0
        while head < len(queue):
            cur = queue[head]
            head += 1
            comp_indices.append(cur)
            for k in tri_keys[cur]:
                for nb in q_to_tris[k]:
                    if not visited[nb]:
                        visited[nb] = True
                        queue.append(nb)
        comp_indices.sort()
        components.append([tri_list[idx] for idx in comp_indices])
    return components


def _is_tri_road_near_stk(
    p0: Vec3,
    p1: Vec3,
    p2: Vec3,
    quad_centers_stk: Sequence[tuple[float, ...]],
    road_dist_m: float,
    road_dist_sq: float,
    y_pad_m: float = 3.0,
) -> bool:
    """True if triangle bbox (in Roblox studs) overlaps any driveline quad within ``road_dist_m``."""
    min_x = min(p0[0], p1[0], p2[0]) * METERS_PER_STUD
    max_x = max(p0[0], p1[0], p2[0]) * METERS_PER_STUD
    min_y = min(p0[1], p1[1], p2[1]) * METERS_PER_STUD - y_pad_m
    max_y = max(p0[1], p1[1], p2[1]) * METERS_PER_STUD + y_pad_m
    min_z = min(-p0[2], -p1[2], -p2[2]) * METERS_PER_STUD
    max_z = max(-p0[2], -p1[2], -p2[2]) * METERS_PER_STUD
    for q in quad_centers_stk:
        qx = q[0]
        qz = q[-1]
        if qx < min_x - road_dist_m or qx > max_x + road_dist_m:
            continue
        if qz < min_z - road_dist_m or qz > max_z + road_dist_m:
            continue
        if len(q) >= 3 and (q[1] < min_y or q[1] > max_y):
            continue
        cx = min(max(qx, min_x), max_x)
        cz = min(max(qz, min_z), max_z)
        if (qx - cx) ** 2 + (qz - cz) ** 2 <= road_dist_sq:
            return True
    return False


def _subdivide_near_driveline_tris(
    pos: list[Vec3],
    idxs: Sequence[int],
    quad_centers_stk: Sequence[tuple[float, ...]],
    road_dist_m: float = 14.0,
    max_edge_studs: float = 16.0,
    max_depth: int = 3,
    hard_edge_studs: float = 1500.0,
    hard_max_depth: int = 8,
) -> list[tuple[int, int, int]]:
    """Midpoint-subdivide oversized triangles overlapping the driveline corridor (and any edge over 1500 studs)."""
    road_dist_sq = road_dist_m * road_dist_m
    edge_mid: dict[tuple[int, int], int] = {}
    out: list[tuple[int, int, int]] = []

    def get_mid(a: int, b: int) -> int:
        key = (a, b) if a < b else (b, a)
        existing = edge_mid.get(key)
        if existing is not None:
            return existing
        pa, pb = pos[a], pos[b]
        idx = len(pos)
        pos.append((0.5 * (pa[0] + pb[0]), 0.5 * (pa[1] + pb[1]), 0.5 * (pa[2] + pb[2])))
        edge_mid[key] = idx
        return idx

    def process(i0: int, i1: int, i2: int, depth: int) -> None:
        p0, p1, p2 = pos[i0], pos[i1], pos[i2]
        longest = max(math.dist(p0, p1), math.dist(p1, p2), math.dist(p2, p0))
        # Roblox rejects an EditableMesh larger than 2048 studs on any axis: always split such huge ground triangles.
        if longest > hard_edge_studs and depth < hard_max_depth:
            a = get_mid(i0, i1)
            b = get_mid(i1, i2)
            c = get_mid(i2, i0)
            process(i0, a, c, depth + 1)
            process(a, i1, b, depth + 1)
            process(c, b, i2, depth + 1)
            process(a, b, c, depth + 1)
            return
        if depth < max_depth:
            if longest > max_edge_studs and _is_tri_road_near_stk(
                p0, p1, p2, quad_centers_stk, road_dist_m, road_dist_sq
            ):
                a = get_mid(i0, i1)
                b = get_mid(i1, i2)
                c = get_mid(i2, i0)
                process(i0, a, c, depth + 1)
                process(a, i1, b, depth + 1)
                process(c, b, i2, depth + 1)
                process(a, b, c, depth + 1)
                return
        out.append((i0, i1, i2))

    for k in range(0, len(idxs) - 2, 3):
        process(idxs[k], idxs[k + 1], idxs[k + 2], 0)
    return out


def _split_large_floor_group(
    tri_list: list[tuple[int, int, int]],
    pos: Sequence[Vec3],
    max_tris: int = 24,
) -> list[list[tuple[int, int, int]]]:
    """Recursively bisect large floor patches along their widest XZ axis for compact V-HACD chunks."""
    if len(tri_list) <= max_tris:
        return [tri_list]
    xs = [(pos[i0][0] + pos[i1][0] + pos[i2][0]) / 3.0 for i0, i1, i2 in tri_list]
    zs = [(pos[i0][2] + pos[i1][2] + pos[i2][2]) / 3.0 for i0, i1, i2 in tri_list]
    span_x = max(xs) - min(xs)
    span_z = max(zs) - min(zs)
    key_fn = (
        (lambda idx: (pos[tri_list[idx][0]][0] + pos[tri_list[idx][1]][0] + pos[tri_list[idx][2]][0]) / 3.0)
        if span_x >= span_z
        else (lambda idx: (pos[tri_list[idx][0]][2] + pos[tri_list[idx][1]][2] + pos[tri_list[idx][2]][2]) / 3.0)
    )
    order = sorted(range(len(tri_list)), key=key_fn)
    mid = len(order) // 2
    left = [tri_list[i] for i in order[:mid]]
    right = [tri_list[i] for i in order[mid:]]
    return _split_large_floor_group(left, pos, max_tris) + _split_large_floor_group(right, pos, max_tris)


def _extrude_floor_chunk_studs(
    local_world: Sequence[Vec3],
    chunk_tris: Sequence[int],
    thickness: float,
) -> tuple[list[Vec3], list[int]]:
    """Extrude an upward-facing floor patch downward into a watertight closed solid."""
    if thickness <= 0.0 or not chunk_tris:
        return list(local_world), list(chunk_tris)

    weld_map: dict[tuple[float, float, float], int] = {}
    welded_verts: list[Vec3] = []
    vert_remap: list[int] = []
    for v in local_world:
        key = (round(v[0], 4), round(v[1], 4), round(v[2], 4))
        idx = weld_map.get(key)
        if idx is None:
            idx = len(welded_verts)
            weld_map[key] = idx
            welded_verts.append(v)
        vert_remap.append(idx)

    welded_tris: list[tuple[int, int, int]] = []
    edge_counts: dict[tuple[int, int], int] = defaultdict(int)
    for k in range(0, len(chunk_tris) - 2, 3):
        a = vert_remap[chunk_tris[k] - 1]
        b = vert_remap[chunk_tris[k + 1] - 1]
        c = vert_remap[chunk_tris[k + 2] - 1]
        if a == b or b == c or c == a:
            continue
        welded_tris.append((a, b, c))
        edge_counts[(a, b)] += 1
        edge_counts[(b, c)] += 1
        edge_counts[(c, a)] += 1

    if not welded_tris:
        return list(local_world), list(chunk_tris)

    is_manifold = all(cnt == 1 for cnt in edge_counts.values())
    if is_manifold:
        n = len(welded_verts)
        out_verts = list(welded_verts) + [(v[0], v[1] - thickness, v[2]) for v in welded_verts]
        out_tris: list[int] = []
        for a, b, c in welded_tris:
            out_tris.extend((a + 1, b + 1, c + 1))
            out_tris.extend((c + 1 + n, b + 1 + n, a + 1 + n))
        for u, v in edge_counts:
            if (v, u) not in edge_counts:
                out_tris.extend((u + 1, u + 1 + n, v + 1 + n))
                out_tris.extend((u + 1, v + 1 + n, v + 1))
        return out_verts, out_tris

    # Non-manifold fallback (overlapping planks): extrude each triangle into an isolated 6-vert prism.
    out_verts = []
    out_tris = []
    for a, b, c in welded_tris:
        base = len(out_verts)
        p0, p1, p2 = welded_verts[a], welded_verts[b], welded_verts[c]
        out_verts.extend(
            [
                p0,
                p1,
                p2,
                (p0[0], p0[1] - thickness, p0[2]),
                (p1[0], p1[1] - thickness, p1[2]),
                (p2[0], p2[1] - thickness, p2[2]),
            ]
        )
        out_tris.extend(
            [
                base + 1, base + 2, base + 3,
                base + 6, base + 5, base + 4,
                base + 1, base + 4, base + 5,
                base + 1, base + 5, base + 2,
                base + 2, base + 5, base + 6,
                base + 2, base + 6, base + 3,
                base + 3, base + 6, base + 4,
                base + 3, base + 4, base + 1,
            ]
        )
    return out_verts, out_tris


def _chunk_submesh_per_material(
    sub_rbx: SpmSubmeshGeom,
    material_name: str,
    all_quad_centers_stk: Sequence[tuple[float, ...]],
    rules: Optional[ChunkRules] = None,
    is_slowdown: bool = False,
) -> list[dict[str, Any]]:
    """Split ONE material submesh into spatial + normal-band convex-safe collision chunks."""
    rules = rules if rules is not None else get_profile("sandtrack").chunk_rules
    mat_lower = material_name.lower()
    stem = sanitize_tex_stem(material_name)
    single_chunk = mat_lower in rules.single_chunk
    split_bands = rules.split_bands is None or mat_lower in rules.split_bands
    zoned = rules.zoned_cells.get(mat_lower)
    if zoned is None and rules.zone_everything and not single_chunk:
        zoned = rules.zone_default
    if is_slowdown and rules.split_slowdown_components and zoned is not None:
        zoned = (min(zoned[0], 12.0), min(zoned[1] or 4.0, 4.0), zoned[2], zoned[3])
    near_dist_sq = rules.near_dist_m * rules.near_dist_m
    road_dist_m = 10.0
    road_dist_sq = road_dist_m * road_dist_m
    cells: dict[tuple[int, int, int, int, int, int], list[tuple[int, int, int]]] = defaultdict(list)
    fine_floor_keys: set[tuple[int, int, int, int, int, int]] = set()
    fine_split_keys: set[tuple[int, int, int, int, int, int]] = set()

    pos = list(sub_rbx.positions_studs)
    orig_vert_count = len(pos)
    if rules.zone_everything and not single_chunk and all_quad_centers_stk:
        tri_iter = _subdivide_near_driveline_tris(pos, sub_rbx.indices_rbx, all_quad_centers_stk)
    else:
        idxs = sub_rbx.indices_rbx
        tri_iter = [(idxs[k], idxs[k + 1], idxs[k + 2]) for k in range(0, len(idxs) - 2, 3)]

    for i0, i1, i2 in tri_iter:
        p0, p1, p2 = pos[i0], pos[i1], pos[i2]
        e1 = (p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2])
        e2 = (p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2])
        nx = e1[1] * e2[2] - e1[2] * e2[1]
        ny = e1[2] * e2[0] - e1[0] * e2[2]
        nz = e1[0] * e2[1] - e1[1] * e2[0]
        nlen = math.sqrt(nx * nx + ny * ny + nz * nz)
        e3 = (p2[0] - p1[0], p2[1] - p1[1], p2[2] - p1[2])
        max_edge = max(
            math.sqrt(e1[0] * e1[0] + e1[1] * e1[1] + e1[2] * e1[2]),
            math.sqrt(e2[0] * e2[0] + e2[1] * e2[1] + e2[2] * e2[2]),
            math.sqrt(e3[0] * e3[0] + e3[1] * e3[1] + e3[2] * e3[2]),
        )
        if nlen < 1e-3 or (max_edge > 1e-6 and (nlen / max_edge) < rules.min_altitude_studs):
            continue
        nny = ny / nlen
        was_sub = i0 >= orig_vert_count or i1 >= orig_vert_count or i2 >= orig_vert_count
        road_near = (
            rules.zone_everything
            and not single_chunk
            and zoned is not None
            and _is_tri_road_near_stk(p0, p1, p2, all_quad_centers_stk, road_dist_m, road_dist_sq)
        )
        floor_thresh = 0.55 if (road_near or was_sub) else 0.35
        band = (0 if nny > floor_thresh else (1 if nny >= -0.35 else 2)) if split_bands else 0
        # Split opposing walls (left vs right tunnel wall) into separate normal quadrants
        wdir = (int((math.atan2(nz, nx) + math.pi) / (math.pi * 0.5)) % 4) if band == 1 else 0

        cx_studs = (p0[0] + p1[0] + p2[0]) / 3.0
        cy_studs = (p0[1] + p1[1] + p2[1]) / 3.0
        cz_studs = (p0[2] + p1[2] + p2[2]) / 3.0
        if single_chunk:
            key = (0, band, wdir, 0, 0, 0)
        elif zoned is not None:
            near_xz, near_y, far_xz, far_y = zoned
            if rules.zone_everything and was_sub and band != 0:
                cell_xz = min(near_xz, 8.0)
                cell_y = min(near_y or 4.0, 4.0)
                key = (
                    -1,
                    band,
                    wdir,
                    math.floor(cx_studs / cell_xz),
                    math.floor(cy_studs / cell_y),
                    math.floor(cz_studs / cell_xz),
                )
                if rules.split_concave_bands:
                    fine_split_keys.add(key)
            elif rules.zone_everything and band == 0 and (road_near or was_sub):
                cell_xz = min(near_xz, 12.0)
                cell_y = min(near_y or 4.0, 4.0)
                key = (
                    -1,
                    band,
                    wdir,
                    math.floor(cx_studs / cell_xz),
                    math.floor(cy_studs / cell_y),
                    math.floor(cz_studs / cell_xz),
                )
                fine_floor_keys.add(key)
                fine_split_keys.add(key)
            else:
                cx_m = cx_studs * METERS_PER_STUD
                cz_m = -cz_studs * METERS_PER_STUD
                near = any(
                    (cx_m - q[0]) ** 2 + (cz_m - q[-1]) ** 2 <= near_dist_sq for q in all_quad_centers_stk
                )
                cell_xz, cell_y = (near_xz, near_y) if near else (far_xz, far_y)
                key = (
                    0 if near else 1,
                    band,
                    wdir,
                    math.floor(cx_studs / cell_xz),
                    math.floor(cy_studs / cell_y) if cell_y else 0,
                    math.floor(cz_studs / cell_xz),
                )
                if rules.split_concave_bands and near:
                    fine_split_keys.add(key)
        else:
            cell = rules.cell_by_material.get(mat_lower, rules.default_cell)
            key = (0, band, wdir, math.floor(cx_studs / cell), 0, math.floor(cz_studs / cell))
        cells[key].append((i0, i1, i2))

    chunks: list[dict[str, Any]] = []
    for key in sorted(cells.keys()):
        raw_tris = cells[key]
        is_fine_floor = key in fine_floor_keys
        is_fine_split = key in fine_split_keys
        should_split = (is_slowdown and rules.split_slowdown_components) or (is_fine_split and len(raw_tris) > 1)
        groups = _split_connected_components(raw_tris, pos) if should_split else [raw_tris]
        if is_fine_split:
            groups = [
                sub_grp for grp in groups for sub_grp in _split_large_floor_group(grp, pos, max_tris=rules.max_floor_tris)
            ]
        for tri_list in groups:
            remap: dict[int, int] = {}
            local_world: list[Vec3] = []
            chunk_tris: list[int] = []
            for i0, i1, i2 in tri_list:
                for orig in (i0, i1, i2):
                    if orig not in remap:
                        remap[orig] = len(local_world) + 1
                        local_world.append(pos[orig])
                    chunk_tris.append(remap[orig])
            if is_fine_floor and rules.extrude_floor_thickness_studs > 0.0:
                local_world, chunk_tris = _extrude_floor_chunk_studs(
                    local_world, chunk_tris, rules.extrude_floor_thickness_studs
                )
            xs = [v[0] for v in local_world]
            ys = [v[1] for v in local_world]
            zs = [v[2] for v in local_world]
            cx = 0.5 * (min(xs) + max(xs))
            cy = 0.5 * (min(ys) + max(ys))
            cz = 0.5 * (min(zs) + max(zs))
            verts_flat: list[float] = []
            for vx, vy, vz in local_world:
                verts_flat.extend([round(vx - cx, 4), round(vy - cy, 4), round(vz - cz, 4)])
            chunks.append(
                {
                    "material": material_name,
                    "materialStem": stem,
                    "center": [round(cx, 4), round(cy, 4), round(cz, 4)],
                    "verts": verts_flat,
                    "tris": chunk_tris,
                }
            )
    return chunks


NO_ROUTE_CELL_STUDS = 2.5  # collision cell of a track with neither quads.xml nor navmesh.xml (divergences.md)


def build_track_collision_chunks(
    track_dir: Path,
    profile: Optional[TrackProfile] = None,
    assets_root: Optional[Path] = None,
) -> list[dict[str, Any]]:
    """Build strictly per-material collision chunks for every physical surface of the track."""
    profile = profile or get_profile(track_dir.name)
    if has_driveline(track_dir):
        quads = _parse_quads(track_dir / "quads.xml")
    else:
        # Arena / soccer: the navmesh quads describe the playable area (no driveline exists).
        from .navmesh import parse_navmesh

        nav = parse_navmesh(track_dir / "navmesh.xml") if (track_dir / "navmesh.xml").is_file() else None
        quads = [[nav["vertices"][i] for i in q] for q in nav["quads"]] if nav else []
    all_quad_centers = [
        (0.25 * sum(p[0] for p in q), 0.25 * sum(p[1] for p in q), 0.25 * sum(p[2] for p in q)) for q in quads
    ]
    scene_root = ET.parse(track_dir / "scene.xml").getroot()
    library_root = assets_root / "library" if assets_root is not None else None
    scene = resolve_scene(track_dir, scene_root, library_root, profile.ignored_libraries)
    mats = load_material_flags(track_dir, assets_root, sorted(scene.library_children))
    rules = profile.chunk_rules
    if not all_quad_centers:
        # An arena with no driveline and no navmesh: a kart can be anywhere, so nothing is "far from the road". With
        # the far cells (80 studs) the-plains' curved fence was a few chunks whose hulls covered 3,300 studs of grass.
        cell = NO_ROUTE_CELL_STUDS
        rules = dataclasses.replace(rules, zone_default=(cell, rules.zone_default[1], cell, rules.zone_default[3]))
    col_subs = collision_submeshes(track_dir, scene_root, profile, assets_root)
    road_grid = _build_road_grid(col_subs, mats) if profile.chunk_rules.excise_buried_slowdown else None
    chunks: list[dict[str, Any]] = []
    # Race-mode-gated objects (`if="isEasterEgg"`, `if="isNotCTF"`, etc.): one extra chunk set per
    # distinct predicate present in the track, tagged `modeCond`.
    tagged: list[tuple[SpmSubmeshGeom, str, str]] = [(s_, m_, "") for s_, m_ in col_subs]
    scene_gates: set[str] = {p.mode_cond for p in scene.track_models if p.mode_cond}
    for node in scene.library_nodes:
        nc = node.get("mode_cond", "")
        for child in scene.library_children.get(node["name"], []):
            comb = _combine_mode_cond(nc, child.mode_cond)
            if comb:
                scene_gates.add(comb)
    for gate_name in sorted(scene_gates | set(MODE_GATED_CONDITIONS)):
        for s_, m_ in collision_submeshes(track_dir, scene_root, profile, assets_root, gate=gate_name):
            tagged.append((s_, m_, gate_name))
    for sub, material, gate_name in tagged:
        mf = mats.get(material.lower())
        is_slowdown = bool(mf is not None and mf.max_speed_fraction < 1.0)
        if is_slowdown and road_grid is not None:
            sub = _excise_buried_slow_triangles(sub, road_grid)
        if not sub.indices_stk:
            continue
        sub_rbx = convert_submesh_to_rbx(sub)
        made = _chunk_submesh_per_material(
            sub_rbx,
            material,
            all_quad_centers,
            rules,
            is_slowdown=is_slowdown,
        )
        if gate_name:
            for ch in made:
                ch["modeCond"] = gate_name
        chunks.extend(made)
    return chunks


def emit_track_collision_lua(
    chunks: Sequence[dict[str, Any]],
    out_lua: Path,
    revision: str,
    track_id: str = "sandtrack",
    lua_dir: str = "src/server/trackdata",
) -> None:
    """Emit ``<Id>CollisionData.lua`` with per-material spatial + normal-band chunks."""
    lines: list[str] = [
        "--!strict",
        f"-- {lua_dir}/{track_module_name(track_id)}CollisionData.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        f"-- AUTO-GENERATED per-material collision chunks for {track_id} (rev {revision}).",
        "",
        "export type CollisionChunk = {",
        "\tmaterial: string,",
        "\tmaterialStem: string,",
        "\tcenter: { number },",
        "\tverts: { number },",
        "\ttris: { number },",
        "}",
        "",
        "local chunks: { CollisionChunk } = {",
    ]
    if any(ch.get("modeCond") for ch in chunks):
        # Only tracks with race-mode-gated objects carry the field (other tracks' generated files stay unchanged).
        end_of_type = lines.index("}", lines.index("export type CollisionChunk = {"))
        lines.insert(end_of_type, '	modeCond: string?, -- race-mode `if=` gate, e.g. "iseasteregg"')
    for ch in chunks:
        c = ch["center"]
        verts_s = ", ".join(str(v) for v in ch["verts"])
        tris_s = ", ".join(str(t) for t in ch["tris"])
        lines.append("\t{")
        lines.append(f'\t\tmaterial = "{ch["material"]}",')
        lines.append(f'\t\tmaterialStem = "{ch["materialStem"]}",')
        lines.append(f"\t\tcenter = {{ {c[0]}, {c[1]}, {c[2]} }},")
        lines.append(f"\t\tverts = {{ {verts_s} }},")
        lines.append(f"\t\ttris = {{ {tris_s} }},")
        if ch.get("modeCond"):
            lines.append(f'\t\tmodeCond = "{ch["modeCond"]}",')
        lines.append("\t},")
    lines.extend(["}", "", "return table.freeze(chunks)", ""])
    out_lua.parent.mkdir(parents=True, exist_ok=True)
    out_lua.write_text("\n".join(lines), encoding="utf-8")


def verify_canonical_transforms(report: dict[str, Any], chunks: Sequence[dict[str, Any]]) -> None:
    """Assert canonical STK<->Roblox transform agreement across chunks, items, driveline, starts, and checks."""
    chunk_tris_stk: list[tuple[Vec3, Vec3, Vec3, str]] = []
    for ch in chunks:
        mat = ch["material"]
        if not mat:
            raise AssertionError("Collision chunk missing material")
        cx, cy, cz = ch["center"]
        v = ch["verts"]
        t = ch["tris"]
        pts_stk = [
            ((cx + v[i]) * METERS_PER_STUD, (cy + v[i + 1]) * METERS_PER_STUD, -(cz + v[i + 2]) * METERS_PER_STUD)
            for i in range(0, len(v), 3)
        ]
        for k in range(0, len(t), 3):
            chunk_tris_stk.append((pts_stk[t[k] - 1], pts_stk[t[k + 1] - 1], pts_stk[t[k + 2] - 1], mat))

    for it in report["items"]:
        if it.get("drop") is False:
            continue
        rx, ry, rz = it["pos"]
        sx, sy, sz = rx * METERS_PER_STUD, ry * METERS_PER_STUD, -rz * METERS_PER_STUD
        hit = _raycast_down_stk(sx, sy + 0.05, sz, chunk_tris_stk)
        if hit is None:
            # Upstream leaves an item whose drop ray misses everything at its authored position
            # (track.cpp:L2813-L2837, "can not be dropped onto terrain - position unchanged").
            report.setdefault("ungroundedItems", []).append(it["id"])
            continue
        if abs(sy - hit[0]) > 0.05:
            raise AssertionError(
                f"Item #{it['id']} ({it['itemType']}) at STK=({sx},{sy},{sz}) not grounded on collision chunks: hit={hit}"
            )

    mb = report["minimapBounds"]
    for pt in report["drivelineQuadCenters"]:
        if not (mb["minX"] <= pt["x"] <= mb["maxX"] and mb["minZ"] <= pt["z"] <= mb["maxZ"]):
            raise AssertionError(f"Main driveline point {pt} outside minimapBounds {mb}")
    for br in report.get("drivelineBranches", []):
        for pt in br["points"]:
            if not (mb["minX"] <= pt["x"] <= mb["maxX"] and mb["minZ"] <= pt["z"] <= mb["maxZ"]):
                raise AssertionError(f"Branch driveline point {pt} outside minimapBounds {mb}")
    for st in report["startTransforms"]:
        p = st["posStk"]
        if not (mb["minX"] <= p[0] <= mb["maxX"] and mb["minZ"] <= p[2] <= mb["maxZ"]):
            raise AssertionError(f"Start transform {st} outside minimapBounds {mb}")
    for chk in report.get("checkpoints", []):
        for p in (chk["p1"], chk["p2"]):
            if not (mb["minX"] <= p[0] <= mb["maxX"] and mb["minZ"] <= p[2] <= mb["maxZ"]):
                raise AssertionError(f"Checkpoint {chk} outside minimapBounds {mb}")


def track_module_name(track_id: str) -> str:
    """``black_forest`` -> ``BlackForest`` (module stem; ``<stem>Data`` / ``<stem>CollisionData``)."""
    return "".join(part.capitalize() for part in track_id.split("_"))


def emit_track_data_lua(
    report: dict[str, Any],
    out_lua: Path,
    revision: str,
    profile: Optional[TrackProfile] = None,
    display_name: Optional[str] = None,
    extra_lines: Sequence[str] = (),
    lua_dir: str = "src/shared/track",
) -> None:
    """Emit pure-Luau ``<Id>Data.lua`` with start transforms, driveline, items, and bounds."""
    profile = profile or get_profile(report["track_id"])
    mod = track_module_name(report["track_id"]) + "Data"
    void_reset = profile.void_reset_y_m if profile.void_reset_y_m is not None else report["voidResetYMeters"]
    name = display_name or profile.display_name or report["track_id"]
    lines: list[str] = [
        "--!strict",
        f"-- {lua_dir}/{mod}.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        f"-- AUTO-GENERATED by tools/stk2rbx/track_emit.py (METERS_PER_STUD = {METERS_PER_STUD}, rev {revision}).",
        "",
        "local SandtrackData = {}",
        "",
        f'SandtrackData.trackId = "{report["track_id"]}"',
        f'SandtrackData.name = "{name}"',
        f"SandtrackData.voidResetYMeters = {float(void_reset)}",
        f"SandtrackData.drivelineWidthM = {float(profile.driveline_width_m)}",
        "SandtrackData.drivelineClosedLoop = true",
        *extra_lines,
        "",
        "SandtrackData.startTransforms = table.freeze({",
    ]
    for st in report["startTransforms"]:
        p = st["posStk"]
        lines.append(
            f"\t{{ slot = {st['slot']}, pos = {{ x = {p[0]}, y = {p[1]}, z = {p[2]} }}, yawRad = {st['yawStkRad']} }},"
        )
    lines.append("})")
    lines.append("")

    mb = report["minimapBounds"]
    lines.append("SandtrackData.minimapBounds = table.freeze({")
    lines.append(f"\tminX = {mb['minX']},")
    lines.append(f"\tmaxX = {mb['maxX']},")
    lines.append(f"\tminZ = {mb['minZ']},")
    lines.append(f"\tmaxZ = {mb['maxZ']},")
    lines.append(f"\trange = {mb['range']},")
    lines.append("})")
    lines.append("")

    lines.append("SandtrackData.drivelineQuadCenters = table.freeze({")
    for pt in report["drivelineQuadCenters"]:
        lines.append(f"\ttable.freeze({{ x = {pt['x']}, y = {pt['y']}, z = {pt['z']} }}),")
    lines.append("})")
    lines.append("")

    # Unit road-plane normal per main-loop quad, parallel to drivelineQuadCenters (rescue pose tilt,
    # linear_world.cpp:L854-L868).
    lines.append("SandtrackData.drivelineQuadNormals = table.freeze({")
    for nrm in report.get("drivelineQuadNormals", []):
        lines.append(f"\ttable.freeze({{ x = {nrm[0]}, y = {nrm[1]}, z = {nrm[2]} }}),")
    lines.append("})")
    lines.append("")

    lines.append("SandtrackData.drivelineBranches = table.freeze({")
    for br in report.get("drivelineBranches", []):
        lines.append("\ttable.freeze({")
        lines.append(f"\t\tfromQuad = {br['fromQuad']},")
        lines.append(f"\t\ttoQuad = {br['toQuad']},")
        lines.append("\t\tpoints = table.freeze({")
        for pt in br["points"]:
            lines.append(f"\t\t\ttable.freeze({{ x = {pt['x']}, y = {pt['y']}, z = {pt['z']} }}),")
        lines.append("\t\t}),")
        lines.append("\t\tnormals = table.freeze({")
        for nrm in br.get("normals", []):
            lines.append(f"\t\t\ttable.freeze({{ x = {nrm[0]}, y = {nrm[1]}, z = {nrm[2]} }}),")
        lines.append("\t\t}),")
        lines.append("\t}),")
    lines.append("})")
    lines.append("")

    lines.append("SandtrackData.checkpoints = table.freeze({")
    for chk in report.get("checkpoints", []):
        oids = ", ".join(str(v) for v in chk["otherIds"])
        sgrp = ", ".join(str(v) for v in chk["sameGroup"])
        p1 = chk["p1"]
        p2 = chk["p2"]
        lines.append("\ttable.freeze({")
        lines.append(f'\t\tid = {chk["id"]},')
        lines.append(f'\t\tkind = "{chk["kind"]}",')
        lines.append(f"\t\totherIds = table.freeze({{ {oids} }}),")
        lines.append(f"\t\tsameGroup = table.freeze({{ {sgrp} }}),")
        lines.append(f"\t\tp1 = table.freeze({{ x = {p1[0]}, y = {p1[1]}, z = {p1[2]} }}),")
        lines.append(f"\t\tp2 = table.freeze({{ x = {p2[0]}, y = {p2[1]}, z = {p2[2]} }}),")
        lines.append("\t}),")
    lines.append("})")
    lines.append("")

    cannons = report.get("cannons", [])
    if cannons:
        # Emitted only for tracks that have cannons so committed data of other tracks stays byte-identical.
        def nums(vals: Sequence[float]) -> str:
            return "table.freeze({ " + ", ".join(repr(float(v)) for v in vals) + " })"

        lines.append("SandtrackData.cannons = table.freeze({")
        for cn in cannons:
            cv = cn["curve"]
            lines.append("\ttable.freeze({")
            lines.append(f'\t\tid = {cn["id"]},')
            for key in ("p1", "p2", "target1", "target2", "normal", "targetNormal"):
                lines.append(f"\t\t{key} = {nums(cn[key])},")
            lines.append("\t\tcurve = table.freeze({")
            lines.append(f'\t\t\tchannel = "{cv["channel"]}",')
            lines.append(f'\t\t\tinterpolation = "{cv["interpolation"]}",')
            lines.append(f'\t\t\textend = "{cv["extend"]}",')
            lines.append(f'\t\t\tspeed = {float(cv["speed"])},')
            lines.append("\t\t\tpoints = table.freeze({")
            for pt in cv["points"]:
                lines.append(f"\t\t\t\t{nums(pt)},")
            lines.append("\t\t\t}),")
            lines.append("\t\t}),")
            lines.append("\t}),")
        lines.append("})")
        lines.append("")

    track_objects = report.get("trackObjects", [])
    if track_objects:
        # Only emitted for tracks with movers / movables so other tracks' data stays byte-identical.
        def fnums(vals: Sequence[float]) -> str:
            return "table.freeze({ " + ", ".join(repr(float(v)) for v in vals) + " })"

        lines.append("SandtrackData.trackObjects = table.freeze({")
        for obj in track_objects:
            lines.append("\ttable.freeze({")
            lines.append(f'\t\tid = "{obj["id"]}",')
            lines.append(f'\t\tkind = "{obj["kind"]}",')
            lines.append(f'\t\tshape = "{obj["shape"]}",')
            for key in ("half", "center", "pos", "hpr", "scale"):
                lines.append(f"\t\t{key} = {fnums(obj[key])},")
            for key in ("parentPos", "parentHpr", "parentScale"):
                if key in obj:
                    lines.append(f"\t\t{key} = {fnums(obj[key])},")
            if "fps" in obj:
                lines.append(f"\t\tfps = {float(obj['fps'])},")
            for flag in ("explode", "flatten", "reset"):
                if obj.get(flag):
                    lines.append(f"\t\t{flag} = true,")
            for key in ("mass", "friction", "restitution", "linearDamping", "angularDamping", "resetWhenBelow"):
                if key in obj:
                    lines.append(f"\t\t{key} = {float(obj[key])},")
            if obj.get("ifCond"):
                lines.append(f'\t\tifCond = "{obj["ifCond"]}",')
            if obj.get("curves"):
                lines.append("\t\tcurves = table.freeze({")
                for cv in obj["curves"]:
                    lines.append("\t\t\ttable.freeze({")
                    lines.append(f'\t\t\t\tchannel = "{cv["channel"]}",')
                    lines.append(f'\t\t\t\tinterpolation = "{cv["interpolation"]}",')
                    lines.append(f'\t\t\t\textend = "{cv["extend"]}",')
                    lines.append("\t\t\t\tpoints = table.freeze({")
                    for pt in cv["points"]:
                        lines.append(f"\t\t\t\t\t{fnums(pt)},")
                    lines.append("\t\t\t\t}),")
                    lines.append("\t\t\t}),")
                lines.append("\t\t}),")
            lines.append("\t}),")
        # Movers and movables differ in shape; Luau would infer the first entry's shape for the whole array.
        lines.append("} :: { any })")
        lines.append("")

    action_triggers = report.get("actionTriggers", [])
    if action_triggers:
        lines.append("SandtrackData.actionTriggers = table.freeze({")
        for trig in action_triggers:
            p = trig["pos"]
            lines.append("\ttable.freeze({")
            lines.append(f'\t\tid = "{trig["id"]}",')
            lines.append(f'\t\ttriggerType = "{trig["triggerType"]}",')
            lines.append(f"\t\tpos = table.freeze({{ {float(p[0])}, {float(p[1])}, {float(p[2])} }}),")
            lines.append(f'\t\taction = "{trig["action"]}",')
            lines.append(f'\t\treenableTimeoutSec = {float(trig["reenableTimeoutSec"])},')
            for key in ("distance", "radius", "height"):
                if key in trig:
                    lines.append(f"\t\t{key} = {float(trig[key])},")
            for key in ("libraryId", "libraryName", "triggeredObject"):
                if trig.get(key):
                    lines.append(f'\t\t{key} = "{trig[key]}",')
            lines.append("\t}),")
        lines.append("} :: { any })")
        lines.append("")

    sfx_emitters = report.get("sfxEmitters", [])
    if sfx_emitters:
        lines.append("SandtrackData.sfxEmitters = table.freeze({")
        for em in sfx_emitters:
            p = em["pos"]
            lines.append("\ttable.freeze({")
            lines.append(f'\t\tid = "{em["id"]}",')
            lines.append(f'\t\tsound = "{em["sound"]}",')
            lines.append(f"\t\tpos = table.freeze({{ {float(p[0])}, {float(p[1])}, {float(p[2])} }}),")
            lines.append(f'\t\trolloff = {float(em["rolloff"])},')
            lines.append(f'\t\tvolume = {float(em["volume"])},')
            lines.append(f'\t\tmaxDist = {float(em["maxDist"])},')
            lines.append(f'\t\tplayWhenNear = {"true" if em.get("playWhenNear") else "false"},')
            lines.append(f'\t\tdistance = {float(em["distance"])},')
            if em.get("conditions"):
                lines.append(f'\t\tconditions = "{em["conditions"]}",')
            lines.append("\t}),")
        lines.append("})")
        lines.append("")

    billboards = report.get("billboards", [])
    if billboards:
        lines.append("SandtrackData.billboards = table.freeze({")
        for bb in billboards:
            p = bb["pos"]
            lines.append("\ttable.freeze({")
            lines.append(f'\t\tid = "{bb["id"]}",')
            lines.append(f'\t\ttexture = "{bb["texture"]}",')
            lines.append(f'\t\timageId = "{bb.get("imageId", "")}",')
            lines.append(f"\t\tpos = table.freeze({{ {float(p[0])}, {float(p[1])}, {float(p[2])} }}),")
            lines.append(f'\t\twidth = {float(bb["width"])},')
            lines.append(f'\t\theight = {float(bb["height"])},')
            lines.append(f'\t\tfadeout = {"true" if bb.get("fadeout") else "false"},')
            lines.append(f'\t\tfadeStart = {float(bb["fadeStart"])},')
            lines.append(f'\t\tfadeEnd = {float(bb["fadeEnd"])},')
            lines.append("\t}),")
        lines.append("})")
        lines.append("")

    lines.append("SandtrackData.items = table.freeze({")
    for it in report["items"]:
        p = it["pos"]
        lines.append(
            f'\ttable.freeze({{ id = {it["id"]}, itemType = "{it["itemType"]}", pos = table.freeze({{ {p[0]}, {p[1]}, {p[2]} }}) }}),'
        )
    lines.append("})")
    lines.append("")

    lines.append("SandtrackData.expectedBounds = table.freeze({")
    bounds_entries: list[dict[str, Any]] = []
    if "Submesh" in profile.expected_bounds_prefixes:
        bounds_entries.extend(report["submeshes"])
    if "Aux" in profile.expected_bounds_prefixes:
        bounds_entries.extend(report.get("auxMeshes", []))
    for sp in bounds_entries:
        sz = sp["size_studs"]
        lines.append(
            f'\t["{sp["part_name"]}"] = table.freeze({{ size = table.freeze({{ {sz[0]}, {sz[1]}, {sz[2]} }}), tris = {sp["triangle_count"]} }}),'
        )
    lines.append("})")
    lines.append("")
    lines.append("return table.freeze(SandtrackData)")
    lines.append("")

    out_lua.parent.mkdir(parents=True, exist_ok=True)
    out_lua.write_text("\n".join(lines).replace("SandtrackData", mod), encoding="utf-8")


def emit_sandtrack_data_lua(report: dict[str, Any], out_lua: Path, revision: str) -> None:
    """Backward-compatible wrapper for the original single-track entry point."""
    emit_track_data_lua(report, out_lua, revision)


# Visual MeshParts never take part in physics: all collision lives in the runtime collision chunks
# (server-built, parented under Surfaces). Keeping one flag set here means CanQuery can never
# disagree with CanCollide on a visual part.
VISUAL_PART_FLAGS: dict[str, bool] = {"Anchored": True, "CanCollide": False, "CanQuery": False, "CanTouch": False}

# STK 1.5 Material::isTransparent() & Material::useAlphaChannel()
# (src/graphics/material.hpp:L284-L295, sp_shader_manager.cpp:L101-L120)
TRANSPARENT_SHADERS: frozenset[str] = frozenset({"alphablend", "displace", "additive"})
ALPHA_SHADERS: frozenset[str] = frozenset({"alphatest", "alphablend", "displace", "additive", "grass", "unlit"})
DEFAULT_MATTE_ROUGHNESS_ID = "rbxassetid://95967558727570"


def _resolve_tex_id(tex_name: str, textures: dict[str, str], aliases: dict[str, str]) -> tuple[str, str]:
    resolved_name = aliases.get(tex_name.lower(), tex_name)
    return resolved_name, textures.get(resolved_name, "")


def _transform_local_center(
    pos_stk: Sequence[float],
    hpr_deg: Sequence[float],
    scale: Sequence[float],
    local_center_studs: Sequence[float],
    flip_y180: bool,
) -> tuple[list[float], list[list[float]]]:
    p_rbx = stk_to_rbx_pos(pos_stk[0], pos_stk[1], pos_stk[2])
    r_proxy = stk_hpr_to_rbx_matrix(hpr_deg[0], hpr_deg[1], hpr_deg[2])
    sx, sy, sz = float(scale[0]), float(scale[1]), float(scale[2])
    lx, ly, lz = local_center_studs[0] * sx, local_center_studs[1] * sy, local_center_studs[2] * sz
    wx = round(p_rbx[0] + r_proxy[0][0] * lx + r_proxy[0][1] * ly + r_proxy[0][2] * lz, 5)
    wy = round(p_rbx[1] + r_proxy[1][0] * lx + r_proxy[1][1] * ly + r_proxy[1][2] * lz, 5)
    wz = round(p_rbx[2] + r_proxy[2][0] * lx + r_proxy[2][1] * ly + r_proxy[2][2] * lz, 5)
    orient = _mat3_mul(r_proxy, FLIP_Y180_MAT3) if flip_y180 else r_proxy
    return [wx, wy, wz], orient


def _vec3_t(v: Sequence[float]) -> Vec3:
    return (float(v[0]), float(v[1]), float(v[2]))


def emit_track_rbxmx(
    report: dict[str, Any],
    manifest: dict[str, Any],
    out_rbxmx: Path,
    materials_meta: Optional[dict[str, dict[str, Any]]] = None,
    profile: Optional[TrackProfile] = None,
) -> None:
    """Emit Rojo-compatible `.rbxmx` Model with Surfaces, Visuals, and Props folders."""
    profile = profile or get_profile(report["track_id"])
    aliases = profile.texture_aliases
    textures = manifest.get("textures", {})
    sub_meta = manifest.get("submeshes", {})
    mat_meta = materials_meta or {}
    ref_id = 0

    def next_ref() -> str:
        nonlocal ref_id
        r = f"RBX{ref_id}"
        ref_id += 1
        return r

    def xml_vec3(name: str, v: Sequence[float]) -> str:
        return f'<Vector3 name="{name}"><X>{v[0]}</X><Y>{v[1]}</Y><Z>{v[2]}</Z></Vector3>'

    default_rough_id = textures.get("matte_roughness.png", "")
    if profile.material_culling and not default_rough_id:
        default_rough_id = DEFAULT_MATTE_ROUGHNESS_ID

    def append_mesh_part(
        target_lines: list[str],
        name: str,
        sp: dict[str, Any],
        pos_studs: list[float],
        orient: list[list[float]],
        size_studs: list[float],
        initial_size_studs: Optional[list[float]] = None,
        extra_attrs: Optional[dict[str, Any]] = None,
    ) -> None:
        pname = sp["part_name"]
        meta = sub_meta.get(pname, {})
        mesh_id = meta.get("meshId", "")
        if not mesh_id:
            raise ValueError(f"Missing meshId for {pname} in manifest")
        tex_name = sp["texture_1"]
        resolved_tex, tex_id = _resolve_tex_id(tex_name, textures, aliases)
        m_info = mat_meta.get(tex_name.lower(), {})
        nm_name = m_info.get("normal_map", "")
        nm_id = textures.get(nm_name, "") if nm_name else ""
        shader = str(m_info.get("shader") or "solid").strip().lower()
        alpha_mode = 1 if resolved_tex.lower() in profile.alpha_textures else 0
        if profile.alpha_from_materials and shader in ALPHA_SHADERS:
            alpha_mode = 1
        if profile.material_culling:
            bc = m_info.get("backface_culling")
            double_sided = (not bool(bc)) if bc is not None else (shader in TRANSPARENT_SHADERS)
            cast_shadow: Optional[bool] = shader not in TRANSPARENT_SHADERS
            rough_id = "" if bool(m_info.get("gloss_map")) else default_rough_id
        else:
            double_sided = True
            cast_shadow = None
            rough_id = default_rough_id

        attrs: dict[str, Any] = {
            "MeshAssetId": mesh_id,
            "TriangleCount": sp["triangle_count"],
            "VertexCount": sp["vertex_count"],
            "SourceTrack": report["track_id"],
            "ImportFlipY180": bool(meta.get("importFlipY180", False)),
            "DesiredCollisionFidelity": "Box",
        }
        if initial_size_studs is not None and any(
            abs(float(a) - float(b)) > 0.02 for a, b in zip(initial_size_studs, size_studs)
        ):
            attrs["ExpectedMeshSizeX"] = round(float(initial_size_studs[0]), 4)
            attrs["ExpectedMeshSizeY"] = round(float(initial_size_studs[1]), 4)
            attrs["ExpectedMeshSizeZ"] = round(float(initial_size_studs[2]), 4)
        if extra_attrs:
            attrs.update(extra_attrs)

        vcol_rgb = sp.get("vertex_color_rgb") if (profile.material_culling and not tex_id) else None
        if vcol_rgb is None and not tex_id:
            vcol_rgb = profile.flat_colors.get(tex_name.lower())
        vcol_tint = sp.get("vertex_color_tint") if (profile.material_culling and tex_id and shader != "grass") else None
        mat_token = 256 if vcol_rgb is not None else 816

        props_lines = [
            f'      <Item class="MeshPart" referent="{next_ref()}">',
            "        <Properties>",
            f'          <string name="Name">{_xml_escape(name)}</string>',
            f'          <bool name="Anchored">{"true" if VISUAL_PART_FLAGS["Anchored"] else "false"}</bool>',
            f'          <bool name="CanCollide">{"true" if VISUAL_PART_FLAGS["CanCollide"] else "false"}</bool>',
            f'          <bool name="CanTouch">{"true" if VISUAL_PART_FLAGS["CanTouch"] else "false"}</bool>',
            f'          <bool name="CanQuery">{"true" if VISUAL_PART_FLAGS["CanQuery"] else "false"}</bool>',
            f'          <bool name="DoubleSided">{"true" if double_sided else "false"}</bool>',
        ]
        if cast_shadow is not None:
            props_lines.append(f'          <bool name="CastShadow">{"true" if cast_shadow else "false"}</bool>')
        if vcol_rgb is not None:
            packed = 0xFF000000 | (int(vcol_rgb[0]) << 16) | (int(vcol_rgb[1]) << 8) | int(vcol_rgb[2])
            props_lines.append(f'          <Color3uint8 name="Color3uint8">{packed}</Color3uint8>')
        props_lines.extend(
            [
                '          <float name="Transparency">0.0</float>',
                f'          <Content name="MeshId"><url>{_xml_escape(mesh_id)}</url></Content>',
                f'          <Content name="TextureID"><url>{_xml_escape(tex_id)}</url></Content>',
                f'          <token name="Material">{mat_token}</token>',
                '          <token name="RenderFidelity">1</token>',
                '          <token name="CollisionFidelity">2</token>',
                f'          {xml_vec3("InitialSize", initial_size_studs if initial_size_studs is not None else size_studs)}',
                f'          {xml_vec3("size", size_studs)}',
                f'          {_xml_cf("CFrame", pos_studs, orient)}',
                f'          <BinaryString name="AttributesSerialize">{_encode_rbx_attrs_binary(attrs)}</BinaryString>',
                "        </Properties>",
            ]
        )
        target_lines.extend(props_lines)
        if tex_id:
            sa_lines = [
                f'        <Item class="SurfaceAppearance" referent="{next_ref()}">',
                "          <Properties>",
                '            <string name="Name">SurfaceAppearance</string>',
                f'            <token name="AlphaMode">{alpha_mode}</token>',
            ]
            if vcol_tint is not None:
                sa_lines.append(
                    f'            <Color3 name="Color"><R>{vcol_tint[0] / 255.0:.6f}</R><G>{vcol_tint[1] / 255.0:.6f}</G><B>{vcol_tint[2] / 255.0:.6f}</B></Color3>'
                )
            sa_lines.extend(
                [
                    f'            <Content name="ColorMap"><url>{_xml_escape(tex_id)}</url></Content>',
                    f'            <Content name="NormalMap"><url>{_xml_escape(nm_id)}</url></Content>',
                    f'            <Content name="RoughnessMap"><url>{_xml_escape(rough_id)}</url></Content>',
                    "          </Properties>",
                    "        </Item>",
                ]
            )
            target_lines.extend(sa_lines)
        target_lines.append("      </Item>")

    surface_lines: list[str] = []
    visual_lines: list[str] = []
    prop_lines: list[str] = []

    for sp in report["submeshes"]:
        pname = sp["part_name"]
        sz, _, exceeds_cap = stk_to_rbx_size(*sp["size_studs"], min_studs=0.05)
        if exceeds_cap:
            # Roblox shrinks the mesh uniformly but Size clamps per axis: the part would be stretched.
            raise ValueError(f"{pname}: size {sp['size_studs']} exceeds the 2048-stud part limit; tile it (mesh_tiling)")
        if sp["texture_1"].lower() in profile.invisible_textures:
            # Reset trigger surface lives in per-material runtime collision chunks (invisible).
            continue
        flip_y180 = bool(sub_meta.get(pname, {}).get("importFlipY180", False))
        append_mesh_part(
            visual_lines,
            pname,
            sp,
            sp["world_center_studs"],
            FLIP_Y180_MAT3 if flip_y180 else IDENTITY_MAT3,
            sz,
        )

    # Placed track-dir models (ghost bridge, clouds, LOD objects, ...). Physics-only models are collision only.
    aux_by_model: dict[str, list[dict[str, Any]]] = {}
    for sp in report.get("auxMeshes", []):
        model = sp.get("model")
        if model is None:
            continue
        aux_by_model.setdefault(model, []).append(sp)
    prefix_of: dict[str, str] = {}
    for sp in report.get("auxMeshes", []):
        if sp.get("model") is not None:
            prefix_of.setdefault(sp["model"], sp["prefix"])
    visual_count: dict[str, int] = {}
    for inst in report.get("auxInstances", []):
        if inst.get("visual", True):
            visual_count[inst["model"]] = visual_count.get(inst["model"], 0) + 1
    seen_count: dict[str, int] = {}
    for inst in report.get("auxInstances", []):
        mname = inst["model"]
        subs = aux_by_model.get(mname, [])
        if not subs or not inst.get("visual", True):
            continue
        seen_count[mname] = seen_count.get(mname, 0) + 1
        base = prefix_of[mname]
        if visual_count[mname] > 1:
            base = f"{base}_{seen_count[mname]}"
        scl = inst["scale"]
        has_zero_scale = bool(inst.get("objectId")) and any(abs(s) <= 1e-4 for s in scl)
        eff_scl = [1.0, 1.0, 1.0] if has_zero_scale else scl
        for sp in subs:
            if profile.material_culling and sp["texture_1"].lower() in profile.invisible_textures:
                continue
            pname = sp["part_name"]
            flip_y180 = bool(sub_meta.get(pname, {}).get("importFlipY180", False))
            wpos, worient = _transform_local_center(
                inst["posStk"], inst["hprDeg"], eff_scl, sp["world_center_studs"], flip_y180
            )
            init_sz, _, _ = stk_to_rbx_size(*sp["size_studs"], min_studs=0.05)
            sz, _, _ = stk_to_rbx_size(
                sp["size_studs"][0] * eff_scl[0],
                sp["size_studs"][1] * eff_scl[1],
                sp["size_studs"][2] * eff_scl[2],
                min_studs=0.05,
            )
            part_name = base if len(subs) == 1 else f"{base}_{sp['submesh_index']:02d}"
            object_attrs: Optional[dict[str, Any]] = None
            if inst.get("objectId"):
                object_attrs = {"TrackObjectId": inst["objectId"]}
                if has_zero_scale:
                    object_attrs["BaseScaleUnit"] = True
            if inst.get("modeCond"):
                object_attrs = {**(object_attrs or {}), "ModeCond": inst["modeCond"]}
            append_mesh_part(visual_lines, part_name, sp, wpos, worient, sz, init_sz, object_attrs)

    # Library props (Props)
    lib_by_key: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for sp in report.get("libraryMeshes", []):
        lib_by_key.setdefault((sp["library_name"], sp.get("model", "")), []).append(sp)

    for proxy in report.get("libraryProxies", []):
        lname = proxy["library_name"]
        subs = lib_by_key.get((lname, proxy.get("model", "")), [])
        pos_stk, hpr_deg, scl = compose_stk_transforms(
            (_vec3_t(proxy["posStk"]), _vec3_t(proxy["hprDeg"]), _vec3_t(proxy["scale"])),
            (
                _vec3_t(proxy.get("childPosStk", (0, 0, 0))),
                _vec3_t(proxy.get("childHprDeg", (0, 0, 0))),
                _vec3_t(proxy.get("childScale", (1, 1, 1))),
            ),
        )
        for sp in subs:
            if profile.material_culling and sp["texture_1"].lower() in profile.invisible_textures:
                continue
            pname = sp["part_name"]
            flip_y180 = bool(sub_meta.get(pname, {}).get("importFlipY180", False))
            wpos, worient = _transform_local_center(pos_stk, hpr_deg, scl, sp["world_center_studs"], flip_y180)
            init_sz, _, _ = stk_to_rbx_size(*sp["size_studs"], min_studs=0.05)
            sz, _, _ = stk_to_rbx_size(
                sp["size_studs"][0] * scl[0],
                sp["size_studs"][1] * scl[1],
                sp["size_studs"][2] * scl[2],
                min_studs=0.05,
            )
            inst_name = f"Prop_{proxy['index']:03d}_{lname}_{sp['submesh_index']}"
            if len({m for (ln, m) in lib_by_key if ln == lname}) > 1:
                inst_name = f"Prop_{proxy['index']:03d}_{lname}_{camel_prefix(proxy['model'])}_{sp['submesh_index']}"
            obj_id = proxy.get("objectId", "")
            lib_attrs: dict[str, Any] = {}
            if obj_id:
                lib_attrs["TrackObjectId"] = obj_id
            if proxy.get("modeCond"):
                lib_attrs["ModeCond"] = proxy["modeCond"]
            append_mesh_part(
                prop_lines,
                inst_name,
                sp,
                wpos,
                worient,
                sz,
                init_sz,
                extra_attrs=lib_attrs or None,
            )

    lines: list[str] = [
        '<roblox version="4">',
        f'  <Item class="Model" referent="{next_ref()}">',
        "    <Properties>",
        f'      <string name="Name">{_xml_escape(report["track_id"])}</string>',
        f'      <BinaryString name="AttributesSerialize">{_encode_rbx_attrs_binary({"TrackId": report["track_id"], "Revision": str(manifest.get("assets_revision", "18627"))})}</BinaryString>',
        "    </Properties>",
        f'    <Item class="Folder" referent="{next_ref()}">',
        '      <Properties><string name="Name">Surfaces</string></Properties>',
        *surface_lines,
        "    </Item>",
        f'    <Item class="Folder" referent="{next_ref()}">',
        '      <Properties><string name="Name">Visuals</string></Properties>',
        *visual_lines,
        "    </Item>",
        f'    <Item class="Folder" referent="{next_ref()}">',
        '      <Properties><string name="Name">Props</string></Properties>',
        *prop_lines,
        "    </Item>",
        "  </Item>",
        "</roblox>",
        "",
    ]
    out_rbxmx.parent.mkdir(parents=True, exist_ok=True)
    out_rbxmx.write_text("\n".join(lines), encoding="utf-8")


def upload_pending_submeshes(report: dict[str, Any], manifest_path: Path, repo_root: Path) -> None:
    """Upload any track/aux/library `.glb` missing `modelAssetId` via Open Cloud."""
    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_KEY", "")
    if not api_key:
        raise RuntimeError("Missing ROBLOX_OPEN_CLOUD_KEY environment variable")
    doc = json.loads(manifest_path.read_text(encoding="utf-8"))
    creator_id = str(doc["creator_user_id"])
    subs = doc.setdefault("submeshes", {})
    all_entries = list(report["submeshes"]) + list(report.get("auxMeshes", [])) + list(report.get("libraryMeshes", []))
    for sp in all_entries:
        if not sp.get("glb_file"):
            continue
        pname = sp["part_name"]
        entry = subs.setdefault(pname, {})
        if entry.get("modelAssetId"):
            continue
        glb_path = repo_root / sp["glb_file"]
        asset_id = upload_glb_model(
            glb_path=glb_path,
            display_name=f"OpenKart_{report['track_id']}_{pname}",
            creator_user_id=creator_id,
            api_key=api_key,
        )
        entry["modelAssetId"] = asset_id
        entry["glbFile"] = sp["glb_file"]
        entry["texture"] = sp["texture_1"]
        manifest_path.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
        print(f"Uploaded {pname} -> modelAssetId={asset_id}")
