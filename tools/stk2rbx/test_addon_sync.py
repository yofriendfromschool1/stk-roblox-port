# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline tests for tools/stk2rbx/addon_sync.py (no network, no Open Cloud)."""

from __future__ import annotations

import json
import re
import struct
import tempfile
import unittest
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from typing import Optional

from tools.stk2rbx import addon_sync as a

REPO = Path(__file__).resolve().parents[2]

FIXTURE_XML = """<?xml version="1.0"?>
<assets version="1" mtime="1" frequency="0">
  <track id="sand-run" name="Sand Run" file="https://example.invalid/a.zip" designer="Ada" revision="3"
         format="7" status="321" license="CC-BY-SA 4.0" description="Dunes" size="100"/>
  <track id="sand-run" name="Sand Run" file="https://example.invalid/old.zip" designer="Ada" revision="2"
         format="7" status="1" license="CC-BY-SA 4.0" size="90"/>
  <track id="mario-circuit" name="Mario Circuit" file="https://example.invalid/m.zip" designer="Fan" revision="1"
         format="7" status="257" license="CC0" size="10"/>
  <track id="pit" name="The Pit" arena="1" file="https://example.invalid/p.zip" designer="Bo" revision="1"
         format="7" status="257" license="CC0" size="10"/>
  <track id="beta-track" name="Beta" file="https://example.invalid/b.zip" revision="1" status="261" license="CC0"/>
  <track id="hidden" name="Hidden" file="https://example.invalid/h.zip" revision="1" status="273" license="CC0"/>
  <track id="nolicense" name="No License" file="https://example.invalid/n.zip" revision="1" status="257"/>
  <kart id="zoomer" name="Zoomer" file="https://example.invalid/k.zip" designer="Kay" revision="1"
        format="3" status="257" license="CC-BY-SA 3.0" icon="https://example.invalid/i.png"/>
  <kart id="blocked_by_id" name="Plain Kart" file="https://example.invalid/x.zip" revision="1" status="257" license="CC0"/>
</assets>
"""

BLOCKLIST = {"keywords": a.DEFAULT_BLOCK_KEYWORDS, "blocked_ids": ["blocked_by_id"]}


def parsed() -> list[a.OnlineAddon]:
    return a.parse_online_assets_xml(FIXTURE_XML)


def by_id(items: list[a.Classified]) -> dict[str, a.Classified]:
    return {c.addon.id: c for c in items}


def mock_creator():
    import os
    from unittest import mock

    return mock.patch.dict(os.environ, {"ROBLOX_CREATOR_ID": "1"})


class ParsingAndFiltering(unittest.TestCase):
    def test_parses_tracks_arenas_karts_and_keeps_highest_revision(self) -> None:
        addons = parsed()
        ids = {x.id: x for x in addons}
        self.assertEqual(ids["sand-run"].revision, 3, "the superseded revision is dropped")
        self.assertEqual(ids["pit"].type, "arena", "arena=1 on a <track> makes it an arena (addon.cpp:L56-L61)")
        self.assertEqual(ids["zoomer"].type, "kart")
        self.assertEqual(ids["sand-run"].roblox_id, "addon_sand_run")
        self.assertEqual(sum(1 for x in addons if x.id == "sand-run"), 1)

    def test_status_bitmask(self) -> None:
        ids = {x.id: x for x in parsed()}
        self.assertIsNone(a.status_rejection(ids["sand-run"]))  # 321 = approved | dfsg | latest
        self.assertEqual(a.status_rejection(ids["beta-track"]), "alpha/beta/RC upstream")
        self.assertEqual(a.status_rejection(ids["hidden"]), "invisible upstream")
        unapproved = a.OnlineAddon("x", "track", "x", "", 1, 7, "f", "", a.AS_LATEST, "CC0", "", 0)
        self.assertEqual(a.status_rejection(unapproved), "not approved upstream")
        stale = a.OnlineAddon("x", "track", "x", "", 1, 7, "f", "", a.AS_APPROVED, "CC0", "", 0)
        self.assertEqual(a.status_rejection(stale), "superseded revision upstream")

    def test_ip_blocklist_and_explicit_ids(self) -> None:
        got = by_id(a.classify(parsed(), {"addons": []}, {"addons": {}}, BLOCKLIST))
        self.assertEqual(got["mario-circuit"].state, "blocked")
        self.assertIn("mario", got["mario-circuit"].reason)
        self.assertEqual(got["blocked_by_id"].state, "blocked")
        self.assertEqual(got["blocked_by_id"].reason, "explicitly blocked id")
        self.assertEqual(got["sand-run"].state, "new")
        self.assertEqual(got["beta-track"].state, "unapproved")

    def test_keyword_match_is_whole_word(self) -> None:
        addon = a.OnlineAddon("segal-bay", "track", "Segal Bay", "", 1, 7, "f", "", 257, "CC0", "", 0)
        self.assertIsNone(a.block_reason(addon, BLOCKLIST), "'sega' must not match inside 'Segal'")
        addon2 = a.OnlineAddon("x", "track", "Sonic Speedway", "", 1, 7, "f", "", 257, "CC0", "", 0)
        self.assertIsNotNone(a.block_reason(addon2, BLOCKLIST))

    def test_allowlist_gate(self) -> None:
        allow = {"addons": {"sand-run": {"tos_verified": True}, "nolicense": {"tos_verified": True}, "pit": {"tos_verified": False}}}
        got = by_id(a.classify(parsed(), {"addons": []}, allow, BLOCKLIST))
        self.assertTrue(got["sand-run"].publishable)
        self.assertFalse(got["pit"].publishable, "tos_verified must be true")
        self.assertFalse(got["zoomer"].publishable, "not on the allowlist")
        self.assertFalse(got["nolicense"].publishable, "empty upstream license needs a reviewed license on the allowlist")
        allow["addons"]["nolicense"]["license"] = "CC0"
        got = by_id(a.classify(parsed(), {"addons": []}, allow, BLOCKLIST))
        self.assertTrue(got["nolicense"].publishable)


class WeeklyDiff(unittest.TestCase):
    def test_new_bump_and_up_to_date(self) -> None:
        ledger = {
            "addons": [
                {"addonId": "addon_sand_run", "revision": 2},
                {"addonId": "addon_zoomer", "revision": 1},
            ]
        }
        allow = {"addons": {"sand-run": {"tos_verified": True}, "zoomer": {"tos_verified": True}, "pit": {"tos_verified": True}}}
        got = by_id(a.classify(parsed(), ledger, allow, BLOCKLIST))
        self.assertEqual(got["sand-run"].state, "revision_bump")
        self.assertEqual(got["sand-run"].ledger_revision, 2)
        self.assertFalse(got["sand-run"].publishable, "bumps need auto_update")
        self.assertEqual(got["zoomer"].state, "up_to_date")
        self.assertFalse(got["zoomer"].publishable)
        self.assertEqual(got["pit"].state, "new")
        self.assertTrue(got["pit"].publishable)
        allow["addons"]["sand-run"]["auto_update"] = True
        got = by_id(a.classify(parsed(), ledger, allow, BLOCKLIST))
        self.assertTrue(got["sand-run"].publishable)

    def test_staging_report_lists_candidates_without_urls(self) -> None:
        cls = a.classify(parsed(), {"addons": []}, {"addons": {}}, BLOCKLIST)
        report = a.staging_report(cls, {}, len(parsed()))
        self.assertIn("`sand-run`", report)
        self.assertIn("Blocked", report)
        self.assertNotRegex(report, r"https?://|www\.")


def make_sample_conversion() -> tuple[a.ConversionResult, a.OnlineAddon]:
    addon = a.OnlineAddon("sand-run", "track", "Sand Run", "Ada", 3, 7, "f", "", 321, "CC-BY-SA 4.0", "", 0)
    result = a.ConversionResult(
        ok=True,
        addon_id=addon.roblox_id,
        kind="track",
        metadata={"schema": 1, "kind": "track", "trackData": {"trackId": addon.roblox_id, "name": "Sand Run"}, "credits": a.credit_line(addon)},
        collision_chunks=[
            {"material": "m", "materialStem": "m", "center": [0, 0, 0], "verts": [0.5] * 40, "tris": [1, 2, 3] * 10}
            for _ in range(5000)
        ],
        visuals=[{"name": "Part_A", "center": [1, 2, 3], "size": [4, 5, 6], "texture": "sand.png"}],
    )
    return result, addon


class ModelEmission(unittest.TestCase):
    def test_zero_script_model_with_chunked_json(self) -> None:
        result, addon = make_sample_conversion()
        xml = a.emit_addon_rbxmx(result, addon, {"meshes": {"Part_A": "123"}, "textures": {"sand.png": "456"}})
        a.assert_zero_script(xml)
        for cls in ("Script", "LocalScript", "ModuleScript"):
            self.assertNotIn(f'class="{cls}"', xml)
        self.assertEqual(xml.count('class="Model"'), 1)
        self.assertEqual(len(re.findall(r'class="Folder"', xml)), 3)
        self.assertNotRegex(xml, r"https?://[^w]*example|donate", "no upstream URL in the Model")
        # Reassemble Metadata the way AddonMetadata.lua does and check it round-trips.
        meta_block = xml.split('<string name="Name">Metadata</string>')[1]
        parts = re.findall(r'<string name="Name">(Part_\d+)</string><string name="Value">(.*?)</string>', meta_block)
        text = "".join(v for _, v in sorted(parts)).replace("&quot;", '"').replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&")
        self.assertEqual(json.loads(text)["trackData"]["trackId"], "addon_sand_run")
        chunks = re.findall(r'<string name="Name">(Chunk_\d+)</string>', xml)
        self.assertGreater(len(chunks), 1, "5000 collision chunks span several StringValues")
        longest = max(len(v) for v in re.findall(r'<string name="Value">(.*?)</string>', xml))
        self.assertLessEqual(longest, a.CHUNK_CHARS * 6 + 10, "chunks stay far below StringValue limits even with escaping")

    def test_surface_appearance_only_under_meshpart_with_valid_schema(self) -> None:
        """Roblox rejects a SurfaceAppearance under a plain Part ("can only be parented to MeshParts"), which fails the
        whole Open Cloud upload with "Failed to load asset content". Also pins the property tag types."""
        import xml.etree.ElementTree as ET

        result, addon = make_sample_conversion()
        result.visuals = [
            {"name": "Leaf", "center": [0, 0, 0], "size": [1, 1, 1], "texture": "sand.png", "attrs": {"AlphaMode": 1}},
            {"name": "Rock", "center": [0, 0, 0], "size": [1, 1, 1], "texture": "sand.png", "attrs": {}},
        ]
        xml = a.emit_addon_rbxmx(result, addon, {"meshes": {"Leaf": "11", "Rock": "12"}, "textures": {"sand.png": "456"}})
        root = ET.fromstring(xml)
        refs = [i.get("referent") for i in root.iter("Item")]
        self.assertEqual(len(refs), len(set(refs)), "unique referents")
        found = 0
        for item in root.iter("Item"):
            for child in item.findall("Item"):
                if child.get("class") == "SurfaceAppearance":
                    found += 1
                    self.assertEqual(item.get("class"), "MeshPart")
                    props = child.find("Properties")
                    self.assertEqual(props.find("Content[@name='ColorMap']/url").text, "rbxassetid://456")
                    self.assertEqual(props.find("token[@name='AlphaMode']").text, "1")
        self.assertEqual(found, 1, "only the alpha-cutout visual carries a SurfaceAppearance")
        self.assertIn('class="Part"', xml, "opaque placeholders stay plain Parts")

    def test_upload_error_names_asset_type_file_and_size(self) -> None:
        self.assertEqual(a.describe_upload("Model", "altura.rbxmx", 145408), "Model altura.rbxmx (142 KB)")
        self.assertEqual(a.describe_upload("Model", "foo.glb", 1229), "Model foo.glb (1.2 KB)")
        orig = a._call
        a._call = lambda *args, **kw: {"done": True, "error": {"code": "InvalidArgument", "message": "Failed to load asset content"}}
        try:
            with self.assertRaises(RuntimeError) as ctx:
                with mock_creator():
                    a.upload_asset("k", "Model", "n", "altura.rbxmx", "model/x-rbxm", b"x" * 2048)
        finally:
            a._call = orig
        self.assertIn("Model altura.rbxmx (2.0 KB)", str(ctx.exception))
        self.assertIn("Failed to load asset content", str(ctx.exception))

    def test_assert_zero_script_rejects_scripts(self) -> None:
        with self.assertRaises(ValueError):
            a.assert_zero_script('<Item class="Script" referent="RBX1"></Item>')
        with self.assertRaises(ValueError):
            a.assert_zero_script('<Item class="ModuleScript" referent="RBX1"></Item>')

    def test_scrub_urls_everywhere(self) -> None:
        dirty = {"a": "visit www.example.com", "b": ["x@y.z", "fine"], "c": {"d": "https://q", "e": "ok"}}
        clean = a.scrub_urls(dirty)
        self.assertEqual(clean, {"a": "", "b": ["", "fine"], "c": {"d": "", "e": "ok"}})
        addon = a.OnlineAddon("x", "track", "Name", "see www.bad.com", 1, 7, "f", "", 257, "CC0", "", 0)
        self.assertEqual(a.credit_line(addon), "")


class PublishPayloads(unittest.TestCase):
    def test_datastore_v2_url_and_body(self) -> None:
        url = a.datastore_entry_url("12345")
        self.assertEqual(
            url,
            "https://apis.roblox.com/cloud/v2/universes/12345/data-stores/OpenKart_AddonCatalog_v1/entries/catalog?allowMissing=true",
        )
        catalog = {"version": 1, "updatedAt": "t", "addons": []}
        self.assertEqual(a.datastore_payload(catalog), {"value": catalog})

    def test_catalog_ledger_fallback_and_credits(self) -> None:
        ledger = {
            "addons": [
                {
                    "addonId": "addon_sand_run",
                    "upstreamId": "sand-run",
                    "type": "track",
                    "revision": 3,
                    "modelAssetId": "999",
                    "iconAssetId": "",
                    "status": "published",
                    "meta": {"name": "Sand Run", "designer": "Ada", "license": "CC-BY-SA 4.0", "description": "see www.x.com"},
                },
                {"addonId": "addon_failed", "type": "track", "revision": 1, "modelAssetId": "", "status": "failed"},
            ]
        }
        catalog = a.build_catalog(ledger)
        self.assertEqual(len(catalog["addons"]), 1)
        self.assertEqual(catalog["addons"][0]["description"], "", "URL text scrubbed")
        lua = a.emit_fallback_lua(catalog)
        self.assertIn('id = "addon_sand_run"', lua)
        self.assertIn('modelAssetId = "999"', lua)
        self.assertNotRegex(lua, r"https?://|www\.")
        with tempfile.TemporaryDirectory() as tmp:
            credits = Path(tmp) / "CREDITS.md"
            credits.write_text("# Credits\n\nbase\n", encoding="utf-8")
            a.update_credits(credits, catalog)
            a.update_credits(credits, catalog)  # idempotent
            text = credits.read_text(encoding="utf-8")
            self.assertEqual(text.count(a.ADDON_CREDITS_MARK), 1)
            self.assertIn("| Sand Run | track | Ada | CC-BY-SA 4.0 | per-add-on |", text)
            self.assertTrue(text.startswith("# Credits"))
            added = text.split(a.ADDON_CREDITS_MARK)[1]
            self.assertNotRegex(added, r"https?://|www\.")

    def test_music_maps_only_to_verified_existing_tracks(self) -> None:
        ids = a.load_music_ids(REPO)
        self.assertTrue(ids, "assets/audio/roblox_assets.json lists verified music")
        some = next(iter(ids.values()))
        self.assertEqual(a.pick_music(["nope.music", some + ".music"], ids), some)
        self.assertEqual(a.pick_music(["unknown_song"], ids), "")

    def test_safe_extract_blocks_traversal(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "bad.zip"
            with zipfile.ZipFile(bad, "w") as zf:
                zf.writestr("../evil.txt", "x")
            with self.assertRaises(ValueError):
                a.safe_extract(bad, Path(tmp) / "out")
            good = Path(tmp) / "good.zip"
            with zipfile.ZipFile(good, "w") as zf:
                zf.writestr("t/track.xml", "<track/>")
            a.safe_extract(good, Path(tmp) / "out2")
            root, kind = a.find_addon_root(Path(tmp) / "out2")
            self.assertEqual((root.name, kind), ("t", "track"))

    def test_publish_dry_run_makes_no_calls_and_writes_nothing(self) -> None:
        import argparse
        from unittest.mock import patch

        result, addon = make_sample_conversion()
        cls = a.classify([addon], {"addons": []}, {"addons": {"sand-run": {"tos_verified": True}}}, BLOCKLIST)
        args = argparse.Namespace(dry_run=True, push_datastore=True)
        with tempfile.TemporaryDirectory() as tmp, patch.object(a, "_call") as call:
            self.assertEqual(a.publish(args, Path(tmp), cls, {addon.roblox_id: result}, {"addons": []}), 0)
            call.assert_not_called()
            self.assertFalse((Path(tmp) / "assets").exists())

    def test_live_publish_refuses_a_conversion_made_without_stk_assets(self) -> None:
        import argparse
        import os
        from unittest.mock import patch

        result, addon = make_sample_conversion()
        result.kind = "track"
        result.warnings.append(a.MISSING_STK_ASSETS_WARNING)
        cls = a.classify([addon], {"addons": []}, {"addons": {"sand-run": {"tos_verified": True}}}, BLOCKLIST)
        args = argparse.Namespace(dry_run=False, push_datastore=False)
        env = {"ROBLOX_OPEN_CLOUD_API_KEY": "k", "ROBLOX_UNIVERSE_ID": "1"}
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, env), patch.object(a, "_upload_addon") as up:
            self.assertEqual(a.publish(args, Path(tmp), cls, {addon.roblox_id: result}, {"addons": []}), 1)
            up.assert_not_called()

    def test_skip_icon_uploads_no_thumbnail(self) -> None:
        import argparse
        import os
        from unittest.mock import patch

        for skip in (True, False):
            result, addon = make_sample_conversion()
            result.kind = "kart"
            result.icon_path = "screenshot.png"
            rules = {"addons": {"sand-run": {"tos_verified": True, "skip_icon": skip}}}
            cls = a.classify([addon], {"addons": []}, rules, BLOCKLIST)
            args = argparse.Namespace(dry_run=False, push_datastore=False)
            env = {"ROBLOX_OPEN_CLOUD_API_KEY": "k", "ROBLOX_UNIVERSE_ID": "1"}
            with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, env), patch.object(
                a, "_upload_addon", side_effect=RuntimeError("stop")
            ) as up:
                a.publish(args, Path(tmp), cls, {addon.roblox_id: result}, {"addons": []})
                self.assertEqual(up.call_args.args[2].icon_path, "" if skip else "screenshot.png")

    def test_publish_requires_credentials_when_live(self) -> None:
        import argparse
        import os
        from unittest.mock import patch

        args = argparse.Namespace(dry_run=False, push_datastore=True)
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(a.publish(args, Path("."), [], {}, {"addons": []}), 2)


class LuaStringEmitter(unittest.TestCase):
    NASTY = [
        "line1\r\nline2\rline3\nline4",
        'say "hi" and \\ back\\slash \\" tricky',
        "close ]] and [[ open ]=] and [==[",
        "tab\there \x00 nul \x01 ctl \x1b esc \x7f del \x0b \x0c 7",
        "caf\u00e9 \u65e5\u672c\u8a9e \U0001f3ce \u2028 \u2029",
        "trailing backslash\\",
        "",
    ]

    def test_each_value_is_one_valid_line(self) -> None:
        for text in self.NASTY:
            lit = a._lua_str(text)
            self.assertNotRegex(lit, r"[\r\n]", repr(text))
            self.assertRegex(lit, r'^"(?:[^"\\\x00-\x1f]|\\.|\\\d{3})*"$', repr(text))

    def test_roundtrip(self) -> None:
        esc = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"'}

        def unescape(lit: str) -> str:
            body, out, i = lit[1:-1], [], 0
            while i < len(body):
                if body[i] == "\\":
                    nxt = body[i + 1]
                    if nxt.isdigit():
                        out.append(chr(int(body[i + 1 : i + 4])))
                        i += 4
                    else:
                        out.append(esc[nxt])
                        i += 2
                else:
                    out.append(body[i])
                    i += 1
            return "".join(out)

        for text in self.NASTY:
            self.assertEqual(unescape(a._lua_str(text)), text)

    def test_emitted_fallback_has_no_unterminated_strings(self) -> None:
        entries = [
            {
                "id": f"addon_{i}",
                "type": "arena",
                "name": t,
                "designer": t,
                "license": "CC-BY-SA-3.0",
                "modelAssetId": "1",
                "iconAssetId": "",
                "description": t,
                "revision": 1,
            }
            for i, t in enumerate(self.NASTY)
        ]
        lua = a.emit_fallback_lua({"version": 1, "updatedAt": "x", "addons": entries})
        a.check_lua_strings(lua)
        self.assertNotIn("\r", lua)
        for line in lua.split("\n"):
            if ' = "' in line and not line.lstrip().startswith("--"):
                self.assertTrue(line.rstrip().endswith(","), line)

    def test_validator_rejects_broken_strings(self) -> None:
        with self.assertRaises(ValueError):
            a.check_lua_strings('x = "abc\r def",\n')
        with self.assertRaises(ValueError):
            a.check_lua_strings('x = "abc,\n')


class WorkflowFiles(unittest.TestCase):
    FILES = ["addon-weekly-check.yml", "addon-publish.yml"]

    def test_yaml_parses_with_expected_triggers(self) -> None:
        try:
            import yaml  # type: ignore[import-not-found]
        except ImportError:
            yaml = None
        for name in self.FILES:
            text = (REPO / ".github" / "workflows" / name).read_text(encoding="utf-8")
            self.assertNotIn("\t", text, f"{name}: tabs are not valid YAML indentation")
            if yaml is None:
                self.assertRegex(text, r"(?m)^name: .+")
                self.assertRegex(text, r"(?m)^jobs:")
                continue
            doc = yaml.safe_load(text)
            self.assertIn("jobs", doc)
            triggers = doc.get("on", doc.get(True))  # PyYAML reads bare `on` as boolean True
            self.assertIn("workflow_dispatch", triggers)
            if name == "addon-weekly-check.yml":
                self.assertEqual(triggers["schedule"][0]["cron"], "0 6 * * 0")
                self.assertIn("max_candidates", triggers["workflow_dispatch"]["inputs"])
            else:
                self.assertIn("assets/addons_allowlist.json", triggers["push"]["paths"])
                self.assertIn("assets/addons_ledger.json", triggers["push"]["paths"])
                self.assertIn("-r 18627", text)
                self.assertIn("../stk-assets", text)
                self.assertIn("dry_run", triggers["workflow_dispatch"]["inputs"])
                self.assertIn("max_batch", triggers["workflow_dispatch"]["inputs"])
                joined = json.dumps(doc)
                for secret in ("ROBLOX_OPEN_CLOUD_API_KEY", "ROBLOX_UNIVERSE_ID", "ROBLOX_CREATOR_ID", "ROBLOX_CREATOR_TYPE"):
                    self.assertIn(secret, joined)
                self.assertIn("[skip ci]", joined)

    def test_weekly_commits_to_main_without_reaching_publish(self) -> None:
        workflows = REPO / ".github" / "workflows"
        weekly = (workflows / "addon-weekly-check.yml").read_text(encoding="utf-8")
        publish = (workflows / "addon-publish.yml").read_text(encoding="utf-8")
        self.assertNotIn("create-pull-request", weekly)
        self.assertNotIn("pull-requests:", weekly)
        self.assertIn("if: github.ref == 'refs/heads/main'", weekly)
        added = [line.split()[2:] for line in weekly.splitlines() if line.strip().startswith("git add ")]
        self.assertEqual(added, [["docs/addon-staging-report.md", a.SEEN_REL.as_posix()]])
        paths = publish.split("    paths:\n")[1].split("  workflow_dispatch:")[0]
        self.assertNotIn("docs/", paths)
        self.assertNotIn("**", paths)

    def test_setup_doc_has_no_urls(self) -> None:
        text = (REPO / "docs" / "addons-setup.md").read_text(encoding="utf-8")
        for secret in ("ROBLOX_OPEN_CLOUD_API_KEY", "ROBLOX_UNIVERSE_ID", "ROBLOX_CREATOR_ID"):
            self.assertIn(secret, text)


