# SPDX-License-Identifier: GPL-3.0-or-later
"""Regression tests for the Wave 14 playtest fixes: autumn-road-2, litspore-moor, old-xr591, the-island, the-plains.

The synthetic tests run anywhere. The `*ArchiveTests` convert the real upstream zips when they are cached under
build/wave14_preview/_zips or build/wave13_preview/_zips and skip otherwise.

Clearance is checked against the convex hull of every collision chunk, the worst Roblox's decomposition can make of
it: a ray from where the kart is may not meet a hull noticeably sooner than it meets the source triangles (STK
collides with the triangles, src/physics/triangle_mesh.cpp).
"""

from __future__ import annotations

import math
import tempfile
import unittest
from pathlib import Path
from typing import Any, Iterable, Optional

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx.track_emit import build_track_collision_chunks, sheet_cover

REPO = Path(__file__).resolve().parents[2]
ZIP_DIRS = (REPO / "build" / "wave14_preview" / "_zips", REPO / "build" / "wave13_preview" / "_zips")
Vec = tuple[float, float, float]
_CACHE: dict[str, tuple[a.ConversionResult, Path]] = {}


def convert(addon_id: str) -> tuple[a.ConversionResult, Path]:
    """The converted add-on and the directory its upstream files were extracted into (converted once per run)."""
    if addon_id not in _CACHE:
        zpath = next((d / f"{addon_id}.zip" for d in ZIP_DIRS if (d / f"{addon_id}.zip").is_file()), None)
        if zpath is None:
            raise unittest.SkipTest(f"{addon_id}.zip is not cached")
        text = (REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace")
        feed = {e.id: e for e in a.parse_online_assets_xml(text)}
        work = Path(tempfile.mkdtemp(prefix=f"w14map_{addon_id}_"))
        res = a.convert_addon_zip(zpath, feed[addon_id], work, REPO)
        if not res.ok:
            raise AssertionError(f"{addon_id}: {res.error}")
        _CACHE[addon_id] = (res, next(work.rglob("scene.xml")).parent)
    return _CACHE[addon_id]


def sub(p: Vec, q: Vec) -> Vec:
    return (p[0] - q[0], p[1] - q[1], p[2] - q[2])


def dot(p: Vec, q: Vec) -> float:
    return p[0] * q[0] + p[1] * q[1] + p[2] * q[2]


def cross(p: Vec, q: Vec) -> Vec:
    return (p[1] * q[2] - p[2] * q[1], p[2] * q[0] - p[0] * q[2], p[0] * q[1] - p[1] * q[0])


def unit(p: Vec) -> Vec:
    length = math.sqrt(dot(p, p))
    return (p[0] / length, p[1] / length, p[2] / length) if length > 1e-9 else (0.0, 0.0, 0.0)


def chunk_points(chunk: dict[str, Any]) -> list[Vec]:
    (cx, cy, cz), v = chunk["center"], chunk["verts"]
    return [(cx + v[i], cy + v[i + 1], cz + v[i + 2]) for i in range(0, len(v), 3)]


def triangles(chunks: Iterable[dict[str, Any]]) -> list[tuple[Vec, Vec, Vec]]:
    out = []
    for chunk in chunks:
        points, t = chunk_points(chunk), chunk["tris"]
        out.extend((points[t[i] - 1], points[t[i + 1] - 1], points[t[i + 2] - 1]) for i in range(0, len(t), 3))
    return out


def hull_planes(points: list[Vec]) -> list[tuple[Vec, float]]:
    """Outward (normal, offset) planes of the convex hull of `points` (empty for flat input).

    Incremental, in integers of 0.1 mm (the precision of the chunk vertices), so coplanar faces cannot break it."""
    pts = list(dict.fromkeys((round(p[0] * 1e4), round(p[1] * 1e4), round(p[2] * 1e4)) for p in points))
    if len(pts) < 4:
        return []
    p0 = pts[0]
    p1 = max(pts, key=lambda p: dot(sub(p, p0), sub(p, p0)))
    p2 = max(pts, key=lambda p: dot(cross(sub(p1, p0), sub(p, p0)), cross(sub(p1, p0), sub(p, p0))))
    base = cross(sub(p1, p0), sub(p2, p0))
    p3 = max(pts, key=lambda p: abs(dot(base, sub(p, p0))))
    if dot(base, sub(p3, p0)) == 0:
        return []
    mid4 = tuple(p0[i] + p1[i] + p2[i] + p3[i] for i in range(3))  # four times an interior point

    def face(i: Vec, j: Vec, k: Vec) -> tuple[Vec, Vec, Vec, Vec]:
        n = cross(sub(j, i), sub(k, i))
        if dot(n, sub(mid4, (4 * i[0], 4 * i[1], 4 * i[2]))) > 0:  # type: ignore[arg-type]
            j, k, n = k, j, (-n[0], -n[1], -n[2])
        return (i, j, k, n)

    faces = [face(p0, p1, p2), face(p0, p1, p3), face(p0, p2, p3), face(p1, p2, p3)]
    for p in pts:
        seen = [f for f in faces if dot(f[3], sub(p, f[0])) > 0]
        if not seen:
            continue
        edges = {e for f in seen for e in ((f[0], f[1]), (f[1], f[2]), (f[2], f[0]))}
        horizon = [e for e in edges if (e[1], e[0]) not in edges]
        faces = [f for f in faces if f not in seen] + [face(i, j, p) for i, j in horizon]
    out = []
    for f in faces:
        length = math.sqrt(dot(f[3], f[3]))
        if length > 0:
            normal = (f[3][0] / length, f[3][1] / length, f[3][2] / length)
            out.append((normal, dot(normal, f[0]) * 1e-4))
    return out


class Solids:
    """Every chunk as the convex hull of its vertices, ray-castable."""

    def __init__(self, chunks: Iterable[dict[str, Any]]) -> None:
        self.items: list[tuple[Vec, Vec, list[tuple[Vec, float]], str]] = []
        for chunk in chunks:
            points = chunk_points(chunk)
            lo = tuple(min(p[i] for p in points) for i in range(3))
            hi = tuple(max(p[i] for p in points) for i in range(3))
            self.items.append((lo, hi, hull_planes(points), str(chunk["material"])))  # type: ignore[arg-type]

    def near(self, lo: Vec, hi: Vec) -> "Solids":
        picked = Solids(())
        picked.items = [s for s in self.items if all(s[1][i] >= lo[i] and s[0][i] <= hi[i] for i in range(3))]
        return picked

    def ray(self, origin: Vec, direction: Vec, length: float) -> tuple[float, str]:
        """(distance to the first hull met, its material), or (length, "")."""
        best, name = length, ""
        for _lo, _hi, planes, material in self.items:
            if not planes:
                continue
            enter, leave = 0.0, best
            for normal, offset in planes:
                gap, speed = offset - dot(normal, origin), dot(normal, direction)
                if abs(speed) < 1e-9:
                    if gap < 0:
                        break
                    continue
                t = gap / speed
                if speed < 0:
                    enter = max(enter, t)
                else:
                    leave = min(leave, t)
                if enter > leave:
                    break
            else:
                best, name = enter, material
        return best, name


def ray_triangles(tris: list[tuple[Vec, Vec, Vec]], origin: Vec, direction: Vec, length: float) -> tuple[float, Vec]:
    """(distance, unit normal) of the first triangle met (either side), or (length, zero)."""
    best, normal = length, (0.0, 0.0, 0.0)
    for p, q, r in tris:
        e1, e2 = sub(q, p), sub(r, p)
        h = cross(direction, e2)
        det = dot(e1, h)
        if abs(det) < 1e-9:
            continue
        s = sub(origin, p)
        u = dot(s, h) / det
        if u < -1e-5 or u > 1 + 1e-5:
            continue
        c = cross(s, e1)
        v = dot(direction, c) / det
        if v < -1e-5 or u + v > 1 + 1e-5:
            continue
        t = dot(e2, c) / det
        if 0 <= t < best:
            best, normal = t, unit(cross(e1, e2))
    return best, normal


def near_triangles(tris: list[tuple[Vec, Vec, Vec]], lo: Vec, hi: Vec) -> list[tuple[Vec, Vec, Vec]]:
    return [
        t for t in tris
        if all(max(t[0][i], t[1][i], t[2][i]) >= lo[i] and min(t[0][i], t[1][i], t[2][i]) <= hi[i] for i in range(3))
    ]


def driveline(res: a.ConversionResult) -> list[Vec]:
    return [(p["x"], p["y"], -p["z"]) for p in res.metadata["trackData"]["drivelineQuadCenters"]]


def around(p: Vec, reach: float) -> tuple[Vec, Vec]:
    return (p[0] - reach, p[1] - reach, p[2] - reach), (p[0] + reach, p[1] + reach, p[2] + reach)


def lane_intrusions(
    solids: Solids,
    source: list[tuple[Vec, Vec, Vec]],
    line: list[Vec],
    segments: range,
    lanes: Iterable[float],
    heights: tuple[float, ...] = (0.3, 0.7),
) -> list[str]:
    """Where a kart driving the lanes meets collision the source does not have: a floor standing proud (down rays) or a
    hull in front of the bumper (2.5 m forward rays at bumper heights)."""
    bad: list[str] = []
    down = (0.0, -1.0, 0.0)
    for i in segments:
        start, end = line[i], line[i + 1]
        along = sub(end, start)
        heading = unit((along[0], 0.0, along[2]))
        side = (-heading[2], 0.0, heading[0])
        steps = max(1, int(math.hypot(along[0], along[2]) / 1.5))
        for step in range(steps):
            centre = tuple(start[k] + along[k] * step / steps for k in range(3))
            lo, hi = around(centre, 14.0)  # type: ignore[arg-type]
            tris, hulls = near_triangles(source, lo, hi), solids.near(lo, hi)
            for lane in lanes:
                top = (centre[0] + side[0] * lane, centre[1] + 1.5, centre[2] + side[2] * lane)
                # The nearest of five probes 3 cm apart: a ray on the shared edge of two triangles can slip between them.
                floor_d = min(
                    ray_triangles(tris, (top[0] + dx, top[1], top[2] + dz), down, 4.0)[0]
                    for dx, dz in ((0.0, 0.0), (0.03, 0.0), (-0.03, 0.0), (0.0, 0.03), (0.0, -0.03))
                )
                if floor_d >= 4.0:
                    continue
                hull_d = hulls.ray(top, down, floor_d)[0]
                proud = floor_d - hull_d
                if hull_d > 0.0 and proud > 0.15:  # 0: the ray starts inside a solid, which the raycast ignores
                    bad.append(f"segment {i} lane {lane}: floor proud {proud:.2f} at {[round(v, 1) for v in top]}")
                floor_y = top[1] - floor_d
                ahead_top = (top[0] + heading[0] * 2.5, top[1] + along[1] / steps + 1.0, top[2] + heading[2] * 2.5)
                ahead_d, _ = ray_triangles(tris, ahead_top, down, 5.0)
                if ahead_d >= 5.0 or abs(ahead_top[1] - ahead_d - floor_y) > 1.0:
                    continue  # no floor ahead the kart would roll on to (a kerb edge or a drop)
                for height in heights:
                    origin = (top[0], floor_y + height, top[2])
                    target = (ahead_top[0], ahead_top[1] - ahead_d + height, ahead_top[2])
                    ray = sub(target, origin)
                    length = math.sqrt(dot(ray, ray))
                    want, _ = ray_triangles(tris, origin, unit(ray), length)
                    got, material = solids.near(*around(origin, 4.0)).ray(origin, unit(ray), length)
                    if want - got > 0.25:
                        bad.append(
                            f"segment {i} lane {lane} height {height}: {material} {want - got:.2f} m early at "
                            f"{[round(v, 1) for v in origin]}"
                        )
    return bad


class SheetCoverTests(unittest.TestCase):
    def test_a_filled_quad_covers_its_box_and_scattered_pieces_do_not(self) -> None:
        quad = [(0.0, 0.0, 0.0), (10.0, 0.0, 0.0), (10.0, 0.0, 10.0), (0.0, 0.0, 10.0)]
        self.assertAlmostEqual(sheet_cover(quad, [0, 1, 2, 0, 2, 3]), 1.0)
        corners = [(x + dx, 0.0, x + dz) for x in (0.0, 99.0) for dx, dz in ((0, 0), (1, 0), (1, 1), (0, 1))]
        self.assertLess(sheet_cover(corners, [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7]), 0.01)
        self.assertEqual(sheet_cover([(0.0, 0.0, 0.0)] * 3, [0, 1, 2]), 0.0)


class LitsporeArchiveTests(unittest.TestCase):
    def test_only_the_real_water_sheet_is_drawn_as_a_scrolling_plane(self) -> None:
        """The scroll presenter draws one opaque rectangle over the part's bounding box: `mushLight`'s scattered discs
        became a 314 x 294 cyan and yellow slab level with the highest crest."""
        res, _root = convert("litspore-moor")
        by_texture = {v["texture"].lower(): v["attrs"] for v in res.visuals}
        self.assertNotIn("UvScrollU", by_texture["mushlight.png"])
        self.assertIn("UvScrollV", by_texture["potvio.png"])
        scrolling = [v["texture"] for v in res.visuals if "UvScrollU" in v["attrs"]]
        self.assertEqual(scrolling, ["potVio.png"])


class AutumnRoadArchiveTests(unittest.TestCase):
    def test_tube_and_rock_tunnel_are_hollow(self) -> None:
        res, root = convert("autumn-road-2")
        source = triangles(build_track_collision_chunks(root, assets_root=REPO.parent / "stk-assets"))
        solids, line = Solids(res.collision_chunks), driveline(res)
        bad = []
        for i in [*range(286, 310, 2), *range(46, 64, 2)]:
            centre = (line[i][0], line[i][1] + 1.2, line[i][2])
            heading = unit((line[i + 1][0] - line[i][0], 0.0, line[i + 1][2] - line[i][2]))
            side = (-heading[2], 0.0, heading[0])
            lo, hi = around(centre, 9.0)
            tris, hulls = near_triangles(source, lo, hi), solids.near(lo, hi)
            for angle in range(-120, 121, 12):
                c, s = math.cos(math.radians(angle)), math.sin(math.radians(angle))
                ray = (side[0] * s, -c, side[2] * s)
                want, _ = ray_triangles(tris, centre, ray, 8.0)
                got, material = hulls.ray(centre, ray, 8.0)
                if want - got > 0.35:
                    bad.append(f"quad {i} angle {angle}: {material} {want - got:.2f} m inside")
        self.assertEqual(bad[:5], [], f"{len(bad)} rays stop short")

    def test_banked_curve_and_tunnel_lanes_are_clear_at_race_speed(self) -> None:
        res, root = convert("autumn-road-2")
        source = triangles(build_track_collision_chunks(root, assets_root=REPO.parent / "stk-assets"))
        solids, line = Solids(res.collision_chunks), driveline(res)
        lanes = (-4.5, -2.0, 0.0, 2.0, 4.5)
        bad = lane_intrusions(solids, source, line, range(286, 310), lanes)
        bad += lane_intrusions(solids, source, line, range(46, 64), lanes)
        self.assertEqual(bad[:5], [], f"{len(bad)} intrusions")

    def test_chunk_count_stays_bounded(self) -> None:
        res, _root = convert("autumn-road-2")
        self.assertLess(len(res.collision_chunks), 10000)


class OldXr591ArchiveTests(unittest.TestCase):
    def test_both_floor_transitions_are_clear(self) -> None:
        """Blue floor to grey grid ramp (quads 128-134) and green-striped ramp to green deck (quads 47-56)."""
        res, root = convert("old-xr591")
        source = triangles(build_track_collision_chunks(root, assets_root=REPO.parent / "stk-assets"))
        solids, line = Solids(res.collision_chunks), driveline(res)
        lanes = (-3.75, -3.0, -1.5, -0.8, 0.0, 1.5, 3.0, 3.75)
        bad = lane_intrusions(solids, source, line, range(47, 56), lanes, (0.3, 0.7, 1.1))
        bad += lane_intrusions(solids, source, line, range(128, 134), lanes, (0.3, 0.7, 1.1))
        self.assertEqual(bad[:5], [], f"{len(bad)} intrusions")


class TheIslandArchiveTests(unittest.TestCase):
    CURVE = range(13, 25)

    def test_no_curb_hull_stands_over_the_sandy_turn(self) -> None:
        res, root = convert("the-island")
        source = triangles(build_track_collision_chunks(root, assets_root=REPO.parent / "stk-assets"))
        curbs = Solids(c for c in res.collision_chunks if c["material"] == "road_sand_side.jpg")
        lanes = [k * 0.9 for k in range(-6, 7)]
        bad = lane_intrusions(curbs, source, driveline(res), self.CURVE, lanes)
        self.assertEqual(bad[:5], [], f"{len(bad)} intrusions")

    def test_surface_normals_are_continuous_along_every_lane(self) -> None:
        res, _root = convert("the-island")
        tris, line = triangles(res.collision_chunks), driveline(res)
        worst = 0.0
        for lane in (-2.4, -1.2, 0.0, 1.2, 2.4):
            previous: Optional[Vec] = None
            for i in self.CURVE:
                along = sub(line[i + 1], line[i])
                heading = unit((along[0], 0.0, along[2]))
                for step in range(8):
                    p = tuple(line[i][k] + along[k] * step / 8 for k in range(3))
                    top = (p[0] - heading[2] * lane, p[1] + 1.5, p[2] + heading[0] * lane)
                    distance, normal = ray_triangles(near_triangles(tris, *around(top, 4.0)), top, (0.0, -1.0, 0.0), 4.0)
                    self.assertLess(distance, 4.0, f"hole in the road at {top}")
                    normal = normal if normal[1] >= 0 else (-normal[0], -normal[1], -normal[2])
                    if previous is not None:
                        worst = max(worst, math.degrees(math.acos(max(-1.0, min(1.0, dot(previous, normal))))))
                    previous = normal
        self.assertLess(worst, 20.0)


def blocked_floor_rays(
    solids: Solids, source: list[tuple[Vec, Vec, Vec]], box: tuple[float, float, float, float], step: float, floor: float
) -> tuple[int, int]:
    """(rays blocked, rays cast): from every point of a grid over a flat arena, a bumper-height ray one step along x and
    z that the source triangles leave open."""
    blocked = cast = 0
    x0, x1, z0, z1 = box
    steps_x, steps_z = int((x1 - x0) / step), int((z1 - z0) / step)
    for i in range(steps_x):
        for j in range(steps_z):
            origin = (x0 + i * step + 0.13, floor + 0.4, z0 + j * step + 0.17)
            reach = (origin[0] - 1.0, floor - 1.0, origin[2] - 1.0), (origin[0] + step + 1.0, floor + 2.0, origin[2] + step + 1.0)
            tris, hulls = near_triangles(source, *reach), solids.near(*reach)
            for ray in ((1.0, 0.0, 0.0), (0.0, 0.0, 1.0)):
                if ray_triangles(tris, origin, ray, step)[0] < step:
                    continue
                cast += 1
                blocked += hulls.ray(origin, ray, step)[0] < step - 0.25
    return blocked, cast


class ThePlainsArchiveTests(unittest.TestCase):
    def test_the_fence_is_not_chunked_in_far_cells(self) -> None:
        res, _root = convert("the-plains")
        for chunk in res.collision_chunks:
            if chunk["material"] == "woodPost.png":
                points = chunk_points(chunk)
                for axis in (0, 2):
                    self.assertLess(max(p[axis] for p in points) - min(p[axis] for p in points), 8.0)

    def test_the_grass_beside_the_barn_and_fences_is_open(self) -> None:
        res, root = convert("the-plains")
        source = triangles(build_track_collision_chunks(root, assets_root=REPO.parent / "stk-assets"))
        fence_and_barn = Solids(c for c in res.collision_chunks if c["material"] != "grass.png")
        blocked, cast = blocked_floor_rays(fence_and_barn, source, (-40.0, 40.0, -36.0, 36.0), 2.0, -0.1)
        self.assertGreater(cast, 2000)
        self.assertLess(blocked / cast, 0.005, f"{blocked} of {cast} rays blocked")

    def test_no_start_or_item_is_inside_a_collision_hull(self) -> None:
        res, root = convert("the-plains")
        source = triangles(build_track_collision_chunks(root, assets_root=REPO.parent / "stk-assets"))
        solids = Solids(res.collision_chunks)
        track = res.metadata["trackData"]
        spots = [(s["pos"]["x"], -s["pos"]["z"]) for s in track["startTransforms"]]
        spots += [(item["pos"][0], -item["pos"][2]) for item in track["items"]]
        buried = []
        for x, z in spots:
            # 0.35 over the floor there: just above where a rescued kart's origin rests (KartTuning suspension 0.3)
            drop, _ = ray_triangles(near_triangles(source, *around((x, 0.0, z), 4.0)), (x, 1.5, z), (0.0, -1.0, 0.0), 4.0)
            self.assertLess(drop, 4.0, f"no floor under ({x:.1f}, {z:.1f})")
            origin = (x, 1.5 - drop + 0.35, z)
            inside = solids.near(origin, origin).ray(origin, (0.0, 1.0, 0.0), 0.001)
            if inside[0] == 0.0:
                buried.append(f"({x:.1f}, {z:.1f}) in {inside[1]}")
        self.assertEqual(buried, [])


if __name__ == "__main__":
    unittest.main()
