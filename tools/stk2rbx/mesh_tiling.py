# SPDX-License-Identifier: GPL-3.0-or-later
"""Split a Roblox-space submesh that exceeds the 2048-stud part limit into exactly-scaled tiles.

Roblox shrinks an imported mesh uniformly until every axis fits 2048 studs, but ``MeshPart.Size`` is clamped
per axis, so placing an oversized submesh as one part stretches it non-uniformly (the Black Forest hill came out
2.1x too steep). Tiling keeps every vertex at its upstream position: triangles are clipped on a regular grid
(Sutherland-Hodgman, attributes interpolated) and each cell becomes its own part.
"""

from __future__ import annotations

import math
from dataclasses import replace
from typing import Sequence

from .kart_emit import RbxSubmeshGeom

# Tile edge limit. Slightly under the 2048 cap so float32 rounding in the importer can never trigger a shrink.
TILE_MAX_STUDS: float = 2000.0

_Vertex = tuple[float, ...]  # px py pz nx ny nz u v [r g b]


def _lerp(a: _Vertex, b: _Vertex, t: float) -> _Vertex:
    return tuple(x + (y - x) * t for x, y in zip(a, b))  # type: ignore[return-value]


def _clip_polygon(poly: list[_Vertex], axis: int, bound: float, keep_above: bool) -> list[_Vertex]:
    """Keep the part of a convex polygon with coord[axis] >= bound (keep_above) or <= bound."""
    sign = 1.0 if keep_above else -1.0
    out: list[_Vertex] = []
    count = len(poly)
    for i in range(count):
        cur = poly[i]
        nxt = poly[(i + 1) % count]
        d_cur = (cur[axis] - bound) * sign
        d_nxt = (nxt[axis] - bound) * sign
        if d_cur >= 0.0:
            out.append(cur)
        if (d_cur >= 0.0) != (d_nxt >= 0.0):
            t = d_cur / (d_cur - d_nxt)
            cut = list(_lerp(cur, nxt, t))
            cut[axis] = bound
            out.append(tuple(cut))  # type: ignore[arg-type]
    return out


def _polygon_area(poly: list[_Vertex]) -> float:
    ax, ay, az = poly[0][0], poly[0][1], poly[0][2]
    total = 0.0
    for i in range(1, len(poly) - 1):
        e1 = (poly[i][0] - ax, poly[i][1] - ay, poly[i][2] - az)
        e2 = (poly[i + 1][0] - ax, poly[i + 1][1] - ay, poly[i + 1][2] - az)
        cx = e1[1] * e2[2] - e1[2] * e2[1]
        cy = e1[2] * e2[0] - e1[0] * e2[2]
        cz = e1[0] * e2[1] - e1[1] * e2[0]
        total += 0.5 * math.sqrt(cx * cx + cy * cy + cz * cz)
    return total


def _normalise(v: _Vertex) -> _Vertex:
    length = math.sqrt(v[3] * v[3] + v[4] * v[4] + v[5] * v[5])
    if length < 1e-9:
        return v
    return (v[0], v[1], v[2], v[3] / length, v[4] / length, v[5] / length, *v[6:])