class SeenBaseline(unittest.TestCase):
    @staticmethod
    def entry(ident: str, revision: int, state: str = "new") -> "a.Classified":
        addon = a.OnlineAddon(ident, "kart", ident, "", revision, 7, "", "", 0, "", "", 0)
        return a.Classified(addon, state)

    def test_reports_only_brand_new_and_revised(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "seen.json"
            first = a.update_seen(path, [self.entry("one", 1), self.entry("raw", 1, "unapproved")])
            self.assertIn("No earlier baseline", first)
            self.assertEqual(json.loads(path.read_text(encoding="utf-8")), {"one": 1})

            before = path.read_bytes()
            self.assertIn("No brand-new or revised", a.update_seen(path, [self.entry("one", 1)]))
            self.assertEqual(path.read_bytes(), before)

            changes = a.update_seen(path, [self.entry("one", 2), self.entry("two", 1)])
            self.assertIn("**1 brand-new, 1 revised.**", changes)
            self.assertIn("`one` (kart): revised, rev 1 -> 2", changes)
            self.assertIn("`two` (kart): brand-new", changes)

            # a cut or lagging feed neither forgets an add-on nor lowers its revision
            self.assertIn("No brand-new or revised", a.update_seen(path, [self.entry("one", 1)]))
            self.assertEqual(json.loads(path.read_text(encoding="utf-8")), {"one": 2, "two": 1})


def build_spm_kart_zip(
    path: Path, model_file: str = "zoomer.spm", painted: bool = False, model_bytes: bytes = b"BB3D"
) -> None:
    """Zip a minimal SPMN add-on kart: body + driver sub-meshes and four box wheels."""
    from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn

    with tempfile.TemporaryDirectory() as tmp:
        kdir = Path(tmp) / "zoomer"
        kdir.mkdir()
        (kdir / "kart.xml").write_text(
            f'<kart name="Zoomer" version="3" model-file="{model_file}" type="heavy" icon-file="icon.png">'
            "<wheels>"
            '<front-left position="-0.32 0.11 0.41" model="wl.spm"/>'
            '<front-right position="0.32 0.11 0.41" model="wr.spm"/>'
            '<rear-left position="-0.36 0.14 -0.34" model="wl.spm"/>'
            '<rear-right position="0.36 0.14 -0.34" model="wr.spm"/>'
            "</wheels></kart>",
            encoding="utf-8",
        )
        bv, bi = build_box_geometry((0.0, 0.4, 0.0), (0.8, 0.5, 1.4), (0.0, 0.0, 0.0))
        dv, di = build_box_geometry((0.0, 0.8, -0.1), (0.3, 0.4, 0.3), (0.0, 0.0, 0.0))
        body = [SpmSubmesh("zoomerkart.png", bv, bi), SpmSubmesh("zoomer_body.png", dv, di)]
        wv, wi = build_box_geometry((0.0, 0.0, 0.0), (0.2, 0.22, 0.22), (0.0, 0.0, 0.0))
        wheel = [SpmSubmesh("wheel.png", wv, wi)]
        if painted:  # untextured submeshes: a vertex-painted lamp, a plain white one and a painted hub cap
            body.append(SpmSubmesh("", *build_box_geometry((0.0, 0.5, 0.75), (0.2, 0.2, 0.1), color_rgb=(250, 200, 10))))
            body.append(SpmSubmesh("", *build_box_geometry((0.0, 0.5, -0.75), (0.2, 0.2, 0.1))))
            wheel.append(SpmSubmesh("", *build_box_geometry((0.0, 0.0, 0.0), (0.22, 0.1, 0.1), color_rgb=(20, 40, 200))))
        write_spmn(kdir / "zoomer.spm", body)
        for wf in ("wl.spm", "wr.spm"):
            write_spmn(kdir / wf, wheel)
        for tex in ("zoomerkart.png", "zoomer_body.png", "wheel.png", "icon.png"):
            (kdir / tex).write_bytes(b"\x89PNG\r\n\x1a\n")
        if model_file != "zoomer.spm":
            (kdir / model_file).write_bytes(model_bytes)
        with zipfile.ZipFile(path, "w") as zf:
            for f in kdir.rglob("*"):
                if f.is_file():
                    zf.write(f, f"zoomer/{f.relative_to(kdir).as_posix()}")


class KartAddonConversion(unittest.TestCase):
    def setUp(self) -> None:
        self.addon = next(x for x in parsed() if x.id == "zoomer")

    def test_spm_kart_exports_meshes_wheels_and_hitbox(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_spm_kart_zip(zpath)
            res = a.convert_addon_zip(zpath, self.addon, Path(tmp) / "work")
            self.assertTrue(res.ok, res.error)
            self.assertEqual(res.kind, "kart")
            kd = res.metadata["kartData"]
            self.assertEqual(kd["kartType"], "heavy")
            self.assertEqual(set(kd["dims"]), {"width", "height", "length", "cogShiftY"})
            tall = min(kd["dims"]["height"], 0.6 * kd["dims"]["length"])  # kart_properties.cpp:L363-L373
            self.assertAlmostEqual(kd["dims"]["cogShiftY"], tall / 2, places=3)
            self.assertGreater(kd["dims"]["length"], kd["dims"]["width"])
            roles = {v["name"]: v["attrs"]["KartRole"] for v in res.visuals}
            self.assertEqual(sorted(r for r in roles.values() if r == "wheel"), ["wheel"] * 4)
            self.assertIn("Driver", roles)
            self.assertTrue(any(r == "body" for r in roles.values()))
            for slot in ("WheelFrontLeft", "WheelFrontRight", "WheelRearLeft", "WheelRearRight"):
                self.assertIn(slot, res.glbs)
                self.assertTrue(Path(res.glbs[slot]).is_file(), slot)
            wheel = next(v for v in res.visuals if v["name"] == "WheelFrontLeft")
            self.assertEqual(wheel["attrs"]["WheelSlot"], "front-left")
            self.assertGreater(wheel["attrs"]["WheelRadiusStuds"], 0)
            # The rbxmx carries the placeholders (zero script) with the kart attributes.
            rbxmx = a.emit_addon_rbxmx(res, self.addon, {"meshes": {"Driver": "555"}})
            a.assert_zero_script(rbxmx)
            self.assertIn("WheelFrontLeft", rbxmx)
            self.assertRegex(a.scrub_urls(json.dumps(res.metadata)), r"^[^\n]*$")

    def test_kart_icon_recorded_and_rbxmx_uses_image_ids(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_spm_kart_zip(zpath)
            res = a.convert_addon_zip(zpath, self.addon, Path(tmp) / "work")
            self.assertTrue(res.ok, res.error)
            body = next(v for v in res.visuals if v["attrs"]["KartRole"] == "body")
            tex = Path(body["texture"]).name
            rbxmx = a.emit_addon_rbxmx(res, self.addon, {"textures": {tex: "777"}, "meshes": {body["name"]: "555"}})
            a.assert_zero_script(rbxmx)
            self.assertNotIn("TextureDecalId", rbxmx)
            self.assertTrue(res.icon_path.endswith(".png"), "kart icon-file feeds the thumbnail upload")

    def test_untextured_submeshes_are_kept_with_their_vertex_colours(self) -> None:
        # ancestral-wilber's lamps and nose piece, liz's details: STK draws an untextured submesh as white times
        # the vertex colour, so it must not be dropped from an add-on kart.
        def colours(glb: str) -> set[tuple[int, ...]]:
            data = Path(glb).read_bytes()
            json_len = struct.unpack_from("<I", data, 12)[0]
            gltf = json.loads(data[20 : 20 + json_len])
            (primitive,) = gltf["meshes"][0]["primitives"]
            accessor = gltf["accessors"][primitive["attributes"]["COLOR_0"]]
            view = gltf["bufferViews"][accessor["bufferView"]]
            start = 20 + json_len + 8 + view["byteOffset"]
            return {tuple(data[start + 4 * i : start + 4 * i + 3]) for i in range(accessor["count"])}

        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_spm_kart_zip(zpath, painted=True)
            res = a.convert_addon_zip(zpath, self.addon, Path(tmp) / "work")
            self.assertTrue(res.ok, res.error)
            painted = {v["name"]: v for v in res.visuals if v["attrs"].get("VertexColors")}
            wheels = ("WheelFrontLeft", "WheelFrontRight", "WheelRearLeft", "WheelRearRight")
            # Body_2 is plain white (nothing painted): a flat tint instead (a.UNICOLOR_WHITE_RGB), not VertexColors.
            self.assertEqual(sorted(painted), sorted(["Body_1", *(f"{w}_p1" for w in wheels)]))
            plain = next(v for v in res.visuals if v["name"] == "Body_2")
            self.assertEqual([plain["attrs"][f"Flat{c}"] for c in "RGB"], list(a.UNICOLOR_WHITE_RGB))
            self.assertNotIn("VertexColors", plain["attrs"])
            for v in painted.values():
                self.assertEqual(v["texture"], "")
                self.assertEqual([v["attrs"][f"Flat{c}"] for c in "RGB"], [255, 255, 255])
            self.assertEqual(colours(res.glbs["Body_1"]), {(250, 200, 10)})
            self.assertEqual(colours(res.glbs["Body_2"]), {(255, 255, 255)})
            self.assertEqual(colours(res.glbs["WheelFrontLeft_p1"]), {(20, 40, 200)})
            hub = painted["WheelFrontLeft_p1"]["attrs"]
            self.assertEqual((hub["KartRole"], hub["WheelSlot"]), ("wheel", "front-left"))
            self.assertIn("WheelOffsetX", hub)  # spins about the whole wheel's centre
            textured = next(v for v in res.visuals if v["name"] == "WheelFrontLeft")
            self.assertTrue(textured["texture"].endswith("wheel.png"))

    def test_built_in_kart_export_still_omits_untextured_submeshes(self) -> None:
        from tools.stk2rbx.kart_emit import convert_kart

        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_spm_kart_zip(zpath, painted=True)
            with zipfile.ZipFile(zpath) as zf:
                zf.extractall(tmp)
            report = convert_kart(Path(tmp) / "zoomer", Path(tmp) / "model.json", Path(tmp) / "glb")
            names = [s["part_name"] for p in report["parts"] for s in p.get("subparts", [])]
            self.assertEqual(names, ["Body_0"])
            self.assertNotIn("", [m for p in report["parts"] for m in p["materials"]])

    def test_broken_b3d_kart_fails_cleanly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_spm_kart_zip(zpath, model_file="zoomer.b3d")
            res = a.convert_addon_zip(zpath, self.addon, Path(tmp) / "work")
            self.assertFalse(res.ok)
            self.assertIn("BB3D", res.error)
            self.assertEqual(res.visuals, [])

    def test_rigged_b3d_kart_converts_as_static_meshes_and_says_so(self) -> None:
        from tools.stk2rbx import test_b3d_reader as t

        # a tetrahedron wound outward in STK space, one weighted bone keyed past the first frame
        rows = [(0, 0.2, 0, 0, 0), (0.8, 0.2, 0, 1, 0), (0, 0.2, 1.4, 0, 1), (0, 0.9, 0, 1, 1)]
        faces = (0, 1, 2, 0, 3, 1, 0, 2, 3, 1, 3, 2)
        bone = t.chunk("BONE", struct.pack("<if", 0, 1.0))
        keys = t.chunk("KEYS", struct.pack("<ii3f", 1, 11, 0, 0, 0))
        model = t.b3d(
            t.texs(("zoomerkart.png", 1, 1, 1)),
            t.brus(1, ((1, 1, 1, 1), (0,))),
            t.node(t.mesh(-1, t.vrts(rows), t.tris(0, *faces)) + t.node(bone + keys)),
        )
        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_spm_kart_zip(zpath, model_file="zoomer.b3d", model_bytes=model)
            res = a.convert_addon_zip(zpath, self.addon, Path(tmp) / "work")
        self.assertTrue(res.ok, res.error)
        self.assertIn(a.B3D_RIG_WARNING + "zoomer.b3d", res.warnings)
        self.assertEqual(sum(v["attrs"].get("KartRole") == "wheel" for v in res.visuals), 4)
        self.assertIn("zoomerkart.png", [Path(p).name for p in res.textures])

    def test_hitbox_is_clamped(self) -> None:
        box = a._kart_hitbox({"body_driver_combined_bounds_studs": {"truncated_3dp": [0.0, 99.0, 1.5]}})
        self.assertEqual(box["width"], a.KART_DIM_LIMITS[0])
        self.assertEqual(box["height"], a.KART_DIM_LIMITS[1])


class SkyBoxExport(unittest.TestCase):
    """scene.xml `<sky-box>` reaches the client as `environment.skyBox` (rbxassetid:// per face)."""

    NAMES = ("sky_t.png", "sky_b.png", "sky_e.png", "sky_w.png", "sky_s.png", "sky_n.png")
    FILES = dict(zip(("top", "bottom", "back", "front", "right", "left"), NAMES))

    def _result(self) -> a.ConversionResult:
        result, _ = make_sample_conversion()
        result.metadata["trackData"]["environment"] = {"isDuringDay": True, "skyBoxFiles": dict(self.FILES)}
        return result

    def test_bundled_faces_are_queued_for_upload_and_get_ids_at_emit(self) -> None:
        result = self._result()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for n in self.NAMES:
                (root / n).write_bytes(b"png")
            a._collect_sky(result.metadata["trackData"]["environment"], root, {}, result)
            self.assertEqual(sorted(Path(t).name for t in result.textures), sorted(self.NAMES))
        ids = {n: str(100 + i) for i, n in enumerate(self.NAMES)}
        env = a.apply_sky_ids(result, ids)["trackData"]["environment"]
        self.assertEqual(env["skyBox"]["top"], "rbxassetid://100")
        self.assertEqual(set(env["skyBox"]), {"top", "bottom", "back", "front", "right", "left"})
        self.assertNotIn("skyBox", result.metadata["trackData"]["environment"], "emit never mutates the conversion")

    def test_stock_faces_reuse_uploaded_ids_and_unlicensed_ones_skip_the_box(self) -> None:
        result = self._result()
        with tempfile.TemporaryDirectory() as tmp:
            base = {n: str(500 + i) for i, n in enumerate(self.NAMES)}
            a._collect_sky(result.metadata["trackData"]["environment"], Path(tmp), base, result)
            self.assertEqual(result.textures, [], "nothing re-uploaded")
            env = a.apply_sky_ids(result, {})["trackData"]["environment"]
            self.assertEqual(env["skyBox"]["front"], "rbxassetid://503")
            partial = self._result()
            del base[self.NAMES[0]]
            a._collect_sky(partial.metadata["trackData"]["environment"], Path(tmp), base, partial)
            self.assertEqual(partial.sky_faces, {})
            self.assertTrue(any("sky box skipped" in w for w in partial.warnings))
            self.assertNotIn("skyBox", a.apply_sky_ids(partial, {})["trackData"]["environment"])

    def test_failed_upload_never_emits_a_partial_box(self) -> None:
        result = self._result()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for n in self.NAMES:
                (root / n).write_bytes(b"png")
            a._collect_sky(result.metadata["trackData"]["environment"], root, {}, result)
        ids = {n: "7" for n in self.NAMES[:-1]}
        self.assertNotIn("skyBox", a.apply_sky_ids(result, ids)["trackData"]["environment"])


def _write_painted_spm(path: Path, colours: list[tuple[int, int, int]]) -> None:
    """A one-triangle untextured SPMN with normals and vertex colours, facing +Y."""
    import struct

    pts = ((0.0, 0.0, 0.0), (0.0, 0.0, 4.0), (4.0, 0.0, 0.0))
    up = 511 << 10  # 10-bit signed normal (0, 1, 0)
    buf = bytearray(b"SP\x0a\x03") + struct.pack("<6f", 0, 0, 0, 4, 0, 4)
    buf += struct.pack("<H", 1) + bytes([0, 0])  # one material, no textures
    buf += struct.pack("<HHIIH", 1, 1, 3, 3, 0)
    for p, rgb in zip(pts, colours):
        buf += struct.pack("<3fI", *p, up)
        buf += bytes([128]) if rgb == (255, 255, 255) else bytes([0, *rgb])
    buf += bytes([0, 1, 2])
    path.write_bytes(bytes(buf))


class VertexColourAndSkyColour(unittest.TestCase):
    """Untextured vertex-painted meshes keep their colours; `<sky-color>` becomes a one-colour sky (valles-marineris)."""

    def _export(self, colours: list[tuple[int, int, int]], tmp: str) -> tuple[dict, dict]:
        import json
        import struct

        from tools.stk2rbx.track_emit import _export_spm_submeshes

        spm = Path(tmp) / "m.spm"
        _write_painted_spm(spm, colours)
        [entry] = _export_spm_submeshes(spm, Path(tmp) / "glb", "Submesh", keep_vertex_colors=True)
        data = Path(entry["glb_file"]).read_bytes()
        size = struct.unpack_from("<I", data, 12)[0]
        return entry, {"json": json.loads(data[20 : 20 + size]), "bin": data[28 + size :]}

    def test_gradient_colours_are_written_into_the_glb(self) -> None:
        colours = [(27, 255, 0), (255, 0, 243), (1, 0, 0)]
        with tempfile.TemporaryDirectory() as tmp:
            entry, glb = self._export(colours, tmp)
        self.assertTrue(entry["vertex_colors"])
        self.assertNotIn("vertex_color_rgb", entry)
        gltf = glb["json"]
        accessor = gltf["accessors"][gltf["meshes"][0]["primitives"][0]["attributes"]["COLOR_0"]]
        self.assertTrue(accessor["normalized"])
        offset = gltf["bufferViews"][accessor["bufferView"]]["byteOffset"]
        raw = glb["bin"][offset : offset + 4 * accessor["count"]]
        self.assertEqual(sorted(tuple(raw[i : i + 3]) for i in range(0, len(raw), 4)), sorted(colours))

    def test_one_colour_stays_a_part_tint_and_white_is_not_greyed(self) -> None:
        for colour in ((240, 0, 255), (255, 255, 255)):
            with tempfile.TemporaryDirectory() as tmp:
                entry, glb = self._export([colour] * 3, tmp)
            self.assertEqual(entry["vertex_color_rgb"], list(colour))
            self.assertNotIn("vertex_colors", entry)
            self.assertNotIn("COLOR_0", glb["json"]["meshes"][0]["primitives"][0]["attributes"])

    def test_painted_placeholder_is_white_and_smooth(self) -> None:
        result = a.ConversionResult(True, "a")
        with tempfile.TemporaryDirectory() as tmp:
            ctx = a.VisualContext(Path(tmp), None, Path(tmp), result)
            sp = {"part_name": "Submesh_00_submesh", "texture_1": "", "vertex_colors": True, "size_studs": [4, 1, 4]}
            self.assertTrue(ctx.add(sp, "Submesh_00_submesh", [0, 0, 0], a.IDENTITY_MAT3))
        attrs = result.visuals[0]["attrs"]
        self.assertTrue(attrs["VertexColors"])
        self.assertEqual((attrs["FlatR"], attrs["FlatG"], attrs["FlatB"]), (255, 255, 255))

    def test_colours_survive_triangle_splits_and_tiles(self) -> None:
        import dataclasses

        from tools.stk2rbx.mesh_split import split_by_triangle_limit
        from tools.stk2rbx.mesh_tiling import tile_oversized_submesh

        sub = TriangleLimitSplit._rbx(self, "", 4, 4)
        sub = dataclasses.replace(sub, colors=[(10, 20, 30)] * len(sub.positions_studs))
        pieces = split_by_triangle_limit(sub, 8) + [t for _, t in tile_oversized_submesh(sub, 1.5)]
        self.assertGreater(len(pieces), 4)
        for piece in pieces:
            self.assertEqual(piece.colors, [(10, 20, 30)] * len(piece.positions_studs))

    def test_sky_colour_and_default_sun_are_exported_and_the_box_is_that_colour(self) -> None:
        from tools.stk2rbx.track_environment import parse_environment

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scene.xml").write_text('<scene><sky-color rgb="255 36 23"/></scene>', encoding="utf-8")
            env = parse_environment(root / "scene.xml", False)
            self.assertEqual(env["skyColor"], [255, 36, 23])
            self.assertEqual(env["ambient"], [120, 120, 120])  # track.cpp:L544
            self.assertEqual(env["sunDiffuse"], [255, 255, 255])
            result = a.ConversionResult(True, "a")
            a._collect_sky(env, root, {}, result)
            self.assertEqual({i["file"] for i in result.sky_faces.values()}, {a.SKY_COLOR_FILE})
            self.assertEqual(len(result.sky_faces), 6)
            self.assertEqual([Path(t).name for t in result.textures], [a.SKY_COLOR_FILE])
            png = (root / a.SKY_COLOR_FILE).read_bytes()
        result.metadata = {"trackData": {"environment": env}}
        box = a.apply_sky_ids(result, {a.SKY_COLOR_FILE: "42"})["trackData"]["environment"]["skyBox"]
        self.assertEqual(set(box.values()), {"rbxassetid://42"})
        import zlib

        start = png.index(b"IDAT") + 4
        self.assertEqual(zlib.decompressobj().decompress(png[start:])[1:5], bytes((255, 36, 23, 255)))

    def test_an_image_sky_box_is_not_replaced_by_the_colour(self) -> None:
        result = a.ConversionResult(True, "a")
        with tempfile.TemporaryDirectory() as tmp:
            a._collect_sky({"skyColor": [1, 2, 3], "skyBoxFiles": {"top": "missing.png"}}, Path(tmp), {}, result)
        self.assertEqual(result.sky_faces, {})


class WeatherExport(unittest.TestCase):
    def _env(self, scene: str, files: Optional[dict[str, str]] = None) -> dict:
        from tools.stk2rbx.track_environment import parse_environment

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scene.xml").write_text(f"<scene>{scene}</scene>", encoding="utf-8")
            for name, body in (files or {}).items():
                (root / name).write_text(body, encoding="utf-8")
            return parse_environment(root / "scene.xml", True)

    def test_stock_snow_is_exported_in_roblox_units(self) -> None:
        weather = self._env('<weather lightning="true" particles="snow.xml"/>')["weather"]
        self.assertEqual(
            weather,
            {
                "kind": "snow", "texture": "snowflake.png", "shape": "box", "color": [255, 255, 255],
                "sizeMin": 0.1, "sizeMax": 0.3, "fallSpeed": 10.0, "driftX": -5.0, "driftZ": 5.0,
                "spreadDeg": 3.0, "rate": 1000.0, "lifetime": 9.5, "lightning": True,
            },
        )

    def test_the_add_ons_own_particle_file_wins(self) -> None:
        xml = (
            '<particles emitter="box"><spreading angle="111"/><velocity x="0" y="-0.01" z="0"/>'
            '<material file="stktex_fireCloud_a.png"/><rate min="48" max="48"/><lifetime min="8500" max="9500"/>'
            '<size min="1.6" max="3.1"/></particles>'
        )
        weather = self._env('<weather particles="lightLava.xml"/>', {"lightLava.xml": xml})["weather"]
        self.assertEqual((weather["kind"], weather["texture"]), ("ambient", "stktex_firecloud_a.png"))
        self.assertEqual((weather["rate"], weather["spreadDeg"]), (48.0, 111.0))
        self.assertNotIn("lightning", weather)

    def test_no_falling_particles_means_no_weather(self) -> None:
        for scene in ("", '<weather sound="brez.ogg"/>', '<weather lightning="true"/>', '<weather particles="no.xml"/>'):
            self.assertNotIn("weather", self._env(scene), scene)

    def test_weather_reaches_add_on_metadata_and_the_lua_module(self) -> None:
        from tools.stk2rbx.track_environment import environment_lua

        env = self._env('<weather particles="rain.xml"/>')
        self.assertIn(
            '\tweather = { kind = "rain", texture = "rain.png", shape = "box", color = { 255, 255, 255 }, sizeMin = 1, '
            "sizeMax = 1.5, fallSpeed = 30, driftX = 0, driftZ = 0, spreadDeg = 3, rate = 250, lifetime = 10 },",
            environment_lua(env),
        )


class ImageUploadAndExposure(unittest.TestCase):
    def test_images_are_uploaded_as_image_not_decal(self) -> None:
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as tmp:
            png = Path(tmp) / "tex.png"
            png.write_bytes(b"\x89PNG\r\n\x1a\n" + b"0" * 32)
            with patch.object(a, "upload_asset", return_value="4242") as up:
                self.assertEqual(a.upload_image("k", "sand-run", png, "icon"), "4242")
            self.assertEqual(up.call_args.args[1], "Image")
            self.assertEqual(up.call_args.args[2], "sand-run:icon")
            self.assertEqual(a.IMAGE_ASSET_TYPE, "Image")

    def test_image_gate_blocks_denylisted_texture(self) -> None:
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "donate_banner.png"
            bad.write_bytes(b"x")
            from tools.stk2rbx.open_cloud_upload import TOSComplianceError, TOS_HARD_BLOCKED_FILENAMES

            name = sorted(TOS_HARD_BLOCKED_FILENAMES)[0]
            bad = Path(tmp) / name
            bad.write_bytes(b"x")
            with patch.object(a, "upload_asset") as up:
                with self.assertRaises(TOSComplianceError):
                    a.upload_image("k", "sand-run", bad)
                up.assert_not_called()

    def test_bright_sun_gets_default_exposure_and_explicit_one_is_kept(self) -> None:
        addon = next(x for x in parsed() if x.id == "zoomer")
        report = {"startTransforms": [], "voidResetYMeters": -10, "minimapBounds": {}, "drivelineQuadCenters": []}
        info = type("I", (), {"laps": 3})()
        bright = {"sunDiffuse": [255, 255, 255], "ambient": [95, 95, 95]}
        dim = {"sunDiffuse": [200, 190, 180]}
        tuned = {"sunDiffuse": [255, 255, 255], "exposureCompensation": 0.3}
        try:
            out = [a.report_to_track_data(report, addon, info, "", e).get("environment") for e in (bright, dim, tuned)]
        except Exception as exc:  # report shape drifted: fail loudly with the cause
            self.fail(f"report_to_track_data signature drift: {exc}")
        self.assertEqual(out[0]["exposureCompensation"], a.ADDON_BRIGHT_SUN_EXPOSURE)
        self.assertNotIn("exposureCompensation", out[1])
        self.assertEqual(out[2]["exposureCompensation"], 0.3)


def _rgba_png(path: Path, pixels: list[tuple[int, int, int, int]], width: int, height: int) -> None:
    """Minimal 8-bit RGBA PNG (filter 0) for alpha-extrema tests."""
    import struct
    import zlib

    raw = b"".join(
        b"\x00" + b"".join(bytes(px) for px in pixels[y * width : (y + 1) * width]) for y in range(height)
    )

    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    path.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw))
        + chunk(b"IEND", b"")
    )


