# SPDX-License-Identifier: GPL-3.0-or-later
"""End-to-end ``convert-track`` stages: export -> stage textures -> upload -> resolve -> emit.

Each stage reads / writes ``build/tracks/<id>/`` (git-ignored) and ``assets/tracks/<id>/`` (committed), so a run
can stop after any stage and resume later. Outputs written for the game:

  assets/roblox/tracks/<id>.rbxmx                   visual model (template; Rojo -> ServerStorage)
  src/server/trackdata/<Id>CollisionData.lua        collision chunks (server only, never replicated)
  src/shared/track/<Id>Data.lua                     driveline, checkpoints, items, environment, music, materials
  src/shared/track/TrackIndex.lua                   ordered list of converted tracks
"""

from __future__ import annotations

import json
import math
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Optional

from . import substitute_textures as sub
from .asset_cache import LEDGER_PATH, AssetCache
from .track_emit import (
    build_track_collision_chunks,
    emit_track_collision_lua,
    emit_track_data_lua,
    emit_track_rbxmx,
    export_track_glbs,
    load_material_flags,
    track_module_name,
    verify_canonical_transforms,
)
from .track_environment import environment_lua, music_id, parse_environment, parse_scene_lights, sky_texture_names
from .track_profiles import TrackProfile, get_profile
from .track_upload import (
    find_texture,
    merge_alpha_mask,
    merge_resolved,
    pending_resolution,
    stage_textures,
    upload_track,
    write_resolve_script,
)
from .xml_parser import parse_track_xml

REVISION = "18627"
COLLISION_DIR = "src/server/trackdata"
DATA_DIR = "src/shared/track"


