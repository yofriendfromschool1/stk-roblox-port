# SPDX-License-Identifier: GPL-3.0-or-later
"""Split curved collision chunks into flat convex prisms, so Roblox collides with the source surface.

Roblox replaces a MeshPart with a convex decomposition of its mesh. A chunk that wraps part of a pipe comes back with
flat chords across the hollow, up to 2 m inside the pipe on `pipe-arena`, and karts wedge on them. STK collides with
the triangles themselves (src/physics/triangle_mesh.cpp). A closed convex prism per flat convex patch of triangles is
already its own hull, so the decomposition cannot move it.
"""

from __future__ import annotations

import math
from collections import defaultdict
from typing import Any, Callable

Vec = tuple[float, float, float]

# Depth of each prism behind the source face, studs. Above the 0.10 under which the runtime builder treats a chunk as a
# thin deck and extrudes it again (GreyboxKartServer.lua buildChunkMeshPart).
PRISM_DEPTH_STUDS = 0.12
# A triangle joins a patch when its normal is within 1.8 degrees of the first one and every corner is this close to
# that plane.
PATCH_MIN_NORMAL_DOT = 0.9995
PATCH_PLANE_TOLERANCE_STUDS = 0.02


def _sub(a: Vec, b: Vec) -> Vec:
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def _cross(a: Vec, b: Vec) -> Vec:
    return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])


def _dot(a: Vec, b: Vec) -> float:
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def _hull(points: list[tuple[float, float]]) -> list[tuple[float, float]]:
    """Counter-clockwise convex hull, collinear points removed."""
    pts = sorted(set((round(x, 4), round(y, 4)) for x, y in points))
    if len(pts) < 3:
        return pts

    def half(seq: list[tuple[float, float]]) -> list[tuple[float, float]]:
        out: list[tuple[float, float]] = []
        for p in seq:
            while len(out) > 1 and (out[-1][0] - out[-2][0]) * (p[1] - out[-2][1]) - (out[-1][1] - out[-2][1]) * (
                p[0] - out[-2][0]
            ) <= 1e-7:
                out.pop()
            out.append(p)
        return out[:-1]

    return half(pts) + half(pts[::-1])


def _area(polygon: list[tuple[float, float]]) -> float:
    return abs(sum(polygon[i][0] * polygon[i - 1][1] - polygon[i - 1][0] * polygon[i][1] for i in range(len(polygon)))) / 2


def _unit(a: Vec) -> Any:
    length = math.sqrt(_dot(a, a))
    return tuple(v / length for v in a) if length > 1e-6 else None


def _triangles(chunk: dict[str, Any]) -> list[tuple[Vec, Vec, Vec]]:
    verts, center = chunk["verts"], chunk["center"]
    points = [tuple(verts[i + a] + center[a] for a in range(3)) for i in range(0, len(verts), 3)]
    tris = chunk["tris"]
    return [tuple(points[k - 1] for k in tris[i : i + 3]) for i in range(0, len(tris), 3)]


def _height_above(point: Vec, ground: list[tuple[Vec, Vec, Vec]]) -> float | None:
    """Vertical distance from `point` down to the highest of the `ground` triangles under it."""
    x, y, z = point
    best = None
    for a, b, c in ground:
        det = (b[2] - c[2]) * (a[0] - c[0]) + (c[0] - b[0]) * (a[2] - c[2])
        if abs(det) < 1e-9:
            continue
        u = ((b[2] - c[2]) * (x - c[0]) + (c[0] - b[0]) * (z - c[2])) / det
        v = ((c[2] - a[2]) * (x - c[0]) + (a[0] - c[0]) * (z - c[2])) / det
        if u < -1e-6 or v < -1e-6 or u + v > 1 + 1e-6:
            continue
        height = y - (u * a[1] + v * b[1] + (1 - u - v) * c[1])
        if height >= -1e-6 and (best is None or height < best):
            best = height
    return best


# A ramp's low end further than this above the ground is a ledge or a bridge, not a lip to drive over.
APRON_MAX_LIP_STUDS = 1.6
# A face wound downwards is either a one-sided ramp sheet (STK collides both sides) or a ceiling. A kart is about 0.94
# tall from the ground, so a higher one may be a passage it drives under: leave that open.
APRON_MAX_LIP_DOWNFACE_STUDS = 1.0
# Rise over run of the apron: 20 degrees.
APRON_SLOPE = 0.364