def _sub(name: str, tex: str, center: list[float], size: list[float], tris: int = 100) -> dict:
    return {
        "part_name": name,
        "submesh_index": 0,
        "texture_1": tex,
        "triangle_count": tris,
        "world_center_studs": center,
        "size_studs": size,
        "glb_file": f"{name}.glb",
    }


class OrientationAndPlacement(unittest.TestCase):
    """The Open Cloud glb import turns every mesh 180 degrees about Y; every placeholder must carry that turn."""

    def test_kart_visuals_carry_the_import_flip_and_the_attribute(self) -> None:
        addon = next(x for x in parsed() if x.id == "zoomer")
        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_spm_kart_zip(zpath)
            res = a.convert_addon_zip(zpath, addon, Path(tmp) / "work")
            self.assertTrue(res.ok, res.error)
            flip = a.flip_y180_mat3()
            self.assertEqual(flip, [[-1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, -1.0]])
            for v in res.visuals:
                self.assertEqual(v["orient"], flip, v["name"])
                self.assertIs(v["attrs"]["ImportFlipY180"], True, v["name"])
            xml = a.emit_addon_rbxmx(res, addon, {})
            self.assertIn("<R00>-1.0</R00>", xml)
            self.assertIn("<R22>-1.0</R22>", xml)

    def test_track_submesh_and_props_are_flipped_and_scaled(self) -> None:
        res = a.ConversionResult(ok=True, addon_id="addon_t", kind="track")
        with tempfile.TemporaryDirectory() as tmp:
            ctx = a.VisualContext(Path(tmp), None, Path(tmp), res)
            report = {
                "submeshes": [_sub("Submesh_00_road", "road.png", [5.0, 1.0, -7.0], [10.0, 2.0, 30.0])],
                "libraryMeshes": [
                    {**_sub("Lib_palm_00_leaf", "leaf.png", [0.0, 3.0, 0.0], [4.0, 6.0, 4.0]), "library_name": "palm", "model": "m"}
                ],
                "libraryProxies": [
                    {
                        "index": 2,
                        "library_name": "palm",
                        "model": "m",
                        "posStk": [10.0, 0.0, 20.0],
                        "hprDeg": [0.0, 90.0, 0.0],
                        "scale": [2.0, 2.0, 2.0],
                    }
                ],
            }
            a._track_visuals(report, ctx)
        by_name = {v["name"]: v for v in res.visuals}
        flip = a.flip_y180_mat3()
        self.assertEqual(by_name["Submesh_00_road"]["orient"], flip)
        self.assertEqual(by_name["Submesh_00_road"]["center"], [5.0, 1.0, -7.0])
        prop = by_name["Prop_002_palm_0"]
        self.assertNotEqual(prop["orient"], flip, "the 90 degree heading is composed with the import flip")
        self.assertEqual(prop["size"], [8.0, 12.0, 8.0], "instance scale multiplies the mesh size")
        self.assertEqual((prop["attrs"]["PropScaleX"], prop["attrs"]["PropScaleY"]), (2.0, 2.0))
        # Prop centre = scene position + rotated, scaled local centre: 3 studs up scaled by 2.
        self.assertAlmostEqual(prop["center"][1], 6.0, places=3)
        self.assertEqual(res.glbs["Lib_palm_00_leaf"], "Lib_palm_00_leaf.glb")
        self.assertEqual(prop["mesh"], "Lib_palm_00_leaf", "instances share one uploaded mesh")


class TrackLocalTexturesShadowSharedMaterials(unittest.TestCase):
    def test_a_track_shipping_its_own_snow_png_is_not_slowed_by_the_shared_entry(self) -> None:
        from tools.stk2rbx.track_emit import load_material_flags

        with tempfile.TemporaryDirectory() as td:
            assets = Path(td) / "assets"
            (assets / "textures").mkdir(parents=True)
            (assets / "textures" / "materials.xml").write_text(
                '<materials><material name="snow.png" max-speed="0.4"/><material name="grass.png" max-speed="0.6"/>'
                '<material name="lava.png" reset="Y"/><material name="sea.jpg" reset="Y"/></materials>',
                encoding="utf-8",
            )
            track = Path(td) / "usc"
            track.mkdir()
            for name in ("snow.png", "lava.png", "sea.jpg"):  # all three are the track's own copies
                (track / name).write_bytes(b"x")
            (track / "materials.xml").write_text('<materials><material name="ice.png" reset="Y"/></materials>', "utf-8")
            table = load_material_flags(track, assets)
        self.assertNotIn("snow.png", table)
        self.assertTrue(table["lava.png"].reset, "a hazard still rescues")
        self.assertTrue(table["sea.jpg"].reset)
        self.assertEqual(table["grass.png"].max_speed_fraction, 0.6)
        self.assertTrue(table["ice.png"].reset)