def _recipes(track_id: str) -> dict[str, Any]:
    """Self-authored CC0 stand-ins per track (deterministic, see substitute_textures.py)."""
    if track_id in ("volcano_island", "ancient_colosseum_labyrinth"):
        return {
            # Two-by-two black and grey checkerboard in place of the shared chess.png.
            "chess_checker_cc0.png": lambda: (64, 64, sub.checkerboard(64, 84, (0, 0, 0), (170, 170, 170), tiles=2)),
        }
    if track_id == "abyss":
        return {
            "stkflag_pinkStartingLine_sanitized_cc0.png": lambda: (1024, 512, sub.start_banner(1024, 512)),
        }
    if track_id in ("candela_city", "arena_candela_city", "pumpkin_park"):
        if track_id == "pumpkin_park":
            return {
                # LED ticker naming third-party brands and software (ToS gate): text-free dark LED strip.
                "lasDunasSponsors_substitute_cc0.png": lambda: (2048, 64, sub.led_strip(2048, 64, 75)),
                # No upstream license stanza for stk_genericMineEarth_a.png: self-authored CC0 dark earth.
                "mine_earth_substitute_cc0.png": lambda: (256, 256, sub.tiled_noise(256, 76, (92, 68, 48), 28)),
            }
        return {
            # Raw stkflag_pinkStartingLine_a.png is hard-blocked in open_cloud_upload.py (donation URL).
            "stkflag_pinkStartingLine_sanitized_cc0.png": lambda: (1024, 512, sub.start_banner(1024, 512)),
            # Restaurant menu listing wine, spirits and cocktails with an alcohol age notice (ToS gate).
            "leNautile_menu_substitute_cc0.png": lambda: (1024, 1024, sub.plain_poster(1024, 1024, 73)),
            # Cinema posters / listings naming third-party franchises (ToS gate): neutral text-free poster.
            "leRegent_poster_substitute_cc0.png": lambda: (1024, 1024, sub.plain_poster(1024, 1024, 74)),
            # LED ticker naming third-party brands and software (ToS gate): text-free dark LED strip.
            "lasDunasSponsors_substitute_cc0.png": lambda: (2048, 64, sub.led_strip(2048, 64, 75)),
        }
    if track_id == "cocoa_temple":
        return {
            # Fictional head-of-state portrait poster: neutral replacement (ToS gate, political imagery).
            "valverde_poster_substitute_cc0.png": lambda: (1024, 512, sub.plain_poster(1024, 512, 71)),
        }
    if track_id == "scotland":
        return {
            "tux_inn_sanitized_cc0.png": lambda: (128, 128, sub.inn_sign(128)),
            "redwhite_substitute_cc0.png": lambda: (128, 128, sub.striped_barrier(128, 22, (205, 38, 38), (238, 238, 240), 4)),
            "chess_substitute_cc0.png": lambda: (128, 128, sub.checkerboard(128, 31, (28, 30, 34), (232, 232, 236), tiles=2)),
            "bricks_substitute_cc0.png": lambda: (128, 128, sub.brick_wall(128, 32)),
            "tiles_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 34, (152, 114, 92), 24)),
            "seabed_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 35, (48, 74, 72), 34)),
        }
    if track_id == "fortmagma":
        return {
            "wesnoth_shield_substitute_cc0.png": lambda: (256, 256, sub.tiled_noise(256, 81, (150, 118, 52), 20)),
        }
    if track_id == "stk_enterprise":
        return {
            "solar_panel_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 82, (38, 58, 108), 16, cells=16)),
        }
    if track_id == "minigolf":
        return {
            "duck_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 91, (232, 228, 214), 12)),
            "windmill_arm_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 92, (196, 186, 164), 18)),
            "windmill_wall_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 93, (170, 62, 52), 22)),
            "golfball_face_substitute_cc0.png": lambda: (128, 128, sub.dimpled_ball(128, 94, (240, 240, 238))),
            "golfball_baked_substitute_cc0.png": lambda: (128, 128, sub.dimpled_ball(128, 95, (240, 240, 238))),
            "golfball_baked_normal.png": lambda: (64, 64, sub.solid(64, (128, 128, 255, 255))),
            "flag_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 96, (226, 170, 30), 14)),
            "foliage_substitute_cc0.png": lambda: (128, 128, sub.leaf_cards(128, 97, (60, 132, 52), 7)),
            "water_substitute_cc0.png": lambda: (128, 128, sub.water_surface(128, 98, (40, 140, 190), 150)),
            "stone_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 99, (122, 120, 114), 34)),
            "sand_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 100, (214, 190, 140), 18)),
            "seabed_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 101, (58, 84, 82), 30)),
        }
    if track_id == "tutorial":
        return {
            # The finish gate's checkered banner: chess.png has no license grant (same bytes as scotland's stand-in).
            "chess_substitute_cc0.png": lambda: (128, 128, sub.checkerboard(128, 31, (28, 30, 34), (232, 232, 236), tiles=2)),
        }
    if track_id == "hacienda":
        return {
            # Fictional head-of-state portrait poster: replaced by a neutral poster (ToS gate, divergences.md).
            "valverde_poster_substitute_cc0.png": lambda: (1024, 512, sub.plain_poster(1024, 512, 71)),
        }
    if track_id in ("lasdunasarena", "lasdunassoccer"):
        return {
            # Hard-blocked upstream beachball (stklib_inflatableFence_a/b/c): identical bytes to olivermath / gran_paradiso_island.
            "beachball_substitute_cc0.png": lambda: (512, 512, sub.beach_quads(512)),
        }
    if track_id == "gran_paradiso_island":
        return {
            # Raw stktex_beachball_a.png is hard-blocked in open_cloud_upload.py (ToS gate).
            "beachball_substitute_cc0.png": lambda: (512, 512, sub.beach_quads(512)),
            # Donor list of names and handles with a "thank you for your support" line (ToS gate: usernames,
            # donation prompt): a neutral text-free panel of the same 512x256 size.
            "japimpact_donator_substitute_cc0.png": lambda: (512, 256, sub.plain_poster(512, 256, 72)),
        }
    if track_id == "snowtuxpeak":
        return {
            "logs_substitute_cc0.png": lambda: (128, 128, sub.log_bark(128, 33)),
        }
    if track_id == "mines":
        return {
            "chrome_substitute_cc0.png": lambda: (64, 64, sub.tiled_noise(64, 71, (64, 176, 72), 26, cells=4)),
        }
    if track_id == "olivermath":
        return {
            "monotube_ad_substitute_cc0.png": lambda: (512, 1024, sub.plain_poster(512, 1024)),
            "phone_screen_substitute_cc0.png": lambda: (755, 377, sub.plain_screen(755, 377)),
            "mail_page_substitute_cc0.png": lambda: (256, 1024, sub.plain_screen(256, 1024, 64)),
            "desktop_screen_substitute_cc0.png": lambda: (1024, 1024, sub.desktop_screen(1024)),
            "beachball_substitute_cc0.png": lambda: (512, 512, sub.beach_quads(512)),
            "classroom_east_substitute_cc0.png": lambda: (512, 256, sub.classroom_wall(512, 256, 65, True)),
        }
    if track_id == "snowmountain":
        return {
            "concrete_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 21, (145, 145, 150), 32)),
            "redwhite_substitute_cc0.png": lambda: (128, 128, sub.striped_barrier(128, 22, (205, 38, 38), (238, 238, 240), 4)),
            "tux_statue_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 23, (55, 60, 72), 28)),
        }
    if track_id != "zengarden":
        return {}
    return {
        "dynamic_clouds_substitute_cc0.png": lambda: (256, 256, sub.soft_clouds(256, 11)),
        "rock_grey_substitute_cc0.png": lambda: (128, 128, sub.tiled_noise(128, 12, (110, 110, 115), 50)),
        "tree_zen_substitute_cc0.png": lambda: (256, 256, sub.tiled_noise(256, 13, (96, 72, 60), 40)),
        "water_light2_substitute_cc0.png": lambda: (128, 128, sub.water_surface(128, 14, (60, 110, 150), 170)),
        "waterlily_substitute_cc0.png": lambda: (128, 128, sub.leaf_cards(128, 15, (70, 130, 70), 6)),
        "waterparticles_substitute_cc0.png": lambda: (64, 64, sub.water_surface(64, 16, (200, 225, 240), 90)),
        "zenSky_substitute_cc0.png": lambda: (256, 256, sub.sky_gradient(256, 17, (10, 12, 30), (74, 50, 58), 70)),
        "zenSkyTop_substitute_cc0.png": lambda: (256, 256, sub.sky_zenith(256, 18, (10, 12, 30), 120)),
    }


