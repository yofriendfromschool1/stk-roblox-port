# SPDX-License-Identifier: GPL-3.0-or-later
"""Orientation of the offline kart icon renderer. Its predecessor drew every icon mirrored and seen from underneath.

A synthetic kart in Roblox space (+Y up, the nose at -Z, so its right-hand side is +X) with one colour per face, written
by the converter's own GLB writer.
"""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path
from typing import Optional

from tools.stk2rbx import render_kart_icon as icon
from tools.stk2rbx.kart_emit import GlbNodeSpec, RbxSubmeshGeom, write_glb_scene
from tools.stk2rbx.substitute_textures import Pixel, read_png, write_png

REPO = Path(__file__).resolve().parents[2]
SIZE = 64
COLOURS = {
    "nose": (220, 30, 30),
    "tail": (30, 30, 220),
    "right": (30, 200, 30),
    "left": (230, 140, 20),
    "top": (230, 230, 30),
    "belly": (210, 40, 210),
}
# face name -> corners (top-left, top-right, bottom-right, bottom-left as seen from outside that face)
FACES = {
    "nose": [(1, 1, -1), (-1, 1, -1), (-1, -1, -1), (1, -1, -1)],
    "tail": [(-1, 1, 1), (1, 1, 1), (1, -1, 1), (-1, -1, 1)],
    "right": [(1, 1, 1), (1, 1, -1), (1, -1, -1), (1, -1, 1)],
    "left": [(-1, 1, -1), (-1, 1, 1), (-1, -1, 1), (-1, -1, -1)],
    "top": [(-1, 1, -1), (1, 1, -1), (1, 1, 1), (-1, 1, 1)],
    "belly": [(-1, -1, 1), (1, -1, 1), (1, -1, -1), (-1, -1, -1)],
}


def quad(texture: str, corners: list[tuple[float, float, float]]) -> RbxSubmeshGeom:
    lo = tuple(min(c[i] for c in corners) for i in range(3))
    hi = tuple(max(c[i] for c in corners) for i in range(3))
    return RbxSubmeshGeom(
        texture_1=texture,
        texture_2="",
        positions_studs=[tuple(float(v) for v in c) for c in corners],
        normals_rbx=[(0.0, 1.0, 0.0)] * 4,
        uv1=[(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)],
        indices_rbx=[0, 1, 2, 0, 2, 3],
        bbox_min_studs=lo,
        bbox_max_studs=hi,
    )


class Scene:
    """A temp folder with a GLB and its solid-colour (or given) textures."""

    def __init__(self, parts: list[RbxSubmeshGeom], textures: dict[str, list[Pixel]]) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.folder = Path(self.tmp.name)
        for name, px in textures.items():
            side = int(len(px) ** 0.5)
            write_png(self.folder / f"{name}.png", side, side, px)
        self.glb = self.folder / "kart_assembly.glb"
        write_glb_scene([GlbNodeSpec("body", (0.0, 0.0, 0.0), parts)], self.glb)

    def render(self, yaw: float, elevation: float) -> list[Pixel]:
        return icon.render(self.glb, self.folder, yaw, elevation, size=SIZE, supersample=2, outline_px=2)


def cube() -> Scene:
    return Scene(
        [quad(f"{name}.png", corners) for name, corners in FACES.items()],
        {name: [(*rgb, 255)] * 4 for name, rgb in COLOURS.items()},
    )


def face_at(pixel: Pixel) -> Optional[str]:
    """Which face a lit pixel belongs to (lighting scales a colour but keeps its hue)."""
    r, g, b, a = pixel
    if a < 255 or min(r, g, b) > 200:
        return None
    top = max(r, g, b, 1)
    return min(COLOURS, key=lambda n: sum((v / top - c / max(COLOURS[n])) ** 2 for v, c in zip((r, g, b), COLOURS[n])))


def seen(pixels: list[Pixel]) -> dict[str, tuple[float, float]]:
    """Face -> mean image position (x right, y down), for faces covering more than a sliver."""
    hits: dict[str, list[tuple[int, int]]] = {}
    for i, px in enumerate(pixels):
        name = face_at(px)
        if name:
            hits.setdefault(name, []).append((i % SIZE, i // SIZE))
    return {n: (sum(x for x, _ in p) / len(p), sum(y for _, y in p) / len(p)) for n, p in hits.items() if len(p) > 20}


class OrientationTests(unittest.TestCase):
    scene: Scene

    @classmethod
    def setUpClass(cls) -> None:
        cls.scene = cube()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.scene.tmp.cleanup()

    def test_the_default_view_is_a_front_three_quarter_from_above(self) -> None:
        got = seen(self.scene.render(icon.DEFAULT_YAW_DEG, icon.DEFAULT_ELEVATION_DEG))
        self.assertEqual(set(got), {"nose", "left", "top"}, "nose, one flank and the top; never the belly or tail")
        self.assertLess(got["top"][1], got["nose"][1], "the top is above the nose in the picture")

    def test_a_camera_below_would_see_the_belly_instead(self) -> None:
        got = seen(self.scene.render(35, -22))
        self.assertIn("belly", got)
        self.assertNotIn("top", got)

    def test_the_picture_is_not_mirrored(self) -> None:
        # Face to face with the kart, its right-hand side (+X) is on the viewer's left.
        front = seen(self.scene.render(-35, 0))
        self.assertLess(front["right"][0], front["nose"][0])
        # From behind, the kart's right is the viewer's right.
        back = seen(self.scene.render(180 + 35, 0))
        self.assertGreater(back["right"][0], back["tail"][0])

    def test_a_texture_keeps_its_reading_direction(self) -> None:
        tl, tr, bl, br = COLOURS["nose"], COLOURS["right"], COLOURS["tail"], COLOURS["top"]
        texture = [(*tl, 255), (*tr, 255), (*bl, 255), (*br, 255)]
        scene = Scene([quad("sign.png", FACES["nose"])], {"sign": texture})
        self.addCleanup(scene.tmp.cleanup)
        px = scene.render(0, 0)
        quarter, three = SIZE // 3, SIZE - SIZE // 3
        self.assertEqual(
            [face_at(px[y * SIZE + x]) for y in (quarter, three) for x in (quarter, three)],
            ["nose", "right", "tail", "top"],
        )

    def test_the_ground_is_transparent_and_the_rim_white(self) -> None:
        px = self.scene.render(icon.DEFAULT_YAW_DEG, icon.DEFAULT_ELEVATION_DEG)
        self.assertEqual(px[0], (0, 0, 0, 0))
        row = px[(SIZE // 2) * SIZE : (SIZE // 2 + 1) * SIZE]
        first = next(p for p in row if p[3] == 255)
        self.assertEqual(first[:3], (255, 255, 255))


class CommittedIconTests(unittest.TestCase):
    def test_the_rendered_kart_icons_are_square_cutouts(self) -> None:
        for name in ("argo2", "sara-the-racer", "sara-the-wizard"):
            w, h, px = read_png(REPO / "assets" / "addon_icons" / f"{name}.png")
            self.assertEqual((w, h), (icon.ICON_SIZE, icon.ICON_SIZE), name)
            self.assertEqual(px[0][3], 0, name)
            self.assertGreater(sum(1 for p in px if p[3] == 255), w * h // 8, name)


if __name__ == "__main__":
    unittest.main()
