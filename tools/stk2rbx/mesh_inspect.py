# SPDX-License-Identifier: GPL-3.0-or-later
"""Binary mesh inspector (.spm and .b3d) & Roblox per-mesh cap auditor.

Follows exact STK 1.5 binary layouts:
  - SPM: src/graphics/sp_mesh_loader.cpp:L87-L441 (STK 1.5)
  - B3D: src/graphics/b3d_mesh_loader.cpp:L446-L810 (STK 1.5)
"""

from __future__ import annotations

import struct
from dataclasses import dataclass, field
from pathlib import Path
from typing import BinaryIO

from .coords import STUDS_PER_METER

# Roblox 3D Importer / BasePart limits
ROBLOX_HARD_TRI_CAP: int = 20_000
ROBLOX_SOFT_TRI_CAP: int = 10_000
ROBLOX_MAX_PART_SIZE_STUDS: float = 2048.0
ROBLOX_MAX_SUBMESHES_PER_IMPORT: int = 200


@dataclass
class SubmeshStats:
    submesh_index: int
    material_id: int
    texture_1: str
    texture_2: str
    vertex_count: int
    triangle_count: int
    bbox_min_m: tuple[float, float, float]
    bbox_max_m: tuple[float, float, float]
    max_triangle_extent_m: float = 0.0

    @property
    def max_triangle_extent_studs(self) -> float:
        return round(self.max_triangle_extent_m * STUDS_PER_METER, 4)

    @property
    def exceeds_20k(self) -> bool:
        return self.triangle_count > ROBLOX_HARD_TRI_CAP

    @property
    def exceeds_10k(self) -> bool:
        return self.triangle_count > ROBLOX_SOFT_TRI_CAP

    @property
    def size_studs(self) -> tuple[float, float, float]:
        return (
            round((self.bbox_max_m[0] - self.bbox_min_m[0]) * STUDS_PER_METER, 4),
            round((self.bbox_max_m[1] - self.bbox_min_m[1]) * STUDS_PER_METER, 4),
            round((self.bbox_max_m[2] - self.bbox_min_m[2]) * STUDS_PER_METER, 4),
        )

    @property
    def exceeds_2048_studs(self) -> bool:
        return any(s > ROBLOX_MAX_PART_SIZE_STUDS for s in self.size_studs)


@dataclass
class MeshAudit:
    file_name: str
    file_size_bytes: int
    mesh_format: str  # "SPMN" | "SPMA" | "SPMS" | "B3D"
    vertex_count: int
    triangle_count: int
    submesh_count: int
    material_count: int
    bbox_min_m: tuple[float, float, float]
    bbox_max_m: tuple[float, float, float]
    submeshes: list[SubmeshStats] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)

    @property
    def size_m(self) -> tuple[float, float, float]:
        return (
            round(self.bbox_max_m[0] - self.bbox_min_m[0], 4),
            round(self.bbox_max_m[1] - self.bbox_min_m[1], 4),
            round(self.bbox_max_m[2] - self.bbox_min_m[2], 4),
        )

    @property
    def size_studs(self) -> tuple[float, float, float]:
        return (
            round((self.bbox_max_m[0] - self.bbox_min_m[0]) * STUDS_PER_METER, 4),
            round((self.bbox_max_m[1] - self.bbox_min_m[1]) * STUDS_PER_METER, 4),
            round((self.bbox_max_m[2] - self.bbox_min_m[2]) * STUDS_PER_METER, 4),
        )

    @property
    def max_submesh_triangles(self) -> int:
        return max((s.triangle_count for s in self.submeshes), default=0)

    @property
    def exceeds_20k_whole(self) -> bool:
        return self.triangle_count > ROBLOX_HARD_TRI_CAP

    @property
    def exceeds_10k_whole(self) -> bool:
        return self.triangle_count > ROBLOX_SOFT_TRI_CAP

    @property
    def exceeds_20k_any_submesh(self) -> bool:
        return any(s.exceeds_20k for s in self.submeshes)

    @property
    def exceeds_10k_any_submesh(self) -> bool:
        return any(s.exceeds_10k for s in self.submeshes)

    @property
    def exceeds_2048_studs(self) -> bool:
        return any(s > ROBLOX_MAX_PART_SIZE_STUDS for s in self.size_studs)

    @property
    def exceeds_200_submeshes(self) -> bool:
        return self.submesh_count > ROBLOX_MAX_SUBMESHES_PER_IMPORT


