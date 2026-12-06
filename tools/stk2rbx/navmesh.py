# SPDX-License-Identifier: GPL-3.0-or-later
"""STK arena / soccer ``navmesh.xml`` parser and Roblox-frame conversion.

ported from src/tracks/arena_graph.cpp:L89-L176 (STK 1.5 rev 18627, ArenaGraph::loadNavmesh)

Upstream format::

    <navmesh>
      <height-testing min="-1.0" max="5.0"/>
      <MaxVertsPerPoly nvp="4"/>          (ignored by STK, kept for tooling compatibility)
      <vertices><vertex x= y= z=/>...</vertices>
      <faces><face indices="a b c d " adjacents="n0 n1 ..."/>...</faces>
    </navmesh>

Each face is a quad. STK logs an error for a non-quad face and uses its first four indices
(arena_graph.cpp:L135-L146); this parser does the same. ``adjacents`` lists neighbour face
indices and is kept verbatim.
"""

from __future__ import annotations

import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Optional

from .coords import stk_to_rbx_pos

# src/tracks/graph.cpp:L44-L45 (Graph::m_min_height_testing / m_max_height_testing defaults)
DEFAULT_MIN_HEIGHT_TESTING = -1.0
DEFAULT_MAX_HEIGHT_TESTING = 5.0


def _ints(raw: Optional[str]) -> list[int]:
    return [int(p) for p in (raw or "").split()]


def parse_navmesh(path: Path) -> dict[str, Any]:
    """Parse ``navmesh.xml`` into STK-frame data (no coordinate conversion yet)."""
    root = ET.parse(path).getroot()
    height = root.find("height-testing")
    min_h = DEFAULT_MIN_HEIGHT_TESTING
    max_h = DEFAULT_MAX_HEIGHT_TESTING
    if height is not None:
        min_h = float(height.get("min", min_h))
        max_h = float(height.get("max", max_h))

    vertices: list[tuple[float, float, float]] = []
    verts_node = root.find("vertices")
    if verts_node is not None:
        for v in verts_node.findall("vertex"):
            vertices.append((float(v.get("x", 0.0)), float(v.get("y", 0.0)), float(v.get("z", 0.0))))

    quads: list[list[int]] = []
    adjacents: list[list[int]] = []
    faces_node = root.find("faces")
    if faces_node is not None:
        for f in faces_node.findall("face"):
            idx = _ints(f.get("indices"))
            if len(idx) < 4:
                raise ValueError(f"navmesh face with {len(idx)} indices in {path}")
            quads.append(idx[:4])
            adjacents.append(_ints(f.get("adjacents")))

    for q in quads:
        for i in q:
            if i < 0 or i >= len(vertices):
                raise ValueError(f"navmesh face index {i} out of range ({len(vertices)} vertices) in {path}")
    for a in adjacents:
        for i in a:
            if i < 0 or i >= len(quads):
                raise ValueError(f"navmesh adjacent {i} out of range ({len(quads)} faces) in {path}")

    return {
        "heightMin": min_h,
        "heightMax": max_h,
        "vertices": vertices,
        "quads": quads,
        "adjacents": adjacents,
    }


def navmesh_to_rbx(nav: dict[str, Any]) -> dict[str, Any]:
    """Apply ``S = diag(1, 1, -1)`` to a parsed navmesh.

    Vertices go through ``stk_to_rbx_pos``. S has det = -1, so every quad's corner order is
    reversed (``[a, b, c, d]`` -> ``[a, d, c, b]``) to keep a consistent winding for the
    runtime's half-plane containment test. Face indices (and so ``adjacents``) are unchanged.
    """
    verts = [stk_to_rbx_pos(*v) for v in nav["vertices"]]
    quads = [[q[0], q[3], q[2], q[1]] for q in nav["quads"]]
    return {
        "heightMin": nav["heightMin"],
        "heightMax": nav["heightMax"],
        "vertices": verts,
        "quads": quads,
        "adjacents": [list(a) for a in nav["adjacents"]],
    }
