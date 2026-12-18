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
    min_altitude_studs: float = 0.01
    excise_buried_slowdown: bool = True
    split_slowdown_components: bool = True
    extrude_floor_thickness_studs: float = 0.5
    max_floor_tris: int = 24
    split_concave_bands: bool = False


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
    excise_buried_slowdown=False,
    split_slowdown_components=False,
    extrude_floor_thickness_studs=0.0,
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
    # MusicCatalog id used instead of the track's own `.music` stem (upstream audio has no license grant).
    music_override: Optional[str] = None
    # Mark SurfaceAppearance AlphaMode from the material shader (alphatest / alphablend) as well.
    alpha_from_materials: bool = True
    # Apply STK 1.5 backface-culling / transparent CastShadow / default matte RoughnessMap rules.
    material_culling: bool = True
    # Textures this port stands in for with a self-authored CC0 file (no upstream license grant).
    substitute_textures: frozenset[str] = frozenset()
    # Upload meshes only: no texture is staged or uploaded (stk-assets media absent / ToS check pending) and each
    # visual part is tinted with ``flat_colors[texture name, lower case]`` instead (docs/divergences.md).
    meshes_only: bool = False
    flat_colors: dict[str, tuple[int, int, int]] = field(default_factory=dict)
    # Emit scene.xml's <start> elements as `rescuePoints`: TutorialWorld rescues to the nearest one
    # (tutorial_world.cpp:L33-L59).
    rescue_at_scene_starts: bool = False
    # Library nodes skipped during export (e.g. script-gated lightning flashes).
    ignored_libraries: frozenset[str] = frozenset()
    # Optional Roblox Lighting overrides for tracks whose STK ambient is too dark in Roblox PBR.
    ambient_override: Optional[tuple[int, int, int]] = None
    exposure_compensation: Optional[float] = None
    # 0..1: how much of the STK sun-diffuse hue Lighting.ColorShift_Top keeps (1 = full tint, 0 = white).
    sun_tint_strength: Optional[float] = None
    # Per-track caps on the global bloom / sun-rays post effects (keys: sunRaysIntensity, sunRaysSpread,
    # bloomIntensity, bloomThreshold); emitted as `environment.postFx` and applied by TrackEnvironment.
    post_fx: Optional[dict[str, float]] = None
    # 1-based driveline quad indices where converter-derived tunnel fill PointLights are placed.
    tunnel_light_quads: tuple[int, ...] = ()
    # Export STK <light>, fire/torch <particle-emitter>, and emissive nodes as non-shadowing lights.
    export_scene_lights: bool = True
    # Explicit override for kart headlights auto-enable on this track (None = derive from isDuringDay/trackId).
    headlights: Optional[bool] = None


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
    alpha_from_materials=False,
    material_culling=False,
)