def _read_exact(f: BinaryIO, n: int) -> bytes:
    data = f.read(n)
    if len(data) != n:
        raise EOFError(f"Unexpected EOF: wanted {n} bytes, got {len(data)}")
    return data


def _update_bbox(
    bmin: list[float], bmax: list[float], x: float, y: float, z: float
) -> None:
    if x < bmin[0]:
        bmin[0] = x
    if y < bmin[1]:
        bmin[1] = y
    if z < bmin[2]:
        bmin[2] = z
    if x > bmax[0]:
        bmax[0] = x
    if y > bmax[1]:
        bmax[1] = y
    if z > bmax[2]:
        bmax[2] = z


def parse_spm(path: Path) -> MeshAudit:
    """Parse a SuperTuxKart .spm mesh (src/graphics/sp_mesh_loader.cpp:L87-L441)."""
    file_size = path.stat().st_size
    with path.open("rb") as f:
        magic = _read_exact(f, 2)
        if magic != b"SP":
            raise ValueError(f"{path.name}: expected 'SP' header, got {magic!r}")

        header_byte = _read_exact(f, 1)[0]
        version = header_byte >> 3
        if version != 1:
            raise ValueError(f"{path.name}: unsupported SPM version {version}")

        type_code = header_byte & ~0x08
        if type_code == 0:
            raise ValueError(f"{path.name}: SPMS space-partitioned mesh unsupported")
        mesh_format = "SPMA" if type_code == 1 else "SPMN"
        is_skinned = mesh_format == "SPMA"

        flags_byte = _read_exact(f, 1)[0]
        read_normal = bool(flags_byte & 0x01)
        read_vcolor = bool((flags_byte >> 1) & 0x01)
        read_tangent = bool((flags_byte >> 2) & 0x01)

        # Header 6-float AABB (skip, compute exact AABB from vertex positions)
        _read_exact(f, 24)

        mat_count = struct.unpack("<H", _read_exact(f, 2))[0]
        materials: list[tuple[str, str]] = []
        for _ in range(mat_count):
            t1_len = _read_exact(f, 1)[0]
            t1 = _read_exact(f, t1_len).split(b"\x00", 1)[0].decode("utf-8", errors="replace") if t1_len > 0 else ""
            t2_len = _read_exact(f, 1)[0]
            t2 = _read_exact(f, t2_len).split(b"\x00", 1)[0].decode("utf-8", errors="replace") if t2_len > 0 else ""
            materials.append((t1, t2))

        sector_count = struct.unpack("<H", _read_exact(f, 2))[0]
        submeshes: list[SubmeshStats] = []
        g_min = [float("inf"), float("inf"), float("inf")]
        g_max = [float("-inf"), float("-inf"), float("-inf")]
        total_verts = 0
        total_tris = 0

        for _ in range(sector_count):
            mat_size = struct.unpack("<H", _read_exact(f, 2))[0]
            for _ in range(mat_size):
                v_count, i_count, mat_id = struct.unpack("<IIH", _read_exact(f, 10))
                if mat_id >= len(materials):
                    raise ValueError(f"{path.name}: invalid mat_id {mat_id}")
                tex1, tex2 = materials[mat_id]
                uv_one = len(tex1) > 0
                uv_two = len(tex2) > 0

                s_min = [float("inf"), float("inf"), float("inf")]
                s_max = [float("-inf"), float("-inf"), float("-inf")]
                verts: list[tuple[float, float, float]] = []

                for _ in range(v_count):
                    px, py, pz = struct.unpack("<fff", _read_exact(f, 12))
                    verts.append((px, py, pz))
                    _update_bbox(s_min, s_max, px, py, pz)
                    _update_bbox(g_min, g_max, px, py, pz)
                    if read_normal:
                        _read_exact(f, 4)
                    if read_vcolor:
                        ci = _read_exact(f, 1)[0]
                        if ci != 128:
                            _read_exact(f, 3)
                    if uv_one:
                        _read_exact(f, 4)
                        if uv_two:
                            _read_exact(f, 4)
                        if read_tangent:
                            _read_exact(f, 4)
                    if is_skinned:
                        _read_exact(f, 16)

                idx_fmt = "<I" if v_count > 65535 else ("<H" if v_count > 255 else "<B")
                idx_size = struct.calcsize(idx_fmt)
                idx_bytes = _read_exact(f, i_count * idx_size)
                max_tri_ext = 0.0
                if i_count >= 3 and verts:
                    idxs = [struct.unpack_from(idx_fmt, idx_bytes, k * idx_size)[0] for k in range(i_count)]
                    for t in range(0, len(idxs) - 2, 3):
                        a, b, c = verts[idxs[t]], verts[idxs[t + 1]], verts[idxs[t + 2]]
                        ext = max(
                            max(a[0], b[0], c[0]) - min(a[0], b[0], c[0]),
                            max(a[1], b[1], c[1]) - min(a[1], b[1], c[1]),
                            max(a[2], b[2], c[2]) - min(a[2], b[2], c[2]),
                        )
                        if ext > max_tri_ext:
                            max_tri_ext = ext

                tri_count = i_count // 3
                total_verts += v_count
                total_tris += tri_count
                submeshes.append(
                    SubmeshStats(
                        submesh_index=len(submeshes),
                        material_id=mat_id,
                        texture_1=tex1,
                        texture_2=tex2,
                        vertex_count=v_count,
                        triangle_count=tri_count,
                        bbox_min_m=(s_min[0], s_min[1], s_min[2]),
                        bbox_max_m=(s_max[0], s_max[1], s_max[2]),
                        max_triangle_extent_m=round(max_tri_ext, 4),
                    )
                )

    if total_verts == 0:
        g_min = [0.0, 0.0, 0.0]
        g_max = [0.0, 0.0, 0.0]

    notes: list[str] = []
    if len(submeshes) > 1:
        notes.append(f"Multi-material mesh ({len(submeshes)} submeshes): split per material for Roblox SurfaceAppearance")
    return MeshAudit(
        file_name=path.name,
        file_size_bytes=file_size,
        mesh_format=mesh_format,
        vertex_count=total_verts,
        triangle_count=total_tris,
        submesh_count=len(submeshes),
        material_count=len(materials),
        bbox_min_m=(g_min[0], g_min[1], g_min[2]),
        bbox_max_m=(g_max[0], g_max[1], g_max[2]),
        submeshes=submeshes,
        notes=notes,
    )