def generate_substitutes(track_id: str, repo_root: Path) -> list[Path]:
    out_dir = repo_root / "assets" / "tracks" / track_id / "textures"
    written: list[Path] = []
    for name, recipe in _recipes(track_id).items():
        w, h, pixels = recipe()
        sub.write_png(out_dir / name, w, h, pixels)
        written.append(out_dir / name)
    # Stand-in already authored for Shifting Sands: reuse the identical bytes so uploads dedupe.
    shared = repo_root / "assets" / "tracks" / "sandtrack" / "textures" / "wood_substitute_cc0.png"
    if track_id in ("zengarden", "snowmountain", "ravenbridge_mansion", "olivermath", "mines", "volcano_island", "black_forest", "hacienda", "cornfield_crossing", "gran_paradiso_island", "candela_city", "arena_candela_city", "cocoa_temple", "ancient_colosseum_labyrinth", "lasdunasarena", "lasdunassoccer", "pumpkin_park", "temple", "tutorial") and shared.is_file():
        out_dir.mkdir(parents=True, exist_ok=True)
        (out_dir / shared.name).write_bytes(shared.read_bytes())
        written.append(out_dir / shared.name)
    return written


# ToS-gate repaints of upstream textures: track -> (source file in the track dir, sanitized output name,
# x, y, w, h, mode). The raw upstream bytes are hard-blocked by hash in open_cloud_upload.py.
SANITIZE_JOBS: dict[str, list[tuple[str, str, int, int, int, int, str]]] = {
    # E-mail address printed on the banner (upstream track dir, 875x270).
    "volcano_island": [("welcome_back.jpg", "welcome_back_sanitized.png", 300, 42, 295, 38, "fill:206,198,190")],
    # Shell-prompt line with a user handle at the bottom of the scrolling terminal (128x128).
    "stk_enterprise": [("terminal_text.png", "terminal_text_sanitized.png", 0, 104, 128, 24, "clear")],
    # Telephone number in the "Tel:" field of the antenna notice (shared textures/ dir, 1024x512): painted over with
    # the same black redaction bar as the location and antenna-ID fields above it.
    "cocoa_temple": [
        ("textures/stk_antennaSign_a.png", "stk_antennaSign_a_sanitized.png", 229, 120, 192, 24, "fill:40,36,32")
    ],
    "cornfield_crossing": [
        ("textures/stk_antennaSign_a.png", "stk_antennaSign_a_sanitized.png", 229, 120, 192, 24, "fill:40,36,32")
    ],
    # "STK" game logo on the puck (256x256; ring spans r 88..104, lettering stays inside r 84): a black disc of
    # r 86 removes the lettering and leaves the ring. Trademark permission is pending (AGENTS.md Identity).
    "icy_soccer_field": [("puck.png", "puck_sanitized.png", 42, 42, 172, 172, "filldisc:0,0,0")],
    # Telephone number in the notice's "Tel:" field, third-party franchise sign text, and "RobCO / 420kb" line.
    "alien_signal": [
        ("textures/stk_antennaSign_a.png", "stk_antennaSign_a_sanitized.png", 229, 120, 192, 24, "fill:40,36,32"),
        ("textures/stktex_puertoEncanto_a.png", "stktex_puertoEncanto_a_sanitized.png", 40, 90, 775, 50, "fill:112,11,173"),
        ("stktex_puertoEncanto_a_sanitized.png", "stktex_puertoEncanto_a_sanitized.png", 650, 195, 290, 30, "fill:112,11,173"),
        ("textures/stk_terminalCode_a.png", "stk_terminalCode_a_sanitized.png", 0, 75, 400, 90, "clear"),
    ],
    "gran_paradiso_island": [
        ("textures/stk_antennaSign_a.png", "stk_antennaSign_a_sanitized.png", 229, 120, 192, 24, "fill:40,36,32"),
        # "Call 1-331-555-0101" in the Oceanic Airlines banner (shared textures/ dir, 1024x512).
        (
            "textures/stkflag_oceanicAirlinesAD_a.png",
            "stkflag_oceanicAirlinesAD_a_sanitized.png",
            398,
            98,
            364,
            44,
            "fill:29,78,158",
        ),
    ],
    # Phone number ("Call 1-331-555-0101"), off-platform social hashtag ("FOLLOW US #SUPERTUXKART"), and "CASINO" signage.
    "lasdunasarena": [
        (
            "textures/stkflag_oceanicAirlinesAD_a.png",
            "stkflag_oceanicAirlinesAD_a_sanitized.png",
            398,
            98,
            364,
            44,
            "fill:29,78,158",
        ),
        ("textures/stkflag_lasDunasArena_a.png", "stkflag_lasDunasArena_a_sanitized.png", 0, 145, 1024, 55, "clear"),
        ("textures/stktex_LasDunasLocationAtlas_a.png", "stktex_LasDunasLocationAtlas_a_sanitized.png", 24, 460, 370, 44, "clear"),
        ("stktex_LasDunasLocationAtlas_a_sanitized.png", "stktex_LasDunasLocationAtlas_a_sanitized.png", 755, 625, 45, 255, "clear"),
    ],
    "lasdunassoccer": [
        ("textures/stkflag_lasDunasArena_a.png", "stkflag_lasDunasArena_a_sanitized.png", 0, 145, 1024, 55, "clear"),
        ("textures/stktex_LasDunasLocationAtlas_a.png", "stktex_LasDunasLocationAtlas_a_sanitized.png", 24, 460, 370, 44, "clear"),
        ("stktex_LasDunasLocationAtlas_a_sanitized.png", "stktex_LasDunasLocationAtlas_a_sanitized.png", 755, 625, 45, 255, "clear"),
    ],
}


