# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate src/shared/menu/CatalogData.lua from playable track & kart manifests."""

from __future__ import annotations

import json
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

TRACK_METADATA: dict[str, dict[str, Any]] = {
    "sandtrack": {
        "name": "Shifting Sands",
        "designer": "ctdabomb",
        "defaultLaps": 5,
        "screenshotAssetKey": "sshot-sandtrack.jpg",
    },
    "zengarden": {
        "name": "Zen Garden",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 4,  # stk-assets tracks/zengarden/track.xml default-number-of-laps
        "screenshotAssetKey": "sshot-zengarden.jpg",
    },
    "abyss": {
        "name": "Antediluvian Abyss",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-abyss.jpg",
    },
    "lighthouse": {
        "name": "Around the Lighthouse",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 4,
        "screenshotAssetKey": "sshot-lighthouse.jpg",
    },
    "snowmountain": {
        "name": "Northern Resort",
        "designer": "Canis Lupus",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-snowmountain.jpg",
    },
    "xr591": {
        "name": "XR591",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-xr591.jpg",
    },
    "scotland": {
        "name": "Nessie's Pond",
        "designer": "Canis Lupus",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-scotland.jpg",
    },
    "ravenbridge_mansion": {
        "name": "Ravenbridge Mansion",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-ravenbridge_mansion.jpg",
    },
    "snowtuxpeak": {
        "name": "Snow Peak",
        "designer": "SuperTuxKart team / Ivar ten Cate",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-snowtuxpeak.jpg",
    },
    "olivermath": {
        "name": "Oliver's Math Class",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-olivermath.jpg",
    },
    "mines": {
        "name": "Old Mine",
        "designer": "Jean-Manuel Clémençon & Ivar Ten Cate",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-mines.jpg",
    },
    "fortmagma": {
        "name": "Fort Magma",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-fortmagma.jpg",
    },
    "minigolf": {
        "name": "Minigolf",
        "designer": "Mac & rubberduck",
        "defaultLaps": 4,
        "screenshotAssetKey": "sshot-minigolf.jpg",
    },
    "stk_enterprise": {
        "name": "STK Enterprise",
        "designer": "rubberduck & Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-stk_enterprise.png",
    },
    "volcano_island": {
        "name": "Volcan Island",
        "designer": "Fabio Ponzi",
        "defaultLaps": 2,
        "screenshotAssetKey": "sshot-volcano_island.png",
    },
    "black_forest": {
        "name": "Black Forest",
        "designer": "Sven Andreas Belting",
        "defaultLaps": 2,
        "screenshotAssetKey": "sshot-black_forest.jpg",
    },
    "hacienda": {
        "name": "Hacienda",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-hacienda.jpg",
    },
    "cornfield_crossing": {
        "name": "Cornfield Crossing",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-cornfield_crossing.jpg",
    },
    "gran_paradiso_island": {
        "name": "Gran Paradiso Island",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-gran_paradiso_island.png",
    },
    "candela_city": {
        "name": "Candela City",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-candela_city.jpg",
    },
    "cocoa_temple": {
        "name": "Cocoa Temple",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 3,
        "screenshotAssetKey": "sshot-cocoa_temple.png",
    },
    # Arena / soccer tracks: listed only by the Battle / Soccer menus (`arena` = "battle" | "soccer").
    # The upstream track.xml screenshot is staged as `sshot-<id>.png` by the track upload, like every other track.
    "icy_soccer_field": {
        "name": "Icy Soccer Field",
        "designer": "Jean-Manuel Clémençon & Benau",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-icy_soccer_field.png",
        "arena": "soccer",
    },
    "alien_signal": {
        "name": "Alien Signal",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-alien_signal.jpg",
        "arena": "battle",
    },
    "ancient_colosseum_labyrinth": {
        "name": "Ancient Colosseum Labyrinth",
        "designer": "Typhon306",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-ancient_colosseum_labyrinth.jpg",
        "arena": "battle",
    },
    "arena_candela_city": {
        "name": "Candela City",
        "designer": "Jean-Manuel Clémençon & Benau",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-arena_candela_city.jpg",
        "arena": "battle",
    },
    "battleisland": {
        "name": "Battle Island",
        "designer": "qubodup & Typhon306",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-battleisland.jpg",
        "arena": "battle",
    },
    "cave": {
        "name": "Cave X",
        "designer": "MacIO, MiniBjorn & Typhon306",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-cave.png",
        "arena": "battle",
    },
    "lasdunasarena": {
        "name": "Las Dunas Arena",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-lasdunasarena.jpg",
        "arena": "battle",
    },
    "pumpkin_park": {
        "name": "Pumpkin Park",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-pumpkin_park.jpg",
        "arena": "battle",
    },
    "stadium": {
        "name": "The Stadium",
        "designer": "Thomas Oppl & Wayne Dennis",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-stadium.png",
        "arena": "battle",
    },
    "temple": {
        "name": "Temple",
        "designer": "Anon",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-temple.png",
        "arena": "battle",
    },
    "hole_drop": {
        "name": "Hole Drop",
        "designer": "CrystalDaEevee & Sven Andreas Belting",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-hole_drop.jpg",
        "arena": "soccer",
    },
    "lasdunassoccer": {
        "name": "Las Dunas Soccer Stadium",
        "designer": "Jean-Manuel Clémençon",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-lasdunassoccer.jpg",
        "arena": "soccer",
    },
    "oasis": {
        "name": "Oasis",
        "designer": "CrystalDaEevee",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-oasis.jpg",
        "arena": "soccer",
    },
    "soccer_field": {
        "name": "Soccer Field",
        "designer": "Lionel Fuentes & Thomas Oppl & Wayne Dennis",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-soccer_field.png",
        "arena": "soccer",
    },
    "xr_soccer": {
        "name": "XR-4R3N4",
        "designer": "CrystalDaEevee",
        "defaultLaps": 1,
        "screenshotAssetKey": "sshot-xr_soccer.jpg",
        "arena": "soccer",
    },
}

