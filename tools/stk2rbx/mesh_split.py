# SPDX-License-Identifier: GPL-3.0-or-later
"""Partition visual meshes above Roblox's per-MeshPart triangle cap (no STK source: an engine limit).

Only the rendered geometry is split; collision chunks come from a separate path (track_emit.build_track_collision_chunks).
Triangles are never clipped, merged or re-wound, so the triangle count and every vertex attribute are preserved.
"""

from __future__ import annotations

import math
from dataclasses import replace
from typing import Sequence

from .kart_emit import RbxSubmeshGeom


def triangle_count(sub: RbxSubmeshGeom) -> int:
    return len(sub.indices_rbx) // 3


def _take_triangles(sub: RbxSubmeshGeom, ids: Sequence[int]) -> RbxSubmeshGeom:
    """``sub`` reduced to the triangles ``ids``: unused vertices dropped, indices remapped, bbox recomputed."""
    remap: dict[int, int] = {}
    indices = [remap.setdefault(i, len(remap)) for t in ids for i in sub.indices_rbx[3 * t : 3 * t + 3]]
    order = list(remap)
    positions = [sub.positions_studs[i] for i in order]
    return replace(
        sub,
        positions_studs=positions,
        normals_rbx=[sub.normals_rbx[i] for i in order],
        uv1=[sub.uv1[i] for i in order] if sub.uv1 else [],
        indices_rbx=indices,
        bbox_min_studs=tuple(min(p[a] for p in positions) for a in range(3)),  # type: ignore[arg-type]
        bbox_max_studs=tuple(max(p[a] for p in positions) for a in range(3)),  # type: ignore[arg-type]
        skin_rows=[sub.skin_rows[i] for i in order] if sub.skin_rows is not None else None,
        colors=[sub.colors[i] for i in order] if sub.colors is not None else None,
    )


def split_by_triangle_limit(sub: RbxSubmeshGeom, max_triangles: int) -> list[RbxSubmeshGeom]:
    """The fewest spatial chunks of at most ``max_triangles``; ``[sub]`` itself when it already fits.

    Recursive cuts across the longest axis of the triangle centroids, sized so chunks come out near-equal.
    """
    if max_triangles < 1:
        raise ValueError("max_triangles must be positive")
    total = triangle_count(sub)
    if total <= max_triangles:
        return [sub]
    pos, idx = sub.positions_studs, sub.indices_rbx
    centroids = [
        tuple(sum(pos[idx[3 * t + k]][a] for k in range(3)) / 3.0 for a in range(3)) for t in range(total)
    ]

    def cut(ids: list[int]) -> list[list[int]]:
        if len(ids) <= max_triangles:
            return [sorted(ids)]  # source triangle order inside a chunk
        parts = math.ceil(len(ids) / max_triangles)
        spans = [max(centroids[t][a] for t in ids) - min(centroids[t][a] for t in ids) for a in range(3)]
        axis = spans.index(max(spans))
        ordered = sorted(ids, key=lambda t: (centroids[t][axis], t))
        half = math.ceil(len(ids) * (parts // 2) / parts)
        return cut(ordered[:half]) + cut(ordered[half:])

    return [_take_triangles(sub, ids) for ids in cut(list(range(total)))]


def _concat(subs: Sequence[RbxSubmeshGeom]) -> RbxSubmeshGeom:
    """One primitive from same-texture submeshes (skin rows must be present on all or none of them)."""
    if len(subs) == 1:
        return subs[0]
    indices: list[int] = []
    base = 0
    for s in subs:
        indices.extend(i + base for i in s.indices_rbx)
        base += len(s.positions_studs)
    positions = [p for s in subs for p in s.positions_studs]
    skinned = all(s.skin_rows is not None for s in subs)
    return replace(
        subs[0],
        positions_studs=positions,
        normals_rbx=[n for s in subs for n in s.normals_rbx],
        uv1=[u for s in subs for u in s.uv1],
        indices_rbx=indices,
        bbox_min_studs=tuple(min(p[a] for p in positions) for a in range(3)),  # type: ignore[arg-type]
        bbox_max_studs=tuple(max(p[a] for p in positions) for a in range(3)),  # type: ignore[arg-type]
        skin_rows=[r for s in subs for r in s.skin_rows or []] if skinned else None,
        colors=[c for s in subs for c in s.colors or []] if all(s.colors is not None for s in subs) else None,
    )


def merge_by_texture(subs: Sequence[RbxSubmeshGeom]) -> list[RbxSubmeshGeom]:
    """One primitive per texture, in first-use order. Roblox's importer makes a separate MeshPart out of every
    primitive of a skinned mesh, and only the first one is used."""
    by_texture: dict[str, list[RbxSubmeshGeom]] = {}
    for s in subs:
        by_texture.setdefault(s.texture_1, []).append(s)
    return [_concat(group) for group in by_texture.values()]


def partition_by_material(subs: Sequence[RbxSubmeshGeom], max_triangles: int) -> list[list[RbxSubmeshGeom]]:
    """Split a multi-submesh part (a kart driver or wheel) into parts of at most ``max_triangles``.

    ``[list(subs)]`` unchanged when the part fits. Otherwise each returned part holds ONE texture (material
    boundaries first, so every MeshPart can carry its own texture) as a single primitive; a submesh that is itself
    over the cap is split spatially.
    """
    if sum(triangle_count(s) for s in subs) <= max_triangles:
        return [list(subs)]
    by_texture: dict[str, list[RbxSubmeshGeom]] = {}
    for s in subs:
        by_texture.setdefault(s.texture_1, []).append(s)
    parts: list[list[RbxSubmeshGeom]] = []
    for group in by_texture.values():
        current: list[RbxSubmeshGeom] = []
        used = 0
        for piece in (p for s in group for p in split_by_triangle_limit(s, max_triangles)):
            if current and used + triangle_count(piece) > max_triangles:
                parts.append([_concat(current)])
                current, used = [], 0
            current.append(piece)
            used += triangle_count(piece)
        parts.append([_concat(current)])
    return parts