def sanitize_derived_textures(track_id: str, assets_root: Path, repo_root: Path) -> list[Path]:
    out_dir = repo_root / "assets" / "tracks" / track_id / "textures"
    out_dir.mkdir(parents=True, exist_ok=True)
    written: list[Path] = []
    script = Path(__file__).with_name("sanitize_texture.ps1")
    for src_name, out_name, x, y, w, h, mode in SANITIZE_JOBS.get(track_id, []):
        out = out_dir / out_name
        if src_name == out_name and out.is_file():
            src = out
        else:
            src = assets_root / src_name if src_name.startswith("textures/") else assets_root / "tracks" / track_id / src_name
        subprocess.run(
            [
                "powershell", "-NoProfile", "-File", str(script),
                "-Src", str(src), "-Out", str(out),
                "-X", str(x), "-Y", str(y), "-W", str(w), "-H", str(h), "-Mode", mode,
            ],
            check=True,
        )
        written.append(out)
    return written


def _library_dirs(assets_root: Path, report: dict[str, Any]) -> list[Path]:
    names = {sp["library_name"] for sp in report.get("libraryMeshes", [])}
    return [assets_root / "library" / n for n in sorted(names)]


def needed_textures(
    track_id: str, track_dir: Path, assets_root: Path, repo_root: Path, report: dict[str, Any], profile: TrackProfile,
    env: dict[str, Any],
) -> dict[str, Optional[Path]]:
    """Resolved texture name -> source file (None if missing) for everything the track draws."""
    lib_dirs = _library_dirs(assets_root, report)
    own = repo_root / "assets" / "tracks" / track_id / "textures"
    search = [own, track_dir, *lib_dirs, assets_root / "textures"]
    mats = load_material_flags(track_dir, assets_root, [d.name for d in lib_dirs])
    raw_mask: dict[str, str] = {}
    raw_normal: dict[str, str] = {}
    for src in (assets_root / "textures" / "materials.xml", track_dir / "materials.xml", *[d / "materials.xml" for d in lib_dirs]):
        if src.is_file():
            for m in ET.parse(src).getroot().iter("material"):
                mname = m.get("name", "").lower()
                if m.get("mask"):
                    raw_mask[mname] = m.get("mask", "")
                if m.get("normal-map"):
                    raw_normal[mname] = m.get("normal-map", "")

    if profile.meshes_only:
        return {}
    names: set[str] = set()
    for sp in list(report["submeshes"]) + list(report.get("auxMeshes", [])) + list(report.get("libraryMeshes", [])):
        tex = sp["texture_1"]
        if not tex or tex.lower() in profile.invisible_textures:
            continue
        names.add(tex)
    for tex in sky_texture_names(env):
        names.add(tex)

    needed: dict[str, Optional[Path]] = {}
    menu_card = own / f"sshot-{track_id}.png"
    if menu_card.is_file():
        needed[menu_card.name] = menu_card
    elif (track_dir / "track.xml").is_file():
        screenshot_attr = (ET.parse(track_dir / "track.xml").getroot().get("screenshot") or "").strip()
        if screenshot_attr:
            src_shot = find_texture(screenshot_attr, [track_dir])
            if src_shot is not None:
                needed[f"sshot-{track_id}{src_shot.suffix.lower()}"] = src_shot
    for tex in sorted(names):
        resolved = profile.texture_aliases.get(tex.lower(), tex)
        if resolved.endswith("_masked.png"):
            mask_name = raw_mask.get(tex.lower())
            color = find_texture(tex, search)
            mask = find_texture(mask_name, search) if mask_name else None
            target = own / resolved
            if color and mask and not target.is_file():
                merge_alpha_mask(color, mask, target)
            needed[resolved] = target if target.is_file() else None
        else:
            needed[resolved] = find_texture(resolved, search)
        nm = raw_normal.get(tex.lower()) or getattr(mats.get(tex.lower()), "normal_map", None)
        if nm:
            needed[nm] = find_texture(nm, search)
    return needed


