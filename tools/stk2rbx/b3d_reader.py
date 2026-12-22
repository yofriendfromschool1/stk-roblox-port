# SPDX-License-Identifier: GPL-3.0-or-later
"""Pure-Python Blitz3D (`.b3d` v0.01) reader returning the same `SpmMeshData` as `read_spm_mesh`.

ported from src/graphics/b3d_mesh_loader.cpp:L133-L303, L446-L1336 and lib/irrlicht/source/Irrlicht/CSkinnedMesh.cpp
(STK 1.5)

Geometry stays in Irrlicht (= STK) space: no axis swap and no V flip. `convert_submesh_to_rbx` mirrors it exactly as
it does `.spm` geometry. A skinned `.b3d` is exported as STK shows it: `createMesh` asks Irrlicht for the frame
(kart.xml `straight` for a kart body, else 0), which software-skins the vertices before they are converted
(b3d_mesh_loader.cpp:L105, CSkinnedMesh.cpp:L75-L87). No skeleton is exported.

Brush and texture blend / fx flags are read and not applied: STK 1.5 takes the material from the texture file name
and `materials.xml` (b3d_mesh_loader.cpp:L288-L297).
"""

from __future__ import annotations

import math
import struct
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterator, Optional

from .kart_emit import SpmMeshData, SpmSubmeshGeom, Vec2, Vec3, _bbox_from_points, _merge_bboxes
from .spm_armature import affine_inverse, mat_mul

MAGIC = b"BB3D"
MAX_NODE_DEPTH = 64
MAX_BRUSH_TEXTURES = 64
STK_TEXTURE_SLOTS = 8  # lib/irrlicht/include/IrrCompileConfig.h:L136
SECONDARY_UV_FLAG = 65536  # b3d_mesh_loader.cpp:L1211-L1219
KEY_POSITION, KEY_SCALE, KEY_ROTATION = 1, 2, 4
_KEY_WIDTH = {KEY_POSITION: 3, KEY_SCALE: 3, KEY_ROTATION: 4}

# A node transform: rows of (r0, r1, r2, translation)
Affine = tuple[tuple[float, float, float, float], ...]
IDENTITY: Affine = ((1.0, 0.0, 0.0, 0.0), (0.0, 1.0, 0.0, 0.0), (0.0, 0.0, 1.0, 0.0))


@dataclass
class B3dTexture:
    name: str
    flags: int
    scale: Vec2


@dataclass
class B3dBrush:
    name: str
    rgba: tuple[float, float, float, float]
    blend: int
    fx: int
    slots: list[Optional[B3dTexture]]  # after the secondary-UV swap, before empty slots compact away

    @property
    def textures(self) -> list[B3dTexture]:
        """Irrlicht's layer list: empty slots removed (b3d_mesh_loader.cpp:L1222-L1233)."""
        return [t for t in self.slots if t is not None]


@dataclass
class B3dVertex:
    pos: Vec3
    normal: Vec3
    rgba: Optional[tuple[float, float, float, float]]
    uv: Vec2
    uv2: Optional[Vec2]


@dataclass
class B3dTris:
    mesh_brush: int
    brush: int
    indices: list[int]  # into B3dModel.vertices
    normals_in_file: bool


@dataclass
class B3dNode:
    name: str
    bind: Affine  # parent chain applied
    parent: int  # index into B3dModel.nodes, -1 for a root
    position: Vec3
    scale: Vec3
    rotation: tuple[float, float, float, float]  # w, x, y, z
    # channel (KEY_*) -> zero-based frame -> value. A key that does not advance the channel's last frame is dropped,
    # as CSkinnedMesh::finalize does (CSkinnedMesh.cpp:L909-L1000)
    keys: dict[int, dict[int, tuple[float, ...]]] = field(default_factory=dict)
    weights: dict[int, float] = field(default_factory=dict)  # vertex index -> summed positive weight