KART_METADATA: dict[str, dict[str, Any]] = {
    "adiumy": {"name": "Adiumy", "kartClass": "medium"},
    "amanda": {"name": "Amanda", "kartClass": "heavy"},
    "beastie": {"name": "Godette", "kartClass": "heavy"},
    "emule": {"name": "Emule", "kartClass": "medium"},
    "gavroche": {"name": "Gavroche", "kartClass": "medium"},
    "gnu": {"name": "Gnu", "kartClass": "medium"},
    "hexley": {"name": "Hexley", "kartClass": "light"},
    "kiki": {"name": "Kiki", "kartClass": "light"},
    "konqi": {"name": "Konqi", "kartClass": "medium"},
    "nolok": {"name": "Nolok", "kartClass": "medium"},
    "pidgin": {"name": "Pidgin", "kartClass": "heavy"},
    "puffy": {"name": "Puffy", "kartClass": "heavy"},
    "sara_the_racer": {"name": "Pepper", "kartClass": "light"},
    "sara_the_wizard": {"name": "Sara", "kartClass": "medium"},
    "suzanne": {"name": "Suzanne", "kartClass": "medium"},
    "tux": {
        "name": "Tux",
        "kartClass": "medium",
        "iconId": "rbxassetid://106784086588016",
    },
    "wilber": {"name": "Wilber", "kartClass": "light"},
    "xue": {"name": "Xue", "kartClass": "medium"},
}


# Per-kart audio, from each official kart.xml `<sounds engine="small|large" ...><skid name="..."/></sounds>`
# (stk-code src/karts/kart_properties.cpp:L532-L605: "large"/"small" pick engine_large/engine_small, a skid
# node names a default or kart-specific .ogg). OpenKart adds one value upstream lacks: `engine="none"` means
# the kart has no engine loop at all (docs/divergences.md "Per-kart engine and skid sounds").
AUDIO_FALLBACK = {"engineSound": "large", "skidSound": ""}


def kart_audio(repo_root: Path, kart_id: str) -> dict[str, str]:
    """engineSound ("small" | "large" | "none") and skidSound ("" | "default" | file name) of a kart."""
    kart_xml = repo_root.resolve().parent / "stk-assets" / "karts" / kart_id / "kart.xml"
    if not kart_xml.is_file():
        return dict(AUDIO_FALLBACK)
    root = ET.parse(kart_xml).getroot()
    sounds = root.find("sounds")
    if sounds is None:
        return {"engineSound": "small", "skidSound": ""}  # kart_properties.cpp:L101 default engine_small
    engine = sounds.get("engine", "small").strip().lower()
    skid = sounds.find("skid")
    return {
        "engineSound": engine if engine in ("small", "large", "none") else "small",
        "skidSound": (skid.get("name", "") if skid is not None else "").strip(),
    }


