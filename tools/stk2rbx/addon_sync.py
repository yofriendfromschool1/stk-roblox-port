# SPDX-License-Identifier: GPL-3.0-or-later
"""Weekly official STK add-on sync: fetch, diff, filter, convert to zero-script .rbxmx Models, publish.

    python tools/stk2rbx/addon_sync.py --check --stage --dry-run     # weekly staging (no Open Cloud calls)
    python tools/stk2rbx/addon_sync.py --publish --push-datastore    # publish allowlisted add-ons

Roblox policy (AGENTS.md): nothing shown in-game may carry a URL. Upstream URLs are used only by this tool to
download add-ons; they never enter a Model, the catalog, the Lua fallback or CREDITS.md.
"""

from __future__ import annotations

import argparse
import http.client
import json
import math
import os
import re
import shutil
import sys
import tempfile
import time
import unicodedata
import urllib.error
import urllib.request
import uuid
import xml.etree.ElementTree as ET
import zipfile
import zlib
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Optional, Sequence

REPO_ROOT = Path(__file__).resolve().parents[2]
ONLINE_ASSETS_URL = "https://online.supertuxkart.net/dl/xml/online_assets.xml"
# online_assets.xml is a static file the server serves cut off at a fixed byte count (413,696 = 404 KiB, ~526 of ~1,870
# entries) with a matching Content-Length, so no HTTP version / Accept-Encoding / retry helps (docs/addon-audit-report.md).
# The same server's complete export of every revision is dl/xml/assets.xml; its file/image URLs use the legacy
# http://addons host, which redirects, so they are rewritten to the live download host (normalize_feed_urls).
ONLINE_ASSETS_FALLBACK_URL = "https://online.supertuxkart.net/dl/xml/assets.xml"
LEGACY_DL_PREFIX = "http://addons.supertuxkart.net/dl/"
LIVE_DL_PREFIX = "https://online.supertuxkart.net/dl/"
OPEN_CLOUD_BASE = "https://apis.roblox.com"
ASSETS_ENDPOINT = f"{OPEN_CLOUD_BASE}/assets/v1/assets"
# Open Cloud "Decal" uploads return a Decal id that ImageLabel.Image / MeshPart.TextureID cannot use (they need the
# separate Image the Decal wraps); uploading as "Image" returns the usable id directly
# (create.roblox.com/docs/cloud/guides/usage-assets). Old Decal ids are resolved at runtime by AddonImage.lua.
IMAGE_ASSET_TYPE = "Image"
ADDON_BRIGHT_SUN_PEAK = 240  # sun-diffuse channel at or above which an add-on gets the default exposure trim
ADDON_BRIGHT_SUN_EXPOSURE = -0.4  # official profiles span -0.3..+0.35 (track_profiles.py); divergences.md
# Built-in tracks cap the sun tint and the global bloom / sun-rays so Roblox PBR does not blow STK suns out to neon
# (track_profiles.py:L457 / L613 sun_tint_strength 0.35-0.45; L541 post_fx). Add-ons have no hand-tuned profile.
ADDON_SUN_TINT_STRENGTH = 0.4
WATER_SURFACE_TRANSPARENCY = 0.6  # on top of the water texture's own alpha; divergences.md
SCROLL_MIN_SHEET_COVER = 0.5  # real sheets measure 0.74 to 1.0, scattered meshes 0.23 and under (divergences.md)
# Per-add-on lighting corrections on top of scene.xml (divergences.md). marine-remains drives 30 m under its sea
# under a dim blue sun (31 57 100), which Roblox renders far darker than STK does.
# valles-marineris is dark vertex paint under a bright red sky and has no <sun>: the trim only dulled its sky.
ADDON_ENVIRONMENT_OVERRIDES: dict[str, dict[str, Any]] = {
    "marine-remains": {"exposureCompensation": 0.6},
    "valles-marineris": {"exposureCompensation": 0.0},
    # snow_diff.jpg (the entire main track) carries PBR_Glow_min.png (B=32/255 -> 0.502*albedo self-emissive in STK
    # pbr_light.glsl:L96) which Roblox lacks; neutral ambient + restrained moonlight restore natural colors
    # without washing out Pidgin's purple kart, red Santa hat, or white road markings (divergences.md).
    "the-valley-of-liquorice": {
        "exposureCompensation": 0.15,
        "ambient": [138, 140, 146],
        "sunDiffuse": [150, 158, 185],
        "sunTintStrength": 0.15,
    },
}
# STK clears the screen to <sky-color> (track.cpp:L2246); Roblox needs an image, so a one-colour sky box stands in.
SKY_COLOR_FILE = "skycolor_cc0.png"
SKY_COLOR_SIZE = 16
# Add-ons whose lap line a kart can clear by more than STK's 4 m (check_line.cpp:L90): the upward reach in metres of
# their lap line. STK counts a lap from the driveline quad (5 m above), our port from the line (divergences.md).
ADDON_LAP_OVER_HEIGHT_M = {
    "sand-playground": 20.0,
    # quiet-breeze: the elevated shortcut (driveline branch quads 288 -> 305) runs 10.6 m over the last stretch and drops
    # off a cliff at x = 2.5, so a kart crosses the lap line (x = 15.4) still 5 to 12 m up (11.5 m measured at 31 m/s). STK counts that lap from the
    # kart's distance down the track (check_lap.cpp:L61-L79), our line needs it inside the window.
    "quiet-breeze": 14.0,
}
# fan's "fans" are an invisible box (`Air`, air.spm) bouncing under two grates over 3 m pits. Smooth airflow over the
# same two footprints replaces it (divergences.md). Metres, STK axes: (x, y, z) centre and half extents,
# upward acceleration and the rise speed it stops at.
ADDON_UPDRAFTS: dict[str, dict[str, Any]] = {
    "fan": {
        "replaces": "Air",
        "zones": [
            {"pos": [x, -0.75, 0.0], "half": [8.7, 2.75, 9.375], "accel": 24.0, "riseSpeed": 5.0}
            for x in (36.3, -36.3)
        ],
    }
}


# Add-ons whose IPO movers run from the first tick of the race clock instead of from GO (upstream's
# World::getTicksSinceStart does not count the READY and SET phases, world_status.cpp:L296-L335). OpenKart divergence,
# docs/divergences.md "Spell Lab": its star discs hang motionless over the jump gap through the whole countdown.
ADDON_MOVERS_RUN_BEFORE_GO = frozenset({"spell-lab"})


def apply_movers_run_before_go(addon_id: str, track_data: dict[str, Any]) -> None:
    """Flags every IPO mover of the listed add-ons with `runBeforeGo` (TrackObjectWorld.moverTicks)."""
    if addon_id not in ADDON_MOVERS_RUN_BEFORE_GO:
        return
    for obj in track_data.get("trackObjects", []):
        if obj.get("kind") == "mover" and obj.get("curves"):
            obj["runBeforeGo"] = True


def apply_updrafts(addon_id: str, track_data: dict[str, Any]) -> None:
    """Append updraft specs, each naming the object it replaces; they go last so every body keeps its sync index.

    The replaced object stays in the list and the specs are `visual` (no contact), so a server still running code that
    knows nothing of updrafts behaves as before instead of meeting a solid box over the pits."""
    spec = ADDON_UPDRAFTS.get(addon_id)
    if spec is None:
        return
    objects = list(track_data.get("trackObjects", []))
    for i, zone in enumerate(spec["zones"], start=1):
        objects.append(
            {
                "id": f"updraft_{i}",
                "kind": "visual",
                "updraft": True,
                "replaces": spec["replaces"],
                "shape": "box",
                "center": [0, 0, 0],
                "hpr": [0, 0, 0],
                **zone,
            }
        )
    track_data["trackObjects"] = objects
ADDON_POST_FX = {"sunRaysIntensity": 0.02, "sunRaysSpread": 0.3, "bloomIntensity": 0.15, "bloomThreshold": 1.6}
# Open Cloud glb Model imports come back turned 180 degrees about Y: every built-in manifest records importFlipY180
# = true (track_upload.py:L171, kart_roster_upload.py:L92) and its emitters rotate each part by FLIP_Y180_MAT3.
ADDON_IMPORT_FLIP_Y180 = True
MAX_MESH_TRIANGLES = 20000  # Roblox MeshPart import cap; a bigger submesh must be split, never silently dropped
MAX_PART_STUDS = 2048.0  # BasePart size cap (coords.MAX_PART_SIZE_STUDS)
HIDDEN_TEXTURE_PREFIXES = ("invisible", "transparence", "transparent")  # collision-only helper materials
HIDDEN_TEXTURE_PARTS = ("alphatested", "distord")  # STK effect-sheet textures (water splash / heat haze meshes)
# Stock textures with no license grant in stk-assets (docs/divergences.md "Add-on stock textures with no license grant"):
# lower-case upstream name -> (substitute file, seed, base RGB, spread, noise cells). The substitutes are self-authored CC0
# colour noise (substitute_textures.tiled_noise), uploaded like a bundled texture; WoodA reuses the stock-track upload.
UNGRANTED_STOCK_SUBSTITUTES: dict[str, tuple[str, str, int, tuple[int, int, int]]] = {
    "lscales.png": ("lscales_substitute_cc0.png", "magma_rock", 81, (74, 62, 58)),
    "stk_generic_bedrock_a.png": ("bedrock_substitute_cc0.png", "rock_strata", 82, (132, 118, 104)),
    "stk_generic_dirtgrassa.png": ("dirtgrass_substitute_cc0.png", "cracked_dirt", 83, (118, 96, 66)),
    "stk_futureyellowbox_a.png": ("yellowbox_substitute_cc0.png", "panel_yellow", 84, (214, 178, 44)),
}
WOOD_SUBSTITUTE_NAME = "wood_substitute_cc0.png"
# Add-ons whose used texture carries an STK logo or branded lettering (AGENTS.md ToS gate): upstream id -> lower-case file
# name -> neutral replacement kind (substitute_textures.plain_flag / plain_banner). The replacement is written over the
# *extracted* copy during conversion, so the upstream archive is never edited and a re-sync can never upload the raw file.
# The kinds in LICENSE_GAP_KINDS instead stand in for a texture nobody granted a license for.
LICENSE_GAP_KINDS = frozenset({"water_gloss", "moon_sky"})
ADDON_TEXTURE_REPLACEMENTS: dict[str, dict[str, str]] = {
    # Wave 16 (docs/divergences.md, 2026-12-23). Sign sheet: the Morse / binary strip nobody has decoded is painted in the
    # panel's own dark grey, and the "COOL POP" cola bottle is covered by the sheet's "Choco-Hills" panel of the same size.
    "cz45-hillside": {"signs_tex.png": "fill_rect:16,467,478,542,292929;copy_rect:510,292,972,542,513,24"},
    # Start banner: both SuperTuxKart logos sit on the frame, so frame and background are continued through them. The moon
    # is "based on" a BZFlag picture without a stated license (not ToS).
    "on-an-iceberg": {
        "baniere.png": (
            "clear_rect:3,184,20,240,u;fade_rect:20,184,120,237,r;clear_rect:20,237,120,240,r;clear_rect:3,240,120,249,r;"
            "clear_rect:492,184,509,240,u;fade_rect:396,184,492,237,l;clear_rect:396,237,493,240,l;clear_rect:396,240,509,249,l"
        ),
        "full_moon.png": "moon_sky:16,1015,252,61",
    },
    # Wave 15 (docs/divergences.md, 2026-12-22). Tyre sidewalls printed "SUPER TUX KART TIRE 3000": `alternative-tux` ships
    # timtux's sheet byte for byte, `skirpy` a re-saved copy with the same layout.
    "alternative-tux": {"wheel.png": "erase_text:60,780,760,1024,120,90"},
    "skirpy": {"wheel.diffuse.png": "erase_text:60,780,760,1024,120,90"},
    # Two Blender logos on an otherwise plain green sheet. The archive's TexKart.jpg is never referenced.
    "bryan": {"texkart.png": "fill_rect:590,408,870,1024,00ff00"},
    # "Wide Speed by Toren1994" logo on the black half of the sheet.
    "tarentula": {"eyes_logo.png": "fill_rect:76,178,240,236,000000"},
    # Wave 14: the sea surface has no license grant anywhere (not ToS). Same mean colour and opacity, self-authored.
    "the-island": {"seagloss.png": "water_gloss:015268,54,17"},
    # SUPER TUX KART logo flag (docs/divergences.md, 2026-12-21); the Nolok and Sara crests next to it stay.
    "shifting-sands--timewarp-": {"stkflag_stkvertical_a.png": "plain_flag"},
    # "STK / SuperTournament" banner above the pitch
    "supertournament-field": {"logo.jpg": "plain_banner"},
    # Wave 13 (docs/divergences.md, 2026-12-21). A kind may carry arguments after a colon (see `apply_replacement_kind`).
    # The stock STK start banner (checkered strip with the TUX KART logo), byte-identical in both archives.
    "autumn-road-2": {"tex_start.png": "plain_banner"},
    "foggy-bridge": {"tex_start.png": "plain_banner"},
    # The five STK-logo pucks: same ground colours, thin white ring, no lettering.
    "icy-racing-maze": {
        "puck.png": "plain_puck:000000",
        "puckblue.png": "plain_puck:0903cd",
        "puckgreen.png": "plain_puck:03cd0f",
        "puckred.png": "plain_puck:cd0303",
        "puckyellow.png": "plain_puck:f2b303",
    },
    # Capacitor sheet printed with "STK" and "RISC-V": the same four colours without lettering.
    "circuit-board": {"capacitors.jpg": "quad_atlas:161616,feb800,a5a5a5,3c1cc5"},
    # Speed Dreams trees (Free Art License) -> seeded CC0 tree billboards.
    "months": {
        "cha-tree-3.png": "tree_sprite:3",
        "tree1.png": "tree_sprite:11",
        "tree3.png": "tree_sprite:13",
        "tree4.png": "tree_sprite:14",
        "tree5.png": "tree_sprite:15",
    },
    # Suzanne-style wheel sheet with the tyre sidewall printed "SUPER TUX KART 3000".
    "timtux": {"wheel.png": "erase_text:60,780,760,1024,120,90"},
    # Pexels-derived star photo -> seeded CC0 night sky (the replacement is at most 1024 px square).
    "color-road": {"sky.jpg": "starfield:7"},
    "nasty-void": {"sky.jpg": "starfield:9"},
    # "Super Tournament" banners (the first prints a URL).
    "babyfball": {
        "logosupertuxkarttournament.png": "plain_banner",
        "logokimden tournament.png": "plain_banner",
    },
    # Wheel sheet captioned "KonqiV2 Wheel Texture Created by <forum handle>".
    "sara-the-racer": {"stkkart_wheel_a.png": "clear_rect:98,169,250,189,d"},
    # Tyre sidewall printed "YELLOW DUCK - TIRE 3000" with a logo, and a licence plate ("OGA 163", a province motto).
    "sara-the-wizard": {
        "stkkart_wheel_c.png": "erase_text:10,178,200,256,100,24",
        "stkkart_snowmobilemain.png": "fill_rect:842,676,986,756,ececec",
    },
    # Both used map textures carry the source site's "20000 x 10000 Pixels" size caption in the lower right corner.
    "astro-flat-earth": {
        "flat earth.png": "clear_rect:912,494,1020,514,u",
        "flat earth2.png": "clear_rect:912,494,1020,514,u",
    },
}
STARFIELD_MAX_PX = 1024  # a one-colour-family sky needs no more; also keeps the pure-Python generator fast
MAX_UPLOAD_IMAGE_PX = 8000  # Open Cloud Image uploads must be smaller than 8000x8000 (create.roblox.com/docs/cloud/guides/usage-assets)
UNICOLOR_WHITE_RGB = (204, 204, 204)  # albedo of an unpainted, untextured add-on kart body (STK `unicolor_white`)
FLAT_FALLBACK_RGB = (150, 146, 138)  # tint of a surface whose stock texture was never uploaded (no clay-white)
DATASTORE_NAME = "OpenKart_AddonCatalog_v1"
DATASTORE_ENTRY = "catalog"
SCHEMA = 1
# Emitted by the converter when ../stk-assets is absent; a live publish refuses to upload such a (prop-less) Model.
MISSING_STK_ASSETS_WARNING = "stk-assets checkout not found; library props and shared materials are skipped"
ID_PREFIX = "addon_"
CHUNK_CHARS = 60000  # StringValue JSON chunk size (src/shared/addons/AddonMetadata.lua)
USER_AGENT = "OpenKart-AddonSync/1.0"
MAX_ZIP_BYTES = 400 * 1024 * 1024  # uncompressed cap per add-on archive
MAX_XML_BYTES = 8 * 1024 * 1024

# addon.hpp:L43-L52 (STK 1.5)
AS_APPROVED = 0x0001
AS_ALPHA = 0x0002
AS_BETA = 0x0004
AS_RC = 0x0008
AS_INVISIBLE = 0x0010
AS_DFSG = 0x0040
AS_FEATURED = 0x0080
AS_LATEST = 0x0100
AS_BAD_DIM = 0x0200

DEFAULT_BLOCK_KEYWORDS = [
    "mario", "nintendo", "luigi", "bowser", "yoshi", "zelda", "sonic", "sega", "pokemon", "pikachu", "disney",
    "mickey", "star wars", "starwars", "marvel", "minecraft", "fortnite", "donkey kong", "kirby",
    "crash bandicoot", "playstation", "xbox", "coca-cola", "pepsi", "mcdonald", "ferrari", "lamborghini",
    "hello kitty", "spongebob", "simpsons", "harry potter", "lego", "transformers", "pacman", "pac-man",
    "pizza tower",
]

# Text that must never reach a Roblox surface (src/shared/addons/AddonCatalog.lua enforces the same at runtime).
URL_RE = re.compile(r"(://|www\.|\.com\b|\.net\b|\.org\b|\.io\b|@)", re.IGNORECASE)


# ----------------------------------------------------------------------------- catalog parsing


@dataclass
class OnlineAddon:
    id: str  # upstream id (directory name)
    type: str  # track | arena | kart  (soccer is detected at conversion from track.xml)
    name: str
    designer: str
    revision: int
    format: int
    file: str
    icon: str
    status: int
    license: str
    description: str
    size: int
    rating: float = 0.0  # community rating 0..3 (dl/xml feeds only; 0 when absent)

    @property
    def roblox_id(self) -> str:
        return ID_PREFIX + re.sub(r"[^a-z0-9_]+", "_", self.id.lower()).strip("_")


def _int(raw: Optional[str], default: int = 0) -> int:
    try:
        return int(str(raw).strip(), 0)
    except (TypeError, ValueError):
        return default


def _float(raw: Optional[str], default: float = 0.0) -> float:
    try:
        return float(str(raw).strip())
    except (TypeError, ValueError):
        return default


def parse_online_assets_xml(text: str) -> list[OnlineAddon]:
    """Parse online_assets.xml; every `<track>`, `<arena>` and `<kart>` becomes an entry (addons_manager.cpp:L188)."""
    if len(text) > MAX_XML_BYTES:
        raise ValueError("online_assets.xml is implausibly large")
    root = ET.fromstring(text)
    out: list[OnlineAddon] = []
    seen: dict[tuple[str, str], int] = {}
    for node in root.iter():
        if node.tag not in ("track", "arena", "kart"):
            continue
        a = node.attrib
        kind = node.tag
        if kind == "track" and _int(a.get("arena")) != 0:  # addon.cpp:L56-L61
            kind = "arena"
        addon_id = (a.get("id") or "").strip()
        if not addon_id:
            continue
        key = (kind, addon_id)
        revision = _int(a.get("revision"))
        if key in seen:
            # Same id listed again (older revision, or a second upload): keep the higher revision, first on a tie.
            if revision <= out[seen[key]].revision:
                continue
        entry = OnlineAddon(
            id=addon_id,
            type=kind,
            name=a.get("name", addon_id),
            designer=a.get("designer", ""),
            revision=_int(a.get("revision")),
            format=_int(a.get("format")),
            file=normalize_feed_urls(a.get("file", "")),
            icon=normalize_feed_urls(a.get("image", a.get("icon", ""))),
            status=_int(a.get("status")),
            license=a.get("license", ""),
            description=a.get("description", ""),
            size=_int(a.get("size")),
            rating=_float(a.get("rating")),
        )
        if key in seen:
            out[seen[key]] = entry
        else:
            seen[key] = len(out)
            out.append(entry)
    return out


def status_rejection(addon: OnlineAddon) -> Optional[str]:
    """Why upstream's own status flags exclude an add-on (None = fine). Only approved final releases pass."""
    if not addon.status & AS_APPROVED:
        return "not approved upstream"
    if addon.status & AS_INVISIBLE:
        return "invisible upstream"
    if addon.status & (AS_ALPHA | AS_BETA | AS_RC):
        return "alpha/beta/RC upstream"
    if not addon.status & AS_LATEST:
        return "superseded revision upstream"  # online_assets.xml lists every revision; only AS_LATEST is current
    if not addon.file:
        return "missing archive"
    return None  # AS_BAD_DIM (non-power-of-two textures) does not matter to Roblox; empty license is handled at publish


# ----------------------------------------------------------------------------- policy files


def load_json(path: Path, default: Any) -> Any:
    if not path.is_file():
        return default
    return json.loads(path.read_text(encoding="utf-8"))


def write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8", newline="\n")


def block_reason(addon: OnlineAddon, blocklist: dict[str, Any]) -> Optional[str]:
    """Third-party IP keywords (word match on id/name/description) or an explicit blocked id."""
    if addon.id in set(blocklist.get("blocked_ids", [])):
        return "explicitly blocked id"
    haystack = " ".join(
        [addon.id.replace("_", " ").replace("-", " "), addon.name, addon.description, addon.designer]
    )
    # accents folded so "Jalapeño" matches "jalapeno" (addon_audit.fold does the same)
    haystack = unicodedata.normalize("NFKD", haystack).encode("ascii", "ignore").decode("ascii").lower()
    for kw in blocklist.get("keywords", DEFAULT_BLOCK_KEYWORDS):
        pattern = r"(?<![a-z0-9])" + re.escape(kw.lower()) + r"(?![a-z0-9])"
        if re.search(pattern, haystack):
            return f"IP keyword '{kw}'"
    return None


# ----------------------------------------------------------------------------- license labels

# online_assets.xml puts the upstream file path of an add-on's license ("/addons/2/valley/license.json") in the
# `license` attribute. That is a pointer, never a license: it must not reach the ledger, the catalog, the Luau
# fallback or the credits. Labels are resolved allowlist override -> License.txt in the archive -> clean feed label.
_RAW_LICENSE_PATH_RE = re.compile(r"^\s*[/\\]|[/\\]addons[/\\]|\.(?:json|txt|md|xml)\s*$|^[A-Za-z]:[/\\]|://", re.IGNORECASE)


def is_raw_license_path(text: Any) -> bool:
    """True for a feed file path / URL where a license label belongs."""
    return isinstance(text, str) and text.strip() != "" and _RAW_LICENSE_PATH_RE.search(text) is not None


def clean_feed_license(text: Any) -> str:
    """The feed's own license label, or "" when the field is blank or holds a file path."""
    if not isinstance(text, str) or is_raw_license_path(text):
        return ""
    return text.strip()


_LICENSE_TEXT_PATTERNS = (
    ("CC0", re.compile(r"\bCC[- ]?[0O]\b|public domain|\bCC0\b", re.IGNORECASE)),
    ("CC-BY-SA", re.compile(r"\bCC[- ]?BY[- ]?SA(?:[- ]?v?(\d\.\d))?", re.IGNORECASE)),
    ("CC-BY", re.compile(r"\bCC[- ]?BY(?![- ]?SA)(?:[- ]?v?(\d\.\d))?", re.IGNORECASE)),
    ("LGPL", re.compile(r"\bLGPL(?:[- ]?v?(\d(?:\.\d)?))?", re.IGNORECASE)),
    ("GPL", re.compile(r"(?<![A-Za-z])(?:GNU[ ]+)?GPL(?:[- ]?v?(\d(?:\.\d)?))?", re.IGNORECASE)),
)


def license_label_from_text(text: str) -> str:
    """Best-effort SPDX-style label ("CC0 + GPL-3.0") for a License.txt; "" when no known license is named."""
    seen: list[tuple[int, str]] = []
    for name, rx in _LICENSE_TEXT_PATTERNS:
        for m in rx.finditer(text):
            if name == "GPL" and text[max(0, m.start() - 1) : m.start()] in ("L", "l"):
                continue  # the L of LGPL is matched by the LGPL pattern
            ver = m.group(1) if m.lastindex else None
            if ver and "." not in ver and name in ("GPL", "LGPL"):
                ver += ".0"
            label = f"{name}-{ver}" if ver else name
            if all(label != s for _, s in seen):
                seen.append((m.start(), label))
    # a bare "GPL" is redundant next to a versioned "GPL-x.y", likewise CC-BY next to CC-BY-x.y
    labels = [s for _, s in sorted(seen)]
    return " + ".join(s for s in labels if not any(o != s and o.startswith(s + "-") for o in labels))


def read_archive_license_label(src_dir: Path) -> str:
    """License label parsed from the archive's License.txt (any case), or ""."""
    if not src_dir.is_dir():
        return ""
    for p in sorted(src_dir.iterdir()):
        if p.is_file() and p.name.lower() in ("license.txt", "licence.txt", "licenses.txt"):
            return license_label_from_text(p.read_text(encoding="utf-8", errors="replace")[:20000])
    return ""


def resolve_license(rule_license: str, archive_label: str, feed_license: str) -> str:
    """allowlist override, then the archive's License.txt, then the feed label; never a file path."""
    for candidate in (rule_license, archive_label, feed_license):
        label = clean_feed_license(candidate)
        if label:
            return label
    return ""


@dataclass
class Classified:
    addon: OnlineAddon
    state: str  # new | revision_bump | up_to_date | blocked | unapproved
    reason: str = ""
    ledger_revision: Optional[int] = None
    allowlisted: bool = False
    publishable: bool = False
    skip_icon: bool = False  # allowlist: the thumbnail shows something that must not be uploaded
    icon_file: str = ""  # allowlist: repo file uploaded as the thumbnail instead of the archive's own
    rule_license: str = ""  # allowlist: the license label the reviewer verified (wins over the feed and License.txt)