@dataclass
class B3dModel:
    version: int = 0
    textures: list[B3dTexture] = field(default_factory=list)
    brushes: list[B3dBrush] = field(default_factory=list)
    vertices: list[B3dVertex] = field(default_factory=list)
    tris: list[B3dTris] = field(default_factory=list)
    nodes: list[B3dNode] = field(default_factory=list)
    anim_fps: float = 0.0

    @property
    def animation_frames(self) -> int:
        """The last keyed frame of any node (CSkinnedMesh.cpp:L812-L829)."""
        return max((max(channel) for n in self.nodes for channel in n.keys.values() if channel), default=0)

    @property
    def rigged(self) -> bool:
        """Weighted bones with keys past the first frame: STK animates this model."""
        return self.animation_frames > 0 and any(n.weights for n in self.nodes)

    def pose(self, frame: int) -> dict[int, Affine]:
        """Vertex -> the matrix Irrlicht's software skinning applies to it at ``frame``: the weighted sum over its
        joints of (animated global) x (bind global)^-1 (CSkinnedMesh.cpp:L457-L556, normalised weights)."""
        if not any(n.weights for n in self.nodes):
            return {}
        frames = self.animation_frames
        animated: list[list[list[float]]] = []
        for node in self.nodes:
            local = _animated_local(node, frame, frames)
            animated.append(mat_mul(animated[node.parent], local) if node.parent >= 0 else local)
        sums: dict[int, list[float]] = {}
        totals: dict[int, float] = {}
        for node, world in zip(self.nodes, animated):
            if not node.weights:
                continue
            try:
                pull = mat_mul(world, affine_inverse(_square(node.bind)))
            except ValueError as exc:
                raise ValueError(f"bone {node.name!r} has a singular bind transform") from exc
            flat = [pull[r][c] for r in range(3) for c in range(4)]
            for vertex, weight in node.weights.items():
                total = sums.setdefault(vertex, [0.0] * 12)
                for k in range(12):
                    total[k] += flat[k] * weight
                totals[vertex] = totals.get(vertex, 0.0) + weight
        return {
            v: tuple(tuple(s[r * 4 + c] / totals[v] for c in range(4)) for r in range(3)) for v, s in sums.items()
        }

    def influences(self) -> dict[int, list[tuple[int, float]]]:
        """Vertex -> at most four (joint index, weight), heaviest first, summing to 1 (b3d_mesh_loader.cpp:L206-L240)."""
        by_vertex: dict[int, list[tuple[int, float]]] = {}
        joint = 0
        for node in self.nodes:
            if not node.weights:
                continue
            for vertex, weight in node.weights.items():
                by_vertex.setdefault(vertex, []).append((joint, weight))
            joint += 1
        for vertex, pairs in by_vertex.items():
            top = sorted(pairs, key=lambda p: -p[1])[:4]
            total = sum(w for _, w in top)
            by_vertex[vertex] = [(j, w / total) for j, w in top]
        return by_vertex


def _compose(a: Affine, b: Affine) -> Affine:
    return tuple(
        tuple(
            a[r][0] * b[0][c] + a[r][1] * b[1][c] + a[r][2] * b[2][c] + (a[r][3] if c == 3 else 0.0) for c in range(4)
        )
        for r in range(3)
    )


def local_matrix(position: Vec3, scale: Vec3, wxyz: tuple[float, float, float, float]) -> Affine:
    """T * R * S as `readChunkNODE` builds it (b3d_mesh_loader.cpp:L464-L477).

    R is Irrlicht's `getMatrix_transposed` (lib/irrlicht/include/quaternion.h:L411-L434): the transpose of the textbook
    matrix of the stored quaternion. The quaternion is not normalised, as upstream."""
    w, x, y, z = wxyz
    rows = (
        (1 - 2 * y * y - 2 * z * z, 2 * x * y + 2 * z * w, 2 * x * z - 2 * y * w),
        (2 * x * y - 2 * z * w, 1 - 2 * x * x - 2 * z * z, 2 * z * y + 2 * x * w),
        (2 * x * z + 2 * y * w, 2 * z * y - 2 * x * w, 1 - 2 * x * x - 2 * y * y),
    )
    return tuple(
        (rows[r][0] * scale[0], rows[r][1] * scale[1], rows[r][2] * scale[2], position[r]) for r in range(3)
    )