class AddonDrivingFixes(unittest.TestCase):
    def test_height_testing_applies_to_the_quads_declared_after_it(self) -> None:
        from tools.stk2rbx.track_emit import _quad_height_windows

        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "quads.xml"
            path.write_text(
                '<quads><quad p0="0 0 0" p1="1 0 0" p2="1 0 1" p3="0 0 1"/><height-testing min="-5.0" max="25.0"/>'
                '<quad p0="0:3" p1="0:2" p2="1 0 2" p3="0 0 2"/></quads>',
                encoding="utf-8",
            )
            windows = _quad_height_windows(path)
        self.assertEqual(windows, [{}, {"heightMin": -5.0, "heightMax": 25.0}])
        point = a._driveline_point({"x": 1.0, "y": 2.0, "z": 3.0, "heightMin": -5.0, "heightMax": 25.0, "extra": 1})
        self.assertEqual(point, {"x": 1.0, "y": 2.0, "z": 3.0, "heightMin": -5.0, "heightMax": 25.0})

    def test_only_gogi_kavaro_gets_steep_slope_grip(self) -> None:
        chunks = [{"material": "Material_012.png"}, {"material": ""}]
        self.assertEqual(a.apply_slope_grip("gogi-kavaro", chunks, {}), {"material_012.png": {"slopeGripMinDot": 0.64}})
        self.assertEqual(a.apply_slope_grip("liz", chunks, {}), {})

    def test_curved_gravity_chunks_become_prisms_with_the_source_face(self) -> None:
        # A 2 x 1 rectangle in the plane y = 0 (normal +y), and a triangle folded up from its far edge.
        chunk = {
            "material": "blue.png",
            "materialStem": "blue",
            "center": [0.0, 0.0, 0.0],
            "verts": [0, 0, 0, 0, 0, 1, 2, 0, 1, 2, 0, 0, 3, 1, 0],
            "tris": [1, 2, 3, 1, 3, 4, 4, 3, 5],
        }
        materials = {"blue.png": {"hasGravity": True}}
        prisms = a.split_curved_collision("pipe-arena", [chunk], materials)
        self.assertEqual(len(prisms), 2, "one per flat patch")
        flat = max(prisms, key=lambda p: len(p["verts"]))
        ys = sorted({round(flat["verts"][i] + flat["center"][1], 4) for i in range(1, len(flat["verts"]), 3)})
        self.assertEqual(len(flat["verts"]), 8 * 3, "the two triangles merge into one box")
        self.assertEqual(ys, [-0.12, 0.0], "front face on the source surface, depth behind it")
        self.assertEqual(flat["material"], "blue.png")
        self.assertEqual(a.split_curved_collision("liz", [chunk], materials), [chunk])
        self.assertEqual(a.split_curved_collision("pipe-arena", [chunk], {}), [chunk])
        # gogi-kavaro splits everything with a ramp in it, but not its boundary walls or round props.
        self.assertEqual(len(a.split_curved_collision("gogi-kavaro", [chunk], {})), 2)
        for kept in ("untextured", "Material_002.png"):
            other = dict(chunk, material=kept)
            self.assertEqual(a.split_curved_collision("gogi-kavaro", [other], {}), [other])

    def test_marine_remains_splits_its_road_and_gantry_but_not_its_terrain(self) -> None:
        # A gantry chunk (two pillars under a beam) as one MeshPart hulls into a wall across the road under it.
        def quad(x0: float, x1: float, y0: float, y1: float) -> list[float]:
            return [x0, y0, 0.0, x1, y0, 0.0, x1, y1, 0.0, x0, y1, 0.0]

        verts = quad(-6, -5, -4, 0) + quad(5, 6, -4, 0) + quad(-6, 6, 0, 1)
        tris = [k + 4 * n for n in range(3) for k in (1, 2, 3, 1, 3, 4)]
        gantry = {"material": "sign_backside.jpg", "materialStem": "sign_backside", "center": [0, 0, 0],
                  "verts": verts, "tris": tris}
        prisms = a.split_curved_collision("marine-remains", [gantry], {})
        self.assertEqual(len(prisms), 3, "pillar, pillar, beam")
        for prism in prisms:
            xs = [prism["verts"][i] + prism["center"][0] for i in range(0, len(prism["verts"]), 3)]
            ys = [prism["verts"][i] + prism["center"][1] for i in range(1, len(prism["verts"]), 3)]
            under_beam = min(ys) < -0.5
            self.assertFalse(under_beam and min(xs) < 0 < max(xs), "nothing spans the road under the beam")
        sand = {**gantry, "material": "sand2.jpg"}
        self.assertEqual(a.split_curved_collision("marine-remains", [sand], {}), [sand])
        self.assertEqual(a.split_curved_collision("some-other-track", [gantry], {}), [gantry])

    def test_a_prism_never_covers_a_notch(self) -> None:
        from tools.stk2rbx.collision_prisms import convex_prisms

        # An L of three unit right triangles: one hull over all of them would invent floor in the notch.
        chunk = {
            "material": "m",
            "center": [0.0, 0.0, 0.0],
            "verts": [0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 2, 2, 0, 0],
            "tris": [1, 2, 3, 2, 4, 3, 3, 2, 5],
        }
        covered = 0.0
        for prism in convex_prisms(chunk):
            top = [prism["verts"][i : i + 3] for i in range(0, len(prism["verts"]) // 2, 3)]
            covered += abs(sum(top[i][0] * top[i - 1][2] - top[i - 1][0] * top[i][2] for i in range(len(top)))) / 2
        def area(t: list[int]) -> float:
            p = [chunk["verts"][3 * (k - 1) : 3 * k] for k in t]
            return abs((p[1][0] - p[0][0]) * (p[2][2] - p[0][2]) - (p[2][0] - p[0][0]) * (p[1][2] - p[0][2])) / 2

        self.assertAlmostEqual(covered, sum(area(chunk["tris"][i : i + 3]) for i in (0, 3, 6)), places=4)


    def test_a_ramp_that_starts_above_the_ground_gets_a_solid_apron(self) -> None:
        from tools.stk2rbx.collision_prisms import ground_aprons

        def ramp(lip: float) -> list:
            # Flat ground, and a 2-wide 30 degree ramp rising along +z from `lip` above it (winding faces up).
            return [
                {"material": "floor", "center": [0.0, 0.0, 0.0], "verts": [-9, 0, -9, -9, 0, 9, 9, 0, 9, 9, 0, -9],
                 "tris": [1, 2, 3, 1, 3, 4]},
                {"material": "tube.png", "center": [0.0, 0.0, 0.0],
                 "verts": [-1, lip, 0, -1, lip + 1.155, 2, 1, lip + 1.155, 2, 1, lip, 0], "tris": [1, 2, 3, 1, 3, 4]},
            ]

        aprons = ground_aprons(ramp(0.5), frozenset({"tube.png"}))
        self.assertTrue(aprons)
        points = [
            [p["verts"][i + k] + p["center"][k] for k in range(3)] for p in aprons for i in range(0, len(p["verts"]), 3)
        ]
        self.assertAlmostEqual(max(q[1] for q in points), 0.5, places=3, msg="meets the lip")
        self.assertAlmostEqual(min(q[1] for q in points), -0.02, places=3, msg="solid down to the ground")
        self.assertAlmostEqual(min(q[2] for q in points), -0.5 / 0.364, places=2, msg="20 degree run")
        self.assertEqual(ground_aprons(ramp(0.0), frozenset({"tube.png"})), [], "already on the ground")
        self.assertEqual(ground_aprons(ramp(3.0), frozenset({"tube.png"})), [], "a ledge, not a lip")
        # A one-sided sheet wound downwards is still a ramp (STK collides both sides), up to a lower lip.
        flipped = ramp(0.5)
        flipped[1]["tris"] = [1, 3, 2, 1, 4, 3]
        self.assertTrue(ground_aprons(flipped, frozenset({"tube.png"})))
        high = ramp(1.3)
        high[1]["tris"] = [1, 3, 2, 1, 4, 3]
        self.assertEqual(ground_aprons(high, frozenset({"tube.png"})), [], "a kart may fit under it")

    def test_the_low_end_of_a_ramp_is_filled_down_to_the_ground(self) -> None:
        from tools.stk2rbx.collision_prisms import ramp_fills

        floor = {"material": "floor", "center": [0.0, 0.0, 0.0], "verts": [-9, 0, -9, -9, 0, 9, 9, 0, 9, 9, 0, -9],
                 "tris": [1, 2, 3, 1, 3, 4]}
        # A 2-wide sheet rising 3 over z = 0..5.2.
        sheet = {"material": "ramp.png", "center": [0.0, 0.0, 0.0],
                 "verts": [-1, 0, 0, -1, 3, 5.2, 1, 3, 5.2, 1, 0, 0], "tris": [1, 2, 3, 1, 3, 4]}
        fills = ramp_fills([floor, sheet], frozenset({"ramp.png"}))
        points = [
            [p["verts"][i + k] + p["center"][k] for k in range(3)] for p in fills for i in range(0, len(p["verts"]), 3)
        ]
        self.assertAlmostEqual(max(q[1] for q in points), 1.8, places=3, msg="only where no kart fits under")
        self.assertAlmostEqual(min(q[1] for q in points), -0.05, places=3, msg="down into the floor")
        self.assertAlmostEqual(max(q[2] for q in points), 1.8 / 3 * 5.2, places=2)
        high = dict(sheet, center=[0.0, 2.0, 0.0])
        self.assertEqual(ramp_fills([floor, high], frozenset({"ramp.png"})), [], "room to drive under")

    def test_prism_depth_goes_below_a_sheet_wound_downwards(self) -> None:
        from tools.stk2rbx.collision_prisms import convex_prisms

        sheet = {
            "material": "m",
            "center": [0.0, 0.0, 0.0],
            "verts": [0, 1, 0, 2, 1, 0, 2, 1, 2, 0, 1, 2],
            "tris": [1, 2, 3, 1, 3, 4],  # wound so the normal points down
        }
        for down, expected in ((False, [1.0, 1.12]), (True, [0.88, 1.0])):
            (prism,) = convex_prisms(sheet, down)
            ys = sorted({round(prism["verts"][i] + prism["center"][1], 4) for i in range(1, len(prism["verts"]), 3)})
            self.assertEqual(ys, expected)

    def test_baseball_field_wall_prisms_face_into_the_field_whatever_the_winding(self) -> None:
        def wall(x: float, tris: list[int]) -> dict:
            verts = [0, 0, -1, 0, 0, 1, 0, 2, 1, 0, 2, -1]
            return {"material": "Wall_2.png", "center": [x, 0.0, 0.0], "verts": verts, "tris": tris}

        walls = [wall(-10.0, [1, 2, 3, 1, 3, 4]), wall(10.0, [1, 3, 2, 1, 4, 3]), wall(10.0, [1, 2, 3, 1, 3, 4])]
        grass = {"material": "grass.jpg", "center": [0.0, 0.0, 0.0], "verts": [0, 0, 0, 1, 0, 0, 0, 0, 1], "tris": [1, 3, 2]}
        out = a.split_curved_collision("baseball-field", walls + [grass], {})
        self.assertIs(out[-1], grass, "only the boundary wall is split")
        for prism, x in zip(out[:-1], (-10.0, 10.0, 10.0)):
            xs = sorted({round(prism["verts"][i] + prism["center"][0], 4) for i in range(0, len(prism["verts"]), 3)})
            behind = x + (0.12 if x > 0 else -0.12)
            self.assertEqual(xs, sorted([x, behind]), "the source face stays where it was, depth goes outwards")

    def test_script_banners_come_from_on_start_only(self) -> None:
        script = """void onStart() {
    GUI::displayStaticMessage("Score the puck", 1);
    // GUI::displayMessage("commented out", 2);
    if (true) { GUI::displayMessage("It won't stop.", 2); }
    GUI::displayMessage("See www.example.com", 2);
}
void onLap() { GUI::displayMessage("later", 2); }"""
        self.assertEqual(a.parse_script_messages(script), {"objective": "Score the puck", "tips": ["It won't stop."]})
        self.assertIsNone(a.parse_script_messages("void onStart() { }"))
        self.assertIsNone(a.parse_script_messages("void other() { GUI::displayMessage(\"x\", 2); }"))


class SharedTexturesAndHiddenMaterials(unittest.TestCase):
    def _repo_with_ledger(self, tmp: str) -> Path:
        repo = Path(tmp) / "repo"
        d = repo / "assets" / "tracks" / "sandtrack"
        d.mkdir(parents=True)
        (d / "roblox_assets.json").write_text(
            json.dumps({"textures": {"stk_generic_sand_a.png": "rbxassetid://1234", "Road.JPG": "rbxassetid://5678"}}),
            encoding="utf-8",
        )
        return repo

    def test_base_texture_ledger_lookup_is_case_insensitive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ids = a.load_base_texture_ids(self._repo_with_ledger(tmp))
        self.assertEqual(ids["stk_generic_sand_a.png"], "1234")
        self.assertEqual(ids["road.jpg"], "5678")

    def test_unbundled_stock_texture_reuses_ledger_id_and_bundled_wins(self) -> None:
        res = a.ConversionResult(ok=True, addon_id="addon_t", kind="arena")
        with tempfile.TemporaryDirectory() as tmp:
            repo = self._repo_with_ledger(tmp)
            addon_root = Path(tmp) / "addon"
            addon_root.mkdir()
            (addon_root / "road.jpg").write_bytes(b"x")  # the add-on ships its own road.jpg
            ctx = a.VisualContext(addon_root, None, repo, res)
            ctx.add(_sub("S_sand", "stk_generic_sand_a.png", [0, 0, 0], [1, 1, 1]), "S_sand", [0, 0, 0], a.IDENTITY_MAT3)
            ctx.add(_sub("S_road", "road.jpg", [0, 0, 0], [1, 1, 1]), "S_road", [0, 0, 0], a.IDENTITY_MAT3)
            ctx.add(_sub("S_new", "never_uploaded.png", [0, 0, 0], [1, 1, 1]), "S_new", [0, 0, 0], a.IDENTITY_MAT3)
            ctx.summarize()
        by_name = {v["name"]: v["attrs"] for v in res.visuals}
        self.assertEqual(by_name["S_sand"]["TextureImageId"], "1234")
        self.assertNotIn("TextureImageId", by_name["S_road"], "a bundled texture is uploaded, not looked up")
        self.assertEqual(
            (by_name["S_new"]["FlatR"], by_name["S_new"]["FlatG"], by_name["S_new"]["FlatB"]), a.FLAT_FALLBACK_RGB
        )
        self.assertTrue(any("never_uploaded.png" in w for w in res.warnings))
        result, addon = make_sample_conversion()
        result.visuals = res.visuals
        from unittest.mock import patch

        with patch.object(a, "encode_attrs", side_effect=lambda attrs: json.dumps(attrs)):
            xml = a.emit_addon_rbxmx(result, addon, {"textures": {"road.jpg": "999"}})
        self.assertIn(a.matte_roughness_id(), xml, "track visuals get the built-in matte roughness map")
        self.assertIn("1234", xml.replace("&quot;", '"'), "the shared texture id reaches the Model")

    def test_emitted_visuals_carry_image_ids_unless_flat_fallback(self) -> None:
        """Regression for `WithTex: 0`: every Submesh_/Prop_ part is textured by Image id or an explicit flat tint."""
        res = a.ConversionResult(ok=True, addon_id="addon_t", kind="track")
        with tempfile.TemporaryDirectory() as tmp:
            repo = self._repo_with_ledger(tmp)
            root = Path(tmp) / "addon"
            root.mkdir()
            (root / "own.png").write_bytes(b"x")
            ctx = a.VisualContext(root, None, repo, res)
            for name, tex in (
                ("Submesh_00_own", "own.png"),
                ("Submesh_01_sand", "stk_generic_sand_a.png"),
                ("Prop_001_road_0", "Road.JPG"),
                ("Submesh_02_ungranted", "stk_generic_bedRock_a.png"),
                ("Submesh_03_unknown", "never_uploaded.png"),
            ):
                ctx.add(_sub(name, tex, [0, 0, 0], [1, 1, 1]), name, [0, 0, 0], a.IDENTITY_MAT3)
            ctx.summarize()
            self.assertTrue((root / "bedrock_substitute_cc0.png").is_file(), "CC0 substitute written for upload")
        by_name = {v["name"]: v for v in res.visuals}
        self.assertEqual(by_name["Submesh_02_ungranted"]["texture"], "bedrock_substitute_cc0.png")
        self.assertIn("FlatR", by_name["Submesh_03_unknown"]["attrs"], "an unknown stock texture still gets a flat tint")
        result, addon = make_sample_conversion()
        result.visuals = res.visuals
        from unittest.mock import patch

        with patch.object(a, "encode_attrs", side_effect=lambda attrs: json.dumps(attrs)):
            xml = a.emit_addon_rbxmx(
                result, addon, {"textures": {"own.png": "4242", "bedrock_substitute_cc0.png": "777"}}
            ).replace("&quot;", '"')
        self.assertIn('"TextureImageId": "4242"', xml)
        self.assertIn('"TextureImageId": "777"', xml)
        flat = [n for n, v in by_name.items() if "FlatR" in v["attrs"]]
        self.assertEqual(flat, ["Submesh_03_unknown"])

    def test_ungranted_stock_textures_resolve_to_cc0_substitutes(self) -> None:
        res = a.ConversionResult(ok=True, addon_id="addon_t", kind="track")
        with tempfile.TemporaryDirectory() as tmp:
            repo = self._repo_with_ledger(tmp)
            ledger = repo / "assets" / "tracks" / "sandtrack" / "roblox_assets.json"
            ledger.write_text(json.dumps({"textures": {"wood_substitute_cc0.png": "rbxassetid://81075329731998"}}))
            root = Path(tmp) / "addon"
            root.mkdir()
            ctx = a.VisualContext(root, None, repo, res)
            for i, tex in enumerate(
                ("lscales.png", "stk_generic_bedRock_a.png", "stk_generic_dirtGrassA.png", "stk_futureYellowBox_a.png")
            ):
                ctx.add(_sub(f"S{i}", tex, [0, 0, 0], [1, 1, 1]), f"S{i}", [0, 0, 0], a.IDENTITY_MAT3)
            ctx.add(_sub("W", "stktex_generic_WoodA.png", [0, 0, 0], [1, 1, 1]), "W", [0, 0, 0], a.IDENTITY_MAT3)
            ctx.summarize()
        by_name = {v["name"]: v for v in res.visuals}
        for i in range(4):
            self.assertTrue(by_name[f"S{i}"]["texture"].endswith("_substitute_cc0.png"))
            self.assertNotIn("FlatR", by_name[f"S{i}"]["attrs"])
        self.assertEqual(by_name["W"]["attrs"]["TextureImageId"], "81075329731998")
        self.assertEqual(len(res.textures), 4)

    def test_invisible_and_fully_transparent_textures_are_not_drawn(self) -> None:
        res = a.ConversionResult(ok=True, addon_id="addon_t", kind="soccer")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "addon"
            root.mkdir()
            _rgba_png(root / "ghost.png", [(10, 20, 30, 0)] * 4, 2, 2)
            _rgba_png(root / "solid.png", [(10, 20, 30, 255)] * 4, 2, 2)
            self.assertEqual(a.png_alpha_max(root / "ghost.png"), 0)
            self.assertEqual(a.png_alpha_max(root / "solid.png"), 255)
            ctx = a.VisualContext(root, None, Path(tmp), res)
            for tex in ("invisible.png", "ghost.png", "gfx_distord_AlphaTested.png", "solid.png"):
                ctx.add(_sub("S_" + tex, tex, [0, 0, 0], [1, 1, 1]), "S_" + tex, [0, 0, 0], a.IDENTITY_MAT3)
            ctx.summarize()
        self.assertEqual([v["name"] for v in res.visuals], ["S_solid.png"])
        self.assertTrue(any("invisible.png" in w for w in res.warnings))

    def test_add_on_environment_gets_tint_cap_and_post_fx_caps(self) -> None:
        addon = next(x for x in parsed() if x.id == "zoomer")
        report = {"startTransforms": [], "voidResetYMeters": -10, "minimapBounds": {}, "drivelineQuadCenters": []}
        info = type("I", (), {"laps": 3})()
        env = a.report_to_track_data(report, addon, info, "", {"sunDiffuse": [145, 103, 57]})["environment"]
        self.assertEqual(env["sunTintStrength"], a.ADDON_SUN_TINT_STRENGTH)
        self.assertLessEqual(env["postFx"]["sunRaysIntensity"], 0.05)
        kept = a.report_to_track_data(report, addon, info, "", {"sunDiffuse": [1, 1, 1], "sunTintStrength": 0.9})
        self.assertEqual(kept["environment"]["sunTintStrength"], 0.9, "an explicit value is never overridden")


class AlturaGeohatiaGaps(unittest.TestCase):
    """Alpha SurfaceAppearance, UV scroll, zippers, animated scene objects and high-detail substitutes."""

    def _ctx(self, tmp: str, materials_xml: str = "", scroll: dict | None = None) -> tuple["a.VisualContext", Path, a.ConversionResult]:
        repo = Path(tmp) / "repo"
        (repo / "assets" / "tracks" / "sandtrack").mkdir(parents=True)
        (repo / "assets" / "tracks" / "sandtrack" / "roblox_assets.json").write_text('{"textures": {}}', encoding="utf-8")
        root = Path(tmp) / "addon"
        root.mkdir()
        if materials_xml:
            (root / "materials.xml").write_text(materials_xml, encoding="utf-8")
        res = a.ConversionResult(ok=True, addon_id="addon_t", kind="track")
        return a.VisualContext(root, None, repo, res, (), scroll), root, res

    def test_png_translucency_probe(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            clear, solid = Path(tmp) / "clear.png", Path(tmp) / "solid.png"
            _rgba_png(clear, [(9, 9, 9, 255), (9, 9, 9, 0), (9, 9, 9, 255), (9, 9, 9, 255)], 2, 2)
            _rgba_png(solid, [(9, 9, 9, 255)] * 4, 2, 2)
            self.assertTrue(a.png_has_translucency(clear))
            self.assertFalse(a.png_has_translucency(solid))
            self.assertEqual(a.png_alpha_max(solid), 255)

    def test_alpha_materials_get_a_preserialized_surface_appearance(self) -> None:
        xml = '<materials><material name="fence.png" shader="alphablend"/><material name="leaf.png" compositing="test"/></materials>'
        with tempfile.TemporaryDirectory() as tmp:
            ctx, root, res = self._ctx(tmp, xml)
            _rgba_png(root / "fence.png", [(90, 90, 96, 120)] * 4, 2, 2)
            _rgba_png(root / "leaf.png", [(20, 90, 20, 255), (0, 0, 0, 0)] * 2, 2, 2)
            _rgba_png(root / "cutout.png", [(1, 1, 1, 0), (1, 1, 1, 255)] * 2, 2, 2)  # no <material>: PNG alpha decides
            _rgba_png(root / "wall.png", [(1, 1, 1, 255)] * 4, 2, 2)
            for n, tex in enumerate(("fence.png", "leaf.png", "cutout.png", "wall.png")):
                ctx.add(_sub(f"P{n}", tex, [0, 0, 0], [1, 1, 1]), f"P{n}", [0, 0, 0], a.IDENTITY_MAT3)
        by = {v["name"]: v["attrs"] for v in res.visuals}
        self.assertEqual([by[f"P{n}"]["AlphaMode"] for n in range(4)], [1, 1, 1, 0])
        self.assertTrue(by["P0"]["DoubleSided"], "a semi-transparent fence shows from both sides")
        self.assertFalse(by["P0"]["CastShadow"], "see-through quads cast no solid shadow")
        result, addon = make_sample_conversion()
        result.visuals = res.visuals
        for v in result.visuals:
            v["texture"] = v["texture"] or ""
        ids = {"textures": {"fence.png": "11", "leaf.png": "22", "cutout.png": "33", "wall.png": "44"}}
        out = a.emit_addon_rbxmx(result, addon, ids)
        self.assertEqual(out.count('<Item class="SurfaceAppearance"'), 3, "alpha parts only; the opaque wall keeps TextureID")
        self.assertIn("<url>rbxassetid://11</url>", out)
        self.assertEqual(out.count('<token name="AlphaMode">1</token>'), 3)
        self.assertNotIn("rbxassetid://44</url>", out)

    def test_uv_scroll_attributes_from_scene_xml(self) -> None:
        scene = ET_fromstring(
            '<scene><track model="t.spm"><animated-texture name="Start.png" dx="-1.0"/></track>'
            '<object id="Cube" model="c.spm"><animated-texture name="Cube.png" dy="0.35"/></object>'
            '<object model="d.spm"><animated-texture name="D.png" dx="0" dy="0"/></object></scene>'
        )
        parsed = a.parse_animated_textures(scene)
        self.assertEqual(parsed["track"], {"start.png": (-1.0, 0.0)})
        self.assertEqual(parsed["objects"], {"Cube": {"cube.png": (0.0, 0.35)}})
        with tempfile.TemporaryDirectory() as tmp:
            ctx, root, res = self._ctx(tmp, '<materials><material name="Start.png" shader="alphablend"/></materials>', parsed)
            _rgba_png(root / "Start.png", [(255, 255, 255, 0), (255, 255, 255, 255)] * 2, 2, 2)
            sp = _sub("Banner", "Start.png", [0, 0, 0], [30, 4, 0.1])
            sp["uv_span"] = [2.0, 0.3]
            ctx.add(sp, "Banner", [0, 0, 0], a.IDENTITY_MAT3)
        attrs = res.visuals[0]["attrs"]
        self.assertEqual((attrs["UvScrollU"], attrs["UvScrollV"]), (-1.0, 0.0))
        self.assertEqual((attrs["UvSpanU"], attrs["UvSpanV"]), (2.0, 0.3))

    def test_zipper_material_is_exported_to_track_data_and_glows(self) -> None:
        xml = (
            '<materials><material name="zipper.png" shader="alphatest"><zipper duration="1.2" max-speed-increase="10.0" '
            'fade-out-time="0.3" speed-gain="3.0" min-speed="-1.0"/></material>'
            '<material name="plain.png"/></materials>'
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "materials.xml").write_text(xml, encoding="utf-8")
            from tools.stk2rbx.track_emit import load_material_flags

            table = a.materials_json(
                [{"material": "zipper.png"}, {"material": "plain.png"}, {"material": "zipper.png"}],
                load_material_flags(root, None),
            )
            ctx, croot, res = self._ctx(tmp + "_ctx", xml)
            _rgba_png(croot / "zipper.png", [(255, 255, 255, 255), (0, 0, 0, 0)] * 2, 2, 2)
            ctx.add(_sub("Z", "zipper.png", [0, 0, 0], [3, 0.1, 3]), "Z", [0, 0, 0], a.IDENTITY_MAT3)
        self.assertEqual(list(table), ["zipper.png"], "only gameplay-relevant materials are exported")
        z = table["zipper.png"]
        self.assertTrue(z["isZipper"])
        self.assertAlmostEqual(z["zipperDuration"], 1.2)
        self.assertAlmostEqual(z["zipperMaxSpeedIncrease"], 10.0)
        self.assertAlmostEqual(z["zipperSpeedGain"], 3.0)
        self.assertTrue(res.visuals[0]["attrs"]["Zipper"], "the pad is tagged so the server gives it a glowing material")
        report = {
            "voidResetYMeters": -10.0, "startTransforms": [], "minimapBounds": {}, "drivelineQuadCenters": [],
            "materials": table,
        }
        addon = a.OnlineAddon("t", "track", "T", "d", 1, 7, "f", "", 1, "CC0", "", 0)
        info = type("I", (), {"default_laps": 2})()
        data = a.report_to_track_data(report, addon, info, "", None)
        self.assertEqual(data["materials"], table)
        json.dumps(data)  # the metadata must be pure JSON

    def test_animated_scene_objects_are_exported_with_their_visuals(self) -> None:
        mover = {
            "id": "FlyingCube.003", "kind": "mover", "shape": "box", "half": [1, 1, 1], "center": [0, 0, 0],
            "pos": [1, 2, 3], "hpr": [0, 0, 0], "scale": [2, 2, 2], "fps": 25.0, "explode": True,
            "curves": [{"channel": "LocX", "interpolation": "bezier", "extend": "cyclic", "points": [[1.0, 0.0, 0, 0, 0, 0]]}],
        }
        report = {
            "voidResetYMeters": -10.0, "startTransforms": [], "minimapBounds": {}, "drivelineQuadCenters": [],
            "trackObjects": [mover],
            "submeshes": [],
            "auxMeshes": [dict(_sub("AuxCube_00", "cube.png", [0, 0, 0], [2, 2, 2]), model="cube.spm")],
            "auxInstances": [
                {"model": "cube.spm", "posStk": [5, 6, 7], "hprDeg": [0, 0, 0], "scale": [2, 2, 2],
                 "objectId": "FlyingCube.003", "visual": True}
            ],
            "libraryProxies": [], "libraryMeshes": [],
        }
        addon = a.OnlineAddon("t", "track", "T", "d", 1, 7, "f", "", 1, "CC0", "", 0)
        data = a.report_to_track_data(report, addon, type("I", (), {"default_laps": 2})(), "", None)
        self.assertEqual(data["trackObjects"][0]["id"], "FlyingCube.003")
        self.assertEqual(json.loads(json.dumps(data["trackObjects"])), data["trackObjects"])
        with tempfile.TemporaryDirectory() as tmp:
            ctx, root, res = self._ctx(tmp)
            a._track_visuals(report, ctx)
        self.assertEqual(len(res.visuals), 1)
        self.assertEqual(res.visuals[0]["attrs"]["TrackObjectId"], "FlyingCube.003", "TrackObjectPresenter animates by id")

    def test_terrain_substitutes_are_high_resolution_and_detailed(self) -> None:
        import struct

        res = a.ConversionResult(ok=True, addon_id="addon_t", kind="track")
        with tempfile.TemporaryDirectory() as tmp:
            ctx, root, res = self._ctx(tmp)
            for n, tex in enumerate(a.UNGRANTED_STOCK_SUBSTITUTES):
                ctx.add(_sub(f"S{n}", tex, [0, 0, 0], [1, 1, 1]), f"S{n}", [0, 0, 0], a.IDENTITY_MAT3)
            for name, *_ in a.UNGRANTED_STOCK_SUBSTITUTES.values():
                data = (root / name).read_bytes()
                width, height = struct.unpack(">II", data[16:24])
                self.assertGreaterEqual(min(width, height), 512, f"{name} must not be a blurry 256 px texture")
            from tools.stk2rbx.substitute_textures import render_substitute

            for kind, seed, base in (("rock_strata", 82, (132, 118, 104)), ("magma_rock", 81, (74, 62, 58))):
                px = render_substitute(kind, seed, base, 64)
                lum = [p[0] + p[1] + p[2] for p in px]
                mean = sum(lum) / len(lum)
                spread = (sum((v - mean) ** 2 for v in lum) / len(lum)) ** 0.5
                self.assertGreater(spread, 25, f"{kind} has real contrast, not flat noise")
                wrap_seam = sum(abs(px[y * 64][0] - px[y * 64 + 63][0]) for y in range(64)) / 64
                interior = sum(abs(px[y * 64 + 31][0] - px[y * 64 + 32][0]) for y in range(64)) / 64
                self.assertLess(wrap_seam, interior * 3 + 6, f"{kind} tiles without a visible seam")


def ET_fromstring(text: str):
    import xml.etree.ElementTree as ET

    return ET.fromstring(text)


class MeshLimitsAndPublishFailures(unittest.TestCase):
    def test_oversized_submesh_fails_the_conversion_loudly(self) -> None:
        res = a.ConversionResult(ok=True, addon_id="addon_t", kind="track")
        with tempfile.TemporaryDirectory() as tmp:
            glb = Path(tmp) / "big.glb"
            glb.write_bytes(b"glTF")
            ctx = a.VisualContext(Path(tmp), None, Path(tmp), res)
            sub = _sub("Submesh_00_big", "t.png", [0, 0, 0], [10, 10, 10], tris=a.MAX_MESH_TRIANGLES + 1)
            sub["glb_file"] = str(glb)
            ctx.add(sub, "Submesh_00_big", [0, 0, 0], a.IDENTITY_MAT3)
            with self.assertRaisesRegex(ValueError, "exceeds"):
                a.validate_visual_limits(res)
            res.visuals[0]["triangles"] = 10
            a.validate_visual_limits(res)  # within limits and the glb exists
            glb.unlink()
            with self.assertRaisesRegex(ValueError, "glb file is missing"):
                a.validate_visual_limits(res)

    def test_failed_mesh_upload_is_reported_not_silently_dropped(self) -> None:
        import argparse
        import os
        from unittest.mock import patch

        result, addon = make_sample_conversion()
        with tempfile.TemporaryDirectory() as tmp:
            glb = Path(tmp) / "Part_A.glb"
            glb.write_bytes(b"glTF")
            result.glbs = {"Part_A": str(glb)}
            result.textures = []
            cls = a.classify([addon], {"addons": []}, {"addons": {"sand-run": {"tos_verified": True}}}, BLOCKLIST)
            args = argparse.Namespace(dry_run=False, push_datastore=False)
            env = {"ROBLOX_OPEN_CLOUD_API_KEY": "k", "ROBLOX_UNIVERSE_ID": "1", "ROBLOX_CREATOR_ID": "2"}
            with patch.dict(os.environ, env), patch.object(a, "upload_asset", side_effect=RuntimeError("moderated")):
                code = a.publish(args, Path(tmp), cls, {addon.roblox_id: result}, {"addons": []})
            self.assertEqual(code, 1, "a failed upload turns the run red")
            ledger = json.loads((Path(tmp) / "assets" / "addons_ledger.json").read_text(encoding="utf-8"))
            self.assertEqual(ledger["addons"], [], "a half-uploaded add-on is never recorded as published")

    def test_republish_flag_forces_a_reupload_of_the_same_revision(self) -> None:
        addon = next(x for x in parsed() if x.id == "sand-run")
        prior = {"addonId": addon.roblox_id, "revision": addon.revision, "modelAssetId": "1", "republish": True}
        rule = {"addons": {"sand-run": {"tos_verified": True, "auto_update": True}}}
        c = a.classify([addon], {"addons": [prior]}, rule, BLOCKLIST)[0]
        self.assertEqual((c.state, c.publishable), ("revision_bump", True))
        prior.pop("republish")
        c = a.classify([addon], {"addons": [prior]}, rule, BLOCKLIST)[0]
        self.assertEqual(c.state, "up_to_date")

    def test_allowlist_designer_replaces_the_feed_credit_everywhere(self) -> None:
        # CC-BY: sepia and carrot are David Revoy's characters, but the feed names only the kart's uploader.
        addon = a.OnlineAddon("sepia", "kart", "Sepia", "Uploader", 1, 7, "https://example.invalid/s.zip", "", 257, "", "", 1)
        rule = {"addons": {"sepia": {"tos_verified": True, "license": "CC-BY-4.0", "designer": "Uploader & David Revoy"}}}
        c = a.classify([addon], {"addons": []}, rule, BLOCKLIST)[0]
        self.assertEqual(c.addon.designer, "Uploader & David Revoy")
        self.assertEqual(a.credit_line(c.addon), "Sepia by Uploader & David Revoy, CC-BY-4.0")

    def test_sepia_and_carrot_credit_david_revoy(self) -> None:
        allow = json.loads((REPO / "assets" / "addons_allowlist.json").read_text(encoding="utf-8"))["addons"]
        credits = (REPO / "assets" / "CREDITS.md").read_text(encoding="utf-8").split(a.ADDON_CREDITS_MARK)[0]
        for upstream in ("sepia", "carrot"):
            self.assertIn("David Revoy", allow[upstream]["designer"])
            self.assertLessEqual(len(allow[upstream]["designer"].encode("utf-8")), 48, "AddonCatalog.lua clips at 48")
            row = next(line for line in credits.splitlines() if f"add-on kart (`{upstream}`)" in line)
            self.assertIn("Character design by David Revoy", row, "a hand-kept ledger row, above the generated part")
            self.assertEqual(row.count("|"), 8, "the in-game ledger parser needs 7 columns (tools/credits_ledger.luau)")

    def test_ledger_republishes_every_allowlisted_add_on_across_all_categories(self) -> None:
        allow = json.loads((REPO / "assets" / "addons_allowlist.json").read_text(encoding="utf-8"))["addons"]
        ledger = json.loads((REPO / "assets" / "addons_ledger.json").read_text(encoding="utf-8"))["addons"]
        self.assertLessEqual(
            {e["upstreamId"] for e in ledger},
            set(allow),
            "every published ledger entry must be allowlisted (newly allowlisted waves enter the ledger on CI publish)",
        )
        self.assertEqual({e["type"] for e in ledger}, {"track", "kart", "arena", "soccer"})
        # `republish: true` (set by hand to force a re-upload of an unchanged revision) is cleared by every publish,
        # so only its type, never a standing value, is checked here.
        self.assertTrue(all(isinstance(e.get("republish", False), bool) for e in ledger))


def _grid(quads_x: int, quads_z: int, y: float = 0.0, size: float = 30.0) -> tuple[list, list[int]]:
    """A flat upward-facing SPM grid of 2 * quads_x * quads_z triangles."""
    from tools.stk2rbx.spm_writer import SpmVertex

    verts = [
        SpmVertex(pos=(size * i / quads_x, y, size * j / quads_z), normal=(0.0, 1.0, 0.0), uv=(i / 8, j / 8))
        for j in range(quads_z + 1)
        for i in range(quads_x + 1)
    ]
    indices: list[int] = []
    for j in range(quads_z):
        for i in range(quads_x):
            a0 = j * (quads_x + 1) + i
            b0 = a0 + quads_x + 1
            indices.extend((a0, b0, a0 + 1, a0 + 1, b0, b0 + 1))  # cross(e1, e2) points +Y
    return verts, indices


def _triangle_soup(subs: list) -> list:
    """Every triangle as its (position, normal, uv) corners in winding order, comparable across re-indexing."""
    return sorted(
        tuple(
            tuple(round(c, 4) for c in (*s.positions_studs[i], *s.normals_rbx[i], *s.uv1[i]))
            for i in s.indices_rbx[k : k + 3]
        )
        for s in subs
        for k in range(0, len(s.indices_rbx), 3)
    )


class TriangleLimitSplit(unittest.TestCase):
    """Roblox caps a MeshPart at 20,000 triangles: oversized visual meshes become several parts."""

    def _rbx(self, tex: str, quads_x: int, quads_z: int, y: float = 0.0):
        from tools.stk2rbx.kart_emit import RbxSubmeshGeom

        verts, indices = _grid(quads_x, quads_z, y)
        positions = [v.pos for v in verts]
        return RbxSubmeshGeom(
            texture_1=tex,
            texture_2="",
            positions_studs=positions,
            normals_rbx=[v.normal for v in verts],
            uv1=[v.uv for v in verts],
            indices_rbx=indices,
            bbox_min_studs=tuple(min(p[i] for p in positions) for i in range(3)),
            bbox_max_studs=tuple(max(p[i] for p in positions) for i in range(3)),
        )

    def test_45000_triangles_split_into_parts_with_every_triangle_and_attribute_kept(self) -> None:
        from tools.stk2rbx.mesh_split import split_by_triangle_limit, triangle_count

        sub = self._rbx("floor.png", 150, 150)
        sub.skin_rows = [((int(p[0]) % 4, 0, 0, 0), (1.0, 0.0, 0.0, 0.0)) for p in sub.positions_studs]
        self.assertEqual(triangle_count(sub), 45_000)
        parts = split_by_triangle_limit(sub, a.MAX_MESH_TRIANGLES)
        self.assertEqual([triangle_count(p) for p in parts], [15_000] * 3)
        self.assertEqual(_triangle_soup(parts), _triangle_soup([sub]))
        for part in parts:
            self.assertEqual(part.texture_1, "floor.png")
            self.assertEqual(len(part.skin_rows), len(part.positions_studs))
            for pos, row in zip(part.positions_studs, part.skin_rows):
                self.assertEqual(row[0][0], int(pos[0]) % 4, "skin rows follow their vertices")
            self.assertEqual(part.bbox_min_studs, tuple(min(p[i] for p in part.positions_studs) for i in range(3)))
        self.assertIs(split_by_triangle_limit(parts[0], a.MAX_MESH_TRIANGLES)[0], parts[0], "a fitting mesh is untouched")

    def test_multi_submesh_part_splits_at_material_boundaries_first(self) -> None:
        from tools.stk2rbx.mesh_split import partition_by_material, triangle_count

        subs = [self._rbx("a.png", 100, 60), self._rbx("b.png", 60, 50, 1.0), self._rbx("a.png", 80, 60, 2.0)]
        parts = partition_by_material(subs, a.MAX_MESH_TRIANGLES)
        self.assertEqual([(p[0].texture_1, len(p)) for p in parts], [("a.png", 1), ("a.png", 1), ("b.png", 1)])
        self.assertEqual([triangle_count(p[0]) for p in parts], [12_000, 9_600, 6_000])
        self.assertEqual(_triangle_soup([p[0] for p in parts]), _triangle_soup(subs))
        self.assertEqual(partition_by_material(subs[1:], a.MAX_MESH_TRIANGLES), [subs[1:]], "a fitting part is untouched")

    def test_track_exporter_emits_sibling_parts_with_the_same_treatment(self) -> None:
        import struct

        from tools.stk2rbx.spm_writer import SpmSubmesh, write_spmn
        from tools.stk2rbx.track_emit import _export_spm_submeshes

        def glb_triangles(path: str) -> int:
            data = Path(path).read_bytes()
            doc = json.loads(data[20 : 20 + struct.unpack_from("<I", data, 12)[0]])
            return sum(doc["accessors"][pr["indices"]]["count"] // 3 for m in doc["meshes"] for pr in m["primitives"])

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            verts, indices = _grid(150, 150)
            write_spmn(root / "t.spm", [SpmSubmesh("leaf.png", verts, indices)])
            (root / "leaf.png").write_bytes(b"\x89PNG\r\n\x1a\n")
            (whole,) = _export_spm_submeshes(root / "t.spm", root / "whole", prefix="Submesh")
            parts = _export_spm_submeshes(root / "t.spm", root / "glb", prefix="Submesh", max_triangles=a.MAX_MESH_TRIANGLES)
            self.assertEqual(whole["triangle_count"], 45_000)
            self.assertNotIn("chunk", whole)
            self.assertEqual([p["part_name"] for p in parts], [f"Submesh_00_leaf_p{n}" for n in (1, 2, 3)])
            self.assertEqual([glb_triangles(p["glb_file"]) for p in parts], [p["triangle_count"] for p in parts])
            self.assertEqual(sum(p["triangle_count"] for p in parts), 45_000)
            self.assertTrue(all(p["triangle_count"] <= a.MAX_MESH_TRIANGLES for p in parts))

            res = a.ConversionResult(ok=True, addon_id="addon_t", kind="track")
            ctx = a.VisualContext(root, None, root, res)
            ctx.mats = {"leaf.png": {"shader": "alphatest", "backface_culling": False}}
            for p in parts:
                ctx.add(p, p["part_name"], p["world_center_studs"], a.IDENTITY_MAT3)
            a.validate_visual_limits(res)
            self.assertEqual(len(res.glbs), 3)
            self.assertEqual([v["attrs"] for v in res.visuals], [res.visuals[0]["attrs"]] * 3)
            self.assertEqual((res.visuals[0]["attrs"]["AlphaMode"], res.visuals[0]["attrs"]["DoubleSided"]), (1, True))
            self.assertEqual({v["texture"] for v in res.visuals}, {"leaf.png"})

    def test_kart_wheel_and_driver_over_the_cap_split_and_keep_their_pivot(self) -> None:
        from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn

        addon = next(x for x in parsed() if x.id == "zoomer")
        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_spm_kart_zip(zpath)
            kdir = Path(tmp) / "src"
            with zipfile.ZipFile(zpath) as zf:
                zf.extractall(kdir)
            root = kdir / "zoomer"
            wheel, wheel_idx = _grid(105, 105, size=0.2)  # 22,050 triangles
            driver, driver_idx = _grid(105, 105, 0.9, size=0.3)
            body, body_idx = build_box_geometry((0.0, 0.4, 0.0), (0.8, 0.5, 1.4), (0.0, 0.0, 0.0))
            write_spmn(root / "wl.spm", [SpmSubmesh("wheel.png", wheel, wheel_idx)])
            write_spmn(
                root / "zoomer.spm",
                [SpmSubmesh("zoomerkart.png", body, body_idx), SpmSubmesh("zoomer_body.png", driver, driver_idx)],
            )
            with zipfile.ZipFile(zpath, "w") as zf:
                for f in root.iterdir():
                    zf.write(f, f"zoomer/{f.name}")
            res = a.convert_addon_zip(zpath, addon, Path(tmp) / "work")
            self.assertTrue(res.ok, res.error)
            by_name = {v["name"]: v for v in res.visuals}
            self.assertEqual(sorted(n for n in by_name if n.startswith("Driver")), ["Driver_p1", "Driver_p2"])
            self.assertEqual(sum(by_name[n]["triangles"] for n in ("Driver_p1", "Driver_p2")), 22_050)
            chunks = [by_name["WheelFrontLeft"], by_name["WheelFrontLeft_p1"]]
            self.assertEqual([c["triangles"] for c in chunks], [11_025, 11_025])
            self.assertEqual({c["attrs"]["WheelSlot"] for c in chunks}, {"front-left"})
            pivot = [chunks[0]["attrs"][f"LocalPos{x}"] for x in "XYZ"]
            for c in chunks:
                self.assertEqual([c["attrs"][f"LocalPos{x}"] for x in "XYZ"], pivot, "both spin about one centre")
                for i, x in enumerate("XYZ"):
                    self.assertAlmostEqual(c["center"][i] - c["attrs"][f"WheelOffset{x}"], pivot[i], places=4)
                self.assertTrue(Path(res.glbs[c["name"]]).is_file())
            self.assertNotIn("WheelOffsetX", by_name["WheelFrontRight"]["attrs"], "an unsplit wheel is unchanged")


class CheckLineExportAndLapWalk(unittest.TestCase):
    """Check line export parity and the synthetic lap walk (altura-geohatia counted no laps: lap line 2 m above the road)."""

    SCENE = """<scene><checks>
      <check-lap kind="lap" same-group="0" other-ids="1 2"/>
      <check-line kind="activate" other-ids="3 4" p1="172.31 -247.20" p2="171.45 -311.01" min-height="24.49" same-group="1 2"/>
      <check-line kind="activate" other-ids="3 4" p1="172.31 -247.20" p2="171.45 -311.01" min-height="28.49" same-group="1 2"/>
      <cannon p1="0 0 0" p2="1 0 0" target-p1="0 0 9" target-p2="1 0 9"/>
      <check-sphere kind="activate" xyz="0 0 0" radius="3" same-group="9" other-ids="0"/>
      <check-line kind="activate" other-ids="0" p1="1 2 3" p2="4 5 6" same-group="3 4"/>
    </checks></scene>"""
    QUADS = [[(-8.0, 102.0, 10.0), (8.0, 102.0, 10.0), (8.0, 100.0, -10.0), (-8.0, 100.0, -10.0)]]

    @staticmethod
    def _ground(y: float):
        return [
            ((-500.0, y, -500.0), (500.0, y, -500.0), (0.0, y, 500.0), "road"),
        ]

    def _parse(self, tris=None):
        from tools.stk2rbx.track_emit import parse_scene_checkpoints

        return parse_scene_checkpoints(ET_fromstring(self.SCENE), self.QUADS, tris)

    def test_line_export_keeps_orientation_min_height_and_activation_groups(self) -> None:
        cps = self._parse()
        self.assertEqual([c["id"] for c in cps], [0, 1, 2, 5], "cannon and check-sphere keep their index slots")
        line = cps[1]
        self.assertEqual(line["kind"], "activate")
        # XML "x z" + min-height -> (x, min-height, z) with no handedness flip: the runtime shares STK space.
        self.assertEqual(line["p1"], [172.31, 24.49, -247.2])
        self.assertEqual(line["p2"], [171.45, 24.49, -311.01])
        self.assertEqual(cps[2]["p1"][1], 28.49)
        self.assertEqual((line["otherIds"], line["sameGroup"]), ([3, 4], [1, 2]))
        self.assertEqual(cps[3]["p1"], [1.0, 2.0, 3.0], "3D p1/p2 are taken as written")
        self.assertEqual(cps[0]["kind"], "lap")
        self.assertEqual(cps[0]["p1"], [-8.0, 102.0, 10.0], "check-lap has no p1/p2: the first quad's start edge")

    def test_synthesized_lap_line_snaps_to_the_road_only_when_asked(self) -> None:
        self.assertEqual(self._parse()[0]["p1"][1], 102.0, "built-in export stays byte-identical without triangles")
        cps = self._parse(self._ground(99.9))
        # snapped to the road, then widened past the quad edge by the cap (the fixture ground has no edge nearby)
        self.assertEqual((cps[0]["p1"], cps[0]["p2"]), ([-11.0, 99.9, 10.0], [11.0, 99.9, 10.0]))
        self.assertEqual(cps[1]["p1"][1], 24.49, "explicit check lines are never moved")
        far = self._parse(self._ground(50.0))
        self.assertEqual(far[0]["p1"][1], 102.0, "a surface far below the quad edge is another level: keep the quad")
        self.assertEqual(self._parse([])[0]["p1"][1], 102.0, "no triangles under the line: keep the quad")

    @staticmethod
    def _fixture() -> dict:
        return json.loads((REPO / "tests" / "fixtures" / "AlturaGeohatiaLaps.json").read_text(encoding="utf-8"))

    def test_lap_walk_passes_on_altura_geohatia_as_exported(self) -> None:
        fx = self._fixture()
        ground = fx["drivelineGroundY"]
        self.assertEqual(a.lap_walk_problems(fx, ground), [])
        lap, nxt, increments = a.lap_walk(fx, ground, loops=2, ride_m=0.25)
        self.assertEqual((lap, increments), (2, 3), "start line, then Lap 1 -> 2, then the finish on lap 2")
        self.assertEqual(a.lap_walk(fx, ground, loops=1, ride_m=0.25)[0], 1, "one loop is Lap 1 -> Lap 2")

    def test_lap_walk_catches_the_prefix_lap_line_and_other_broken_exports(self) -> None:
        fx = self._fixture()
        ground = fx["drivelineGroundY"]
        old = json.loads(json.dumps(fx))
        for key in ("p1", "p2"):
            old["checkpoints"][0][key]["y"] = 102.076  # quad edge height, 2 m above the road
        problems = a.lap_walk_problems(old, ground)
        self.assertTrue(problems and "did not trigger" in problems[0], problems)
        walked = a.lap_walk(old, ground, loops=2, ride_m=0.25)
        self.assertEqual((walked[0], walked[2]), (-1, 0), "the kart never crosses the lap line, so no check line arms")
        # A kart over a quad-plane-only ground (no road heights) still passes: the walk only gets stricter with data.
        self.assertEqual(a.lap_walk_problems(fx, [None] * len(ground)), [])
        # Min-height out of band: every stacked line of group 1 raised 30 m leaves the road below all windows.
        high = json.loads(json.dumps(fx))
        for chk in high["checkpoints"]:
            if chk["id"] in range(1, 10):
                chk["p1"]["y"] += 30.0
                chk["p2"]["y"] += 30.0
        self.assertTrue(a.lap_walk_problems(high, ground), "an unreachable activation group locks the lap line")
        # An activation chain that never returns to the lap line.
        broken = json.loads(json.dumps(fx))
        for chk in broken["checkpoints"]:
            if chk["id"] in range(28, 37):
                chk["otherIds"] = [10]
        self.assertTrue(a.lap_walk_problems(broken, ground))
        self.assertEqual(a.lap_walk_problems({"checkpoints": []}, []), ["no check lines were exported: laps can never count"])

    def test_converting_a_track_whose_laps_cannot_count_fails(self) -> None:
        # _convert_track raises before anything is published when the walk fails (wired by name, not by running it).
        src = Path(a.__file__).read_text(encoding="utf-8")
        self.assertIn("subdivide_driveline_ground_y(", src)
        self.assertIn('lap_walk_problems(res.metadata["trackData"], ground_y)', src)
        self.assertIn("snap_lap_line=True", src)

    def test_subdivide_driveline_ground_y_keeps_lap_walk_aligned(self) -> None:
        # Long segment (> 14 m) before an elevated checkline whose height differs from earlier quads:
        # reproduces the index-shift bug that broke beyond-the-lighthouse, bouncy-plungers, and icy-downhill.
        report = {
            "voidResetYMeters": -20.0,
            "minimapBounds": {"minX": -10, "maxX": 50, "minZ": -10, "maxZ": 50, "range": 60},
            "startTransforms": [{"slot": 0, "posStk": [0.0, 0.0, 3.0], "yawStkRad": 0.0}],
            "drivelineQuadCenters": [
                {"x": 0.0, "y": 0.0, "z": 3.0},
                {"x": 0.0, "y": 0.0, "z": 40.0},   # 37 m segment -> subdivided
                {"x": 10.0, "y": 10.0, "z": 40.0},  # elevated ramp up to checkline 1
                {"x": 10.0, "y": 10.0, "z": 0.0},   # 40 m segment -> subdivided
                {"x": 0.0, "y": 0.0, "z": 0.0},
            ],
            "drivelineQuadNormals": [[0.0, 1.0, 0.0] for _ in range(5)],
            "drivelineBranches": [],
            "drivelineGroundY": [0.0, 0.0, 10.0, 10.0, 0.0],
            "checkpoints": [
                {"id": 0, "kind": "lap", "otherIds": [1], "sameGroup": [0], "p1": [-4.0, 0.0, 1.7], "p2": [4.0, 0.0, 1.7]},
                {"id": 1, "kind": "activate", "otherIds": [0], "sameGroup": [1], "p1": [5.0, 10.0, 35.3], "p2": [15.0, 10.0, 35.3]},
            ],
        }
        addon = a.OnlineAddon("subdiv-test", "track", "Subdiv Test", "d", 1, 1, "f", "", 1, "CC0", "", 0)
        info = type("I", (), {"default_laps": 2})()
        td = a.report_to_track_data(report, addon, info, "", None)

        orig_pts = report["drivelineQuadCenters"]
        orig_gy = report["drivelineGroundY"]
        self.assertGreater(len(td["drivelineQuadCenters"]), len(orig_pts))

        # Unsubdivided ground_y must fail loudly instead of silently shifting indices.
        with self.assertRaises(ValueError):
            a.lap_walk_problems(td, orig_gy)

        # Subdivided ground_y matches the subdivided driveline length and passes lap walk cleanly.
        aligned_gy = a.subdivide_driveline_ground_y(orig_pts, orig_gy)
        self.assertEqual(len(aligned_gy), len(td["drivelineQuadCenters"]))
        self.assertEqual(a.lap_walk_problems(td, aligned_gy), [])

        # Verify float/float, float/None, and None/None interpolation handling.
        mixed_pts = [
            {"x": 0.0, "y": 0.0, "z": 0.0},
            {"x": 18.0, "y": 0.0, "z": 0.0},
            {"x": 18.0, "y": 8.0, "z": 14.0},
            {"x": 0.0, "y": 12.0, "z": 14.0},
        ]
        mixed_gy = a.subdivide_driveline_ground_y(mixed_pts, [0.0, 2.0, None, None])
        self.assertEqual(len(mixed_gy), 4 * 2)  # each edge is 18..19.7 m -> 2 steps (1 midpoint)
        self.assertEqual(mixed_gy[0], 0.0)
        self.assertEqual(mixed_gy[1], 1.0)    # float/float midpoint (0.0 + 2.0) / 2
        self.assertEqual(mixed_gy[3], 5.0)    # float/None uses quad y=8.0 -> (2.0 + 8.0) / 2
        self.assertIsNone(mixed_gy[5])        # None/None stays None
        self.assertEqual(mixed_gy[7], 6.0)    # None/float uses quad y=12.0 -> (12.0 + 0.0) / 2

    def test_subdivide_driveline_ground_y_length_guard(self) -> None:
        pts = [{"x": 0.0, "y": 0.0, "z": 0.0}, {"x": 20.0, "y": 0.0, "z": 0.0}]
        self.assertEqual(a.subdivide_driveline_ground_y(pts, []), [])
        with self.assertRaises(ValueError):
            a.subdivide_driveline_ground_y(pts, [0.0])


class PurgedCopyrightedKarts(unittest.TestCase):
    """Five published kart ports were copies of copyrighted vehicles: gone from every manifest, never proposed again."""

    PURGED = ("force", "hotrod", "iron-eagle", "jalapeno", "lightning")

    @classmethod
    def setUpClass(cls) -> None:
        from tools.stk2rbx import addon_audit as au

        cls.au = au
        cls.blocklist = json.loads((REPO / "assets" / "addons_blocklist.json").read_text(encoding="utf-8"))

    def kart(self, addon_id: str, **kw) -> a.OnlineAddon:
        base = dict(id=addon_id, type="kart", name=addon_id.replace("-", " ").title(), designer="Kay", revision=1,
                    format=3, file=a.LIVE_DL_PREFIX + "x.zip", icon="", status=0x1 | 0x40 | 0x100, license="GPL",
                    description="", size=100, rating=3.0)
        base.update(kw)
        return a.OnlineAddon(**base)

    def rec(self) -> dict:
        return {"download": {"ok": True}, "license_text": "License: CC-BY-SA 3.0", "extra_text": "",
                "names": ["kart.xml", "body.png"], "xml_name": "", "xml_designer": "",
                "conv": {"ran": True, "ok": True, "kind": "kart", "warnings": [], "script_free": True}}

    def test_no_manifest_credits_or_fallback_still_lists_them(self) -> None:
        allow = json.loads((REPO / "assets" / "addons_allowlist.json").read_text(encoding="utf-8"))
        self.assertEqual(set(allow["addons"]) & set(self.PURGED), set())
        roblox_ids = {"addon_" + i.replace("-", "_") for i in self.PURGED}
        ledger = json.loads((REPO / "assets" / "addons_ledger.json").read_text(encoding="utf-8"))
        self.assertEqual({e["addonId"] for e in ledger["addons"]} & roblox_ids, set())
        catalog = json.loads((REPO / "assets" / "addons_catalog.json").read_text(encoding="utf-8"))
        self.assertEqual({e["id"] for e in catalog["addons"]} & roblox_ids, set())
        lua = (REPO / "src" / "shared" / "addons" / "AddonCatalogFallback.lua").read_text(encoding="utf-8")
        credits_md = (REPO / "assets" / "CREDITS.md").read_text(encoding="utf-8").split(a.ADDON_CREDITS_MARK)[1]
        for rbx_id in roblox_ids:
            self.assertNotIn(f'"{rbx_id}"', lua)
        for name in ("Force", "Hotrod", "Iron Eagle", "Jalapeno", "Lightning"):
            self.assertNotIn(f"| {name} | kart |", credits_md)

    def test_the_pizza_tower_sprite_field_is_gone_and_stays_blocked(self) -> None:
        # its own license.txt says the sprites belong to Pizza Tower, whatever the GPL line above it claims
        for rel in ("assets/addons_allowlist.json", "assets/addons_ledger.json", "assets/addons_catalog.json",
                    "assets/CREDITS.md", "src/shared/addons/AddonCatalogFallback.lua"):
            text = (REPO / rel).read_text(encoding="utf-8")
            for token in ("a-secret--soccer-", "addon_a_secret_soccer", "A Secret (Soccer)"):
                self.assertNotIn(token, text, rel)
        self.assertIn("a-secret--soccer-", self.blocklist["blocked_ids"])
        renamed = self.kart("fresh-upload", type="soccer", description="Pizza Tower sprites")
        self.assertIsNotNone(a.block_reason(renamed, self.blocklist))

    def test_kiki_plate_uploads_the_clean_substitute_and_never_the_upstream_logo(self) -> None:
        from tools.stk2rbx import kart_roster_upload, open_cloud_upload

        picked = kart_roster_upload.resolve_texture_file("kiki", "kiki_license_plate.png", REPO)
        self.assertEqual(picked.parent.name, "_cc0_substitutes")
        open_cloud_upload.check_image_tos_gate(picked, tos_verified=True)
        # sha256 of stk-assets/karts/kiki/kiki_license_plate.png: a Krita logo with an off-site URL
        self.assertIn(
            "082c4c4145296232eed4ef0e1373f433f1b5881933cf2b7df0ccfc71e3bfc5b3",
            open_cloud_upload.TOS_BLOCKED_SHA256S,
        )
        manifest = json.loads((REPO / "assets" / "karts" / "kiki" / "roblox_assets.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["parts"]["Body_6"]["textureId"], manifest["textures"]["kiki_license_plate.png"])
        for rel in ("assets/karts/kiki/roblox_assets.json", "assets/roblox/karts/kiki.rbxmx"):
            self.assertNotIn("118167890475998", (REPO / rel).read_text(encoding="utf-8"), rel)

    def test_publisher_and_auditor_block_the_ids_and_franchise_words(self) -> None:
        for addon_id in self.PURGED:
            self.assertEqual(a.block_reason(self.kart(addon_id), self.blocklist), "explicitly blocked id", addon_id)
            self.assertEqual(self.au.decide(self.kart(addon_id), self.rec(), self.blocklist).bucket, self.au.BLOCKED)
        for title in ("Rocket League Octane", "Hotrod Deluxe", "Iron Eagle II", "Jalape\u00f1o Racer", "Lightning McQueen"):
            renamed = self.kart("fresh-upload", name=title)
            self.assertIsNotNone(a.block_reason(renamed, self.blocklist), title)
            self.assertEqual(self.au.decide(renamed, self.rec(), self.blocklist).bucket, self.au.BLOCKED, title)
        self.assertIsNone(a.block_reason(self.kart("thunder", name="Lightning Bug"), self.blocklist))

    def test_crystaldaeevee_kart_ports_always_need_a_person(self) -> None:
        ported = self.kart("seaside-xt", designer="CrystalDaEevee")
        verdict = self.au.decide(ported, self.rec(), self.blocklist)
        self.assertEqual(verdict.bucket, self.au.REVIEW)
        self.assertIn("CrystalDaEevee", " ".join(verdict.reasons))
        other = self.au.decide(self.kart("seaside-xt"), self.rec(), self.blocklist)
        self.assertEqual(other.bucket, self.au.READY)


def _quad(y: float, u0: float, u1: float, up: bool) -> tuple[list[tuple[float, float, float]], list, list[int]]:
    """A 4 x 4 quad at height y sampling texture columns u0..u1, facing up or down."""
    positions = [(0.0, y, 0.0), (4.0, y, 0.0), (4.0, y, 4.0), (0.0, y, 4.0)]
    uvs = [(u0, 0.1), (u1, 0.1), (u1, 0.9), (u0, 0.9)]
    return positions, uvs, [0, 2, 1, 0, 3, 2] if up else [0, 1, 2, 0, 2, 3]


class CoplanarFloorTransparency(unittest.TestCase):
    """rv-cardboard-castle: road and slotted fence share one atlas, so the whole floor shipped as a double-sided
    transparent mesh: culled back faces lying on the road showed through it and it re-sorted as the camera moved."""

    def atlas(self, folder: Path) -> Path:
        # 8 x 8 texels; the right quarter is transparent (the fence slots), the rest is road
        clear, road = (0, 0, 0, 0), (90, 90, 90, 255)
        path = folder / "atlas.png"
        _rgba_png(path, [clear if x >= 6 else road for _y in range(8) for x in range(8)], 8, 8)
        return path

    def submesh(self, quads):
        from tools.stk2rbx.kart_emit import RbxSubmeshGeom

        pos, uv, idx = [], [], []
        for p, t, i in quads:
            idx.extend(n + len(pos) for n in i)
            pos.extend(p)
            uv.extend(t)
        lo = tuple(min(p[k] for p in pos) for k in range(3))
        hi = tuple(max(p[k] for p in pos) for k in range(3))
        return RbxSubmeshGeom("atlas.png", "", pos, [(0.0, 1.0, 0.0)] * len(pos), uv, idx, lo, hi)

    def test_only_the_triangles_that_show_transparency_become_the_cutout_part(self) -> None:
        from tools.stk2rbx.mesh_tiling import split_by_transparency

        with tempfile.TemporaryDirectory() as tmp:
            prefix = a.alpha_prefix_rows(self.atlas(Path(tmp)))
        road, underside = _quad(0.0, 0.0, 0.5, True), _quad(0.0, 0.0, 0.5, False)  # coplanar, back to back
        fence = _quad(2.0, 0.5, 1.0, True)
        parts = split_by_transparency(self.submesh([road, underside, fence]), prefix)
        self.assertEqual([(suffix, opaque) for suffix, opaque, _ in parts], [("", True), ("_cut", False)])
        floor, cutout = parts[0][2], parts[1][2]
        self.assertEqual((len(floor.indices_rbx), len(cutout.indices_rbx)), (12, 6))
        self.assertEqual((len(floor.positions_studs), len(cutout.positions_studs)), (8, 4), "unused vertices dropped")
        self.assertEqual((floor.bbox_max_studs[1], cutout.bbox_min_studs[1]), (0.0, 2.0))
        only_road = split_by_transparency(self.submesh([road]), prefix)
        self.assertEqual([(s, o) for s, o, _ in only_road], [("", True)], "unused transparency is not a cutout")
        only_fence = split_by_transparency(self.submesh([fence]), prefix)
        self.assertEqual([(s, o) for s, o, _ in only_fence], [("", False)])

    def test_uv_sampling_wraps_and_finds_thin_triangles(self) -> None:
        from tools.stk2rbx.mesh_tiling import uvs_sample_transparency

        with tempfile.TemporaryDirectory() as tmp:
            prefix = a.alpha_prefix_rows(self.atlas(Path(tmp)))
        self.assertFalse(uvs_sample_transparency([[(1.05, -0.9), (1.7, -0.9), (1.05, -0.2)]], prefix))
        self.assertTrue(uvs_sample_transparency([[(1.8, 0.1), (1.95, 0.1), (1.8, 0.9)]], prefix))
        self.assertTrue(uvs_sample_transparency([[(0.9, 0.5), (0.91, 0.5), (0.9, 0.51)]], prefix), "sub-texel")

    def test_the_opaque_part_is_exported_single_sided_and_opaque(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.atlas(root)  # no materials.xml entry: translucent pixels alone would mark it as a cutout
            res = a.ConversionResult(True, "addon_x", "track")
            ctx = a.VisualContext(root, None, REPO, res)
            floor = dict(_sub("Submesh_00_atlas", "atlas.png", [0.0, 0.0, 0.0], [4.0, 0.05, 4.0]), opaque_uvs=True)
            ctx.add(floor, "floor", [0.0, 0.0, 0.0], a.IDENTITY_MAT3)
            ctx.add(_sub("Submesh_00_atlas_cut", "atlas.png", [0.0, 2.0, 0.0], [4.0, 0.05, 4.0]), "fence",
                    [0.0, 2.0, 0.0], a.IDENTITY_MAT3)
        flags = [(v["attrs"]["AlphaMode"], v["attrs"]["DoubleSided"], v["attrs"]["CastShadow"]) for v in res.visuals]
        self.assertEqual(flags, [(0, False, True), (1, True, False)])

    def test_the_spm_export_emits_the_split_parts_only_for_add_ons(self) -> None:
        from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn
        from tools.stk2rbx.track_emit import _export_spm_submeshes

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            verts, indices = build_box_geometry((0.0, 0.0, 0.0), (4.0, 1.0, 4.0), (0.0, 0.0, 0.0))
            write_spmn(root / "t.spm", [SpmSubmesh("atlas.png", verts, indices)])
            lookup = a.alpha_rows_lookup(root, None)
            self.assertIsNone(lookup("atlas.png"))
            self.atlas(root)
            lookup = a.alpha_rows_lookup(root, None)
            base = _export_spm_submeshes(root / "t.spm", root / "base", prefix="Submesh")
            split = _export_spm_submeshes(root / "t.spm", root / "addon", prefix="Submesh", alpha_rows=lookup)
        self.assertEqual([p["part_name"] for p in base], ["Submesh_00_atlas"])
        self.assertNotIn("opaque_uvs", base[0])
        self.assertEqual(sum(p["triangle_count"] for p in split), base[0]["triangle_count"])
        self.assertTrue(all(p["part_name"].startswith("Submesh_00_atlas") for p in split))


def _strip(x0: float, x1: float, y0: float, y1: float, z0: float = -20.0, z1: float = 20.0) -> list:
    """Two road triangles spanning x0..x1, sloping from height y0 to y1 (STK space)."""
    a0, a1 = (x0, y0, z0), (x1, y1, z0)
    b0, b1 = (x0, y0, z1), (x1, y1, z1)
    return [(a0, a1, b1, "road"), (a0, b1, b0, "road")]


class WaphinLapLine(unittest.TestCase):
    """waphin: laps stopped counting beside a lap line narrower than the road; the validator now reads the road mesh."""

    def test_the_synthesized_lap_line_grows_to_the_road_edges(self) -> None:
        from tools.stk2rbx.track_emit import widen_lap_line_to_road

        road = _strip(-6.75, 6.75, -19.86, -19.86)  # waphin: 13.5 m of road, 12.2 m first quad
        p1, p2 = widen_lap_line_to_road([-6.08, -19.86, 0.0], [6.08, -19.86, 0.0], road)
        self.assertAlmostEqual(p1[0], -6.75, delta=0.26)
        self.assertAlmostEqual(p2[0], 6.75, delta=0.26)
        plaza = _strip(-50.0, 50.0, 0.0, 0.0)
        p1, p2 = widen_lap_line_to_road([-6.0, 0.0, 0.0], [6.0, 0.0, 0.0], plaza)
        self.assertEqual((p1[0], p2[0]), (-9.0, 9.0), "capped")
        cliff = _strip(-6.0, 6.0, 0.0, 0.0) + _strip(6.0, 20.0, -4.0, -4.0)
        self.assertEqual(widen_lap_line_to_road([-6.0, 0.0, 0.0], [6.0, 0.0, 0.0], cliff)[1], [6.0, 0.0, 0.0])
        banked = _strip(-9.0, 9.0, -0.9, 0.9)  # the floor under the end is not at the line's height
        self.assertGreater(widen_lap_line_to_road([-6.0, 0.0, 0.0], [6.0, 0.0, 0.0], banked)[1][0], 6.5)

    def track(self, line_y: float) -> dict:
        return {
            "checkpoints": [
                {"id": 0, "kind": "lap", "otherIds": [0], "sameGroup": [0],
                 "p1": {"x": -10.0, "y": line_y, "z": 0.0}, "p2": {"x": 10.0, "y": line_y, "z": 0.0}}
            ],
            "drivelineQuadCenters": [{"x": 0.0, "y": 0.0, "z": -10.0}, {"x": 0.0, "y": 0.0, "z": 10.0}],
        }

    @staticmethod
    def probe(tris):
        chunks = [{"material": "road", "center": [0.0, 0.0, 0.0], "tris": list(range(1, 3 * len(tris) + 1)),
                   "verts": [c for t in tris for p in t[:3] for c in (p[0], p[1], -p[2])]}]
        return a.surface_probe(chunks)

    def test_surface_validator_judges_the_road_mesh_under_each_line(self) -> None:
        flat = self.probe(_strip(-8.0, 8.0, 0.0, 0.0))
        self.assertEqual(a.check_line_surface_problems(self.track(0.0), flat), [])
        above = a.check_line_surface_problems(self.track(2.2), flat)  # window 1.2..6.2, kart at 0.25
        self.assertTrue(above and "group 0" in above[0], above)
        banked = self.probe(_strip(-8.0, 8.0, -3.0, 3.0))  # the driveline sees y=0; the low side is 1.5 m under it
        self.assertTrue(a.check_line_surface_problems(self.track(0.0), banked))
        jump = self.probe(_strip(-8.0, 8.0, -20.0, -20.0))
        self.assertEqual(a.check_line_surface_problems(self.track(0.0), jump), [], "the route crosses in mid-air")

    def test_conversion_runs_the_surface_validator(self) -> None:
        src = Path(a.__file__).read_text(encoding="utf-8")
        self.assertIn("check_line_surface_problems(res.metadata[\"trackData\"], surface_probe(chunks))", src)


class ResilientOnlineXml(unittest.TestCase):
    """A mid-truncated online_assets.xml must never crash the sync (ParseError: unclosed token)."""

    class _Resp:
        def __init__(self, body: bytes, declared: "int | None", encoding: "str | None" = None) -> None:
            self._body = body
            self._pos = 0
            self.headers = {} if declared is None else {"Content-Length": str(declared)}
            if encoding:
                self.headers["Content-Encoding"] = encoding

        def __enter__(self):
            return self

        def __exit__(self, *exc) -> bool:
            return False

        def read(self, n: int = -1) -> bytes:  # streams like a socket: successive reads, then b"" at EOF
            end = len(self._body) if n < 0 else self._pos + n
            chunk = self._body[self._pos : end]
            self._pos += len(chunk)
            return chunk

    def _opener(self, bodies: list[tuple]):
        calls = {"n": 0}

        def opener(req, timeout=0):
            i = min(calls["n"], len(bodies) - 1)
            calls["n"] += 1
            body, declared, *enc = bodies[i]
            opener.requests.append(req)  # type: ignore[attr-defined]
            return ResilientOnlineXml._Resp(body, declared, enc[0] if enc else None)

        opener.calls = calls  # type: ignore[attr-defined]
        opener.requests = []  # type: ignore[attr-defined]
        return opener

    FULL = FIXTURE_XML.encode("utf-8")
    CUT = FULL[: FULL.index(b'<kart id="zoomer"') + 20]  # ends inside an attribute list: "unclosed token"

    def test_the_cut_feed_really_fails_the_strict_parser(self) -> None:
        with self.assertRaises(ET.ParseError):
            a.parse_online_assets_xml(self.CUT.decode("utf-8"))

    def test_recover_truncated_xml_keeps_complete_entries_and_drops_the_partial_one(self) -> None:
        fixed = a.recover_truncated_xml(self.CUT.decode("utf-8"))
        ids = {x.id for x in a.parse_online_assets_xml(fixed)}
        self.assertIn("sand-run", ids)
        self.assertNotIn("zoomer", ids, "the half-received entry is discarded, never guessed")
        # a cut in the middle of a tag name, an attribute value and a closing tag all recover
        root = self.FULL.index(b">", self.FULL.index(b"<assets")) + 8  # just inside the first entry
        for cut in (root, root + 40, len(self.CUT) - 7, len(self.CUT) - 1):
            a.parse_online_assets_xml(a.recover_truncated_xml(self.FULL[:cut].decode("utf-8", errors="ignore")))
        with self.assertRaises(ValueError):
            a.recover_truncated_xml("no markup at all")
        with self.assertRaises(ValueError, msg="cut inside the root tag: nothing to salvage"):
            a.recover_truncated_xml('<?xml version="1.0"?>\n<assets version="1" ')

    def test_fetch_retries_with_exponential_backoff_until_a_complete_copy(self) -> None:
        opener = self._opener([(self.CUT, len(self.FULL)), (self.CUT, len(self.FULL)), (self.FULL, len(self.FULL))])
        sleeps: list[float] = []
        text, complete = a.fetch_online_assets_text(opener=opener, sleep=sleeps.append, backoff_s=1.0)
        self.assertTrue(complete)
        self.assertEqual(text, self.FULL.decode("utf-8"))
        self.assertEqual(sleeps, [1.0, 2.0], "backoff doubles after each failed attempt")

    def test_content_length_mismatch_is_a_short_read_even_when_the_xml_parses(self) -> None:
        opener = self._opener([(self.FULL, len(self.FULL) + 500), (self.FULL, len(self.FULL))])
        sleeps: list[float] = []
        _, complete = a.fetch_online_assets_text(opener=opener, sleep=sleeps.append)
        self.assertTrue(complete)
        self.assertEqual(opener.calls["n"], 2, "the first body was refused for its length")  # type: ignore[attr-defined]

    def test_persistent_truncation_returns_the_partial_body_flagged_incomplete(self) -> None:
        opener = self._opener([(self.CUT, None)])
        text, complete = a.fetch_online_assets_text(opener=opener, sleep=lambda s: None, attempts=3)
        self.assertFalse(complete)
        self.assertEqual(opener.calls["n"], 3, "every attempt was made")  # type: ignore[attr-defined]
        self.assertEqual(text, self.CUT.decode("utf-8"))

    def test_network_errors_retry_then_raise_only_when_nothing_arrived(self) -> None:
        import urllib.error

        def failing(req, timeout=0):
            raise urllib.error.URLError("down")

        with self.assertRaises(RuntimeError):
            a.fetch_online_assets_text(opener=failing, sleep=lambda s: None, attempts=2)

    def test_request_sends_user_agent_and_accept_encoding(self) -> None:
        opener = self._opener([(self.FULL, len(self.FULL))])
        a.fetch_online_assets_text(opener=opener, sleep=lambda s: None)
        req = opener.requests[0]  # type: ignore[attr-defined]
        self.assertEqual(req.get_header("User-agent"), "OpenKart-AddonSync/1.0")
        self.assertEqual(req.get_header("Accept-encoding"), "gzip, deflate")

    def test_gzip_and_deflate_bodies_are_decoded_and_length_checks_use_wire_bytes(self) -> None:
        import gzip
        import zlib

        gz = gzip.compress(self.FULL)
        for body, enc in ((gz, "gzip"), (zlib.compress(self.FULL), "deflate"), (zlib.compress(self.FULL)[2:-4], "deflate")):
            opener = self._opener([(body, len(body), enc)])
            text, complete = a.fetch_online_assets_text(opener=opener, sleep=lambda s: None)
            self.assertTrue(complete, enc)
            self.assertEqual(text, self.FULL.decode("utf-8"))
        chunked = self._opener([(gz, None, "gzip")])  # Transfer-Encoding: chunked has no Content-Length
        self.assertTrue(a.fetch_online_assets_text(opener=chunked, sleep=lambda s: None)[1])

    def test_a_gzip_stream_cut_mid_way_is_retried_not_trusted(self) -> None:
        import gzip

        gz = gzip.compress(self.FULL)
        opener = self._opener([(gz[: len(gz) // 2], None, "gzip"), (gz, len(gz), "gzip")])
        text, complete = a.fetch_online_assets_text(opener=opener, sleep=lambda s: None)
        self.assertTrue(complete)
        self.assertEqual(opener.calls["n"], 2)  # type: ignore[attr-defined]

    def test_body_without_closing_root_tag_is_incomplete(self) -> None:
        self.assertTrue(a.is_complete_feed(FIXTURE_XML))
        self.assertFalse(a.is_complete_feed(self.CUT.decode("utf-8")))
        self.assertFalse(a.is_complete_feed(FIXTURE_XML.replace("</assets>", "<!-- x -->")))

    def test_chunked_reads_assemble_a_body_larger_than_one_chunk(self) -> None:
        big = FIXTURE_XML.replace("</assets>", "<!--" + "x" * (a.XML_READ_CHUNK * 3) + "-->\n</assets>").encode("utf-8")
        text, complete = a.fetch_online_assets_text(opener=self._opener([(big, len(big))]), sleep=lambda s: None)
        self.assertTrue(complete)
        self.assertEqual(len(text.encode("utf-8")), len(big))

    def test_load_catalog_falls_back_to_the_committed_snapshot_when_no_cache_exists(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            snap = repo / a.XML_SNAPSHOT_REL
            snap.parent.mkdir(parents=True)
            snap.write_text(FIXTURE_XML, encoding="utf-8")
            self.assertFalse((repo / "build" / a.XML_CACHE_NAME).exists())
            with mock.patch.object(a, "fetch_online_assets_text", return_value=(self.CUT.decode("utf-8"), False)):
                addons, source = a.load_catalog_source(self._args(repo))
            self.assertEqual(source, "snapshot")
            self.assertIn("zoomer", {x.id for x in addons})

    def test_the_cache_wins_over_the_snapshot_and_a_cut_snapshot_is_ignored(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            snap = repo / a.XML_SNAPSHOT_REL
            snap.parent.mkdir(parents=True)
            snap.write_text(self.CUT.decode("utf-8"), encoding="utf-8")
            with mock.patch.object(a, "fetch_online_assets_text", return_value=(self.CUT.decode("utf-8"), False)):
                _, source = a.load_catalog_source(self._args(repo))
            self.assertEqual(source, "online-partial", "a cut snapshot is never treated as complete")
            cache = repo / "build" / a.XML_CACHE_NAME
            cache.parent.mkdir(parents=True)
            cache.write_text(FIXTURE_XML, encoding="utf-8")
            with mock.patch.object(a, "fetch_online_assets_text", return_value=(self.CUT.decode("utf-8"), False)):
                _, source = a.load_catalog_source(self._args(repo))
            self.assertEqual(source, "cache")

    def _args(self, repo: Path):
        import argparse

        return argparse.Namespace(xml_file=None, repo_root=str(repo))

    def test_load_catalog_falls_back_to_the_cached_copy_when_the_feed_is_cut(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            cache = repo / "build" / a.XML_CACHE_NAME
            cache.parent.mkdir(parents=True)
            cache.write_text(FIXTURE_XML, encoding="utf-8")
            with mock.patch.object(a, "fetch_online_assets_text", return_value=(self.CUT.decode("utf-8"), False)):
                addons, source = a.load_catalog_source(self._args(repo))
            self.assertEqual(source, "cache")
            self.assertIn("zoomer", {x.id for x in addons}, "the complete cached feed, not the cut one")

    def test_load_catalog_uses_a_repaired_partial_feed_when_no_cache_exists(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            with mock.patch.object(a, "fetch_online_assets_text", return_value=(self.CUT.decode("utf-8"), False)):
                addons, source = a.load_catalog_source(self._args(Path(td)))
            self.assertEqual(source, "online-partial")
            self.assertTrue(addons)

    def test_partial_feed_guard_never_republishes_a_stale_revision_and_names_the_cut_off_ids(self) -> None:
        # sand-run is in the feed at revision 3; the ledger already holds revision 9 (its newer twin was cut off)
        ledger = {"addons": [
            {"addonId": "addon_sand_run", "upstreamId": "sand-run", "revision": 9, "republish": True},
            {"addonId": "addon_gone", "upstreamId": "gone", "revision": 1},
        ]}
        allow = {"addons": {"sand-run": {"tos_verified": True, "license": "CC0", "auto_update": True}}}
        classified = a.classify(parsed(), ledger, allow, BLOCKLIST)
        sand = by_id(classified)["sand-run"]
        self.assertEqual(sand.state, "revision_bump", "republish flag alone would re-upload it")
        lost = a.apply_partial_feed_guard(classified, ledger)
        self.assertEqual(sand.state, "up_to_date")
        self.assertFalse(sand.publishable, "the older feed copy is not re-published over the newer ledger revision")
        self.assertEqual(lost, ["gone"], "a ledger add-on that was cut off is reported, never removed")

    def test_partial_feed_keeps_a_whole_entry_publishable(self) -> None:
        ledger = {"addons": [{"addonId": "addon_sand_run", "upstreamId": "sand-run", "revision": 1, "republish": True}]}
        allow = {"addons": {"sand-run": {"tos_verified": True, "license": "CC0", "auto_update": True}}}
        classified = a.classify(parsed(), ledger, allow, BLOCKLIST)
        a.apply_partial_feed_guard(classified, ledger)
        self.assertTrue(by_id(classified)["sand-run"].publishable, "feed revision >= ledger revision still republishes")

    def test_a_complete_download_refreshes_the_cache(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            with mock.patch.object(a, "fetch_online_assets_text", return_value=(FIXTURE_XML, True)):
                _, source = a.load_catalog_source(self._args(repo))
            self.assertEqual(source, "online")
            self.assertEqual((repo / "build" / a.XML_CACHE_NAME).read_text(encoding="utf-8"), FIXTURE_XML)
            self.assertEqual((repo / a.XML_SNAPSHOT_REL).read_text(encoding="utf-8"), FIXTURE_XML, "snapshot refreshed too")


class CompleteFeedFallback(unittest.TestCase):
    """online_assets.xml is served cut off by upstream itself; the same server's dl/xml/assets.xml is complete."""

    CUT = FIXTURE_XML[: FIXTURE_XML.index('<kart id="zoomer"') + 20]
    FULL = FIXTURE_XML.replace("https://example.invalid/k.zip", a.LEGACY_DL_PREFIX + "k.zip").replace(
        'rating="', 'x="'
    ).replace('<kart id="zoomer"', '<kart id="zoomer" rating="2.5"')

    def _fetch(self, calls: list[str]):
        def fake(url: str = a.ONLINE_ASSETS_URL, *args, **kwargs):
            calls.append(url)
            return (self.CUT, False) if url == a.ONLINE_ASSETS_URL else (self.FULL, True)

        return fake

    def test_a_cut_primary_feed_falls_back_to_the_full_export_with_live_download_urls(self) -> None:
        from unittest import mock

        calls: list[str] = []
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            args = mock.Mock(xml_file=None, repo_root=str(repo))
            with mock.patch.object(a, "fetch_online_assets_text", side_effect=self._fetch(calls)):
                addons, source = a.load_catalog_source(args)
            snap = (repo / a.XML_SNAPSHOT_REL).read_text(encoding="utf-8")
        self.assertEqual(calls, [a.ONLINE_ASSETS_URL, a.ONLINE_ASSETS_FALLBACK_URL])
        self.assertEqual(source, "online-full")
        zoomer = next(x for x in addons if x.id == "zoomer")
        self.assertEqual(zoomer.file, a.LIVE_DL_PREFIX + "k.zip", "legacy http addons host rewritten")
        self.assertEqual(zoomer.rating, 2.5)
        self.assertNotIn(a.LEGACY_DL_PREFIX, snap)
        self.assertTrue(a.is_complete_feed(snap), "the committed snapshot is the complete feed")

    def test_a_complete_primary_feed_never_touches_the_fallback(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            args = mock.Mock(xml_file=None, repo_root=td)
            with mock.patch.object(a, "fetch_online_assets_text", return_value=(FIXTURE_XML, True)) as fetch:
                _, source = a.load_catalog_source(args)
        self.assertEqual(source, "online")
        fetch.assert_called_once()

    def test_both_feeds_cut_still_uses_the_cache_chain(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            snap = repo / a.XML_SNAPSHOT_REL
            snap.parent.mkdir(parents=True)
            snap.write_text(FIXTURE_XML, encoding="utf-8")
            args = mock.Mock(xml_file=None, repo_root=str(repo))
            with mock.patch.object(a, "fetch_online_assets_text", return_value=(self.CUT, False)):
                _, source = a.load_catalog_source(args)
        self.assertEqual(source, "snapshot")

    def test_publish_workflow_wave_size_defaults_to_8(self) -> None:
        text = (REPO / ".github" / "workflows" / "addon-publish.yml").read_text(encoding="utf-8")
        self.assertRegex(text, r"(?s)max_batch:.*?default: '8'")
        self.assertIn("inputs.max_batch || '8'", text)
        self.assertIn("timeout-minutes: 240", text)
        self.assertNotIn("|| '5'", text)


class UpstreamXmlRepair(unittest.TestCase):
    """Quirks STK's lenient reader accepts are repaired; truncated or corrupted files still fail."""

    def repaired(self, raw: bytes, fix: str) -> ET.Element:
        data, fixes = a.repair_xml(raw)
        self.assertIn(fix, fixes)
        return ET.fromstring(data)

    def test_stray_encoding_after_the_declaration(self) -> None:
        raw = b'<?xml version="1.0"?> encoding="utf-8"?>\n<graph><edge-loop from="0" to="9"/></graph>\n'
        root = self.repaired(raw, "malformed declaration")
        self.assertEqual(root[0].get("to"), "9")

    def test_unescaped_ampersand_keeps_real_entities(self) -> None:
        root = self.repaired(b'<track name="Rock & Roll" designer="A &amp; B &#38; C"></track>', "unescaped &")
        self.assertEqual((root.get("name"), root.get("designer")), ("Rock & Roll", "A & B & C"))

    def test_repeated_attribute_keeps_the_first_value(self) -> None:
        root = self.repaired(b'<scene><object a="1" b="x>y" a="2"/></scene>', "repeated attribute")
        self.assertEqual(root[0].attrib, {"a": "1", "b": "x>y"})

    def test_missing_closing_quote(self) -> None:
        root = self.repaired(b'<materials><material shader="alphablend reset="Y"/></materials>', "missing closing quote")
        self.assertEqual(root[0].attrib, {"shader": "alphablend", "reset": "Y"})

    def test_missing_quote_before_the_tag_end_and_joined_attributes(self) -> None:
        root = self.repaired(b'<materials><material max-speed="0.50/></materials>', "missing closing quote")
        self.assertEqual(root[0].attrib, {"max-speed": "0.50"})
        root = self.repaired(b'<materials><material name="p.png"a="Y"b=""/></materials>', "missing space between attributes")
        self.assertEqual(root[0].attrib, {"name": "p.png", "a": "Y", "b": ""})

    def test_a_large_scene_is_repaired_too(self) -> None:
        raw = b'<scene><o a="1" a="1"/><!--' + b"x" * a.MAX_XML_BYTES + b"--></scene>"
        self.assertEqual(self.repaired(raw, "repeated attribute")[0].attrib, {"a": "1"})

    def test_encoding_header_quirks(self) -> None:
        latin = b'<?xml version="1.0" encoding="utf-8"?>\n<track designer="Jos\xe9"></track>'
        self.assertEqual(self.repaired(latin, "non-UTF-8 bytes").get("designer"), "Jos\u00e9")
        blank = b'\n\n<?xml version="1.0"?>\n<track name="x"></track>'
        self.assertEqual(self.repaired(blank, "blank lines before the declaration").get("name"), "x")

    def test_unclosed_material_tags_end_where_the_next_begins(self) -> None:
        raw = (
            b'<?xml version="1.0"?>\n<materials>\n  <material name="zip.png" shader="alphablend">\n'
            b'    <zipper duration="2"/>\n  <material name="wood.png" reset="Y"/>\n'
            b'      <particles base="smoke.xml"/>\n  </material>\n'
            b'  <material name="kart.png" colorizable="Y"\n</materials>\n'
        )
        root = self.repaired(raw, "unclosed material tags")
        mats = {m.get("name"): m for m in root.findall("material")}
        self.assertEqual(sorted(mats), ["kart.png", "wood.png", "zip.png"], "none is nested inside another")
        self.assertEqual([c.tag for c in mats["zip.png"]], ["zipper"])
        self.assertEqual(mats["wood.png"].get("reset"), "Y")
        self.assertEqual(len(mats["wood.png"]), 0, "a stray child after a self-closed material is not adopted")

    def test_a_missing_root_closing_tag_is_added(self) -> None:
        for raw in (
            b"<?xml version=\"1.0\"?>\n<materials>\n",
            b'<materials>\n  <material name="a.png"/>\n',
            b'<scene>\n  <default-start karts-per-row="2"/>\n<!-- end -->\n',
        ):
            out, fixes = a.repair_xml(raw)
            self.assertEqual(fixes, ["missing root closing tag"], raw)
            self.assertIn(ET.fromstring(out).tag, ("materials", "scene"))

    def test_irrlicht_readable_tag_slips_are_repaired(self) -> None:
        out, fixes = a.repair_xml(b'<scene><sky-box texture="a.jpg" <sh-texture="b.jpg"/></scene>')
        self.assertEqual(fixes, ["stray < before an attribute"])
        self.assertEqual(ET.fromstring(out)[0].get("sh-texture"), "b.jpg")
        out, fixes = a.repair_xml(b'<scene><object type="billboard">\n  </billboard><sun/></scene>')
        self.assertEqual(fixes, ["mismatched closing tag"])
        self.assertEqual([c.tag for c in ET.fromstring(out)], ["object", "sun"])

    def test_leftovers_after_the_root_are_dropped(self) -> None:
        out, fixes = a.repair_xml(b'<materials>\n <material name="a.png"/>\n</materials>\npng"/>\n</materials>\n')
        self.assertEqual(fixes, ["text after the root element"])
        self.assertEqual([m.get("name") for m in ET.fromstring(out)], ["a.png"])
        raw = b'<scene>\n</scene>\n<sun/>\n</scene>\n'  # STK would still read the sun
        self.assertEqual(a.repair_xml(raw), (raw, []))

    def test_truncated_and_corrupted_files_are_left_broken(self) -> None:
        for raw in (
            b'<materials>\n  <material name="a.png" colorizable="Y"',
            b'<materials>\n  <material name="a.png">\n',
            b'<scene>\n  <object>\n    <curve/>\n',
            b'<?xml version="1.0"?> encoding="utf-8"?>\n<graph><edge-loop from="0"',
            b'<materials>\x00\x00</materials>',
            b'<materials> garbage <material name="a.png"> </materials>',
            b"<scene><object></scene>",
        ):
            self.assertEqual(a.repair_xml(raw), (raw, []), raw)

    def test_a_valid_file_is_not_rewritten(self) -> None:
        raw = b'<?xml version="1.0"?>\n<scene></scene>\n'
        self.assertEqual(a.repair_xml(raw), (raw, []))

    def test_extracted_add_on_is_repaired_in_place_with_one_warning(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "t").mkdir()
            graph = Path(tmp) / "t" / "graph.xml"
            graph.write_bytes(b'<?xml version="1.0"?> encoding="utf-8"?><graph></graph>')
            warnings = a.repair_addon_xml(Path(tmp))
            self.assertEqual(warnings, [a.XML_REPAIR_WARNING + "graph.xml (malformed declaration)"])
            self.assertEqual(ET.parse(graph).getroot().tag, "graph")
            self.assertEqual(a.repair_addon_xml(Path(tmp)), [])

    def test_conversion_repairs_the_archive_before_reading_it(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            good, bad = Path(tmp) / "good.zip", Path(tmp) / "bad.zip"
            build_spm_kart_zip(good)
            with zipfile.ZipFile(good) as src, zipfile.ZipFile(bad, "w") as dst:
                for info in src.infolist():
                    body = src.read(info)
                    if info.filename.endswith("kart.xml"):
                        body = b'<?xml version="1.0"?> encoding="utf-8"?>\n' + body.split(b"?>", 1)[-1].lstrip()
                    dst.writestr(info.filename, body)
            addon = a.OnlineAddon("zoomer", "kart", "Zoomer", "Ada", 1, 7, "f", "", 0x141, "CC0", "", 1)
            res = a.convert_addon_zip(bad, addon, Path(tmp) / "work")
            self.assertTrue(res.ok, res.error)
            self.assertTrue(res.warnings and res.warnings[0].startswith(a.XML_REPAIR_WARNING), res.warnings)


class AbsentDecorativeProps(unittest.TestCase):
    """Props whose meshes the pinned stk-assets does not ship are skipped only when nothing solid is required."""

    SCENE = (
        '<scene><lod><group name="g_mascot"><static-object lod_group="g_mascot" model="mascot.spm" interaction="ghost"/>'
        '</group></lod>'
        '<static-object lod_instance="true" lod_group="g_mascot"/>'
        '<object model="mascot.spm" interaction="ghost"/>'
        '<static-object model="road_piece.spm"/>'
        '<library name="stklib_ghostly"/><library name="stklib_pinetree_c"/><library name="stklib_pinetree_c"/>'
        '<library name="stklib_bridge"/><library name="stklib_whole"/></scene>'
    )

    def make_library(self, assets: Path, name: str, interaction: str, ship: bool = False) -> None:
        lib = assets / "library" / name
        lib.mkdir(parents=True)
        (lib / "node.xml").write_text(f'<scene><static-object model="m.spm" interaction="{interaction}"/></scene>')
        if ship:
            (lib / "m.spm").write_bytes(b"SP")

    def test_only_ghost_and_listed_scenery_is_dropped(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            track, assets = Path(tmp) / "track", Path(tmp) / "assets"
            track.mkdir()
            (track / "scene.xml").write_text(self.SCENE)
            self.make_library(assets, "stklib_ghostly", "ghost")
            self.make_library(assets, "stklib_pinetree_c", "static")
            self.make_library(assets, "stklib_bridge", "static")
            self.make_library(assets, "stklib_whole", "ghost", ship=True)
            warnings = a.prune_absent_props(track, assets)
            root = ET.parse(track / "scene.xml").getroot()
            self.assertEqual([e.get("name") for e in root.iter("library")], ["stklib_bridge", "stklib_whole"])
            self.assertEqual([e.get("model") for e in root.findall("static-object")], ["road_piece.spm"],
                             "a solid mesh that is missing still fails the conversion")
            self.assertEqual(root.findall("object"), [])
            self.assertEqual(len(warnings), 1)
            self.assertIn("stklib_pinetree_c x2", warnings[0])
            self.assertNotIn("stklib_bridge", warnings[0])

    def test_nothing_changes_without_stk_assets_or_without_missing_props(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            track = Path(tmp)
            (track / "scene.xml").write_text('<scene><!-- keep --><library name="stklib_unknown"/></scene>')
            before = (track / "scene.xml").read_bytes()
            self.assertEqual(a.prune_absent_props(track, None), [])
            self.assertEqual(a.prune_absent_props(track, track / "assets"), [])
            self.assertEqual((track / "scene.xml").read_bytes(), before)


class BundledMeshLibraries(unittest.TestCase):
    """advanced-course ships stklib_blueRadioTower_a_main.spm but no node.xml, and stk-assets only has the green one."""

    SCENE = '<scene><library name="stklib_blueRadioTower_a" id="tower" xyz="58.73 1.58 -59.18" hpr="0 14.7 0"/></scene>'
    MODEL = "stklib_blueRadioTower_a_main.spm"

    def test_a_shipped_library_mesh_is_placed_with_its_sibling_collision(self) -> None:
        from tools.stk2rbx.track_scene import resolve_scene

        with tempfile.TemporaryDirectory() as tmp:
            track, assets = Path(tmp) / "track", Path(tmp) / "assets"
            track.mkdir()
            (assets / "library").mkdir(parents=True)
            (track / "scene.xml").write_text(self.SCENE)
            (track / self.MODEL).write_bytes(b"SP")
            scene = ET.fromstring(self.SCENE)
            before = resolve_scene(track, scene, assets / "library")
            self.assertEqual(before.library_children["stklib_blueRadioTower_a"], [], "the reported hole")
            warnings = a.rebuild_bundled_libraries(track, assets)
            self.assertEqual(warnings, [a.BUNDLED_LIBRARY_WARNING + "stklib_blueRadioTower_a"])
            after = resolve_scene(track, scene, assets / "library")
            (child,) = after.library_children["stklib_blueRadioTower_a"]
            self.assertEqual((child.model, child.interaction, child.collide, child.visual),
                             (self.MODEL, "static", "box", True))
            self.assertTrue((child.source_dir / self.MODEL).is_file())
            self.assertEqual(after.library_nodes[0]["pos_stk"], (58.73, 1.58, -59.18))
            self.assertEqual(a.rebuild_bundled_libraries(track, assets), [], "nothing left to rebuild")

    def test_an_existing_library_or_a_missing_mesh_is_left_alone(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            track, assets = Path(tmp) / "track", Path(tmp) / "assets"
            track.mkdir()
            (track / "scene.xml").write_text(self.SCENE)
            self.assertEqual(a.rebuild_bundled_libraries(track, assets), [], "no mesh in the archive")
            (track / self.MODEL).write_bytes(b"SP")
            real = assets / "library" / "stklib_blueRadioTower_a"
            real.mkdir(parents=True)
            (real / "node.xml").write_text("<scene/>")
            self.assertEqual(a.rebuild_bundled_libraries(track, assets), [], "stk-assets wins")
            self.assertFalse((track / "stklib_blueRadioTower_a").exists())


class AddonAuditClassifier(unittest.TestCase):
    """tools/stk2rbx/addon_audit.py: the IP / license / ToS verdict for an add-on that is not yet allowlisted."""

    @classmethod
    def setUpClass(cls) -> None:
        from tools.stk2rbx import addon_audit as au

        cls.au = au
        cls.blocklist = json.loads((REPO / "assets" / "addons_blocklist.json").read_text(encoding="utf-8"))

    def addon(self, **kw) -> a.OnlineAddon:
        base = dict(id="sand-run", type="track", name="Sand Run", designer="Ada", revision=1, format=7,
                    file=a.LIVE_DL_PREFIX + "x.zip", icon="", status=0x1 | 0x40 | 0x100, license="", description="Dunes",
                    size=100, rating=2.5)
        base.update(kw)
        return a.OnlineAddon(**base)

    def rec(self, license_text="License: CC-BY-SA 3.0", conv=None, names=None, **kw) -> dict:
        r = {"download": {"ok": True}, "license_text": license_text, "extra_text": "", "names": names or ["track.xml", "road.png"],
             "xml_name": "", "xml_designer": "",
             "conv": conv if conv is not None else {"ran": True, "ok": True, "kind": "track", "warnings": [], "script_free": True}}
        r.update(kw)
        return r

    _DEFAULT = object()

    def verdict(self, addon=None, rec=_DEFAULT):
        return self.au.decide(addon or self.addon(), self.rec() if rec is self._DEFAULT else rec, self.blocklist)

    # -- licenses
    def test_open_licenses_are_recognised_with_normalized_labels(self) -> None:
        cases = {
            "License: CC-BY-SA 3.0": "CC-BY-SA-3.0",
            "License: Creative Commons BY 3.0": "CC-BY-3.0",
            "License: GNU GPL v3": "GPL-3.0",
            "License: CC0": "CC0",
            "released under the Creative Commons Attribution 4.0 license": "CC-BY-4.0",
            "License: Expat": "MIT",
            "Textures are public domain": "CC0",
        }
        for text, label in cases.items():
            lic = self.au.classify_license(text)
            self.assertEqual(lic.state, "open", text)
            self.assertEqual(lic.label, label, text)

    def test_noncommercial_noderivatives_and_proprietary_licenses_are_restricted(self) -> None:
        for text in ("License: CC-BY-NC-SA 4.0", "License: CC BY-NC 3.0", "License: CC-BY-ND 4.0",
                     "Free for non-commercial use only", "All files: no derivatives allowed",
                     "Proprietary. Do not redistribute.", "License: CC-BY-SA 3.0\nFiles: tree.png\nLicense: CC-BY-NC 3.0"):
            self.assertEqual(self.au.classify_license(text).state, "restricted", text)

    def test_missing_or_unclear_licenses_need_review_not_a_pass(self) -> None:
        self.assertEqual(self.au.classify_license("").state, "missing")
        self.assertEqual(self.au.classify_license("   \n").state, "missing")
        self.assertEqual(self.au.classify_license("Made by me, do what you want").state, "unclear")
        self.assertEqual(self.au.classify_license("License: CC-BY-SA 3.0\nOriginal model by Kohda Games, permission granted").state, "unclear")
        self.assertEqual(self.au.classify_license("GPL v3. All rights reserved.").state, "unclear")
        # the standard MIT grant sentence is not "permission from a third party"
        self.assertEqual(self.au.classify_license("MIT License\nPermission is hereby granted, free of charge").state, "open")

    # -- IP / ToS keywords
    def test_keyword_screen_is_accent_punctuation_and_case_insensitive_whole_word(self) -> None:
        hard, soft = self.au.keyword_hits({"name": "Pokémon Stadium", "description": "PAC-MAN maze"}, self.blocklist)
        self.assertTrue(any("pokemon" in h for h in hard) and any("pac man" in h for h in hard), hard)
        hard, _ = self.au.keyword_hits({"name": "Ferrari-style Racer"}, self.blocklist)
        self.assertTrue(any("ferrari" in h for h in hard))
        for harmless in ("Seaside Village", "Marioneta Island", "Stratford Docks", "Kartoffel Hills"):
            self.assertEqual(self.au.keyword_hits({"name": harmless}, self.blocklist), ([], []), harmless)

    def test_nintendo_sega_anime_marque_movie_and_nsfw_terms_are_hard_blocks(self) -> None:
        for name in ("Mario Kart Circuit", "Sonic Zone", "Naruto Village", "Lamborghini Track", "Star Wars Hoth",
                     "FNAF Pizzeria", "Minecraft World", "NSFW Beach", "Hello Kitty Land", "Rainbow Road 64"):
            v = self.verdict(self.addon(name=name), None)
            self.assertEqual(v.bucket, self.au.BLOCKED, name)

    def test_borderline_themes_go_to_review_not_ready(self) -> None:
        for desc in ("A tribute to an old arcade game", "inspired by the Frozen lake", "Ford Mustang meetup"):
            v = self.verdict(self.addon(description=desc))
            self.assertEqual(v.bucket, self.au.REVIEW, desc)

    def test_ip_keyword_inside_the_archive_text_or_file_names_blocks(self) -> None:
        v = self.verdict(rec=self.rec(license_text="License: CC-BY-SA 3.0\nModel based on Sonic the Hedgehog"))
        self.assertEqual(v.bucket, self.au.BLOCKED)
        v = self.verdict(rec=self.rec(names=["track.xml", "mario_banner.png"]))
        self.assertEqual(v.bucket, self.au.BLOCKED)

    def test_everyday_words_only_flag_a_title_and_trademarks_go_to_review(self) -> None:
        # "link" in a License.txt, "windows" in a car's texture names and a Debian copyright header are not IP hits
        v = self.verdict(rec=self.rec(license_text="Format: Debian copyright 1.0\nSee link\nLicense: CC-BY-SA 3.0",
                                      names=["track.xml", "car_windows.png", "beetle_shell.png"]))
        self.assertEqual(v.bucket, self.au.READY, v.reasons)
        for name in ("Link", "Android Racer", "Mozilla Cup", "Accord"):
            self.assertEqual(self.verdict(self.addon(name=name)).bucket, self.au.REVIEW, name)
        self.assertEqual(self.verdict(self.addon(name="Richard Stallman"), None).bucket, self.au.BLOCKED)

    def test_logo_like_texture_names_need_review_and_sign_names_only_note(self) -> None:
        v = self.verdict(rec=self.rec(names=["track.xml", "Sponsor_logo.png"]))
        self.assertEqual(v.bucket, self.au.REVIEW)
        v = self.verdict(rec=self.rec(names=["track.xml", "start_banner.png", "road.png"]))
        self.assertEqual(v.bucket, self.au.READY)
        self.assertTrue(any("start_banner.png" in n for n in v.notes), v.notes)

    # -- conversion / verdict
    def test_clean_open_licensed_conversion_is_ready(self) -> None:
        v = self.verdict()
        self.assertEqual((v.bucket, v.reasons, v.license), (self.au.READY, [], "CC-BY-SA-3.0"))

    def test_failed_lap_walk_and_failed_conversion_are_blocked(self) -> None:
        conv = {"ran": True, "ok": False, "error": "ValueError: synthetic lap walk failed: lap walk ended on lap 0 of 2"}
        v = self.verdict(rec=self.rec(conv=conv))
        self.assertEqual(v.bucket, self.au.BLOCKED)
        self.assertIn("lap walk", v.reasons[0])

    def test_converter_limits_are_review_tagged_but_broken_content_stays_blocked(self) -> None:
        limits = ["ParseError: not well-formed (invalid token): line 1, column 30",
                  "FileNotFoundError: [Errno 2] No such file or directory: 'x.spm'",
                  "ValueError: visual mesh limits: Submesh_00: 32258 triangles exceeds 20000"]
        for err in limits:
            v = self.verdict(rec=self.rec(conv={"ran": True, "ok": False, "error": err}))
            self.assertEqual((v.bucket, v.tag), (self.au.REVIEW, self.au.CONVERTER_LIMIT), err)
        for err in ("ValueError: unsupported legacy kart mesh format (.b3d); only .spm karts convert",
                    "ValueError: track.b3d: expected 'BB3D' header",
                    "AssertionError: Submesh a.png: 4/4 triangles oppose vertex normals"):
            v = self.verdict(rec=self.rec(conv={"ran": True, "ok": False, "error": err}))
            self.assertEqual((v.bucket, v.tag), (self.au.BLOCKED, ""), err)
        # a converter limit never hides a content problem
        v = self.verdict(rec=self.rec(license_text="", conv={"ran": True, "ok": False, "error": limits[0]}))
        self.assertEqual((v.bucket, v.tag), (self.au.REVIEW, ""))

    def test_conversion_warnings_review_but_music_and_mover_notes_are_benign(self) -> None:
        benign = ["no verified STK music matches this add-on; the default music plays",
                  "3 animated track object(s) exported as TrackObjectWorld movers"]
        v = self.verdict(rec=self.rec(conv={"ran": True, "ok": True, "kind": "track", "warnings": benign, "script_free": True}))
        self.assertEqual(v.bucket, self.au.READY)
        warn = benign + ["unsupported scene features: particle emitter"]
        v = self.verdict(rec=self.rec(conv={"ran": True, "ok": True, "kind": "track", "warnings": warn, "script_free": True}))
        self.assertEqual(v.bucket, self.au.REVIEW)
        self.assertIn("unsupported scene features", v.reasons[0])

    def test_unconverted_missing_license_and_failed_download_never_pass(self) -> None:
        self.assertEqual(self.verdict(rec=self.rec(conv={"ran": False})).bucket, self.au.REVIEW)
        self.assertEqual(self.verdict(rec=self.rec(license_text="")).bucket, self.au.REVIEW)
        self.assertEqual(self.verdict(rec={"download": {"ok": False, "error": "HTTP 404"}}).bucket, self.au.REVIEW)
        self.assertEqual(self.verdict(rec=None).bucket, self.au.REVIEW)

    def test_open_license_without_the_upstream_dfsg_flag_is_a_note_not_a_demotion(self) -> None:
        v = self.verdict(self.addon(status=0x1 | 0x100))
        self.assertEqual(v.bucket, self.au.READY)
        self.assertTrue(any("DFSG" in n for n in v.notes), v.notes)

    def test_social_and_donation_mentions_are_review_not_a_block(self) -> None:
        for desc in ("video on YouTube", "support me on Patreon", "join our Discord"):
            self.assertEqual(self.verdict(self.addon(description=desc)).bucket, self.au.REVIEW, desc)

    def test_soccer_arena_and_kart_types_come_from_the_conversion(self) -> None:
        conv = {"ran": True, "ok": True, "kind": "soccer", "warnings": [], "script_free": True}
        self.assertEqual(self.verdict(rec=self.rec(conv=conv)).type, "soccer")
        self.assertEqual(self.verdict(self.addon(type="kart"), None).type, "kart")

    def test_restricted_license_blocks_even_when_everything_else_is_clean(self) -> None:
        v = self.verdict(rec=self.rec(license_text="License: CC-BY-NC-SA 4.0"))
        self.assertEqual(v.bucket, self.au.BLOCKED)

    def test_pool_skips_unapproved_allowlisted_and_published_and_report_has_counts_and_top_list(self) -> None:
        items = parsed()
        ledger = {"addons": [{"addonId": "addon_zoomer"}]}
        pool, skipped = self.au.pool_for_audit(items, ledger, {"addons": {"pit": {}}})
        ids = {x.id for x in pool}
        self.assertNotIn("zoomer", ids)
        self.assertNotIn("pit", ids)
        self.assertNotIn("beta-track", ids)
        self.assertGreaterEqual(skipped["unapproved"], 2)
        verdicts = [self.au.decide(x, None, self.blocklist) for x in pool]
        budget = self.au.catalog_budget(pool)
        text = self.au.build_report(verdicts, skipped, "file", len(items), budget, 0)
        self.assertIn("| track |", text)
        self.assertIn("Top 25 highest-rated Ready candidates", text)
        self.assertIn("Blocked / rejected", text)
        self.assertNotRegex(text, r"https?://|www\.")

    def test_catalog_budget_measures_real_entries_against_the_4_mib_limit(self) -> None:
        budget = self.au.catalog_budget(parsed())
        self.assertGreater(budget["avg_bytes"], 150)
        self.assertGreater(budget["fit_at_avg"], 1000)
        self.assertLessEqual(budget["avg_bytes"], budget["max_bytes"])

    def test_repair_and_omitted_prop_warnings_are_benign_but_noted(self) -> None:
        warn = [a.XML_REPAIR_WARNING + "graph.xml (malformed declaration)", a.PROP_OMITTED_WARNING + "stklib_konqi_a x1"]
        v = self.verdict(rec=self.rec(conv={"ran": True, "ok": True, "kind": "track", "warnings": warn, "script_free": True}))
        self.assertEqual((v.bucket, v.reasons), (self.au.READY, []))
        self.assertEqual([n for n in v.notes if n in warn], warn)

    def test_name_screen_reads_a_track_xml_the_converter_would_repair(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.zip"
            with zipfile.ZipFile(path, "w") as zf:
                zf.writestr("t/track.xml", '<?xml version="1.0"?> encoding="utf-8"?><track name="Mario Kart"></track>')
            facts = self.au.archive_facts(path)
            self.assertEqual(facts["xml_name"], "Mario Kart")
            v = self.verdict(rec=self.rec(xml_name=facts["xml_name"]))
            self.assertEqual(v.bucket, self.au.BLOCKED)

    def test_the_audit_never_edits_the_allowlist(self) -> None:
        src = (REPO / "tools" / "stk2rbx" / "addon_audit.py").read_text(encoding="utf-8")
        self.assertNotIn("addons_allowlist.json\", \"w", src)
        self.assertNotRegex(src, r"write_json\([^)]*allowlist")


class WaveThreePlaytestFixes(unittest.TestCase):
    def addon(self, upstream: str, kind: str = "track") -> a.OnlineAddon:
        return a.OnlineAddon(upstream, kind, upstream, "Ada", 1, 7, "f", "", 321, "CC0", "", 0)

    def test_water_surface_planes_have_no_collision(self) -> None:
        from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn
        from tools.stk2rbx.track_emit import collision_submeshes
        from tools.stk2rbx.track_profiles import get_profile

        verts, idx = build_box_geometry((0.0, 0.0, 0.0), (10.0, 1.0, 10.0), (0.0, 0.0, 0.0))
        with tempfile.TemporaryDirectory() as tmp:
            track = Path(tmp) / "pool"
            track.mkdir()
            write_spmn(track / "pool_track.spm", [SpmSubmesh(n, verts, idx) for n in ("bed.png", "sea2.png", "lava.png")])
            (track / "materials.xml").write_text(
                '<materials><material name="sea2.png" surface="Y" shader="displace"/>'
                '<material name="lava.png" surface="Y" reset="Y"/></materials>',
                encoding="utf-8",
            )
            scene = ET.fromstring('<scene><track model="pool_track.spm"/></scene>')
            textures = [m for _, m in collision_submeshes(track, scene, get_profile("pool"), None)]
        self.assertNotIn("sea2.png", textures, "STK drives through a water surface (track.cpp:L1088-L1095)")
        self.assertIn("bed.png", textures)
        self.assertIn("lava.png", textures, "a surface that rescues the kart keeps its trigger")

    def test_water_surface_is_drawn_clear(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "materials.xml").write_text(
                '<materials><material name="sea2.png" surface="Y" shader="displace"/>'
                '<material name="glass.png" shader="displace"/></materials>',
                encoding="utf-8",
            )
            ctx = a.VisualContext(root, None, REPO, a.ConversionResult(True, "addon_x", "track"))
            for tex in ("sea2.png", "glass.png"):
                sp = {"texture_1": tex, "part_name": tex, "size_studs": [10.0, 0.1, 10.0], "triangle_count": 2}
                ctx.add(sp, tex, [0.0, 0.0, 0.0], a.IDENTITY_MAT3)
        clear = [v["attrs"].get("SurfaceTransparency") for v in ctx.res.visuals]
        self.assertEqual(clear, [a.WATER_SURFACE_TRANSPARENCY, None])

    def test_sand_playground_lap_line_reaches_higher_without_moving(self) -> None:
        line = {"id": 0, "kind": "lap", "otherIds": [1], "sameGroup": [0], "p1": (1.0, 2.0, 3.0), "p2": (4.0, 2.0, 3.0)}
        check = {**line, "id": 1, "kind": "activate"}
        report = {
            "voidResetYMeters": -10, "startTransforms": [], "minimapBounds": {}, "drivelineQuadCenters": [],
            "checkpoints": [line, check],
        }
        out = a.report_to_track_data(report, self.addon("sand-playground"), None, "", None)["checkpoints"]
        self.assertEqual(out[0]["overHeight"], 20.0)
        self.assertEqual(out[0]["p1"], {"x": 1.0, "y": 2.0, "z": 3.0})
        self.assertNotIn("overHeight", out[1])
        other = a.report_to_track_data(report, self.addon("sand-run"), None, "", None)["checkpoints"]
        self.assertNotIn("overHeight", other[0])

    def test_fan_updrafts_go_last_and_name_the_box_they_replace(self) -> None:
        data = {"trackObjects": [{"id": "Air", "kind": "mover"}, {"id": "blades", "kind": "visual"}]}
        a.apply_updrafts("fan", data)
        self.assertEqual([o["id"] for o in data["trackObjects"]], ["Air", "blades", "updraft_1", "updraft_2"])
        for zone in data["trackObjects"][2:]:
            # `visual`, so code without updrafts gives it no contact and keeps the box it already had
            self.assertEqual((zone["kind"], zone["updraft"], zone["replaces"]), ("visual", True, "Air"))
            x, half_x = abs(zone["pos"][0]), zone["half"][0]
            self.assertAlmostEqual(x - half_x, 27.6, places=6)  # the pit under the grate (air.spm)
            self.assertAlmostEqual(x + half_x, 45.0, places=6)
            self.assertGreater(zone["accel"], 9.80665, "weaker than gravity would lift nothing")
        untouched = {"trackObjects": [{"id": "Air"}]}
        a.apply_updrafts("tiny", untouched)
        self.assertEqual(untouched["trackObjects"], [{"id": "Air"}])

    def test_fan_has_a_committed_thumbnail_that_replaces_the_screenshot(self) -> None:
        rule = json.loads((REPO / "assets" / "addons_allowlist.json").read_text(encoding="utf-8"))["addons"]["fan"]
        self.assertTrue(rule["skip_icon"])
        self.assertTrue((REPO / rule["icon_file"]).read_bytes().startswith(b"\x89PNG"))
        addon = self.addon("fan")
        cls = a.classify([addon], {"addons": []}, {"addons": {"fan": rule}}, BLOCKLIST)
        self.assertEqual((cls[0].skip_icon, cls[0].icon_file), (True, rule["icon_file"]))

    def test_tall_kart_shift_and_tyre_clearance(self) -> None:
        report = {"body_driver_combined_bounds_studs": {"truncated_3dp": [0.712, 1.102, 1.188]}}
        self.assertAlmostEqual(a._kart_hitbox(report)["cogShiftY"], 0.6 * 1.188 / 2, places=3)
        visuals = [
            {"center": [0.0, 0.0746, 0.4], "size": [0.1, 0.26, 0.26], "attrs": {"KartRole": "wheel", "LocalPosY": 0.0746, "WheelOriginY": 0.0746}},
            {"center": [0.0, 0.5, 0.0], "size": [0.7, 1.0, 1.1], "attrs": {"KartRole": "body", "LocalPosY": 0.5}},
        ]
        lift = a.lift_to_wheel_clearance(visuals)
        self.assertAlmostEqual(lift, 0.13 - 0.0746)
        self.assertAlmostEqual(visuals[0]["center"][1] - 0.13, 0.0)
        self.assertAlmostEqual(visuals[1]["attrs"]["LocalPosY"], 0.5 + lift)
        self.assertAlmostEqual(visuals[0]["attrs"]["WheelOriginY"], 0.0746 + lift)
        self.assertEqual(a.lift_to_wheel_clearance(visuals), 0.0, "already clear: nothing moves")

    def test_nul_padded_spm_texture_is_trimmed_and_uploaded(self) -> None:
        from tools.stk2rbx.kart_emit import read_spm_mesh
        from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "blackhole"
            root.mkdir()
            (root / "kart.xml").write_text(
                '<kart name="The Black Hole" version="3" model-file="hole.spm" type="heavy" rgb="0 0 0"/>',
                encoding="utf-8",
            )
            verts, idxs = build_box_geometry((0.0, 0.1, 0.0), (0.6, 0.05, 0.6))
            spm_path = root / "hole.spm"
            write_spmn(spm_path, [SpmSubmesh("hole.png", verts, idxs)])
            raw = spm_path.read_bytes()
            # Replace b"\x08hole.png" with b"\x0chole.png\x00\x00\x00\x00" (NUL-padded C string inside SPM)
            patched = raw.replace(b"\x08hole.png", b"\x0chole.png\x00\x00\x00\x00", 1)
            self.assertNotEqual(raw, patched)
            spm_path.write_bytes(patched)
            (root / "hole.png").write_bytes(b"\x89PNG\r\n\x1a\n")
            parsed_spm = read_spm_mesh(spm_path)
            self.assertEqual(parsed_spm.submeshes[0].texture_1, "hole.png")
            zpath = Path(tmp) / "hole.zip"
            with zipfile.ZipFile(zpath, "w") as zf:
                for f in root.iterdir():
                    zf.write(f, f"hole/{f.name}")
            addon = a.OnlineAddon(
                id="the-black-hole", type="kart", name="The Black Hole", designer="d",
                revision=1, format=1, file="", icon="", status=a.AS_APPROVED | a.AS_LATEST,
                license="CC-BY-SA-4.0", description="", size=1,
            )
            res = a.convert_addon_zip(zpath, addon, Path(tmp) / "work", repo_root=REPO)
            self.assertTrue(res.ok, res.error)
            self.assertEqual([Path(t).name for t in res.textures], ["hole.png"])
            rbxmx = a.emit_addon_rbxmx(res, addon, {"textures": {"hole.png": "999001"}, "meshes": {"Body_0": "999002"}})
            import base64
            import xml.etree.ElementTree as ET

            root_xml = ET.fromstring(rbxmx)
            attrs_b64 = root_xml.find(".//Item[@class='Part']/Properties/BinaryString[@name='AttributesSerialize']").text
            attrs_raw = base64.b64decode(attrs_b64)
            self.assertIn(b"hole.png", attrs_raw)
            self.assertIn(b"999001", attrs_raw)

    def test_addon_kart_reuses_base_and_cc0_textures_and_splits_multi_texture_wheels(self) -> None:
        from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "oldcar"
            root.mkdir()
            (root / "kart.xml").write_text(
                '<kart name="Old car" version="3" model-file="old.spm" type="heavy">'
                "<wheels>"
                '<front-left position="-0.23 0.08 0.41" model="wl.spm"/>'
                '<front-right position="0.23 0.08 0.41" model="wl.spm"/>'
                '<rear-left position="-0.23 0.08 -0.42" model="wl.spm"/>'
                '<rear-right position="0.23 0.08 -0.42" model="wl.spm"/>'
                "</wheels></kart>",
                encoding="utf-8",
            )
            body = [
                SpmSubmesh("stklib_oldcar_a.png", *build_box_geometry((0.0, 0.25, 0.0), (0.5, 0.3, 1.3))),
                SpmSubmesh("stk_darkGrayMetal_a.png", *build_box_geometry((0.0, 0.1, 0.0), (0.5, 0.1, 1.0))),
                SpmSubmesh("stk_headLight_a.png", *build_box_geometry((0.0, 0.2, 0.6), (0.4, 0.06, 0.02))),
            ]
            wheel = [
                SpmSubmesh("stk_blueTurbine_a.png", *build_box_geometry((0.0, 0.0, 0.0), (0.01, 0.12, 0.12))),
                SpmSubmesh("stk_greyMetal_a.png", *build_box_geometry((0.0, 0.0, 0.0), (0.02, 0.04, 0.04))),
                SpmSubmesh("stkflag_leatherPatern_a.png", *build_box_geometry((0.0, 0.0, 0.0), (0.06, 0.17, 0.17))),
            ]
            write_spmn(root / "old.spm", body)
            write_spmn(root / "wl.spm", wheel)
            zpath = Path(tmp) / "old.zip"
            with zipfile.ZipFile(zpath, "w") as zf:
                for f in root.iterdir():
                    zf.write(f, f"oldcar/{f.name}")
            addon = a.OnlineAddon(
                id="old-car", type="kart", name="Old car", designer="d",
                revision=1, format=1, file="", icon="", status=a.AS_APPROVED | a.AS_LATEST,
                license="CC-BY-SA-4.0", description="", size=1,
            )
            res = a.convert_addon_zip(zpath, addon, Path(tmp) / "work", repo_root=REPO)
            self.assertTrue(res.ok, res.error)
            self.assertEqual(res.warnings, [])
            for v in res.visuals:
                self.assertTrue(str(v["attrs"].get("TextureImageId", "")).isdigit(), f"{v['name']} missing TextureImageId")
            fl = [v for v in res.visuals if v["attrs"].get("WheelSlot") == "front-left"]
            self.assertEqual(len(fl), 3, "multi-texture wheel splits into 3 material chunks")
            self.assertEqual(fl[0]["name"], "WheelFrontLeft")

    def test_speed_weighted_object_applies_scale_and_rotation(self) -> None:
        from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "kikiswo"
            root.mkdir()
            (root / "kart.xml").write_text(
                '<kart name="Kiki" version="3" model-file="body.spm" type="medium">'
                "<speed-weighted-objects>"
                '<object position="0.23 0.22 -0.41" rotation="0 -165 90" scale="0.08 0.04 0.08" speed-factor="5" model="gear.spm"/>'
                "</speed-weighted-objects></kart>",
                encoding="utf-8",
            )
            write_spmn(root / "body.spm", [SpmSubmesh("kart.png", *build_box_geometry((0.0, 0.25, 0.0), (0.7, 0.4, 1.2)))])
            write_spmn(root / "gear.spm", [SpmSubmesh("kart.png", *build_box_geometry((0.0, 0.0, 0.0), (1.6, 0.4, 1.6)))])
            (root / "kart.png").write_bytes(b"\x89PNG\r\n\x1a\n")
            zpath = Path(tmp) / "kiki.zip"
            with zipfile.ZipFile(zpath, "w") as zf:
                for f in root.iterdir():
                    zf.write(f, f"kikiswo/{f.name}")
            addon = a.OnlineAddon(
                id="kiki-test", type="kart", name="Kiki", designer="d",
                revision=1, format=1, file="", icon="", status=a.AS_APPROVED | a.AS_LATEST,
                license="GPL-2.0+", description="", size=1,
            )
            res = a.convert_addon_zip(zpath, addon, Path(tmp) / "work", repo_root=REPO)
            self.assertTrue(res.ok, res.error)
            self.assertLess(res.metadata["kartData"]["dims"]["width"], 0.8)
            gear = next(v for v in res.visuals if v["name"] == "Body_1")
            self.assertLess(max(gear["size"]), 0.2)

    @unittest.skipUnless(
        (REPO / "build" / "wave5_preview" / "kiki--cyber-squirrel-" / "kiki--cyber-squirrel-.zip").is_file()
        and (REPO / "build" / "wave5_preview" / "old-car" / "old-car.zip").is_file()
        and (REPO / "build" / "wave5_preview" / "_dropped" / "the-black-hole" / "x").is_dir(),
        "wave5_preview fixtures not present",
    )
    def test_wave5_preview_karts_convert_cleanly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            kiki_res = a.convert_addon_zip(
                REPO / "build" / "wave5_preview" / "kiki--cyber-squirrel-" / "kiki--cyber-squirrel-.zip",
                a.OnlineAddon(id="kiki--cyber-squirrel-", type="kart", name="Kiki", designer="d", revision=3, format=1, file="", icon="", status=a.AS_APPROVED | a.AS_LATEST, license="GPL-2.0+", description="", size=1),
                Path(tmp) / "kiki",
                repo_root=REPO,
            )
            self.assertTrue(kiki_res.ok, kiki_res.error)
            self.assertLess(kiki_res.metadata["kartData"]["dims"]["width"], 0.8)

            old_res = a.convert_addon_zip(
                REPO / "build" / "wave5_preview" / "old-car" / "old-car.zip",
                a.OnlineAddon(id="old-car", type="kart", name="Old car", designer="d", revision=1, format=1, file="", icon="", status=a.AS_APPROVED | a.AS_LATEST, license="CC-BY-SA-4.0", description="", size=1),
                Path(tmp) / "old",
                repo_root=REPO,
            )
            self.assertTrue(old_res.ok, old_res.error)
            self.assertEqual(old_res.warnings, [])
            for v in old_res.visuals:
                self.assertTrue(str(v["attrs"].get("TextureImageId", "")).isdigit())

            bh_res = a.ConversionResult(ok=False, addon_id="addon_the_black_hole", kind="kart", work_dir=tmp)
            a._convert_kart(
                REPO / "build" / "wave5_preview" / "_dropped" / "the-black-hole" / "x",
                a.OnlineAddon(id="the-black-hole", type="kart", name="The Black Hole", designer="d", revision=1, format=1, file="", icon="", status=a.AS_APPROVED | a.AS_LATEST, license="CC-BY-SA-4.0", description="", size=1),
                bh_res,
                Path(tmp) / "bh",
                repo_root=REPO,
            )
            self.assertEqual([Path(t).name for t in bh_res.textures], ["hole.png"])


class CustomIconsAndSpellLab(unittest.TestCase):
    """Studio-captured thumbnails replace upstream screenshots that show the STK-logo puck (`icon_file`, the override
    `fan` already used), and the Spell Lab converter output: movers that run before GO and script-driven warp pads."""

    SOCCER_ICON_IDS = ("air-hockey", "huge", "mega-puck")

    def allow(self) -> dict:
        return json.loads((REPO / "assets" / "addons_allowlist.json").read_text(encoding="utf-8"))["addons"]

    def addon(self, upstream: str) -> a.OnlineAddon:
        return a.OnlineAddon(upstream, "soccer", upstream, "Ada", 1, 7, "f", "", 321, "CC0", "", 0)

    def test_soccer_fields_name_a_committed_clean_icon_file(self) -> None:
        allow = self.allow()
        for aid in self.SOCCER_ICON_IDS:
            rule = allow[aid]
            self.assertTrue(rule["skip_icon"], aid)  # the archive screenshot (STK puck) is never uploaded
            self.assertEqual(rule["icon_file"], f"assets/addon_icons/{aid}.png")
            data = (REPO / rule["icon_file"]).read_bytes()
            self.assertTrue(data.startswith(b"\x89PNG\r\n\x1a\n"), aid)
            width, height = struct.unpack(">II", data[16:24])
            self.assertGreaterEqual(min(width, height), 512, aid)
            self.assertLess(len(data), 2_000_000, aid)

    def test_icon_file_beats_skip_icon_and_the_archive_screenshot(self) -> None:
        import argparse
        import os
        from unittest.mock import patch

        for aid in self.SOCCER_ICON_IDS:
            result, addon = make_sample_conversion()
            result.kind = "soccer"
            result.icon_path = "archive-screenshot-with-stk-puck.png"
            rules = {"addons": {addon.id: dict(self.allow()[aid])}}
            cls = a.classify([addon], {"addons": []}, rules, BLOCKLIST)
            self.assertEqual(cls[0].icon_file, f"assets/addon_icons/{aid}.png")
            args = argparse.Namespace(dry_run=False, push_datastore=False)
            env = {"ROBLOX_OPEN_CLOUD_API_KEY": "k", "ROBLOX_UNIVERSE_ID": "1"}
            with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, env), patch.object(
                a, "_upload_addon", side_effect=RuntimeError("stop")
            ) as up:
                # A scratch repo root: publish() writes the ledger and catalog under it.
                fake = Path(tmp)
                (fake / "assets" / "addon_icons").mkdir(parents=True)
                (fake / "assets" / "addon_icons" / f"{aid}.png").write_bytes((REPO / f"assets/addon_icons/{aid}.png").read_bytes())
                a.publish(args, fake, cls, {addon.roblox_id: result}, {"addons": []})
                uploaded = Path(up.call_args.args[2].icon_path)
                self.assertEqual(uploaded, fake / "assets" / "addon_icons" / f"{aid}.png")
            self.assertNotIn("archive-screenshot", str(uploaded))

    def test_a_missing_icon_file_fails_instead_of_uploading_the_archive_screenshot(self) -> None:
        import argparse
        import os
        from unittest.mock import patch

        result, addon = make_sample_conversion()
        result.kind = "soccer"
        result.icon_path = "archive-screenshot-with-stk-puck.png"
        rules = {"addons": {addon.id: {"tos_verified": True, "skip_icon": True, "icon_file": "assets/addon_icons/nope.png"}}}
        cls = a.classify([addon], {"addons": []}, rules, BLOCKLIST)
        args = argparse.Namespace(dry_run=False, push_datastore=False)
        env = {"ROBLOX_OPEN_CLOUD_API_KEY": "k", "ROBLOX_UNIVERSE_ID": "1"}
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, env), patch.object(a, "_upload_addon") as up:
            a.publish(args, Path(tmp), cls, {addon.roblox_id: result}, {"addons": []})
            up.assert_not_called()

    def test_teleport_spots_follow_scripting_as_to_the_spot_object(self) -> None:
        from tools.stk2rbx import track_scene as ts

        script = (
            "bool isForward(Track::TrackObject@ obj)\n{\n    return true;\n}\n\n"
            "void warpKart(int idKart, const string libraryInstance, const string obj_id) {\n"
            "\tVec3 position;\n"
            '\tposition = Track::getTrackObject("", "SpotWarp").getCenterPosition();\n'
            "\tKart::teleportExact(idKart, position);\n}\n\n"
            "void onlyLogs(int idKart, const string libraryInstance, const string obj_id) {\n"
            '\tGUI::displayStaticMessage("hi", 3.0);\n}\n'
        )
        scene = (
            '<scene><object id="SpotWarp" type="animation" xyz="120.99 114.50 -123.12" model="s.spm"/>'
            '<object id="Warper" type="movable" xyz="130.96 112.65 -161.14" model="w.spm" on-kart-collision="warpKart"/>'
            '<object id="Logger" type="movable" xyz="0 0 0" model="w.spm" on-kart-collision="onlyLogs"/></scene>'
        )
        with tempfile.TemporaryDirectory() as tmp:
            track = Path(tmp)
            (track / "scripting.as").write_text(script, encoding="utf-8")
            (track / "scene.xml").write_text(scene, encoding="utf-8")
            self.assertEqual(ts.teleport_spots(track), {"warpKart": [120.99, 114.5, -123.12]})
            self.assertEqual(ts.teleport_spots(Path(tmp) / "missing"), {})

    def test_spell_lab_conversion_exports_pad_targets_and_pre_go_movers(self) -> None:
        track_data = {
            "trackObjects": [
                {"id": "Cylinder", "kind": "mover", "curves": [{"channel": "LocY"}]},
                {"id": "Cylinder.006", "kind": "movable", "teleportTo": [120.99, 114.5, -123.12]},
                {"id": "Other", "kind": "mover"},
            ]
        }
        a.apply_movers_run_before_go("spell-lab", track_data)
        flags = {o["id"]: o.get("runBeforeGo") for o in track_data["trackObjects"]}
        self.assertEqual(flags, {"Cylinder": True, "Cylinder.006": None, "Other": None})
        other = {"trackObjects": [{"id": "M", "kind": "mover", "curves": [{"channel": "LocY"}]}]}
        a.apply_movers_run_before_go("some-other-track", other)
        self.assertNotIn("runBeforeGo", other["trackObjects"][0])


class SpellLabRampPrisms(unittest.TestCase):
    """spell-lab's climb: a solid-slab road leaves an end cap at every segment joint, and the prism of that cap (a 0.12
    deep box with a flat top) stood above the steep surface falling away behind it."""

    SLOPE = 50.0
    THICKNESS = 0.5

    def _slab(self) -> dict:
        """A closed slab, 12 wide, 3 long, rising along +z at SLOPE degrees; the caps stand at z = 0 and z = 3."""
        import math

        tan = math.tan(math.radians(self.SLOPE))
        top = [(-6.0, 0.0, 0.0), (6.0, 0.0, 0.0), (6.0, 3 * tan, 3.0), (-6.0, 3 * tan, 3.0)]
        corners = top + [(x, y - self.THICKNESS, z) for x, y, z in top]
        centre = [sum(c[i] for c in corners) / 8 for i in range(3)]
        quads = [(0, 1, 2, 3), (4, 7, 6, 5), (0, 4, 5, 1), (3, 2, 6, 7), (0, 3, 7, 4), (1, 5, 6, 2)]
        tris: list[int] = []
        for quad in quads:
            p = [corners[k] for k in quad]
            u = [p[1][i] - p[0][i] for i in range(3)]
            w = [p[2][i] - p[0][i] for i in range(3)]
            n = [u[1] * w[2] - u[2] * w[1], u[2] * w[0] - u[0] * w[2], u[0] * w[1] - u[1] * w[0]]
            outward = sum(n[i] * (p[0][i] - centre[i]) for i in range(3)) > 0
            order = quad if outward else quad[::-1]
            tris += [order[0] + 1, order[1] + 1, order[2] + 1, order[0] + 1, order[2] + 1, order[3] + 1]
        return {
            "material": "road.png",
            "materialStem": "road",
            "center": [0.0, 0.0, 0.0],
            "verts": [round(v, 6) for c in corners for v in c],
            "tris": tris,
        }

    def _ridge(self, prisms: list) -> float:
        """Greatest height of any prism vertex above the ramp surface at its own z."""
        import math

        tan = math.tan(math.radians(self.SLOPE))
        worst = 0.0
        for prism in prisms:
            verts, centre = prism["verts"], prism["center"]
            for i in range(0, len(verts), 3):
                y, z = verts[i + 1] + centre[1], verts[i + 2] + centre[2]
                worst = max(worst, y - z * tan)
        return worst

    def test_default_cap_prisms_stand_above_a_steep_ramp(self) -> None:
        from tools.stk2rbx.collision_prisms import convex_prisms

        self.assertGreater(self._ridge(convex_prisms(self._slab())), 0.12, "control: the old depth makes a ridge")

    def test_thin_upright_prisms_cut_the_ridge_and_leave_the_surface_alone(self) -> None:
        from tools.stk2rbx.collision_prisms import convex_prisms

        slab = self._slab()
        thin = convex_prisms(slab, upright_depth=0.02)
        self.assertLess(self._ridge(thin), 0.001, "a thin upright prism cannot stand above the surface")
        self.assertEqual(len(thin), len(convex_prisms(slab)), "no face is dropped")

        def highest(prism: dict) -> float:
            return round(max(prism["verts"][i + 1] for i in range(0, len(prism["verts"]), 3)) + prism["center"][1], 3)

        # The road surface (the prism of the sloped top face) is exactly where it was: only upright patches change.
        self.assertEqual(max(highest(p) for p in convex_prisms(slab)), max(highest(p) for p in thin))

    def test_only_spell_lab_road_materials_get_thin_upright_prisms(self) -> None:
        from unittest import mock

        slab = self._slab()
        centres = [{"x": 0.0, "y": 0.0, "z": 0.0}]
        road = {"road.png": {"hasGravity": True}}
        with mock.patch.object(a, "_chunk_chords_intrude_corridor", return_value=True):
            spell = a.split_curved_collision("spell-lab", [slab], road, centres)
            other_addon = a.split_curved_collision("some-other-track", [slab], road, centres)
            not_road = a.split_curved_collision("spell-lab", [slab], {"road.png": {}}, centres)
        self.assertLess(self._ridge(spell), 0.001)
        self.assertGreater(self._ridge(other_addon), 0.12)
        self.assertGreater(self._ridge(not_road), 0.12)
        self.assertEqual(a.ADDON_PRISM_ROAD_UPRIGHT_DEPTH["spell-lab"], 0.02)

    def _upright_normals(self, prisms: list) -> list:
        """Horizontal facing (x, z) of every prism whose largest face stands upright."""
        import math

        found = []
        for prism in prisms:
            verts, centre, tris = prism["verts"], prism["center"], prism["tris"]
            pts = [tuple(verts[i + k] + centre[k] for k in range(3)) for i in range(0, len(verts), 3)]
            best = None
            for i in range(0, len(tris), 3):
                p0, p1, p2 = (pts[k - 1] for k in tris[i : i + 3])
                u = [p1[k] - p0[k] for k in range(3)]
                w = [p2[k] - p0[k] for k in range(3)]
                n = [u[1] * w[2] - u[2] * w[1], u[2] * w[0] - u[0] * w[2], u[0] * w[1] - u[1] * w[0]]
                size = math.sqrt(sum(c * c for c in n))
                if best is None or size > best[0]:
                    best = (size, n)
            size, n = best
            if abs(n[1]) / size < 0.3:
                flat = math.hypot(n[0], n[2])
                found.append((round(abs(n[0]) / flat, 2), round(abs(n[2]) / flat, 2)))
        return found

    def test_zipper_slab_end_caps_are_dropped_and_its_sides_kept(self) -> None:
        # Road heading: the driveline runs along sim -z, which is +z here (the slab rises along +z).
        centres = [{"x": 0.0, "y": 0.0, "z": 0.0}, {"x": 0.0, "y": 0.0, "z": -3.0}]
        slab = self._slab()
        zipper = a.split_curved_collision("spell-lab", [slab], {"road.png": {"isZipper": True}}, centres)
        faces = self._upright_normals(zipper)
        self.assertTrue(faces, "the slab sides are still there")
        self.assertTrue(all(x > 0.9 for x, z in faces), f"only faces across the road remain: {faces}")
        plain = a.split_curved_collision("spell-lab", [slab], {"road.png": {"hasGravity": True}}, centres)
        road_faces = self._upright_normals(plain) if plain != [slab] else [(0.0, 1.0)]
        self.assertTrue(any(z > 0.9 for _, z in road_faces), "a road keeps its end faces: only zipper bands drop them")
        other = a.split_curved_collision("some-other-track", [slab], {"road.png": {"isZipper": True}}, centres)
        other_faces = self._upright_normals(other) if other != [slab] else [(0.0, 1.0)]
        self.assertTrue(any(z > 0.9 for _, z in other_faces), "another add-on's zipper keeps its end faces")

    def test_road_cap_filter_tells_a_cap_from_a_side(self) -> None:
        is_cap = a.road_cap_filter([{"x": 0.0, "z": 0.0}, {"x": 0.0, "z": -10.0}], 1.0)
        assert is_cap is not None
        self.assertTrue(is_cap((0.0, 0.0, 1.0), (0.0, 0.0, 3.0), 0.5), "faces along the road")
        self.assertFalse(is_cap((1.0, 0.0, 0.0), (0.0, 0.0, 3.0), 0.5), "faces across it")
        self.assertFalse(is_cap((0.0, 0.0, 1.0), (0.0, 0.0, 3.0), 2.0), "too tall for a slab cap")
        self.assertFalse(is_cap((0.0, 0.0, 1.0), (40.0, 0.0, 3.0), 0.5), "nowhere near the driveline")

    def test_spell_lab_road_chunks_on_the_climb_become_exact_prisms(self) -> None:
        from unittest import mock

        slab = {**self._slab(), "center": [0.0, 0.0, 50.0]}
        off_ramp = {**self._slab(), "center": [0.0, 0.0, 400.0]}
        road = {"road.png": {"hasGravity": True}}
        with mock.patch.object(a, "_chunk_chords_intrude_corridor", return_value=False):
            on = a.split_curved_collision("spell-lab", [slab], road, [])
            off = a.split_curved_collision("spell-lab", [off_ramp], road, [])
            other = a.split_curved_collision("some-other-track", [slab], road, [])
            not_road = a.split_curved_collision("spell-lab", [slab], {"road.png": {}}, [])
        self.assertGreater(len(on), 1, "split into prisms")
        self.assertEqual(off, [off_ramp], "outside the climb it stays one chunk")
        self.assertEqual(other, [slab], "other add-ons are untouched")
        self.assertEqual(not_road, [slab], "only drivable materials")

    def test_spell_lab_checkered_band_strips_lose_their_end_faces_too(self) -> None:
        centres = [{"x": 0.0, "y": 0.0, "z": 0.0}, {"x": 0.0, "y": 0.0, "z": -3.0}]
        strip = {**self._slab(), "material": "stkflag_yellowCheckBoard_a.png", "materialStem": "stkflag_yellowCheckBoard_a"}
        mats = {"stkflag_yellowcheckboard_a.png": {}}
        spell = a.split_curved_collision("spell-lab", [strip], mats, centres)
        faces = self._upright_normals(spell)
        self.assertGreater(len(spell), 1, "the strip becomes exact prisms")
        self.assertTrue(all(x > 0.9 for x, z in faces), f"only faces across the road remain: {faces}")
        self.assertTrue(a._is_spell_lab_band("stkflag_yellowcheckboard_a.png", {}))
        self.assertFalse(a._is_spell_lab_band("sl_floorc.jpg", {"hasGravity": True}))


if __name__ == "__main__":
    unittest.main()