def ground_aprons(chunks: list[dict[str, Any]], materials: frozenset[str]) -> list[dict[str, Any]]:
    """Prisms that carry the low end of each ramp of `materials` down its own slope to the ground below.

    gogi-kavaro's tube ramp starts 0.43 to 1.4 studs above the floor. The chassis bottom rides 0.28 above the ground
    (kart.cpp:L673-L790 puts STK's hull at the same height), so its flat front stopped against that rim.
    """
    ground: list[tuple[Vec, Vec, Vec]] = []
    # Keyed by corners, so the two windings of a double-sided face count as one.
    found: dict[frozenset, tuple[dict[str, Any], tuple[Vec, Vec, Vec], Vec, float]] = {}
    for chunk in chunks:
        if str(chunk.get("material", "")).lower() not in materials:
            ground.extend(_triangles(chunk))
            continue
        for tri in _triangles(chunk):
            normal = _unit(_cross(_sub(tri[1], tri[0]), _sub(tri[2], tri[0])))
            if normal is None:
                continue
            cap = APRON_MAX_LIP_STUDS
            if normal[1] < 0:  # turn it over, so that edge order and "uphill" read the same for both windings
                tri, normal, cap = (tri[0], tri[2], tri[1]), tuple(-v for v in normal), APRON_MAX_LIP_DOWNFACE_STUDS
            if 0.7 < normal[1] < 0.996:  # sloped, and 45 degrees is past any ramp here
                corners = frozenset(tuple(round(c, 2) for c in p) for p in tri)
                if corners not in found or found[corners][3] < cap:
                    found[corners] = (chunk, tri, normal, cap)
    ramps = list(found.values())

    def key(p: Vec) -> tuple:
        return tuple(round(c, 1) for c in p)

    shared: dict[frozenset, int] = defaultdict(int)
    for _, tri, _, _ in ramps:
        for j in range(3):
            shared[frozenset((key(tri[j]), key(tri[(j + 1) % 3])))] += 1

    lips: list[tuple[dict[str, Any], Vec, Vec]] = []  # (ramp chunk, edge start, edge end)
    downhills: dict[tuple, list[Vec]] = defaultdict(list)
    heights: dict[tuple, float] = {}
    for chunk, tri, normal, cap in ramps:
        downhill = _unit(tuple(normal[1] * normal[i] - (1.0 if i == 1 else 0.0) for i in range(3)))
        for j in range(3):
            a, b, other = tri[j], tri[(j + 1) % 3], tri[(j + 2) % 3]
            if shared[frozenset((key(a), key(b)))] != 1 or downhill is None:
                continue
            along = _unit(_sub(b, a))
            middle = tuple((a[i] + b[i]) / 2 for i in range(3))
            # The low end: the edge runs across the slope and the rest of the triangle is uphill of it.
            if along is None or abs(_dot(along, downhill)) > 0.7 or _dot(_sub(other, middle), downhill) > -0.05:
                continue
            ends = [_height_above(p, ground) for p in (a, b)]
            if any(h is None or h > cap for h in ends) or max(ends) < 0.05:
                continue
            lips.append((chunk, a, b))
            for p, h in zip((a, b), ends):
                downhills[key(p)].append(downhill)
                heights[key(p)] = h

    # One direction per rim (edges joined by shared vertices), so its pieces run side by side. Per-vertex directions
    # crossed each other round the U of the tube and left a tilted sheet a kart could drive under.
    rim: dict[tuple, tuple] = {}

    def root(k: tuple) -> tuple:
        while rim.setdefault(k, k) != k:
            k = rim[k]
        return k

    for _, a, b in lips:
        rim[root(key(a))] = root(key(b))
    towards: dict[tuple, list[Vec]] = defaultdict(list)
    for k, slopes in downhills.items():
        towards[root(k)].extend(slopes)

    def foot(p: Vec) -> Vec:
        slopes = towards[root(key(p))]
        away = _unit((sum(d[0] for d in slopes), 0.0, sum(d[2] for d in slopes)))
        run = heights[key(p)] / APRON_SLOPE
        return (p[0] + away[0] * run, p[1] - heights[key(p)], p[2] + away[2] * run)

    out: list[dict[str, Any]] = []
    for chunk, a, b in lips:
        low_a, low_b = foot(a), foot(b)
        ground_at = {a: low_a[1], b: low_b[1], low_a: low_a[1], low_b: low_b[1]}
        for piece in ((b, a, low_a), (b, low_a, low_b)):
            face = _unit(_cross(_sub(piece[1], piece[0]), _sub(piece[2], piece[0])))
            if face is None or face[1] <= 0:
                continue
            # Solid down to just under the ground: nothing can get beneath the apron.
            base = [(p[0], ground_at[p] - 0.02, p[2]) for p in piece]
            out.append(_solid(chunk, list(piece), base))
    return out


