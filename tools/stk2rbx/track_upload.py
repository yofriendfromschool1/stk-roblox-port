# SPDX-License-Identifier: GPL-3.0-or-later
"""Upload one converted track's meshes and textures once (content-hash ledger) and resolve their ids.

Flow (each stage is resumable; the ledger ``assets/roblox_asset_hashes.json`` is the shared memory):
  1. ``stage_textures``  copy / merge / substitute every texture the track needs into ``assets/tracks/<id>/textures``
  2. ``upload_track``    Open Cloud upload of GLB models and texture Decals, skipping bytes already in the ledger
  3. ``resolve_request`` write the Studio script that turns Model/Decal asset ids into MeshId/MeshSize/ImageId
  4. ``merge_resolved``  fold the Studio output into the ledger and the per-track manifest
"""

from __future__ import annotations

import json
import os
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Callable, Optional

from .asset_cache import AssetCache
from .open_cloud_upload import upload_decal_image, upload_glb_model

STUDIO_RESOLVER = Path(__file__).parent / "studio" / "resolve_assets.luau"
MERGE_MASK_SCRIPT = Path(__file__).parent / "merge_alpha_mask.ps1"


def find_texture(name: str, search_dirs: list[Path]) -> Optional[Path]:
    """Case-insensitive texture lookup across the track, its libraries and the global textures folder."""
    low = name.lower()
    for folder in search_dirs:
        if not folder.is_dir():
            continue
        direct = folder / name
        if direct.is_file():
            return direct
        for f in folder.iterdir():
            if f.is_file() and f.name.lower() == low:
                return f
    return None


def merge_alpha_mask(color: Path, mask: Path, out_png: Path) -> None:
    """STK ``mask=`` materials keep alpha in a second file; Roblox needs it in the PNG alpha channel."""
    out_png.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            "powershell",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(MERGE_MASK_SCRIPT),
            "-Color",
            str(color),
            "-Mask",
            str(mask),
            "-Out",
            str(out_png),
        ],
        check=True,
    )


def stage_textures(
    track_id: str,
    needed: dict[str, Optional[Path]],
    repo_root: Path,
) -> dict[str, Path]:
    """Copy the textures a track needs into ``assets/tracks/<id>/textures`` (committed, license-audited)."""
    dest = repo_root / "assets" / "tracks" / track_id / "textures"
    dest.mkdir(parents=True, exist_ok=True)
    staged: dict[str, Path] = {}
    for name, src in sorted(needed.items()):
        if src is None:
            raise FileNotFoundError(f"{track_id}: texture '{name}' not found in track, library or textures folders")
        target = dest / name
        if src.resolve() != target.resolve():
            target.write_bytes(src.read_bytes())
        staged[name] = target
    return staged


def _creator_id(manifest: dict[str, Any], repo_root: Path) -> str:
    creator = str(manifest.get("creator_user_id") or "")
    if creator:
        return creator
    audio = json.loads((repo_root / "assets/audio/roblox_assets.json").read_text(encoding="utf-8"))
    return str(audio["creator_user_id"])


def upload_track(
    track_id: str,
    report: dict[str, Any],
    textures: dict[str, Path],
    repo_root: Path,
    cache: AssetCache,
    dry_run: bool = False,
    tos_verified: bool = False,
) -> dict[str, Any]:
    """Upload missing GLBs and textures; return the per-track manifest (ids filled where known)."""
    manifest_path = repo_root / "assets" / "tracks" / track_id / "roblox_assets.json"
    manifest: dict[str, Any] = {}
    if manifest_path.is_file():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    creator = _creator_id(manifest, repo_root)
    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_KEY", "")
    if not dry_run and not api_key:
        raise RuntimeError("Missing ROBLOX_OPEN_CLOUD_KEY environment variable")
    verified_files = set(manifest.get("tosVerified", []))

    manifest.update(
        {
            "track_id": track_id,
            "assets_revision": "18627",
            "meters_per_stud": 1.0,
            "creator_user_id": creator,
        }
    )
    subs: dict[str, Any] = manifest.setdefault("submeshes", {})
    tex_ids: dict[str, str] = manifest.setdefault("textures", {})
    tex_decals: dict[str, str] = manifest.setdefault("textureDecalIds", {})

    def upload_model(path: Path) -> str:
        return upload_glb_model(path, f"OpenKart_{track_id}_{path.stem}", creator, api_key)

    def upload_image(path: Path) -> str:
        return upload_decal_image(
            path,
            f"OpenKart_{track_id}_{path.stem}",
            creator,
            api_key,
            description="OpenKart STK 1.5 track texture (rev 18627)",
            tos_verified=tos_verified,
            verified_files=verified_files,
        )

    entries = (
        list(report["submeshes"]) + list(report.get("auxMeshes", [])) + list(report.get("libraryMeshes", []))
    )
    # Upload every ledger miss up front, a few at a time; the loops below then only read ledger hits.
    jobs: list[tuple[Path, str, Callable[[Path], str], str]] = []
    for sp in entries:
        if sp.get("glb_file"):
            jobs.append((repo_root / sp["glb_file"], "Model", upload_model, f"{track_id}/{sp['part_name']}"))
    for name, path in sorted(textures.items()):
        jobs.append((path, "Decal", upload_image, f"{track_id}/{name}"))
    seen_hashes: set[tuple[str, str]] = set()
    unique_jobs = []
    for job in jobs:
        key = (cache.lookup_key(job[0]), job[1])
        if key not in seen_hashes:
            seen_hashes.add(key)
            unique_jobs.append(job)
    with ThreadPoolExecutor(max_workers=6) as pool:
        list(pool.map(lambda j: cache.cached_upload(j[0], j[1], j[2], j[3], dry_run), unique_jobs))

    for sp in entries:
        if not sp.get("glb_file"):
            continue
        glb = repo_root / sp["glb_file"]
        resolved = cache.lookup(glb, "Model") or {}
        asset_id = str(resolved.get("assetId", ""))
        entry = subs.setdefault(sp["part_name"], {})
        if asset_id:
            entry["modelAssetId"] = asset_id
        entry["glbFile"] = sp["glb_file"]
        entry["texture"] = sp["texture_1"]
        if resolved.get("resolvedId"):
            entry["meshId"] = resolved["resolvedId"]
            entry["meshSize"] = resolved.get("meshSize", entry.get("meshSize"))
            entry["importFlipY180"] = bool(resolved.get("importFlipY180", True))

    for name, path in sorted(textures.items()):
        resolved = cache.lookup(path, "Decal") or {}
        asset_id = str(resolved.get("assetId", ""))
        if asset_id:
            tex_decals[name] = asset_id
        if resolved.get("resolvedId"):
            tex_ids[name] = resolved["resolvedId"]

    if not dry_run:
        manifest_path.parent.mkdir(parents=True, exist_ok=True)
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8", newline="\n")
    return manifest