def _square(m: Affine) -> list[list[float]]:
    return [list(row) for row in m] + [[0.0, 0.0, 0.0, 1.0]]


def _slerp(a: tuple[float, ...], b: tuple[float, ...], t: float) -> tuple[float, ...]:
    """Irrlicht `quaternion::slerp` (lib/irrlicht/include/quaternion.h:L531-L552): short way, linear when close."""
    dot = sum(x * y for x, y in zip(a, b))
    if dot < 0.0:
        a, dot = tuple(-x for x in a), -dot
    if dot <= 0.95:
        theta = math.acos(dot)
        fa, fb = math.sin(theta * (1.0 - t)) / math.sin(theta), math.sin(theta * t) / math.sin(theta)
    else:
        fa, fb = 1.0 - t, t
    return tuple(fa * x + fb * y for x, y in zip(a, b))


def _sample(channel: dict[int, tuple[float, ...]], frame: int, frames: int, rotation: bool) -> Optional[tuple]:
    """A channel's value at ``frame``. Irrlicht pads it to both ends of the animation, so it holds its first and last
    key; past the animation's end it keeps the node's own value (None)."""
    if not channel or frame > frames:
        return None
    keyed = sorted(channel)
    after = next((f for f in keyed if f >= frame), None)
    if after is None:
        return channel[keyed[-1]]
    if after == frame or after == keyed[0]:
        return channel[after]
    before = max(f for f in keyed if f < frame)
    t = (frame - before) / (after - before)
    if rotation:
        return _slerp(channel[before], channel[after], t)
    return tuple(a + (b - a) * t for a, b in zip(channel[before], channel[after]))


def _animated_local(node: "B3dNode", frame: int, frames: int) -> list[list[float]]:
    """A node with keys is rebuilt from them, and scaled only when it has scale keys; one without keeps its bind
    transform (CSkinnedMesh.cpp:L162-L230)."""
    if not any(node.keys.values()):
        return _square(local_matrix(node.position, node.scale, node.rotation))
    position = _sample(node.keys.get(KEY_POSITION, {}), frame, frames, False) or node.position
    rotation = _sample(node.keys.get(KEY_ROTATION, {}), frame, frames, True) or node.rotation
    scale: Vec3 = (1.0, 1.0, 1.0)
    if node.keys.get(KEY_SCALE):
        scale = _sample(node.keys[KEY_SCALE], frame, frames, False) or node.scale
    return _square(local_matrix(position, scale, rotation))


def _finite(value: float, fallback: float) -> float:
    return value if math.isfinite(value) else fallback


