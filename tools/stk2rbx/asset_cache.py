# SPDX-License-Identifier: GPL-3.0-or-later
"""Content-hash ledger so identical bytes are uploaded to Roblox only once across all tracks.

The ledger (``assets/roblox_asset_hashes.json``) maps ``sha256(file bytes)`` + asset type to the
Open Cloud asset id and, once resolved in Studio, the id a MeshPart / SurfaceAppearance uses
(``rbxassetid://<MeshId or ImageId>``). STK textures and ``library/`` props shared between tracks
therefore cost one upload and one Studio resolution.
"""

from __future__ import annotations

import hashlib
import json
import threading
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Optional

LEDGER_PATH = Path("assets/roblox_asset_hashes.json")
ASSET_TYPES = ("Model", "Decal", "Audio")


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


@dataclass
class CacheStats:
    hits: int = 0
    misses: int = 0
    uploaded: list[str] = field(default_factory=list)
    reused: list[str] = field(default_factory=list)


class AssetCache:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.doc: dict[str, Any] = {"version": 1, "assets": {}}
        if path.is_file():
            self.doc = json.loads(path.read_text(encoding="utf-8"))
        self.stats = CacheStats()
        self._lock = threading.RLock()

    def _entry(self, sha: str, asset_type: str) -> Optional[dict[str, Any]]:
        return self.doc["assets"].get(sha, {}).get(asset_type)

    def lookup_key(self, path: Path) -> str:
        return sha256_file(path)

    def lookup(self, path: Path, asset_type: str) -> Optional[dict[str, Any]]:
        return self._entry(sha256_file(path), asset_type)

    def record(
        self,
        path: Path,
        asset_type: str,
        asset_id: str = "",
        resolved_id: str = "",
        used_by: str = "",
        extra: Optional[dict[str, Any]] = None,
    ) -> dict[str, Any]:
        sha = sha256_file(path)
        entry = self.doc["assets"].setdefault(sha, {}).setdefault(asset_type, {})
        if asset_id:
            entry["assetId"] = asset_id
        if resolved_id:
            entry["resolvedId"] = resolved_id
        if extra:
            entry.update(extra)
        entry.setdefault("firstUsedBy", used_by)
        return entry

    def save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        text = json.dumps(self.doc, indent=1, sort_keys=True) + "\n"
        tmp = self.path.with_suffix(".json.tmp")
        tmp.write_text(text, encoding="utf-8", newline="\n")
        tmp.replace(self.path)

    def cached_upload(
        self,
        path: Path,
        asset_type: str,
        upload: Callable[[Path], str],
        used_by: str,
        dry_run: bool = False,
    ) -> tuple[str, bool]:
        """Return ``(asset id, was_cached)``; uploads (and records) only on a ledger miss."""
        with self._lock:
            entry = self.lookup(path, asset_type)
            if entry and (entry.get("assetId") or entry.get("resolvedId")):
                # A resolved id alone is enough: the Decal / Model upload id is only needed to resolve it.
                self.stats.hits += 1
                self.stats.reused.append(f"{used_by}:{path.name}")
                return str(entry.get("assetId", "")), True
            self.stats.misses += 1
            if dry_run:
                return "", False
        asset_id = upload(path)  # network call outside the lock so uploads can overlap
        with self._lock:
            self.record(path, asset_type, asset_id=asset_id, used_by=used_by)
            self.stats.uploaded.append(f"{used_by}:{path.name}")
            self.save()
        return asset_id, False
