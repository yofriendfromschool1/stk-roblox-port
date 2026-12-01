# SPDX-License-Identifier: GPL-3.0-or-later
"""Per-track converter settings that cannot be derived from the upstream XML.

Everything here is a tuning choice of this port (chunk sizes, which decorative meshes skip
collision, which textures are substituted), not an upstream constant. Sandtrack's profile holds
the values that used to be hard-coded in ``track_emit.py`` so its emitted files stay identical.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Optional

# Names that STK's own scene.xml gives to the main track mesh when <track model="..."> is absent.
DEFAULT_MAIN_MESH_SUFFIX = "_track.spm"


@dataclass(frozen=True)
class ChunkRules:
    """How one material's triangles are split into convex-decomposable collision chunks.

    Materials are keyed by lower-case texture name. Anything not listed uses the defaults.
    """

    # One chunk (per normal band) regardless of position.
    single_chunk: frozenset[str] = frozenset()
    # Split by surface normal into floor / wall / ceiling bands. ``None`` means every material.
    split_bands: Optional[frozenset[str]] = None
    # Horizontal cell size in studs for the default and the legacy per-material overrides.
    default_cell: float = 40.0
    cell_by_material: dict[str, float] = field(default_factory=dict)
    # Materials chunked finely near the driveline and coarsely elsewhere: (near_xz, near_y, far_xz, far_y).
    # ``near_y`` of 0 disables vertical splitting.
    zoned_cells: dict[str, tuple[float, float, float, float]] = field(default_factory=dict)
    # Cell sizes applied to every material not listed above when ``zone_everything`` is true.
    zone_everything: bool = False
    zone_default: tuple[float, float, float, float] = (25.0, 8.0, 80.0, 40.0)
    near_dist_m: float = 55.0


SANDTRACK_CHUNK_RULES = ChunkRules(
    single_chunk=frozenset({"camel_col.jpg", "monkey_col.png", "water_light.png", "transparence2.png"}),
    split_bands=frozenset(
        {
            "road.jpg",
            "sand.png",
            "pyramidwall.jpg",
            "bumpy_surface.png",
            "texture_egypte.jpg",
            "egypt2.jpg",
            "seabed.jpg",
        }
    ),
    default_cell=40.0,
    cell_by_material={
        "road.jpg": 35.0,
        "woodpost.png": 40.0,
        "wood_planks1.jpg": 40.0,
        "sphinx.png": 40.0,
        "stktex_generic_wooda.png": 40.0,
        "egypt2.jpg": 60.0,
        "seabed.jpg": 60.0,
    },
    zoned_cells={
        "sand.png": (25.0, 0.0, 120.0, 0.0),
        "pyramidwall.jpg": (10.0, 6.0, 80.0, 40.0),
        "texture_egypte.jpg": (15.0, 8.0, 60.0, 30.0),
        "bumpy_surface.png": (20.0, 8.0, 80.0, 40.0),
    },
)


@dataclass(frozen=True)
class TrackProfile:
    track_id: str
    # Files exported as visual MeshParts, in this order, with the part-name prefix: (spm file, prefix).
    # ``None`` derives them from scene.xml in first-appearance order.
    aux_models: Optional[tuple[tuple[str, str], ...]] = None
    # Track-dir models whose triangles never become collision although upstream would add them.
    non_collidable_models: frozenset[str] = frozenset()
    # Collision material forced onto a model's triangles (default: the triangle's own texture).
    collision_material_override: dict[str, str] = field(default_factory=dict)
    # Textures kept out of the visual export (invisible trigger surfaces live in collision only).
    invisible_textures: frozenset[str] = frozenset()
    # Part-name -> glb file name overrides for assets uploaded before the naming scheme settled.
    glb_name_overrides: dict[str, str] = field(default_factory=dict)
    # Part-name prefixes listed in the generated expectedBounds table.
    expected_bounds_prefixes: tuple[str, ...] = ("Submesh", "Aux")
    # Void-reset height in meters; ``None`` derives it from the lowest collision vertex.
    void_reset_y_m: Optional[float] = None
    driveline_width_m: float = 12.0
    # Texture name (lower case) -> substitute file name, for textures without an upstream license grant.
    texture_aliases: dict[str, str] = field(default_factory=dict)
    # Textures whose alpha channel must be honoured (SurfaceAppearance AlphaMode).
    alpha_textures: frozenset[str] = frozenset()
    chunk_rules: ChunkRules = ChunkRules()
    # Display name; ``None`` reads track.xml.
    display_name: Optional[str] = None
    # Reproduce the legacy sandtrack-only quirk: every <library> is exported with the first model.
    legacy_library_selection: bool = False


SANDTRACK_PROFILE = TrackProfile(
    track_id="sandtrack",
    aux_models=(
        ("bridge_physics.spm", "AuxBridgePhysics"),
        ("ghost_bridge.spm", "AuxGhostBridge"),
        ("sand-clouds.spm", "AuxSandClouds"),
    ),
    non_collidable_models=frozenset({"sand-clouds.spm"}),
    collision_material_override={"bridge_physics.spm": "road.jpg"},
    invisible_textures=frozenset({"transparence2.png"}),
    glb_name_overrides={"Submesh_06_road": "sandtrack_06_road.glb"},
    expected_bounds_prefixes=("Aux",),
    void_reset_y_m=-250.0,
    driveline_width_m=12.0,
    texture_aliases={
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
        "gfx_sandanimated_a.png": "sand_clouds_substitute_cc0.png",
    },
    alpha_textures=frozenset(
        {
            "oasis-water.png",
            "water_light.png",
            "sand_clouds_substitute_cc0.png",
            "stk_accacia_a.png",
            "stktex_agave_a.png",
            "stktex_lowpalmleaf_a.png",
            "stktex_lowpalmtree_a.png",
            "stktex_palmleaf_a.png",
            "stktex_palmleafdry_a.png",
        }
    ),
    chunk_rules=SANDTRACK_CHUNK_RULES,
    display_name="Shifting Sands",
    legacy_library_selection=True,
)

_PROFILES: dict[str, TrackProfile] = {"sandtrack": SANDTRACK_PROFILE}


def register_profile(profile: TrackProfile) -> None:
    _PROFILES[profile.track_id] = profile


def get_profile(track_id: str) -> TrackProfile:
    """Profile for ``track_id``; tracks without one get the data-driven defaults."""
    found = _PROFILES.get(track_id)
    if found is not None:
        return found
    return TrackProfile(
        track_id=track_id,
        chunk_rules=ChunkRules(zone_everything=True),
    )