# Where a ramp sheet's top is lower than this above the ground, its underside (0.1 to 0.5 below the top) leaves no room
# for a kart, only a place to wedge: hulls hung where the underside was 1.26.
RAMP_FILL_MAX_STUDS = 1.8


def ramp_fills(chunks: list[dict[str, Any]], materials: frozenset[str]) -> list[dict[str, Any]]:
    """Solids from the low part of each ramp of `materials` straight down to the ground.

    STK's ramps are sheets. A kart that met gogi-kavaro's from the side near the low end rode onto the edge or slid
    underneath and could not reverse out; with this it meets a wall.
    """
    ground = [tri for c in chunks if str(c.get("material", "")).lower() not in materials for tri in _triangles(c)]
    out: list[dict[str, Any]] = []
    done: set[frozenset] = set()
    for chunk in chunks:
        if str(chunk.get("material", "")).lower() not in materials:
            continue
        for tri in _triangles(chunk):
            normal = _unit(_cross(_sub(tri[1], tri[0]), _sub(tri[2], tri[0])))
            corners = frozenset(tuple(round(c, 2) for c in p) for p in tri)
            if normal is None or corners in done or not 0.7 < abs(normal[1]) < 0.996:
                continue
            done.add(corners)
            if normal[1] < 0:
                tri = (tri[0], tri[2], tri[1])
            heights = [_height_above(p, ground) for p in tri]
            if any(h is None for h in heights):
                continue
            floor = [p[1] - h for p, h in zip(tri, heights)]
            if max(floor) - min(floor) > 0.05:  # not over one flat floor
                continue
            top = _below(list(tri), floor[0] + RAMP_FILL_MAX_STUDS)
            footprint = sum(a[0] * b[2] - b[0] * a[2] for a, b in zip(top, top[1:] + top[:1]))
            if len(top) < 3 or max(p[1] for p in top) - floor[0] < 0.05 or abs(footprint) < 0.5:  # twice the area
                continue
            out.append(_solid(chunk, top, [(p[0], floor[0] - 0.05, p[2]) for p in top]))
    return out


def _below(polygon: list[Vec], limit: float) -> list[Vec]:
    """The part of a convex polygon at or under height `limit`."""
    out: list[Vec] = []
    for i, a in enumerate(polygon):
        b = polygon[(i + 1) % len(polygon)]
        if a[1] <= limit:
            out.append(a)
        if (a[1] <= limit) != (b[1] <= limit):
            t = (limit - a[1]) / (b[1] - a[1])
            out.append(tuple(a[k] + (b[k] - a[k]) * t for k in range(3)))
    return out


# A patch standing this steeply (surface normal |y| under it) is a wall or a slab end cap, not a floor or a ramp.
UPRIGHT_PATCH_MAX_NORMAL_Y = 0.3
# A thin upright prism is also set this many times its depth lower, so its flat top cannot stand above a surface that falls
# away behind it by up to 60 degrees (tan = 1.73).
UPRIGHT_SINK_PER_DEPTH = 1.75
# A prism's back face may be wider than its front: its walls then lean outward with depth. A slab sitting a few cm
# above the road (spell-lab's zipper bands) shows only the top of its walls, and with the usual vertical walls a wheel ray
# that clips one gets a horizontal normal; leaning them by atan(PRISM_DEPTH_STUDS / run) makes that a shallow ramp.
FLOOR_PATCH_MIN_NORMAL_Y = 0.3


