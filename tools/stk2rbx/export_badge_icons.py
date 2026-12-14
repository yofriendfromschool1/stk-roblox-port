# SPDX-License-Identifier: GPL-3.0-or-later
"""Export Roblox Badge icons + the Creator Dashboard checklist for the OpenKart achievements.

Official achievements come from STK 1.5 rev 18627 ``data/achievements.xml`` (id/name/description). The cup mastery
trophies and OpenKart milestones mirror ``src/shared/achievements/AchievementDefs.lua``.

Every icon is a 512x512 RGBA PNG: a tier-coloured disc with the STK cup icon of that tier (``cup_bronze`` ..
``cup_platinum``, CC-BY-SA 3.0+, ``data/gui/icons/licenses.txt``) and a small category emblem, all kept inside the
circular safe zone Roblox crops badge art to. No text, URLs or logos are drawn (AGENTS.md ToS gate).

Usage:  python -m tools.stk2rbx.export_badge_icons [--repo-root .] [--achievements-xml PATH]
Requires Pillow.
"""

from __future__ import annotations

import argparse
import math
import re
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

SIZE = 512
# Roblox crops badge art to a circle; keep all artwork inside 80% of the diameter.
SAFE_RADIUS = int(SIZE * 0.5 * 0.80)
BADGE_NAME_MAX = 50  # Creator Dashboard limits
BADGE_DESC_MAX = 1000

TIER_COLORS = {
    "bronze": ((205, 127, 50), (120, 66, 24)),
    "silver": ((200, 206, 214), (104, 112, 124)),
    "gold": ((255, 203, 64), (166, 112, 14)),
    "platinum": ((140, 226, 214), (36, 120, 118)),
}
CATEGORY_LABEL = {
    "trophies": "Trophies",
    "racing": "Racing",
    "items": "Items & Skills",
    "battle": "Battle & Soccer",
    "online": "Online",
}
# Same order and tiers as AchievementDefs.lua (STK entries use presentation tiers, upstream has none).
STK_META = {
    1: ("racing", "gold"),
    2: ("items", "silver"),
    3: ("items", "silver"),
    4: ("racing", "silver"),
    5: ("items", "bronze"),
    6: ("racing", "gold"),
    7: ("items", "bronze"),
    8: ("racing", "silver"),
    9: ("items", "bronze"),
    10: ("racing", "bronze"),
    11: ("items", "silver"),
    12: ("racing", "platinum"),
}
# Descriptions that differ from achievements.xml because the game's rule does (docs/divergences.md), as in
# AchievementDefs.lua.
DESCRIPTION_OVERRIDES = {
    6: "Win against at least 3 AIs in normal race and follow the leader, and against 2 ghosts in time trial.",
}
OPENKART = [
    ("trophy_bronze", "Bronze Cup Master", "Complete every Grand Prix cup on Novice.", "trophies", "bronze"),
    ("trophy_silver", "Silver Cup Master", "Complete every Grand Prix cup on Intermediate.", "trophies", "silver"),
    ("trophy_gold", "Gold Cup Master", "Complete every Grand Prix cup on Expert.", "trophies", "gold"),
    ("trophy_platinum", "Platinum Cup Master", "Complete every Grand Prix cup on SuperTux.", "trophies", "platinum"),
    ("first_win", "First Win", "Win a race against at least 3 AIs.", "racing", "bronze"),
    ("ranked_debut", "Online Ranked Debut", "Finish a ranked online race.", "online", "bronze"),
    ("soccer_hat_trick", "Soccer Hat-Trick", "Score 3 goals in one soccer match.", "battle", "silver"),
    ("ctf_capture", "Flag Capture", "Capture the enemy flag in Capture the Flag.", "battle", "silver"),
    ("ghost_beater", "Ghost Beater", "Finish a time trial ahead of a ghost.", "racing", "silver"),
    ("battle_victor", "Battle Victor", "Win a 3 Strikes Battle.", "battle", "silver"),
    (
        "platinum_master",
        "Platinum Master",
        "Unlock every official achievement and the Platinum Cup Master trophy.",
        "trophies",
        "platinum",
    ),
]


@dataclass
class Badge:
    id: str
    name: str
    description: str
    category: str
    tier: str
    source: str

    @property
    def icon_file(self) -> str:
        slug = re.sub(r"[^a-z0-9]+", "_", self.name.lower()).strip("_")
        return f"{self.id}_{slug}.png" if self.id.isdigit() else f"{self.id}.png"