class _Reader:
    def __init__(self, data: bytes, label: str) -> None:
        self.data = data
        self.label = label
        self.model = B3dModel()
        self.mesh_start = 0  # global index of the last MESH's first vertex: BONE ids are relative to it
        self.mesh_end = 0

    def fail(self, message: str) -> ValueError:
        return ValueError(f"{self.label}: {message}")

    def unpack(self, fmt: str, pos: int, end: int) -> tuple:
        if pos + struct.calcsize(fmt) > end:
            raise self.fail("chunk is shorter than its fields")
        return struct.unpack_from(fmt, self.data, pos)

    def string(self, pos: int, end: int) -> tuple[str, int]:
        stop = self.data.find(b"\x00", pos, end)
        if stop < 0:
            raise self.fail("unterminated string")
        raw = self.data[pos:stop]
        try:
            return raw.decode("utf-8"), stop + 1
        except UnicodeDecodeError:
            return raw.decode("cp1252", errors="replace"), stop + 1

    def chunks(self, pos: int, end: int) -> Iterator[tuple[bytes, int, int]]:
        """(tag, payload start, payload end) of each child chunk; a child may not leave its parent."""
        while pos < end:
            if pos + 8 > end:
                raise self.fail("truncated chunk header")
            tag = self.data[pos : pos + 4]
            length = struct.unpack_from("<i", self.data, pos + 4)[0]
            if length < 0 or length > end - pos - 8:
                raise self.fail(f"chunk {tag!r} length {length} leaves its parent")
            yield tag, pos + 8, pos + 8 + length
            pos += 8 + length

    def read(self) -> B3dModel:
        data = self.data
        if len(data) < 12 or data[:4] != MAGIC:
            raise self.fail("expected 'BB3D' header")
        size = struct.unpack_from("<i", data, 4)[0]
        if size < 4 or size > len(data) - 8:
            raise self.fail("truncated file (BB3D length)")
        end = 8 + size
        self.model.version = struct.unpack_from("<i", data, 8)[0]
        if not 0 <= self.model.version < 100:  # a new major version is not readable (Blitz3D file format 0.01)
            raise self.fail(f"unsupported BB3D version {self.model.version}")
        for tag, start, stop in self.chunks(12, end):
            if tag == b"TEXS":
                self.texs(start, stop)
            elif tag == b"BRUS":
                self.brus(start, stop)
            elif tag == b"NODE":
                self.node(start, stop, IDENTITY, -1, 0)
        return self.model

    def texs(self, pos: int, end: int) -> None:
        while pos < end:
            name, pos = self.string(pos, end)
            flags, _blend, _px, _py, sx, sy, _angle = self.unpack("<ii5f", pos, end)
            pos += 28
            self.model.textures.append(
                B3dTexture(name.replace("\\", "/"), flags, (_finite(sx, 1.0), _finite(sy, 1.0)))
            )

    def brus(self, pos: int, end: int) -> None:
        count = self.unpack("<i", pos, end)[0]
        if not 0 <= count <= MAX_BRUSH_TEXTURES:
            raise self.fail(f"brush texture count {count} out of range")
        pos += 4
        textures = self.model.textures
        while pos < end:
            name, pos = self.string(pos, end)
            r, g, b, a, _shininess, blend, fx = self.unpack("<5fii", pos, end)
            pos += 28
            ids = self.unpack(f"<{count}i", pos, end)
            pos += 4 * count
            slots: list[Optional[B3dTexture]] = [
                textures[i] if 0 <= i < len(textures) else None for i in ids[:STK_TEXTURE_SLOTS]
            ]
            slots += [None] * (2 - len(slots))
            if slots[0] is not None and slots[0].flags & SECONDARY_UV_FLAG:
                slots[0], slots[1] = slots[1], slots[0]
            rgba = (_finite(r, 1.0), _finite(g, 1.0), _finite(b, 1.0), _finite(a, 1.0))
            self.model.brushes.append(B3dBrush(name, rgba, blend, fx, slots))

    def brush_id(self, value: int) -> int:
        if value != -1 and not 0 <= value < len(self.model.brushes):
            raise self.fail(f"brush id {value} out of range")
        return value

    def node(self, pos: int, end: int, parent: Affine, parent_index: int, depth: int) -> None:
        if depth >= MAX_NODE_DEPTH:
            raise self.fail("node hierarchy is too deep")
        name, pos = self.string(pos, end)
        values = self.unpack("<10f", pos, end)
        if not all(math.isfinite(v) for v in values):
            raise self.fail(f"node {name!r} has a non-finite transform")
        pos += 40
        bind = _compose(parent, local_matrix(values[0:3], values[3:6], values[6:10]))
        node = B3dNode(name, bind, parent_index, values[0:3], values[3:6], values[6:10])
        index = len(self.model.nodes)
        self.model.nodes.append(node)
        for tag, start, stop in self.chunks(pos, end):
            if tag == b"NODE":
                self.node(start, stop, bind, index, depth + 1)
            elif tag == b"MESH":
                self.mesh(start, stop, bind)
            elif tag == b"BONE":
                self.bone(start, stop, node)
            elif tag == b"KEYS":
                self.keys(start, stop, node)
            elif tag == b"ANIM":
                _flags, _frames, fps = self.unpack("<iif", start, stop)
                self.model.anim_fps = _finite(fps, 0.0)

    def mesh(self, pos: int, end: int, bind: Affine) -> None:
        mesh_brush = self.brush_id(self.unpack("<i", pos, end)[0])
        self.mesh_start = len(self.model.vertices)
        normals_in_file = False
        for tag, start, stop in self.chunks(pos + 4, end):
            if tag == b"VRTS":
                normals_in_file = self.vrts(start, stop, bind) or normals_in_file
            elif tag == b"TRIS":
                self.tris(start, stop, mesh_brush, normals_in_file)
        self.mesh_end = len(self.model.vertices)

    def vrts(self, pos: int, end: int, bind: Affine) -> bool:
        flags, sets, size = self.unpack("<iii", pos, end)
        if not (0 <= sets < 3 and 0 <= size < 4):  # b3d_mesh_loader.cpp:L653-L658
            raise self.fail(f"unsupported texture coordinate layout {sets}x{size}")
        has_normal, has_colour = bool(flags & 1), bool(flags & 2)
        width = 3 + (3 if has_normal else 0) + (4 if has_colour else 0) + sets * size
        payload = end - pos - 12
        if payload % (4 * width):
            raise self.fail("VRTS length is not a whole number of vertices")
        m0, m1, m2 = bind
        for row in struct.iter_unpack(f"<{width}f", self.data[pos + 12 : end]):
            x, y, z = row[0], row[1], row[2]
            if not (math.isfinite(x) and math.isfinite(y) and math.isfinite(z)):
                raise self.fail("non-finite vertex position")
            position = (
                m0[0] * x + m0[1] * y + m0[2] * z + m0[3],
                m1[0] * x + m1[1] * y + m1[2] * z + m1[3],
                m2[0] * x + m2[1] * y + m2[2] * z + m2[3],
            )
            at = 3
            normal = (0.0, 0.0, 0.0)
            if has_normal:
                nx, ny, nz = (_finite(v, 0.0) for v in row[3:6])
                normal = _unit(
                    (
                        m0[0] * nx + m0[1] * ny + m0[2] * nz,
                        m1[0] * nx + m1[1] * ny + m1[2] * nz,
                        m2[0] * nx + m2[1] * ny + m2[2] * nz,
                    )
                )
                at = 6
            colour = None
            if has_colour:
                colour = tuple(_finite(v, 1.0) for v in row[at : at + 4])
                at += 4
            uv, uv2 = (0.0, 0.0), None
            if sets >= 1 and size >= 2:
                uv = (_finite(row[at], 0.0), _finite(row[at + 1], 0.0))
            if sets > 1 and size > 1:
                uv2 = (_finite(row[at + size], 0.0), _finite(row[at + size + 1], 0.0))
            self.model.vertices.append(B3dVertex(position, normal, colour, uv, uv2))
        return has_normal

    def tris(self, pos: int, end: int, mesh_brush: int, normals_in_file: bool) -> None:
        brush = self.brush_id(self.unpack("<i", pos, end)[0])
        payload = end - pos - 4
        if payload % 12:
            raise self.fail("TRIS length is not a whole number of triangles")
        local = struct.unpack_from(f"<{payload // 4}i", self.data, pos + 4)
        count = len(self.model.vertices) - self.mesh_start
        if local and not (0 <= min(local) and max(local) < count):
            raise self.fail("triangle vertex index out of range")
        self.model.tris.append(B3dTris(mesh_brush, brush, [self.mesh_start + i for i in local], normals_in_file))

    def bone(self, pos: int, end: int, node: B3dNode) -> None:
        if (end - pos) % 8:
            raise self.fail("BONE length is not a whole number of weights")
        for vertex, weight in struct.iter_unpack("<if", self.data[pos:end]):
            index = self.mesh_start + vertex
            if not 0 <= vertex < self.mesh_end - self.mesh_start:
                raise self.fail("bone weight vertex index out of range")
            if math.isfinite(weight) and weight > 0.0:  # b3d_mesh_loader.cpp:L887
                node.weights[index] = node.weights.get(index, 0.0) + weight

    def keys(self, pos: int, end: int, node: B3dNode) -> None:
        flags = self.unpack("<i", pos, end)[0]
        channels = [c for c in (KEY_POSITION, KEY_SCALE, KEY_ROTATION) if flags & c]
        record = 4 + 4 * sum(_KEY_WIDTH[c] for c in channels)
        if (end - pos - 4) % record:
            raise self.fail("KEYS length is not a whole number of keys")
        for at in range(pos + 4, end, record):
            frame = struct.unpack_from("<i", self.data, at)[0] - 1  # file frames count from 1
            at += 4
            for channel in channels:
                width = _KEY_WIDTH[channel]
                value = struct.unpack_from(f"<{width}f", self.data, at)
                if not all(math.isfinite(v) for v in value):
                    raise self.fail("non-finite key")
                keyed = node.keys.setdefault(channel, {})
                if not keyed or frame > next(reversed(keyed)):
                    keyed[frame] = value
                at += 4 * width