def build_catalog(repo_root: Path) -> dict[str, list[dict[str, Any]]]:
    menu_manifest_path = repo_root / "assets" / "gui" / "menu" / "roblox_assets.json"
    menu_assets: dict[str, str] = {}
    if menu_manifest_path.is_file():
        menu_assets = json.loads(menu_manifest_path.read_text(encoding="utf-8")).get("assets", {})

    tracks: list[dict[str, Any]] = []
    tracks_dir = repo_root / "assets" / "tracks"
    if tracks_dir.is_dir():
        for track_id, meta in TRACK_METADATA.items():
            manifest_path = tracks_dir / track_id / "roblox_assets.json"
            rbxmx_path = repo_root / "assets" / "roblox" / "tracks" / f"{track_id}.rbxmx"
            if not manifest_path.is_file() or not rbxmx_path.is_file():
                continue
            doc = json.loads(manifest_path.read_text(encoding="utf-8"))
            if not doc.get("track_id") or not (doc.get("textures") or meta.get("arena")):
                continue
            tracks.append(
                {
                    "id": track_id,
                    "name": meta["name"],
                    "designer": meta["designer"],
                    "defaultLaps": int(meta["defaultLaps"]),
                    "screenshotId": menu_assets.get(meta["screenshotAssetKey"])
                    or doc["textures"].get(meta["screenshotAssetKey"], ""),
                    "playable": True,
                    "arena": meta.get("arena", ""),
                }
            )

    karts: list[dict[str, Any]] = []
    karts_dir = repo_root / "assets" / "karts"
    if karts_dir.is_dir():
        for manifest_path in sorted(karts_dir.glob("*/roblox_assets.json")):
            kart_dir = manifest_path.parent
            kart_id = kart_dir.name
            doc = json.loads(manifest_path.read_text(encoding="utf-8"))
            parts = doc.get("parts", {})
            if not doc.get("kartId") or not any(p.get("meshId") for p in parts.values()):
                continue
            meta = KART_METADATA.get(kart_id)
            if not meta:
                continue
            karts.append(
                {
                    "id": kart_id,
                    "name": str(doc.get("kartName") or meta["name"]),
                    "kartType": str(doc.get("kartType") or meta["kartClass"]),
                    "kartClass": str(doc.get("kartType") or meta["kartClass"]),
                    "iconId": str(doc.get("iconId") or meta.get("iconId") or ""),
                    "playable": True,
                    **kart_audio(repo_root, kart_id),
                }
            )

    return {"tracks": tracks, "karts": karts}


def format_luau(catalog: dict[str, list[dict[str, Any]]]) -> str:
    lines = [
        "--!strict",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        "-- Generated by tools/stk2rbx/catalog_emit.py from assets/*/roblox_assets.json (STK 1.5).",
        "",
        "export type TrackEntry = {",
        "\tid: string,",
        "\tname: string,",
        "\tdesigner: string,",
        "\tdefaultLaps: number,",
        "\tscreenshotId: string,",
        "\tplayable: boolean,",
        '\tarena: string?, -- "battle" | "soccer" for arena tracks (listed only by those menus)',
        '\tmodes: { string }?, -- add-ons: "battle" | "ctf" | "soccer" (overrides `arena` for the arena menus), or "egghunt" on a track',
        "}",
        "",
        "export type KartEntry = {",
        "\tid: string,",
        "\tname: string,",
        "\tkartType: string,",
        "\ticonId: string,",
        "\tplayable: boolean,",
        "\tengineSound: string?, -- \"small\" | \"large\" | \"none\" (kart.xml <sounds engine>)",
        "\tskidSound: string?, -- \"\" | \"default\" | kart-specific .ogg (kart.xml <skid name>)",
        "}",
        "",
        "local CatalogData = {",
        "\ttracks = {",
    ]
    for t in catalog["tracks"]:
        lines.extend(
            [
                "\t\t{",
                f'\t\t\tid = "{t["id"]}",',
                f'\t\t\tname = "{t["name"]}",',
                f'\t\t\tdesigner = "{t["designer"]}",',
                f'\t\t\tdefaultLaps = {t["defaultLaps"]},',
                f'\t\t\tscreenshotId = "{t["screenshotId"]}",',
                f'\t\t\tplayable = {"true" if t["playable"] else "false"},',
                *([f'\t\t\tarena = "{t["arena"]}",'] if t.get("arena") else []),
                "\t\t},",
            ]
        )
    lines.append("\t} :: { TrackEntry },")
    lines.append("\tkarts = {")
    for k in catalog["karts"]:
        lines.extend(
            [
                "\t\t{",
                f'\t\t\tid = "{k["id"]}",',
                f'\t\t\tname = "{k["name"]}",',
                f'\t\t\tkartType = "{k["kartType"]}",',
                f'\t\t\ticonId = "{k["iconId"]}",',
                f'\t\t\tplayable = {"true" if k["playable"] else "false"},',
                f'\t\t\tengineSound = "{k["engineSound"]}",',
                *([f'\t\t\tskidSound = "{k["skidSound"]}",'] if k["skidSound"] else []),
                "\t\t},",
            ]
        )
    lines.extend(
        [
            "\t} :: { KartEntry },",
            "}",
            "",
            "return CatalogData",
            "",
        ]
    )
    return "\n".join(lines)


def main() -> int:
    repo_root = Path(__file__).resolve().parents[2]
    catalog = build_catalog(repo_root)
    out_path = repo_root / "src" / "shared" / "menu" / "CatalogData.lua"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(format_luau(catalog), encoding="utf-8")
    print(f"Emitted {out_path} ({len(catalog['tracks'])} tracks, {len(catalog['karts'])} karts)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