def classify(
    addons: list[OnlineAddon],
    ledger: dict[str, Any],
    allowlist: dict[str, Any],
    blocklist: dict[str, Any],
) -> list[Classified]:
    """Weekly diff. Publishable = allowlisted + tos_verified, and new or (auto_update) a revision bump."""
    ledger_by_id = {e["addonId"]: e for e in ledger.get("addons", [])}
    allowed = allowlist.get("addons", {})
    out: list[Classified] = []
    for addon in addons:
        rej = status_rejection(addon)
        if rej:
            out.append(Classified(addon, "unapproved", rej))
            continue
        blk = block_reason(addon, blocklist)
        if blk:
            out.append(Classified(addon, "blocked", blk))
            continue
        rbx_id = addon.roblox_id
        prior = ledger_by_id.get(rbx_id)
        rule = allowed.get(addon.id) or allowed.get(rbx_id) or {}
        # Many upstream entries leave license="" (the license lives in the archive): the allowlist entry must then
        # carry the license the reviewer verified, or the add-on is not publishable (AGENTS.md: skip unverified).
        rule_license = clean_feed_license(str(rule.get("license") or ""))
        feed_label = clean_feed_license(addon.license)  # the feed's value is often a file path, not a label
        eff_license = rule_license or feed_label
        is_allowed = rule.get("tos_verified") is True and eff_license != ""
        addon.license = eff_license if is_allowed else feed_label
        if is_allowed and rule.get("designer"):
            addon.designer = str(rule["designer"])  # reviewed credit: the feed names only the uploader
        if prior is None:
            state, prev = "new", None
        elif addon.revision > int(prior.get("revision", 0)) or prior.get("republish") is True:
            # `republish: true` in the ledger forces a re-upload of the same upstream revision (converter fixes);
            # the flag is dropped when the fresh entry is written.
            state, prev = "revision_bump", int(prior.get("revision", 0))
        else:
            state, prev = "up_to_date", int(prior.get("revision", 0))
        c = Classified(addon, state, ledger_revision=prev, allowlisted=is_allowed, skip_icon=rule.get("skip_icon") is True)
        c.icon_file = str(rule.get("icon_file") or "")
        c.rule_license = rule_license
        c.publishable = is_allowed and (state == "new" or (state == "revision_bump" and rule.get("auto_update") is True))
        out.append(c)
    return out


# ----------------------------------------------------------------------------- download / extract


def fetch_url(url: str, timeout: float = 60.0, max_bytes: int = MAX_ZIP_BYTES) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = resp.read(max_bytes + 1)
    if len(data) > max_bytes:
        raise ValueError("download exceeds size cap")
    return data


def safe_extract(zip_path: Path, dest: Path) -> None:
    """Extract a zip refusing path traversal, absolute paths and zip bombs."""
    dest = dest.resolve()
    with zipfile.ZipFile(zip_path) as zf:
        if sum(i.file_size for i in zf.infolist()) > MAX_ZIP_BYTES:
            raise ValueError("archive expands beyond the size cap")
        for info in zf.infolist():
            target = (dest / info.filename).resolve()
            if dest != target and dest not in target.parents:
                raise ValueError(f"unsafe path in archive: {info.filename}")
        zf.extractall(dest)


def find_addon_root(extracted: Path) -> tuple[Path, str]:
    """Locate the directory holding track.xml (track/arena/soccer) or kart.xml (kart)."""
    for name, kind in (("track.xml", "track"), ("kart.xml", "kart")):
        hits = sorted(extracted.rglob(name), key=lambda p: len(p.parts))
        if hits:
            return hits[0].parent, kind
    raise ValueError("archive has neither track.xml nor kart.xml")


# ----------------------------------------------------------------------------- upstream XML quirks and absent props

# STK reads XML with Irrlicht's non-validating reader, so add-ons ship files a strict parser rejects. Only the
# extracted work copy is repaired, only a file that fails to parse. A file that lacks just its root's closing tag
# gets it; any other truncated or corrupted file stays broken and fails the conversion (docs/divergences.md).
XML_REPAIR_WARNING = "upstream XML repaired: "
NORMALS_WARNING = "normals rebuilt from the triangle winding (stored normals point the other way): "
B3D_RIG_WARNING = "skeletal animation not exported, model stays in its straight pose: "
PROP_OMITTED_WARNING = "decorative prop omitted (model missing from pinned stk-assets): "
# Scenery libraries whose meshes the pinned stk-assets does not ship. Skipped even where upstream makes them solid
# (the pine trees lose their trunk collision). Every other absent prop must be `ghost` (no collision) to be skipped.
ABSENT_DECORATIVE_LIBRARIES = frozenset({"stklib_pinetree_c"})

_XML_STRAY_DECL_RE = re.compile(r'<\?xml\s+version="[\d.]+"\s*\?>\s*encoding="[\w.-]+"\s*\?>')
_XML_DECL_RE = re.compile(r"<\?xml\b[^>]*\?>")
_XML_COMMENT_RE = re.compile(r"<!--.*?-->", re.DOTALL)
_XML_BARE_AMP_RE = re.compile(r"&(?!(?:amp|lt|gt|quot|apos|#\d+|#x[0-9a-fA-F]+);)")
_XML_UNCLOSED_VALUE_RE = re.compile(r'="([^"\s<>=]+) ([A-Za-z_][\w.:-]*)="')
_XML_UNCLOSED_LAST_VALUE_RE = re.compile(r'="([^"\s<>=/]+)/>')
_XML_JOINED_ATTRS_RE = re.compile(r'(="[^"<>=]*")(?=[A-Za-z_][\w.:-]*=")')
_XML_ATTR = r"""\s+([A-Za-z_][\w.:-]*)\s*=\s*("[^"<]*"|'[^'<]*')"""
_XML_ATTR_RE = re.compile(_XML_ATTR)
_XML_START_TAG_RE = re.compile(r"""<([A-Za-z_][\w.:-]*)((?:\s+[A-Za-z_][\w.:-]*\s*=\s*(?:"[^"<]*"|'[^'<]*'))+)(\s*/?>)""")
_XML_ANY_TAG_RE = re.compile(rf"""<(/?)([A-Za-z_][\w.:-]*)((?:{_XML_ATTR})*)\s*(/?>)?""")
_XML_STRAY_ANGLE_RE = re.compile(r'(\s)<(?=[A-Za-z_][\w.:-]*=")')  # no element name can be followed by `="`
_XML_TOKEN_RE = re.compile(
    rf"""<!--.*?-->|<\?.*?\?>|<(?P<close>/?)(?P<name>[A-Za-z_][\w.:-]*)(?:{_XML_ATTR})*\s*(?P<empty>/?)>""",
    re.DOTALL,
)


def _parses(text: str | bytes) -> bool:
    try:
        ET.fromstring(text)
    except (ET.ParseError, ValueError, LookupError):
        return False
    return True


def _drop_repeated_attributes(match: re.Match[str]) -> str:
    seen: set[str] = set()
    kept = []
    for attr in _XML_ATTR_RE.finditer(match.group(2)):
        if attr.group(1) not in seen:  # the first one wins, as in Irrlicht's by-name lookup
            seen.add(attr.group(1))
            kept.append(attr.group(0))
    return f"<{match.group(1)}{''.join(kept)}{match.group(3)}"


def _close_materials(text: str) -> Optional[str]:
    """Rebuild a materials.xml whose `<material>` tags are not closed: each one ends where the next begins.

    None when the file holds anything but whole tags and whitespace."""
    body = _XML_COMMENT_RE.sub("", _XML_DECL_RE.sub("", text)).strip()
    outer = re.fullmatch(r"<materials\s*>(.*)</materials>", body, re.DOTALL)
    if outer is None:
        return None
    inner = outer.group(1)
    items: list[tuple[str, list[str]]] = []  # (material attributes or "" for a stray element, child elements)
    open_material: Optional[list[str]] = None
    end = 0
    for tag in _XML_ANY_TAG_RE.finditer(inner):
        if inner[end : tag.start()].strip():
            return None
        end = tag.end()
        closing, name, attrs, terminator = tag.group(1), tag.group(2), tag.group(3), tag.group(6)
        if closing:
            if name == "material":
                open_material = None
        elif name == "material":
            children: list[str] = []
            items.append((attrs, children))
            open_material = children if terminator == ">" else None
        elif terminator is None:
            return None
        elif open_material is not None:
            open_material.append(f"<{name}{attrs}/>")
        else:
            items.append(("", [f"<{name}{attrs}/>"]))
    if inner[end:].strip():
        return None
    lines = [f"<material{a}>{''.join(c)}</material>" if a else "".join(c) for a, c in items]
    return "<materials>\n" + "\n".join(lines) + "\n</materials>\n"


def _match_closing_tags(text: str) -> Optional[str]:
    """Rename end tags to the element they close: Irrlicht ends the current element on any end tag, without reading
    its name (src/io/xml_node.cpp:L96-L125). None when opening and closing tags do not balance."""
    stack: list[str] = []
    out: list[str] = []
    end = 0
    for tag in _XML_TOKEN_RE.finditer(text):
        name = tag.group("name")
        if name is None:
            continue
        if tag.group("close"):
            if not stack:
                return None
            opened = stack.pop()
            if opened != name:
                out.append(text[end : tag.start()] + f"</{opened}>")
                end = tag.end()
        elif not tag.group("empty"):
            stack.append(name)
    return None if stack else "".join(out) + text[end:]


def _drop_after_root(text: str, name: str) -> Optional[str]:
    """Cut leftovers after the root element (an upstream file saved over a longer one). STK never reads a node from
    them: None as soon as they hold a start tag, which Irrlicht would read (src/io/xml_node.cpp:L47-L75)."""
    end = re.search(rf"</{re.escape(name)}\s*>", text)
    if end is None or not text[end.end() :].strip() or re.search(r"<[A-Za-z_]", text[end.end() :]):
        return None
    return text[: end.end()] + "\n"


def repair_xml(raw: bytes) -> tuple[bytes, list[str]]:
    """(repaired bytes, what was fixed); ``(raw, [])`` when the file is fine or cannot be repaired safely."""
    if b"\x00" in raw or _parses(raw):  # size is bounded by safe_extract
        return raw, []
    fixes: list[str] = []
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        try:
            text = raw.decode("cp1252")
        except UnicodeDecodeError:
            return raw, []
        fixes.append("non-UTF-8 bytes")
    if text != text.lstrip():
        text = text.lstrip()
        fixes.append("blank lines before the declaration")
    text, stray = _XML_STRAY_DECL_RE.subn('<?xml version="1.0"?>', text)
    if stray:
        fixes.append("malformed declaration")
    text = _XML_DECL_RE.sub('<?xml version="1.0" encoding="utf-8"?>', text, count=1)  # the bytes written are UTF-8

    body = _XML_COMMENT_RE.sub("", _XML_DECL_RE.sub("", text)).strip()
    root = re.match(r"<([A-Za-z_][\w.:-]*)", body)
    if root is None:
        return raw, []
    closer = f"</{root.group(1)}>"
    if not body.endswith(closer):
        # Only the root's closing tag may be missing: the file ends on a finished tag and closing the root is enough.
        closed = f"{text.rstrip()}\n{closer}\n".encode("utf-8")
        if not body.endswith(">") or not _parses(closed):
            return raw, []  # truncated
        return closed, fixes + ["missing root closing tag"]

    steps: list[tuple[str, Callable[[str], Optional[str]]]] = [
        ("unescaped &", lambda t: _XML_BARE_AMP_RE.sub("&amp;", t)),
        ("missing closing quote", lambda t: _XML_UNCLOSED_LAST_VALUE_RE.sub(r'="\1"/>', _XML_UNCLOSED_VALUE_RE.sub(r'="\1" \2="', t))),
        ("missing space between attributes", lambda t: _XML_JOINED_ATTRS_RE.sub(r"\1 ", t)),
        ("repeated attribute", lambda t: _XML_START_TAG_RE.sub(_drop_repeated_attributes, t)),
        ("stray < before an attribute", lambda t: _XML_STRAY_ANGLE_RE.sub(r"\1", t)),
        ("text after the root element", lambda t: _drop_after_root(t, root.group(1))),
        ("mismatched closing tag", _match_closing_tags),
    ]
    if root.group(1) == "materials":
        steps.append(("unclosed material tags", _close_materials))
    for label, step in steps:
        if _parses(text.encode("utf-8")):
            break
        changed = step(text)
        if changed is not None and changed != text:
            text = changed
            fixes.append(label)
    out = text.encode("utf-8")
    return (out, fixes) if fixes and _parses(out) else (raw, [])


def repair_addon_xml(extracted: Path) -> list[str]:
    """Repair every unparsable XML file of an extracted add-on in place; returns at most one warning."""
    done: list[str] = []
    for path in sorted(extracted.rglob("*.xml")):
        if not path.is_file():
            continue
        data, fixes = repair_xml(path.read_bytes())
        if fixes:
            path.write_bytes(data)
            done.append(f"{path.name} ({', '.join(fixes)})")
    return [XML_REPAIR_WARNING + "; ".join(done)] if done else []


def _missing_models(xml_root: ET.Element, model_dir: Path) -> list[ET.Element]:
    return [el for el in xml_root.iter() if el.get("model") and not (model_dir / el.get("model", "")).is_file()]


def _is_ghost(el: ET.Element) -> bool:
    return (el.get("interaction") or "").strip().lower() in ("ghost", "ghost-interaction")


# Libraries an add-on places and ships the mesh of, but whose node.xml neither the archive nor the pinned stk-assets
# has, so STK logs "Cannot find library" and draws nothing (track_object_presentation.cpp:L197-L236). Each is rebuilt
# as the one object of the listed sibling: (mesh, interaction, shape).
BUNDLED_MESH_LIBRARIES: dict[str, tuple[str, str, str]] = {
    # stk-assets/library/stklib_greenRadioTower_a/node.xml:L4 (advanced-course places the blue recolour)
    "stklib_blueRadioTower_a": ("stklib_blueRadioTower_a_main.spm", "static", "box"),
}
BUNDLED_LIBRARY_WARNING = "library node.xml rebuilt for a mesh the archive ships: "


def rebuild_bundled_libraries(track_dir: Path, assets_root: Optional[Path]) -> list[str]:
    """Write the missing node.xml of a `BUNDLED_MESH_LIBRARIES` placement into the work copy; returns warnings."""
    scene_path = track_dir / "scene.xml"
    if assets_root is None or not scene_path.is_file():
        return []
    placed = {el.get("name", "") for el in ET.parse(scene_path).getroot().iter("library")}
    rebuilt: list[str] = []
    for name in sorted(placed & BUNDLED_MESH_LIBRARIES.keys()):
        model, interaction, shape = BUNDLED_MESH_LIBRARIES[name]
        lib_dir = track_dir / name
        folders = (assets_root / "library" / name, lib_dir, track_dir / "library" / name)
        if any((d / "node.xml").is_file() for d in folders) or not (track_dir / model).is_file():
            continue
        lib_dir.mkdir(exist_ok=True)
        (lib_dir / model).write_bytes((track_dir / model).read_bytes())
        (lib_dir / "node.xml").write_text(
            f'<scene><object type="animation" interaction="{interaction}" shape="{shape}" model="{model}" '
            'xyz="0 0 0" hpr="0 0 0" scale="1 1 1"/></scene>\n',
            encoding="utf-8",
        )
        rebuilt.append(name)
    return [BUNDLED_LIBRARY_WARNING + ", ".join(rebuilt)] if rebuilt else []


def _absent_decorative_library(name: str, track_dir: Path, assets_root: Optional[Path]) -> bool:
    """True when the library names models it does not ship and leaving it out cannot remove required geometry."""
    lib_dir = assets_root / "library" / name if assets_root is not None else track_dir / name
    if not (lib_dir / "node.xml").is_file():
        lib_dir = track_dir / name  # track-local library folder (track_audit.py:L319-L322)
    if not (lib_dir / "node.xml").is_file():
        return False
    try:
        missing = _missing_models(ET.parse(lib_dir / "node.xml").getroot(), lib_dir)
    except ET.ParseError:
        return False
    return bool(missing) and (name in ABSENT_DECORATIVE_LIBRARIES or all(_is_ghost(el) for el in missing))


def prune_absent_props(track_dir: Path, assets_root: Optional[Path]) -> list[str]:
    """Drop decorative placements whose meshes do not exist from the work copy of scene.xml; returns warnings.

    Only `<library>` instances and `ghost` objects can be dropped. A missing road or solid mesh still fails the
    conversion, and the synthetic lap walk runs on whatever remains."""
    scene_path = track_dir / "scene.xml"
    if assets_root is None or not scene_path.is_file():
        return []
    tree = ET.parse(scene_path)
    root = tree.getroot()
    parents = {child: parent for parent in root.iter() for child in parent}
    dropped: dict[str, int] = {}
    empty_upstream = {g.get("name") for g in root.findall("lod/group") if not len(g)}

    def drop(el: ET.Element, label: str) -> None:
        parents[el].remove(el)
        dropped[label] = dropped.get(label, 0) + 1

    absent: dict[str, bool] = {}
    for el in list(root.iter("library")):
        name = el.get("name", "")
        if name not in absent:
            absent[name] = _absent_decorative_library(name, track_dir, assets_root)
        if absent[name]:
            drop(el, name)
    for el in _missing_models(root, track_dir):
        if el in parents and el.tag in ("static-object", "object") and _is_ghost(el):
            drop(el, el.get("model", ""))
    # a level-of-detail group left with no mesh takes the instances that point at it with it
    emptied = {g.get("name") for g in root.findall("lod/group") if not len(g)} - empty_upstream
    for el in list(root.iter()):
        if el in parents and el.get("lod_group") in emptied and not el.get("model"):
            drop(el, el.get("lod_group", ""))
    if not dropped:
        return []
    tree.write(scene_path, encoding="utf-8", xml_declaration=True)
    return [PROP_OMITTED_WARNING + ", ".join(f"{k} x{v}" for k, v in sorted(dropped.items()))]


# ----------------------------------------------------------------------------- music mapping


def load_music_ids(repo_root: Path) -> dict[str, str]:
    """Already-uploaded verified STK music (assets/audio/roblox_assets.json); add-ons never consume audio uploads."""
    doc = load_json(repo_root / "assets" / "audio" / "roblox_assets.json", {})
    out: dict[str, str] = {}
    for key, entry in (doc.get("music") or {}).items():
        if isinstance(entry, dict) and entry.get("moderationState") in (None, "Approved") and entry.get("assetId"):
            out[key.lower()] = key
    return out


def pick_music(requested: list[str], music_ids: dict[str, str]) -> str:
    """Map an add-on's `music` stems to a verified STK music id; "" when none matches."""
    for stem in requested:
        key = Path(stem).stem.lower()
        if key in music_ids:
            return music_ids[key]
    return ""


# ----------------------------------------------------------------------------- conversion


@dataclass
class ConversionResult:
    ok: bool
    addon_id: str
    kind: str = ""  # track | arena | soccer | kart
    error: str = ""
    warnings: list[str] = field(default_factory=list)
    metadata: dict[str, Any] = field(default_factory=dict)
    collision_chunks: list[dict[str, Any]] = field(default_factory=list)
    visuals: list[dict[str, Any]] = field(default_factory=list)  # placeholder parts (mesh ids filled at publish)
    textures: list[str] = field(default_factory=list)  # absolute paths of textures the visuals reference
    glbs: dict[str, str] = field(default_factory=dict)  # part name -> glb path
    # Sky-box faces that can be shown: face -> {"file": texture name, "baseId": reused Image id or ""}. A face whose
    # texture is neither bundled in the archive nor already uploaded (no license grant) is absent, and so is the box.
    sky_faces: dict[str, dict[str, str]] = field(default_factory=dict)
    icon_path: str = ""  # menu thumbnail inside the archive (track screenshot / kart icon-file), "" when none
    work_dir: str = ""
    modes: list[str] = field(default_factory=list)  # see arena_modes (arena / soccer) and egg_modes (track)


def arena_modes(kind: str, is_arena: bool, is_ctf: bool, is_soccer: bool) -> list[str]:
    """The arena modes an add-on map hosts. STK reads three independent track.xml flags (track.cpp:L572-L574) and
    filters each mode's track list by its own one: FFA / 3 Strikes by ``arena``, CTF by ``ctf``, Soccer by ``soccer``
    (server_lobby.cpp:L314-L358). A racing track or kart gets none."""
    if kind not in ("arena", "soccer"):
        return []
    wanted = (("battle", is_arena or kind == "arena"), ("ctf", is_ctf), ("soccer", is_soccer))
    return [mode for mode, on in wanted if on]


def egg_modes(kind: str, eggs: Optional[dict[str, list[Any]]]) -> list[str]:
    """``["egghunt"]`` for a racing track whose author placed at least one Easter egg. STK reads the map's
    ``easter_eggs.xml`` (track.cpp:L634-L650) and its Egg Hunt screen skips arenas and soccer fields even when they have
    one (easter_egg_screen.cpp:L232-L236)."""
    return ["egghunt"] if kind == "track" and eggs and any(eggs.values()) else []


def scrub_urls(value: Any) -> Any:
    """Recursively blank any string that looks like an off-site reference (Roblox policy, AGENTS.md)."""
    if isinstance(value, str):
        return "" if URL_RE.search(value) else value
    if isinstance(value, list):
        return [scrub_urls(v) for v in value]
    if isinstance(value, dict):
        return {k: scrub_urls(v) for k, v in value.items()}
    return value


def credit_line(addon: OnlineAddon) -> str:
    """Plain-text credit with no URL (Roblox policy): 'Name by Designer, LICENSE'."""
    text = f"{addon.name} by {addon.designer or 'unknown'}, {addon.license}"
    return "" if URL_RE.search(text) else text


def _xyz(p: Any) -> dict[str, float]:
    return {"x": p[0], "y": p[1], "z": p[2]}


MATERIAL_FLAG_FIELDS = (
    ("high_adhesion", "highTireAdhesion"),
    ("has_gravity", "hasGravity"),
    ("ignore", "ignore"),
    ("reset", "reset"),
    ("falling_effect", "fallingEffect"),
    ("surface", "surface"),
    ("below_surface", "belowSurface"),
    ("collision_detect", "collisionDetect"),
)


# Add-ons whose driving surfaces need grip past upstream's 31.8 degree limit (normal . up 0.85, kart.cpp:L2940), with the
# new lowest normal . up that keeps full grip (docs/divergences.md). gogi-kavaro: 34 degree side ramps, and a rounded
# ramp whose sides curve from 30 to 66 degrees, which threw karts off sideways. 0.64 is 50 degrees; walls stay walls.
ADDON_SLOPE_GRIP_MIN_DOT = {"gogi-kavaro": 0.64}


def apply_slope_grip(
    addon_id: str, chunks: Sequence[dict[str, Any]], materials: dict[str, dict[str, Any]]
) -> dict[str, dict[str, Any]]:
    """`materials` with `slopeGripMinDot` on every collision material of an add-on listed above."""
    min_dot = ADDON_SLOPE_GRIP_MIN_DOT.get(addon_id)
    if min_dot is None:
        return materials
    for chunk in chunks:
        key = str(chunk.get("material", "")).lower()
        if key:
            materials.setdefault(key, {})["slopeGripMinDot"] = min_dot
    return materials