def _unit(v: Vec3) -> Vec3:
    length = math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2])
    return (v[0] / length, v[1] / length, v[2] / length) if length > 1e-12 else (0.0, 0.0, 0.0)


def parse_b3d_model(data: bytes, label: str = "b3d") -> B3dModel:
    """Parse a whole `.b3d` file; raises `ValueError` on anything truncated or out of range."""
    return _Reader(data, label).read()


def _face_normals(positions: list[Vec3], indices: list[int]) -> list[Vec3]:
    """Irrlicht's generated normals: the unweighted sum of the unit face normals (b3d_mesh_loader.cpp:L582-L603)."""
    sums = [[0.0, 0.0, 0.0] for _ in positions]
    for k in range(0, len(indices), 3):
        a, b, c = (positions[i] for i in indices[k : k + 3])
        e1 = (b[0] - a[0], b[1] - a[1], b[2] - a[2])
        e2 = (c[0] - a[0], c[1] - a[1], c[2] - a[2])
        n = _unit((e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0]))
        for i in indices[k : k + 3]:
            for axis in range(3):
                sums[i][axis] += n[axis]
    return [_unit((s[0], s[1], s[2])) for s in sums]


def _byte(value: float) -> int:
    return max(0, min(255, int(value * 255.0 + 0.5)))