def uvs_sample_transparency(
    triangles: Sequence[Sequence[tuple[float, float]]], prefix: Sequence[Sequence[int]]
) -> bool:
    """True when any UV triangle covers a non-opaque texel (texel centres, wrap addressing, V down).

    ``prefix`` holds, per image row, the running count of non-opaque texels (addon_sync.alpha_prefix_rows)."""
    height, width = len(prefix), len(prefix[0]) - 1

    def count(row: int, first: int, last: int) -> int:
        acc = prefix[row % height]
        if last - first + 1 >= width:
            return acc[width]
        a, b = first % width, last % width
        return acc[b + 1] - acc[a] if a <= b else acc[width] - acc[a] + acc[b + 1]

    for tri in triangles:
        pts = [(u * width, v * height) for u, v in tri]
        xs, ys = [p[0] for p in pts], [p[1] for p in pts]
        if max(xs) - min(xs) >= width and max(ys) - min(ys) >= height:
            return True  # tiles over the whole image: assume it shows the transparent part
        cx, cy = sum(xs) / 3.0, sum(ys) / 3.0
        # a triangle thinner than a texel may contain no texel centre: also test points just inside it
        for x, y in [(cx, cy)] + [(cx + 0.9 * (px - cx), cy + 0.9 * (py - cy)) for px, py in pts]:
            if count(math.floor(y), math.floor(x), math.floor(x)):
                return True
        for row in range(math.ceil(min(ys) - 0.5), math.floor(max(ys) - 0.5) + 1):
            y = row + 0.5
            cuts = [
                a[0] + (b[0] - a[0]) * (y - a[1]) / (b[1] - a[1])
                for a, b in ((pts[0], pts[1]), (pts[1], pts[2]), (pts[2], pts[0]))
                if a[1] != b[1] and min(a[1], b[1]) <= y <= max(a[1], b[1])
            ]
            if len(cuts) >= 2:
                first, last = math.ceil(min(cuts) - 0.5), math.floor(max(cuts) - 0.5)
                if first <= last and count(row, first, last):
                    return True
    return False


def _with_triangles(sub: RbxSubmeshGeom, triangles: list[tuple[int, int, int]]) -> RbxSubmeshGeom:
    """``sub`` reduced to ``triangles``, unused vertices dropped and the bbox recomputed."""
    remap: dict[int, int] = {}
    indices = [remap.setdefault(i, len(remap)) for tri in triangles for i in tri]
    order = list(remap)
    positions = [sub.positions_studs[i] for i in order]
    return replace(
        sub,
        positions_studs=positions,
        normals_rbx=[sub.normals_rbx[i] for i in order],
        uv1=[sub.uv1[i] for i in order],
        colors=[sub.colors[i] for i in order] if sub.colors is not None else None,
        indices_rbx=indices,
        bbox_min_studs=tuple(min(p[a] for p in positions) for a in range(3)),  # type: ignore[arg-type]
        bbox_max_studs=tuple(max(p[a] for p in positions) for a in range(3)),  # type: ignore[arg-type]
    )


def split_by_transparency(
    sub: RbxSubmeshGeom, prefix: Sequence[Sequence[int]]
) -> list[tuple[str, bool, RbxSubmeshGeom]]:
    """``[(name suffix, opaque_uvs, part), ...]``: triangles that never sample a non-opaque texel apart from the rest.

    One STK material often holds an atlas with both a road and a slotted fence. STK draws it in one alpha-tested
    pass; Roblox sorts transparent parts whole, so the road must not share a transparent part with the fence."""
    opaque: list[tuple[int, int, int]] = []
    cut: list[tuple[int, int, int]] = []
    idx = sub.indices_rbx
    for k in range(0, len(idx) - 2, 3):
        tri = (idx[k], idx[k + 1], idx[k + 2])
        (cut if uvs_sample_transparency([[sub.uv1[i] for i in tri]], prefix) else opaque).append(tri)
    if not cut:
        return [("", True, sub)]
    if not opaque:
        return [("", False, sub)]
    return [("", True, _with_triangles(sub, opaque)), ("_cut", False, _with_triangles(sub, cut))]


def grid_counts(
    bbox_min: tuple[float, float, float], bbox_max: tuple[float, float, float], max_studs: float = TILE_MAX_STUDS
) -> tuple[int, int, int]:
    return tuple(max(1, math.ceil((bbox_max[a] - bbox_min[a]) / max_studs)) for a in range(3))  # type: ignore[return-value]