def pending_resolution(
    report: dict[str, Any], textures: dict[str, Path], repo_root: Path, cache: AssetCache
) -> list[dict[str, str]]:
    """Ledger entries that have an upload but no Studio-resolved MeshId / ImageId yet."""
    pending: list[dict[str, str]] = []
    seen: set[str] = set()
    for sp in list(report["submeshes"]) + list(report.get("auxMeshes", [])) + list(report.get("libraryMeshes", [])):
        if not sp.get("glb_file"):
            continue
        entry = cache.lookup(repo_root / sp["glb_file"], "Model") or {}
        if entry.get("assetId") and not entry.get("resolvedId") and entry["assetId"] not in seen:
            seen.add(entry["assetId"])
            pending.append({"kind": "model", "assetId": entry["assetId"]})
    for path in textures.values():
        entry = cache.lookup(path, "Decal") or {}
        if entry.get("assetId") and not entry.get("resolvedId") and entry["assetId"] not in seen:
            seen.add(entry["assetId"])
            pending.append({"kind": "decal", "assetId": entry["assetId"]})
    return pending


def write_resolve_script(pending: list[dict[str, str]], out_path: Path) -> None:
    """Studio script = JSON request literal + the committed resolver (run with MCP ``execute_luau``)."""
    header = "local REQUEST_JSON = [==[" + json.dumps(pending) + "]==]\n"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(header + STUDIO_RESOLVER.read_text(encoding="utf-8"), encoding="utf-8", newline="\n")


def merge_resolved(resolved: list[dict[str, Any]], cache: AssetCache, apply: Callable[[str, dict[str, Any]], None]) -> int:
    """Write Studio results (``assetId`` -> ``meshId``/``meshSize`` or ``imageId``) into the ledger."""
    merged = 0
    by_id = {r["assetId"]: r for r in resolved if not r.get("error")}
    for sha, kinds in cache.doc["assets"].items():
        for asset_type, entry in kinds.items():
            res = by_id.get(str(entry.get("assetId")))
            if res is None:
                continue
            if asset_type == "Model" and res.get("meshId"):
                entry["resolvedId"] = res["meshId"]
                entry["meshSize"] = res["meshSize"]
                entry["importFlipY180"] = True
                merged += 1
            elif asset_type == "Decal" and res.get("imageId"):
                entry["resolvedId"] = res["imageId"]
                merged += 1
    cache.save()
    for r in resolved:
        if r.get("error"):
            apply("error", r)
    return merged


def seed_from_manifest(manifest_path: Path, repo_root: Path, cache: AssetCache) -> dict[str, int]:
    """Record already-uploaded track assets in the ledger (local file bytes -> ids in the manifest)."""
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    track_id = manifest["track_id"]
    counts = {"models": 0, "textures": 0, "missing": 0}
    for part, meta in manifest.get("submeshes", {}).items():
        glb = repo_root / meta.get("glbFile", "")
        if not meta.get("glbFile") or not glb.is_file() or not meta.get("modelAssetId"):
            counts["missing"] += 1
            continue
        cache.record(
            glb,
            "Model",
            asset_id=str(meta["modelAssetId"]),
            resolved_id=str(meta.get("meshId", "")),
            used_by=f"{track_id}/{part}",
            extra={"meshSize": meta.get("meshSize"), "importFlipY180": bool(meta.get("importFlipY180", True))}
            if meta.get("meshId")
            else None,
        )
        counts["models"] += 1
    tex_dir = manifest_path.parent / "textures"
    decals = manifest.get("textureDecalIds", {})
    for name, image_id in manifest.get("textures", {}).items():
        path = tex_dir / name
        if not path.is_file() or not image_id:
            counts["missing"] += 1
            continue
        cache.record(path, "Decal", asset_id=str(decals.get(name, "")), resolved_id=str(image_id), used_by=f"{track_id}/{name}")
        counts["textures"] += 1
    cache.save()
    return counts