def _on_disk_name(texture: str, folder: Optional[dict[str, str]]) -> str:
    """STK loads a b3d texture by base name from beside the model (b3d_mesh_loader.cpp:L1348-L1362). The file's real
    spelling is returned so a case-sensitive filesystem (the Linux publish job) finds it too."""
    base = texture.rsplit("/", 1)[-1]
    return folder.get(base.lower(), base) if folder else base


def _brush_textures(model: B3dModel, mesh_brush: int, brush: int) -> tuple[str, str]:
    """Texture names as `loadTextures` records them: the mesh brush first, the triangle brush over it
    (b3d_mesh_loader.cpp:L559-L564, L759-L766, L1364-L1376)."""
    first = second = ""
    for index in (mesh_brush, brush):
        if index < 0:
            continue
        for layer, texture in enumerate(model.brushes[index].textures):
            if not texture.name:
                continue
            if layer == 0:
                first = texture.name
            else:
                second = texture.name
    return first, second


@dataclass
class _Part:
    texture_1: str
    texture_2: str
    positions: list[Vec3] = field(default_factory=list)
    normals: list[Vec3] = field(default_factory=list)
    uv1: list[Vec2] = field(default_factory=list)
    uv2: list[Optional[Vec2]] = field(default_factory=list)
    colours: list[tuple[int, int, int]] = field(default_factory=list)
    indices: list[int] = field(default_factory=list)