def _material_lines(chunks: list[dict[str, Any]], mats: dict[str, Any]) -> list[str]:
    """``<Id>Data.materials``: gameplay flags for every chunk material that differs from the default."""
    entries: list[str] = []
    seen: set[str] = set()
    for chunk in chunks:
        key = chunk["material"].lower()
        if key in seen:
            continue
        seen.add(key)
        m = mats.get(key)
        if m is None:
            continue
        fields: list[str] = []
        if m.max_speed_fraction != 1.0:
            fields.append(f"maxSpeedFraction = {m.max_speed_fraction}")
        if m.slowdown_time != 1.0:
            fields.append(f"slowdownTime = {m.slowdown_time}")
        for attr, lua in (
            ("high_adhesion", "highTireAdhesion"),
            ("has_gravity", "hasGravity"),
            ("ignore", "ignore"),
            ("reset", "reset"),
            ("falling_effect", "fallingEffect"),
            ("surface", "surface"),
            ("below_surface", "belowSurface"),
            ("collision_detect", "collisionDetect"),
        ):
            if getattr(m, attr):
                fields.append(f"{lua} = true")
        if m.is_zipper:
            fields.append("isZipper = true")
            fields.append(f"zipperDuration = {m.zipper_duration}")
            fields.append(f"zipperMaxSpeedIncrease = {m.zipper_max_speed_increase}")
            fields.append(f"zipperFadeOutTime = {m.zipper_fade_out_time}")
            fields.append(f"zipperSpeedGain = {m.zipper_speed_gain}")
            fields.append(f"zipperEngineForce = {m.zipper_engine_force}")
            fields.append(f"zipperMinSpeed = {m.zipper_min_speed}")
        if m.collision_reaction != "normal":
            fields.append(f'collisionReaction = "{m.collision_reaction}"')
        if m.friction != 1.0:
            fields.append(f"friction = {m.friction}")
        if fields:
            entries.append(f'\t["{key}"] = {{ {", ".join(fields)} }},')
    return ["SandtrackData.materials = table.freeze({", *sorted(entries), "})"]