# Add-ons whose collision is exported as flat convex prisms (collision_prisms.py), because Roblox's convex
# decomposition of whole chunks fills their hollows: it stood up to 2 m into pipe-arena's tubes, sealed the mouth of
# gogi-kavaro's tube ramp and put a 1.4 m invisible hump at the top of its centre ramp. Each entry says which chunks,
# given the material's name and its flags.
# The road and everything it is built into: the start platform's rocks stood 0.7 above the road under the same hulls.
# Keys are lower case: `split_curved_collision` compares `chunk["material"].lower()`. The rock entry was spelled
# `stktex_generic_rockA.png` and so never matched, which left the rock as whole chunks (below).
VALLEY_PRISM_MATERIALS = frozenset(
    {"stk_road_dirt.jpg", "stktex_generic_rocka.png", "stktex_generic_earth_a.png", "racetrack_grass.jpg"}
)
ADDON_PRISM_COLLISION: dict[str, Callable[[str, dict[str, Any]], bool]] = {
    "pipe-arena": lambda key, flags: bool(flags.get("hasGravity")),
    # Path 2's honeycomb tube (`marsroad_blue`, has-gravity): whole-chunk hulls of its U-shaped floor and curved walls
    # filled the tube from the entrance on, so the kart stopped dead at (65, 0, -1) (docs/divergences.md, 2026-12-19).
    # Path 4's `marsroad_green` road had the same raised-rim steps: the kart stopped at (-8, 1.1, -134) on republished data.
    # The blue/cyan boxes in front of it (`blumachiaro`, `blue`, `cyan`) are drive-off ramps: their hulls' 1.5 m end walls
    # held the kart on the edge at (-4.3, 2.6, -94.3).
    "four-paths": lambda key, flags: (
        bool(flags.get("hasGravity")) or key in ("marsroad_green.jpg", "blumachiaro.png", "blue.png", "cyan.png")
    ),
    # The dirt road is a shallow trough (centre 5.34, outer edges 6.35): whole-chunk hulls bridged the rims and stood
    # 0.3 to 1.0 above the surface, so a kart stopped dead at (59, 6, 139) and bumped along the rest of the road.
    "valley": lambda key, flags: key in VALLEY_PRISM_MATERIALS,
    # Only its zipper slabs: whole-chunk collision left their 3 to 5 cm end faces exposed to the wheel rays
    # (ADDON_PRISM_DROP_ZIPPER_CAPS). The road keeps whole chunks except where the corridor rule splits them.
    "spell-lab": lambda key, flags: _is_spell_lab_band(key, flags),
    # Everything but the boundary walls and round props: finely tessellated, 12,800 prisms between them, and no ramps.
    "gogi-kavaro": lambda key, flags: key not in ("untextured", "material_002.png"),
    # The boundary wall and its cap: long bent sheets whose convex pieces bulged over the edge of the road and left
    # notches that caught bumpers. STK collides with the flat triangles themselves.
    "baseball-field": lambda key, flags: key in ("walls.png", "wall_2.png", "yellow_2.png"),
    # Road, ramp, gantry and glass-tunnel sheets. The hull of one gantry chunk (pillars under a beam) walled off the
    # foot of the ramp out of the water, 0.25 to 0.85 studs above the floor. Natural terrain keeps whole chunks.
    "marine-remains": lambda key, flags: (
        key in ("sign_backside.jpg", "stk_glasspanel_a.png", "stktex_generic_tilesa.png", "stktex_generic_tilesb.png")
    ),
    # Invisible curved wall / reset sheets: whole-chunk convex hulls bridged corners and trapped karts in the right lane.
    "the-valley-of-liquorice": lambda key, flags: (
        key in ("texture_solid_black_invisible.png", "texture_solid_black_invisible_reset.png")
    ),
    # Concave crystal arch, rock arch, and invisible helper planes: convex hulls sealed the arch mouth and snagged karts.
    "stukroche-bay": lambda key, flags: (
        key in ("stk_generic_pinkcrystal_a.png", "transparence.png", "stktex_generic_rocka.png")
    ),
    # The ribbon-cable roads (bent bands that dive under the board and come back) and the board itself: whole-chunk
    # hulls of a ribbon chunk stood 0.3 to 4 m above its surface at the board junctions, under the board and at the
    # exit before the finish (docs/divergences.md, 2026-12-21). STK collides with the triangles.
    "circuit-board": lambda key, flags: bool(flags.get("hasGravity")),
    # The wooden tube (quads 279-314: `WoodB` inner skin, `WoodC` shell) and the rock tunnel (quads 44-66): whole-chunk
    # hulls filled both by up to 8 studs. The corridor rule spends its 1,500-prism budget on the flat runway before it
    # reaches them. The runway is listed too: its hulls stood up to 0.55 studs proud inside the rock tunnel.
    "autumn-road-2": lambda key, flags: (
        key
        in (
            "stktex_generic_woodb.png",
            "stktex_generic_woodc.png",
            "stk_karstrock_a.png",
            "dark-wall-wood.png",
            "stk_generic_runway_a.png",
            "stkflag_jumpramp_a.png",
        )
    ),
    # Ceiling, beams and pillars in one mesh. One hull per chunk would fill the space under the beams (60 % of the floor
    # proud in that worst-case model). Studio's decomposition does not, with or without this entry: it is a safeguard,
    # so the floor never depends on how the decomposition splits the beams (docs/divergences.md, 2026-12-22).
    "parkade": lambda key, flags: key == "concrete.png",
    # The barn (its walls' hull filled it and sealed the doorway, around a start position) and the hilly grass floor,
    # whose chunk hulls stood up to 3.9 m over the ground, around another start and several items.
    "the-plains": lambda key, flags: key in ("grass.png", "wood_planks1.jpg", "untextured", "roof.png"),
    # An arena with no route data (track_emit.NO_ROUTE_CELL_STUDS): its wall chunks used to trip the corridor rule into
    # exact prisms, and the fine cells no longer do, so they are listed to stay exact.
    "marcel-s-fun-house": lambda key, flags: key == "walls.png",
    # Banked and twisted road patches and the 2-3 triangle deck skirts: one hull took in the faces on both sides of a
    # deck and stood 1.1 m over it where the green-striped ramp meets it (bots piled up there), and 0.8 m over the blue
    # floor where it meets the grey grid. The A-frame legs, an invisible wall and the arrow signs bridged the same lanes.
    "old-xr591": lambda key, flags: (
        key.startswith(("marsroad_", "laser_bridge_"))
        or key in ("metal_ground.jpg", "marscity_green2.jpg", "transparence.png", "arrows.png")
    ),
}
# Road materials modelled as solid slabs: their underside faces and the end caps at segment joints are left out of the
# prisms, so only the tops and sides collide (autumn-road-2's runway is 2,070 chunks of them).
ADDON_PRISM_ROAD_SLABS: dict[str, frozenset[str]] = {"autumn-road-2": frozenset({"stk_generic_runway_a.png"})}
ROAD_SLAB_MAX_CAP_HEIGHT = 3.0
# four-paths' `blue`, `blumachiaro` and `cyan` meshes are closed, tilted boxes. The kart drives over the top of the first
# and then INSIDE the others (path 4's road runs through the blue one, y 0.5 inside a box spanning y -13..8). STK's
# collision never stops a kart from inside there (the road is drivable in STK), while Roblox's solid prisms wall it in at
# the first side face. Only the faces that point up (normal y above this) are kept: the drive-over tops and nothing else.
ADDON_UP_FACING_ONLY: dict[str, frozenset[str]] = {
    "four-paths": frozenset({"blue.png", "blumachiaro.png", "cyan.png"}),
}
UP_FACING_MIN_NORMAL_Y = 0.35


def keep_up_facing_triangles(chunk: dict[str, Any], min_y: float = UP_FACING_MIN_NORMAL_Y) -> Optional[dict[str, Any]]:
    """`chunk` reduced to the triangles whose unit normal has y above `min_y` (by default those facing up; None when
    none do). Vertices are kept as they are."""
    verts, tris = chunk["verts"], chunk["tris"]
    kept: list[int] = []
    for k in range(0, len(tris), 3):
        a, b, c = (tuple(verts[3 * (i - 1) : 3 * i]) for i in tris[k : k + 3])
        ux, uy, uz = b[0] - a[0], b[1] - a[1], b[2] - a[2]
        vx, vy, vz = c[0] - a[0], c[1] - a[1], c[2] - a[2]
        nx, ny, nz = uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx
        length = math.sqrt(nx * nx + ny * ny + nz * nz)
        if length > 1e-9 and ny / length > min_y:
            kept.extend(tris[k : k + 3])
    if not kept:
        return None
    used = sorted(set(kept))
    remap = {old: new for new, old in enumerate(used, start=1)}
    return {
        **chunk,
        "verts": [x for old in used for x in verts[3 * (old - 1) : 3 * old]],
        "tris": [remap[i] for i in kept],
    }


# four-paths' path 4 road has a 4 x 1.6 m hole in it at (-9, 1.1, -134.7), exactly on its driveline (quad 207 is at
# (-6.8, 1.28, -134.7)). A slow or rescued kart dropped into it and wedged across its edges for good. The hole is a mesh
# defect on the racing line, so its collision is filled flush with the road (the visual mesh keeps the hole). Boxes in STK
# metres: x0, x1, z0, z1 (the hole with 0.4 m of margin); the height is fitted to the road around it.
# Add-ons whose shortcut jump crosses a pit floored with a reset material: OpenKart's mid-air EdgeRescue (a documented
# divergence, docs/divergences.md) must wait for the kart to touch it, as STK does (kart.cpp:L1696-L1713: a rescue needs
# no floor at all below the kart, or a reset material under the wheels). mesa-canyon's orange-ledge jump (24 m gap over
# `stk_generic_rock_b.png` / `transparence2.png` reset floors, 25 m under the ledge).
ADDON_EDGE_RESCUE_DEFERS_TO_RESET = frozenset({"mesa-canyon"})

# Add-ons whose rescue lands on a point with no run-up to the next jump: native moves the kart back one graph node on
# every rescue (track_sector.cpp:L144-L159, "less likely to fall in a rescue loop"); OpenKart rescued to the last driveline
# point itself, so a kart that fell off color-road's slanted zipper brick came back 1.3 m from the lip at standstill
# (needs ~13.6 m/s to clear it) and fell again. Opt-in per add-on until the other tracks are play-tested.
ADDON_RESCUE_STEPS_BACK = frozenset({"color-road"})

# Add-ons whose start slot 0 sits off the driveline centre by more than the road can take once the server adds its own
# +-2.4 m columns (GreyboxKartServer.gridOffsetPos, modeGridPos): slot 0 is moved onto the centre line. nasty-void's
# 4-per-row grid puts slot 0 2.25 m to the left, so the outer column stood 4.65 m from the centre of an 8 m road.
ADDON_CENTRE_START_GRID = frozenset({"nasty-void"})


def centre_start_slots(report: dict[str, Any], root: Path) -> None:
    """Move start slot 0 onto the driveline centre line; slots 1.. (the dummy kart) are STK's own.

    ported from src/graph/drive_graph.cpp:L422-L424 (STK 1.5 rev 18627): slot 0 is at x_pos = -0.5*(karts_per_row-0.5)*sidewards + sidewards*0.5,
    measured along the start quad's horizontal line (drive_graph.cpp:L448)."""
    from .track_emit import _parse_quads

    quads = _parse_quads(root / "quads.xml")
    default_start = ET.parse(root / "scene.xml").getroot().find("default-start")
    per_row = int(default_start.attrib.get("karts-per-row", "2")) if default_start is not None else 2
    sidewards = float(default_start.attrib.get("sidewards-distance", "3.0")) if default_start is not None else 3.0
    x_pos = (-0.5 * (per_row - 0.5) * abs(sidewards) + abs(sidewards) * 0.5) * (-1.0 if sidewards < 0 else 1.0)
    start = report["startTransforms"][0]
    quad = quads[start["quadIndex"]]
    line = [quad[2][k] - quad[3][k] for k in range(3)]
    length = math.sqrt(sum(v * v for v in line)) or 1.0
    for k in (0, 2):
        start["posStk"][k] = round(start["posStk"][k] - line[k] / length * x_pos, 4)


ADDON_HOLE_PATCHES: dict[str, list[dict[str, Any]]] = {
    "four-paths": [{"material": "marsroad_green.jpg", "x": (-11.6, -5.4), "z": (-136.4, -133.2)}],
}
HOLE_PATCH_THICKNESS_M = 0.12


def hole_patch_chunks(
    addon_id: str, chunks: Sequence[dict[str, Any]]
) -> list[dict[str, Any]]:
    """One thin slab per `ADDON_HOLE_PATCHES` entry, tilted to the plane through the road surface around the hole."""
    specs = ADDON_HOLE_PATCHES.get(addon_id)
    if not specs:
        return []
    from .track_emit import sanitize_tex_stem

    probe = surface_probe(chunks)
    out: list[dict[str, Any]] = []
    for spec in specs:
        x0, x1 = spec["x"]
        z0, z1 = spec["z"]
        # Fit y = a + b x + c z through the road found on a ring just outside the box (least squares, 3 unknowns).
        pts: list[tuple[float, float, float]] = []
        ring = 12
        for i in range(ring + 1):
            fx, fz = x0 + (x1 - x0) * i / ring, z0 + (z1 - z0) * i / ring
            for x, z in ((fx, z0 - 0.5), (fx, z1 + 0.5), (x0 - 0.5, fz), (x1 + 0.5, fz)):
                y = probe(x, 6.0, z)
                if y is not None and y > -5.0:
                    pts.append((x, z, y))
        if len(pts) < 6:
            continue
        n = len(pts)
        sx, sz, sy = (sum(p[k] for p in pts) for k in range(3))
        sxx, szz = sum(p[0] * p[0] for p in pts), sum(p[1] * p[1] for p in pts)
        sxz = sum(p[0] * p[1] for p in pts)
        sxy, szy = sum(p[0] * p[2] for p in pts), sum(p[1] * p[2] for p in pts)
        # normal equations for [a, b, c]
        m = [[n, sx, sz, sy], [sx, sxx, sxz, sxy], [sz, sxz, szz, szy]]
        for col in range(3):
            piv = max(range(col, 3), key=lambda r: abs(m[r][col]))
            m[col], m[piv] = m[piv], m[col]
            for r in range(3):
                if r != col and abs(m[col][col]) > 1e-12:
                    f = m[r][col] / m[col][col]
                    m[r] = [m[r][k] - f * m[col][k] for k in range(4)]
        a_, b_, c_ = (m[k][3] / m[k][k] for k in range(3))

        def top(x: float, z: float) -> float:
            return a_ + b_ * x + c_ * z

        corners = [(x0, z0), (x1, z0), (x1, z1), (x0, z1)]
        cx, cz = (x0 + x1) / 2.0, (z0 + z1) / 2.0
        cy = top(cx, cz)
        verts: list[float] = []
        for depth in (0.0, HOLE_PATCH_THICKNESS_M):  # top ring then bottom ring (Roblox space: z flipped)
            for x, z in corners:
                verts += [round(x - cx, 4), round(top(x, z) - depth - cy, 4), round(-(z - cz), 4)]
        quads = [(4, 7, 6, 5), (0, 1, 2, 3), (0, 4, 5, 1), (1, 5, 6, 2), (2, 6, 7, 3), (3, 7, 4, 0)]
        tris: list[int] = []
        for q in quads:
            tris += [q[0] + 1, q[1] + 1, q[2] + 1, q[0] + 1, q[2] + 1, q[3] + 1]
        out.append(
            {
                "material": spec["material"],
                "materialStem": sanitize_tex_stem(spec["material"]),
                "center": [round(cx, 4), round(cy, 4), round(-cz, 4)],
                "verts": verts,
                "tris": tris,
            }
        )
    return out


# Models whose sheets are wound either way, so prism depth goes downwards rather than against the winding.
# valley: its earth strip is partly wound face-down, so its prisms were extruded 0.1 UP and stood over the
# `zipper_jungle.png` pads, which lie 2 cm above the earth (4 of 6 pads never fired).
ADDON_PRISM_EXTRUDE_DOWN = frozenset({"gogi-kavaro", "valley"})
# Boundary walls whose prisms face the inside of the ring they form (collision_prisms.convex_prisms `inward`).
ADDON_PRISM_FACE_INWARD = frozenset({"baseball-field"})
# Add-ons whose drivable materials (`has-gravity`) are solid slabs with an end cap at every segment joint. The prism of
# an upright patch there is this thin (studs, collision_prisms.convex_prisms `upright_depth`) instead of 0.12: spell-lab's
# climb to the top loop has 324 of them, each an invisible ridge up to 0.15 high across the lane that a wheel ray hits
# face on.
# color-road: the slope after the lap line (24 deg descent) is split into corridor prisms whose 12 cm end caps stood 3-6 cm
# above the road with a flat top (kart.cpp:L1632-L1638 aligns has-gravity karts to the wheel normals).
ADDON_PRISM_ROAD_UPRIGHT_DEPTH = {"spell-lab": 0.02, "color-road": 0.02, "circuit-board": 0.02}
# Add-ons whose corridor-split retaining walls / cliffs sit directly beneath sloped ramps (non-hasGravity):
# foggy-bridge's bottom-loop shortcut jump lip (`stk_generic_rock_b.png` ColChunk_2897) is a cliff face wound
# inward (-Z), so a 0.12-stud prism poked 6.4 cm proud through the 29-degree checkered zipper ramp.
ADDON_PRISM_UPRIGHT_DEPTH: dict[str, float] = {"foggy-bridge": 0.02, "autumn-road-2": 0.02, "old-xr591": 0.02}
# Zipper slabs sit 3 to 5 cm above the road at both ends. Their end faces (those facing along the road, up to this tall,
# studs) are dropped from the prisms, so a wheel ray meets only the top surfaces: it got a horizontal normal, 44 to 84
# degrees off, at every band of spell-lab's climb. The slab sides, across the road, stay.
ADDON_PRISM_DROP_ZIPPER_CAPS = {"spell-lab": 3.0}
# The checkered strips that line spell-lab's zipper bands are slabs of their own, 9 cm above the road at their leading
# edge: a wheel ray that clips their 0.5 m end face gets a horizontal normal (77.7 degrees off at x -11, z 260.9).
SPELL_LAB_BAND_STRIP_MATERIALS = ("yellowcheckboard",)


def _is_spell_lab_band(key: str, flags: dict[str, Any]) -> bool:
    """A spell-lab zipper slab or the checkered strip beside it."""
    return bool(flags.get("isZipper")) or any(part in key for part in SPELL_LAB_BAND_STRIP_MATERIALS)
# Road chunks (`has-gravity`) inside these world bounds (x0, x1, z0, z1; z is the Roblox sign) also become exact prisms:
# whole-chunk hulls on spell-lab's climb to the top loop gave wheel rays flat normals 25 to 41 degrees off the slope.
ADDON_PRISM_ROAD_REGIONS = {
    "spell-lab": (-30.0, 15.0, 10.0, 305.0),
    # nasty-void's banked U-turn (STK x -175..-125, z -222..-155): its 17-20 m asphalt chunks' convex hulls stood up to
    # 2.1 m over the banked road (docs/divergences.md, 2026-12-21). Only the turn: the whole road would be 37,000 prisms.
    "nasty-void": (-175.0, -125.0, 155.0, 222.0),
}
# The same for named materials, road or not: chunks of them centred inside the bounds (x0, x1, z0, z1) become prisms.
# the-island's upper-left sandy turn (quads 14-24): one curb-wall chunk held pieces of the bent wall, and its hull stood
# 0.70 m over the sand in mid-turn (another 0.39 m at the exit). Only the turn: a whole-track split adds 5,800 parts.
ADDON_PRISM_MATERIAL_REGIONS: dict[str, tuple[frozenset[str], tuple[float, float, float, float]]] = {
    "the-island": (frozenset({"road_sand_side.jpg"}), (-235.0, -140.0, -105.0, -10.0)),
}
ROAD_CAP_MIN_ALONG = 0.6  # a cap faces along the road, a slab side across it
ROAD_CAP_MAX_DRIVELINE_DISTANCE = 20.0


def road_cap_filter(
    driveline_centers: Sequence[dict[str, Any]], max_height: float
) -> Optional[Callable[[tuple, tuple, float], bool]]:
    """Predicate for `convex_prisms(is_slab_cap=...)`: an upright patch at most `max_height` tall near the driveline
    whose normal runs along the road, not across it where it is the slab's side."""
    pts = [(float(p["x"]), -float(p["z"])) for p in driveline_centers]
    if len(pts) < 2:
        return None
    heading: list[tuple[float, float]] = []
    for i, (x, z) in enumerate(pts):
        nx, nz = pts[(i + 1) % len(pts)]
        dx, dz = nx - x, nz - z
        length = math.hypot(dx, dz)
        heading.append((dx / length, dz / length) if length > 1e-6 else (0.0, 0.0))

    def is_cap(normal: tuple, centre: tuple, height: float) -> bool:
        if height > max_height:
            return False
        best, at = ROAD_CAP_MAX_DRIVELINE_DISTANCE**2, None
        for (x, z), h in zip(pts, heading):
            d = (x - centre[0]) ** 2 + (z - centre[2]) ** 2
            if d < best:
                best, at = d, h
        if at is None:
            return False
        flat = math.hypot(normal[0], normal[2])
        return flat > 1e-6 and abs(normal[0] * at[0] + normal[2] * at[1]) / flat >= ROAD_CAP_MIN_ALONG

    return is_cap

# Ramp materials whose low end stands above the ground and gets an apron down to it (collision_prisms.ground_aprons).
ADDON_GROUND_APRONS = {"gogi-kavaro": frozenset(f"material_{n}.png" for n in ("008", "009", "010", "011", "012", "013"))}


def _chunk_world_bounds(chunk: dict[str, Any]) -> Optional[tuple[float, float, float, float, float, float]]:
    verts = chunk.get("verts")
    center = chunk.get("center")
    if not verts or not center or len(verts) < 9:
        return None
    cx, cy, cz = float(center[0]), float(center[1]), float(center[2])
    xs = [cx + float(verts[i]) for i in range(0, len(verts), 3)]
    ys = [cy + float(verts[i + 1]) for i in range(0, len(verts), 3)]
    zs = [cz + float(verts[i + 2]) for i in range(0, len(verts), 3)]
    return (min(xs), max(xs), min(ys), max(ys), min(zs), max(zs))