def to_mesh_data(
    model: B3dModel, file_name: str, folder: Optional[dict[str, str]] = None, frame: int = 0
) -> SpmMeshData:
    """One submesh per texture pair, as `toSPM` merges buffers of the same material (b3d_mesh_loader.cpp:L268-L288).

    ``folder`` maps lower-case file names beside the model to their real spelling; ``frame`` is the animation frame a
    skinned model is posed at."""
    pose = model.pose(frame)
    parts: dict[tuple[str, str], _Part] = {}
    for tris in model.tris:
        if not tris.indices:
            continue
        brush = model.brushes[tris.brush] if tris.brush >= 0 else None
        texture_1, texture_2 = (_on_disk_name(t, folder) for t in _brush_textures(model, tris.mesh_brush, tris.brush))
        scale = brush.textures[0].scale if brush is not None and brush.textures else (1.0, 1.0)
        local: dict[int, int] = {}
        order: list[int] = []
        indices: list[int] = []
        for i in tris.indices:
            if i not in local:
                local[i] = len(order)
                order.append(i)
            indices.append(local[i])
        vertices = [model.vertices[i] for i in order]
        positions = [v.pos for v in vertices]
        normals = [v.normal for v in vertices] if tris.normals_in_file else _face_normals(positions, indices)
        part = parts.setdefault((texture_1.lower(), texture_2.lower()), _Part(texture_1, texture_2))
        offset = len(part.positions)
        for slot, i in enumerate(order):
            m = pose.get(i)
            if m is None:
                continue
            x, y, z = positions[slot]
            positions[slot] = tuple(m[r][0] * x + m[r][1] * y + m[r][2] * z + m[r][3] for r in range(3))
            nx, ny, nz = normals[slot]
            normals[slot] = _unit(tuple(m[r][0] * nx + m[r][1] * ny + m[r][2] * nz for r in range(3)))
        part.positions.extend(positions)
        part.normals.extend(n if n != (0.0, 0.0, 0.0) else (0.0, 1.0, 0.0) for n in normals)
        part.uv1.extend((v.uv[0] * scale[0], v.uv[1] * scale[1]) for v in vertices)
        part.uv2.extend(v.uv2 for v in vertices)
        for v in vertices:
            # a vertex without its own colour takes the triangle brush's (b3d_mesh_loader.cpp:L819-L827)
            rgba = v.rgba if v.rgba is not None else (brush.rgba if brush is not None else (1.0, 1.0, 1.0, 1.0))
            part.colours.append((_byte(rgba[0]), _byte(rgba[1]), _byte(rgba[2])))
        part.indices.extend(offset + i for i in indices)

    submeshes: list[SpmSubmeshGeom] = []
    for number, part in enumerate(parts.values()):
        # white everywhere on a textured mesh changes nothing; an untextured one is drawn in these colours
        plain = bool(part.texture_1) and all(c == (255, 255, 255) for c in part.colours)
        two_layers = bool(part.texture_1 and part.texture_2) and all(uv is not None for uv in part.uv2)
        bmin, bmax = _bbox_from_points(part.positions)
        submeshes.append(
            SpmSubmeshGeom(
                submesh_index=number,
                material_id=number,
                texture_1=part.texture_1,
                texture_2=part.texture_2,
                positions_stk=part.positions,
                normals_stk=part.normals,
                uv1=part.uv1,
                indices_stk=part.indices,
                bbox_min_stk=bmin,
                bbox_max_stk=bmax,
                vcolors_srgb=None if plain else part.colours,
                uv2=[uv for uv in part.uv2 if uv is not None] if two_layers else None,
            )
        )
    # a mesh with no triangles loads in STK and draws nothing
    bmin, bmax = _merge_bboxes([(s.bbox_min_stk, s.bbox_max_stk) for s in submeshes])
    return SpmMeshData(
        file_name=file_name,
        mesh_format="B3D",
        version=model.version,
        flags=0,
        header_bbox_min_stk=bmin,
        header_bbox_max_stk=bmax,
        materials=[(s.texture_1, s.texture_2) for s in submeshes],
        submeshes=submeshes,
        bbox_min_stk=bmin,
        bbox_max_stk=bmax,
        armature=None,
    )


def read_b3d_mesh(path: Path, data: Optional[bytes] = None, frame: int = 0) -> SpmMeshData:
    """Read a `.b3d` file as static geometry, posed at ``frame`` when skinned."""
    raw = path.read_bytes() if data is None else data
    folder = {p.name.lower(): p.name for p in path.parent.iterdir() if p.is_file()} if path.parent.is_dir() else {}
    return to_mesh_data(parse_b3d_model(raw, path.name), path.name, folder, frame)