def run_export(track_id: str, repo_root: Path, assets_root: Path) -> dict[str, Any]:
    """Stage 1: GLBs, collision chunks, driveline, checkpoints, items; writes build/tracks/<id>/report.json."""
    profile = get_profile(track_id)
    track_dir = assets_root / "tracks" / track_id
    generate_substitutes(track_id, repo_root)
    sanitize_derived_textures(track_id, assets_root, repo_root)
    glb_dir = Path("build") / "tracks" / track_id
    report = export_track_glbs(
        track_dir,
        glb_dir,
        include_aux=True,
        assets_root=assets_root,
        profile=profile,
        vcolor_tex_dir=repo_root / "assets" / "tracks" / track_id / "textures",
    )
    chunks = build_track_collision_chunks(track_dir, profile=profile, assets_root=assets_root)
    verify_canonical_transforms(report, chunks)
    emit_track_collision_lua(chunks, repo_root / COLLISION_DIR / f"{track_module_name(track_id)}CollisionData.lua", REVISION, track_id, COLLISION_DIR)
    report["collisionMaterials"] = sorted({c["material"] for c in chunks})
    report["chunkCount"] = len(chunks)
    out = repo_root / "build" / "tracks" / track_id
    out.mkdir(parents=True, exist_ok=True)
    (out / "report.json").write_text(json.dumps(report, indent=1), encoding="utf-8", newline="\n")
    (out / "chunks_materials.json").write_text(
        json.dumps(sorted({c["material"] for c in chunks})), encoding="utf-8", newline="\n"
    )
    return report


def run_upload(track_id: str, repo_root: Path, assets_root: Path, dry_run: bool, tos_verified: bool = False) -> dict[str, Any]:
    """Stage 2: stage textures, upload only ledger misses, write the Studio resolve script."""
    profile = get_profile(track_id)
    track_dir = assets_root / "tracks" / track_id
    report = json.loads((repo_root / "build" / "tracks" / track_id / "report.json").read_text(encoding="utf-8"))
    info = parse_track_xml(track_dir / "track.xml")
    env = parse_environment(track_dir / "scene.xml", info.is_during_day)
    needed = needed_textures(track_id, track_dir, assets_root, repo_root, report, profile, env)
    textures = stage_textures(track_id, needed, repo_root)
    cache = AssetCache(repo_root / LEDGER_PATH)
    manifest = upload_track(track_id, report, textures, repo_root, cache, dry_run=dry_run, tos_verified=tos_verified)
    pending = pending_resolution(report, textures, repo_root, cache)
    write_resolve_script(pending, repo_root / "build" / "tracks" / track_id / "resolve_script.luau")
    return {
        "hits": cache.stats.hits,
        "misses": cache.stats.misses,
        "reused": cache.stats.reused,
        "uploaded": cache.stats.uploaded,
        "pendingResolution": len(pending),
        "manifestTextures": len(manifest.get("textures", {})),
    }


