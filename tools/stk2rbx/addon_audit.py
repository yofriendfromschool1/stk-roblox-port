# SPDX-License-Identifier: GPL-3.0-or-later
"""Official STK add-on candidate auditor (docs/addon-audit-report.md, build/addon_audit.json).

Classifies every approved, current, not-yet-allowlisted official add-on into
  READY    clear open license, no IP/ToS keyword hit, converts cleanly (laps count for race tracks)
  REVIEW   unclear/missing license, borderline name or theme, conversion warnings, or not converted
  BLOCKED  third-party IP / trademark / ToS risk, non-commercial / no-derivatives / proprietary license, or a
           conversion that fails (broken geometry, laps that cannot count, unsupported format)

READY means the AUTOMATED gates passed. AGENTS.md still requires a person to look at every texture before the id goes
into assets/addons_allowlist.json with tos_verified=true: this tool never edits that file.

Pipeline: the feed metadata is screened first (a hard IP hit skips the download). Everything else is downloaded one
archive at a time into its own scratch directory, its License.txt and file names are read, and it is dry-run converted
with the same convert_addon_zip the publisher uses. Each add-on is audited in a child process (`--worker`), so a
crashing or hanging conversion costs one add-on, never the run. Raw facts are cached under build/addon_audit/cache,
and the verdict is recomputed from them, so changing a keyword list never needs a re-download.

  python -I tools/stk2rbx/addon_audit.py                 # audit everything, write report + JSON
  python -I tools/stk2rbx/addon_audit.py --report-only   # rebuild the report from the cache (no network)
  python -I tools/stk2rbx/addon_audit.py --only a,b      # a few ids
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import time
import unicodedata
import xml.etree.ElementTree as ET
import zipfile
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

if __package__ in (None, ""):  # run as a script (python -I tools/stk2rbx/addon_audit.py): -I drops the script dir too
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from tools.stk2rbx import addon_sync as sync  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[2]
AUDIT_VERSION = 1  # bump when the raw facts a worker records change (cached records are then re-collected)
AUDIT_DIR_REL = Path("build") / "addon_audit"
REPORT_REL = Path("docs") / "addon-audit-report.md"
JSON_REL = Path("build") / "addon_audit.json"
DOWNLOAD_PREFIX = sync.LIVE_DL_PREFIX  # the only host an archive may come from
LICENSE_TEXT_CAP = 64 * 1024
EXTRA_TEXT_CAP = 16 * 1024
NAME_LIST_CAP = 4000
DATASTORE_LIMIT_CHARS = 4 * 1024 * 1024  # Roblox DataStore: one value is at most 4,194,304 characters

READY, REVIEW, BLOCKED = "ready", "review", "blocked"
TYPES = ("track", "kart", "arena", "soccer")

# ----------------------------------------------------------------------------- keyword tiers
# Matched as whole words after accent/punctuation folding (so "Pokémon", "pac-man" and "Pac Man" all hit). HARD = the
# add-on is third-party IP or breaks Roblox Community Standards: BLOCKED. SOFT = ambiguous word or theme: REVIEW.
# The checked-in assets/addons_blocklist.json keywords are always HARD as well.

HARD_KEYWORDS = {
    "nintendo": "Nintendo",
    **dict.fromkeys(
        ["mario kart", "super mario", "wario", "waluigi", "rosalina", "princess peach", "toadette", "metroid", "pikmin",
         "splatoon", "animal crossing", "smash bros", "star fox", "f zero", "fzero", "rainbow road", "gamecube", "n64",
         "kirby", "zelda", "pokemon", "pikachu", "digimon"],
        "Nintendo / Pokemon",
    ),
    **dict.fromkeys(["sonic", "eggman", "sega", "dreamcast", "all stars racing"], "Sega"),
    **dict.fromkeys(
        ["minecraft", "fortnite", "roblox", "robux", "fnaf", "five nights at freddy", "freddy fazbear", "among us",
         "fall guys", "rocket league", "overwatch", "league of legends", "call of duty", "grand theft auto", "gta",
         "mortal kombat", "street fighter", "undertale", "hollow knight", "angry birds", "tetris",
         "pac man", "pacman", "mega man", "megaman", "crash bandicoot", "crash team racing", "spyro", "rayman",
         "banjo kazooie", "donkey kong", "diddy kong", "playstation", "xbox", "need for speed", "gran turismo",
         "forza", "burnout", "wipeout", "beach buggy", "vector unit", "hot wheels", "garfield kart"],
        "game franchise",
    ),
    **dict.fromkeys(
        ["star wars", "starwars", "star trek", "harry potter", "hogwarts", "lord of the rings", "middle earth",
         "jurassic park", "jurassic world", "indiana jones", "james bond", "game of thrones", "stranger things",
         "squid game", "ghostbusters", "back to the future", "mad max", "terminator", "shrek", "madagascar",
         "toy story", "finding nemo", "monsters inc", "lion king", "moana", "minion", "minions"],
        "film / TV franchise",
    ),
    **dict.fromkeys(
        ["disney", "mickey", "pixar", "marvel", "avengers", "batman", "superman", "spiderman", "spider man",
         "dc comics", "dreamworks", "nickelodeon", "cartoon network", "hello kitty", "sanrio", "spongebob",
         "simpsons", "family guy", "south park", "futurama", "rick and morty", "looney tunes", "tom and jerry",
         "scooby doo", "flintstones", "peppa pig", "paw patrol", "bluey", "sesame street", "my little pony",
         "steven universe", "adventure time", "gravity falls", "teenage mutant", "ninja turtles", "power rangers",
         "transformers", "lego"],
        "cartoon / comic franchise",
    ),
    **dict.fromkeys(
        ["naruto", "dragon ball", "goku", "one piece", "bleach", "jojo", "sailor moon", "evangelion", "gundam",
         "ghibli", "totoro", "attack on titan", "demon slayer", "my hero academia"],
        "anime franchise",
    ),
    **dict.fromkeys(
        ["ferrari", "lamborghini", "porsche", "bmw", "mercedes", "audi", "volkswagen", "toyota", "honda", "nissan",
         "mazda", "subaru", "mitsubishi", "lexus", "chevrolet", "chevy", "tesla", "bugatti", "mclaren", "maserati",
         "aston martin", "bentley", "rolls royce", "hyundai", "ducati", "harley", "yamaha", "delorean", "lightning mcqueen",
         "formula 1", "nascar"],
        "real vehicle marque / series",
    ),
    **dict.fromkeys(
        ["coca cola", "pepsi", "red bull", "redbull", "monster energy", "mcdonald", "burger king", "kfc", "nike", "adidas"],
        "real-world brand",
    ),
    **dict.fromkeys(
        ["nsfw", "porn", "porno", "hentai", "erotic", "nude", "naked", "sex", "sexy", "sexual", "fetish", "bdsm",
         "boobs", "titties", "xxx", "fuck", "fucking", "shit", "bitch", "cunt", "whore", "slut", "pussy", "asshole",
         "nigger", "nigga", "faggot", "retard"],
        "adult / profanity / slur (Roblox Community Standards)",
    ),
    **dict.fromkeys(
        ["nazi", "swastika", "hitler", "third reich", "kkk", "isis", "taliban", "hamas", "hezbollah", "allah", "jesus",
         "christ", "muhammad", "buddha"],
        "political / religious symbol or figure (Roblox Community Standards)",
    ),
    **dict.fromkeys(["game rip", "ripped from"], "ripped from a commercial game"),
    **dict.fromkeys(
        ["samus", "bomberman", "sackboy", "kratos", "master chief", "lara croft", "tomb raider", "witcher", "skyrim",
         "fallout", "dark souls", "triforce", "hylian", "ocarina", "duke nukem", "rainbow dash"],
        "game franchise / character",
    ),
    **dict.fromkeys(["stallman"], "real person (name, likeness)"),
    **dict.fromkeys(["pizza tower"], "game franchise (sprites)"),
    # Purged 2026-12-12: these published kart ports turned out to be copies of copyrighted vehicles (their exact ids are
    # also in addons_blocklist.json blocked_ids). "lightning" alone is an ordinary word, so only the id and the full
    # character name ("lightning mcqueen", above) block it.
    **dict.fromkeys(["hotrod", "iron eagle", "jalapeno"], "ported copyrighted vehicle"),
}

SOFT_KEYWORDS = {
    **dict.fromkeys(
        ["youtube", "twitch", "tiktok", "instagram", "snapchat", "facebook", "twitter", "discord", "reddit",
         "patreon", "paypal", "kofi", "ko fi", "onlyfans", "whatsapp", "telegram"],
        "off-platform site / social / donation mention (scrubbed from text; check textures for it)",
    ),
    **dict.fromkeys(
        ["ford", "dodge", "jeep", "mini cooper", "lotus", "jaguar", "mustang", "corvette", "camaro", "skyline", "gtr",
         "supra", "lancer", "impreza", "wrx", "le mans", "nurburgring", "suzuka", "silverstone", "f1"],
        "ambiguous vehicle / circuit name",
    ),
    **dict.fromkeys(
        ["anime", "manga", "movie", "film", "cartoon", "parody", "tribute", "fan art", "fanart", "fan made", "remake",
         "recreation", "inspired by", "based on", "ported from", "port of", "converted from", "from the game",
         "avatar", "matrix", "steam", "google", "apple", "halo", "doom", "frozen", "ripped"],
        "borderline theme (derivative of something: verify the original's rights)",
    ),
    **dict.fromkeys(
        ["blood", "bloody", "gore", "kill", "murder", "suicide", "drug", "drugs", "weed", "cannabis", "marijuana",
         "cocaine", "420", "beer", "alcohol", "vodka", "whiskey", "whisky", "wine", "tobacco", "cigarette", "cigarettes",
         "cigar", "gun", "guns", "rifle", "gambling", "lottery", "slot machine", "hell", "damn", "crap", "dick", "cock",
         "bastard"],
        "mature theme (Roblox Community Standards: alcohol / drugs / gore / violence)",
    ),
    **dict.fromkeys(
        ["link", "kario", "dashie", "knuckles", "tails"],
        "name of a third-party character (or a play on one)",
    ),
    **dict.fromkeys(
        ["accord", "civic", "corolla", "camry", "prius", "beetle", "firebird"],
        "name of a real vehicle model",
    ),
    **dict.fromkeys(
        ["android", "mozilla", "firefox", "vlc", "videolan", "ubuntu", "xubuntu", "kubuntu", "raspberry pi", "raspbi",
         "linux mint", "darktable", "emule", "beastie", "microsoft"],
        "software / company trademark (logo or mascot may be modelled in)",
    ),
    **dict.fromkeys(
        ["church", "chapel", "mosque", "synagogue", "cathedral", "religious", "holy", "god", "gods", "cross"],
        "religious setting",
    ),
}

# Short or everyday words that only mean something as the add-on's own title; matched against id / name fields only
# ("link" in a License.txt, "accord" in a read-me or a "beetle" texture are ordinary words).
NAME_ONLY_SOFT = frozenset({"link", "kario", "dashie", "knuckles", "tails", "accord", "civic", "corolla", "camry", "prius",
                            "beetle", "firebird", "cross", "god", "gods", "holy", "hell", "damn", "crap", "gun", "guns",
                            "wine", "apple", "google", "steam", "matrix", "avatar", "film", "movie"})
TITLE_FIELDS = frozenset({"id", "name", "track/kart.xml name"})

# File names (not content: the tool cannot read pixels) that suggest printed text or a brand mark on a texture.
LOGOISH_SUBSTRINGS = ("logo", "sponsor", "barcode", "advert", "billboard", "poster", "trademark", "watermark")
LOGOISH_TOKENS = ("qr", "brand", "ad", "ads")
INFO_TOKENS = ("sign", "banner", "text", "label", "flag", "graffiti", "stamp", "ticket", "menu", "signpost")
IMAGE_EXTS = (".png", ".jpg", ".jpeg", ".tga", ".bmp", ".dds")

# warnings convert_addon_zip adds that are expected for a clean conversion
BENIGN_WARNING_PREFIXES = (
    "no verified STK music matches",  # the default music plays
    sync.XML_REPAIR_WARNING,  # also recorded as a note
    sync.PROP_OMITTED_WARNING,  # also recorded as a note
)
# A failed conversion is BLOCKED only when the content itself cannot work. Everything else is a limit of today's
# converter (malformed-but-tolerated XML, a library prop missing from the pinned stk-assets, the 20k-triangle and
# 2048-stud Roblox caps): the add-on is not proven broken, so it is REVIEW tagged `converter-limit` and worth
# re-auditing after converter work.
BROKEN_CONVERSION_RE = re.compile(
    r"synthetic lap walk failed|\.b3d|legacy|oppose vertex normals|no start positions|cutscene|internal tracks|"
    r"no check lines|driveline", re.IGNORECASE,
)
CONVERTER_LIMIT = "converter-limit"
BENIGN_WARNING_RE = re.compile(r"^\d+ animated track object\(s\) exported as TrackObjectWorld movers$")


# ----------------------------------------------------------------------------- text screening


def fold(text: str) -> str:
    """Lower-case ASCII, every run of non-alphanumerics -> one space: 'Pokémon', 'POKEMON', 'pac-man' compare equal."""
    nfkd = unicodedata.normalize("NFKD", text or "")
    ascii_text = nfkd.encode("ascii", "ignore").decode("ascii").lower()
    return re.sub(r"[^a-z0-9]+", " ", ascii_text).strip()


def _word_hits(folded: str, keywords: Any) -> list[str]:
    padded = f" {folded} "
    return sorted({kw for kw in keywords if f" {fold(kw)} " in padded})


def keyword_hits(fields: dict[str, str], blocklist: dict[str, Any]) -> tuple[list[str], list[str]]:
    """(hard, soft) hits as 'keyword (category) in field'. Hard also includes assets/addons_blocklist.json."""
    hard: list[str] = []
    soft: list[str] = []
    blocked_ids = set(blocklist.get("blocked_ids", []))
    extra = blocklist.get("keywords", [])
    for fname, value in fields.items():
        folded = fold(value)
        if not folded:
            continue
        for kw in _word_hits(folded, HARD_KEYWORDS):
            hard.append(f"'{kw}' ({HARD_KEYWORDS[kw]}) in {fname}")
        for kw in _word_hits(folded, [k for k in extra if k not in HARD_KEYWORDS]):
            hard.append(f"'{kw}' (blocklist) in {fname}")
        for kw in _word_hits(folded, [k for k in SOFT_KEYWORDS if fname in TITLE_FIELDS or k not in NAME_ONLY_SOFT]):
            soft.append(f"'{kw}' ({SOFT_KEYWORDS[kw]}) in {fname}")
    if fields.get("id") in blocked_ids:
        hard.append("explicitly blocked id (assets/addons_blocklist.json)")
    return hard, soft


def texture_hints(names: list[str]) -> tuple[list[str], list[str]]:
    """(logo-ish, info) image file names worth looking at first. Names only: pixels are inspected by a person."""
    logoish: list[str] = []
    info: list[str] = []
    for full in names:
        base = full.replace("\\", "/").rsplit("/", 1)[-1]
        low = base.lower()
        if not low.endswith(IMAGE_EXTS):
            continue
        stem = re.sub(r"\.[a-z0-9]+$", "", low)
        tokens = [t for t in re.split(r"[^a-z]+", stem) if t]
        if any(s in stem for s in LOGOISH_SUBSTRINGS) or any(t in LOGOISH_TOKENS for t in tokens):
            logoish.append(base)
        elif any(t in INFO_TOKENS for t in tokens):
            info.append(base)
    return sorted(set(logoish)), sorted(set(info))


# ----------------------------------------------------------------------------- license classification

_RESTRICTED = [
    (re.compile(r"\bcc by (?:sa )?nc\b|\bcc by nd\b|\bnc sa\b"), "CC NonCommercial/NoDerivatives"),
    (re.compile(r"\bnon ?commercial\b|\bno commercial\b|\bnot for commercial\b|\bnon profit use\b"), "non-commercial terms"),
    (re.compile(r"\bno ?derivs?\b|\bno derivatives\b|\bnoderivatives\b"), "no-derivatives terms"),
    (re.compile(r"\bpersonal use only\b|\bfor personal use\b|\bnot for redistribution\b|\bno redistribution\b|"
                r"\bdo not redistribute\b|\bmay not be (?:used|redistributed|modified|shared)\b|"
                r"\bcannot be (?:used|redistributed|modified)\b|\bproprietary\b"), "proprietary / no-redistribution terms"),
]
_UNCLEAR = [
    (re.compile(r"\ball rights reserved\b"), "'all rights reserved'"),
    (re.compile(r"\bpermission (?:granted|given|from|of)\b|\bwith permission\b|\bby permission\b|\bused permission\b|"
                r"\bpermitted by\b"), "third-party permission (not a license)"),
    (re.compile(r"\bunknown (?:license|licence|source|author|origin)\b|\bnot sure\b|\bunsure\b|\bno licen[sc]e\b|"
                r"\bunlicensed\b|\bfound on\b|\bfrom the internet\b|\bgoogle images?\b|\bfree to use\b|\bfree for\b|"
                r"\btaken from\b"), "unverified provenance"),
]
_VER = r"(?: ?v?(\d(?:\.\d)?)\+?)?"
_OPEN = [
    ("CC0", re.compile(r"\bcc0\b|\bcc zero\b|\bcreative commons zero\b|\bpublic domain\b|\bpublicdomain\b")),
    ("CC-BY-SA", re.compile(r"\bcc by sa" + _VER + r"|\bcreative commons (?:attribution|by) share ?alike" + _VER
                           + r"|\bcreative commons by sa" + _VER)),
    ("CC-BY", re.compile(r"\bcc by(?! nc| nd| sa)" + _VER + r"|\bcreative commons (?:attribution|by)(?! non| no| share| sa)" + _VER)),
    ("LGPL", re.compile(r"\blgpl\b" + _VER + r"|\blesser general public licen[sc]e" + _VER)),
    ("GPL", re.compile(r"(?<!l)\bgpl\b" + _VER + r"|(?<!lesser )\bgeneral public licen[sc]e" + _VER)),
    ("MIT", re.compile(r"\bmit licen[sc]e\b|\bmit\b|\bexpat\b")),
    ("BSD", re.compile(r"\bbsd\b")),
    ("Apache", re.compile(r"\bapache\b" + _VER)),
    ("Zlib", re.compile(r"\bzlib\b")),
    ("Unlicense", re.compile(r"\bunlicense\b")),
]


@dataclass
class LicenseVerdict:
    state: str  # open | restricted | unclear | missing
    labels: list[str] = field(default_factory=list)  # normalized, e.g. CC-BY-SA-3.0
    problems: list[str] = field(default_factory=list)

    @property
    def label(self) -> str:
        return " + ".join(self.labels)


def classify_license(text: str) -> LicenseVerdict:
    """Read a License.txt. Any restrictive term anywhere is fatal (the whole archive is uploaded); an open license that
    sits next to 'all rights reserved' / 'permission granted' / unknown-provenance wording is only 'unclear'."""
    if not (text or "").strip():
        return LicenseVerdict("missing", problems=["no License.txt in the archive"])
    low = re.sub(r"[\s\-_/(),:;]+", " ", text.lower())
    restricted = [why for rx, why in _RESTRICTED if rx.search(low)]
    labels: list[str] = []
    for name, rx in _OPEN:
        for m in rx.finditer(low):
            version = next((g for g in m.groups() if g), "")
            if version and "." not in version:
                version += ".0"
            label = name + (f"-{version}" if version and name not in ("CC0", "MIT", "BSD", "Zlib", "Unlicense") else "")
            if label not in labels:
                labels.append(label)
    # the bare family name is redundant once a versioned one was found
    labels = [l for l in labels if not any(o != l and o.startswith(l + "-") for o in labels)]
    if restricted:
        return LicenseVerdict("restricted", labels, sorted(set(restricted)))
    unclear = [why for rx, why in _UNCLEAR if rx.search(low)]
    if not labels:
        return LicenseVerdict("unclear", [], ["no recognised open license named"] + unclear)
    if unclear:
        return LicenseVerdict("unclear", labels, sorted(set(unclear)))
    return LicenseVerdict("open", labels)


# ----------------------------------------------------------------------------- verdict


@dataclass
class Verdict:
    id: str
    type: str
    bucket: str
    reasons: list[str]
    license: str = ""
    notes: list[str] = field(default_factory=list)  # informational, never change the bucket
    rating: float = 0.0
    revision: int = 0
    name: str = ""
    designer: str = ""
    size: int = 0
    tag: str = ""  # "converter-limit": REVIEW only because today's converter cannot handle it


# Designers whose kart ports have already turned out to be other games' vehicles: never READY on the automated gates.
UNVERIFIED_KART_PORTERS = ("crystaldaeevee",)


def final_type(addon: sync.OnlineAddon, rec: Optional[dict[str, Any]]) -> str:
    conv = (rec or {}).get("conv") or {}
    kind = conv.get("kind") or ""
    return kind if kind in TYPES else (addon.type if addon.type in TYPES else "track")


def metadata_fields(addon: sync.OnlineAddon) -> dict[str, str]:
    return {"id": addon.id, "name": addon.name, "designer": addon.designer, "description": addon.description}


def decide(addon: sync.OnlineAddon, rec: Optional[dict[str, Any]], blocklist: dict[str, Any]) -> Verdict:
    """Pure function of the feed entry + the facts a worker recorded (None = metadata only, nothing downloaded)."""
    v = Verdict(
        id=addon.id, type=final_type(addon, rec), bucket=READY, reasons=[], rating=addon.rating,
        revision=addon.revision, name=addon.name, designer=addon.designer, size=addon.size,
    )
    blocked: list[str] = []
    review: list[str] = []

    hard, soft = keyword_hits(metadata_fields(addon), blocklist)
    blocked += hard
    review += soft
    if blocked and rec is None:  # metadata alone is decisive: never downloaded
        v.bucket, v.reasons = BLOCKED, blocked
        return v
    if rec is None:
        v.bucket, v.reasons = REVIEW, ["not audited yet (no archive facts recorded)"]
        return v

    dl = rec.get("download") or {}
    if not dl.get("ok"):
        v.bucket = REVIEW
        v.reasons = [f"archive could not be downloaded: {dl.get('error', 'unknown error')}"] + blocked + review
        return v

    # archive text: license, title fields, readme-style files, file names
    arch_fields = {
        "license text": rec.get("license_text", ""),
        "readme text": rec.get("extra_text", ""),
        "track/kart.xml name": " ".join(filter(None, [rec.get("xml_name", ""), rec.get("xml_designer", "")])),
        "file names": " ".join(rec.get("names", [])),
    }
    ahard, asoft = keyword_hits(arch_fields, {"keywords": blocklist.get("keywords", [])})
    blocked += ahard
    review += asoft

    designers = fold(f"{addon.designer} {rec.get('xml_designer', '')}")
    if v.type == "kart" and any(p in designers for p in UNVERIFIED_KART_PORTERS):
        review.append("unverified CrystalDaEevee kart port: confirm the model is original work, not a ripped vehicle")

    lic = classify_license(rec.get("license_text", ""))
    if not rec.get("license_text", "").strip() and addon.license:
        lic = classify_license(addon.license)  # the feed's own field, when the archive has no License.txt
    v.license = lic.label
    if lic.state == "restricted":
        blocked.append("license: " + ", ".join(lic.problems))
    elif lic.state in ("unclear", "missing"):
        review.append(f"license {lic.state}: " + "; ".join(lic.problems))
    elif not addon.status & sync.AS_DFSG:
        # older approvals predate the flag; the License.txt itself was read and is clearly open
        v.notes.append("upstream DFSG flag not set (License.txt reads as open)")

    logoish, info = texture_hints(rec.get("names", []))
    if logoish:
        review.append("texture file names suggest a logo/sign/ad: " + ", ".join(logoish[:6]))
    if info:
        v.notes.append("inspect first (names suggest printed text): " + ", ".join(info[:6]))

    conv = rec.get("conv") or {}
    if not conv.get("ran"):
        review.append("dry-run conversion not run")
    elif not conv.get("ok"):
        err = "conversion failed: " + str(conv.get("error", "")).strip()[:300]
        if BROKEN_CONVERSION_RE.search(err):
            blocked.append(err)
        else:
            review.append("converter limit: " + err[len("conversion failed: "):])
            v.tag = CONVERTER_LIMIT
    else:
        v.notes += [w[:200] for w in conv.get("warnings", []) if w.startswith((sync.XML_REPAIR_WARNING, sync.PROP_OMITTED_WARNING))]
        bad = [
            w for w in conv.get("warnings", [])
            if not w.startswith(BENIGN_WARNING_PREFIXES) and not BENIGN_WARNING_RE.match(w)
        ]
        for w in bad[:4]:
            review.append("conversion warning: " + w[:200])
        if len(bad) > 4:
            review.append(f"... and {len(bad) - 4} more conversion warning(s)")
        if conv.get("script_free") is False:
            blocked.append("emitted Model contains a script class")
    v.reasons = blocked or review
    v.bucket = BLOCKED if blocked else (REVIEW if review else READY)
    if v.bucket != REVIEW or any(not r.startswith("converter limit:") for r in review):
        v.tag = ""  # also has a content reason: a person has to look regardless
    if v.bucket == BLOCKED and review:
        v.notes += ["also: " + r for r in review[:3]]
    return v


# ----------------------------------------------------------------------------- archive facts (child process)


def _read_member(zf: zipfile.ZipFile, info: zipfile.ZipInfo, cap: int) -> str:
    with zf.open(info) as fh:
        return fh.read(cap).decode("utf-8", errors="replace")


def archive_facts(zip_path: Path) -> dict[str, Any]:
    """License text, title fields and file names straight from the zip: nothing is extracted or executed."""
    facts: dict[str, Any] = {"license_text": "", "license_file": "", "extra_text": "", "names": [], "xml_name": "", "xml_designer": ""}
    with zipfile.ZipFile(zip_path) as zf:
        infos = [i for i in zf.infolist() if not i.is_dir()]
        facts["names"] = [i.filename for i in infos][:NAME_LIST_CAP]
        by_depth = sorted(infos, key=lambda i: (i.filename.count("/"), len(i.filename)))
        for info in by_depth:
            base = info.filename.rsplit("/", 1)[-1].lower()
            if info.filename.count("/") <= 2 and re.fullmatch(r"licen[sc]es?(\.txt|\.md)?", base) and not facts["license_file"]:
                facts["license_file"] = info.filename
                facts["license_text"] = _read_member(zf, info, LICENSE_TEXT_CAP)
        extra: list[str] = []
        for info in by_depth:
            base = info.filename.rsplit("/", 1)[-1].lower()
            if info.filename.count("/") <= 2 and info.filename != facts["license_file"] and base.endswith((".txt", ".md")):
                extra.append(_read_member(zf, info, EXTRA_TEXT_CAP))
                if sum(map(len, extra)) >= EXTRA_TEXT_CAP:
                    break
        facts["extra_text"] = "\n".join(extra)[:EXTRA_TEXT_CAP]
        for info in by_depth:
            base = info.filename.rsplit("/", 1)[-1].lower()
            if info.filename.count("/") <= 2 and base in ("track.xml", "kart.xml") and info.file_size < 4 * 1024 * 1024:
                try:
                    root = ET.fromstring(sync.repair_xml(zf.read(info))[0])
                except ET.ParseError:
                    continue
                facts["xml_name"] = root.get("name", "")
                facts["xml_designer"] = root.get("designer", root.get("groups", ""))
                break
    return facts


def audit_archive(addon: sync.OnlineAddon, repo: Path, work: Path, convert: bool, keep_zip: bool) -> dict[str, Any]:
    rec: dict[str, Any] = {
        "id": addon.id, "revision": addon.revision, "audit_version": AUDIT_VERSION, "download": {"ok": False},
        "conv": {"ran": False},
    }
    if not addon.file.startswith(DOWNLOAD_PREFIX):
        rec["download"]["error"] = "archive URL is not on the official download host"
        return rec
    zip_path = work / f"{re.sub(r'[^A-Za-z0-9_.-]', '_', addon.id)}.zip"
    last = ""
    for attempt in range(3):
        try:
            data = sync.fetch_url(addon.file, timeout=120.0)
            zip_path.write_bytes(data)
            rec["download"] = {"ok": True, "bytes": len(data)}
            break
        except Exception as exc:  # noqa: BLE001 - a failed download is a report line
            last = f"{type(exc).__name__}: {exc}"
            time.sleep(2 * (attempt + 1))
    else:
        rec["download"] = {"ok": False, "error": last[:200]}
        return rec
    try:
        rec.update(archive_facts(zip_path))
    except (zipfile.BadZipFile, OSError, ValueError) as exc:
        rec["download"] = {"ok": False, "error": f"unreadable archive: {type(exc).__name__}: {exc}"[:200]}
        return rec
    if convert:
        probe = sync.OnlineAddon(**{**asdict(addon), "license": classify_license(rec["license_text"]).label or addon.license})
        conv_dir = work / "conv"
        conv_dir.mkdir(parents=True, exist_ok=True)
        res = sync.convert_addon_zip(zip_path, probe, conv_dir, repo)
        info: dict[str, Any] = {"ran": True, "ok": res.ok, "kind": res.kind, "error": res.error, "warnings": res.warnings[:20]}
        if res.ok:
            try:
                text = sync.emit_addon_rbxmx(res, probe)
                sync.assert_zero_script(text)
                info["rbxmx_bytes"] = len(text.encode("utf-8"))
                info["script_free"] = True
            except ValueError as exc:
                info["script_free"] = False
                info["error"] = str(exc)
        rec["conv"] = info
    if not keep_zip:
        zip_path.unlink(missing_ok=True)
    return rec


def run_worker(job_file: Path) -> int:
    job = json.loads(job_file.read_text(encoding="utf-8"))
    addon = sync.OnlineAddon(**job["addon"])
    repo = Path(job["repo"])
    work = Path(job["work"])
    work.mkdir(parents=True, exist_ok=True)
    try:
        rec = audit_archive(addon, repo, work, job["convert"], job["keep_zip"])
    except Exception as exc:  # noqa: BLE001 - never lose the record
        rec = {"id": addon.id, "revision": addon.revision, "audit_version": AUDIT_VERSION,
               "download": {"ok": False, "error": f"worker crashed: {type(exc).__name__}: {exc}"[:200]}, "conv": {"ran": False}}
    finally:
        shutil.rmtree(work, ignore_errors=True)
    Path(job["out"]).write_text(json.dumps(rec, ensure_ascii=False), encoding="utf-8")
    return 0


# ----------------------------------------------------------------------------- scheduler / cache


def cache_path(repo: Path, addon_id: str) -> Path:
    return repo / AUDIT_DIR_REL / "cache" / (re.sub(r"[^A-Za-z0-9_.-]", "_", addon_id) + ".json")


def load_cached(repo: Path, addon: sync.OnlineAddon) -> Optional[dict[str, Any]]:
    p = cache_path(repo, addon.id)
    if not p.is_file():
        return None
    try:
        rec = json.loads(p.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if rec.get("revision") != addon.revision or rec.get("audit_version") != AUDIT_VERSION:
        return None
    return rec


def run_pool(jobs: list[sync.OnlineAddon], repo: Path, workers: int, timeout: float, convert: bool, keep_zip: bool) -> None:
    """Up to `workers` child processes at once; one that exceeds `timeout` is killed and recorded as such."""
    root = repo / AUDIT_DIR_REL
    (root / "cache").mkdir(parents=True, exist_ok=True)
    (root / "jobs").mkdir(parents=True, exist_ok=True)
    pending = list(jobs)
    running: dict[str, tuple[subprocess.Popen[bytes], float, sync.OnlineAddon]] = {}
    done = 0
    total = len(jobs)
    script = str(Path(__file__).resolve())
    while pending or running:
        while pending and len(running) < workers:
            addon = pending.pop(0)
            safe = re.sub(r"[^A-Za-z0-9_.-]", "_", addon.id)
            job_file = root / "jobs" / f"{safe}.json"
            job_file.write_text(json.dumps({
                "addon": asdict(addon), "repo": str(repo), "work": str(root / "work" / safe),
                "out": str(cache_path(repo, addon.id)), "convert": convert, "keep_zip": keep_zip,
            }), encoding="utf-8")
            cache_path(repo, addon.id).unlink(missing_ok=True)
            proc = subprocess.Popen([sys.executable, "-I", script, "--worker", str(job_file)], cwd=str(repo),
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            running[addon.id] = (proc, time.time(), addon)
        for aid, (proc, t0, addon) in list(running.items()):
            timed_out = proc.poll() is None and time.time() - t0 > timeout
            if proc.poll() is None and not timed_out:
                continue
            if timed_out:
                proc.kill()
                proc.wait()
            del running[aid]
            done += 1
            out = cache_path(repo, aid)
            if not out.is_file():  # killed or crashed hard: record why
                reason = f"audit timed out after {int(timeout)} s" if timed_out else f"worker exited with code {proc.returncode}"
                out.write_text(json.dumps({
                    "id": aid, "revision": addon.revision, "audit_version": AUDIT_VERSION,
                    "download": {"ok": True}, "conv": {"ran": True, "ok": False, "error": reason, "warnings": []},
                    "license_text": "", "names": [],
                }), encoding="utf-8")
            shutil.rmtree(root / "work" / re.sub(r"[^A-Za-z0-9_.-]", "_", aid), ignore_errors=True)
            print(f"[addon_audit] {done}/{total} {aid} ({int(time.time() - t0)} s)", flush=True)
        time.sleep(0.4)


# ----------------------------------------------------------------------------- DataStore budget


def catalog_budget(addons: list[sync.OnlineAddon]) -> dict[str, Any]:
    """Serialized size of OpenKart_AddonCatalog_v1/catalog entries, measured through the real build_catalog +
    datastore_payload path with real names/designers/descriptions and 15-digit asset ids."""
    def entry_bytes(a: sync.OnlineAddon) -> int:
        ledger = {"addons": [{
            "addonId": a.roblox_id, "upstreamId": a.id, "type": a.type if a.type in TYPES else "track",
            "revision": a.revision, "modelAssetId": "123456789012345", "iconAssetId": "123456789012345",
            "status": "published",
            "meta": {"name": a.name, "designer": a.designer, "license": "CC-BY-SA-3.0", "description": a.description[:160]},
        }]}
        cat = sync.build_catalog(ledger)
        return len(json.dumps(cat["addons"][0], separators=(",", ":"), ensure_ascii=False).encode("utf-8")) + 1

    sizes = sorted(entry_bytes(a) for a in addons)
    overhead = len(json.dumps(sync.datastore_payload({"version": sync.SCHEMA, "updatedAt": "2026-01-01T00:00:00Z", "addons": []}),
                              separators=(",", ":")).encode("utf-8"))
    avg = statistics.fmean(sizes) if sizes else 0.0
    worst_entry = 3 * 160 + 120  # 160-char description + long name/designer, every char escaped as \uXXXX is 6 bytes: bound
    return {
        "entries_measured": len(sizes), "avg_bytes": round(avg, 1), "p95_bytes": sizes[int(0.95 * (len(sizes) - 1))] if sizes else 0,
        "max_bytes": sizes[-1] if sizes else 0, "total_bytes_if_all": int(sum(sizes) + overhead), "overhead_bytes": overhead,
        "fit_at_avg": int((DATASTORE_LIMIT_CHARS - overhead) // avg) if avg else 0,
        "fit_at_max": int((DATASTORE_LIMIT_CHARS - overhead) // sizes[-1]) if sizes else 0,
        "pessimistic_entry_bytes": worst_entry,
    }


# ----------------------------------------------------------------------------- report


def pool_for_audit(addons: list[sync.OnlineAddon], ledger: dict[str, Any], allowlist: dict[str, Any]) -> tuple[list[sync.OnlineAddon], dict[str, int]]:
    """Approved, current, final-release add-ons that are neither allowlisted nor already published."""
    allowed = allowlist.get("addons", {})
    published = {e.get("addonId") for e in ledger.get("addons", [])}
    skipped = {"unapproved": 0, "allowlisted": 0, "published": 0}
    out: list[sync.OnlineAddon] = []
    for a in addons:
        if sync.status_rejection(a):
            skipped["unapproved"] += 1
        elif a.id in allowed or a.roblox_id in allowed:
            skipped["allowlisted"] += 1
        elif a.roblox_id in published:
            skipped["published"] += 1
        else:
            out.append(a)
    return out, skipped


def md_cell(text: Any) -> str:
    return re.sub(r"\s+", " ", str(text)).replace("|", "/").strip()


def group_reasons(verdicts: list[Verdict], bucket: str) -> list[tuple[str, list[str]]]:
    """Reason -> ids, most common first. The first reason of each add-on is its headline."""
    groups: dict[str, list[str]] = {}
    for v in verdicts:
        if v.bucket != bucket or not v.reasons:
            continue
        head = re.sub(r"'[^']*'", "'..'", v.reasons[0]) if bucket != READY else v.reasons[0]
        head = re.sub(r"\s+in (id|name|designer|description|license text|readme text|file names|track/kart\.xml name)$", r" in \1", head)
        head = re.sub(r"(conversion failed: [^:]*:[^:]*).*", r"\1", head)[:140]
        groups.setdefault(head, []).append(v.id)
    return sorted(groups.items(), key=lambda kv: -len(kv[1]))


def build_report(
    verdicts: list[Verdict], skipped: dict[str, int], source: str, feed_total: int, budget: dict[str, Any],
    converted: int, top_n: int = 25,
) -> str:
    counts = {t: {READY: 0, REVIEW: 0, BLOCKED: 0, CONVERTER_LIMIT: 0} for t in TYPES}
    for v in verdicts:
        counts[v.type][v.bucket] += 1
        if v.tag == CONVERTER_LIMIT:
            counts[v.type][CONVERTER_LIMIT] += 1
    ready = sorted((v for v in verdicts if v.bucket == READY), key=lambda v: (-v.rating, v.name.lower()))
    L: list[str] = [
        "# Add-on audit report",
        "",
        "Generated by `tools/stk2rbx/addon_audit.py`. Nothing in `assets/addons_allowlist.json` was changed.",
        "",
        f"- Generated: {datetime.now(timezone.utc).strftime('%Y-%m-%d')} from the **{source}** feed ({feed_total} entries, every revision)",
        f"- Audited: **{len(verdicts)}** approved, current, final-release add-ons not already allowlisted or published "
        f"(skipped: {skipped['unapproved']} unapproved/superseded/hidden, {skipped['allowlisted']} allowlisted, {skipped['published']} published)",
        f"- Dry-run converted: {converted}. Add-ons blocked on metadata alone were not downloaded; they count under their feed type.",
        "",
        "**Ready is an automated verdict, not ToS verification.** AGENTS.md still requires a person to look at every texture "
        "(track banners, signs, posters, UI icons) before an id is added to the allowlist with `tos_verified: true`. "
        "Texture file names that suggest printed text are listed under *inspect first*. The IP screen is a word list "
        "(franchises, characters, vehicle marques, brands, adult/profanity terms) matched against ids, names, designers, "
        "descriptions, License.txt, read-me files and archive file names: a character or brand that is not on the list "
        "passes it, and it cannot see pixels. Read the **Name** column of every Ready row before approving a wave.",
        "",
        "## Results by type",
        "",
        "| Type | Ready | Needs review | (of which converter limit only) | Blocked | Total |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    tot = {READY: 0, REVIEW: 0, BLOCKED: 0, CONVERTER_LIMIT: 0}
    for t in TYPES:
        c = counts[t]
        for k in tot:
            tot[k] += c[k]
        L.append(f"| {t} | {c[READY]} | {c[REVIEW]} | {c[CONVERTER_LIMIT]} | {c[BLOCKED]} | {c[READY] + c[REVIEW] + c[BLOCKED]} |")
    L.append(f"| **all** | **{tot[READY]}** | **{tot[REVIEW]}** | **{tot[CONVERTER_LIMIT]}** | **{tot[BLOCKED]}** | **{tot[READY] + tot[REVIEW] + tot[BLOCKED]}** |")
    L += [
        "",
        f"## Top {top_n} highest-rated Ready candidates",
        "",
        "| # | Id | Type | Name | Designer | License | Rating | Rev | Size |",
        "| ---: | --- | --- | --- | --- | --- | ---: | ---: | ---: |",
    ]
    for i, v in enumerate(ready[:top_n], 1):
        L.append(f"| {i} | `{v.id}` | {v.type} | {md_cell(v.name)} | {md_cell(v.designer)} | {v.license} | {v.rating:.2f} | {v.revision} | {v.size / 1e6:.1f} MB |")
    L += ["", "## DataStore and in-game browser scaling", ""]
    L += [
        f"- Serialized `OpenKart_AddonCatalog_v1/catalog` entry (real names, designers, 160-char descriptions, compact JSON): "
        f"avg **{budget['avg_bytes']:.0f} B**, p95 {budget['p95_bytes']} B, max {budget['max_bytes']} B over {budget['entries_measured']} entries.",
        f"- All {budget['entries_measured']} audited add-ons together: **{budget['total_bytes_if_all'] / 1024:.0f} KiB** of the 4 MiB "
        f"({100 * budget['total_bytes_if_all'] / DATASTORE_LIMIT_CHARS:.0f}%). Headroom: ~{budget['fit_at_avg']:,} entries at the average, "
        f"~{budget['fit_at_max']:,} if every entry were as large as the largest measured.",
        "- The 4 MiB cap is not the constraint. What grows with the catalog is the one `catalog` value `AddonService` reads every 10 minutes and "
        "re-sends to each client on every catalog request, and the client building one card (several Instances) per add-on at once.",
        "- The Add-Ons browser (`src/client/menu/AddonsPanel.lua`) has type tabs (Tracks / Arenas / Soccer / Karts / Installed) and a text search box, "
        "but **no pagination, no sort control and no virtualization**: `render()` creates every matching card on each keystroke. "
        "Fine for tens of add-ons; at several hundred per tab it needs paging or a recycled list. Not changed here.",
        "",
    ]
    for bucket, title in ((READY, "Ready to allowlist"), (REVIEW, "Needs manual review"), (BLOCKED, "Blocked / rejected")):
        rows = sorted((v for v in verdicts if v.bucket == bucket), key=lambda v: (v.type, -v.rating, v.name.lower()))
        L += [f"## {title} ({len(rows)})", ""]
        if bucket == READY:
            L += ["| Id | Type | Name | License | Rating | Notes |", "| --- | --- | --- | --- | ---: | --- |"]
            for v in rows:
                L.append(f"| `{v.id}` | {v.type} | {md_cell(v.name)} | {v.license} | {v.rating:.2f} | {md_cell('; '.join(v.notes))} |")
            L.append("")
            continue
        L += ["Grouped by the first reason; ids per reason.", ""]
        parts = [(verdicts, "")]
        if bucket == REVIEW:
            content = [v for v in verdicts if v.tag != CONVERTER_LIMIT]
            limited = [v for v in verdicts if v.tag == CONVERTER_LIMIT]
            parts = [(content, "Content or license questions a person must answer"),
                     (limited, "Converter limits only (the content is not known to be broken; re-audit after converter work)")]
        for group, heading in parts:
            if heading:
                L += [f"### {heading} ({len(group)})", ""]
            for head, ids in group_reasons(group, bucket):
                L.append(f"- **{md_cell(head)}** ({len(ids)}): " + ", ".join(f"`{i}`" for i in sorted(ids)))
            L.append("")
    return "\n".join(L).rstrip() + "\n"


def build_json(verdicts: list[Verdict], skipped: dict[str, int], source: str, budget: dict[str, Any]) -> dict[str, Any]:
    return {
        "auditVersion": AUDIT_VERSION, "generatedAt": sync.now_iso(), "feed": source, "skipped": skipped, "datastoreBudget": budget,
        "addons": [asdict(v) for v in sorted(verdicts, key=lambda v: (v.bucket, v.type, v.id))],
        # what assets/addons_allowlist.json entries WOULD look like once a person has inspected the textures; never applied
        "proposedAllowlist": {
            v.id: {"tos_verified": False, "license": v.license, "auto_update": True}
            for v in verdicts if v.bucket == READY and v.license
        },
    }


# ----------------------------------------------------------------------------- main


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--worker", help=argparse.SUPPRESS)
    p.add_argument("--repo-root", default=str(REPO_ROOT))
    p.add_argument("--xml-file", help="read the feed from disk instead of the network")
    p.add_argument("--workers", type=int, default=6)
    p.add_argument("--timeout", type=float, default=900.0, help="seconds one add-on may take before it is killed")
    p.add_argument("--only", help="comma-separated upstream ids")
    p.add_argument("--types", help="comma-separated feed types (track,kart,arena)")
    p.add_argument("--limit", type=int, default=0, help="audit at most N add-ons (highest rated first)")
    p.add_argument("--refresh", action="store_true", help="ignore cached records")
    p.add_argument("--no-convert", action="store_true", help="read License.txt/file names only; Ready is then impossible")
    p.add_argument("--keep-zips", action="store_true")
    p.add_argument("--report-only", action="store_true", help="rebuild report + JSON from cached records, no network")
    p.add_argument("--report", default=str(REPORT_REL))
    p.add_argument("--json", default=str(JSON_REL))
    return p


def main(argv: Optional[list[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    if args.worker:
        return run_worker(Path(args.worker))
    repo = Path(args.repo_root).resolve()
    assets = repo / "assets"
    blocklist = sync.load_json(assets / "addons_blocklist.json", {"keywords": sync.DEFAULT_BLOCK_KEYWORDS, "blocked_ids": []})
    allowlist = sync.load_json(assets / "addons_allowlist.json", {"addons": {}})
    ledger = sync.load_json(assets / "addons_ledger.json", {"addons": []})
    if not (repo.parent / "stk-assets").is_dir() and not args.report_only and not args.no_convert:
        print("[addon_audit] ../stk-assets (library + textures) is required: without it every track would carry a warning", file=sys.stderr)
        return 2
    ns = argparse.Namespace(xml_file=args.xml_file, repo_root=str(repo))
    addons, source = sync.load_catalog_source(ns)
    pool, skipped = pool_for_audit(addons, ledger, allowlist)
    if args.only:
        want = {s.strip() for s in args.only.split(",") if s.strip()}
        pool = [a for a in pool if a.id in want]
    if args.types:
        types = {s.strip() for s in args.types.split(",")}
        pool = [a for a in pool if a.type in types]
    pool.sort(key=lambda a: (-a.rating, a.id))
    if args.limit > 0:
        pool = pool[: args.limit]

    # metadata-only decisions first: a hard IP hit is final and never downloaded
    verdicts: dict[str, Verdict] = {}
    todo: list[sync.OnlineAddon] = []
    records: dict[str, Optional[dict[str, Any]]] = {}
    for a in pool:
        pre = decide(a, None, blocklist)
        if pre.bucket == BLOCKED:
            verdicts[a.id] = pre
            continue
        rec = None if args.refresh else load_cached(repo, a)
        records[a.id] = rec
        if rec is None and not args.report_only:
            todo.append(a)
    print(f"[addon_audit] source={source} pool={len(pool)} metadata-blocked={len(verdicts)} to-audit={len(todo)} "
          f"cached={sum(1 for r in records.values() if r)}", flush=True)
    if todo:
        run_pool(todo, repo, max(1, args.workers), args.timeout, not args.no_convert, args.keep_zips)
    converted = 0
    for a in pool:
        if a.id in verdicts:
            continue
        rec = load_cached(repo, a)
        if rec and (rec.get("conv") or {}).get("ran"):
            converted += 1
        verdicts[a.id] = decide(a, rec, blocklist)
    ordered = [verdicts[a.id] for a in pool]
    budget = catalog_budget(pool)
    report = build_report(ordered, skipped, source, len(addons), budget, converted)
    out = repo / args.report
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(report, encoding="utf-8", newline="\n")
    jpath = repo / args.json
    sync.write_json(jpath, build_json(ordered, skipped, source, budget))
    by = {b: sum(1 for v in ordered if v.bucket == b) for b in (READY, REVIEW, BLOCKED)}
    print(f"[addon_audit] ready={by[READY]} review={by[REVIEW]} blocked={by[BLOCKED]} -> {out.relative_to(repo)}, {jpath.relative_to(repo)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
