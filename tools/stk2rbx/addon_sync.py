# SPDX-License-Identifier: GPL-3.0-or-later
"""Weekly official STK add-on sync: fetch, diff, filter, convert to zero-script .rbxmx Models, publish.

    python tools/stk2rbx/addon_sync.py --check --stage --dry-run     # weekly staging (no Open Cloud calls)
    python tools/stk2rbx/addon_sync.py --publish --push-datastore    # publish allowlisted add-ons

Roblox policy (AGENTS.md): nothing shown in-game may carry a URL. Upstream URLs are used only by this tool to
download add-ons; they never enter a Model, the catalog, the Lua fallback or CREDITS.md.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid
import xml.etree.ElementTree as ET
import zipfile
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

REPO_ROOT = Path(__file__).resolve().parents[2]
ONLINE_ASSETS_URL = "https://online.supertuxkart.net/dl/xml/online_assets.xml"
OPEN_CLOUD_BASE = "https://apis.roblox.com"
ASSETS_ENDPOINT = f"{OPEN_CLOUD_BASE}/assets/v1/assets"
# Open Cloud "Decal" uploads return a Decal id that ImageLabel.Image / MeshPart.TextureID cannot use (they need the
# separate Image the Decal wraps); uploading as "Image" returns the usable id directly
# (create.roblox.com/docs/cloud/guides/usage-assets). Old Decal ids are resolved at runtime by AddonImage.lua.
IMAGE_ASSET_TYPE = "Image"
ADDON_BRIGHT_SUN_PEAK = 240  # sun-diffuse channel at or above which an add-on gets the default exposure trim
ADDON_BRIGHT_SUN_EXPOSURE = -0.4  # official profiles span -0.3..+0.35 (track_profiles.py); divergences.md
DATASTORE_NAME = "OpenKart_AddonCatalog_v1"
DATASTORE_ENTRY = "catalog"
SCHEMA = 1
ID_PREFIX = "addon_"
CHUNK_CHARS = 60000  # StringValue JSON chunk size (src/shared/addons/AddonMetadata.lua)
USER_AGENT = "OpenKart-addon-sync/1.0"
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

    @property
    def roblox_id(self) -> str:
        return ID_PREFIX + re.sub(r"[^a-z0-9_]+", "_", self.id.lower()).strip("_")


def _int(raw: Optional[str], default: int = 0) -> int:
    try:
        return int(str(raw).strip(), 0)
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
            file=a.get("file", ""),
            icon=a.get("image", a.get("icon", "")),
            status=_int(a.get("status")),
            license=a.get("license", ""),
            description=a.get("description", ""),
            size=_int(a.get("size")),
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
    ).lower()
    for kw in blocklist.get("keywords", DEFAULT_BLOCK_KEYWORDS):
        pattern = r"(?<![a-z0-9])" + re.escape(kw.lower()) + r"(?![a-z0-9])"
        if re.search(pattern, haystack):
            return f"IP keyword '{kw}'"
    return None


@dataclass
class Classified:
    addon: OnlineAddon
    state: str  # new | revision_bump | up_to_date | blocked | unapproved
    reason: str = ""
    ledger_revision: Optional[int] = None
    allowlisted: bool = False
    publishable: bool = False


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
        eff_license = str(rule.get("license") or addon.license).strip()
        is_allowed = rule.get("tos_verified") is True and eff_license != ""
        if is_allowed and not addon.license:
            addon.license = eff_license
        if prior is None:
            state, prev = "new", None
        elif addon.revision > int(prior.get("revision", 0)):
            state, prev = "revision_bump", int(prior.get("revision", 0))
        else:
            state, prev = "up_to_date", int(prior.get("revision", 0))
        c = Classified(addon, state, ledger_revision=prev, allowlisted=is_allowed)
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
    icon_path: str = ""  # menu thumbnail inside the archive (track screenshot / kart icon-file), "" when none
    work_dir: str = ""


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


def report_to_track_data(
    report: dict[str, Any], addon: OnlineAddon, info: Any, music_id: str, env: Optional[dict[str, Any]]
) -> dict[str, Any]:
    """Mirror track_emit.emit_track_data_lua field-for-field as JSON (STK-space values, METERS_PER_STUD = 1.0)."""
    data: dict[str, Any] = {
        "trackId": addon.roblox_id,
        "name": addon.name,
        "voidResetYMeters": float(report["voidResetYMeters"]),
        "defaultLaps": int(getattr(info, "default_laps", 3)),
        "startTransforms": [
            {"slot": st["slot"], "pos": _xyz(st["posStk"]), "yawRad": st["yawStkRad"]}
            for st in report["startTransforms"]
        ],
        "minimapBounds": report["minimapBounds"],
        "drivelineQuadCenters": [{"x": p["x"], "y": p["y"], "z": p["z"]} for p in report["drivelineQuadCenters"]],
        "drivelineQuadNormals": [_xyz(n) for n in report.get("drivelineQuadNormals", [])],
        "drivelineBranches": [
            {
                "fromQuad": b["fromQuad"],
                "toQuad": b["toQuad"],
                "points": [{"x": p["x"], "y": p["y"], "z": p["z"]} for p in b["points"]],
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
            }
            for c in report.get("checkpoints", [])
        ],
        "items": report.get("items", []),
        "cannons": report.get("cannons", []),
    }
    if music_id:
        data["musicId"] = music_id
    if env:
        env = dict(env)
        diffuse = env.get("sunDiffuse") or [0]
        if "exposureCompensation" not in env and max(diffuse) >= ADDON_BRIGHT_SUN_PEAK:
            # Add-ons have no hand-tuned profile: a full-white STK sun (Roblox Brightness 3) blows out light floors.
            env["exposureCompensation"] = ADDON_BRIGHT_SUN_EXPOSURE
        data["environment"] = env
    return data


def convert_addon_zip(
    zip_path: Path, addon: OnlineAddon, work_dir: Path, repo_root: Path = REPO_ROOT
) -> ConversionResult:
    """Run an add-on archive through the stk2rbx pipeline into metadata + collision + visual placeholders."""
    res = ConversionResult(ok=False, addon_id=addon.roblox_id, kind=addon.type, work_dir=str(work_dir))
    try:
        extract_dir = work_dir / "src"
        extract_dir.mkdir(parents=True, exist_ok=True)
        safe_extract(zip_path, extract_dir)
        root, root_kind = find_addon_root(extract_dir)
        if root_kind == "kart":
            res.kind = "kart"
            res.metadata = _convert_kart(root, addon, res, work_dir)
        else:
            _convert_track(root, addon, work_dir, repo_root, load_music_ids(repo_root), res)
        res.metadata = scrub_urls(res.metadata)
        res.ok = True
    except Exception as exc:  # a failed conversion is a report line, never a crash of the weekly job
        res.error = f"{type(exc).__name__}: {exc}"
    return res


KART_DIM_LIMITS = (0.3, 3.0)  # metres: a malformed mesh must not give the physics a degenerate hitbox


def _kart_hitbox(report: dict[str, Any]) -> dict[str, float]:
    """Chassis box in metres (1 stud = 1 m here) from the body+driver bounds, as abstract_kart.cpp:L119-L140.

    Mirrors the `official_karts.xml` rows: [width, height, length], truncated to 3 decimals, cogShiftY = height / 2.
    """
    lo, hi = KART_DIM_LIMITS
    width, height, length = (min(hi, max(lo, float(v))) for v in report["body_driver_combined_bounds_studs"]["truncated_3dp"])
    return {"width": width, "height": height, "length": length, "cogShiftY": round(height * 0.5, 4)}


def _kart_visuals(root: Path, report: dict[str, Any], res: ConversionResult) -> None:
    """One placeholder per body sub-mesh, the driver and each wheel; AddonService rebuilds a kart template from them."""

    def add(name: str, role: str, entry: dict[str, Any], texture: str, extra: Optional[dict[str, Any]] = None) -> None:
        glb = entry.get("glb_file", "")
        attrs: dict[str, Any] = {
            "KartRole": role,
            "LocalPosX": entry["world_center_studs"][0],
            "LocalPosY": entry["world_center_studs"][1],
            "LocalPosZ": entry["world_center_studs"][2],
        }
        attrs.update(extra or {})
        res.visuals.append(
            {
                "name": name,
                "center": entry["world_center_studs"],
                "size": entry["size_studs"],
                "texture": texture,
                "attrs": attrs,
            }
        )
        if glb:
            res.glbs[name] = str(Path(report["assembly_glb"]).parent / glb)
        if texture and (root / texture).is_file():
            res.textures.append(str(root / texture))

    for part in report.get("parts", []):
        if part.get("subparts"):
            for sp in part["subparts"]:
                add(sp["part_name"], "body", sp, sp.get("texture_1", ""))
        elif "wheel_slot" in part:
            tex = part["materials"][0] if part.get("materials") else ""
            add(
                part["node_name"],
                "wheel",
                part,
                tex,
                {
                    "WheelSlot": part["wheel_slot"],
                    "WheelRadiusStuds": part["wheel_radius_studs"],
                    "WheelOriginX": part["origin_studs"][0],
                    "WheelOriginY": part["origin_studs"][1],
                    "WheelOriginZ": part["origin_studs"][2],
                },
            )
        else:
            tex = part["materials"][0] if part.get("materials") else ""
            add(part["node_name"], "driver", part, tex)
    res.textures = sorted(set(res.textures))


def _convert_kart(root: Path, addon: OnlineAddon, res: ConversionResult, work_dir: Optional[Path] = None) -> dict[str, Any]:
    from .kart_emit import convert_kart

    kart = ET.parse(root / "kart.xml").getroot()
    kart_type = (kart.get("type") or "medium").lower()
    if kart_type not in ("light", "medium", "heavy"):
        kart_type = "medium"
        res.warnings.append("unknown kart class; using medium")
    model_file = kart.get("model-file", "")
    if not model_file or not (root / model_file).is_file():
        raise ValueError("kart.xml names no readable model-file")
    if not model_file.lower().endswith(".spm"):
        # Legacy Irrlicht b3d karts have no converter: a clean skip, never a stock-look stand-in.
        raise ValueError(f"unsupported legacy kart mesh format ({Path(model_file).suffix or 'unknown'}); only .spm karts convert")
    icon = kart.get("icon-file", "")
    if icon and (root / icon).is_file():
        res.icon_path = str(root / icon)
    out_dir = (work_dir or root.parent) / "kart_out"
    report = convert_kart(root, out_dir / "model.json", out_dir / "glb", revision=str(addon.revision))
    _kart_visuals(root, report, res)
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
    assets_root = repo_root.parent / "stk-assets"
    assets_arg = assets_root if assets_root.is_dir() else None
    if assets_arg is None:
        res.warnings.append("stk-assets checkout not found; library props and shared materials are skipped")
    glb_dir = work_dir / "glb"
    glb_dir.mkdir(parents=True, exist_ok=True)
    profile = get_profile(root.name)
    report = export_track_glbs(root, glb_dir, assets_root=assets_arg, profile=profile)
    chunks = build_track_collision_chunks(root, profile=profile, assets_root=assets_arg)
    env: Optional[dict[str, Any]] = None
    try:
        env = parse_environment(root / "scene.xml", info.is_during_day)
    except Exception as exc:
        res.warnings.append(f"lighting profile skipped: {exc}")
    music = pick_music(list(info.music), music_ids)
    if info.music and not music:
        res.warnings.append("no verified STK music matches this add-on; the default music plays")
    if not report.get("startTransforms"):
        raise ValueError("no start positions")
    res.metadata = {
        "schema": SCHEMA,
        "kind": "track",
        "addonType": res.kind,
        "trackData": report_to_track_data(report, addon, info, music, env),
        "credits": credit_line(addon),
    }
    res.collision_chunks = chunks
    shot = ET.parse(root / "track.xml").getroot().get("screenshot", "")
    if shot and (root / shot).is_file():
        res.icon_path = str(root / shot)
    _attach_mode_data(root, work_dir, repo_root, res)
    for sub in report.get("submeshes", []):
        glb = sub.get("glb_file", "")
        res.visuals.append(
            {
                "name": sub["part_name"],
                "center": sub["world_center_studs"],
                "size": sub["size_studs"],
                "texture": sub.get("texture_1", ""),
            }
        )
        if glb:
            res.glbs[sub["part_name"]] = glb
        tex = root / sub.get("texture_1", "")
        if sub.get("texture_1") and tex.is_file():
            res.textures.append(str(tex))
    res.textures = sorted(set(res.textures))
    if report.get("unsupported"):
        res.warnings.append("unsupported scene features: " + "; ".join(map(str, report["unsupported"][:5])))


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
        except Exception as exc:
            res.warnings.append(f"arena data skipped: {type(exc).__name__}: {exc}")
    try:
        from .easter_egg_emit import collect_track_eggs

        eggs = collect_track_eggs(root.name, layout)
        if eggs:
            res.metadata["eggs"] = eggs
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


def emit_addon_rbxmx(result: ConversionResult, addon: OnlineAddon, asset_ids: Optional[dict[str, Any]] = None) -> str:
    """One standalone Model: Visuals, Collision (StringValue JSON chunks), Metadata (StringValue JSON chunks)."""
    asset_ids = asset_ids or {}
    ref = [0]

    def next_ref() -> str:
        ref[0] += 1
        return f"RBX{ref[0]}"

    meta_json = json.dumps(result.metadata, separators=(",", ":"), ensure_ascii=True)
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
        attrs: dict[str, Any] = {"TextureName": Path(v["texture"]).name}
        attrs.update(v.get("attrs", {}))
        mesh_id = asset_ids.get("meshes", {}).get(v["name"])
        if mesh_id:
            attrs["MeshModelAssetId"] = str(mesh_id)
        tex_id = asset_ids.get("textures", {}).get(Path(v["texture"]).name)
        if tex_id:
            attrs["TextureImageId"] = str(tex_id)  # an Image asset id: valid for MeshPart.TextureID as-is
        cx, cy, cz = v["center"]
        sx, sy, sz = (max(0.2, float(s)) for s in v["size"])
        out.append(
            f'<Item class="Part" referent="{next_ref()}"><Properties>'
            f'<string name="Name">{_xml_escape(v["name"])}</string>'
            '<bool name="Anchored">true</bool><bool name="CanCollide">false</bool>'
            '<bool name="CanQuery">false</bool><bool name="CanTouch">false</bool><bool name="CastShadow">false</bool>'
            f'<Vector3 name="size"><X>{sx}</X><Y>{sy}</Y><Z>{sz}</Z></Vector3>'
            f'<CoordinateFrame name="CFrame"><X>{cx}</X><Y>{cy}</Y><Z>{cz}</Z>'
            "<R00>1</R00><R01>0</R01><R02>0</R02><R10>0</R10><R11>1</R11><R12>0</R12>"
            "<R20>0</R20><R21>0</R21><R22>1</R22></CoordinateFrame>"
            f'<BinaryString name="AttributesSerialize">{encode_attrs(attrs)}</BinaryString>'
            "</Properties></Item>"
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
    return _await_operation(_call(ASSETS_ENDPOINT, api_key, "POST", body, ctype), api_key)


def upload_image(api_key: str, addon_id: str, path: Path, label: str = "") -> str:
    """Tos-gated image upload returning an Image asset id (usable in ImageLabel.Image / MeshPart.TextureID)."""
    from .open_cloud_upload import check_image_tos_gate

    check_image_tos_gate(path, tos_verified=True)  # an allowlist entry means inspected and cleared
    ctype = "image/png" if path.suffix.lower() == ".png" else "image/jpeg"
    name = f"{addon_id}:{label or path.stem}"
    return upload_asset(api_key, IMAGE_ASSET_TYPE, name, path.name, ctype, path.read_bytes())


def update_model_asset(api_key: str, asset_id: str, filename: str, data: bytes) -> str:
    """PATCH a new version onto an existing Model asset (upstream revision bump)."""
    body, ctype = _multipart({"assetId": asset_id}, filename, "model/x-rbxm", data)
    _await_operation(_call(f"{ASSETS_ENDPOINT}/{asset_id}", api_key, "PATCH", body, ctype), api_key)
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
                    "name": meta.get("name") or e["addonId"],
                    "designer": meta.get("designer", ""),
                    "license": meta.get("license", ""),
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
        lines.append(f"\t\t\trevision = {int(e.get('revision', 0))},")
        lines.append("\t\t},")
    lines += ["\t},", "}", ""]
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
    """Markdown for the weekly PR. Upstream archive URLs are deliberately not listed; ids are enough to review."""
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


# ----------------------------------------------------------------------------- orchestration


def load_catalog_source(args: argparse.Namespace) -> tuple[list[OnlineAddon], str]:
    if args.xml_file:
        return parse_online_assets_xml(Path(args.xml_file).read_text(encoding="utf-8")), "file"
    text = fetch_url(ONLINE_ASSETS_URL, max_bytes=MAX_XML_BYTES).decode("utf-8")
    return parse_online_assets_xml(text), "online"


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
            out.write_text(staging_report(classified, conversions, len(addons), args.report_limit), encoding="utf-8", newline="\n")
            print(f"[addon_sync] wrote {out.relative_to(repo)}")
        if args.publish:
            return publish(args, repo, classified, conversions, ledger)
    finally:
        shutil.rmtree(work_root, ignore_errors=True)
    return 0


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
    for c in classified:
        conv = conversions.get(c.addon.roblox_id)
        a = c.addon
        if conv is None or not c.publishable:  # the allowlist / tos_verified gate: nothing else may upload
            continue
        if not conv.ok:
            print(f"[addon_sync] skip {a.id}: conversion failed")
            continue
        try:
            assert_zero_script(emit_addon_rbxmx(conv, a))
        except ValueError as exc:
            print(f"[addon_sync] skip {a.id}: {exc}")
            continue
        if dry:
            print(f"[addon_sync] dry-run: would publish {a.roblox_id} rev {a.revision} ({len(conv.collision_chunks)} collision chunks)")
            continue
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
            if gpath.is_file():
                meshes[part] = upload_asset(api_key, "Model", f"{a.id}:{part}", gpath.name, "model/gltf-binary", gpath.read_bytes())
        data = emit_addon_rbxmx(conv, a, {"textures": textures, "meshes": meshes}).encode("utf-8")
        prior = by_id.get(a.roblox_id)
        if not icon_id and prior:
            icon_id = str(prior.get("iconAssetId", ""))
        if prior and prior.get("modelAssetId"):
            model_id = update_model_asset(api_key, str(prior["modelAssetId"]), f"{a.roblox_id}.rbxmx", data)
        else:
            model_id = upload_asset(api_key, "Model", a.name, f"{a.roblox_id}.rbxmx", "model/x-rbxm", data)
        by_id[a.roblox_id] = {
            "addonId": a.roblox_id,
            "upstreamId": a.id,
            "type": conv.kind or a.type,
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
        lua.write_text(emit_fallback_lua(catalog), encoding="utf-8", newline="\n")
        update_credits(repo / "assets" / "CREDITS.md", catalog)
        if args.push_datastore:
            push_datastore(api_key, universe, catalog)
            print(f"[addon_sync] pushed {len(catalog['addons'])} add-on(s) to {DATASTORE_NAME}/{DATASTORE_ENTRY}")
    print(f"[addon_sync] publish done: {published} add-on(s)")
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