def convex_prisms(
    chunk: dict[str, Any],
    extrude_down: bool = False,
    inward: tuple[float, float] | None = None,
    upright_depth: float | None = None,
    is_slab_cap: Callable[[Vec, Vec, float], bool] | None = None,
    lip_run: float | None = None,
) -> list[dict[str, Any]]:
    """One closed prism chunk per flat convex patch of `chunk`; the front face is the source surface.

    The depth goes against the winding normal, which is into the solid on a consistently wound model (pipe-arena). With
    `extrude_down` it goes downwards on anything that is not a wall, for models with one-sided sheets wound either way
    (gogi-kavaro): extruding those upwards lifted a ramp 0.12 above its source and left an edge the bumper bounced off.
    With `inward` (x, z inside a boundary wall) every wall's depth goes away from that point, so the face the karts
    meet is the source surface whichever way its sheet is wound (baseball-field's outfield panels face outwards).
    With `upright_depth` (studs) an upright patch gets that depth instead of PRISM_DEPTH_STUDS, and is set lower by
    UPRIGHT_SINK_PER_DEPTH times it. A road modelled as a solid slab has an end cap at every segment joint; its prism is a
    box with a flat top that stands as far above a steep ramp surface falling away behind it as it is deep times the
    slope (spell-lab: 0.15 high at 52 degrees, 324 of them across the lane on its climb).
    With `is_slab_cap(normal, centre, height)` an upright patch it accepts is dropped: a zipper slab's end faces are a
    3 to 5 cm step against the road, and a wheel ray that meets one gets a horizontal normal.
    With `lip_run` (studs) every upward-facing patch of such a chunk is built with its walls leaning outward over that run,
    so the exposed few cm of a wall is a ramp of atan(depth / run) degrees, not a step.
    """
    verts, tris, center = chunk["verts"], chunk["tris"], chunk["center"]
    points: list[Vec] = [
        (verts[i] + center[0], verts[i + 1] + center[1], verts[i + 2] + center[2]) for i in range(0, len(verts), 3)
    ]
    faces = [tuple(k - 1 for k in tris[i : i + 3]) for i in range(0, len(tris), 3)]
    keys = [tuple(round(c, 2) for c in p) for p in points]
    normals: list[Any] = []
    areas: list[float] = []
    for a, b, c in faces:
        n = _cross(_sub(points[b], points[a]), _sub(points[c], points[a]))
        length = math.sqrt(_dot(n, n))
        normals.append(tuple(v / length for v in n) if length > 1e-6 else None)
        areas.append(length / 2)
    edges: dict[frozenset, list[int]] = defaultdict(list)
    for i, face in enumerate(faces):
        for j in range(3):
            edges[frozenset((keys[face[j]], keys[face[(j + 1) % 3]]))].append(i)

    out: list[dict[str, Any]] = []
    done: set[int] = set()
    for seed, face in enumerate(faces):
        normal = normals[seed]
        if seed in done or normal is None:
            continue
        origin = points[face[0]]
        edge = _sub(points[face[1]], origin)
        u = tuple(v / math.sqrt(_dot(edge, edge)) for v in edge)
        w = _cross(normal, u)  # (u, w, normal) is right-handed: counter-clockwise in (u, w) faces along the normal

        def flat(k: int) -> tuple[float, float]:
            d = _sub(points[k], origin)
            return (_dot(d, u), _dot(d, w))

        done.add(seed)
        patch, outline, area = [seed], [flat(k) for k in face], areas[seed]
        for member in patch:  # grows while iterating
            for j in range(3):
                for other in edges[frozenset((keys[faces[member][j]], keys[faces[member][(j + 1) % 3]]))]:
                    if other in done or normals[other] is None or _dot(normals[other], normal) < PATCH_MIN_NORMAL_DOT:
                        continue
                    if any(abs(_dot(_sub(points[k], origin), normal)) > PATCH_PLANE_TOLERANCE_STUDS for k in faces[other]):
                        continue
                    grown = outline + [flat(k) for k in faces[other]]
                    # A hull larger than the triangles would cover a notch or hole with a floor that is not there.
                    if _area(_hull(grown)) > (area + areas[other]) * 1.001 + 1e-3:
                        continue
                    done.add(other)
                    patch.append(other)
                    outline, area = grown, area + areas[other]
        if is_slab_cap is not None and abs(normal[1]) < UPRIGHT_PATCH_MAX_NORMAL_Y:
            corners = [points[k] for member in patch for k in faces[member]]
            height = max(c[1] for c in corners) - min(c[1] for c in corners)
            centre = tuple(sum(c[i] for c in corners) / len(corners) for i in range(3))
            if is_slab_cap(normal, centre, height):
                continue
        polygon = _hull(outline)
        flip = False
        if inward is not None and abs(normal[1]) < 0.3:
            mid = [origin[i] + u[i] * polygon[0][0] + w[i] * polygon[0][1] for i in (0, 2)]
            flip = (inward[0] - mid[0]) * normal[0] + (inward[1] - mid[1]) * normal[2] < 0
        depth = upright_depth if upright_depth is not None and abs(normal[1]) < UPRIGHT_PATCH_MAX_NORMAL_Y else None
        run = lip_run if lip_run is not None and normal[1] >= FLOOR_PATCH_MIN_NORMAL_Y else None
        out.append(_prism(chunk, polygon, origin, u, w, normal, extrude_down, flip, depth, run))
    return out