def _chunk_chords_intrude_corridor(
    chunk: dict[str, Any],
    corridor_pts: Sequence[tuple[float, float, float]],
    half_width: float = 6.5,
) -> bool:
    """True if a chunk's vertex AABB overlaps a driveline corridor and has a chord spanning across a quad center
    above road surface (`qy + 0.3 .. qy + 2.4`), e.g. shrooms-mine tunnel entrance chunk[2269]."""
    bounds = _chunk_world_bounds(chunk)
    if bounds is None:
        return False
    x0, x1, y0, y1, z0, z1 = bounds
    # Quick skip for thin horizontal road/floor sheets or tiny chunks.
    if (y1 - y0) < 0.35 or len(chunk.get("tris", ())) < 12:
        return False
    verts = chunk["verts"]
    center = chunk["center"]
    cx, cy, cz = float(center[0]), float(center[1]), float(center[2])
    n_verts = len(verts) // 3
    if n_verts < 4:
        return False
    hw2 = half_width * half_width
    for qx, qy, qz in corridor_pts:
        if x1 < qx - half_width or x0 > qx + half_width or z1 < qz - half_width or z0 > qz + half_width:
            continue
        if y1 < qy + 0.35 or y0 > qy + 2.6:
            continue
        # Check whether chunk has vertices on opposite horizontal sides of the corridor point whose midpoint
        # sits above the road surface inside kart height — a sure sign of a hull-bridging wall/abutment chunk.
        has_lo = False
        has_hi = False
        for i in range(0, len(verts), 3):
            vx = cx + float(verts[i])
            vy = cy + float(verts[i + 1])
            vz = cz + float(verts[i + 2])
            dx, dz = vx - qx, vz - qz
            if dx * dx + dz * dz <= (half_width + 8.0) ** 2 and vy >= qy + 0.35:
                if dx < -1.0 or dz < -1.0:
                    has_lo = True
                if dx > 1.0 or dz > 1.0:
                    has_hi = True
                if has_lo and has_hi:
                    # Verify at least one pair of vertices straddles the corridor cleanly inside [qy+0.3, qy+2.6].
                    min_h = qy + 0.3
                    max_h = qy + 2.6
                    all_pts = [
                        (cx + float(verts[k * 3]), cy + float(verts[k * 3 + 1]), cz + float(verts[k * 3 + 2]))
                        for k in range(n_verts)
                    ]
                    step = max(1, n_verts // 24)
                    pts = all_pts[::step]
                    for a_i in range(len(pts)):
                        ax, ay, az = pts[a_i]
                        for b_i in range(a_i + 1, len(pts)):
                            bx, by, bz = pts[b_i]
                            # Project q onto segment a->b in XZ.
                            sx, sz = bx - ax, bz - az
                            sl2 = sx * sx + sz * sz
                            if sl2 < 9.0:
                                continue
                            t = ((qx - ax) * sx + (qz - az) * sz) / sl2
                            if 0.05 < t < 0.95:
                                mx = ax + sx * t
                                my = ay + (by - ay) * t
                                mz = az + sz * t
                                if (mx - qx) ** 2 + (mz - qz) ** 2 <= hw2 and min_h <= my <= max_h:
                                    # Require genuine concavity: chord midpoint must sit >= 0.9 m away from every
                                    # real vertex of the chunk (avoids wasting the prism budget on flat walls).
                                    min_vdist_sq = min(
                                        (mx - vx) ** 2 + (my - vy) ** 2 + (mz - vz) ** 2 for vx, vy, vz in all_pts
                                    )
                                    if min_vdist_sq >= 0.9 * 0.9:
                                        return True
                    break
    return False


# Extra prisms the universal "hull bridges the driveline corridor" rule may add per add-on (it stops at the cap, so
# chunks later in the list keep their whole hulls). quiet-breeze needs more: its icy left bend at (-33, -20, 221) kept a
# whole snow-bank hull (x -47..-29, z 214..227, 5.9 m tall) over the outer 3 m of the road, and the autopilot wedged on
# it (docs/divergences.md, 2026-12-19).
MAX_CORRIDOR_PRISMS = 1500
ADDON_MAX_CORRIDOR_PRISMS: dict[str, int] = {"quiet-breeze": 8000, "foggy-bridge": 2500}


def split_curved_collision(
    addon_id: str,
    chunks: list[dict[str, Any]],
    materials: dict[str, dict[str, Any]],
    driveline_centers: Sequence[dict[str, Any]] = (),
    driveline_branches: Sequence[dict[str, Any]] = (),
) -> list[dict[str, Any]]:
    """`chunks`, with the chosen ones of a listed add-on replaced by their prisms, plus its ramp aprons.

    Also universally prism-splits any non-road solid chunk whose convex hull bridges across a driveline corridor
    (e.g. `shrooms-mine` tunnel entrance chunk[2269] and exit chunk[3004])."""
    from .collision_prisms import convex_prisms, ground_aprons, ramp_fills

    wanted = ADDON_PRISM_COLLISION.get(addon_id)
    inward: Optional[tuple[float, float]] = None
    if wanted is not None and addon_id in ADDON_PRISM_FACE_INWARD:
        ring = [c["center"] for c in chunks if wanted(str(c.get("material", "")).lower(), {})]
        if ring:  # middle of the ring's bounds
            inward = tuple((min(c[i] for c in ring) + max(c[i] for c in ring)) / 2 for i in (0, 2))
    corridor_pts = [
        (float(p["x"]), float(p.get("y", 0.0)), -float(p["z"])) for p in driveline_centers
    ]
    for branch in driveline_branches:
        for p in branch.get("points", ()):
            corridor_pts.append((float(p["x"]), float(p.get("y", 0.0)), -float(p["z"])))
    zipper_height = ADDON_PRISM_DROP_ZIPPER_CAPS.get(addon_id)
    zipper_caps = road_cap_filter(driveline_centers, zipper_height) if zipper_height is not None else None
    slabs = ADDON_PRISM_ROAD_SLABS.get(addon_id, frozenset())
    slab_caps = road_cap_filter(driveline_centers, ROAD_SLAB_MAX_CAP_HEIGHT) if slabs else None
    out: list[dict[str, Any]] = []
    extra_prisms = 0
    max_extra_corridor_prisms = ADDON_MAX_CORRIDOR_PRISMS.get(addon_id, MAX_CORRIDOR_PRISMS)
    up_only = ADDON_UP_FACING_ONLY.get(addon_id, frozenset())
    for chunk in chunks:
        key = str(chunk.get("material", "")).lower()
        if key in up_only:
            reduced = keep_up_facing_triangles(chunk)
            if reduced is None:
                continue
            chunk = reduced
        if key in slabs:
            reduced = keep_up_facing_triangles(chunk, -UP_FACING_MIN_NORMAL_Y)  # everything but the underside
            if reduced is None:
                continue
            chunk = reduced
        mat_info = materials.get(key, {})
        listed_match = wanted is not None and wanted(key, mat_info)
        region = ADDON_PRISM_ROAD_REGIONS.get(addon_id)
        if region is not None and mat_info.get("hasGravity") and not listed_match:
            cx, _, cz = (float(c) for c in chunk["center"])
            listed_match = region[0] <= cx <= region[1] and region[2] <= cz <= region[3]
        named = ADDON_PRISM_MATERIAL_REGIONS.get(addon_id)
        if named is not None and key in named[0] and not listed_match:
            cx, _, cz = (float(c) for c in chunk["center"])
            x0, x1, z0, z1 = named[1]
            listed_match = x0 <= cx <= x1 and z0 <= cz <= z1
        corridor_match = (
            not listed_match
            and bool(corridor_pts)
            and extra_prisms < max_extra_corridor_prisms
            and not chunk.get("isRoad")
            and _chunk_chords_intrude_corridor(chunk, corridor_pts)
        )
        upright = ADDON_PRISM_UPRIGHT_DEPTH.get(addon_id) or (
            ADDON_PRISM_ROAD_UPRIGHT_DEPTH.get(addon_id) if mat_info.get("hasGravity") else None
        )
        drop_caps = zipper_caps if _is_spell_lab_band(key, mat_info) else slab_caps if key in slabs else None
        if listed_match:
            out.extend(convex_prisms(chunk, addon_id in ADDON_PRISM_EXTRUDE_DOWN, inward, upright, drop_caps))
        elif corridor_match:
            prisms = convex_prisms(chunk, addon_id in ADDON_PRISM_EXTRUDE_DOWN, None, upright, drop_caps)
            extra_prisms += max(0, len(prisms) - 1)
            out.extend(prisms)
        else:
            out.append(chunk)
    if addon_id in ADDON_GROUND_APRONS:
        out.extend(ground_aprons(chunks, ADDON_GROUND_APRONS[addon_id]))
        out.extend(ramp_fills(chunks, ADDON_GROUND_APRONS[addon_id]))
    return out


def materials_json(chunks: Sequence[dict[str, Any]], mats: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """Gameplay materials (zipper, slowdown, reset ...) of every collision chunk, as the `<Id>Data.materials` table.

    Mirrors track_pipeline's Lua emission field-for-field so SurfaceMaterials.register treats an add-on exactly like a
    built-in track (the kart solver triggers zippers from this table: KartSolver zipper branch)."""
    out: dict[str, dict[str, Any]] = {}
    for chunk in chunks:
        key = str(chunk.get("material", "")).lower()
        if not key or key in out:
            continue
        m = mats.get(key)
        if m is None:
            continue
        fields: dict[str, Any] = {}
        if m.max_speed_fraction != 1.0:
            fields["maxSpeedFraction"] = m.max_speed_fraction
        if m.slowdown_time != 1.0:
            fields["slowdownTime"] = m.slowdown_time
        for attr, name in MATERIAL_FLAG_FIELDS:
            if getattr(m, attr):
                fields[name] = True
        if m.is_zipper:
            fields.update(
                isZipper=True,
                zipperDuration=m.zipper_duration,
                zipperMaxSpeedIncrease=m.zipper_max_speed_increase,
                zipperFadeOutTime=m.zipper_fade_out_time,
                zipperSpeedGain=m.zipper_speed_gain,
                zipperEngineForce=m.zipper_engine_force,
                zipperMinSpeed=m.zipper_min_speed,
            )
        if m.collision_reaction != "normal":
            fields["collisionReaction"] = m.collision_reaction
        if m.friction != 1.0:
            fields["friction"] = m.friction
        if fields:
            out[key] = fields
    return out


def parse_animated_textures(scene_root: ET.Element) -> dict[str, Any]:
    """scene.xml `<animated-texture name dx dy>` (STK: UV units per second) -> {"track": {tex: (dx, dy)}, "objects":
    {object id: {tex: (dx, dy)}}}. Object ids follow track_scene.track_object_id (id attribute or `object_<n>`)."""
    from .track_scene import track_object_id

    def read(parent: ET.Element) -> dict[str, tuple[float, float]]:
        found: dict[str, tuple[float, float]] = {}
        for el in parent.findall("animated-texture"):
            name = (el.get("name") or "").strip().lower()
            try:
                du, dv = float(el.get("dx") or 0.0), float(el.get("dy") or 0.0)
            except ValueError:
                continue
            if name and (du != 0.0 or dv != 0.0):
                found[name] = (du, dv)
        return found

    track: dict[str, tuple[float, float]] = {}
    for el in scene_root.findall("track"):
        track.update(read(el))
    objects: dict[str, dict[str, tuple[float, float]]] = {}
    for index, el in enumerate(scene_root.findall("object")):
        scroll = read(el)
        if scroll:
            objects[track_object_id(el, index)] = scroll
    return {"track": track, "objects": objects}


def _driveline_point(p: dict[str, Any]) -> dict[str, float]:
    """A driveline quad centre, keeping its `<height-testing>` window when quads.xml sets one (the AI reads it)."""
    return {k: p[k] for k in ("x", "y", "z", "heightMin", "heightMax") if k in p}


def _subdivide_segment_steps(a: dict[str, float], b: dict[str, float], max_len_m: float = 14.0) -> int:
    dx, dy, dz = b["x"] - a["x"], b["y"] - a["y"], b["z"] - a["z"]
    dist = math.sqrt(dx * dx + dy * dy + dz * dz)
    if dist > max_len_m:
        return max(2, math.ceil(dist / 10.0))
    return 1


def subdivide_long_driveline_quads(
    main_pts: list[dict[str, float]],
    main_normals: list[dict[str, float]],
    branches: list[dict[str, Any]],
    max_len_m: float = 14.0,
) -> tuple[list[dict[str, float]], list[dict[str, float]], list[dict[str, Any]]]:
    """Subdivide overly long driveline segments (e.g. yenbas's 170 m post-Turn-1 quad) so AI lookahead stays accurate.

    Remaps every branch's 0-based ``fromQuad`` / ``toQuad`` indices to the subdivided main loop.
    """
    n = len(main_pts)
    if n < 2:
        return main_pts, main_normals, branches

    def _lerp_norm(a: dict[str, float], b: dict[str, float], t: float) -> dict[str, float]:
        nx = a["x"] + (b["x"] - a["x"]) * t
        ny = a["y"] + (b["y"] - a["y"]) * t
        nz = a["z"] + (b["z"] - a["z"]) * t
        ln = math.sqrt(nx * nx + ny * ny + nz * nz)
        if ln > 1e-6:
            return {"x": round(nx / ln, 5), "y": round(ny / ln, 5), "z": round(nz / ln, 5)}
        return {"x": 0.0, "y": 1.0, "z": 0.0}

    new_pts: list[dict[str, float]] = []
    new_norms: list[dict[str, float]] = []
    old_to_new: list[int] = [0] * n
    has_norms = len(main_normals) == n
    for i in range(n):
        old_to_new[i] = len(new_pts)
        a = main_pts[i]
        b = main_pts[(i + 1) % n]
        na = main_normals[i] if has_norms else {"x": 0.0, "y": 1.0, "z": 0.0}
        nb = main_normals[(i + 1) % n] if has_norms else {"x": 0.0, "y": 1.0, "z": 0.0}
        new_pts.append(a)
        if has_norms:
            new_norms.append(na)
        dx, dy, dz = b["x"] - a["x"], b["y"] - a["y"], b["z"] - a["z"]
        steps = _subdivide_segment_steps(a, b, max_len_m)
        if steps > 1:
            for k in range(1, steps):
                t = k / steps
                new_pts.append(
                    {
                        "x": round(a["x"] + dx * t, 4),
                        "y": round(a["y"] + dy * t, 4),
                        "z": round(a["z"] + dz * t, 4),
                    }
                )
                if has_norms:
                    new_norms.append(_lerp_norm(na, nb, t))

    new_branches: list[dict[str, Any]] = []
    for br in branches:
        bpts: list[dict[str, float]] = br["points"]
        bnorms: list[dict[str, float]] = br.get("normals", [])
        b_has_n = len(bnorms) == len(bpts)
        sb_pts: list[dict[str, float]] = []
        sb_norms: list[dict[str, float]] = []
        for i, a in enumerate(bpts):
            na = bnorms[i] if b_has_n else {"x": 0.0, "y": 1.0, "z": 0.0}
            sb_pts.append(a)
            if b_has_n:
                sb_norms.append(na)
            if i + 1 < len(bpts):
                b = bpts[i + 1]
                nb = bnorms[i + 1] if b_has_n else {"x": 0.0, "y": 1.0, "z": 0.0}
                dx, dy, dz = b["x"] - a["x"], b["y"] - a["y"], b["z"] - a["z"]
                steps = _subdivide_segment_steps(a, b, max_len_m)
                if steps > 1:
                    for k in range(1, steps):
                        t = k / steps
                        sb_pts.append(
                            {
                                "x": round(a["x"] + dx * t, 4),
                                "y": round(a["y"] + dy * t, 4),
                                "z": round(a["z"] + dz * t, 4),
                            }
                        )
                        if b_has_n:
                            sb_norms.append(_lerp_norm(na, nb, t))
        from_q = int(br["fromQuad"])
        to_q = int(br["toQuad"])
        new_branches.append(
            {
                "fromQuad": old_to_new[from_q] if 0 <= from_q < n else from_q,
                "toQuad": old_to_new[to_q] if 0 <= to_q < n else to_q,
                "points": sb_pts,
                "normals": sb_norms,
            }
        )
    return new_pts, new_norms, new_branches


def subdivide_driveline_ground_y(
    main_pts: Sequence[dict[str, float]],
    ground_y: Sequence[Optional[float]],
    max_len_m: float = 14.0,
) -> list[Optional[float]]:
    """Subdivide per-quad road ground heights in lockstep with ``subdivide_long_driveline_quads``."""
    n = len(main_pts)
    if n < 2 or not ground_y:
        return list(ground_y)
    if len(ground_y) != n:
        raise ValueError(f"drivelineGroundY length ({len(ground_y)}) does not match drivelineQuadCenters ({n})")
    new_gy: list[Optional[float]] = []
    for i in range(n):
        a = main_pts[i]
        b = main_pts[(i + 1) % n]
        ga = ground_y[i]
        gb = ground_y[(i + 1) % n]
        new_gy.append(ga)
        steps = _subdivide_segment_steps(a, b, max_len_m)
        if steps > 1:
            for k in range(1, steps):
                t = k / steps
                if ga is None and gb is None:
                    new_gy.append(None)
                else:
                    ya = float(a["y"]) if ga is None else float(ga)
                    yb = float(b["y"]) if gb is None else float(gb)
                    new_gy.append(round(ya + (yb - ya) * t, 4))
    return new_gy


def report_to_track_data(
    report: dict[str, Any], addon: OnlineAddon, info: Any, music_id: str, env: Optional[dict[str, Any]]
) -> dict[str, Any]:
    """Mirror track_emit.emit_track_data_lua field-for-field as JSON (STK-space values, METERS_PER_STUD = 1.0)."""
    data: dict[str, Any] = {
        "trackId": addon.roblox_id,
        "name": addon.name,
        "voidResetYMeters": float(report["voidResetYMeters"]),
        **({"edgeRescueDefersToReset": True} if addon.id in ADDON_EDGE_RESCUE_DEFERS_TO_RESET else {}),
        **({"rescueStepsBack": True} if addon.id in ADDON_RESCUE_STEPS_BACK else {}),
        "defaultLaps": int(getattr(info, "default_laps", 3)),
        "startTransforms": [
            {"slot": st["slot"], "pos": _xyz(st["posStk"]), "yawRad": st["yawStkRad"]}
            for st in report["startTransforms"]
        ],
        "minimapBounds": report["minimapBounds"],
        "drivelineQuadCenters": [_driveline_point(p) for p in report["drivelineQuadCenters"]],
        "drivelineQuadNormals": [_xyz(n) for n in report.get("drivelineQuadNormals", [])],
        "drivelineBranches": [
            {
                "fromQuad": b["fromQuad"],
                "toQuad": b["toQuad"],
                "points": [_driveline_point(p) for p in b["points"]],
                "normals": [_xyz(n) for n in b.get("normals", [])],
            }
            for b in report.get("drivelineBranches", [])
        ],
        "checkpoints": [
            {
                "id": c["id"],
                "kind": c["kind"],
                "otherIds": list(c["otherIds"]),
                "sameGroup": list(c["sameGroup"]),
                "p1": _xyz(c["p1"]),
                "p2": _xyz(c["p2"]),
                **(
                    {"overHeight": ADDON_LAP_OVER_HEIGHT_M[addon.id]}
                    if c["kind"] == "lap" and addon.id in ADDON_LAP_OVER_HEIGHT_M
                    else {}
                ),
            }
            for c in report.get("checkpoints", [])
        ],
        "items": report.get("items", []),
        "cannons": report.get("cannons", []),
    }
    if data["drivelineQuadCenters"]:
        data["drivelineQuadCenters"], data["drivelineQuadNormals"], data["drivelineBranches"] = (
            subdivide_long_driveline_quads(
                data["drivelineQuadCenters"],
                data["drivelineQuadNormals"],
                data["drivelineBranches"],
            )
        )
    if report.get("materials"):
        data["materials"] = report["materials"]
    if report.get("trackObjects"):
        data["trackObjects"] = report["trackObjects"]  # IPO movers / hazards: TrackObjectWorld on server and client
    if music_id:
        data["musicId"] = music_id
    if env:
        env = dict(env)
        diffuse = env.get("sunDiffuse") or [0]
        if "exposureCompensation" not in env and max(diffuse) >= ADDON_BRIGHT_SUN_PEAK:
            # Add-ons have no hand-tuned profile: a full-white STK sun (Roblox Brightness 3) blows out light floors.
            env["exposureCompensation"] = ADDON_BRIGHT_SUN_EXPOSURE
        env.setdefault("sunTintStrength", ADDON_SUN_TINT_STRENGTH)
        env.setdefault("postFx", dict(ADDON_POST_FX))
        env.update(ADDON_ENVIRONMENT_OVERRIDES.get(addon.id, {}))
        data["environment"] = env
    return data


# ----------------------------------------------------------------------------- synthetic lap walk

# Mirrors src/shared/race/CheckManager.lua (check_line.cpp:L86-L90 height window, check_structure.cpp:L63-L70 chain).
LAP_WALK_UNDER_M = 1.0
LAP_WALK_OVER_M = 4.0
LAP_WALK_STEP_M = 0.5
LAP_WALK_ENDPOINT_EPS = 1e-4  # CheckManager.lua ENDPOINT_EPS
LAP_WALK_RIDE_M = (0.25, 1.5)  # kart origin above the road: resting (altura-geohatia: 0.2) and a small hop


def _walk_group(chk: dict[str, Any]) -> int:
    if chk["kind"] == "lap":
        return 0
    key = int(chk["id"])
    for other in chk["sameGroup"]:
        if 0 < other < key:
            key = other
    return key


def _walk_crosses(old: tuple[float, float, float], new: tuple[float, float, float], chk: dict[str, Any]) -> bool:
    p1, p2 = chk["p1"], chk["p2"]
    lo = min(p1["y"], p2["y"]) - LAP_WALK_UNDER_M
    hi = max(p1["y"], p2["y"]) + float(chk.get("overHeight", LAP_WALK_OVER_M))
    if (old[1] < lo and new[1] < lo) or (old[1] > hi and new[1] > hi):
        return False

    def cross(ax: float, az: float, bx: float, bz: float, cx: float, cz: float) -> float:
        return (bx - ax) * (cz - az) - (bz - az) * (cx - ax)

    def on_segment(ax: float, az: float, bx: float, bz: float, px: float, pz: float) -> bool:
        eps = LAP_WALK_ENDPOINT_EPS
        return min(ax, bx) - eps <= px <= max(ax, bx) + eps and min(az, bz) - eps <= pz <= max(az, bz) + eps

    c1x, c1z, c2x, c2z = p1["x"], p1["z"], p2["x"], p2["z"]
    d1 = cross(c1x, c1z, c2x, c2z, old[0], old[2])
    d2 = cross(c1x, c1z, c2x, c2z, new[0], new[2])
    d3 = cross(old[0], old[2], new[0], new[2], c1x, c1z)
    d4 = cross(old[0], old[2], new[0], new[2], c2x, c2z)
    if ((d1 > 0 > d2) or (d1 < 0 < d2)) and ((d3 > 0 > d4) or (d3 < 0 < d4)):
        return True
    # a step that ends or starts exactly on the line counts, as in CheckManager.crossesCheckLine
    return (
        (abs(d1) <= LAP_WALK_ENDPOINT_EPS and on_segment(c1x, c1z, c2x, c2z, old[0], old[2]))
        or (abs(d2) <= LAP_WALK_ENDPOINT_EPS and on_segment(c1x, c1z, c2x, c2z, new[0], new[2]))
        or (abs(d3) <= LAP_WALK_ENDPOINT_EPS and on_segment(old[0], old[2], new[0], new[2], c1x, c1z))
        or (abs(d4) <= LAP_WALK_ENDPOINT_EPS and on_segment(old[0], old[2], new[0], new[2], c2x, c2z))
    )


def lap_walk(
    track_data: dict[str, Any], ground_y: Sequence[Optional[float]], loops: int, ride_m: float
) -> tuple[int, int, int]:
    """Walk the main driveline from start slot 0 for ``loops`` loops through the exported check lines.

    Returns ``(lap, nextCheckpoint, lapIncrements)`` with the same state machine as ``CheckManager.stepKart``.
    The kart rides ``ride_m`` above the road surface (``ground_y``; the quad centre where unknown), not the quad
    plane: the two differ by metres on steep add-ons, which is what the height window of a check line judges.
    """
    cps = track_data["checkpoints"]
    centers = track_data["drivelineQuadCenters"]
    if ground_y and len(ground_y) != len(centers):
        raise ValueError(
            f"ground_y length ({len(ground_y)}) does not match drivelineQuadCenters ({len(centers)})"
        )
    start = track_data["startTransforms"][0]
    by_id = {c["id"]: c for c in cps}
    groups: dict[int, list[dict[str, Any]]] = {}
    for c in cps:
        groups.setdefault(_walk_group(c), []).append(c)
    max_activate = max((g for g in groups if g != 0), default=0)

    def height(i: int) -> float:
        g = ground_y[i] if i < len(ground_y) else None
        return (centers[i]["y"] if g is None else g) + ride_m

    lap_line = next((c for c in cps if c["kind"] == "lap"), None)
    lap, nxt = -1, 0
    if lap_line is None:
        lap = 0
    else:
        yaw = float(start["yawRad"])
        mid_x = 0.5 * (lap_line["p1"]["x"] + lap_line["p2"]["x"])
        mid_z = 0.5 * (lap_line["p1"]["z"] + lap_line["p2"]["z"])
        rel = (start["pos"]["x"] - mid_x) * math.sin(yaw) + (start["pos"]["z"] - mid_z) * math.cos(yaw)
        if rel >= 0.0:
            lap, nxt = 0, 1 if len(cps) > 1 else 0
    route = [(start["pos"]["x"], height(0), start["pos"]["z"])]
    n = len(centers)
    for _ in range(loops):
        route.extend((centers[i]["x"], height(i), centers[i]["z"]) for i in range(n))
        route.append((centers[0]["x"], height(0), centers[0]["z"]))
    increments = 0
    prev = route[0]
    for a, b in zip(route, route[1:]):
        steps = max(1, math.ceil(math.dist((a[0], a[2]), (b[0], b[2])) / LAP_WALK_STEP_M))
        for s in range(1, steps + 1):
            t = s / steps
            cur = (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t)
            for chk in groups.get(nxt, ()):
                if not _walk_crosses(prev, cur, chk):
                    continue
                target = next((_walk_group(by_id[o]) for o in chk["otherIds"] if o in by_id), 0)
                if nxt == 0:
                    lap += 1
                    increments += 1
                nxt = target if max_activate > 0 else 0
                break
            prev = cur
    return lap, nxt, increments


def lap_walk_problems(track_data: dict[str, Any], ground_y: Sequence[Optional[float]], loops: int = 0) -> list[str]:
    """Problems that would stop a kart driving the exported loop from counting laps (empty = laps count)."""
    if not track_data.get("checkpoints"):
        return ["no check lines were exported: laps can never count"]
    if len(track_data.get("drivelineQuadCenters", [])) < 2:
        return ["the driveline has fewer than two quads"]
    loops = loops or max(2, int(track_data.get("defaultLaps", 2)))
    problems = []
    for ride in LAP_WALK_RIDE_M:
        lap, nxt, _ = lap_walk(track_data, ground_y, loops, ride)
        if lap < loops:
            problems.append(
                f"lap walk at {ride} m above the road ended on lap {lap} of {loops}, still waiting for check line "
                f"group {nxt} (a full loop did not trigger Lap {max(lap, 0) + 1} -> {max(lap, 0) + 2})"
            )
    return problems


SURFACE_BAND_M = 1.5  # floor within this of the route height at a crossing is the same road (banking, kerbs)
SURFACE_SAMPLE_M = 0.5
SURFACE_HALF_WIDTH_M = 4.0  # each side of the racing line; further out a line may cross terrain STK ignores too
_SURFACE_CELL_M = 8.0


def surface_probe(chunks: Sequence[dict[str, Any]]) -> Callable[[float, float, float], Optional[float]]:
    """``probe(x, y_from, z)`` -> highest exported collision floor at or below ``y_from`` (STK metres)."""
    from .track_emit import _raycast_down_stk

    grid: dict[tuple[int, int], list[tuple[Any, Any, Any, str]]] = {}
    for ch in chunks:
        if ch.get("modeCond"):
            continue
        cx, cy, cz = ch["center"]
        v, t = ch["verts"], ch["tris"]
        pts = [(cx + v[i], cy + v[i + 1], -(cz + v[i + 2])) for i in range(0, len(v), 3)]  # chunks are Roblox space
        for k in range(0, len(t), 3):
            tri = (pts[t[k] - 1], pts[t[k + 1] - 1], pts[t[k + 2] - 1], str(ch.get("material", "")))
            xs, zs = [p[0] for p in tri[:3]], [p[2] for p in tri[:3]]
            for gx in range(math.floor(min(xs) / _SURFACE_CELL_M), math.floor(max(xs) / _SURFACE_CELL_M) + 1):
                for gz in range(math.floor(min(zs) / _SURFACE_CELL_M), math.floor(max(zs) / _SURFACE_CELL_M) + 1):
                    grid.setdefault((gx, gz), []).append(tri)

    def probe(x: float, y_from: float, z: float) -> Optional[float]:
        cell = (math.floor(x / _SURFACE_CELL_M), math.floor(z / _SURFACE_CELL_M))
        hit = _raycast_down_stk(x, y_from, z, grid.get(cell, ()))
        return None if hit is None else hit[0]

    return probe


def _driveline_crossings(
    centers: Sequence[dict[str, float]], chk: dict[str, Any]
) -> list[tuple[float, float, float]]:
    """Where the closed main driveline crosses a check line in XZ, with the route height there."""
    p1, p2 = chk["p1"], chk["p2"]
    out = []
    for i, a in enumerate(centers):
        b = centers[(i + 1) % len(centers)]
        rx, rz = b["x"] - a["x"], b["z"] - a["z"]
        sx, sz = p2["x"] - p1["x"], p2["z"] - p1["z"]
        denom = rx * sz - rz * sx
        if abs(denom) <= 1e-8:
            continue
        t = ((p1["x"] - a["x"]) * sz - (p1["z"] - a["z"]) * sx) / denom
        u = ((p1["x"] - a["x"]) * rz - (p1["z"] - a["z"]) * rx) / denom
        if -1e-4 <= t <= 1.0 + 1e-4 and -1e-4 <= u <= 1.0 + 1e-4:
            out.append((a["x"] + t * rx, a["y"] + t * (b["y"] - a["y"]), a["z"] + t * rz))
    return out


def check_line_surface_problems(
    track_data: dict[str, Any], probe: Callable[[float, float, float], Optional[float]]
) -> list[str]:
    """Judge every check line the route crosses against the real road mesh, not the driveline quads.

    Around the racing line (SURFACE_HALF_WIDTH_M), a kart on the road must be inside the height window of the line
    (or of a same-group line stacked on it). The quad-based lap walk cannot see a banked road, or road that sits off
    the straight line joining two driveline quads."""
    groups: dict[int, list[dict[str, Any]]] = {}
    for c in track_data.get("checkpoints", []):
        groups.setdefault(_walk_group(c), []).append(c)
    centers = track_data.get("drivelineQuadCenters", [])
    problems: list[str] = []

    def footprint(c: dict[str, Any]) -> tuple[float, ...]:
        return tuple(round(c[k][axis], 1) for k in ("p1", "p2") for axis in ("x", "z"))

    for group, lines in sorted(groups.items()):
        stacks: dict[tuple[float, ...], list[dict[str, Any]]] = {}
        for c in lines:
            stacks.setdefault(footprint(c), []).append(c)
        for stack in stacks.values():
            chk = stack[0]
            p1, p2 = chk["p1"], chk["p2"]
            length = math.hypot(p2["x"] - p1["x"], p2["z"] - p1["z"])
            if length < 1e-6:
                continue
            ux, uz = (p2["x"] - p1["x"]) / length, (p2["z"] - p1["z"]) / length
            windows = [
                (min(c["p1"]["y"], c["p2"]["y"]) - LAP_WALK_UNDER_M, max(c["p1"]["y"], c["p2"]["y"]) + LAP_WALK_OVER_M)
                for c in stack
            ]
            for cross_x, route_y, cross_z in _driveline_crossings(centers, chk):
                if not any(lo - SURFACE_BAND_M <= route_y <= hi - LAP_WALK_RIDE_M[0] for lo, hi in windows):
                    continue  # the route passes over or under this footprint: not the crossing this line counts
                road = probe(cross_x, route_y + 2.5, cross_z)
                if road is None or abs(road - route_y) > SURFACE_BAND_M + 1.0:
                    continue  # a jump: the route crosses in mid-air
                at = (cross_x - p1["x"]) * ux + (cross_z - p1["z"]) * uz
                first, last = max(0.0, at - SURFACE_HALF_WIDTH_M), min(length, at + SURFACE_HALF_WIDTH_M)
                steps = max(1, math.ceil((last - first) / SURFACE_SAMPLE_M))
                for s in range(steps + 1):
                    d = first + (last - first) * s / steps
                    y = probe(p1["x"] + ux * d, road + SURFACE_BAND_M, p1["z"] + uz * d)
                    if y is None or abs(y - road) > SURFACE_BAND_M:
                        continue
                    if not all(any(lo <= y + ride <= hi for lo, hi in windows) for ride in LAP_WALK_RIDE_M):
                        problems.append(
                            f"check line group {group} misses a kart on the road: road surface y={y:.2f}, "
                            f"line window {min(w[0] for w in windows):.2f}..{max(w[1] for w in windows):.2f}"
                        )
                        break
    return list(dict.fromkeys(problems))


def image_size(path: Path) -> Optional[tuple[int, int]]:
    """(width, height) of a PNG or JPEG without decoding it; None when the file is neither."""
    try:
        data = path.read_bytes()
    except OSError:
        return None
    if data[:8] == b"\x89PNG\r\n\x1a\n" and data[12:16] == b"IHDR":
        return int.from_bytes(data[16:20], "big"), int.from_bytes(data[20:24], "big")
    if data[:2] == b"\xff\xd8":
        pos = 2
        while pos + 9 < len(data):
            if data[pos] != 0xFF:
                pos += 1
                continue
            marker = data[pos + 1]
            if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD7 or marker == 0xFF:
                pos += 1 if marker == 0xFF else 2
                continue
            length = int.from_bytes(data[pos + 2 : pos + 4], "big")
            if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
                return int.from_bytes(data[pos + 7 : pos + 9], "big"), int.from_bytes(data[pos + 5 : pos + 7], "big")
            pos += 2 + length
    return None


def _csv_ints(text: str, count: int, what: str) -> list[int]:
    try:
        vals = [int(v) for v in text.split(",")]
    except ValueError:
        raise ValueError(f"bad {what} arguments {text!r}") from None
    if len(vals) != count:
        raise ValueError(f"{what} takes {count} numbers, got {text!r}")
    return vals


def _hex_rgb(text: str) -> tuple[int, int, int]:
    if not re.fullmatch(r"[0-9a-fA-F]{6}", text):
        raise ValueError(f"bad colour {text!r}")
    return int(text[0:2], 16), int(text[2:4], 16), int(text[4:6], 16)


def apply_replacement_kind(addon_id: str, sub: Any, path: Path, w: int, h: int, kind_spec: str) -> None:
    """Write the neutral stand-in for one texture. `kind_spec` is `name` or `name:arguments`; several edits of one PNG are
    joined with semicolons and run in order:

    plain_flag, plain_banner (keep the alpha silhouette), plain_puck:RRGGBB, quad_atlas:TL,TR,BL,BR (hex),
    water_gloss:RRGGBB,ALPHA,SEED (translucent tileable sea), tree_sprite:SEED,
    starfield:SEED (at most STARFIELD_MAX_PX square), moon_sky:SEED,CX,CY,RADIUS, and five edits of the existing PNG:
    erase_text:x0,y0,x1,y1,threshold,max_dim, clear_rect:x0,y0,x1,y1,d|u|l|r, fade_rect:x0,y0,x1,y1,l|r,
    fill_rect:x0,y0,x1,y1,RRGGBB and copy_rect:x0,y0,x1,y1,to_x,to_y."""
    if ";" in kind_spec:
        for step in kind_spec.split(";"):
            apply_replacement_kind(addon_id, sub, path, w, h, step)
        return
    kind, _, arg = kind_spec.partition(":")
    if kind in ("plain_flag", "plain_banner"):
        rows = None
        try:
            _, _, old_px = sub.read_png(path)
            alpha = [[old_px[y * w + x][3] for x in range(w)] for y in range(h)]
            rows = alpha if any(a < 255 for row in alpha for a in row) else None
        except (ValueError, KeyError, IndexError, OSError, zlib.error):
            rows = None  # a JPEG or an exotic PNG: no cut-out to keep
        sub.write_png(path, w, h, sub.plain_flag(w, h, rows) if kind == "plain_flag" else sub.plain_banner(w, h, rows))
    elif kind == "plain_puck":
        sub.write_png(path, w, h, sub.plain_puck(w, h, _hex_rgb(arg)))
    elif kind == "quad_atlas":
        cols = arg.split(",")
        if len(cols) != 4:
            raise ValueError(f"{addon_id}: quad_atlas takes four colours, got {arg!r}")
        c = [_hex_rgb(v) for v in cols]
        sub.write_png(path, w, h, sub.quad_atlas(w, h, c[0], c[1], c[2], c[3]))
    elif kind == "water_gloss":
        colour, alpha, seed = arg.split(",")
        sub.write_png(path, w, h, sub.water_gloss(w, h, int(seed), _hex_rgb(colour), int(alpha)))
    elif kind == "tree_sprite":
        sub.write_png(path, w, h, sub.tree_sprite(w, h, int(arg)))
    elif kind == "starfield":
        side = min(max(w, h), STARFIELD_MAX_PX)
        sub.write_png(path, side, side, sub.starfield(side, side, int(arg)))
    elif kind == "moon_sky":
        seed, cx, cy, radius = _csv_ints(arg, 4, kind)
        sub.write_png(path, w, h, sub.moon_sky(w, h, seed, cx, cy, radius))
    elif kind in ("erase_text", "clear_rect", "fade_rect", "fill_rect", "copy_rect"):
        pw, ph, px = sub.read_png(path)
        if kind == "erase_text":
            x0, y0, x1, y1, thr, dim = _csv_ints(arg, 6, kind)
            out = sub.erase_text(px, pw, (x0, y0, min(x1, pw), min(y1, ph)), thr, dim)
        elif kind == "clear_rect":
            head, _, direction = arg.rpartition(",")
            x0, y0, x1, y1 = _csv_ints(head, 4, kind)
            if direction not in ("u", "d", "l", "r"):
                raise ValueError(f"{addon_id}: clear_rect direction must be u, d, l or r, got {direction!r}")
            out = sub.clear_rect(px, pw, ph, (x0, y0, min(x1, pw), min(y1, ph)), direction)
        elif kind == "fade_rect":
            head, _, side = arg.rpartition(",")
            x0, y0, x1, y1 = _csv_ints(head, 4, kind)
            if side not in ("l", "r") or y0 < 1 or (x0 < 1 if side == "l" else x1 >= pw):
                raise ValueError(f"{addon_id}: fade_rect {arg} needs a row above it and a column on side l or r")
            out = sub.fade_rect(px, pw, (x0, y0, x1, min(y1, ph)), side)
        elif kind == "copy_rect":
            x0, y0, x1, y1, tx, ty = _csv_ints(arg, 6, kind)
            if max(x1, tx + x1 - x0) > pw or max(y1, ty + y1 - y0) > ph:
                raise ValueError(f"{addon_id}: copy_rect {arg} reaches outside the {pw}x{ph} texture")
            out = sub.copy_rect(px, pw, (x0, y0, x1, y1), (tx, ty))
        else:
            head, _, colour = arg.rpartition(",")
            x0, y0, x1, y1 = _csv_ints(head, 4, kind)
            out = sub.fill_rect(px, pw, (x0, y0, min(x1, pw), min(y1, ph)), _hex_rgb(colour))
        sub.write_png(path, pw, ph, out)
    else:
        raise ValueError(f"{addon_id}: unknown texture replacement kind {kind_spec!r}")


def apply_texture_replacements(addon_id: str, extract_dir: Path) -> list[str]:
    """Overwrite the extracted copy of each ToS-flagged texture with a neutral CC0 one of the same size; returns warnings.

    A PNG is written even over a `.jpg` name: meshes and materials refer to the file by name, and upload_image sniffs the
    content type from the bytes. A missing target fails the conversion, because it means upstream renamed the file."""
    wanted = ADDON_TEXTURE_REPLACEMENTS.get(addon_id)
    if not wanted:
        return []
    from . import substitute_textures as sub

    warnings: list[str] = []
    done: set[str] = set()
    for path in sorted(extract_dir.rglob("*")):
        key = path.name.lower()
        if key not in wanted or not path.is_file() or path.name.startswith("._") or "__MACOSX" in path.parts:
            continue
        size = image_size(path)
        if size is None:
            raise ValueError(f"{addon_id}: {path.name} to be replaced is not a readable PNG/JPEG")
        w, h = size
        kind = wanted[key]
        apply_replacement_kind(addon_id, sub, path, w, h, kind)
        done.add(key)
        why = "License" if kind.partition(":")[0] in LICENSE_GAP_KINDS else "ToS"
        warnings.append(f"{why} replacement: {path.name} ({w}x{h}) overwritten with a neutral CC0 {kind} (upstream zip untouched)")
    missing = sorted(set(wanted) - done)
    if missing:
        raise ValueError(f"{addon_id}: texture(s) to replace not found in the archive: {', '.join(missing)}")
    return warnings


def oversize_images(root: Path) -> list[str]:
    """Textures the archive ships that Open Cloud would refuse (>= MAX_UPLOAD_IMAGE_PX on a side)."""
    out: list[str] = []
    for path in sorted(root.rglob("*")):
        if path.suffix.lower() in (".png", ".jpg", ".jpeg") and path.is_file() and not path.name.startswith("._"):
            size = image_size(path)
            if size is not None and max(size) >= MAX_UPLOAD_IMAGE_PX:
                out.append(f"{path.name} {size[0]}x{size[1]}")
    return out


def convert_addon_zip(
    zip_path: Path, addon: OnlineAddon, work_dir: Path, repo_root: Path = REPO_ROOT
) -> ConversionResult:
    """Run an add-on archive through the stk2rbx pipeline into metadata + collision + visual placeholders."""
    res = ConversionResult(ok=False, addon_id=addon.roblox_id, kind=addon.type, work_dir=str(work_dir))
    try:
        extract_dir = work_dir / "src"
        extract_dir.mkdir(parents=True, exist_ok=True)
        safe_extract(zip_path, extract_dir)
        res.warnings.extend(repair_addon_xml(extract_dir))
        res.warnings.extend(apply_texture_replacements(addon.id, extract_dir))
        too_big = oversize_images(extract_dir)
        if too_big:
            raise ValueError("texture too large for an Open Cloud image upload: " + ", ".join(too_big[:4]))
        root, root_kind = find_addon_root(extract_dir)
        res.warnings.extend(b3d_rig_warnings(root))
        if root_kind == "kart":
            res.kind = "kart"
            res.metadata = _convert_kart(root, addon, res, work_dir, repo_root=repo_root)
        else:
            _convert_track(root, addon, work_dir, repo_root, load_music_ids(repo_root), res)
        res.metadata = scrub_urls(res.metadata)
        res.ok = True
    except Exception as exc:  # a failed conversion is a report line, never a crash of the weekly job
        res.error = f"{type(exc).__name__}: {exc}"
    return res


# ----------------------------------------------------------------------------- visuals (placement, textures, limits)

IDENTITY_MAT3 = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]


def flip_y180_mat3() -> list[list[float]]:
    from .kart_emit import FLIP_Y180_MAT3

    return [list(row) for row in FLIP_Y180_MAT3]


def load_base_texture_ids(repo_root: Path) -> dict[str, str]:
    """Lower-case texture file name -> Image asset id (digits) of every base-STK texture already uploaded.

    Read from the per-track upload ledgers (assets/tracks/*/roblox_assets.json `textures`), so an add-on that names a
    stock texture (grass, sand, road...) reuses the verified upload instead of shipping a copy or rendering blank.
    """
    out: dict[str, str] = {}
    stock_ledger = repo_root / "assets" / "stock_textures_roblox.json"
    if stock_ledger.is_file():
        try:
            doc = json.loads(stock_ledger.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            doc = {}
        for name, ref in (doc.get("textures") or {}).items():
            m = re.fullmatch(r"(?:rbxassetid://)?(\d+)", str(ref).strip())
            if m:
                out[str(name).lower()] = m.group(1)
    for ledger in sorted((repo_root / "assets" / "tracks").glob("*/roblox_assets.json")):
        try:
            doc = json.loads(ledger.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        for name, ref in (doc.get("textures") or {}).items():
            m = re.fullmatch(r"(?:rbxassetid://)?(\d+)", str(ref).strip())
            if m:
                out.setdefault(str(name).lower(), m.group(1))
    for ledger in sorted((repo_root / "assets" / "karts").glob("*/roblox_assets.json")):
        try:
            doc = json.loads(ledger.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        for name, ref in (doc.get("textures") or {}).items():
            low = str(name).lower()
            if not low.startswith(("cc0_", "stk")):
                continue
            m = re.fullmatch(r"(?:rbxassetid://)?(\d+)", str(ref).strip())
            if m:
                out.setdefault(low, m.group(1))
    return out


def matte_roughness_id() -> str:
    from .track_emit import DEFAULT_MATTE_ROUGHNESS_ID

    return re.sub(r"\D", "", DEFAULT_MATTE_ROUGHNESS_ID)


ALPHA_COMPOSITING = frozenset({"blend", "test", "additive", "coverage"})  # materials.xml compositing= values


def _is_yes(value: Optional[str]) -> bool:
    """XMLNode::get(bool): true / yes / 1 in any case (xml_node.cpp)."""
    return (value or "").strip().lower() in ("true", "yes", "y", "1", "#t")


def legacy_compositing(el: ET.Element) -> str:
    """The `compositing` an old material's `additive` / `transparency` / `alpha` flags stand for ("" = none).

    Material::Material still reads them when there is no `shader` (material.cpp:L206-L237); an explicit `compositing`
    wins over them, and of the flags the last one read does. STK maps `additive="Y"` to alphablend too."""
    if el.get("shader") is not None:
        return ""
    if _is_yes(el.get("alpha")):
        return "blend"
    if _is_yes(el.get("transparency")):
        return "test"
    return "blend" if _is_yes(el.get("additive")) else ""


def load_material_meta(
    root: Path, assets_root: Optional[Path], library_names: Sequence[str] = ()
) -> dict[str, dict[str, Any]]:
    """shader / compositing / backface-culling per lower-case texture name.

    Lookup order matches STK (global textures < library packages < the add-on's own materials.xml)."""
    meta: dict[str, dict[str, Any]] = {}
    sources = []
    if assets_root is not None:
        sources.append(assets_root / "textures" / "materials.xml")
        sources.extend(assets_root / "library" / n / "materials.xml" for n in library_names)
    sources.append(root / "materials.xml")
    for src in sources:
        if not src.is_file():
            continue
        try:
            tree = ET.parse(src).getroot()
        except ET.ParseError:
            continue
        for el in tree.iter("material"):
            entry = meta.setdefault(el.get("name", "").lower(), {})
            entry["shader"] = (el.get("shader") or entry.get("shader") or "solid").strip().lower()
            comp = (el.get("compositing") or legacy_compositing(el) or entry.get("compositing") or "").strip().lower()
            if comp:
                entry["compositing"] = comp
            if (el.get("mask") or "").strip():
                entry["mask"] = el.get("mask", "").strip()
            if el.get("backface-culling") is not None:
                entry["backface_culling"] = el.get("backface-culling", "").strip().lower() in ("true", "1", "yes", "y")
            if el.find("zipper") is not None:
                entry["zipper"] = True
            if (el.get("surface") or "").strip().lower() in ("true", "1", "yes", "y"):
                entry["surface"] = True
            gloss_map = (el.get("gloss-map") or "").strip()
            if gloss_map:
                gl = gloss_map.lower()
                if "pbr_glow_max" in gl:
                    entry["gloss_blue"] = 255
                elif "pbr_glow_med" in gl:
                    entry["gloss_blue"] = 128
                elif "pbr_glow_min" in gl:
                    entry["gloss_blue"] = 32
    return meta


def _png_header(path: Path) -> Optional[tuple[int, int]]:
    """Return (bit_depth, color_type) from a PNG IHDR chunk, or None if not a valid PNG."""
    try:
        with path.open("rb") as fh:
            hdr = fh.read(26)
        if len(hdr) >= 26 and hdr[:8] == b"\x89PNG\r\n\x1a\n" and hdr[12:16] == b"IHDR":
            return (hdr[24], hdr[25])
    except OSError:
        return None
    return None


def _png_alpha_rows(path: Path, max_pixels: int = 262144):
    """Yield the alpha bytes of each row of an 8-bit non-interlaced PNG; None when alpha cannot be read.

    Returns (has_alpha_channel, row_iterator). `has_alpha_channel` is False for opaque colour types (no tRNS)."""
    try:
        data = path.read_bytes()
    except OSError:
        return None
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos, idat, header, has_trns = 8, bytearray(), None, False
    while pos + 8 <= len(data):
        length = int.from_bytes(data[pos : pos + 4], "big")
        kind = data[pos + 4 : pos + 8]
        body = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            header = (int.from_bytes(body[0:4], "big"), int.from_bytes(body[4:8], "big"), body[8], body[9], body[12])
        elif kind == b"IDAT":
            idat += body
        elif kind == b"tRNS":
            has_trns = True
    if header is None:
        return None
    w, h, depth, ctype, interlace = header
    if depth != 8 or interlace != 0:
        return None
    if ctype in (0, 2):
        return (has_trns, iter(()))  # tRNS colour-key: treated as "has transparency" by callers, extrema unknown
    if ctype not in (4, 6) or w * h > max_pixels:
        return None
    bpp = 2 if ctype == 4 else 4
    stride = w * bpp
    try:
        raw = zlib.decompress(bytes(idat))
    except zlib.error:
        return None

    def rows():
        prev = bytearray(stride)
        off = 0
        for _ in range(h):
            ftype = raw[off]
            row = bytearray(raw[off + 1 : off + 1 + stride])
            off += 1 + stride
            if ftype == 1:
                for i in range(bpp, stride):
                    row[i] = (row[i] + row[i - bpp]) & 255
            elif ftype == 2:
                for i in range(stride):
                    row[i] = (row[i] + prev[i]) & 255
            elif ftype == 3:
                for i in range(stride):
                    left = row[i - bpp] if i >= bpp else 0
                    row[i] = (row[i] + ((left + prev[i]) >> 1)) & 255
            elif ftype == 4:
                for i in range(stride):
                    a = row[i - bpp] if i >= bpp else 0
                    b = prev[i]
                    c = prev[i - bpp] if i >= bpp else 0
                    pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                    pred = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                    row[i] = (row[i] + pred) & 255
            elif ftype != 0:
                return
            yield bytes(row[bpp - 1 :: bpp])
            prev = row

    return (True, rows())


def png_alpha_max(path: Path, max_pixels: int = 262144) -> Optional[int]:
    """Highest alpha value of an 8-bit non-interlaced PNG (255 when it has no alpha); None when it cannot be told."""
    got = _png_alpha_rows(path, max_pixels)
    if got is None:
        return None
    has_alpha, rows = got
    best, seen = 0, False
    for row in rows:
        seen = True
        best = max(best, max(row))
        if best > 0:
            return best
    return best if seen else 255


# STK draws an alpha-tested / alpha-blended texel as see-through only when it is clearly translucent; the nearly opaque
# 250..254 left by an editor (valley's `stktex_generic_earth_a`, alpha 254 over 37% of the image) is just a plain texture.
# Counting it split the whole earth strip into a transparent, double-sided "_cut" part that floated over the road.
ALPHA_OPAQUE_MIN = 250


def png_has_translucency(path: Path, max_pixels: int = 262144) -> Optional[bool]:
    """True when some pixel is clearly translucent (alpha < ALPHA_OPAQUE_MIN); False when opaque; None when it cannot be told."""
    got = _png_alpha_rows(path, max_pixels)
    if got is None:
        return None
    has_alpha, rows = got
    seen = False
    for row in rows:
        seen = True
        if min(row) < ALPHA_OPAQUE_MIN:
            return True
    return (not seen) and has_alpha  # colour-key (tRNS) PNGs have no rows to scan


# A SurfaceAppearance in AlphaMode Transparency is alpha-tested at one half while Part.Transparency is 0: the picture is cut
# out, and a texture that never reaches one half (on-an-iceberg's aurora, a waterfall, a glass pane) draws nothing at all.
# At FILM_SURFACE_TRANSPARENCY and above the part is blended, as STK does. A cutout (leaves, a goal net) has solid texels.
FILM_ALPHA_MAX = 200
FILM_SURFACE_TRANSPARENCY = 0.02


def is_film_texture(path: Optional[Path], max_pixels: int = 1048576) -> bool:
    """True when no texel of this PNG is solid (alpha >= FILM_ALPHA_MAX) yet some are visible: glass, water, an aurora."""
    got = _png_alpha_rows(path, max_pixels) if path is not None else None
    if got is None or not got[0]:
        return False
    best = 0
    for row in got[1]:
        best = max(best, max(row))
        if best >= FILM_ALPHA_MAX:
            return False
    return best > 0


def alpha_prefix_rows(path: Path) -> Optional[list[list[int]]]:
    """Per texture row, running count of non-opaque texels; None when the PNG's alpha cannot be read."""
    got = _png_alpha_rows(path)
    if got is None:
        return None
    rows = []
    for row in got[1]:
        acc = [0]
        for a in row:
            acc.append(acc[-1] + (a < ALPHA_OPAQUE_MIN))
        rows.append(acc)
    return rows or None


def is_translucent(mat: dict[str, Any], tex_file: Optional[Path]) -> bool:
    """Does this material draw its texture's alpha? The shader / compositing decides (STK). A texture with NO <material>
    entry that carries fully transparent pixels is also a cutout (divergences.md: STK would draw it opaque)."""
    from .track_emit import ALPHA_SHADERS

    translucent = str(mat.get("shader") or "solid") in ALPHA_SHADERS or str(mat.get("compositing") or "") in ALPHA_COMPOSITING
    if not translucent and not mat and tex_file is not None and tex_file.suffix.lower() == ".png":
        translucent = png_has_translucency(tex_file) is True
    # Opaque JPEGs (e.g. bridge-on-the-sea sea2.jpg with shader="alphablend") have no alpha channel;
    # marking AlphaMode=1 causes Roblox alpha-sort artifacts without visual benefit.
    return translucent and not (tex_file is not None and tex_file.suffix.lower() in (".jpg", ".jpeg"))


# Shaders whose fragment stage does not multiply by the vertex colour (data/shaders/sp_*.frag). `grass` reads its red
# channel as how far the wind moves the vertex (sp_grass_pass.vert), so taking it for a tint would blacken the foliage.
UNTINTED_SHADERS = frozenset({"grass", "decal", "displace", "roadblending", "additive"})


def is_additive_fx(mat: dict[str, Any], tex_name: str) -> bool:
    """Glows drawn as a faint Neon surface (Additive), never as a cutout."""
    return str(mat.get("shader") or "") == "additive" or any(k in tex_name.lower() for k in ("beam", "electric", "arc"))


def _granted_stock_file(assets_root: Optional[Path], name: str) -> Optional[Path]:
    """textures/<name> of stk-assets, only when textures/licenses.txt names it."""
    if assets_root is None:
        return None
    path, grants = assets_root / "textures" / name, assets_root / "textures" / "licenses.txt"
    if not path.is_file() or not grants.is_file():
        return None
    listed = {line.strip() for line in grants.read_text(encoding="utf-8", errors="replace").splitlines()}
    return path if name in listed else None


MASKED_SUFFIX = "_masked.png"


def merge_mask_textures(
    root: Path, assets_root: Optional[Path], mats: dict[str, dict[str, Any]], base_ids: dict[str, str]
) -> dict[str, str]:
    """`mask="leaves_alpha.jpg"` keeps a texture's alpha in a second image, whose red channel STK copies into the alpha
    channel (material.cpp:L1081-L1118). Roblox wants one PNG, so the two are merged into `<stem>_masked.png` in the
    add-on's own folder. Returns lower-case texture name -> file to use instead.

    A stock colour texture is never copied into an add-on: its merged version is used only if the built-in tracks uploaded
    it. A map from before STK 0.8.1 ships its own colour texture but relies on the mask that came with the game, so a
    missing mask is taken from stk-assets/textures when that file is licensed there (old-zen-garden-0-8-x's cherry
    leaves; STK 1.5 itself no longer finds it and draws solid cards, docs/divergences.md)."""
    from .splat_baker import decode_image_rgba
    from .substitute_textures import write_png

    out: dict[str, str] = {}
    files = {f.name.lower(): f for f in root.iterdir() if f.is_file()}
    for name, mat in mats.items():
        if not mat.get("mask"):
            continue
        merged_name = Path(name).stem + MASKED_SUFFIX
        color = files.get(name)
        mask = files.get(str(mat["mask"]).lower()) or _granted_stock_file(assets_root, str(mat["mask"]))
        if color is None:
            if merged_name in base_ids:
                out[name] = merged_name
            continue
        if mask is None:
            continue  # STK warns and draws the texture opaque
        target = root / merged_name
        if not target.is_file():
            c, m = decode_image_rgba(color), decode_image_rgba(mask)
            columns = [4 * (x * m.width // c.width) for x in range(c.width)]
            for y in range(c.height):
                row = 4 * (y * m.height // c.height) * m.width
                start = 4 * y * c.width
                c.rgba[start + 3 : start + 4 * c.width : 4] = bytes(m.rgba[row + x] for x in columns)
            px = c.rgba
            write_png(target, c.width, c.height, list(zip(px[0::4], px[1::4], px[2::4], px[3::4])))
        out[name] = merged_name
    return out


def alpha_rows_lookup(
    root: Path, assets_root: Optional[Path], masked: Optional[dict[str, str]] = None
) -> Callable[[str], Optional[list[list[int]]]]:
    """Texture name -> alpha_prefix_rows of the add-on's own or shared PNG, cached; None when opaque or unreadable."""
    cache: dict[str, Optional[list[list[int]]]] = {}

    def lookup(tex_name: str) -> Optional[list[list[int]]]:
        tex_name = (masked or {}).get(tex_name.lower(), tex_name)
        if tex_name not in cache:
            dirs = [root] + ([assets_root / "textures"] if assets_root is not None else [])
            path = next((d / tex_name for d in dirs if tex_name and (d / tex_name).is_file()), None)
            rows = alpha_prefix_rows(path) if path is not None and path.suffix.lower() == ".png" else None
            cache[tex_name] = rows if rows and any(r[-1] for r in rows) else None
        return cache[tex_name]

    return lookup


def hidden_reason(tex_name: str, tex_path: Optional[Path]) -> str:
    """Why a surface must not be drawn ("" = draw it): invisible helper materials render as opaque grey slabs otherwise."""
    stem = Path(tex_name).stem.lower()
    if stem.startswith(HIDDEN_TEXTURE_PREFIXES) or any(part in stem for part in HIDDEN_TEXTURE_PARTS):
        return "invisible helper texture"
    if tex_path is not None and tex_path.suffix.lower() == ".png" and png_alpha_max(tex_path) == 0:
        return "fully transparent texture"
    return ""


def _resolve_unbundled_substitute(
    tex_name: str, root: Path, base_ids: dict[str, str], res: "ConversionResult"
) -> tuple[str, bool, str]:
    """CC0 stand-in for an ungranted stock texture -> (tex_name, bundled, base_id); unchanged when none applies."""
    key = tex_name.lower()
    if key == "stktex_generic_wooda.png":
        wood = base_ids.get(WOOD_SUBSTITUTE_NAME, "")
        return (tex_name, False, wood) if wood else (tex_name, False, "")
    spec = UNGRANTED_STOCK_SUBSTITUTES.get(key)
    if spec is None:
        return tex_name, False, ""
    from .substitute_textures import SUBSTITUTE_SIZE, render_substitute, write_png

    name, kind, seed, base = spec
    res.warnings.append(f"CC0 substitute {name} used for ungranted stock texture {tex_name}")
    known = base_ids.get(name, "")
    if known:
        return tex_name, False, known
    out = root / name
    if not out.is_file():
        write_png(out, SUBSTITUTE_SIZE, SUBSTITUTE_SIZE, render_substitute(kind, seed, base))
    return name, True, ""


class VisualContext:
    """Per-add-on lookups shared by every visual placeholder the converter creates."""

    def __init__(
        self,
        root: Path,
        assets_root: Optional[Path],
        repo_root: Path,
        res: "ConversionResult",
        library_names: Sequence[str] = (),
        scroll: Optional[dict[str, Any]] = None,
    ) -> None:
        self.root = root
        self.assets_root = assets_root
        self.res = res
        self.base_ids = load_base_texture_ids(repo_root)
        self.mats = load_material_meta(root, assets_root, library_names)
        self.scroll = scroll or {"track": {}, "objects": {}}  # parse_animated_textures()
        self.masked: dict[str, str] = {}  # merge_mask_textures()
        self.hidden: dict[str, str] = {}
        self.untextured: set[str] = set()

    def texture_path(self, tex_name: str) -> Optional[Path]:
        if not tex_name:
            return None
        own = self.root / tex_name
        if own.is_file():
            return own
        if self.assets_root is not None:
            shared = self.assets_root / "textures" / tex_name
            if shared.is_file():
                return shared
        return None

    def _substitute(self, tex_name: str) -> tuple[str, bool, str]:
        return _resolve_unbundled_substitute(tex_name, self.root, self.base_ids, self.res)

    def add(
        self,
        sp: dict[str, Any],
        name: str,
        center: list[float],
        orient: list[list[float]],
        scale: tuple[float, float, float] = (1.0, 1.0, 1.0),
        extra: Optional[dict[str, Any]] = None,
        role_texture_ok: bool = True,
        object_id: str = "",
    ) -> bool:
        """Append one placeholder for submesh `sp`; False when its material is hidden (collision-only)."""
        from .coords import stk_to_rbx_size

        tex_name = str(sp.get("texture_1") or "")
        mat = self.mats.get(tex_name.lower(), {})
        why = hidden_reason(tex_name, self.texture_path(tex_name))
        if why:
            self.hidden[tex_name or sp["part_name"]] = why
            return False
        from .track_emit import TRANSPARENT_SHADERS

        tex_name = self.masked.get(tex_name.lower(), tex_name)
        shader = str(mat.get("shader") or "solid")
        compositing = str(mat.get("compositing") or "")
        tex_file = self.texture_path(tex_name)
        translucent = is_translucent(mat, tex_file)
        see_through = shader in TRANSPARENT_SHADERS or compositing in ("blend", "additive")
        scroll = self.scroll["objects"].get(object_id, {}).get(tex_name.lower()) if object_id else None
        scroll = scroll or self.scroll["track"].get(tex_name.lower())
        # An atlas with unused transparent space is not a cutout: as one it was exported double-sided (back faces
        # STK culls lay on the road and flickered) and in Roblox's sorted transparent pass (rv-cardboard-castle).
        if translucent and not see_through and not scroll and sp.get("opaque_uvs"):
            translucent = False
        bundled = bool(tex_name) and (self.root / tex_name).is_file()
        base_id = "" if bundled or not tex_name else self.base_ids.get(tex_name.lower(), "")
        # Paletted/sub-8-bit PNGs (e.g. icy-downhill/x/snowyrock.png, bd=4 ct=3) can mis-transcode on upload;
        # prefer a verified stock base_id when one exists.
        if bundled and tex_file is not None and tex_file.suffix.lower() == ".png":
            png_hdr = _png_header(tex_file)
            if png_hdr is not None and (png_hdr[0] < 8 or png_hdr[1] == 3):
                stock_id = self.base_ids.get(tex_name.lower(), "")
                if stock_id:
                    bundled = False
                    base_id = stock_id
        if tex_name and not bundled and not base_id:
            tex_name, bundled, base_id = self._substitute(tex_name)
        backface = mat.get("backface_culling")
        attrs: dict[str, Any] = {
            "ImportFlipY180": ADDON_IMPORT_FLIP_Y180,
            "AlphaMode": 1 if translucent else 0,
            "DoubleSided": (not backface) if backface is not None else (see_through or translucent),
            "CastShadow": not (see_through or translucent),  # a cutout quad would cast a solid rectangle
        }
        if mat.get("zipper"):
            attrs["Zipper"] = True  # AddonClient glows the pad (the stock gloss map "ziplight" has no Roblox slot)
        tex_lower = (tex_name or "").lower()
        is_emissive_tex = any(k in tex_lower for k in ("lava", "magma", "fire", "flame", "ember"))
        additive_fx = is_additive_fx(mat, tex_lower)
        if is_emissive_tex or additive_fx or sp.get("forcedbloom") or sp.get("glow") or mat.get("gloss_blue", 0) >= 100:
            attrs["Emissive"] = True
        if additive_fx:
            attrs["Additive"] = True
            attrs["SurfaceTransparency"] = 0.02
            attrs["AlphaMode"] = 0
        elif mat.get("surface") and shader == "displace":
            # STK draws water as a refraction of what is behind it (sp_displace), so the plane stays clear.
            attrs["SurfaceTransparency"] = WATER_SURFACE_TRANSPARENCY
        elif translucent and see_through and is_film_texture(tex_file):
            attrs["SurfaceTransparency"] = FILM_SURFACE_TRANSPARENCY
        # A scrolling part is shown in-game as one textured rectangle over its bounding box (AddonVisualEffects.lua), so
        # only a mesh that fills that rectangle may scroll: litspore-moor's `mushLight` discs are scattered over the whole
        # track and became an opaque 314 x 294 stud sheet at crest height. STK only offsets UVs on the real triangles
        # (src/graphics/moving_texture.cpp:L122-L140).
        if scroll and sp.get("sheet_cover", 1.0) >= SCROLL_MIN_SHEET_COVER:
            attrs["UvScrollU"], attrs["UvScrollV"] = float(scroll[0]), float(scroll[1])
            span = sp.get("uv_span")
            if span:
                attrs["UvSpanU"], attrs["UvSpanV"] = float(span[0]), float(span[1])
        if sp.get("textured_vertex_colors"):
            attrs["VertexColors"] = True  # multiplied with the texture, as STK's shaders do
        tint = sp.get("surface_tint")
        if tint and translucent:
            attrs["TintR"], attrs["TintG"], attrs["TintB"] = (int(c) for c in tint)
        if base_id:
            attrs["TextureImageId"] = base_id
        elif sp.get("vertex_colors") or (sp.get("textured_vertex_colors") and not bundled):
            attrs["VertexColors"] = True  # the mesh carries its own colours: white leaves them as painted
            attrs["FlatR"] = attrs["FlatG"] = attrs["FlatB"] = 255
        elif not bundled:
            rgb = sp.get("vertex_color_rgb") or tint or FLAT_FALLBACK_RGB
            attrs["FlatR"], attrs["FlatG"], attrs["FlatB"] = (int(c) for c in rgb)
            if tex_name:
                self.untextured.add(tex_name)
        if any(abs(c - 1.0) > 1e-4 for c in scale):
            attrs["PropScaleX"], attrs["PropScaleY"], attrs["PropScaleZ"] = scale
        attrs.update(extra or {})
        size, raw, _ = stk_to_rbx_size(
            sp["size_studs"][0] * scale[0], sp["size_studs"][1] * scale[1], sp["size_studs"][2] * scale[2], min_studs=0.05
        )
        self.res.visuals.append(
            {
                "name": name,
                "mesh": sp["part_name"],
                "center": list(center),
                "orient": [list(r) for r in orient],
                "size": size,
                "rawSize": raw,
                "triangles": int(sp.get("triangle_count") or 0),
                "texture": tex_name if bundled else "",
                "attrs": attrs,
            }
        )
        glb = sp.get("glb_file", "")
        if glb:
            self.res.glbs.setdefault(sp["part_name"], glb)
        if bundled:
            self.res.textures.append(str(self.root / tex_name))
        return True

    def summarize(self) -> None:
        if self.hidden:
            self.res.warnings.append(
                "hidden (collision-only) materials: " + ", ".join(f"{k} ({v})" for k, v in sorted(self.hidden.items())[:6])
            )
        if self.untextured:
            self.res.warnings.append(
                "stock textures with no uploaded copy (flat tint used): " + ", ".join(sorted(self.untextured)[:8])
            )
        self.res.textures = sorted(set(self.res.textures))


def validate_visual_limits(res: "ConversionResult") -> None:
    """Fail the conversion loudly when a mesh could not upload; nothing may be dropped without a message."""
    problems: list[str] = []
    for v in res.visuals:
        if v["triangles"] > MAX_MESH_TRIANGLES:
            problems.append(f"{v['mesh']}: {v['triangles']} triangles exceeds {MAX_MESH_TRIANGLES}")
        if max(v.get("rawSize") or v["size"]) > MAX_PART_STUDS:
            problems.append(f"{v['mesh']}: size {v.get('rawSize')} exceeds {int(MAX_PART_STUDS)} studs")
    for key, glb in res.glbs.items():
        path = Path(glb)
        if not (path.is_file() or (res.work_dir and (Path(res.work_dir) / glb).is_file())):
            problems.append(f"{key}: glb file is missing")
    if problems:
        extra = f" (+{len(problems) - 6} more)" if len(problems) > 6 else ""
        raise ValueError("visual mesh limits: " + "; ".join(problems[:6]) + extra)


KART_MAX_HEIGHT_TO_LENGTH = 0.6  # src/karts/kart.cpp:L668
# Add-on karts whose kart.xml puts the tyres below the road at rest: the whole model is raised by that depth
# (divergences.md; STK draws them sunk by the same amount).
ADDON_WHEEL_CLEARANCE = frozenset({"bea_1"})
KART_DIM_LIMITS = (0.3, 3.0)  # metres: a malformed mesh must not give the physics a degenerate hitbox


def _kart_hitbox(report: dict[str, Any]) -> dict[str, float]:
    """Chassis box in metres (1 stud = 1 m here) from the body+driver bounds, as abstract_kart.cpp:L119-L140.

    Mirrors the `official_karts.xml` rows: [width, height, length], truncated to 3 decimals, and cogShiftY = half the
    height, a tall kart's height first capped at 0.6 x its length (kart_properties.cpp:L363-L373).
    """
    lo, hi = KART_DIM_LIMITS
    width, height, length = (min(hi, max(lo, float(v))) for v in report["body_driver_combined_bounds_studs"]["truncated_3dp"])
    cog = min(height, KART_MAX_HEIGHT_TO_LENGTH * length) * 0.5
    return {"width": width, "height": height, "length": length, "cogShiftY": round(cog, 4)}


def _kart_visuals(
    root: Path, report: dict[str, Any], res: ConversionResult, repo_root: Path = REPO_ROOT
) -> None:
    """One placeholder per body sub-mesh, the driver and each wheel; AddonService rebuilds a kart template from them."""
    base_ids = load_base_texture_ids(repo_root)
    untextured: set[str] = set()

    # Rigid-fit driver / steering animation (kart_anim.py): each animated part is tagged with its group and the
    # first one carries the compact sample table, since an add-on kart has no generated KartAnimData module.
    from .kart_anim import compact_anim_json

    anim = report.get("anim") or {}
    anim_group_of: dict[str, str] = {}
    for gname, g in (anim.get("groups") or {}).items():
        for part_name in g["parts"]:
            anim_group_of[part_name] = gname
    anim_json = compact_anim_json(anim) if anim_group_of else ""
    anim_json_part = next(iter(anim_group_of), "")

    # Skeletal animation (kart_skin.py): the skinned part meshes carry real Bones; their keyframe table travels as
    # chunked string attributes on the first skinned part (KartAnimator reads `KartSkeletonChunks` / `KartSkeletonJson<n>`).
    from .kart_skin import compact_skeleton_chunks

    skeleton_table = report.get("_skeleton_table")
    skeleton_chunks = compact_skeleton_chunks(skeleton_table) if skeleton_table is not None else []
    if skeleton_table is not None and not skeleton_chunks:
        res.warnings.append("kart skeleton table too large for string attributes; bones stay at their bind pose")
    skeleton_part = next(iter(skeleton_table.parts), "") if skeleton_chunks else ""

    def add(name: str, role: str, entry: dict[str, Any], texture: str, extra: Optional[dict[str, Any]] = None) -> None:
        glb = entry.get("glb_file", "")
        # KartPresentation re-applies `ImportFlipY180` itself (KartPresentation.lua:L354, L383), exactly as for the
        # built-in kart template (kart_emit.py:L1019-L1074), so the add-on kart faces -Z like every stock kart.
        attrs: dict[str, Any] = {
            "KartRole": role,
            "ImportFlipY180": ADDON_IMPORT_FLIP_Y180,
            "LocalPosX": entry["world_center_studs"][0],
            "LocalPosY": entry["world_center_studs"][1],
            "LocalPosZ": entry["world_center_studs"][2],
        }
        attrs.update(extra or {})
        bundled = bool(texture) and (root / texture).is_file()
        base_id = "" if bundled or not texture else base_ids.get(texture.lower(), "")
        if texture and not bundled and not base_id:
            texture, bundled, base_id = _resolve_unbundled_substitute(texture, root, base_ids, res)
        if base_id:
            attrs["TextureImageId"] = base_id
        elif entry.get("vertex_colors_uniform_white"):
            # STK's plain `unicolor_white` body: nothing is painted, so it is a flat tint, and a full-white albedo
            # blows out under the Roblox sun (docs/divergences.md, 2026-12-19).
            attrs["FlatR"], attrs["FlatG"], attrs["FlatB"] = UNICOLOR_WHITE_RGB
        elif entry.get("vertex_colors"):
            attrs["VertexColors"] = True  # the mesh carries its own colours: white leaves them as painted
            attrs["FlatR"] = attrs["FlatG"] = attrs["FlatB"] = 255
        elif not bundled:
            rgb = entry.get("vertex_color_rgb") or FLAT_FALLBACK_RGB
            attrs["FlatR"], attrs["FlatG"], attrs["FlatB"] = (int(c) for c in rgb)
            if texture:
                untextured.add(texture)
        if name in anim_group_of and anim_json:
            attrs["KartAnimGroup"] = anim_group_of[name]
            if name == anim_json_part:
                attrs["KartAnimJson"] = anim_json
        if name == skeleton_part:
            attrs["KartSkeletonChunks"] = len(skeleton_chunks)
            for i, chunk_text in enumerate(skeleton_chunks, start=1):
                attrs[f"KartSkeletonJson{i}"] = chunk_text
        res.visuals.append(
            {
                "name": name,
                "mesh": name,
                "center": entry["world_center_studs"],
                "orient": flip_y180_mat3() if ADDON_IMPORT_FLIP_Y180 else IDENTITY_MAT3,
                "size": entry["size_studs"],
                "triangles": int(entry.get("triangle_count") or 0),
                "texture": texture if bundled else "",
                "attrs": attrs,
            }
        )
        if glb:
            res.glbs[name] = str(Path(report["assembly_glb"]).parent / glb)
        if bundled:
            res.textures.append(str(root / texture))

    for part in report.get("parts", []):
        if part.get("subparts"):
            for sp in part["subparts"]:
                add(sp["part_name"], "body", sp, sp.get("texture_1", ""))
        elif "wheel_slot" in part:
            tex = part["materials"][0] if part.get("materials") else ""
            wheel_attrs = {
                "WheelSlot": part["wheel_slot"],
                "WheelRadiusStuds": part["wheel_radius_studs"],
                "WheelOriginX": part["origin_studs"][0],
                "WheelOriginY": part["origin_studs"][1],
                "WheelOriginZ": part["origin_studs"][2],
            }
            pivot = part.get("wheel_pivot_studs")
            if pivot:
                # A wheel split over several parts: all of them spin about the whole wheel's centre.
                centre = part["world_center_studs"]
                for i, axis in enumerate("XYZ"):
                    wheel_attrs[f"LocalPos{axis}"] = pivot[i]
                    wheel_attrs[f"WheelOffset{axis}"] = round(centre[i] - pivot[i], 5)
            add(part["node_name"], "wheel", part, tex, wheel_attrs)
        else:
            tex = part["materials"][0] if part.get("materials") else ""
            add(part["node_name"], "driver", part, tex)
    if untextured:
        res.warnings.append(
            "stock textures with no uploaded copy (flat tint used): " + ", ".join(sorted(untextured)[:8])
        )
    res.textures = sorted(set(res.textures))


def lift_to_wheel_clearance(visuals: list[dict[str, Any]]) -> float:
    """Raise every part of a kart so its lowest tyre touches the road (model y = 0); returns the lift in metres."""
    bottoms = [v["center"][1] - 0.5 * v["size"][1] for v in visuals if v["attrs"].get("KartRole") == "wheel"]
    lift = max(0.0, -min(bottoms, default=0.0))
    if lift <= 0.0:
        return 0.0
    for v in visuals:
        v["center"] = [v["center"][0], v["center"][1] + lift, v["center"][2]]
        for key in ("LocalPosY", "WheelOriginY"):
            if key in v["attrs"]:
                v["attrs"][key] += lift
    return lift


def warn_rebuilt_normals(repaired: Sequence[str], res: ConversionResult) -> None:
    if repaired:
        res.warnings.append(NORMALS_WARNING + ", ".join(sorted(set(repaired))[:6]))


def b3d_rig_warnings(root: Path) -> list[str]:
    """Skinned `.b3d` files are exported as static meshes (posed at their STK straight frame): say so for screening."""
    from .b3d_reader import parse_b3d_model

    rigged = []
    for path in sorted(root.rglob("*")):
        if path.suffix.lower() != ".b3d" or path.name.startswith("._") or not path.is_file():
            continue
        try:
            if parse_b3d_model(path.read_bytes(), path.name).rigged:
                rigged.append(path.name)
        except ValueError:
            continue  # a model the conversion reads raises there; an unused broken file is not a failure
    return [B3D_RIG_WARNING + ", ".join(rigged[:6])] if rigged else []


def _convert_kart(
    root: Path, addon: OnlineAddon, res: ConversionResult, work_dir: Optional[Path] = None, repo_root: Path = REPO_ROOT
) -> dict[str, Any]:
    from .kart_emit import convert_kart

    kart = ET.parse(root / "kart.xml").getroot()
    kart_type = (kart.get("type") or "medium").lower()
    if kart_type not in ("light", "medium", "heavy"):
        kart_type = "medium"
        res.warnings.append("unknown kart class; using medium")
    model_file = kart.get("model-file", "")
    if not model_file or not (root / model_file).is_file():
        raise ValueError("kart.xml names no readable model-file")
    if not model_file.lower().endswith((".spm", ".b3d")):
        raise ValueError(f"unsupported kart mesh format ({Path(model_file).suffix or 'unknown'}); only .spm and .b3d convert")
    icon = kart.get("icon-file", "")
    if icon and (root / icon).is_file():
        res.icon_path = str(root / icon)
    out_dir = (work_dir or root.parent) / "kart_out"
    repaired: list[str] = []
    report = convert_kart(
        root,
        out_dir / "model.json",
        out_dir / "glb",
        revision=str(addon.revision),
        max_triangles=MAX_MESH_TRIANGLES,
        keep_untextured=True,
        repair_normals=repaired,
    )
    warn_rebuilt_normals(repaired, res)
    _kart_visuals(root, report, res, repo_root=repo_root)
    hat_el = kart.find("hat")
    if hat_el is not None and res.visuals:
        hat_pos = [float(x) for x in (hat_el.get("position") or "0 0 0").split()[:3]]
        hat_rot = [float(x) for x in (hat_el.get("rotation") or "0 0 0").split()[:3]]
        hat_scl = [float(x) for x in (hat_el.get("scale") or "1 1 1").split()[:3]]
        hat_anchor = {
            "position": hat_pos,
            "rotation": hat_rot,
            "scale": hat_scl,
            "bone": hat_el.get("bone") or "",
        }
        res.visuals[0].setdefault("attrs", {})["HatAnchorJson"] = json.dumps(hat_anchor, separators=(",", ":"))
    if addon.id in ADDON_WHEEL_CLEARANCE:
        lift_to_wheel_clearance(res.visuals)
    validate_visual_limits(res)
    chassis = report["body_driver_combined_bounds_studs"]
    return {
        "schema": SCHEMA,
        "kind": "kart",
        "kartData": {
            "kartId": addon.roblox_id,
            "name": addon.name,
            "kartType": kart_type,
            "modelFile": model_file,
            "iconFile": icon,
            "dims": _kart_hitbox(report),
            "chassis": {"min": chassis["min"], "max": chassis["max"], "size": chassis["size"]},
        },
        "credits": credit_line(addon),
    }


def _convert_track(
    root: Path, addon: OnlineAddon, work_dir: Path, repo_root: Path, music_ids: dict[str, str], res: ConversionResult
) -> None:
    from .track_emit import build_track_collision_chunks, export_track_glbs
    from .track_environment import parse_environment
    from .track_profiles import get_profile
    from .xml_parser import parse_track_xml

    info = parse_track_xml(root / "track.xml")
    if info.is_cutscene or info.is_internal:
        raise ValueError("cutscene/internal tracks are not playable")
    if info.is_soccer:
        res.kind = "soccer"
    elif info.is_arena or addon.type == "arena":
        res.kind = "arena"
    else:
        res.kind = "track"
    res.modes = arena_modes(res.kind, info.is_arena, info.is_ctf, info.is_soccer)
    assets_root = repo_root.parent / "stk-assets"
    assets_arg = assets_root if assets_root.is_dir() else None
    if assets_arg is None:
        res.warnings.append(MISSING_STK_ASSETS_WARNING)
    glb_dir = work_dir / "glb"
    glb_dir.mkdir(parents=True, exist_ok=True)
    profile = get_profile(root.name)
    res.warnings.extend(rebuild_bundled_libraries(root, assets_arg))
    res.warnings.extend(prune_absent_props(root, assets_arg))
    # Before the export: whether a texture is a cutout decides how its vertex colours can be kept.
    scene_libraries = sorted({el.get("name", "") for el in ET.parse(root / "scene.xml").iter("library")} - {""})
    mats = load_material_meta(root, assets_arg, scene_libraries)
    masked = merge_mask_textures(root, assets_arg, mats, load_base_texture_ids(repo_root))

    def is_cutout(tex_name: str) -> bool:
        file_name = masked.get(tex_name.lower(), tex_name)
        dirs = [root] + ([assets_arg / "textures"] if assets_arg is not None else [])
        found = next((d / file_name for d in dirs if file_name and (d / file_name).is_file()), None)
        mat = mats.get(tex_name.lower(), {})
        return is_translucent(mat, found) and not is_additive_fx(mat, tex_name)

    # A stock foliage texture is `grass` in the game's own materials.xml, so the stock trees carry wind weights. A map that
    # redeclares it as plain alphatest (another-soccer-field) would get black leaves out of them.
    stock_mats = load_material_meta(Path(), assets_arg) if assets_arg is not None else {}

    def takes_tint(tex_name: str) -> bool:
        low = tex_name.lower()
        shaders = {str(table.get(low, {}).get("shader") or "solid") for table in (mats, stock_mats)}
        return not shaders & UNTINTED_SHADERS

    # include_aux: models placed straight in scene.xml (animated hazards such as falling cubes) must get visuals too.
    repaired: list[str] = []
    report = export_track_glbs(
        root, glb_dir, assets_root=assets_arg, profile=profile, include_aux=True, snap_lap_line=True,
        alpha_rows=alpha_rows_lookup(root, assets_arg, masked), max_triangles=MAX_MESH_TRIANGLES,
        keep_vertex_colors=True, repair_normals=repaired, tile_aux=True, is_cutout=is_cutout,
        takes_tint=takes_tint,
    )
    warn_rebuilt_normals(repaired, res)
    chunks = build_track_collision_chunks(root, profile=profile, assets_root=assets_arg)
    from .track_emit import load_material_flags

    library_names = sorted({p["library_name"] for p in report.get("libraryProxies", [])})
    report["materials"] = materials_json(chunks, load_material_flags(root, assets_arg, library_names))
    apply_slope_grip(addon.id, chunks, report["materials"])
    chunks = split_curved_collision(
        addon.id,
        chunks,
        report["materials"],
        report.get("drivelineQuadCenters", []),
        report.get("drivelineBranches", []),
    )
    chunks = chunks + hole_patch_chunks(addon.id, chunks)
    report["libraryNames"] = library_names
    from .track_environment import build_tunnel_fill_lights, parse_environment, parse_scene_lights

    env: Optional[dict[str, Any]] = None
    try:
        env = parse_environment(root / "scene.xml", info.is_during_day)
        scene_lights = parse_scene_lights(root / "scene.xml", assets_arg, is_during_day=info.is_during_day)
        has_lava = any(
            any(k in str(mat_name).lower() for k in ("lava", "magma", "fire", "flame"))
            for mat_name in report.get("materials", {})
        )
        fill_lights = build_tunnel_fill_lights(env, report.get("drivelineQuadCenters", []), scene_lights, has_lava)
        all_lights = scene_lights + fill_lights
        if all_lights:
            env["pointLights"] = all_lights
    except Exception as exc:
        res.warnings.append(f"lighting profile skipped: {exc}")
    music = pick_music(list(info.music), music_ids)
    if info.music and not music:
        res.warnings.append("no verified STK music matches this add-on; the default music plays")
    if not report.get("startTransforms"):
        raise ValueError("no start positions")
    if addon.id in ADDON_CENTRE_START_GRID:
        centre_start_slots(report, root)
    res.metadata = {
        "schema": SCHEMA,
        "kind": "track",
        "addonType": res.kind,
        "trackData": report_to_track_data(report, addon, info, music, env),
        "credits": credit_line(addon),
    }
    apply_updrafts(addon.id, res.metadata["trackData"])
    apply_movers_run_before_go(addon.id, res.metadata["trackData"])
    res.collision_chunks = chunks
    if res.kind == "track":
        ground_y = subdivide_driveline_ground_y(
            report.get("drivelineQuadCenters", []),
            report.get("drivelineGroundY", []),
        )
        problems = lap_walk_problems(res.metadata["trackData"], ground_y)
        problems += check_line_surface_problems(res.metadata["trackData"], surface_probe(chunks))
        if problems:
            raise ValueError("synthetic lap walk failed: " + "; ".join(problems))
    shot = ET.parse(root / "track.xml").getroot().get("screenshot", "")
    if shot and (root / shot).is_file():
        res.icon_path = str(root / shot)
    _attach_mode_data(root, work_dir, repo_root, res)
    scene_scroll = parse_animated_textures(ET.parse(root / "scene.xml").getroot())
    ctx = VisualContext(root, assets_arg, repo_root, res, report["libraryNames"], scene_scroll)
    ctx.masked = masked
    _collect_sky(env, root, ctx.base_ids, res)
    _track_visuals(report, ctx)
    ctx.summarize()
    validate_visual_limits(res)
    movers = [o for o in report.get("trackObjects", []) if o.get("kind") == "mover"]
    if movers:
        res.warnings.append(f"{len(movers)} animated track object(s) exported as TrackObjectWorld movers")
    if report.get("unsupported"):
        res.warnings.append("unsupported scene features: " + "; ".join(map(str, report["unsupported"][:5])))


def _collect_sky(env: Optional[dict[str, Any]], root: Path, base_ids: dict[str, str], res: ConversionResult) -> None:
    """Resolve the scene.xml `<sky-box>` faces to uploadable (bundled) or already-uploaded (base) images.

    The environment keeps `skyBoxFiles` (names); `emit_addon_rbxmx` writes the `skyBox` asset ids once the bundled
    faces are uploaded. The box is all-or-nothing: a partial box would render black seams.
    """
    files = (env or {}).get("skyBoxFiles")
    if not files:
        _solid_sky((env or {}).get("skyColor"), root, res)
        return
    faces: dict[str, dict[str, str]] = {}
    missing: list[str] = []
    for face, name in files.items():
        if (root / name).is_file():
            faces[face] = {"file": name, "baseId": ""}
        elif base_ids.get(name.lower()):
            faces[face] = {"file": name, "baseId": base_ids[name.lower()]}
        else:
            missing.append(name)
    if missing:
        res.warnings.append(
            "sky box skipped (no bundled or already-uploaded copy; stock texture without a license grant): "
            + ", ".join(sorted(set(missing)))
        )
        return
    res.sky_faces = faces
    for info in faces.values():
        if not info["baseId"]:
            res.textures.append(str(root / info["file"]))


def _solid_sky(color: Optional[list[int]], root: Path, res: ConversionResult) -> None:
    """A track with `<sky-color>` and no `<sky-box>`: the same one-colour image on all six faces."""
    if not color:
        return
    from .substitute_textures import write_png
    from .track_environment import SKY_FACES

    path = root / SKY_COLOR_FILE
    r, g, b = (max(0, min(255, int(c))) for c in color[:3])
    write_png(path, SKY_COLOR_SIZE, SKY_COLOR_SIZE, [(r, g, b, 255)] * SKY_COLOR_SIZE**2)
    res.sky_faces = {face: {"file": SKY_COLOR_FILE, "baseId": ""} for face in SKY_FACES}
    res.textures.append(str(path))


def _track_visuals(report: dict[str, Any], ctx: VisualContext) -> None:
    """Placeholders for the track mesh, placed track-dir models and library props, mirroring emit_track_rbxmx.

    Every part is rotated by FLIP_Y180_MAT3 (the Open Cloud glb import turn), composed with the scene transform.
    """
    from .track_emit import _transform_local_center, compose_stk_transforms

    flip = flip_y180_mat3() if ADDON_IMPORT_FLIP_Y180 else IDENTITY_MAT3
    for sp in report.get("submeshes", []):
        ctx.add(sp, sp["part_name"], sp["world_center_studs"], flip)

    aux_by_model: dict[str, list[dict[str, Any]]] = {}
    for sp in report.get("auxMeshes", []):
        if sp.get("model") is not None:
            aux_by_model.setdefault(sp["model"], []).append(sp)
    for n, inst in enumerate(report.get("auxInstances", []), 1):
        if not inst.get("visual", True):
            continue
        scl = inst["scale"]
        eff = [1.0, 1.0, 1.0] if inst.get("objectId") and any(abs(c) <= 1e-4 for c in scl) else scl
        for sp in aux_by_model.get(inst["model"], []):
            wpos, worient = _transform_local_center(
                inst["posStk"], inst["hprDeg"], eff, sp["world_center_studs"], ADDON_IMPORT_FLIP_Y180
            )
            obj_id = str(inst.get("objectId") or "")
            extra: dict[str, Any] = {}
            if obj_id:
                extra["TrackObjectId"] = obj_id
                if eff is not scl:
                    extra["BaseScaleUnit"] = True  # zero-scale IPO keyframes: the presenter rescales from unit size
            ctx.add(sp, f"Aux_{n:03d}_{sp['part_name']}", wpos, worient, (eff[0], eff[1], eff[2]), extra or None, True, obj_id)

    lib_by_key: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for sp in report.get("libraryMeshes", []):
        lib_by_key.setdefault((sp["library_name"], sp.get("model", "")), []).append(sp)
    for proxy in report.get("libraryProxies", []):
        subs = lib_by_key.get((proxy["library_name"], proxy.get("model", "")), [])
        if not subs:
            continue
        pos, hpr, scl = compose_stk_transforms(
            (tuple(proxy["posStk"]), tuple(proxy["hprDeg"]), tuple(proxy["scale"])),  # type: ignore[arg-type]
            (
                tuple(proxy.get("childPosStk", (0, 0, 0))),  # type: ignore[arg-type]
                tuple(proxy.get("childHprDeg", (0, 0, 0))),  # type: ignore[arg-type]
                tuple(proxy.get("childScale", (1, 1, 1))),  # type: ignore[arg-type]
            ),
        )
        p_scale = proxy.get("scale", (1, 1, 1))
        for sp in subs:
            wpos, worient = _transform_local_center(pos, hpr, scl, sp["world_center_studs"], ADDON_IMPORT_FLIP_Y180)
            extra_attrs: dict[str, Any] = {}
            if proxy.get("objectId"):
                extra_attrs["TrackObjectId"] = proxy["objectId"]
            if len(p_scale) >= 3 and float(p_scale[1]) > 1.05 and float(p_scale[1]) > max(float(p_scale[0]), float(p_scale[2])) * 1.05:
                extra_attrs["ParentScaleY"] = float(p_scale[1])
            ctx.add(
                sp,
                f"Prop_{proxy['index']:03d}_{proxy['library_name']}_{sp['submesh_index']}"
                + (f"_p{sp['chunk']}" if sp.get("chunk") else ""),
                wpos,
                worient,
                (float(scl[0]), float(scl[1]), float(scl[2])),
                extra_attrs or None,
            )


_SCRIPT_MESSAGE_RE = re.compile(
    r'GUI::(displayStaticMessage|displayMessage)\s*\(\s*"((?:[^"\\\n]|\\.)*)"'
)


def parse_script_messages(script: str) -> Optional[dict[str, Any]]:
    """The literal banners a map's scripting.as shows from `onStart` (script_gui.cpp:L92-L140), or None.

    A static message stays on screen (the objective); queued ones are tips. Calls outside `onStart` react to game
    events we do not run. Strings with links are dropped (Roblox Community Standards).
    """
    code = re.sub(r"//[^\n]*|/\*.*?\*/", "", script, flags=re.DOTALL)
    start = re.search(r"\bvoid\s+onStart\s*\(\s*\)\s*\{", code)
    if start is None:
        return None
    depth, end = 1, start.end()
    while end < len(code) and depth > 0:
        depth += {"{": 1, "}": -1}.get(code[end], 0)
        end += 1
    objective: Optional[str] = None
    tips: list[str] = []
    for call, text in _SCRIPT_MESSAGE_RE.findall(code[start.end() : end]):
        if URL_RE.search(text):
            continue
        if call == "displayStaticMessage":
            objective = text  # a later static message replaces the earlier one (message_queue.cpp addStatic)
        else:
            tips.append(text)
    if objective is None and not tips:
        return None
    return {**({"objective": objective} if objective is not None else {}), "tips": tips}


def _attach_mode_data(root: Path, work_dir: Path, repo_root: Path, res: ConversionResult) -> None:
    """Navmesh, goal lines, ball physics (arena/soccer) and easter-egg positions, via the existing emitters.

    Those emitters expect an `<assets_root>/tracks/<id>` layout, so the extracted add-on is copied into one.
    Each part is optional: a failure is a warning, not a failed conversion.
    """
    layout = work_dir / "layout"
    dest = layout / "tracks" / root.name
    if not dest.exists():
        shutil.copytree(root, dest)
    if res.kind in ("arena", "soccer"):
        try:
            from .arena_emit_data import build_arena_data

            res.metadata["arenaData"] = build_arena_data(root.name, layout, repo_root)
            script = root / "scripting.as"
            messages = parse_script_messages(script.read_text(encoding="utf-8", errors="replace")) if script.is_file() else None
            if messages is not None:
                res.metadata["arenaData"]["messages"] = messages
        except Exception as exc:
            res.warnings.append(f"arena data skipped: {type(exc).__name__}: {exc}")
    if res.kind == "track":
        try:
            from .easter_egg_emit import collect_addon_eggs

            assets_root = repo_root.parent / "stk-assets"
            eggs = collect_addon_eggs(root, assets_root if assets_root.is_dir() else None)
            if eggs:
                res.metadata["eggs"] = eggs
                res.modes = egg_modes(res.kind, eggs)
        except Exception as exc:
            res.warnings.append(f"easter eggs skipped: {type(exc).__name__}: {exc}")


# ----------------------------------------------------------------------------- .rbxmx emission (zero script)


def chunk_text(text: str, size: int = CHUNK_CHARS) -> list[str]:
    return [text[i : i + size] for i in range(0, len(text), size)] or [""]


def _xml_escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def encode_attrs(attrs: dict[str, Any]) -> str:
    from .track_emit import _encode_rbx_attrs_binary

    return _encode_rbx_attrs_binary(attrs)


def _string_value_item(ref: list[int], name: str, value: str) -> str:
    ref[0] += 1
    return (
        f'<Item class="StringValue" referent="RBX{ref[0]}"><Properties>'
        f'<string name="Name">{_xml_escape(name)}</string>'
        f'<string name="Value">{_xml_escape(value)}</string>'
        "</Properties></Item>"
    )


def _collision_batches(chunks: list[dict[str, Any]]) -> list[str]:
    batches: list[str] = []
    pieces: list[str] = []
    size = 2
    for chunk in chunks:
        piece = json.dumps(chunk, separators=(",", ":"))
        if pieces and size + len(piece) + 1 > CHUNK_CHARS:
            batches.append("[" + ",".join(pieces) + "]")
            pieces, size = [], 2
        pieces.append(piece)
        size += len(piece) + 1
    if pieces:
        batches.append("[" + ",".join(pieces) + "]")
    return batches


def apply_sky_ids(result: ConversionResult, texture_ids: dict[str, str]) -> dict[str, Any]:
    """A copy of the metadata whose environment carries `skyBox` (rbxassetid:// per face) when every face resolved."""
    metadata = json.loads(json.dumps(result.metadata))
    env = (metadata.get("trackData") or {}).get("environment")
    if not isinstance(env, dict) or not result.sky_faces:
        return metadata
    box: dict[str, str] = {}
    for face, info in result.sky_faces.items():
        image_id = info["baseId"] or str(texture_ids.get(Path(info["file"]).name, ""))
        if not re.fullmatch(r"\d+", image_id):
            return metadata  # dry run / failed upload: no partial box
        box[face] = "rbxassetid://" + image_id
    env["skyBox"] = box
    return metadata


def _alpha_surface_appearance(attrs: dict[str, Any], next_ref: Any) -> str:
    """Pre-serialized SurfaceAppearance for alpha-cutout props (leaves). SurfaceAppearance.ColorMap needs Plugin
    capability, so a runtime Script can never write it: it must be deserialized from the .rbxmx instead."""
    tex = attrs.get("TextureImageId")
    if "KartRole" in attrs or attrs.get("AlphaMode") != 1 or not tex or not str(tex).isdigit():
        return ""
    color = ""
    if all(isinstance(attrs.get(k), (int, float)) for k in ("TintR", "TintG", "TintB")):
        r, g, b = (attrs[k] / 255.0 for k in ("TintR", "TintG", "TintB"))
        color = f'<Color3 name="Color"><R>{r:.6f}</R><G>{g:.6f}</G><B>{b:.6f}</B></Color3>'
    return (
        f'<Item class="SurfaceAppearance" referent="{next_ref()}"><Properties>'
        '<string name="Name">SurfaceAppearance</string>'
        f'<Content name="ColorMap"><url>rbxassetid://{tex}</url></Content>'
        '<token name="AlphaMode">1</token>'
        f"{color}"
        "</Properties></Item>"
    )


def emit_addon_rbxmx(result: ConversionResult, addon: OnlineAddon, asset_ids: Optional[dict[str, Any]] = None) -> str:
    """One standalone Model: Visuals, Collision (StringValue JSON chunks), Metadata (StringValue JSON chunks)."""
    asset_ids = asset_ids or {}
    ref = [0]

    def next_ref() -> str:
        ref[0] += 1
        return f"RBX{ref[0]}"

    metadata = apply_sky_ids(result, asset_ids.get("textures", {}))
    meta_json = json.dumps(metadata, separators=(",", ":"), ensure_ascii=True)
    model_attrs = {
        "AddonId": addon.roblox_id,
        "AddonType": result.kind,
        "Revision": str(addon.revision),
        "SchemaVersion": SCHEMA,
        "Credits": credit_line(addon),
    }
    out: list[str] = [
        '<roblox xmlns:xmime="http://www.w3.org/2005/05/xmlmime" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
        'xsi:noNamespaceSchemaLocation="http://www.roblox.com/roblox.xsd" version="4">',
        f'<Item class="Model" referent="{next_ref()}"><Properties>'
        f'<string name="Name">{_xml_escape(addon.roblox_id)}</string>'
        f'<BinaryString name="AttributesSerialize">{encode_attrs(model_attrs)}</BinaryString></Properties>',
        f'<Item class="Folder" referent="{next_ref()}"><Properties><string name="Name">Visuals</string></Properties>',
    ]
    # Visuals: anchored, non-colliding, non-queryable (CanQuery = false) placeholder parts; AddonService swaps in
    # the MeshPart found inside the glb Model named by `MeshModelAssetId` (uploaded by --publish) at load time.
    for v in result.visuals:
        attrs: dict[str, Any] = {"TextureName": Path(v["texture"]).name if v["texture"] else ""}
        attrs.update(v.get("attrs", {}))
        if "KartRole" not in attrs:
            attrs["RoughnessImageId"] = matte_roughness_id()  # same default matte map the built-in tracks use
        mesh_id = asset_ids.get("meshes", {}).get(v.get("mesh", v["name"]))
        if mesh_id:
            attrs["MeshModelAssetId"] = str(mesh_id)
        tex_id = asset_ids.get("textures", {}).get(Path(v["texture"]).name) if v["texture"] else None
        if tex_id:
            attrs["TextureImageId"] = str(tex_id)  # an Image asset id: valid for MeshPart.TextureID as-is
        cx, cy, cz = v["center"]
        o = v.get("orient") or IDENTITY_MAT3
        sx, sy, sz = (max(0.2, float(s)) for s in v["size"])
        surface = _alpha_surface_appearance(attrs, next_ref)
        # Roblox rejects a SurfaceAppearance under a plain Part ("can only be parented to MeshParts": the whole .rbxmx
        # then fails Open Cloud with "Failed to load asset content"), so only those placeholders are MeshParts.
        out.append(
            f'<Item class="{"MeshPart" if surface else "Part"}" referent="{next_ref()}"><Properties>'
            f'<string name="Name">{_xml_escape(v["name"])}</string>'
            '<bool name="Anchored">true</bool><bool name="CanCollide">false</bool>'
            '<bool name="CanQuery">false</bool><bool name="CanTouch">false</bool><bool name="CastShadow">false</bool>'
            f'<Vector3 name="size"><X>{sx}</X><Y>{sy}</Y><Z>{sz}</Z></Vector3>'
            f'<CoordinateFrame name="CFrame"><X>{cx}</X><Y>{cy}</Y><Z>{cz}</Z>'
            f"<R00>{o[0][0]}</R00><R01>{o[0][1]}</R01><R02>{o[0][2]}</R02>"
            f"<R10>{o[1][0]}</R10><R11>{o[1][1]}</R11><R12>{o[1][2]}</R12>"
            f"<R20>{o[2][0]}</R20><R21>{o[2][1]}</R21><R22>{o[2][2]}</R22></CoordinateFrame>"
            f'<BinaryString name="AttributesSerialize">{encode_attrs(attrs)}</BinaryString>'
            "</Properties>"
            f"{surface}"
            "</Item>"
        )
    out.append("</Item>")
    out.append(f'<Item class="Folder" referent="{next_ref()}"><Properties><string name="Name">Collision</string></Properties>')
    for i, body in enumerate(_collision_batches(result.collision_chunks), 1):
        out.append(_string_value_item(ref, f"Chunk_{i:04d}", body))
    out.append("</Item>")
    out.append(f'<Item class="Folder" referent="{next_ref()}"><Properties><string name="Name">Metadata</string></Properties>')
    for i, body in enumerate(chunk_text(meta_json), 1):
        out.append(_string_value_item(ref, f"Part_{i:04d}", body))
    out.append("</Item></Item></roblox>")
    return "".join(out)


FORBIDDEN_CLASSES = ("Script", "LocalScript", "ModuleScript")


def assert_zero_script(rbxmx: str) -> None:
    for cls in FORBIDDEN_CLASSES:
        if f'class="{cls}"' in rbxmx:
            raise ValueError(f"add-on Model contains a {cls}")


# ----------------------------------------------------------------------------- Open Cloud


def creator_context() -> dict[str, Any]:
    cid = os.environ.get("ROBLOX_CREATOR_ID", "").strip()
    if not cid:
        raise RuntimeError("ROBLOX_CREATOR_ID is not set")
    if os.environ.get("ROBLOX_CREATOR_TYPE", "User").strip().lower() == "group":
        return {"creator": {"groupId": cid}}
    return {"creator": {"userId": cid}}


def _multipart(request: dict[str, Any], filename: str, content_type: str, data: bytes) -> tuple[bytes, str]:
    boundary = f"----OpenKartAddon{uuid.uuid4().hex}"
    head = (
        f'--{boundary}\r\nContent-Disposition: form-data; name="request"\r\nContent-Type: application/json\r\n\r\n'
        f"{json.dumps(request, separators=(',', ':'))}\r\n"
        f'--{boundary}\r\nContent-Disposition: form-data; name="fileContent"; filename="{filename}"\r\n'
        f"Content-Type: {content_type}\r\n\r\n"
    ).encode("utf-8")
    return head + data + f"\r\n--{boundary}--\r\n".encode("utf-8"), f"multipart/form-data; boundary={boundary}"


def _call(
    url: str, api_key: str, method: str, body: Optional[bytes], content_type: Optional[str], timeout: float = 90.0
) -> dict[str, Any]:
    headers = {"x-api-key": api_key, "User-Agent": USER_AGENT}
    if content_type:
        headers["Content-Type"] = content_type
    for attempt in range(4):
        req = urllib.request.Request(url, data=body, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8")
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as err:
            if err.code in (429, 500, 502, 503) and attempt < 3:
                time.sleep(2 ** (attempt + 1))
                continue
            raise RuntimeError(f"Open Cloud {method} HTTP {err.code}: {err.read().decode('utf-8', 'replace')[:300]}") from None
    raise RuntimeError("unreachable")


def _await_operation(op: dict[str, Any], api_key: str, timeout: float = 120.0) -> str:
    path = str(op.get("path") or "").lstrip("/")
    deadline = time.monotonic() + timeout
    delay = 1.0
    while not op.get("done"):
        if not path or time.monotonic() > deadline:
            raise TimeoutError("asset operation did not finish")
        time.sleep(delay)
        delay = min(5.0, delay * 1.4)
        base = path if path.startswith("assets/") else f"assets/v1/{path}"
        op = _call(f"{OPEN_CLOUD_BASE}/{base}", api_key, "GET", None, None)
    if op.get("error"):
        raise RuntimeError(f"asset operation failed: {op['error']}")
    asset_id = (op.get("response") or {}).get("assetId")
    if not asset_id:
        raise RuntimeError("operation finished without an assetId")
    return str(asset_id)


def upload_asset(
    api_key: str, asset_type: str, display_name: str, filename: str, content_type: str, data: bytes
) -> str:
    req = {
        "assetType": asset_type,
        "displayName": display_name[:50],
        "description": "OpenKart add-on (unofficial STK port)",
        "creationContext": creator_context(),
    }
    body, ctype = _multipart(req, filename, content_type, data)
    try:
        return _await_operation(_call(ASSETS_ENDPOINT, api_key, "POST", body, ctype), api_key)
    except RuntimeError as exc:
        raise RuntimeError(f"{describe_upload(asset_type, filename, len(data))}: {exc}") from None


def describe_upload(asset_type: str, filename: str, size: int) -> str:
    """`Model altura.rbxmx (142 KB)` / `Image foo.png (12 KB)`: names exactly which upload Open Cloud rejected."""
    kb = f"{size / 1024:.1f} KB" if size < 10 * 1024 else f"{round(size / 1024)} KB"
    return f"{asset_type} {filename} ({kb})"


def upload_image(api_key: str, addon_id: str, path: Path, label: str = "") -> str:
    """Tos-gated image upload returning an Image asset id (usable in ImageLabel.Image / MeshPart.TextureID)."""
    from .open_cloud_upload import check_image_tos_gate

    check_image_tos_gate(path, tos_verified=True)  # an allowlist entry means inspected and cleared
    data = path.read_bytes()
    # Sniff the bytes: a neutral replacement PNG keeps its upstream `.jpg` name (apply_texture_replacements).
    ctype = "image/png" if data[:8] == b"\x89PNG\r\n\x1a\n" or path.suffix.lower() == ".png" else "image/jpeg"
    name = f"{addon_id}:{label or path.stem}"
    return upload_asset(api_key, IMAGE_ASSET_TYPE, name, path.name, ctype, data)


def update_model_asset(api_key: str, asset_id: str, filename: str, data: bytes) -> str:
    """PATCH a new version onto an existing Model asset (upstream revision bump)."""
    body, ctype = _multipart({"assetId": asset_id}, filename, "model/x-rbxm", data)
    try:
        _await_operation(_call(f"{ASSETS_ENDPOINT}/{asset_id}", api_key, "PATCH", body, ctype), api_key)
    except RuntimeError as exc:
        raise RuntimeError(f"{describe_upload('Model(update ' + asset_id + ')', filename, len(data))}: {exc}") from None
    return asset_id


def datastore_entry_url(universe_id: str) -> str:
    return (
        f"{OPEN_CLOUD_BASE}/cloud/v2/universes/{universe_id}/data-stores/{DATASTORE_NAME}/entries/{DATASTORE_ENTRY}"
        "?allowMissing=true"
    )


def datastore_payload(catalog: dict[str, Any]) -> dict[str, Any]:
    """DataStores v2 entry body: `value` holds the catalog document itself."""
    return {"value": catalog}


def push_datastore(api_key: str, universe_id: str, catalog: dict[str, Any]) -> None:
    body = json.dumps(datastore_payload(catalog), separators=(",", ":")).encode("utf-8")
    _call(datastore_entry_url(universe_id), api_key, "PATCH", body, "application/json")


# ----------------------------------------------------------------------------- outputs


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def build_catalog(ledger: dict[str, Any]) -> dict[str, Any]:
    """Public catalog the game reads: published ledger entries only, plain text, no URLs."""
    entries = []
    for e in ledger.get("addons", []):
        if e.get("status") != "published" or not e.get("modelAssetId"):
            continue
        meta = e.get("meta", {})
        entries.append(
            scrub_urls(
                {
                    "id": e["addonId"],
                    "type": e["type"],
                    **({"modes": list(e["modes"])} if e.get("modes") else {}),
                    "name": meta.get("name") or e["addonId"],
                    "designer": meta.get("designer", ""),
                    "license": clean_feed_license(meta.get("license", "")),
                    "revision": e["revision"],
                    "modelAssetId": str(e["modelAssetId"]),
                    "iconAssetId": str(e.get("iconAssetId") or ""),
                    "description": meta.get("description", ""),
                }
            )
        )
    entries.sort(key=lambda x: (x["type"], x["name"].lower()))
    return {"version": SCHEMA, "updatedAt": now_iso(), "addons": entries}


_LUA_ESCAPES = {"\\": "\\\\", '"': '\\"', "\n": "\\n", "\r": "\\r", "\t": "\\t"}


def _lua_str(text: str) -> str:
    """Single-line, double-quoted Luau string literal. Control chars use 3-digit decimal escapes so a following
    digit can never be absorbed; non-ASCII stays as UTF-8."""
    out = []
    for ch in text:
        if ch in _LUA_ESCAPES:
            out.append(_LUA_ESCAPES[ch])
        elif ord(ch) < 0x20 or ord(ch) == 0x7F:
            out.append(f"\\{ord(ch):03d}")
        else:
            out.append(ch)
    return '"' + "".join(out) + '"'


_LUA_STR_RE = re.compile(r'"(?:[^"\\\r\n]|\\.)*"')


def check_lua_strings(text: str) -> None:
    """Raise ValueError if any line of generated Luau has an unterminated or malformed double-quoted string."""
    for n, line in enumerate(text.split("\n"), 1):
        if line.lstrip().startswith("--") or "\r" in line:
            if "\r" in line:
                raise ValueError(f"line {n}: raw carriage return in generated Luau")
            continue
        if '"' in _LUA_STR_RE.sub("", line):
            raise ValueError(f"line {n}: unterminated or malformed string in generated Luau")


def emit_fallback_lua(catalog: dict[str, Any]) -> str:
    lines = [
        "--!strict",
        "-- src/shared/addons/AddonCatalogFallback.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        "-- AUTO-GENERATED by tools/stk2rbx/addon_sync.py: bundled snapshot of the published add-on catalog, used when",
        "-- the live DataStore entry is unreachable (offline Studio). Do not edit by hand.",
        "",
        "return {",
        f"\tversion = {int(catalog.get('version', SCHEMA))},",
        f"\tupdatedAt = {_lua_str(catalog.get('updatedAt', ''))},",
        "\taddons = {",
    ]
    for e in catalog.get("addons", []):
        lines.append("\t\t{")
        for key in ("id", "type", "name", "designer", "license", "modelAssetId", "iconAssetId", "description"):
            lines.append(f"\t\t\t{key} = {_lua_str(str(e.get(key, '')))},")
        if e.get("modes"):
            lines.append(f"\t\t\tmodes = {{ {', '.join(_lua_str(str(m)) for m in e['modes'])} }},")
        lines.append(f"\t\t\trevision = {int(e.get('revision', 0))},")
        lines.append("\t\t},")
    lines += ["\t} :: { any }, -- arenas, soccer fields and tracks with eggs have `modes`", "}", ""]
    out = "\n".join(lines)
    check_lua_strings(out)
    return out


ADDON_CREDITS_MARK = "## Add-ons (weekly sync)"


def emit_credits_section(catalog: dict[str, Any]) -> str:
    lines = [
        ADDON_CREDITS_MARK,
        "",
        "Generated by tools/stk2rbx/addon_sync.py. Plain-text credits only; each add-on keeps its upstream license.",
        "",
        "| Add-on | Type | Designer | License | Coverage scope |",
        "| --- | --- | --- | --- | --- |",
    ]
    for e in catalog.get("addons", []):
        lines.append(f"| {e['name']} | {e['type']} | {e['designer'] or 'unknown'} | {e['license']} | per-add-on |")
    lines.append("")
    return "\n".join(lines)


def update_credits(path: Path, catalog: dict[str, Any]) -> None:
    text = path.read_text(encoding="utf-8") if path.is_file() else ""
    section = emit_credits_section(catalog)
    if ADDON_CREDITS_MARK in text:
        text = text.split(ADDON_CREDITS_MARK)[0].rstrip("\n") + "\n\n" + section
    else:
        text = text.rstrip("\n") + "\n\n" + section
    path.write_text(text, encoding="utf-8", newline="\n")


def review_order(c: Classified) -> tuple[int, int, str]:
    """Allowlisted first, then upstream-featured, then by name: the order candidates are converted and listed."""
    return (0 if c.allowlisted else 1, 0 if c.addon.status & AS_FEATURED else 1, c.addon.name.lower())


def staging_report(
    classified: list[Classified], conversions: dict[str, ConversionResult], total: int, row_limit: int = 40
) -> str:
    """Markdown for the weekly report. Upstream archive URLs are deliberately not listed; ids are enough to review."""
    cands = sorted((c for c in classified if c.state in ("new", "revision_bump")), key=review_order)
    lines = [
        "# Add-on staging report",
        "",
        "Generated by `tools/stk2rbx/addon_sync.py --check --stage`.",
        "",
        f"- Official add-ons in the upstream catalog: **{total}**",
        f"- New or updated and IP-clean: **{len(cands)}**",
        f"- Blocked by the IP filter: {sum(1 for c in classified if c.state == 'blocked')}",
        f"- Not approved/final upstream: {sum(1 for c in classified if c.state == 'unapproved')}",
        f"- Already up to date: {sum(1 for c in classified if c.state == 'up_to_date')}",
        "",
        "To publish a candidate, inspect its textures, then add its id to `assets/addons_allowlist.json` with "
        '`"tos_verified": true` (and `"auto_update": true` to follow future revisions).',
        "",
    ]
    if cands:
        lines += [
            "| Id | Type | Designer | License | Change | Allowlisted | Dry-run conversion |",
            "| --- | --- | --- | --- | --- | --- | --- |",
        ]
        for c in cands[:row_limit]:
            a = c.addon
            change = "new" if c.state == "new" else f"rev {c.ledger_revision} -> {a.revision}"
            conv = conversions.get(a.roblox_id)
            status = "not run" if conv is None else ("ok" if conv.ok else f"FAILED: {conv.error}")
            if conv is not None and conv.ok and conv.warnings:
                status += f" ({len(conv.warnings)} warning(s))"
            kind = conv.kind if conv is not None and conv.kind else a.type
            row = (
                f"| `{a.id}` | {kind} | {a.designer} | {a.license} | {change} | "
                f"{'yes' if c.allowlisted else 'no'} | {status} |"
            )
            lines.append(row.replace("\n", " ").replace("|", "/", 0))
        if len(cands) > row_limit:
            lines.append("")
            lines.append(f"... and {len(cands) - row_limit} more candidates (re-run with `--report-limit` to list them).")
        lines.append("")
    blocked = [c for c in classified if c.state == "blocked"]
    if blocked:
        lines += ["## Blocked", ""] + [f"- `{c.addon.id}`: {c.reason}" for c in blocked[:50]] + [""]
    return "\n".join(lines)


# Upstream id -> revision of every approved add-on an earlier staging run saw. Only staging writes it, so the weekly
# commit never conflicts with a concurrent publish run (which commits the ledger, catalog and feed snapshot).
SEEN_REL = Path("docs") / "addon-staging-seen.json"


def update_seen(path: Path, classified: list[Classified], limit: int = 100) -> str:
    """Record the approved add-ons in the feed and return Markdown naming those that are new or revised since the last
    run. Entries are never dropped or lowered: a cut or lagging feed must not make an old add-on look new again."""
    seen: dict[str, int] = load_json(path, {})
    current = {c.addon.id: c for c in classified if c.state != "unapproved"}
    changed = sorted((i for i, c in current.items() if i not in seen or c.addon.revision > seen[i]), key=str.lower)
    lines = ["## Changes since the last report", ""]
    if not path.is_file():
        lines.append(f"No earlier baseline: recorded {len(current)} approved add-ons. Changes are listed from the next run.")
    elif not changed:
        lines.append("No brand-new or revised upstream add-ons.")
    else:
        new = sum(i not in seen for i in changed)
        lines += [f"**{new} brand-new, {len(changed) - new} revised.**", ""]
        for i in changed[:limit]:
            c = current[i]
            change = f"revised, rev {seen[i]} -> {c.addon.revision}" if i in seen else "brand-new"
            note = ", blocked by the IP filter" if c.state == "blocked" else (", allowlisted" if c.allowlisted else "")
            lines.append(f"- `{i}` ({c.addon.type}): {change}{note}")
        if len(changed) > limit:
            lines.append(f"- ... and {len(changed) - limit} more (see the diff of `{SEEN_REL.as_posix()}`)")
    if changed:
        seen.update({i: current[i].addon.revision for i in changed})
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(seen, indent=0, sort_keys=True) + "\n", encoding="utf-8", newline="\n")
    return "\n".join(lines) + "\n"


# ----------------------------------------------------------------------------- orchestration


XML_FETCH_ATTEMPTS = 4
XML_FETCH_BACKOFF_S = 1.0  # doubled after each failed attempt: 1 s, 2 s, 4 s
XML_CACHE_NAME = "online_assets.cache.xml"  # under <repo>/build (gitignored)
XML_SNAPSHOT_REL = Path("assets") / "online_assets_snapshot.xml"  # committed: CI runners start clean every run
XML_ROOT_CLOSE = "</assets>"
XML_READ_CHUNK = 64 * 1024

_TAG_RE = re.compile(r"<(/?)([A-Za-z_][\w.:-]*)((?:\s+[^<>]*?)?)(/?)>")


def recover_truncated_xml(text: str) -> str:
    """Make a feed cut off mid-stream well-formed: drop the trailing partial token, close every open element.

    Only used after the download was retried and no complete copy was reachable. Whatever entries were fully
    received survive; the half-received one is discarded (it cannot be trusted).
    """
    text = text.replace("\x00", "")
    cut = text.rfind(">")
    if cut < 0:
        raise ValueError("no complete XML token in the downloaded feed")
    text = text[: cut + 1]
    stack: list[str] = []
    opened = 0
    for m in _TAG_RE.finditer(text):
        closing, name, _attrs, selfclose = m.groups()
        if selfclose:
            continue
        if closing:
            if name in stack:
                while stack and stack.pop() != name:
                    pass
        else:
            stack.append(name)
            opened += 1
    if not opened:
        raise ValueError("the downloaded feed was cut off before its root element was complete")
    return text + "".join(f"</{n}>" for n in reversed(stack))


def _decode_body(raw: bytes, encoding: str) -> bytes:
    """Undo Content-Encoding gzip/deflate (urllib does not). Output is capped at MAX_XML_BYTES + 1."""
    enc = (encoding or "").strip().lower()
    if enc in ("", "identity"):
        return raw
    if enc in ("gzip", "x-gzip"):
        wbits_options = [16 + zlib.MAX_WBITS]
    elif enc == "deflate":
        wbits_options = [zlib.MAX_WBITS, -zlib.MAX_WBITS]  # zlib-wrapped, then raw deflate
    else:
        raise ValueError(f"unsupported Content-Encoding {encoding!r}")
    last: Optional[zlib.error] = None
    for wbits in wbits_options:
        try:
            return zlib.decompressobj(wbits).decompress(raw, MAX_XML_BYTES + 1)
        except zlib.error as exc:
            last = exc
    raise ValueError(f"undecodable {enc} body: {last}")


def normalize_feed_urls(text: str) -> str:
    """Point the legacy `http://addons...` download/image URLs of dl/xml/assets.xml at the live download host."""
    return text.replace(LEGACY_DL_PREFIX, LIVE_DL_PREFIX)


def is_complete_feed(text: str) -> bool:
    """A usable feed ends with the closing root tag and parses."""
    if not text.rstrip().endswith(XML_ROOT_CLOSE):
        return False
    try:
        ET.fromstring(text)
    except ET.ParseError:
        return False
    return True


def fetch_online_assets_text(
    url: str = ONLINE_ASSETS_URL,
    attempts: int = XML_FETCH_ATTEMPTS,
    backoff_s: float = XML_FETCH_BACKOFF_S,
    opener: Any = None,
    sleep: Any = time.sleep,
) -> tuple[str, bool]:
    """Download the catalog XML, retrying with exponential backoff until a complete, well-formed copy arrives.

    The body is read in chunks until EOF, gzip/deflate is decoded, and complete means: the transferred byte count
    matches `Content-Length` (when sent), the text ends with the closing root tag and the XML parses. Returns
    (text, complete). When every attempt came back truncated the longest body is returned with complete=False
    so the caller can choose between it and a cached copy. Raises only when nothing at all could be downloaded.
    """
    opener = opener or urllib.request.urlopen
    best: Optional[str] = None
    last_exc: Optional[BaseException] = None
    for attempt in range(max(1, attempts)):
        if attempt:
            sleep(backoff_s * (2 ** (attempt - 1)))
        try:
            req = urllib.request.Request(
                url, headers={"User-Agent": USER_AGENT, "Accept-Encoding": "gzip, deflate", "Accept": "application/xml, text/xml"}
            )
            chunks: list[bytes] = []
            total = 0
            short_read: Optional[BaseException] = None
            with opener(req, timeout=60.0) as resp:
                headers = getattr(resp, "headers", None) or {}
                declared = headers.get("Content-Length")
                encoding = headers.get("Content-Encoding") or ""
                try:
                    while True:
                        chunk = resp.read(XML_READ_CHUNK)
                        if not chunk:
                            break
                        chunks.append(chunk)
                        total += len(chunk)
                        if total > MAX_XML_BYTES:
                            raise ValueError("online_assets.xml is implausibly large")
                except http.client.IncompleteRead as exc:  # connection dropped mid-body: keep what arrived
                    chunks.append(exc.partial)
                    total += len(exc.partial)
                    short_read = exc
            raw = b"".join(chunks)
            try:
                decoded = _decode_body(raw, encoding)
            except ValueError as exc:
                last_exc = exc  # a gzip stream cut mid-way fails here; try again
                continue
            if len(decoded) > MAX_XML_BYTES:
                raise ValueError("online_assets.xml is implausibly large")
            body = decoded.decode("utf-8", errors="replace")
            if short_read is not None or (declared is not None and str(declared).strip().isdigit() and total != int(declared)):
                last_exc = short_read or ValueError(f"short read: got {total} of {declared} bytes")
                best = body if best is None or len(body) > len(best) else best
                continue
            if not is_complete_feed(body):
                last_exc = ValueError(f"feed is not a complete document (no closing {XML_ROOT_CLOSE}, or malformed)")
                best = body if best is None or len(body) > len(best) else best
                continue
            return body, True
        except (urllib.error.URLError, http.client.HTTPException, OSError, TimeoutError) as exc:
            last_exc = exc
    if best is not None:
        return best, False
    raise RuntimeError(f"could not download online_assets.xml after {attempts} attempts: {last_exc}")


def apply_partial_feed_guard(classified: list[Classified], ledger: dict[str, Any]) -> list[str]:
    """Rules for a feed that upstream itself serves cut off (its Content-Length matches the cut body, so retrying never
    helps). Entries that arrived whole are trustworthy and the cut tail is simply not seen: nothing is removed because an
    id is missing, and an entry OLDER than the ledger (a stale duplicate whose newer twin was cut off) is never
    re-published. Returns the upstream ids of ledger add-ons that were not seen."""
    for c in classified:
        if c.ledger_revision is not None and c.addon.revision < c.ledger_revision:
            c.state, c.publishable = "up_to_date", False
    seen = {c.addon.roblox_id for c in classified}
    return sorted(e["upstreamId"] for e in ledger.get("addons", []) if e.get("addonId") not in seen and e.get("upstreamId"))


def _write_complete_copy(path: Path, text: str) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.is_file() or path.read_text(encoding="utf-8") != text:
            path.write_text(text, encoding="utf-8", newline="\n")
    except OSError:
        pass  # cache and snapshot are optimisations only


def load_catalog_source(args: argparse.Namespace) -> tuple[list[OnlineAddon], str]:
    """Catalog from --xml-file, else the live feed. A truncated feed never crashes the run: retry, then use the
    last complete copy (<repo>/build/online_assets.cache.xml, then the committed assets/online_assets_snapshot.xml
    because CI runners start clean), then a repaired partial body. Every complete download refreshes both copies."""
    if args.xml_file:
        return parse_online_assets_xml(Path(args.xml_file).read_text(encoding="utf-8")), "file"
    repo_root = Path(getattr(args, "repo_root", REPO_ROOT))
    cache = repo_root / "build" / XML_CACHE_NAME
    snapshot = repo_root / XML_SNAPSHOT_REL
    try:
        text, complete = fetch_online_assets_text()
    except RuntimeError as exc:
        text, complete = "", False
        print(f"[addon_sync] WARNING {exc}", file=sys.stderr)
    if complete:
        _write_complete_copy(cache, text)
        _write_complete_copy(snapshot, text)
        return parse_online_assets_xml(text), "online"
    # The primary feed is cut off server-side: the full export of the same catalog is a different, complete file.
    try:
        full, full_complete = fetch_online_assets_text(ONLINE_ASSETS_FALLBACK_URL)
    except RuntimeError as exc:
        full, full_complete = "", False
        print(f"[addon_sync] WARNING full-export fallback unreachable: {exc}", file=sys.stderr)
    if full_complete:
        full = normalize_feed_urls(full)
        print("[addon_sync] WARNING the primary feed arrived truncated; using the complete full export instead", file=sys.stderr)
        _write_complete_copy(cache, full)
        _write_complete_copy(snapshot, full)
        return parse_online_assets_xml(full), "online-full"
    for path, label, source in ((cache, "last complete cached copy", "cache"), (snapshot, "committed snapshot", "snapshot")):
        if path.is_file():
            saved = path.read_text(encoding="utf-8")
            if is_complete_feed(saved):
                print(f"[addon_sync] WARNING the upstream feed arrived truncated; using the {label}", file=sys.stderr)
                return parse_online_assets_xml(saved), source
            print(f"[addon_sync] WARNING ignoring {path.name}: not a complete feed", file=sys.stderr)
    if text:
        try:
            repaired = recover_truncated_xml(text)
        except ValueError as exc:
            raise RuntimeError(f"online_assets.xml arrived truncated and no complete copy exists: {exc}") from exc
        print("[addon_sync] WARNING the upstream feed arrived truncated and no complete copy exists; using the repaired partial feed", file=sys.stderr)
        return parse_online_assets_xml(repaired), "online-partial"
    raise RuntimeError("online_assets.xml is unreachable and no complete copy exists")


def obtain_zip(addon: OnlineAddon, args: argparse.Namespace, dest: Path) -> Path:
    if args.zip:
        return Path(args.zip)
    path = dest / f"{addon.id}.zip"
    path.write_bytes(fetch_url(addon.file))
    return path


def run(args: argparse.Namespace) -> int:
    repo = Path(args.repo_root).resolve()
    assets = repo / "assets"
    blocklist = load_json(assets / "addons_blocklist.json", {"keywords": DEFAULT_BLOCK_KEYWORDS, "blocked_ids": []})
    allowlist = load_json(assets / "addons_allowlist.json", {"addons": {}})
    ledger = load_json(assets / "addons_ledger.json", {"addons": []})
    addons, source = load_catalog_source(args)
    classified = classify(addons, ledger, allowlist, blocklist)
    if source in ("online-partial", "snapshot"):
        lost = apply_partial_feed_guard(classified, ledger)
        print(f"[addon_sync] partial feed: {len(addons)} entries read; ledger add-ons not seen (cut off): {lost or 'none'}")
    cands = [c for c in classified if c.state in ("new", "revision_bump")]
    print(
        f"[addon_sync] source={source} official add-ons={len(addons)} candidates={len(cands)} "
        f"blocked={sum(c.state == 'blocked' for c in classified)} "
        f"unapproved={sum(c.state == 'unapproved' for c in classified)} "
        f"up-to-date={sum(c.state == 'up_to_date' for c in classified)}"
    )
    work_root = Path(tempfile.mkdtemp(prefix="addon_sync_"))
    conversions: dict[str, ConversionResult] = {}
    try:
        targets = sorted((c for c in cands if c.publishable) if args.publish else cands, key=review_order)
        if args.only:
            targets = [c for c in targets if c.addon.id == args.only]
        limit = args.max_batch if args.publish else args.max_candidates
        if (args.stage and not args.no_convert) or args.publish or args.convert:
            for c in targets[: max(0, limit)]:
                work = work_root / c.addon.id
                work.mkdir(parents=True, exist_ok=True)
                try:
                    conv = convert_addon_zip(obtain_zip(c.addon, args, work), c.addon, work, repo)
                except Exception as exc:
                    conv = ConversionResult(False, c.addon.roblox_id, c.addon.type, error=f"{type(exc).__name__}: {exc}")
                conversions[c.addon.roblox_id] = conv
                print(f"[addon_sync] convert {c.addon.id}: {'ok' if conv.ok else 'FAILED ' + conv.error}")
        if args.stage:
            out = repo / "docs" / "addon-staging-report.md"
            out.parent.mkdir(parents=True, exist_ok=True)
            report = staging_report(classified, conversions, len(addons), args.report_limit)
            out.write_text(report, encoding="utf-8", newline="\n")
            print(f"[addon_sync] wrote {out.relative_to(repo)}")
            changes = update_seen(repo / SEEN_REL, classified)
            if args.summary_file:
                note = "" if source in ("online", "online-full", "file") else f"Upstream feed was cut off: read from `{source}`.\n\n"
                with open(args.summary_file, "a", encoding="utf-8", newline="\n") as fh:
                    fh.write(f"{note}{changes}\n{report}\n")
        if args.publish:
            return publish(args, repo, classified, conversions, ledger)
    finally:
        shutil.rmtree(work_root, ignore_errors=True)
    return 0


def _upload_addon(
    api_key: str, a: OnlineAddon, conv: ConversionResult, prior: Optional[dict[str, Any]]
) -> tuple[str, str]:
    """Upload textures, icon, meshes and the Model for one add-on. Raises on ANY failed mesh or texture upload."""
    textures: dict[str, str] = {}
    for tex in conv.textures:
        tpath = Path(tex)
        if tpath.suffix.lower() not in (".png", ".jpg", ".jpeg"):
            continue
        textures[tpath.name] = upload_image(api_key, a.id, tpath)
    icon_id = ""
    if conv.icon_path and Path(conv.icon_path).suffix.lower() in (".png", ".jpg", ".jpeg"):
        try:
            icon_id = upload_image(api_key, a.id, Path(conv.icon_path), "icon")
        except Exception as exc:  # a failed thumbnail must not block the add-on itself
            print(f"[addon_sync] {a.id}: icon upload failed ({type(exc).__name__}); keeping the previous icon")
    meshes: dict[str, str] = {}
    for part, glb in conv.glbs.items():
        gpath = Path(glb) if Path(glb).is_file() else Path(conv.work_dir) / glb
        if not gpath.is_file():
            raise RuntimeError(f"mesh '{part}' has no glb file at {gpath.name}")
        try:
            meshes[part] = upload_asset(api_key, "Model", f"{a.id}:{part}", gpath.name, "model/gltf-binary", gpath.read_bytes())
        except Exception as exc:
            raise RuntimeError(f"mesh '{part}' upload failed: {exc}") from exc
    data = emit_addon_rbxmx(conv, a, {"textures": textures, "meshes": meshes}).encode("utf-8")
    if not icon_id and prior:
        icon_id = str(prior.get("iconAssetId", ""))
    if prior and prior.get("modelAssetId"):
        model_id = update_model_asset(api_key, str(prior["modelAssetId"]), f"{a.roblox_id}.rbxmx", data)
    else:
        model_id = upload_asset(api_key, "Model", a.name, f"{a.roblox_id}.rbxmx", "model/x-rbxm", data)
    return model_id, icon_id


def publish(
    args: argparse.Namespace,
    repo: Path,
    classified: list[Classified],
    conversions: dict[str, ConversionResult],
    ledger: dict[str, Any],
) -> int:
    dry = args.dry_run
    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_API_KEY", "")
    universe = os.environ.get("ROBLOX_UNIVERSE_ID", "")
    if not dry and not (api_key and universe):
        print("[addon_sync] ROBLOX_OPEN_CLOUD_API_KEY and ROBLOX_UNIVERSE_ID are required (not set)", file=sys.stderr)
        return 2
    by_id = {e["addonId"]: e for e in ledger.get("addons", [])}
    published = 0
    failed: list[str] = []
    for c in classified:
        conv = conversions.get(c.addon.roblox_id)
        a = c.addon
        if conv is None or not c.publishable:  # the allowlist / tos_verified gate: nothing else may upload
            continue
        if not conv.ok:
            print(f"[addon_sync] FAILED {a.id}: conversion failed: {conv.error}", file=sys.stderr)
            failed.append(a.id)
            continue
        if MISSING_STK_ASSETS_WARNING in conv.warnings and not dry and conv.kind != "kart":
            # Publishing without the library/textures checkout silently drops every prop and shared material.
            print(f"[addon_sync] FAILED {a.id}: {MISSING_STK_ASSETS_WARNING}", file=sys.stderr)
            failed.append(a.id)
            continue
        a.license = resolve_license(c.rule_license, read_archive_license_label(Path(conv.work_dir) / "src"), a.license)
        try:
            assert_zero_script(emit_addon_rbxmx(conv, a))
        except ValueError as exc:
            print(f"[addon_sync] skip {a.id}: {exc}")
            continue
        if dry:
            print(f"[addon_sync] dry-run: would publish {a.roblox_id} rev {a.revision} ({len(conv.collision_chunks)} collision chunks)")
            continue
        if c.skip_icon:
            conv.icon_path = ""
        if c.icon_file:
            conv.icon_path = str(repo / c.icon_file)
            if not Path(conv.icon_path).is_file():
                print(f"[addon_sync] FAILED {a.id}: allowlist icon_file {c.icon_file} is missing", file=sys.stderr)
                failed.append(a.id)
                continue
        try:
            model_id, icon_id = _upload_addon(api_key, a, conv, by_id.get(a.roblox_id))
        except Exception as exc:  # one bad add-on must not hide, or lose, the others
            print(f"[addon_sync] FAILED {a.id}: {type(exc).__name__}: {exc}", file=sys.stderr)
            failed.append(a.id)
            continue
        by_id[a.roblox_id] = {
            "addonId": a.roblox_id,
            "upstreamId": a.id,
            "type": conv.kind or a.type,
            **({"modes": conv.modes} if conv.modes else {}),
            "revision": a.revision,
            "modelAssetId": model_id,
            "iconAssetId": icon_id,
            "status": "published",
            "updatedAt": now_iso(),
            "meta": {"name": a.name, "designer": a.designer, "license": a.license, "description": a.description[:160]},
        }
        published += 1
        print(f"[addon_sync] published {a.roblox_id} rev {a.revision} -> model {model_id}")
    ledger["addons"] = sorted(by_id.values(), key=lambda e: e["addonId"])
    if not dry:
        catalog = build_catalog(ledger)
        write_json(repo / "assets" / "addons_ledger.json", ledger)
        write_json(repo / "assets" / "addons_catalog.json", catalog)
        lua = repo / "src" / "shared" / "addons" / "AddonCatalogFallback.lua"
        lua.parent.mkdir(parents=True, exist_ok=True)
        lua.write_text(emit_fallback_lua(catalog), encoding="utf-8", newline="\n")
        update_credits(repo / "assets" / "CREDITS.md", catalog)
        if args.push_datastore:
            push_datastore(api_key, universe, catalog)
            print(f"[addon_sync] pushed {len(catalog['addons'])} add-on(s) to {DATASTORE_NAME}/{DATASTORE_ENTRY}")
    print(f"[addon_sync] publish done: {published} add-on(s)")
    if failed:
        print(f"[addon_sync] {len(failed)} add-on(s) FAILED and were not published: {', '.join(failed)}", file=sys.stderr)
        return 1
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--check", action="store_true", help="fetch the official catalog and diff it against the ledger")
    p.add_argument("--stage", action="store_true", help="write docs/addon-staging-report.md (dry-run converts candidates)")
    p.add_argument("--publish", action="store_true", help="convert and publish allowlisted, ToS-verified add-ons")
    p.add_argument("--push-datastore", action="store_true", help=f"push the catalog to {DATASTORE_NAME}")
    p.add_argument("--dry-run", action="store_true", help="no Open Cloud calls and no ledger/catalog writes")
    p.add_argument("--max-batch", type=int, default=5, help="cap add-ons published per run")
    p.add_argument("--max-candidates", type=int, default=10, help="cap candidates dry-run converted per staging run")
    p.add_argument("--report-limit", type=int, default=40, help="candidate rows listed in the staging report")
    p.add_argument("--summary-file", help="with --stage: append the changes and the report (GitHub step summary)")
    p.add_argument("--no-convert", action="store_true", help="staging without downloading archives")
    p.add_argument("--convert", action="store_true", help="convert candidates even without --stage")
    p.add_argument("--xml-file", help="read online_assets.xml from disk instead of the network")
    p.add_argument("--zip", help="use this local add-on archive instead of downloading (pair with --only)")
    p.add_argument("--only", help="restrict to one upstream add-on id")
    p.add_argument("--repo-root", default=str(REPO_ROOT))
    return p


def main(argv: Optional[list[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    if not (args.check or args.stage or args.publish):
        print("nothing to do: pass --check, --stage or --publish", file=sys.stderr)
        return 2
    try:
        return run(args)
    except urllib.error.URLError as exc:
        print(f"[addon_sync] network error: {exc}", file=sys.stderr)
        return 3


if __name__ == "__main__":
    # `python tools/stk2rbx/addon_sync.py`: re-enter through the package so the relative imports resolve.
    sys.path.insert(0, str(REPO_ROOT))
    from tools.stk2rbx.addon_sync import main as _main

    raise SystemExit(_main())