# Zen Garden: textures below have no license stanza at any scope (track, textures/, root licenses.txt),
# so AGENTS.md requires self-authored CC0 stand-ins; see docs/divergences.md.
ZENGARDEN_PROFILE = TrackProfile(
    track_id="zengarden",
    invisible_textures=frozenset({"pix.png"}),  # 8x8, alpha 0 everywhere: reset surface only
    texture_aliases={
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
        "dynamic_clouds.png": "dynamic_clouds_substitute_cc0.png",
        "rock_grey.png": "rock_grey_substitute_cc0.png",
        "tree_zen.jpg": "tree_zen_substitute_cc0.png",
        "water_light2.png": "water_light2_substitute_cc0.png",
        "waterlily.png": "waterlily_substitute_cc0.png",
        "waterparticles.png": "waterparticles_substitute_cc0.png",
        "zensky.png": "zenSky_substitute_cc0.png",
        "zenskytop.png": "zenSkyTop_substitute_cc0.png",
        "sakura_leaves.jpg": "sakura_leaves_masked.png",
    },
    substitute_textures=frozenset(
        {
            "wood_substitute_cc0.png",
            "dynamic_clouds_substitute_cc0.png",
            "rock_grey_substitute_cc0.png",
            "tree_zen_substitute_cc0.png",
            "water_light2_substitute_cc0.png",
            "waterlily_substitute_cc0.png",
            "waterparticles_substitute_cc0.png",
            "zenSky_substitute_cc0.png",
            "zenSkyTop_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    # The rock faces around the egg caves are concave: a 25-80 m cell lets Roblox's convex decomposition fill the
    # hollow in front of the face with an invisible wall, so the rock materials use small cells everywhere
    # (near_xz, near_y, far_xz, far_y in studs).
    chunk_rules=ChunkRules(
        zone_everything=True,
        zoned_cells={
            "stk_generic_rocksnow_a.png": (8.0, 3.0, 12.0, 4.0),
            "stk_generic_rocksnow_b.png": (8.0, 3.0, 12.0, 4.0),
            "to_black_rockmountain.png": (8.0, 3.0, 12.0, 4.0),
        },
    ),
    display_name="Zen Garden",
)

ABYSS_PROFILE = TrackProfile(
    track_id="abyss",
    texture_aliases={
        "stkflag_pinkstartingline_a.png": "stkflag_pinkStartingLine_sanitized_cc0.png",
    },
    substitute_textures=frozenset({"stkflag_pinkStartingLine_sanitized_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Antediluvian Abyss",
)

LIGHTHOUSE_PROFILE = TrackProfile(
    track_id="lighthouse",
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True, min_altitude_studs=0.02),
    display_name="Around the Lighthouse",
)

SNOWMOUNTAIN_PROFILE = TrackProfile(
    track_id="snowmountain",
    invisible_textures=frozenset({"transparence.png"}),
    texture_aliases={
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
        "coniferous_tree.jpg": "coniferous_tree_masked.png",
        "concrete.png": "concrete_substitute_cc0.png",
        "redwhite.png": "redwhite_substitute_cc0.png",
        "cs_tux_body.jpg": "tux_statue_substitute_cc0.png",
    },
    alpha_textures=frozenset({"coniferous_tree_masked.png"}),
    substitute_textures=frozenset(
        {
            "wood_substitute_cc0.png",
            "concrete_substitute_cc0.png",
            "redwhite_substitute_cc0.png",
            "tux_statue_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Northern Resort",
)

XR591_PROFILE = TrackProfile(
    track_id="xr591",
    invisible_textures=frozenset({"transparence.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="XR591",
)

SCOTLAND_PROFILE = TrackProfile(
    track_id="scotland",
    texture_aliases={
        "tux_inn.png": "tux_inn_sanitized_cc0.png",
        "redwhite.png": "redwhite_substitute_cc0.png",
        "chess.png": "chess_substitute_cc0.png",
        "city_bricks.png": "bricks_substitute_cc0.png",
        "tiles.png": "tiles_substitute_cc0.png",
        "seabed.png": "seabed_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {
            "tux_inn_sanitized_cc0.png",
            "redwhite_substitute_cc0.png",
            "chess_substitute_cc0.png",
            "bricks_substitute_cc0.png",
            "tiles_substitute_cc0.png",
            "seabed_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Nessie's Pond",
)

RAVENBRIDGE_MANSION_PROFILE = TrackProfile(
    track_id="ravenbridge_mansion",
    texture_aliases={
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset({"wood_substitute_cc0.png"}),
    ignored_libraries=frozenset({"gfx_lightning_a"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Ravenbridge Mansion",
)

SNOWTUXPEAK_PROFILE = TrackProfile(
    track_id="snowtuxpeak",
    texture_aliases={
        "logs.png": "logs_substitute_cc0.png",
        "coniferous_tree.jpg": "coniferous_tree_masked.png",
    },
    substitute_textures=frozenset({"logs_substitute_cc0.png"}),
    invisible_textures=frozenset({"transparence.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Snow Peak",
)

OLIVERMATH_PROFILE = TrackProfile(
    track_id="olivermath",
    texture_aliases={
        # Off-platform references and scam text (AGENTS.md ToS gate): replaced by self-authored CC0 files.
        "stkflag_monotubead_a.png": "monotube_ad_substitute_cc0.png",
        "stkflag_smartphonelandscape_a.png": "phone_screen_substitute_cc0.png",
        "stkflag_computerspam_a.png": "mail_page_substitute_cc0.png",
        "stkflag_computerscreen_a.png": "desktop_screen_substitute_cc0.png",
        # Project mascots / a national flag on a poster: third-party marks, replaced.
        "stktex_beachball_a.png": "beachball_substitute_cc0.png",
        "mathclasseast.png": "classroom_east_substitute_cc0.png",
        # No upstream license stanza for this texture (see ravenbridge_mansion).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {
            "monotube_ad_substitute_cc0.png",
            "phone_screen_substitute_cc0.png",
            "mail_page_substitute_cc0.png",
            "desktop_screen_substitute_cc0.png",
            "beachball_substitute_cc0.png",
            "classroom_east_substitute_cc0.png",
            "wood_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Oliver's Math Class",
)

MINES_PROFILE = TrackProfile(
    track_id="mines",
    texture_aliases={
        # No upstream license stanza for these two shared textures (see ravenbridge_mansion / olivermath).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
        "chrome.png": "chrome_substitute_cc0.png",
    },
    substitute_textures=frozenset({"wood_substitute_cc0.png", "chrome_substitute_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Old Mine",
)

FORTMAGMA_PROFILE = TrackProfile(
    track_id="fortmagma",
    texture_aliases={
        # Another game's emblem (third-party mark, AGENTS.md ToS gate): replaced by a self-authored CC0 file.
        "battle_for_wesnoth.png": "wesnoth_shield_substitute_cc0.png",
    },
    substitute_textures=frozenset({"wesnoth_shield_substitute_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Fort Magma",
)

VOLCANO_ISLAND_PROFILE = TrackProfile(
    track_id="volcano_island",
    texture_aliases={
        # Banner carries an e-mail address (ToS gate): repainted copy, raw bytes hash-blocked.
        "welcome_back.jpg": "welcome_back_sanitized.png",
        # No upstream license stanza (see ravenbridge_mansion / olivermath).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
        # Self-authored checkerboard in place of chess.png.
        "chess.png": "chess_checker_cc0.png",
    },
    substitute_textures=frozenset(
        {"welcome_back_sanitized.png", "wood_substitute_cc0.png", "chess_checker_cc0.png"}
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Volcan Island",
)

MINIGOLF_PROFILE = TrackProfile(
    track_id="minigolf",
    texture_aliases={
        # The track's legacy license.txt marks these as "(?)": provenance unverified, so self-authored CC0 stand-ins.
        "duck.jpg": "duck_substitute_cc0.png",
        "windmill_arm.jpg": "windmill_arm_substitute_cc0.png",
        "windmill_wall.jpg": "windmill_wall_substitute_cc0.png",
        "golfbal_face.jpg": "golfball_face_substitute_cc0.png",
        "golfball_baked.jpg": "golfball_baked_substitute_cc0.png",
        "flag.jpg": "flag_substitute_cc0.png",
        "foliage.png": "foliage_substitute_cc0.png",
        "water.png": "water_substitute_cc0.png",
        "stone.jpg": "stone_substitute_cc0.png",
        "sand.jpg": "sand_substitute_cc0.png",
        "seabed.jpg": "seabed_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {
            "duck_substitute_cc0.png",
            "windmill_arm_substitute_cc0.png",
            "windmill_wall_substitute_cc0.png",
            "golfball_face_substitute_cc0.png",
            "golfball_baked_substitute_cc0.png",
            "flag_substitute_cc0.png",
            "foliage_substitute_cc0.png",
            "water_substitute_cc0.png",
            "stone_substitute_cc0.png",
            "sand_substitute_cc0.png",
            "seabed_substitute_cc0.png",
            # Same-name flat normal map for golfball_baked_normal.png (normal maps have no alias hop).
            "golfball_baked_normal.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Minigolf",
    ambient_override=(128, 138, 155),
    exposure_compensation=0.3,
    tunnel_light_quads=(67, 91, 97, 109, 117, 129, 133, 139, 144),
)

STK_ENTERPRISE_PROFILE = TrackProfile(
    track_id="stk_enterprise",
    texture_aliases={
        # Terminal scroll ends in a shell prompt with a user handle (ToS gate): repainted copy.
        "terminal_text.png": "terminal_text_sanitized.png",
        # No upstream license stanza for the diffuse map (only its gloss / normal maps are listed).
        "stk_solarpanel_a.png": "solar_panel_substitute_cc0.png",
    },
    substitute_textures=frozenset({"terminal_text_sanitized.png", "solar_panel_substitute_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="STK Enterprise",
)

BLACK_FOREST_PROFILE = TrackProfile(
    track_id="black_forest",
    texture_aliases={
        # No upstream license stanza for the diffuse map (only its gloss / normal maps are listed).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset({"wood_substitute_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Black Forest",
    # sun-diffuse 255 205 50 at full ColorShift tint + Brightness 3 blows the hills out neon orange in Roblox PBR,
    # while ambient 75 90 145 leaves shaded roads near-black (docs/divergences.md).
    ambient_override=(118, 126, 150),
    sun_tint_strength=0.35,
)

HACIENDA_PROFILE = TrackProfile(
    track_id="hacienda",
    texture_aliases={
        # Fictional head-of-state portrait poster: neutral replacement (ToS gate, political imagery).
        "stkflag_valverdepresident_a.png": "valverde_poster_substitute_cc0.png",
        # No upstream license stanza for the diffuse map (only its gloss / normal maps are listed).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
        # Lettering carved into the plank reads like a username (ToS gate): the same plank without it.
        "wood_i.png": "wood_l.png",
    },
    substitute_textures=frozenset({"valverde_poster_substitute_cc0.png", "wood_substitute_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Hacienda",
)

CORNFIELD_CROSSING_PROFILE = TrackProfile(
    track_id="cornfield_crossing",
    texture_aliases={
        # Telephone number in the notice's "Tel:" field (ToS gate): repainted copy.
        "stk_antennasign_a.png": "stk_antennaSign_a_sanitized.png",
        # No upstream license stanza for the diffuse map (only its gloss / normal maps are listed).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset({"stk_antennaSign_a_sanitized.png", "wood_substitute_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Cornfield Crossing",
)

GRAN_PARADISO_ISLAND_PROFILE = TrackProfile(
    track_id="gran_paradiso_island",
    texture_aliases={
        # Telephone numbers (ToS gate): repainted copies.
        "stk_antennasign_a.png": "stk_antennaSign_a_sanitized.png",
        "stkflag_oceanicairlinesad_a.png": "stkflag_oceanicAirlinesAD_a_sanitized.png",
        # Hard-blocked upstream beach ball and the donor-list banner (ToS gate): self-authored stand-ins.
        "stktex_beachball_a.png": "beachball_substitute_cc0.png",
        "stkspon_japimpactdonator_a.png": "japimpact_donator_substitute_cc0.png",
        # No upstream license stanza for the diffuse map (only its gloss / normal maps are listed).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {
            "stk_antennaSign_a_sanitized.png",
            "stkflag_oceanicAirlinesAD_a_sanitized.png",
            "beachball_substitute_cc0.png",
            "japimpact_donator_substitute_cc0.png",
            "wood_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Gran Paradiso Island",
)

CANDELA_CITY_PROFILE = TrackProfile(
    track_id="candela_city",
    texture_aliases={
        # Donation URL (hard-blocked raw file): shared clean START banner.
        "stkflag_pinkstartingline_a.png": "stkflag_pinkStartingLine_sanitized_cc0.png",
        # Alcohol menu, third-party franchise posters and brand ticker (ToS gate): self-authored stand-ins.
        "stkflag_lenautilemenulogo_a.png": "leNautile_menu_substitute_cc0.png",
        "stkflag_leregentposterlogo_a.png": "leRegent_poster_substitute_cc0.png",
        "stktex_lasdunassponsors_a.png": "lasDunasSponsors_substitute_cc0.png",
        # No upstream license stanza for the diffuse map (only its gloss / normal maps are listed).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {
            "stkflag_pinkStartingLine_sanitized_cc0.png",
            "leNautile_menu_substitute_cc0.png",
            "leRegent_poster_substitute_cc0.png",
            "lasDunasSponsors_substitute_cc0.png",
            "wood_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Candela City",
    # Horizon sun straight down the main road: the orange sky glow plus the default bloom (0.65 @ 0.95) and sun
    # rays (0.25 / 0.65) blinded the road (docs/divergences.md).
    exposure_compensation=-0.3,
    post_fx={"sunRaysIntensity": 0.02, "sunRaysSpread": 0.3, "bloomIntensity": 0.15, "bloomThreshold": 1.6},
    music_override="SkyVibe-HighFrequency",
)

COCOA_TEMPLE_PROFILE = TrackProfile(
    track_id="cocoa_temple",
    texture_aliases={
        # Telephone number in the notice's "Tel:" field (ToS gate): repainted copy.
        "stk_antennasign_a.png": "stk_antennaSign_a_sanitized.png",
        # Fictional head-of-state portrait poster: neutral replacement (ToS gate, political imagery).
        "stkflag_valverdepresident_a.png": "valverde_poster_substitute_cc0.png",
        # No upstream license stanza for the diffuse map (only its gloss / normal maps are listed).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {"stk_antennaSign_a_sanitized.png", "valverde_poster_substitute_cc0.png", "wood_substitute_cc0.png"}
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Cocoa Temple",
    music_override="hacienda",
)

# STK 1.5 icy_soccer_field: exported with its real textures like every other track (no meshes-only / flat-colour
# shortcut; tests/test_stk2rbx guards that arena and soccer profiles never take it). The track folder carries a
# directory-wide CC-BY-SA 4.0 grant (tracks/icy_soccer_field/licenses.txt, `Files: *`). The puck texture bears the
# upstream game logo, which this port does not use while the trademark permission is pending (AGENTS.md Identity):
# a repainted copy with the lettering removed stands in (SANITIZE_JOBS in track_pipeline.py).
ICY_SOCCER_FIELD_PROFILE = TrackProfile(
    track_id="icy_soccer_field",
    chunk_rules=ChunkRules(zone_everything=True),
    texture_aliases={"puck.png": "puck_sanitized.png"},
    substitute_textures=frozenset({"puck_sanitized.png"}),
)

ALIEN_SIGNAL_PROFILE = TrackProfile(
    track_id="alien_signal",
    invisible_textures=frozenset({"transparence.png"}),
    texture_aliases={
        # Telephone number in the notice's "Tel:" field (ToS gate): repainted copy.
        "stk_antennasign_a.png": "stk_antennaSign_a_sanitized.png",
        # Third-party franchise references ("John Hammond Foundation", "Isla Nublada") (ToS gate): repainted copy.
        "stktex_puertoencanto_a.png": "stktex_puertoEncanto_a_sanitized.png",
        # Third-party brand / "420kb" line ("RobCO driver loaded 420kb") (ToS gate): cleared line.
        "stk_terminalcode_a.png": "stk_terminalCode_a_sanitized.png",
    },
    substitute_textures=frozenset(
        {
            "stk_antennaSign_a_sanitized.png",
            "stktex_puertoEncanto_a_sanitized.png",
            "stk_terminalCode_a_sanitized.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Alien Signal",
)

ANCIENT_COLOSSEUM_LABYRINTH_PROFILE = TrackProfile(
    track_id="ancient_colosseum_labyrinth",
    texture_aliases={
        # No upstream license stanza for the shared diffuse map (only gloss / normal maps are listed).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
        # Self-authored checkerboard in place of the shared chess.png (no filename grant upstream).
        "chess.png": "chess_checker_cc0.png",
    },
    substitute_textures=frozenset({"wood_substitute_cc0.png", "chess_checker_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Ancient Colosseum Labyrinth",
    # Upstream scene.xml ambient (0, 6, 40) + sun-diffuse (0, 20, 94) is pitch black in Roblox PBR
    # without STK's deferred torchlight accumulation (docs/divergences.md).
    ambient_override=(68, 76, 108),
    exposure_compensation=0.35,
    sun_tint_strength=0.45,
    export_scene_lights=True,
    headlights=True,
)

ARENA_CANDELA_CITY_PROFILE = TrackProfile(
    track_id="arena_candela_city",
    texture_aliases={
        # Alcohol menu, third-party franchise posters and brand ticker (ToS gate): self-authored stand-ins
        # shared with candela_city.
        "stkflag_lenautilemenulogo_a.png": "leNautile_menu_substitute_cc0.png",
        "stkflag_leregentposterlogo_a.png": "leRegent_poster_substitute_cc0.png",
        "stktex_lasdunassponsors_a.png": "lasDunasSponsors_substitute_cc0.png",
        # No upstream license stanza for the diffuse map (only its gloss / normal maps are listed).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {
            "leNautile_menu_substitute_cc0.png",
            "leRegent_poster_substitute_cc0.png",
            "lasDunasSponsors_substitute_cc0.png",
            "wood_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Candela City",
    export_scene_lights=True,
    music_override="SkyVibe-HighFrequency",
)

BATTLEISLAND_PROFILE = TrackProfile(
    track_id="battleisland",
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Battle Island",
)

CAVE_PROFILE = TrackProfile(
    track_id="cave",
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Cave X",
    export_scene_lights=True,
)

LASDUNASARENA_PROFILE = TrackProfile(
    track_id="lasdunasarena",
    invisible_textures=frozenset({"transparence.png"}),
    texture_aliases={
        # Phone number ("Call 1-331-555-0101"), off-platform social hashtag ("FOLLOW US #SUPERTUXKART"),
        # and "CASINO" signage (ToS gate): repainted copies.
        "stkflag_oceanicairlinesad_a.png": "stkflag_oceanicAirlinesAD_a_sanitized.png",
        "stkflag_lasdunasarena_a.png": "stkflag_lasDunasArena_a_sanitized.png",
        "stktex_lasdunaslocationatlas_a.png": "stktex_LasDunasLocationAtlas_a_sanitized.png",
        # Hard-blocked upstream beachball (stklib_inflatableFence_a/c) and ungranted WoodA diffuse.
        "stktex_beachball_a.png": "beachball_substitute_cc0.png",
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {
            "stkflag_oceanicAirlinesAD_a_sanitized.png",
            "stkflag_lasDunasArena_a_sanitized.png",
            "stktex_LasDunasLocationAtlas_a_sanitized.png",
            "beachball_substitute_cc0.png",
            "wood_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Las Dunas Arena",
    export_scene_lights=True,
)

PUMPKIN_PARK_PROFILE = TrackProfile(
    track_id="pumpkin_park",
    texture_aliases={
        # LED ticker naming third-party brands and software (ToS gate): self-authored stand-in shared with candela_city.
        "stktex_lasdunassponsors_a.png": "lasDunasSponsors_substitute_cc0.png",
        # No upstream license stanza for these shared diffuse maps.
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
        "stk_genericmineearth_a.png": "mine_earth_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {
            "lasDunasSponsors_substitute_cc0.png",
            "wood_substitute_cc0.png",
            "mine_earth_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Pumpkin Park",
    export_scene_lights=True,
)

STADIUM_PROFILE = TrackProfile(
    track_id="stadium",
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="The Stadium",
)

TEMPLE_PROFILE = TrackProfile(
    track_id="temple",
    invisible_textures=frozenset({"transparence2.png"}),
    texture_aliases={
        # No upstream license stanza for the shared diffuse map (only its gloss / normal maps are listed).
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset({"wood_substitute_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Temple",
    export_scene_lights=True,
    headlights=True,
    # tracks/temple/track.xml names cocoa_river.music which has no stanza in music/licenses.txt (docs/arena-audit.md).
    music_override="hacienda",
)

HOLE_DROP_PROFILE = TrackProfile(
    track_id="hole_drop",
    alpha_from_materials=True,
    chunk_rules=ChunkRules(
        zone_everything=True,
        zoned_cells={
            "stk_genericmetal_a_light.png": (4.0, 4.0, 40.0, 20.0),
            "gfxglow_white_a.png": (4.0, 4.0, 40.0, 20.0),
            "stk_lightgraymetal_a.png": (4.0, 4.0, 40.0, 20.0),
        },
        max_floor_tris=6,
        split_concave_bands=True,
    ),
    display_name="Hole Drop",
    # Upstream scene.xml ambient (1, 1, 3) + sun-diffuse (16, 44, 133) is near-black in Roblox PBR
    # without STK's deferred point-light accumulation (docs/divergences.md).
    ambient_override=(58, 66, 92),
    exposure_compensation=0.35,
    sun_tint_strength=0.45,
    export_scene_lights=True,
    headlights=True,
)

LASDUNASSOCCER_PROFILE = TrackProfile(
    track_id="lasdunassoccer",
    texture_aliases={
        # Off-platform social hashtag and "CASINO" signage (ToS gate): repainted copies shared with lasdunasarena.
        "stkflag_lasdunasarena_a.png": "stkflag_lasDunasArena_a_sanitized.png",
        "stktex_lasdunaslocationatlas_a.png": "stktex_LasDunasLocationAtlas_a_sanitized.png",
        # Hard-blocked upstream beachball (stklib_inflatableFence_b/c) and ungranted WoodA diffuse.
        "stktex_beachball_a.png": "beachball_substitute_cc0.png",
        "stktex_generic_wooda.png": "wood_substitute_cc0.png",
    },
    substitute_textures=frozenset(
        {
            "stkflag_lasDunasArena_a_sanitized.png",
            "stktex_LasDunasLocationAtlas_a_sanitized.png",
            "beachball_substitute_cc0.png",
            "wood_substitute_cc0.png",
        }
    ),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Las Dunas Soccer Stadium",
    # Upstream scene.xml ambient (75, 36, 14) + sun-diffuse (17, 8, 12) is dim in Roblox PBR
    # without STK's deferred point-light accumulation (docs/divergences.md).
    ambient_override=(86, 72, 68),
    exposure_compensation=0.35,
    sun_tint_strength=0.45,
    export_scene_lights=True,
    headlights=True,
)

OASIS_PROFILE = TrackProfile(
    track_id="oasis",
    alpha_from_materials=True,
    # Concave U-shaped goal pockets (`untextured` / `goal.png`) bridge across the goal mouths under
    # default chunking; split_concave_bands + 6 m near cells keep both goal mouths open.
    chunk_rules=ChunkRules(
        zone_everything=True,
        zoned_cells={
            "untextured": (6.0, 4.0, 40.0, 20.0),
            "goal.png": (6.0, 4.0, 40.0, 20.0),
        },
        split_concave_bands=True,
    ),
    display_name="Oasis",
)

# STK's internal tutorial track (tracks/tutorial, track.xml internal="Y"): Hacienda's textures on its own mesh,
# driveline, items and action triggers. It is never listed in a menu (TrackIndex.hidden).
TUTORIAL_PROFILE = TrackProfile(
    track_id="tutorial",
    texture_aliases={
        # No upstream license stanza (textures/licenses.txt): self-authored stand-ins.
        "chess.png": "chess_substitute_cc0.png",
        "palmbark.jpg": "wood_substitute_cc0.png",
        # Lettering carved into the plank reads like a username (ToS gate): the same plank without it.
        "wood_i.png": "wood_l.png",
    },
    substitute_textures=frozenset({"chess_substitute_cc0.png", "wood_substitute_cc0.png"}),
    alpha_from_materials=True,
    chunk_rules=ChunkRules(zone_everything=True),
    display_name="Tutorial",
    music_override="hacienda",
    rescue_at_scene_starts=True,
)

_PROFILES: dict[str, TrackProfile] = {
    "tutorial": TUTORIAL_PROFILE,
    "lasdunassoccer": LASDUNASSOCCER_PROFILE,
    "oasis": OASIS_PROFILE,
    "temple": TEMPLE_PROFILE,
    "hole_drop": HOLE_DROP_PROFILE,
    "pumpkin_park": PUMPKIN_PARK_PROFILE,
    "stadium": STADIUM_PROFILE,
    "cave": CAVE_PROFILE,
    "lasdunasarena": LASDUNASARENA_PROFILE,
    "arena_candela_city": ARENA_CANDELA_CITY_PROFILE,
    "battleisland": BATTLEISLAND_PROFILE,
    "alien_signal": ALIEN_SIGNAL_PROFILE,
    "ancient_colosseum_labyrinth": ANCIENT_COLOSSEUM_LABYRINTH_PROFILE,
    "icy_soccer_field": ICY_SOCCER_FIELD_PROFILE,
    "candela_city": CANDELA_CITY_PROFILE,
    "cocoa_temple": COCOA_TEMPLE_PROFILE,
    "cornfield_crossing": CORNFIELD_CROSSING_PROFILE,
    "gran_paradiso_island": GRAN_PARADISO_ISLAND_PROFILE,
    "black_forest": BLACK_FOREST_PROFILE,
    "hacienda": HACIENDA_PROFILE,
    "fortmagma": FORTMAGMA_PROFILE,
    "volcano_island": VOLCANO_ISLAND_PROFILE,
    "minigolf": MINIGOLF_PROFILE,
    "stk_enterprise": STK_ENTERPRISE_PROFILE,
    "sandtrack": SANDTRACK_PROFILE,
    "zengarden": ZENGARDEN_PROFILE,
    "abyss": ABYSS_PROFILE,
    "lighthouse": LIGHTHOUSE_PROFILE,
    "snowmountain": SNOWMOUNTAIN_PROFILE,
    "xr591": XR591_PROFILE,
    "scotland": SCOTLAND_PROFILE,
    "ravenbridge_mansion": RAVENBRIDGE_MANSION_PROFILE,
    "snowtuxpeak": SNOWTUXPEAK_PROFILE,
    "olivermath": OLIVERMATH_PROFILE,
    "mines": MINES_PROFILE,
}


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
