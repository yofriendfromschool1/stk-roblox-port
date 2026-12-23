# SPDX-License-Identifier: GPL-3.0-or-later
"""Upload item .glb meshes, VFX textures, GUI icons and music through the Roblox Open Cloud Assets API (ROBLOX_OPEN_CLOUD_KEY)."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from typing import Any, Collection

OPEN_CLOUD_BASE = "https://apis.roblox.com"
ASSETS_ENDPOINT = f"{OPEN_CLOUD_BASE}/assets/v1/assets"

# Roblox Terms of Service & Community Standards pre-upload gate (AGENTS.md).
# Known ToS-violating upstream files are hard-blocked even when --tos-verified is passed.
TOS_HARD_BLOCKED_FILENAMES: frozenset[str] = frozenset({
    "stkflag_pinkstartingline_a.png",
    "tux_inn.png",
    "stkflag_monotubead_a.png",
    "stkflag_smartphonelandscape_a.png",
    "stkflag_computerspam_a.png",
    "stkflag_computerscreen_a.png",
    "stktex_beachball_a.png",
    "welcome_back.jpg",
    "terminal_text.png",
    "battle_for_wesnoth.png",
    "stkflag_valverdepresident_a.png",
    "stkflag_lasdunasarena_a.png",
})
TOS_BLOCKED_SHA256S: frozenset[str] = frozenset({
    # Raw upstream stk-assets/textures/stkflag_valverdePresident_a.png (head-of-state portrait propaganda poster)
    "81de0ffac9f52625be7ff6255330b06dbcffc8c4a95ef9cdfb9d8c9811da1f77",
    # Raw upstream volcano_island/welcome_back.jpg (e-mail address printed on the banner)
    "089de35e33515423f3c2fe67354ba937f0db9fd6937f9301818638e49c79ed54",
    # Raw upstream stk_enterprise/terminal_text.png (shell prompt with a user handle)
    "cf8bb6a1d43c070966b456b31cea4f2d3267299aa1a85adadbd600f28969e4cc",
    # Raw upstream fortmagma/Battle_for_Wesnoth.png (another game's emblem)
    "076a1b0859df903a647b66e8f0cf8fe2b30cd0eafc1e79bb2719afc4e18329fe",
    # Raw upstream stk-assets/tracks/abyss/stkflag_pinkStartingLine_a.png ("Donate.supertuxkart.net")
    "1f3949b883ace4c1178e1ceeba39e0085af0cd80d5b71315516625aa1a826b67",
    # Raw upstream scotland/tux_inn.png ("Sailor's bar" + beer tankard icon)
    "00dc08d23997e96236b67524875ba0376938864390c33883e76cd1d8b9bd39b6",
    # Raw upstream stk-assets/textures/stkflag_monoTubeAd_a.png ("donate.supertuxkart.net")
    "14a35f0308dead0566cc84f2f84e7281729ef70acc542833649bf6a0f0cc9c80",
    # Raw upstream stkflag_smartphoneLandscape_a.png ("follow us #supertuxkart on Twitter")
    "141c2a44651e99f299c5e7e93b9439000e13675a7a629fd57008c78f7734b505",
    # Raw upstream stkflag_computerSpam_a.png and stkflag_computerScreen_a.png (scam-mail text)
    "335b2dde326aaf66b4d53b16292725f48a7e0511dfc52dda603039932cf90df4",
    "24df41359a57ea86bfce40e3bd551641ae3b9fdfc741c17ea35e0f8dfa0094ae",
    # Raw upstream stktex_beachball_a.png (project mascots; replaced by a plain CC0 ball)
    "543f121f02d1c7386d0922231382765c149b3f928b3ac9628f9263ac5fc2f5ce",
    # Raw upstream stk-assets/textures/stkflag_lasDunasArena_a.png (row 3: "SHARE YOUR SCORE AND FOLLOW US #SUPERTUXKART")
    "6ebe1a8f02f904e75892c30f2c384b394e8af37cf5cf13e02ce95cf5ce277521",
    # Raw upstream supertournament-field/Logo.jpg ("STK / SuperTournament" banner; addon_sync.ADDON_TEXTURE_REPLACEMENTS)
    "1f0a6971ee7b35b4bc593ec485ee750d12f4148ca28de8e47b192405afb855c8",
    # Raw upstream stk-assets/karts/kiki/kiki_license_plate.png (Krita logo and an off-site URL)
    "082c4c4145296232eed4ef0e1373f433f1b5881933cf2b7df0ccfc71e3bfc5b3",
    # Wave 13 (addon_sync.ADDON_TEXTURE_REPLACEMENTS): raw STK start banner, byte-identical in autumn-road-2 and foggy-bridge (TUX KART logo)
    "6ade5b29a88a82fa007c9b7c8309a7aff61e88e77a26e7a227a75ade2a0eec73",
    # Raw upstream icy-racing-maze puck.png, puckblue.png, puckgreen.png, puckred.png, puckyellow.png (STK-logo pucks)
    "62b234e0ef35ecfb94828530ec6075a2d3dcfea36dbba91be30553509ff21d4f",
    "32c0457a9742e67641aa8330bf99b8592559d5c705ac4fd75aaac9ac9b7fb191",
    "1947bf6a3a2ec3d356c53c8284c2f7fc9ebc0e3690f01d19fde8daf809fffd59",
    "3263aea84f4f6148c37249bdf38c063c6a56af229d21a842f2a6a067fd76a489",
    "f10727c06a17de7281c80b9811a4fc84f62cb042c00105138d4a7a8358d7379e",
    # Raw upstream circuit-board capacitors.jpg (printed "STK" and "RISC-V")
    "2ae0d48526d4f2272e1790a7fd6bc1a006ba8f7fc39d3524139e3feb9b235d38",
    # Raw upstream timtux wheel.png (tyre printed "SUPER TUX KART 3000")
    "438308bea78faef5116aeefe75f3df81b275a54fe3a03b9bc39ba2816dd04ff9",
    # Raw upstream babyfball Logosupertuxkarttournament.png (banner that prints a URL) and "logokimden tournament.png" (STK logo)
    "835eab9e2233ae66ae4e1220196ac89f94a0420c4aa011caa8ac9e8540e4da5e",
    "53c1f9cf28668d510c0f5e64348c99c9f68db72a0b75498299555f2bedba0d01",
    # Raw upstream sara-the-racer stkkart_wheel_a.png (caption naming a forum handle)
    "fc035c991d92dc8a777e47c0c6f10e0a8e0329362e82353c9ed6ddd29e72b857",
    # Raw upstream sara-the-wizard stkkart_wheel_c.png (tyre brand name and logo) and stkkart_snowMobileMain.png (printed licence plate)
    "922539d82be41c07077713e45d80b9499b60bcf9e96d974e9898c930f5096bd8",
    "294092c7fc92b44225201f9abcd97c7797169361a9cf77d94ba982c5712f69b1",
    # Wave 15: raw upstream skirpy Wheel.diffuse.png (tyre lettering), bryan TexKart.png and TexKart.jpg (Blender logos),
    # tarentula eyes_logo.png (author's logo). alternative-tux's wheel.png is the timtux one above.
    "108bc21c5fb5e3dbc5713a84c243c0dc9c67eb77d58d8aaa102117b112a3fca8",
    "10a47b361dde8ca4c98871af1952024b6f2f619e647ecdab3f43011cffe64559",
    "98f641df995369b3e482c986aee783887877c2c13c048d1fa56d0704ef42e12b",
    "3b52051ecbae3f65a192c24c34f48b5f56368ad1b83713dccfd25696a4077688",
    # Wave 16: raw upstream cz45-hillside signs_tex.png (unread Morse / binary strip, cola lookalike), on-an-iceberg
    # baniere.png (two SuperTuxKart logos) and full_moon.png (after a BZFlag picture, no license stated).
    "0948dd8d5889e714e5662a291a22f03c1a4864a4138a8484b0e3a9264e4c97a7",
    "992a4d037fe8ee31989447018c6639bf398725470de7b92e8dda3f231bb50dd1",
    "1331e74cf75e0b0fca30224df6df451d0b3c245d121760d779b40b2f2c8cfa5d",
    # Underwear on skin: sara-the-wizard stkkart_textileSara.png, stk-assets stktex_beachWomenBody_a.png.
    "910d6e2066f58e07f92e26f2ab3c338983d8e09afce4c8035d934767ba0f094b",
    "0b332594f233f6f24a601ac42f5bbe160e28e3056c11099c0ae7388673fcb3dd",
    # Nudity: the skin sheets of on-an-iceberg's ogre, Corps.png (bare chest) and Jambes.png (bare buttocks).
    "23515754fa22c586ffbf75937d1ad3854b4ac31975c245ee4815135036823130",
    "a7cefffb4bbd831b857d22d6fd0a4565c64a2f0b21013129d04bc205d5e1a468",
})
TOS_RISKY_IMAGE_TOKENS: tuple[str, ...] = (
    "banner",
    "flag",
    "sign",
    "billboard",
    "poster",
    "donate",
    "sponsor",
    "promo",
    "advert",
    "startingline",
    "startline",
    "panel",
    "sshot",
    "logo",
    "credits",
    "about",
    "url",
    "link",
    "qr",
)
_TOS_AD_STEM_RE = re.compile(r"(^|[_-])ad([_-]|\d|$)")


class TOSComplianceError(RuntimeError):
    """Raised when an image upload is blocked by the Roblox ToS pre-upload gate."""


def matched_risky_tokens(filename: str) -> list[str]:
    """Return any ToS-sensitive tokens matched by ``filename``."""
    lower = filename.lower()
    stem = Path(lower).stem
    hits = [tok for tok in TOS_RISKY_IMAGE_TOKENS if tok in lower]
    if _TOS_AD_STEM_RE.search(stem):
        hits.append("ad")
    return hits


def check_image_tos_gate(
    img_path: Path,
    *,
    tos_verified: bool = False,
    verified_files: Collection[str] | None = None,
) -> None:
    """Block unverified or known-offending image textures before any Open Cloud upload."""
    name_lower = img_path.name.lower()
    if name_lower in TOS_HARD_BLOCKED_FILENAMES:
        raise TOSComplianceError(
            f"BLOCKED (HARD DENYLIST): '{img_path.name}' is a known ToS-violating upstream texture "
            "(off-site URL/donation prompt). Replace it with its sanitized CC0 substitute per AGENTS.md."
        )
    if img_path.is_file():
        digest = hashlib.sha256(img_path.read_bytes()).hexdigest()
        if digest in TOS_BLOCKED_SHA256S:
            raise TOSComplianceError(
                f"BLOCKED (HASH DENYLIST): '{img_path.name}' (sha256={digest}) matches a known "
                "ToS-violating upstream texture. Replace it with its sanitized CC0 substitute per AGENTS.md."
            )

    verified_set = {v.lower() for v in verified_files} if verified_files else set()
    if tos_verified or name_lower in verified_set:
        return

    risky = matched_risky_tokens(img_path.name)
    if risky:
        raise TOSComplianceError(
            f"BLOCKED (RISKY TEXTURE NAME): '{img_path.name}' matches ToS-sensitive pattern(s) {risky}. "
            "Visually inspect per AGENTS.md, sanitize if needed, and pass --tos-verified (or list in manifest tosVerified)."
        )
    raise TOSComplianceError(
        f"BLOCKED (UNVERIFIED IMAGE): '{img_path.name}' requires --tos-verified "
        "(or manifest tosVerified entry) after visual inspection per AGENTS.md."
    )


def _encode_multipart(request_payload: dict[str, Any], filename: str, file_bytes: bytes) -> tuple[bytes, str]:
    boundary = f"----OpenKartBoundary{uuid.uuid4().hex}"
    chunks: list[bytes] = []

    req_json = json.dumps(request_payload, separators=(",", ":"))
    chunks.append(
        (
            f"--{boundary}\r\n"
            'Content-Disposition: form-data; name="request"\r\n'
            "Content-Type: application/json\r\n\r\n"
            f"{req_json}\r\n"
        ).encode("utf-8")
    )

    chunks.append(
        (
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="fileContent"; filename="{filename}"\r\n'
            "Content-Type: model/gltf-binary\r\n\r\n"
        ).encode("utf-8")
    )
    chunks.append(file_bytes)
    chunks.append(f"\r\n--{boundary}--\r\n".encode("utf-8"))

    body = b"".join(chunks)
    return body, f"multipart/form-data; boundary={boundary}"


def _http_json(url: str, api_key: str, method: str = "GET", body: bytes | None = None, content_type: str | None = None) -> dict[str, Any]:
    headers = {"x-api-key": api_key, "User-Agent": "OpenKart-stk2rbx/0.1"}
    if content_type:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as err:
        err_text = err.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Open Cloud {method} {url} HTTP {err.code}: {err_text}") from None


def upload_glb_model(
    glb_path: Path,
    display_name: str,
    creator_user_id: str,
    api_key: str,
    poll_timeout_sec: float = 90.0,
) -> str:
    payload = {
        "assetType": "Model",
        "displayName": display_name[:50],
        "description": "OpenKart STK 1.5 item mesh (rev 18627, METERS_PER_STUD=1.0)",
        "creationContext": {
            "creator": {"userId": str(creator_user_id)},
        },
    }
    body, content_type = _encode_multipart(payload, glb_path.name, glb_path.read_bytes())
    op = _http_json(ASSETS_ENDPOINT, api_key=api_key, method="POST", body=body, content_type=content_type)

    op_id = op.get("operationId") or ""
    op_path = str(op.get("path") or "").lstrip("/")
    if not op_path and op_id:
        op_path = f"assets/v1/operations/{op_id}"
    elif op_path and not op_path.startswith("assets/"):
        op_path = f"assets/v1/{op_path}"
    if not op.get("done"):
        if not op_path:
            raise RuntimeError(f"Unexpected Open Cloud response (no path/operationId): {op}")
        poll_url = f"{OPEN_CLOUD_BASE}/{op_path.lstrip('/')}"
        deadline = time.monotonic() + poll_timeout_sec
        delay = 1.0
        while time.monotonic() < deadline:
            time.sleep(delay)
            op = _http_json(poll_url, api_key=api_key, method="GET")
            if op.get("done"):
                break
            delay = min(3.0, delay * 1.25)

    if not op.get("done"):
        raise TimeoutError(f"Timed out waiting for Open Cloud operation {op_path}")
    if op.get("error"):
        raise RuntimeError(f"Open Cloud operation failed: {op['error']}")

    resp_obj = op.get("response") or {}
    asset_id = resp_obj.get("assetId")
    if not asset_id:
        raise RuntimeError(f"Completed Open Cloud operation missing assetId: {op}")
    return str(asset_id)


def upload_decal_image(
    img_path: Path,
    display_name: str,
    creator_user_id: str,
    api_key: str,
    poll_timeout_sec: float = 90.0,
    description: str = "OpenKart STK 1.5 kart texture/icon (rev 18627)",
    *,
    tos_verified: bool = False,
    verified_files: Collection[str] | None = None,
) -> str:
    """Upload a png/jpeg as a Decal and return the Decal asset id (not the image id)."""
    check_image_tos_gate(img_path, tos_verified=tos_verified, verified_files=verified_files)
    ext = img_path.suffix.lower()
    mime = "image/jpeg" if ext in (".jpg", ".jpeg") else "image/png"
    boundary = f"----OpenKartDecal{uuid.uuid4().hex}"
    payload = {
        "assetType": "Decal",
        "displayName": display_name[:50],
        "description": description,
        "creationContext": {"creator": {"userId": str(creator_user_id)}},
    }
    chunks = [
        f'--{boundary}\r\nContent-Disposition: form-data; name="request"\r\nContent-Type: application/json\r\n\r\n{json.dumps(payload, separators=(",", ":"))}\r\n'.encode("utf-8"),
        f'--{boundary}\r\nContent-Disposition: form-data; name="fileContent"; filename="{img_path.name}"\r\nContent-Type: {mime}\r\n\r\n'.encode("utf-8"),
        img_path.read_bytes(),
        f"\r\n--{boundary}--\r\n".encode("utf-8"),
    ]
    op = _http_json(ASSETS_ENDPOINT, api_key=api_key, method="POST", body=b"".join(chunks), content_type=f"multipart/form-data; boundary={boundary}")
    op_id = op.get("operationId") or ""
    op_path = str(op.get("path") or "").lstrip("/")
    if not op_path and op_id:
        op_path = f"assets/v1/operations/{op_id}"
    elif op_path and not op_path.startswith("assets/"):
        op_path = f"assets/v1/{op_path}"
    if not op.get("done"):
        poll_url = f"{OPEN_CLOUD_BASE}/{op_path}"
        deadline = time.monotonic() + poll_timeout_sec
        delay = 1.0
        while time.monotonic() < deadline:
            time.sleep(delay)
            op = _http_json(poll_url, api_key=api_key, method="GET")
            if op.get("done"):
                break
            delay = min(3.0, delay * 1.25)
    if not op.get("done"):
        raise TimeoutError(f"Timed out waiting for Decal operation {op_path}")
    if op.get("error"):
        raise RuntimeError(f"Decal operation failed: {op['error']}")
    asset_id = (op.get("response") or {}).get("assetId")
    if not asset_id:
        raise RuntimeError(f"Decal operation missing assetId: {op}")
    return str(asset_id)


# Texture name (as keyed in assets/vfx/roblox_assets.json) -> repo-relative file.
VFX_TEXTURE_FILES: dict[str, str] = {
    "skid-particle1.png": "assets/vfx/particles/skid-particle1.png",
    "skid-particle2.png": "assets/vfx/particles/skid-particle2.png",
    "nitro-particle.png": "assets/vfx/particles/nitro-particle.png",
    "zipper-particle.png": "assets/vfx/particles/zipper-particle.png",
    "smoke_nitro_cc0.png": "assets/vfx/particles/smoke_nitro_cc0.png",
    "snowflake.png": "assets/vfx/particles/snowflake.png",
    "starparticle.png": "assets/vfx/particles/starparticle.png",
    "rain_streak_cc0.png": "assets/vfx/particles/rain_streak_cc0.png",
    "skidmarks_cc0.png": "assets/vfx/skidmarks/skidmarks_cc0.png",
    "slipstream_rot.png": "assets/vfx/slipstream/slipstream_rot.png",
    "slipstream2_rot.png": "assets/vfx/slipstream/slipstream2_rot.png",
    "slipstream_bonus_rot.png": "assets/vfx/slipstream/slipstream_bonus_rot.png",
}
VFX_MANIFEST = Path("assets/vfx/roblox_assets.json")


def pending_vfx_textures(doc: dict[str, Any]) -> list[str]:
    """Names with neither an image id (`textures`) nor an uploaded Decal (`decals`)."""
    done = set(doc.get("textures", {})) | set(doc.get("decals", {}))
    return [name for name in VFX_TEXTURE_FILES if name not in done]


def upload_vfx(manifest: Path, repo_root: Path, dry_run: bool, limit: int, tos_verified: bool = False) -> int:
    doc = json.loads(manifest.read_text(encoding="utf-8"))
    creator_user_id = str(doc.get("creator_user_id") or "")
    if not creator_user_id:
        raise RuntimeError("Manifest missing creator_user_id")
    verified_files = doc.get("tosVerified", [])

    pending = pending_vfx_textures(doc)
    if limit > 0:
        pending = pending[:limit]
    for name in pending:
        img_path = repo_root / VFX_TEXTURE_FILES[name]
        if not img_path.is_file():
            raise FileNotFoundError(f"Missing VFX texture: {VFX_TEXTURE_FILES[name]}")
        check_image_tos_gate(img_path, tos_verified=tos_verified, verified_files=verified_files)
    if dry_run:
        for name in pending:
            print(f"Would upload {VFX_TEXTURE_FILES[name]}")
        print(f"Dry run: {len(pending)} VFX texture(s) pending.")
        return 0

    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_KEY", "")
    if not api_key:
        raise RuntimeError("Missing ROBLOX_OPEN_CLOUD_KEY environment variable")
    for name in pending:
        decal_id = upload_decal_image(
            repo_root / VFX_TEXTURE_FILES[name],
            f"OpenKart_vfx_{Path(name).stem}",
            creator_user_id,
            api_key,
            description="OpenKart STK 1.5 VFX texture (rev 18627)",
            tos_verified=tos_verified,
            verified_files=verified_files,
        )
        doc.setdefault("decals", {})[name] = decal_id
        manifest.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8", newline="\n")
        print(f"Uploaded {name} -> decalId={decal_id}")
    print(
        f"Done: uploaded {len(pending)} VFX decal(s). Resolve each Decal to its image id in Studio "
        "and record it under `textures`."
    )
    return 0


# (repo-relative image, manifest that records its asset ids)
GUI_TEXTURES: list[tuple[str, str]] = [
    ("assets/gui/icons/notes.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/cartoon/notes.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/icons/main_quit.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/icons/main_race.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/icons/main_help.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/icons/restart.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/cartoon/main_quit.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/main_race.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/main_help.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/restart.png", "assets/gui/cartoon/roblox_assets.json"),
    # Online networking screens (docs/divergences.md "Online screens"); each PNG was inspected for text,
    # URLs and logos and is listed under `tosVerified` in assets/gui/menu/roblox_assets.json.
    ("assets/gui/menu/menu_find_server.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/menu_create_server.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/crown.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/red_x.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/gui_lock.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/hourglass.png", "assets/gui/menu/roblox_assets.json"),
    # Mode-card icons (docs/divergences.md "Mode icons"): bunny + magnifier + eggs, two karts on a road, gold cup.
    # Each PNG was inspected for text, URLs and logos and is listed under `tosVerified`.
    ("assets/gui/menu/mode_easter.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/mode_ftl.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/cup_gold.png", "assets/gui/menu/roblox_assets.json"),
    # Achievement / Grand Prix cup tiers (data/gui/icons/{cup_bronze,cup_silver,cup_platinum}.png, CC-BY-SA 3.0+ via the
    # icons licenses.txt `*.png` wildcard). Inspected: plain trophy artwork, no text, URLs or logos.
    ("assets/gui/menu/cup_bronze.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/cup_silver.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/cup_platinum.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/cartoon/mode_easter.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/mode_ftl.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/cup_gold.png", "assets/gui/cartoon/roblox_assets.json"),
    # Arena mode icons (race_manager.hpp:L174-L178: soccer, 3 strikes, and mode_weapons for free-for-all / CTF) and the
    # minimap soccer ball (race_gui.cpp:L105). Inspected for text, URLs and logos; listed under `tosVerified`.
    ("assets/gui/menu/mode_soccer.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/mode_3strikes.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/mode_weapons.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/soccer_ball_normal.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/cartoon/mode_soccer.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/mode_3strikes.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/mode_weapons.png", "assets/gui/cartoon/roblox_assets.json"),
    # Main menu (Add-Ons, Achievements), Help screen and tutorial portrait (data/gui/icons/, licences in that folder).
    # Each PNG was inspected: no URLs, logos or text beyond the "ADDONS" stamp; listed under `tosVerified`.
    ("assets/gui/menu/addons.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/gp_copy.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/tutorial.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/gift.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/banana.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/bomb_icon.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/mode_ghost.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/options_general.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/slipstream_icon.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/networking_icon.png", "assets/gui/menu/roblox_assets.json"),
    # Main menu Add-Ons tile (main_menu.stkgui top row) and the boot loading clock (engine.cpp renderLoading).
    # data/gui/icons/: `menu_addons*` Dakal CC-BY-SA 3.0, loading.png CC-BY-SA 3.0+ (`*.png`). Inspected.
    ("assets/gui/menu/menu_addons.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/menu_addons_focus.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/loading.png", "assets/gui/menu/roblox_assets.json"),
    # Highscores screen "Lap Trial" tab (high_score_selection.stkgui), CC-BY-SA 3.0. Inspected.
    ("assets/gui/menu/mode_laptrial.png", "assets/gui/menu/roblox_assets.json"),
    # Results screen team icons, track-screen random tiles, online profile and news (visually inspected 2026-12-22)
    ("assets/gui/menu/soccer_ball_red.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/soccer_ball_blue.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/red_flag.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/blue_flag.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/track_random.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/gp_new.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/player.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/news.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/news_headline.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/menu_online_player.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/menu/menu_online_player_focus.png", "assets/gui/menu/roblox_assets.json"),
    ("assets/gui/cartoon/soccer_ball_red.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/soccer_ball_blue.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/red_flag.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/blue_flag.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/track_random.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/gp_new.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/player.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/menu_online_player.png", "assets/gui/cartoon/roblox_assets.json"),
    ("assets/gui/cartoon/menu_online_player_focus.png", "assets/gui/cartoon/roblox_assets.json"),
    # Skin chrome: the whole classic-ruby set, tabs, list and progress art (visually inspected 2026-12-22, plain glass art)
    ("assets/gui/skin/bubble.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/cartoon_select.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/cartoon_tab.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/cartoon_tab_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/glass_square_focused_pink.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/glass_square_focused_red.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/glasscheckbox_checked_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/glasscheckbox_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/glasstab.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/glasstab_down.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/glasstab_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/heart.png", "assets/gui/skin/roblox_assets.json"),  # favourites badge (Benau, CC0)
    ("assets/gui/skin/progress_bg.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_bubble.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glass_iconhighlight_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glassbutton.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glassbutton_focused.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasscheckbox.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasscheckbox_checked.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasscheckbox_checked_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasscheckbox_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasssgauge_fill.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glassspinner_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasstab.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasstab_down.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasstab_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasstab_vert.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_glasstab_vert_focus.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/ruby_select.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/select.png", "assets/gui/skin/roblox_assets.json"),
    ("assets/gui/skin/table_header.png", "assets/gui/skin/roblox_assets.json"),
]


def pending_gui_textures(repo_root: Path) -> list[tuple[str, str]]:
    """Entries whose manifest has neither an image id (`assets`) nor an uploaded Decal (`decalIds`)."""
    pending = []
    for image, manifest in GUI_TEXTURES:
        doc = json.loads((repo_root / manifest).read_text(encoding="utf-8"))
        name = Path(image).name
        if name not in doc.get("assets", {}) and name not in doc.get("decalIds", {}):
            pending.append((image, manifest))
    return pending


def upload_gui(repo_root: Path, creator_manifest: Path, dry_run: bool, limit: int, tos_verified: bool = False) -> int:
    pending = pending_gui_textures(repo_root)
    if limit > 0:
        pending = pending[:limit]
    manifest_verified: dict[str, list[str]] = {}
    for image, manifest in pending:
        img_path = repo_root / image
        if not img_path.is_file():
            raise FileNotFoundError(f"Missing GUI texture: {image}")
        if manifest not in manifest_verified:
            manifest_verified[manifest] = json.loads((repo_root / manifest).read_text(encoding="utf-8")).get("tosVerified", [])
        check_image_tos_gate(img_path, tos_verified=tos_verified, verified_files=manifest_verified[manifest])
    if dry_run:
        for image, _ in pending:
            print(f"Would upload {image}")
        print(f"Dry run: {len(pending)} GUI texture(s) pending.")
        return 0

    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_KEY", "")
    if not api_key:
        raise RuntimeError("Missing ROBLOX_OPEN_CLOUD_KEY environment variable")
    creator_user_id = str(json.loads(creator_manifest.read_text(encoding="utf-8")).get("creator_user_id") or "")
    if not creator_user_id:
        raise RuntimeError("Manifest missing creator_user_id")
    for image, manifest in pending:
        path = repo_root / image
        prefix = "OpenKart_cartoon" if "cartoon" in image else "OpenKart_gui"
        decal_id = upload_decal_image(
            path,
            f"{prefix}_{path.stem}",
            creator_user_id,
            api_key,
            description="OpenKart STK 1.5 GUI icon",
            tos_verified=tos_verified,
            verified_files=manifest_verified.get(manifest, []),
        )
        target = repo_root / manifest
        doc = json.loads(target.read_text(encoding="utf-8"))
        doc.setdefault("decalIds", {})[path.name] = decal_id
        target.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8", newline="\n")
        print(f"Uploaded {image} -> decalId={decal_id}")
    print(
        f"Done: uploaded {len(pending)} GUI decal(s). Resolve each Decal to its image id in Studio "
        "and record it under `assets`."
    )
    return 0


AUDIO_MANIFEST = Path("assets/audio/roblox_assets.json")
# Same STK 1.5 install the SFX upload used (docs/sfx-spec.md); byte-identical to stk-assets rev 18627.
AUDIO_SOURCE_DIR = Path("C:/Program Files/SuperTuxKart 1.5/data/music")


def _poll_operation(op_path: str, api_key: str, poll_timeout_sec: float) -> str:
    """Poll an asset operation until done and return the new asset id."""
    deadline = time.monotonic() + poll_timeout_sec
    delay = 1.0
    while True:
        op = _http_json(f"{OPEN_CLOUD_BASE}/{op_path}", api_key=api_key)
        if op.get("done"):
            break
        if time.monotonic() >= deadline:
            raise TimeoutError(f"Timed out waiting for Open Cloud operation {op_path}; re-run to resume")
        time.sleep(delay)
        delay = min(5.0, delay * 1.4)
    if op.get("error"):
        raise RuntimeError(f"Open Cloud operation failed: {op['error']}")
    asset_id = (op.get("response") or {}).get("assetId")
    if not asset_id:
        raise RuntimeError(f"Completed Open Cloud operation missing assetId: {op}")
    return str(asset_id)


def start_audio_upload(ogg_path: Path, display_name: str, description: str, creator_user_id: str, api_key: str) -> str:
    """POST an .ogg as an Audio asset and return the operation path to poll."""
    boundary = f"----OpenKartAudio{uuid.uuid4().hex}"
    payload = {
        "assetType": "Audio",
        "displayName": display_name[:50],
        "description": description,
        "creationContext": {"creator": {"userId": str(creator_user_id)}},
    }
    chunks = [
        f'--{boundary}\r\nContent-Disposition: form-data; name="request"\r\nContent-Type: application/json\r\n\r\n{json.dumps(payload, separators=(",", ":"))}\r\n'.encode("utf-8"),
        f'--{boundary}\r\nContent-Disposition: form-data; name="fileContent"; filename="{ogg_path.name}"\r\nContent-Type: audio/ogg\r\n\r\n'.encode("utf-8"),
        ogg_path.read_bytes(),
        f"\r\n--{boundary}--\r\n".encode("utf-8"),
    ]
    op = _http_json(ASSETS_ENDPOINT, api_key=api_key, method="POST", body=b"".join(chunks), content_type=f"multipart/form-data; boundary={boundary}")
    op_path = str(op.get("path") or "").lstrip("/")
    if not op_path and op.get("operationId"):
        op_path = f"operations/{op['operationId']}"
    if not op_path:
        raise RuntimeError(f"Unexpected Open Cloud response (no path/operationId): {op}")
    return op_path if op_path.startswith("assets/") else f"assets/v1/{op_path}"


def moderation_state(asset_id: str, api_key: str) -> str:
    info = _http_json(f"{ASSETS_ENDPOINT}/{asset_id}?readMask=moderationResult", api_key=api_key)
    return str((info.get("moderationResult") or {}).get("moderationState") or "Unknown")


def pending_audio(doc: dict[str, Any]) -> list[str]:
    """Keys of the `music` section that have no assetId yet."""
    return [key for key, meta in doc.get("music", {}).items() if not meta.get("assetId")]


def upload_audio(manifest: Path, source_dir: Path, dry_run: bool, limit: int) -> int:
    doc = json.loads(manifest.read_text(encoding="utf-8"))
    creator_user_id = str(doc.get("creator_user_id") or "")
    if not creator_user_id:
        raise RuntimeError("Manifest missing creator_user_id")
    music: dict[str, Any] = doc.get("music", {})

    def save() -> None:
        manifest.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8", newline="\n")

    pending = pending_audio(doc)
    already = len(music) - len(pending)
    if limit > 0:
        pending = pending[:limit]
    for key in pending:
        if not (source_dir / music[key]["file"]).is_file():
            raise FileNotFoundError(f"Missing audio file: {source_dir / music[key]['file']}")
    if dry_run:
        for key in pending:
            print(f"Would upload {source_dir / music[key]['file']}")
        print(f"Dry run: {len(pending)} audio file(s) pending, {already} already uploaded.")
        return 0

    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_KEY", "")
    if not api_key:
        raise RuntimeError("Missing ROBLOX_OPEN_CLOUD_KEY environment variable")
    for key in pending:
        meta = music[key]
        # A recorded operation means the POST already happened: resume polling instead of uploading twice.
        if not meta.get("operationPath"):
            meta["operationPath"] = start_audio_upload(
                source_dir / meta["file"],
                f"OpenKart_music_{key}",
                f"SuperTuxKart 1.5 music '{meta['title']}' by {meta['composer']}, {meta['license']} (stk-assets rev 18627)",
                creator_user_id,
                api_key,
            )
            save()
        meta["assetId"] = _poll_operation(meta["operationPath"], api_key, poll_timeout_sec=180.0)
        del meta["operationPath"]
        save()
        print(f"Uploaded {key} -> assetId={meta['assetId']}")

    for key, meta in music.items():
        if not meta.get("assetId"):
            continue
        if meta.get("moderationState") != "Approved":
            meta["moderationState"] = moderation_state(meta["assetId"], api_key)
            save()
        print(f"{key}: assetId={meta['assetId']} moderation={meta['moderationState']}")
    print(f"Done: uploaded {len(pending)} audio file(s).")
    return 0


KART_SKID_SECTION = "kart_skids"
KARTS_SOURCE_DIR = Path("../stk-assets/karts")


def custom_kart_skids(karts_dir: Path) -> dict[str, Path]:
    """Kart id -> own skid .ogg, for every kart.xml `<sounds><skid name="x.ogg"/>` that is not the shared sound.

    Mirrors src/karts/kart_properties.cpp:L532-L605 (a skid name other than "default" is a file in the kart's folder).
    """
    found: dict[str, Path] = {}
    for xml_path in sorted(karts_dir.glob("*/kart.xml")):
        match = re.search(r"<skid\s+name\s*=\s*\"([^\"]*)\"", xml_path.read_text(encoding="utf-8", errors="replace"))
        name = match.group(1).strip() if match else ""
        if name and name != "default" and (xml_path.parent / name).is_file():
            found[xml_path.parent.name] = xml_path.parent / name
    return found


def upload_kart_skids(manifest: Path, karts_dir: Path, dry_run: bool) -> int:
    """Upload each kart's own skid .ogg once; asset ids are recorded under the manifest's `kart_skids`."""
    doc = json.loads(manifest.read_text(encoding="utf-8"))
    creator_user_id = str(doc.get("creator_user_id") or "")
    if not creator_user_id:
        raise RuntimeError("Manifest missing creator_user_id")
    section: dict[str, Any] = doc.setdefault(KART_SKID_SECTION, {})
    sources = custom_kart_skids(karts_dir)

    def save() -> None:
        manifest.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8", newline="\n")

    pending = [kart for kart in sources if not section.get(kart, {}).get("assetId")]
    if dry_run:
        for kart in pending:
            print(f"Would upload {sources[kart]}")
        print(f"Dry run: {len(pending)} kart skid file(s) pending, {len(sources) - len(pending)} already uploaded.")
        return 0
    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_KEY", "")
    if not api_key:
        raise RuntimeError("Missing ROBLOX_OPEN_CLOUD_KEY environment variable")
    for kart in pending:
        meta = section.setdefault(kart, {})
        meta["file"] = f"{kart}/{sources[kart].name}"
        meta["sha256"] = hashlib.sha256(sources[kart].read_bytes()).hexdigest()
        meta["license"] = "CC0"  # karts/<kart>/licenses.txt "Files: skid.ogg" stanza, checked before upload
        if not meta.get("operationPath"):
            meta["operationPath"] = start_audio_upload(
                sources[kart],
                f"OpenKart_skid_{kart}",
                f"{kart} kart skid loop from SuperTuxKart 1.5 karts/{kart}/{sources[kart].name}, CC0 (stk-assets rev 18627)",
                creator_user_id,
                api_key,
            )
            save()
        meta["assetId"] = _poll_operation(meta["operationPath"], api_key, poll_timeout_sec=180.0)
        del meta["operationPath"]
        save()
    for kart, meta in section.items():
        if meta.get("assetId") and meta.get("moderationState") != "Approved":
            meta["moderationState"] = moderation_state(meta["assetId"], api_key)
            save()
        print(f"{kart}: assetId={meta.get('assetId')} moderation={meta.get('moderationState')}")
    return 0


def upload_single_decal(
    image: Path,
    display_name: str,
    description: str,
    creator_manifest: Path,
    dry_run: bool,
    tos_verified: bool,
) -> int:
    if not image.is_file():
        raise FileNotFoundError(f"Missing image file: {image}")
    check_image_tos_gate(image, tos_verified=tos_verified)
    if dry_run:
        print(f"Would upload {image} as '{display_name[:50]}'")
        return 0
    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_KEY", "")
    if not api_key:
        raise RuntimeError("Missing ROBLOX_OPEN_CLOUD_KEY environment variable")
    creator_user_id = str(json.loads(creator_manifest.read_text(encoding="utf-8")).get("creator_user_id") or "")
    if not creator_user_id:
        raise RuntimeError("Manifest missing creator_user_id")
    decal_id = upload_decal_image(
        image,
        display_name,
        creator_user_id,
        api_key,
        description=description,
        tos_verified=tos_verified,
    )
    state = moderation_state(decal_id, api_key)
    print(f"Uploaded {image} -> decalId={decal_id} moderation={state}")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Upload pending item meshes, VFX textures, GUI icons or music via Roblox Open Cloud")
    parser.add_argument("mode", nargs="?", choices=("items", "upload-vfx", "upload-gui", "upload-audio", "upload-decal", "upload-kart-skid"), default="items")
    parser.add_argument("--source-dir", type=Path, default=AUDIO_SOURCE_DIR, help="upload-audio: .ogg directory; upload-kart-skid: karts directory")
    parser.add_argument(
        "--manifest",
        type=Path,
        default=None,
        help="Manifest path (default: the mode's roblox_assets.json)",
    )
    parser.add_argument("--repo-root", type=Path, default=Path("."))
    parser.add_argument("--limit", type=int, default=0, help="Optional cap on number of uploads (0 = all)")
    parser.add_argument("--dry-run", action="store_true", help="upload-vfx / upload-gui / upload-audio / upload-decal: no network")
    parser.add_argument(
        "--tos-verified",
        action="store_true",
        help="Confirm image assets were visually inspected and comply with Roblox ToS (AGENTS.md)",
    )
    parser.add_argument("--image", type=Path, default=None, help="upload-decal only: image file to upload")
    parser.add_argument("--display-name", default="", help="upload-decal only: Roblox asset display name")
    parser.add_argument("--description", default="OpenKart sanitized CC0 texture", help="upload-decal only: asset description")
    args = parser.parse_args(argv)

    if args.mode == "upload-decal":
        if args.image is None:
            parser.error("--image is required for upload-decal")
        creator_manifest = args.manifest or args.repo_root / AUDIO_MANIFEST
        display_name = args.display_name or f"OpenKart_{args.image.stem}"
        return upload_single_decal(args.image, display_name, args.description, creator_manifest, args.dry_run, args.tos_verified)
    if args.mode == "upload-vfx":
        return upload_vfx(args.manifest or args.repo_root / VFX_MANIFEST, args.repo_root, args.dry_run, args.limit, args.tos_verified)
    if args.mode == "upload-gui":
        # The audio manifest carries the project's creator id; GUI manifests do not.
        creator_manifest = args.manifest or args.repo_root / AUDIO_MANIFEST
        return upload_gui(args.repo_root, creator_manifest, args.dry_run, args.limit, args.tos_verified)
    if args.mode == "upload-kart-skid":
        karts_dir = args.source_dir if args.source_dir != AUDIO_SOURCE_DIR else args.repo_root / KARTS_SOURCE_DIR
        return upload_kart_skids(args.manifest or args.repo_root / AUDIO_MANIFEST, karts_dir, args.dry_run)
    if args.mode == "upload-audio":
        return upload_audio(args.manifest or args.repo_root / AUDIO_MANIFEST, args.source_dir, args.dry_run, args.limit)
    if args.dry_run:
        parser.error("--dry-run is only supported for upload-vfx, upload-gui and upload-audio")
    if args.manifest is None:
        args.manifest = Path("assets/items/roblox_assets.json")

    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_KEY", "")
    if not api_key:
        raise RuntimeError("Missing ROBLOX_OPEN_CLOUD_KEY environment variable")

    doc = json.loads(args.manifest.read_text(encoding="utf-8"))
    creator_user_id = str(doc.get("creator_user_id") or "")
    if not creator_user_id:
        raise RuntimeError("Manifest missing creator_user_id")

    uploaded = 0
    for item_id, item_meta in doc.get("items", {}).items():
        parts = item_meta.get("parts", {})
        for part_name, part_meta in parts.items():
            if part_meta.get("modelAssetId") or part_meta.get("meshId"):
                continue
            glb_rel = part_meta.get("glbFile")
            if not glb_rel:
                continue
            glb_path = args.repo_root / glb_rel
            if not glb_path.is_file():
                raise FileNotFoundError(f"Missing GLB file: {glb_path}")

            display_name = f"OpenKart_{item_id}_{part_name}"
            asset_id = upload_glb_model(
                glb_path=glb_path,
                display_name=display_name,
                creator_user_id=creator_user_id,
                api_key=api_key,
            )
            part_meta["modelAssetId"] = asset_id
            args.manifest.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
            uploaded += 1
            print(f"Uploaded {item_id}.{part_name} -> modelAssetId={asset_id}")
            if args.limit > 0 and uploaded >= args.limit:
                return 0

    if all(
        bool(p.get("modelAssetId") or p.get("meshId"))
        for it in doc.get("items", {}).values()
        for p in it.get("parts", {}).values()
    ):
        doc["status"] = "MODELS_UPLOADED_EXTRACTING_MESH_IDS"
        args.manifest.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")

    print(f"Done: uploaded {uploaded} item model(s).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
