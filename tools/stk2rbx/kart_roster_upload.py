# SPDX-License-Identifier: GPL-3.0-or-later
"""Batch convert & Open Cloud upload the full 18-kart STK 1.5 roster (rev 18627)."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import tempfile
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from typing import Any

from .kart_anim import emit_kart_anim_luau
from .kart_skin import emit_skeleton_luau
from .kart_emit import (
    convert_kart,
    emit_kart_bounds_luau,
    parse_kart_xml,
    read_official_kart_sizes,
)
from .open_cloud_upload import _http_json, upload_decal_image, upload_glb_model

CREATOR_USER_ID = "7225229891"
STK_KARTS_ROOT = Path(r"C:\dev\stk-assets\karts")
STK_TEX_ROOT = Path(r"C:\dev\stk-assets\textures")
STK_OFFICIAL_KARTS = Path(r"C:\dev\stk-code\data\official_karts.xml")
CC0_SUBS_ROOT = Path("assets/karts/_cc0_substitutes")

ALL_KARTS = [
    "adiumy", "amanda", "beastie", "emule", "gavroche", "gnu",
    "hexley", "kiki", "konqi", "nolok", "pidgin", "puffy",
    "sara_the_racer", "sara_the_wizard", "suzanne", "tux", "wilber", "xue",
]


def resolve_texture_file(kart_id: str, tex_name: str, repo_root: Path) -> Path:
    p_cc0 = repo_root / CC0_SUBS_ROOT / tex_name
    if p_cc0.is_file():
        return p_cc0
    p_local = STK_KARTS_ROOT / kart_id / tex_name
    if p_local.is_file():
        return p_local
    p_shared = STK_TEX_ROOT / tex_name
    if p_shared.is_file():
        return p_shared
    # Case-insensitive fallback inside kart_dir / shared_tex_dir
    low = tex_name.lower()
    for folder in (STK_KARTS_ROOT / kart_id, STK_TEX_ROOT):
        if folder.is_dir():
            for f in folder.iterdir():
                if f.name.lower() == low and f.is_file():
                    return f
    raise FileNotFoundError(f"Missing texture '{tex_name}' for kart '{kart_id}'")


SKELETON_DIR = Path("src") / "shared" / "kart" / "skeleton"
RESOLVER_LUAU = Path(__file__).parent / "studio" / "resolve_assets.luau"


def _glb_sha1(path: Path) -> str:
    return hashlib.sha1(path.read_bytes()).hexdigest()


def _skinned_parts(rep: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """part name -> report entry for every skinned part of one converted kart."""
    found: dict[str, dict[str, Any]] = {}
    for p in rep["parts"]:
        for sp in p.get("subparts") or []:
            if "skinned" in sp:
                found[sp["part_name"]] = sp
        if "skinned" in p and not p.get("subparts"):
            found[p["node_name"]] = p
    return found


def mark_skinned_parts(repo_root: Path, rep: dict[str, Any]) -> list[str]:
    """Flag the skinned parts of `rep` in the kart manifest; a part whose glb changed loses its asset ids so the next
    `upload_pending` sends it again. Returns the names of the parts that need an upload."""
    kid = rep["kart_id"]
    mpath = repo_root / "assets" / "karts" / kid / "roblox_assets.json"
    if not mpath.is_file():
        return []
    doc = json.loads(mpath.read_text(encoding="utf-8"))
    changed: list[str] = []
    current = _skinned_parts(rep)
    # A part that used to be skinned and is static now goes back to the plain mesh: its glb changed, so upload it again.
    for name, meta in doc.get("parts", {}).items():
        if meta.get("skinned") is True and name not in current:
            meta["skinned"] = False
            meta.pop("boneCount", None)
            meta.pop("glbSha1", None)
            meta["meshId"] = ""
            meta.pop("modelAssetId", None)
            meta.pop("meshSize", None)
            changed.append(name)
    for name, entry in current.items():
        meta = doc.get("parts", {}).get(name)
        if meta is None:
            continue
        sha = _glb_sha1(repo_root / "build" / "karts" / kid / entry["glb_file"])
        bones = int(entry["skinned"]["joints"])
        if meta.get("skinned") is not True or meta.get("glbSha1") != sha or meta.get("boneCount") != bones:
            meta["glbFile"] = f"build/karts/{kid}/{entry['glb_file']}"
            meta["skinned"] = True
            meta["boneCount"] = bones
            meta["glbSha1"] = sha
            meta["meshId"] = ""
            meta.pop("modelAssetId", None)
            meta.pop("meshSize", None)
            changed.append(name)
    if changed:
        mpath.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    return changed


def write_resolve_request(repo_root: Path, out_path: Path, karts: list[str] | None = None) -> int:
    """Luau for MCP `execute_luau`: LoadAsset every uploaded part model that still lacks a meshId."""
    requests: list[dict[str, str]] = []
    for kid in karts or ALL_KARTS:
        doc = json.loads((repo_root / "assets" / "karts" / kid / "roblox_assets.json").read_text(encoding="utf-8"))
        for name, meta in doc.get("parts", {}).items():
            if meta.get("modelAssetId") and not meta.get("meshId"):
                requests.append({"kind": "model", "assetId": str(meta["modelAssetId"]), "key": f"{kid}/{name}"})
    body = RESOLVER_LUAU.read_text(encoding="utf-8")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(
        "local REQUEST_JSON = [==[" + json.dumps(requests, separators=(",", ":")) + "]==]\n" + body,
        encoding="utf-8",
    )
    return len(requests)


def apply_resolved_meshes(repo_root: Path, resolved: list[dict[str, Any]]) -> int:
    """Merge `RESOLVED_JSON` results (meshId, meshSize) into the manifests, keyed by the model asset id."""
    by_asset = {str(r["assetId"]): r for r in resolved if "meshId" in r}
    applied = 0
    for kid in ALL_KARTS:
        mpath = repo_root / "assets" / "karts" / kid / "roblox_assets.json"
        doc = json.loads(mpath.read_text(encoding="utf-8"))
        dirty = False
        for meta in doc.get("parts", {}).values():
            hit = by_asset.get(str(meta.get("modelAssetId", "")))
            if hit is not None and not meta.get("meshId"):
                expected = meta.get("boneCount")
                if expected is not None and "bones" in hit and int(hit["bones"]) != int(expected):
                    raise RuntimeError(
                        f"{kid}: model {meta.get('modelAssetId')} imported with {hit['bones']} Bones, expected {expected}"
                    )
                meta["meshId"] = hit["meshId"]
                if "meshSize" in hit:
                    meta["meshSize"] = [round(c, 5) for c in hit["meshSize"]]
                applied += 1
                dirty = True
        if dirty:
            mpath.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    return applied


def convert_all(repo_root: Path) -> list[dict[str, Any]]:
    reports: list[dict[str, Any]] = []
    official = read_official_kart_sizes(STK_OFFICIAL_KARTS)
    for kid in ALL_KARTS:
        kdir = STK_KARTS_ROOT / kid
        out_rbxmx = repo_root / "assets" / "roblox" / "karts" / f"{kid}.rbxmx"
        out_glb = repo_root / "build" / "karts" / kid
        rep_path = repo_root / "build" / "karts" / f"{kid}_report.json"
        manifest_path = repo_root / "assets" / "karts" / kid / "roblox_assets.json"
        rep = convert_kart(
            kart_dir=kdir,
            out_model=out_rbxmx,
            out_glb_dir=out_glb,
            report_path=rep_path,
            revision="18627",
            assets_manifest_path=manifest_path if manifest_path.is_file() else None,
            official_size=official[kid],
        )
        reports.append(rep)
        # Ensure manifest skeleton exists for non-tux karts
        if not manifest_path.is_file():
            manifest_path.parent.mkdir(parents=True, exist_ok=True)
            spec = parse_kart_xml(kdir / "kart.xml")
            parts_meta: dict[str, Any] = {}
            textures_meta: dict[str, str] = {}
            for p in rep["parts"]:
                subparts = p.get("subparts")
                if subparts:
                    for sp in subparts:
                        tname = sp["texture_1"]
                        textures_meta.setdefault(tname, "")
                        parts_meta[sp["part_name"]] = {
                            "glbFile": f"build/karts/{kid}/{sp['glb_file']}",
                            "meshId": "",
                            "textureId": "",
                            "material": tname,
                            "robloxMaterial": "SmoothPlastic",
                            "importFlipY180": True,
                        }
                else:
                    tname = p["materials"][0]
                    textures_meta.setdefault(tname, "")
                    mat_rbx = "Rubber" if "wheel_slot" in p else "SmoothPlastic"
                    parts_meta[p["node_name"]] = {
                        "glbFile": f"build/karts/{kid}/{p['glb_file']}",
                        "meshId": "",
                        "textureId": "",
                        "material": tname,
                        "robloxMaterial": mat_rbx,
                        "importFlipY180": True,
                    }
            doc = {
                "kartId": kid,
                "kartName": spec.name,
                "kartType": spec.kart_type,
                "sourceRevision": "18627",
                "importFlipY180": True,
                "iconFile": spec.icon_file,
                "iconDecalId": "",
                "iconId": "",
                "textures": textures_meta,
                "textureDecalIds": {},
                "parts": parts_meta,
            }
            manifest_path.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    emit_kart_bounds_luau(reports, repo_root / "src" / "shared" / "kart" / "KartBoundsData.lua")
    emit_kart_anim_luau(reports, repo_root / "src" / "shared" / "kart" / "KartAnimData.lua")
    emit_skeletons(repo_root, reports)
    for rep in reports:
        flagged = mark_skinned_parts(repo_root, rep)
        if flagged:
            print(f"{rep['kart_id']}: {len(flagged)} skinned part(s) need upload: {', '.join(flagged)}")
    return reports


def emit_skeletons(repo_root: Path, reports: list[dict[str, Any]]) -> None:
    """Write one `src/shared/kart/skeleton/<kart>.lua` per kart with a skeleton; drop stale ones."""
    out_dir = repo_root / SKELETON_DIR
    out_dir.mkdir(parents=True, exist_ok=True)
    written: set[str] = set()
    for rep in reports:
        table = rep.get("_skeleton_table")
        if table is None:
            continue
        emit_skeleton_luau(rep["kart_id"], table, out_dir / f"{rep['kart_id']}.lua")
        written.add(f"{rep['kart_id']}.lua")
    for stale in out_dir.glob("*.lua"):
        if stale.name not in written:
            stale.unlink()


def regenerate_bounds(repo_root: Path) -> list[dict[str, Any]]:
    """Rewrite only KartBoundsData.lua and KartAnimData.lua; meshes, .rbxmx models and manifests are left untouched."""
    reports: list[dict[str, Any]] = []
    official = read_official_kart_sizes(STK_OFFICIAL_KARTS)
    with tempfile.TemporaryDirectory() as tmp:
        for kid in ALL_KARTS:
            reports.append(
                convert_kart(
                    kart_dir=STK_KARTS_ROOT / kid,
                    out_model=Path(tmp) / f"{kid}.rbxmx",
                    out_glb_dir=Path(tmp) / kid,
                    revision="18627",
                    official_size=official[kid],
                )
            )
    emit_kart_bounds_luau(reports, repo_root / "src" / "shared" / "kart" / "KartBoundsData.lua")
    emit_kart_anim_luau(reports, repo_root / "src" / "shared" / "kart" / "KartAnimData.lua")
    emit_skeletons(repo_root, reports)
    return reports


def upload_pending(repo_root: Path, workers: int = 6, karts: list[str] | None = None) -> None:
    api_key = os.environ.get("ROBLOX_OPEN_CLOUD_KEY", "")
    if not api_key:
        raise RuntimeError("Missing ROBLOX_OPEN_CLOUD_KEY")

    # 1. GUI icons (mass, speed, power, nitro, random_kart)
    menu_manifest_path = repo_root / "assets" / "gui" / "menu" / "roblox_assets.json"
    menu_doc = json.loads(menu_manifest_path.read_text(encoding="utf-8"))
    menu_assets = menu_doc.setdefault("assets", {})
    menu_decals = menu_doc.setdefault("decalIds", {})
    for ico_name in ["mass.png", "speed.png", "power.png", "nitro.png", "random_kart.png"]:
        if not menu_assets.get(ico_name) and not menu_decals.get(ico_name):
            ico_path = repo_root / "assets" / "gui" / "menu" / ico_name
            did = upload_decal_image(ico_path, f"OpenKart_gui_{ico_path.stem}", CREATOR_USER_ID, api_key)
            menu_decals[ico_name] = did
            menu_manifest_path.write_text(json.dumps(menu_doc, indent=2) + "\n", encoding="utf-8")
            print(f"Uploaded GUI decal {ico_name} -> decalId={did}")

    # 2. Gather all pending kart textures, icons, and GLB models
    tasks = []
    manifests: dict[str, dict[str, Any]] = {}
    for kid in karts or ALL_KARTS:
        mpath = repo_root / "assets" / "karts" / kid / "roblox_assets.json"
        doc = json.loads(mpath.read_text(encoding="utf-8"))
        manifests[kid] = doc

        # Kart face icon
        if not doc.get("iconId") and not doc.get("iconDecalId") and doc.get("iconFile"):
            ico_p = STK_KARTS_ROOT / kid / doc["iconFile"]
            tasks.append(("icon", kid, doc["iconFile"], ico_p))

        # Textures
        t_decals = doc.setdefault("textureDecalIds", {})
        for tname, tid in doc.get("textures", {}).items():
            if not tid and not t_decals.get(tname):
                tpath = resolve_texture_file(kid, tname, repo_root)
                tasks.append(("tex", kid, tname, tpath))

        # Mesh GLBs
        for pname, pmeta in doc.get("parts", {}).items():
            if not pmeta.get("meshId") and not pmeta.get("modelAssetId"):
                glb_p = repo_root / pmeta["glbFile"]
                tasks.append(("glb", kid, pname, glb_p))

    print(f"Pending Open Cloud uploads: {len(tasks)}")
    if not tasks:
        return

    def run_task(t):
        kind, kid, key, fpath = t
        if kind == "icon":
            return kind, kid, key, upload_decal_image(fpath, f"OpenKart_icon_{kid}", CREATOR_USER_ID, api_key)
        elif kind == "tex":
            return kind, kid, key, upload_decal_image(fpath, f"OpenKart_{kid}_{Path(key).stem}", CREATOR_USER_ID, api_key)
        else:
            return kind, kid, key, upload_glb_model(fpath, f"OpenKart_{kid}_{key}", CREATOR_USER_ID, api_key)

    errors: list[str] = []
    done_cnt = 0
    with ThreadPoolExecutor(max_workers=workers) as ex:
        futs = {ex.submit(run_task, t): t for t in tasks}
        for fut in as_completed(futs):
            t = futs[fut]
            try:
                kind, kid, key, asset_id = fut.result()
                doc = manifests[kid]
                if kind == "icon":
                    doc["iconDecalId"] = asset_id
                elif kind == "tex":
                    doc.setdefault("textureDecalIds", {})[key] = asset_id
                else:
                    doc["parts"][key]["modelAssetId"] = asset_id
                mpath = repo_root / "assets" / "karts" / kid / "roblox_assets.json"
                mpath.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
                done_cnt += 1
                print(f"[{done_cnt}/{len(tasks)}] {kind} {kid}.{key} -> {asset_id}")
            except Exception as exc:
                msg = f"ERROR {t[0]} {t[1]}.{t[2]}: {exc}"
                print(msg)
                errors.append(msg)

    if errors:
        raise RuntimeError(f"{len(errors)} upload(s) failed; first: {errors[0]}")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--convert-only", action="store_true")
    parser.add_argument("--upload", action="store_true")
    parser.add_argument("--bounds-only", action="store_true", help="Rewrite KartBoundsData.lua and nothing else")
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--karts", help="Comma separated kart ids to upload / resolve (default: all 18)")
    parser.add_argument("--write-resolve", metavar="OUT", help="Write the Studio execute_luau script that resolves meshIds")
    parser.add_argument("--apply-resolved", metavar="JSON", help="Merge a RESOLVED_JSON result file into the manifests")
    args = parser.parse_args()
    repo_root = Path(".").resolve()
    karts = [k for k in (args.karts or "").split(",") if k] or None
    if args.write_resolve:
        count = write_resolve_request(repo_root, Path(args.write_resolve), karts)
        print(f"{count} part model(s) to resolve -> {args.write_resolve}")
        return 0
    if args.apply_resolved:
        text = Path(args.apply_resolved).read_text(encoding="utf-8")
        payload = text.split("RESOLVED_JSON:", 1)[-1].strip()
        print(f"Applied {apply_resolved_meshes(repo_root, json.loads(payload))} meshId(s)")
        return 0
    if args.bounds_only:
        reports = regenerate_bounds(repo_root)
        print(f"Regenerated src/shared/kart/KartBoundsData.lua for {len(reports)} karts")
        return 0
    reports = convert_all(repo_root)
    print(f"Converted {len(reports)} karts -> build/karts/ & src/shared/kart/KartBoundsData.lua")
    if args.upload and not args.convert_only:
        upload_pending(repo_root, workers=args.workers, karts=karts)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