def _prism(
    chunk: dict[str, Any],
    polygon: list[tuple[float, float]],
    origin: Vec,
    u: Vec,
    w: Vec,
    normal: Vec,
    down: bool,
    flip: bool = False,
    depth: float | None = None,
    run: float | None = None,
) -> dict[str, Any]:
    front = [tuple(origin[i] + u[i] * x + w[i] * y for i in range(3)) for x, y in polygon]
    wide = _offset_polygon(polygon, run) if run else polygon
    back_flat = [tuple(origin[i] + u[i] * x + w[i] * y for i in range(3)) for x, y in wide]
    if flip or (down and normal[1] < -0.3):  # turn it over so the depth goes behind / below the source face
        front.reverse()
        back_flat.reverse()
        normal = (-normal[0], -normal[1], -normal[2])
    back = [tuple(p[i] - normal[i] * (PRISM_DEPTH_STUDS if depth is None else depth) for i in range(3)) for p in back_flat]
    if depth is not None:
        sink = depth * UPRIGHT_SINK_PER_DEPTH
        front = [(p[0], p[1] - sink, p[2]) for p in front]
        back = [(p[0], p[1] - sink, p[2]) for p in back]
    return _solid(chunk, front, back)


def _offset_polygon(polygon: list[tuple[float, float]], distance: float) -> list[tuple[float, float]]:
    """A counter-clockwise convex polygon grown outward by `distance` on every side (mitred, corners capped)."""
    count = len(polygon)
    grown = []
    for i in range(count):
        px, py = polygon[i - 1]
        x, y = polygon[i]
        qx, qy = polygon[(i + 1) % count]
        e1 = (x - px, y - py)
        e2 = (qx - x, qy - y)
        l1 = math.hypot(*e1) or 1.0
        l2 = math.hypot(*e2) or 1.0
        n1 = (e1[1] / l1, -e1[0] / l1)  # outward for a counter-clockwise outline
        n2 = (e2[1] / l2, -e2[0] / l2)
        scale = distance / max(1.0 + n1[0] * n2[0] + n1[1] * n2[1], 0.25)
        grown.append((x + (n1[0] + n2[0]) * scale, y + (n1[1] + n2[1]) * scale))
    return grown


def _solid(chunk: dict[str, Any], front: list, back: list) -> dict[str, Any]:
    """A closed chunk between two matching convex polygons; `front` runs counter-clockwise seen from outside."""
    points = front + back
    n = len(front)
    tris: list[int] = []
    for i in range(1, n - 1):
        tris += [1, i + 1, i + 2]
        tris += [n + 1, n + i + 2, n + i + 1]
    for i in range(n):
        j = (i + 1) % n
        tris += [i + 1, n + i + 1, n + j + 1]
        tris += [i + 1, n + j + 1, j + 1]
    mid = [0.5 * (min(p[a] for p in points) + max(p[a] for p in points)) for a in range(3)]
    piece = {k: v for k, v in chunk.items() if k not in ("center", "verts", "tris")}
    piece["center"] = [round(c, 4) for c in mid]
    piece["verts"] = [round(p[a] - mid[a], 4) for p in points for a in range(3)]
    piece["tris"] = tris
    return piece
