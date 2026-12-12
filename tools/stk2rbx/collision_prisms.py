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
from typing import Any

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


def convex_prisms(chunk: dict[str, Any]) -> list[dict[str, Any]]:
    """One closed prism chunk per flat convex patch of `chunk`; the front face is the source surface."""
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
        out.append(_prism(chunk, _hull(outline), origin, u, w, normal))
    return out


def _prism(
    chunk: dict[str, Any], polygon: list[tuple[float, float]], origin: Vec, u: Vec, w: Vec, normal: Vec
) -> dict[str, Any]:
    front = [tuple(origin[i] + u[i] * x + w[i] * y for i in range(3)) for x, y in polygon]
    back = [tuple(p[i] - normal[i] * PRISM_DEPTH_STUDS for i in range(3)) for p in front]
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