def run_merge(track_id: str, repo_root: Path, resolved_json: Path) -> dict[str, int]:
    """Stage 3: fold Studio ``RESOLVED_JSON`` output into the ledger, then refresh the track manifest."""
    cache = AssetCache(repo_root / LEDGER_PATH)
    text = resolved_json.read_text(encoding="utf-8")
    payload = text.split("RESOLVED_JSON:", 1)[-1].strip()
    resolved = json.loads(payload)
    errors: list[dict[str, Any]] = []
    merged = merge_resolved(resolved, cache, lambda _kind, r: errors.append(r))
    return {"merged": merged, "errors": len(errors)}


def rescue_points_lua(scene_xml: Path) -> list[str]:
    """``<start x y z h>`` elements as STK-space rescue poses; `h` is a heading in degrees about +Y."""
    lines = ["SandtrackData.rescuePoints = table.freeze({"]
    for el in ET.parse(scene_xml).getroot().findall("start"):
        x, y, z, h = (float(el.get(k, "0")) for k in ("x", "y", "z", "h"))
        lines.append(f"\ttable.freeze({{ x = {x}, y = {y}, z = {z}, yawRad = {math.radians(h):.6f} }}),")
    lines.append("})")
    return lines


def run_emit(track_id: str, repo_root: Path, assets_root: Path) -> dict[str, Any]:
    """Stage 4: ``<Id>Data.lua`` and the ``.rbxmx`` template from a fully resolved manifest."""
    profile = get_profile(track_id)
    track_dir = assets_root / "tracks" / track_id
    report = json.loads((repo_root / "build" / "tracks" / track_id / "report.json").read_text(encoding="utf-8"))
    info = parse_track_xml(track_dir / "track.xml")
    env = parse_environment(track_dir / "scene.xml", info.is_during_day)

    # Refresh the manifest from the ledger (adds ids resolved since the upload stage).
    cache = AssetCache(repo_root / LEDGER_PATH)
    textures = {p.name: p for p in (repo_root / "assets" / "tracks" / track_id / "textures").glob("*") if p.is_file()}
    upload_track(track_id, report, textures, repo_root, cache, dry_run=True)
    manifest_path = repo_root / "assets" / "tracks" / track_id / "roblox_assets.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    for name, path in textures.items():
        entry = cache.lookup(path, "Decal") or {}
        if entry.get("resolvedId"):
            manifest.setdefault("textures", {})[name] = entry["resolvedId"]
        if entry.get("assetId"):
            manifest.setdefault("textureDecalIds", {})[name] = entry["assetId"]
    for sp in list(report["submeshes"]) + list(report.get("auxMeshes", [])) + list(report.get("libraryMeshes", [])):
        if not sp.get("glb_file"):
            continue
        entry = cache.lookup(repo_root / sp["glb_file"], "Model") or {}
        meta = manifest.setdefault("submeshes", {}).setdefault(sp["part_name"], {})
        if entry.get("resolvedId"):
            meta.update(
                {
                    "modelAssetId": entry.get("assetId", ""),
                    "meshId": entry["resolvedId"],
                    "meshSize": entry.get("meshSize"),
                    "importFlipY180": bool(entry.get("importFlipY180", True)),
                    "glbFile": sp["glb_file"],
                    "texture": sp["texture_1"],
                }
            )
    live_parts = {
        sp["part_name"]
        for sp in list(report["submeshes"]) + list(report.get("auxMeshes", [])) + list(report.get("libraryMeshes", []))
        if sp.get("glb_file")
    }
    for stale in [name for name in manifest.get("submeshes", {}) if name not in live_parts]:
        del manifest["submeshes"][stale]  # e.g. a submesh that is now exported as tiles
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8", newline="\n")

    sky_ids = {
        name: manifest["textures"].get(profile.texture_aliases.get(name.lower(), name), "")
        for name in sky_texture_names(env)
    }
    track_dir_mats = load_material_flags(track_dir, assets_root, [d.name for d in _library_dirs(assets_root, report)])
    chunk_materials = json.loads((repo_root / "build" / "tracks" / track_id / "chunks_materials.json").read_text(encoding="utf-8"))
    extra = [
        f"SandtrackData.defaultLaps = {info.default_laps}",
        f'SandtrackData.musicId = "{profile.music_override or music_id(info.music)}"',
        *_material_lines([{"material": m} for m in chunk_materials], track_dir_mats),
    ]
    if profile.rescue_at_scene_starts:
        extra += rescue_points_lua(track_dir / "scene.xml")
    if track_id != "sandtrack":
        if profile.ambient_override is not None:
            env["ambient"] = list(profile.ambient_override)
        if profile.exposure_compensation is not None:
            env["exposureCompensation"] = profile.exposure_compensation
        if profile.sun_tint_strength is not None:
            env["sunTintStrength"] = profile.sun_tint_strength
        if profile.post_fx:
            env["postFx"] = dict(profile.post_fx)
        if profile.headlights is not None:
            env["headlights"] = profile.headlights
        lights: list[dict[str, Any]] = []
        if profile.export_scene_lights:
            lights.extend(
                parse_scene_lights(
                    track_dir / "scene.xml",
                    assets_root,
                    profile.ignored_libraries,
                    is_during_day=info.is_during_day,
                )
            )
        if profile.tunnel_light_quads:
            qcenters = report.get("drivelineQuadCenters", [])
            for qidx in profile.tunnel_light_quads:
                if 1 <= qidx <= len(qcenters):
                    pt = qcenters[qidx - 1]
                    lights.append(
                        {
                            "pos": [round(float(pt["x"]), 2), round(float(pt["y"]) + 3.5, 2), round(float(pt["z"]), 2)],
                            "color": [255, 240, 210],
                            "brightness": 2.5,
                            "range": 36.0,
                        }
                    )
        if lights:
            env["pointLights"] = lights
        extra += environment_lua(env, sky_ids)
    emit_track_data_lua(
        report,
        repo_root / DATA_DIR / f"{track_module_name(track_id)}Data.lua",
        REVISION,
        profile=profile,
        display_name=info.name,
        extra_lines=extra,
        lua_dir=DATA_DIR,
    )

    materials_meta: dict[str, dict[str, Any]] = {}
    for key, m in track_dir_mats.items():
        materials_meta[key] = {
            "normal_map": m.normal_map,
            "gloss_map": m.gloss_map,
            "shader": m.shader,
            "backface_culling": m.backface_culling,
        }
    lib_mats = [assets_root / "library" / d.name / "materials.xml" for d in _library_dirs(assets_root, report)]
    for src in (assets_root / "textures" / "materials.xml", *lib_mats, track_dir / "materials.xml"):
        if not src.is_file():
            continue
        for el in ET.parse(src).getroot().iter("material"):
            entry = materials_meta.setdefault(el.get("name", "").lower(), {"normal_map": "", "gloss_map": ""})
            entry["normal_map"] = el.get("normal-map", entry["normal_map"])
            entry["gloss_map"] = el.get("gloss-map", entry.get("gloss_map", ""))
            entry["shader"] = el.get("shader", entry.get("shader", ""))
            if el.get("backface-culling") is not None:
                entry["backface_culling"] = el.get("backface-culling", "").strip().lower() in ("true", "1", "yes", "y")
    emit_track_rbxmx(report, manifest, repo_root / "assets" / "roblox" / "tracks" / f"{track_id}.rbxmx", materials_meta, profile)
    return {"parts": len(manifest.get("submeshes", {})), "textures": len(manifest.get("textures", {}))}