def parse_b3d(path: Path) -> MeshAudit:
    """Parse a Blitz3D .b3d mesh (src/graphics/b3d_mesh_loader.cpp:L446-L810) through `b3d_reader`."""
    from .b3d_reader import read_b3d_mesh  # imports kart_emit, which this module stays free of at import time

    mesh = read_b3d_mesh(path)
    submeshes = [
        SubmeshStats(
            submesh_index=s.submesh_index,
            material_id=s.material_id,
            texture_1=s.texture_1,
            texture_2=s.texture_2,
            vertex_count=len(s.positions_stk),
            triangle_count=len(s.indices_stk) // 3,
            bbox_min_m=s.bbox_min_stk,
            bbox_max_m=s.bbox_max_stk,
        )
        for s in mesh.submeshes
    ]
    return MeshAudit(
        file_name=path.name,
        file_size_bytes=path.stat().st_size,
        mesh_format="B3D",
        vertex_count=sum(s.vertex_count for s in submeshes),
        triangle_count=sum(s.triangle_count for s in submeshes),
        submesh_count=len(submeshes),
        material_count=len(mesh.materials),
        bbox_min_m=mesh.bbox_min_stk,
        bbox_max_m=mesh.bbox_max_stk,
        submeshes=submeshes,
    )


def audit_mesh(path: Path) -> MeshAudit:
    """Inspect a .spm or .b3d mesh file and return triangle/bounds audit."""
    ext = path.suffix.lower()
    if ext == ".spm":
        return parse_spm(path)
    if ext == ".b3d":
        return parse_b3d(path)
    raise ValueError(f"Unsupported mesh extension '{path.suffix}' for {path.name}")
