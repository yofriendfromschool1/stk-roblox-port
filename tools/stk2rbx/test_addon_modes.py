# SPDX-License-Identifier: GPL-3.0-or-later
"""Arena modes of add-on maps: which of Battle / Capture the Flag / Soccer a map hosts, and that the catalog says so.

STK reads three independent track.xml flags (track.cpp:L572-L574) and filters each mode's list by its own one
(server_lobby.cpp:L314-L358).
"""

from __future__ import annotations

import argparse
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx.arena_emit_data import build_arena_data
from tools.stk2rbx.test_addon_sync import BLOCKLIST, make_sample_conversion

REPO = Path(__file__).resolve().parents[2]


def _entry(addon_id: str, kind: str, modes: list[str] | None = None) -> dict:
    e = {
        "addonId": addon_id,
        "type": kind,
        "revision": 1,
        "modelAssetId": "7",
        "status": "published",
        "meta": {"name": addon_id},
    }
    if modes is not None:
        e["modes"] = modes
    return e


class ArenaModes(unittest.TestCase):
    def test_each_track_xml_flag_opens_its_own_mode(self) -> None:
        self.assertEqual(a.arena_modes("soccer", True, True, True), ["battle", "ctf", "soccer"])  # bizarre-darkness
        self.assertEqual(a.arena_modes("soccer", False, True, True), ["ctf", "soccer"])  # babyfball
        self.assertEqual(a.arena_modes("soccer", False, False, True), ["soccer"])
        self.assertEqual(a.arena_modes("arena", True, True, False), ["battle", "ctf"])
        self.assertEqual(a.arena_modes("arena", True, False, False), ["battle"])
        # a feed <arena> whose track.xml sets no flag is still converted as a battle arena
        self.assertEqual(a.arena_modes("arena", False, False, False), ["battle"])

    def test_racing_tracks_and_karts_never_get_an_arena_mode(self) -> None:
        for kind in ("track", "kart"):
            self.assertEqual(a.arena_modes(kind, True, True, True), [])


class CatalogModes(unittest.TestCase):
    def test_catalog_and_fallback_carry_modes_only_where_the_ledger_has_them(self) -> None:
        ledger = {
            "addons": [
                _entry("addon_both", "soccer", ["battle", "soccer"]),
                _entry("addon_old", "arena"),
                _entry("addon_race", "track"),
            ]
        }
        catalog = a.build_catalog(ledger)
        by_id = {e["id"]: e for e in catalog["addons"]}
        self.assertEqual(by_id["addon_both"]["modes"], ["battle", "soccer"])
        self.assertNotIn("modes", by_id["addon_old"])
        self.assertNotIn("modes", by_id["addon_race"])
        lua = a.emit_fallback_lua(catalog)
        self.assertEqual(lua.count("modes = "), 1)
        self.assertIn('modes = { "battle", "soccer" },', lua)

    def test_publishing_records_the_conversion_modes_in_the_ledger(self) -> None:
        result, addon = make_sample_conversion()
        result.kind = "soccer"
        result.modes = ["battle", "soccer"]
        cls = a.classify([addon], {"addons": []}, {"addons": {"sand-run": {"tos_verified": True}}}, BLOCKLIST)
        args = argparse.Namespace(dry_run=False, push_datastore=False)
        env = {"ROBLOX_OPEN_CLOUD_API_KEY": "k", "ROBLOX_UNIVERSE_ID": "1"}
        result.warnings = [w for w in result.warnings if w != a.MISSING_STK_ASSETS_WARNING]
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, env), patch.object(
            a, "_upload_addon", return_value=("11", "22")
        ):
            repo = Path(tmp)
            (repo / "assets").mkdir()
            (repo / "assets" / "CREDITS.md").write_text("# Credits\n", encoding="utf-8")
            self.assertEqual(a.publish(args, repo, cls, {addon.roblox_id: result}, {"addons": []}), 0)
            ledger = json.loads((repo / "assets" / "addons_ledger.json").read_text(encoding="utf-8"))
            catalog = json.loads((repo / "assets" / "addons_catalog.json").read_text(encoding="utf-8"))
        self.assertEqual(ledger["addons"][0]["modes"], ["battle", "soccer"])
        self.assertEqual(catalog["addons"][0]["modes"], ["battle", "soccer"])

    def test_the_committed_catalog_lists_every_mode_of_the_published_arenas(self) -> None:
        catalog = json.loads((REPO / "assets" / "addons_catalog.json").read_text(encoding="utf-8"))
        by_id = {e["id"]: e for e in catalog["addons"]}
        for e in catalog["addons"]:
            if e["type"] in ("arena", "soccer"):
                self.assertTrue(e.get("modes"), e["id"])
                self.assertIn("battle" if e["type"] == "arena" else "soccer", e["modes"], e["id"])
            else:
                self.assertIn(e.get("modes"), (None, ["egghunt"]) if e["type"] == "track" else (None,), e["id"])
        self.assertEqual(by_id["addon_bizarre_darkness"]["modes"], ["battle", "ctf", "soccer"])
        self.assertEqual(by_id["addon_u"]["modes"], ["battle", "soccer"])
        self.assertEqual(by_id["addon_babyfball"]["modes"], ["ctf", "soccer"])
        self.assertEqual(by_id["addon_pipe_arena"]["modes"], ["battle", "ctf"])
        self.assertEqual(by_id["addon_box_of_sand"]["modes"], ["battle"])


class CtfWithoutFlagNodes(unittest.TestCase):
    def _build(self, track_attrs: str) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            track = Path(tmp) / "tracks" / "flagless"
            track.mkdir(parents=True)
            (track / "track.xml").write_text(f'<track name="Flagless" {track_attrs} version="7"/>', encoding="utf-8")
            (track / "scene.xml").write_text('<scene><start x="1" y="0" z="2" h="0"/></scene>', encoding="utf-8")
            return build_arena_data("flagless", Path(tmp))

    def test_a_missing_flag_node_stays_at_the_origin_as_in_stk(self) -> None:
        data = self._build('arena="Y" ctf="Y"')  # track.cpp:L187-L188: identity unless scene.xml names a position
        self.assertTrue(data["isCtf"])
        self.assertEqual(data["flags"], {c: {"pos": [0.0, 0.0, 0.0], "yawRad": 0.0} for c in ("red", "blue")})

    def test_an_arena_without_the_ctf_flag_gets_no_flags(self) -> None:
        data = self._build('arena="Y"')
        self.assertFalse(data["isCtf"])
        self.assertEqual(data["flags"], {})


if __name__ == "__main__":
    unittest.main()