def tile_oversized_submesh(
    sub: RbxSubmeshGeom, max_studs: float = TILE_MAX_STUDS
) -> list[tuple[tuple[int, int, int], RbxSubmeshGeom]]:
    """Return ``[((ix, iy, iz), tile), ...]``; one entry with key (0, 0, 0) and the input mesh when it fits."""
    counts = grid_counts(sub.bbox_min_studs, sub.bbox_max_studs, max_studs)
    if counts == (1, 1, 1):
        return [((0, 0, 0), sub)]
    bmin = sub.bbox_min_studs
    steps = [(sub.bbox_max_studs[a] - bmin[a]) / counts[a] for a in range(3)]

    verts: list[_Vertex] = [
        (p[0], p[1], p[2], n[0], n[1], n[2], uv[0], uv[1], *(sub.colors[i] if sub.colors is not None else ()))
        for i, (p, n, uv) in enumerate(zip(sub.positions_studs, sub.normals_rbx, sub.uv1))
    ]
    cells: dict[tuple[int, int, int], tuple[list[_Vertex], dict[_Vertex, int], list[int]]] = {}

    def cell_range(lo: float, hi: float, axis: int) -> range:
        if counts[axis] == 1 or steps[axis] <= 0.0:
            return range(0, 1)
        first = max(0, min(counts[axis] - 1, int(math.floor((lo - bmin[axis]) / steps[axis]))))
        last = max(0, min(counts[axis] - 1, int(math.floor((hi - bmin[axis]) / steps[axis]))))
        return range(first, last + 1)

    idx = sub.indices_rbx
    for k in range(0, len(idx), 3):
        tri = [verts[idx[k]], verts[idx[k + 1]], verts[idx[k + 2]]]
        ranges = [cell_range(min(v[a] for v in tri), max(v[a] for v in tri), a) for a in range(3)]
        for ix in ranges[0]:
            for iy in ranges[1]:
                for iz in ranges[2]:
                    cell = (ix, iy, iz)
                    poly = tri
                    for axis, i in enumerate(cell):
                        if counts[axis] == 1 or not poly:
                            continue
                        lo = bmin[axis] + i * steps[axis]
                        hi = sub.bbox_max_studs[axis] if i == counts[axis] - 1 else lo + steps[axis]
                        poly = _clip_polygon(poly, axis, lo, True)
                        if poly:
                            poly = _clip_polygon(poly, axis, hi, False)
                    if len(poly) < 3 or _polygon_area(poly) < 1e-6:
                        continue
                    out_verts, lookup, out_idx = cells.setdefault(cell, ([], {}, []))
                    ids: list[int] = []
                    for v in poly:
                        nv = _normalise(v)
                        key = tuple(round(c, 4) for c in nv)
                        vid = lookup.get(key)  # type: ignore[arg-type]
                        if vid is None:
                            vid = len(out_verts)
                            lookup[key] = vid  # type: ignore[index]
                            out_verts.append(nv)
                        ids.append(vid)
                    for j in range(1, len(ids) - 1):
                        if ids[0] != ids[j] and ids[j] != ids[j + 1] and ids[0] != ids[j + 1]:
                            out_idx.extend((ids[0], ids[j], ids[j + 1]))

    tiles: list[tuple[tuple[int, int, int], RbxSubmeshGeom]] = []
    for cell in sorted(cells):
        out_verts, _lookup, out_idx = cells[cell]
        if not out_idx:
            continue
        positions = [(v[0], v[1], v[2]) for v in out_verts]
        lo = tuple(min(p[a] for p in positions) for a in range(3))
        hi = tuple(max(p[a] for p in positions) for a in range(3))
        tiles.append(
            (
                cell,
                replace(
                    sub,
                    positions_studs=positions,
                    normals_rbx=[(v[3], v[4], v[5]) for v in out_verts],
                    uv1=[(v[6], v[7]) for v in out_verts],
                    colors=[(round(v[8]), round(v[9]), round(v[10])) for v in out_verts]
                    if sub.colors is not None
                    else None,
                    indices_rbx=out_idx,
                    bbox_min_studs=lo,  # type: ignore[arg-type]
                    bbox_max_studs=hi,  # type: ignore[arg-type]
                ),
            )
        )
    return tiles