def parse_stk_achievements(xml_path: Path) -> list[Badge]:
    """Official achievements (achievements.xml). Goal-less secret entries can never unlock and get no badge."""
    root = ET.parse(xml_path).getroot()
    out: list[Badge] = []
    for el in root.findall("achievement"):
        aid = int(el.attrib["id"])
        if el.attrib.get("secret") == "yes" and el.find("goal") is None:
            continue
        category, tier = STK_META[aid]
        description = DESCRIPTION_OVERRIDES.get(aid, el.attrib["description"])
        out.append(Badge(str(aid), el.attrib["name"], description, category, tier, "stk"))
    return out


def all_badges(xml_path: Path) -> list[Badge]:
    badges = parse_stk_achievements(xml_path)
    for bid, name, desc, category, tier in OPENKART:
        badges.append(Badge(bid, name, desc, category, tier, "openkart"))
    return badges


def _gradient_disc(tier: str) -> Image.Image:
    light, dark = TIER_COLORS[tier]
    img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    px = img.load()
    cx = cy = SIZE / 2
    radius = SIZE / 2 - 2
    for y in range(SIZE):
        for x in range(SIZE):
            d = math.hypot(x - cx, y - cy)
            if d > radius:
                continue
            t = min(1.0, d / radius)
            # darker toward the rim; soft light from the upper left
            shade = 1.0 - 0.55 * t * t
            lx = 1.0 - 0.25 * ((x / SIZE) + (y / SIZE))
            k = max(0.0, min(1.0, shade * lx))
            px[x, y] = tuple(int(dark[i] + (light[i] - dark[i]) * k) for i in range(3)) + (255,)
    return img


def _emblem(category: str, draw: ImageDraw.ImageDraw, cx: int, cy: int, r: int, fill, edge) -> None:
    if category == "racing":  # chevrons
        for dy in (-r // 2, r // 4):
            draw.polygon(
                [(cx - r, cy + dy), (cx, cy + dy - r // 2), (cx + r, cy + dy), (cx + r, cy + dy + r // 3), (cx, cy + dy - r // 6), (cx - r, cy + dy + r // 3)],
                fill=fill,
                outline=edge,
            )
    elif category == "items":  # round bomb-like item
        draw.ellipse([cx - r, cy - r, cx + r, cy + r], fill=fill, outline=edge, width=4)
        draw.ellipse([cx - r // 3, cy - r // 3, cx + r // 3, cy + r // 3], fill=edge)
    elif category == "battle":  # star
        pts = []
        for i in range(10):
            ang = -math.pi / 2 + i * math.pi / 5
            rad = r if i % 2 == 0 else r * 0.45
            pts.append((cx + rad * math.cos(ang), cy + rad * math.sin(ang)))
        draw.polygon(pts, fill=fill, outline=edge)
    elif category == "online":  # ring with a centre dot
        draw.ellipse([cx - r, cy - r, cx + r, cy + r], outline=fill, width=max(6, r // 4))
        draw.ellipse([cx - r // 4, cy - r // 4, cx + r // 4, cy + r // 4], fill=fill)
    else:  # trophies: three-point crown
        draw.polygon(
            [(cx - r, cy + r // 2), (cx - r, cy - r // 2), (cx - r // 2, cy), (cx, cy - r), (cx + r // 2, cy), (cx + r, cy - r // 2), (cx + r, cy + r // 2)],
            fill=fill,
            outline=edge,
        )


def render_icon(badge: Badge, cup_path: Path) -> Image.Image:
    img = _gradient_disc(badge.tier)
    light, dark = TIER_COLORS[badge.tier]
    draw = ImageDraw.Draw(img)
    # rim ring just outside the safe zone
    draw.ellipse([SIZE // 2 - SAFE_RADIUS - 8, SIZE // 2 - SAFE_RADIUS - 8, SIZE // 2 + SAFE_RADIUS + 8, SIZE // 2 + SAFE_RADIUS + 8], outline=(255, 255, 255, 120), width=6)
    cup = Image.open(cup_path).convert("RGBA")
    # the cup fills the upper two thirds of the safe disc
    cup_px = int(SAFE_RADIUS * 1.25)
    cup = cup.resize((cup_px, cup_px), Image.LANCZOS)
    shadow = Image.new("RGBA", img.size, (0, 0, 0, 0))
    shadow.paste(cup, ((SIZE - cup_px) // 2 + 6, (SIZE - cup_px) // 2 - 30 + 8), cup)
    shadow = shadow.filter(ImageFilter.GaussianBlur(8))
    shadow_a = shadow.split()[3].point(lambda a: int(a * 0.45))
    shadow.putalpha(shadow_a)
    shadow_rgb = Image.new("RGBA", img.size, (0, 0, 0, 255))
    shadow_rgb.putalpha(shadow_a)
    img = Image.alpha_composite(img, shadow_rgb)
    img.alpha_composite(cup, ((SIZE - cup_px) // 2, (SIZE - cup_px) // 2 - 30))
    draw = ImageDraw.Draw(img)
    _emblem(badge.category, draw, SIZE // 2, SIZE // 2 + int(SAFE_RADIUS * 0.72), int(SAFE_RADIUS * 0.17), (255, 255, 255, 235), dark + (255,))
    # clip everything outside the disc so corners stay transparent
    mask = Image.new("L", (SIZE, SIZE), 0)
    ImageDraw.Draw(mask).ellipse([2, 2, SIZE - 3, SIZE - 3], fill=255)
    img.putalpha(Image.composite(img.split()[3], Image.new("L", (SIZE, SIZE), 0), mask))
    return img


def checklist_markdown(badges: list[Badge]) -> str:
    lines = [
        "# Roblox Badges checklist",
        "",
        "Generated by `python -m tools.stk2rbx.export_badge_icons`. Do not edit by hand.",
        "",
        "Create each badge on the Creator Dashboard (Roblox allows 5 free badges per day), upload the matching 512x512 icon "
        "from `assets/badge_icons/`, then uncomment its line in `src/shared/achievements/BadgeConfig.lua` and paste the badge id. "
        "Players who already earned the achievement receive the new badge the next time they join.",
        "",
        "Official achievements come from STK 1.5 rev 18627 `data/achievements.xml`; tiers on them are an OpenKart presentation "
        "choice. The secret achievement (id 10) has no goals upstream and never unlocks, so it has no badge.",
        "",
        "| # | Achievement id | Badge name | Badge description | Tier | Category | Icon file |",
        "|---|---|---|---|---|---|---|",
    ]
    for i, b in enumerate(badges, 1):
        name = b.name.replace("|", "/")
        desc = b.description.replace("|", "/")
        lines.append(
            f"| {i} | `{b.id}` | {name} | {desc} | {b.tier.capitalize()} | {CATEGORY_LABEL[b.category]} | `{b.icon_file}` |"
        )
    lines += [
        "",
        "Icon artwork: STK cup icons `cup_bronze.png`, `cup_silver.png`, `cup_gold.png`, `cup_platinum.png` "
        "(SuperTuxKart dev team, CC-BY-SA 3.0+), composited with original OpenKart emblems; see `assets/CREDITS.md`.",
        "",
    ]
    return "\n".join(lines)


def validate(badges: list[Badge]) -> None:
    for b in badges:
        if len(b.name) > BADGE_NAME_MAX or len(b.description) > BADGE_DESC_MAX:
            raise ValueError(f"badge {b.id}: name/description exceeds Creator Dashboard limits")
        text = f"{b.name} {b.description}".lower()
        if re.search(r"https?://|www\.|\.(com|net|org)\b", text):
            raise ValueError(f"badge {b.id}: text contains a URL (AGENTS.md ToS gate)")


def export(repo_root: Path, xml_path: Path, icons_dir: Path | None = None) -> list[Badge]:
    icons_dir = icons_dir or repo_root / "assets" / "gui" / "menu"
    badges = all_badges(xml_path)
    validate(badges)
    out_dir = repo_root / "assets" / "badge_icons"
    out_dir.mkdir(parents=True, exist_ok=True)
    for b in badges:
        render_icon(b, icons_dir / f"cup_{b.tier}.png").save(out_dir / b.icon_file, optimize=True)
    docs = repo_root / "docs"
    docs.mkdir(exist_ok=True)
    (docs / "roblox-badges-checklist.md").write_text(checklist_markdown(badges), encoding="utf-8", newline="\n")
    return badges


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--repo-root", type=Path, default=Path.cwd())
    ap.add_argument("--achievements-xml", type=Path, default=None)
    args = ap.parse_args(argv)
    xml = args.achievements_xml or (args.repo_root.parent / "stk-code" / "data" / "achievements.xml")
    badges = export(args.repo_root, xml)
    print(f"exported {len(badges)} badge icons to assets/badge_icons/ and docs/roblox-badges-checklist.md")
    return 0


if __name__ == "__main__":
    sys.exit(main())
