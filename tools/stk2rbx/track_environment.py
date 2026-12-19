# SPDX-License-Identifier: GPL-3.0-or-later
"""Per-track lighting, fog and sky metadata from scene.xml / track.xml for ``<Id>Data.lua``.

Upstream references (STK 1.5):
  - src/tracks/track.cpp:L2419-L2550  scene.xml ``<sun>``, ``<sky-box>``, ``<sky-color>``, fog attributes
  - src/tracks/track.cpp:L543-L547    ambient and sun of a scene without a ``<sun>``
  - src/tracks/track.cpp:L2224-L2240  sky box textures: top, bottom, then the four sides
  - src/tracks/track.cpp:L2503-L2517  scene.xml ``<weather particles= lightning= sound=>``
  - src/graphics/particle_kind.cpp:L76-L224  the particle definition that ``particles`` names
  - src/graphics/irr_driver.cpp:L1722-L1728  addSkyBox(top, bottom, left, right, front, back)
"""

from __future__ import annotations

import math
import re
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Optional, Sequence

from .coords import stk_to_rbx_pos
from .track_scene import compose_stk_transforms

SKY_FACES = ("top", "bottom", "left", "right", "front", "back")
# STK <sky-box texture="top bottom east west south north"> wraps horizontally east -> south -> west -> north
# with top.B <-> east.T. Roblox Sky cubemap unfold wraps Lf -> Bk -> Rt -> Ft with Up.B <-> Bk.T,
# so STK slots map to Roblox (top, bottom, back=east, front=west, right=south, left=north).
STK_SKYBOX_ORDER = ("top", "bottom", "back", "front", "right", "left")


# track.cpp:L544-L547 defaults, kept when scene.xml has no <sun>; the position is (0, 10, 10) in STK axes.
STK_DEFAULT_SUN = {
    "ambient": (120, 120, 120),
    "sunDiffuse": (255, 255, 255),
    "sunSpecular": (255, 255, 255),
    "sunPosition": (0.0, 10.0, -10.0),
}


# data/gfx/snow.xml and data/gfx/rain.xml (STK 1.5 rev 18627), copied here because the publish job only checks out
# stk-assets. An add-on's own particle file (lava-claws lightLava.xml) is read from its archive instead.
STK_WEATHER_PARTICLES: dict[str, str] = {
    "snow.xml": (
        '<particles emitter="box"><spreading angle="3"/><velocity x="-0.005" y="-0.01" z="-0.005"/>'
        '<material file="snowflake.png"/><rate min="1000" max="1000"/><lifetime min="8500" max="9500"/>'
        '<size min="0.10" max="0.30"/><color min="255 255 255" max="255 255 255"/><wind flips="Y"/></particles>'
    ),
    "rain.xml": (
        '<particles emitter="box"><spreading angle="3"/><velocity x="-0.00" y="-0.03" z="-0.00"/>'
        '<material file="rain.png"/><rate min="100" max="250"/><lifetime min="10000" max="10000"/>'
        '<size min="1.00" max="1.50"/><color min="255 255 255" max="255 255 255"/></particles>'
    ),
}


def parse_weather(scene_root: ET.Element, track_dir: Path) -> Optional[dict[str, Any]]:
    """Falling weather particles of ``<weather particles="...">``, or None (no weather, or only lightning / sound).

    Velocities are STK metres per millisecond in the kart frame (+Z forward), converted to studs per second in the
    Roblox frame (-Z forward); ``rate`` and ``lifetime`` are the maxima that size STK's pool (stk_particle.cpp:L219).
    """
    el = scene_root.find("weather")
    name = (el.get("particles") or "").strip() if el is not None else ""
    if el is None or not name:
        return None
    own = track_dir / Path(name).name
    if own.is_file():
        particles = ET.parse(own).getroot()
    elif name.lower() in STK_WEATHER_PARTICLES:
        particles = ET.fromstring(STK_WEATHER_PARTICLES[name.lower()])
    else:
        return None

    def attr(tag: str, key: str, default: str) -> str:
        node = particles.find(tag)
        return (node.get(key) or default) if node is not None else default

    fall = -float(attr("velocity", "y", "0")) * 1000.0
    rate = float(attr("rate", "max", "0"))
    lifetime = float(attr("lifetime", "max", "0")) / 1000.0
    if fall <= 0 or rate <= 0 or lifetime <= 0:
        return None
    size_min = float(attr("size", "min", "0.5"))  # particle_kind.cpp:L36 default
    stem = Path(name).stem.lower()
    weather: dict[str, Any] = {
        "kind": "snow" if "snow" in stem else "rain" if "rain" in stem else "ambient",
        "texture": attr("material", "file", "").lower(),
        "shape": particles.get("emitter", "point"),
        "color": _ints(attr("color", "min", ""), (255, 255, 255))[:3],
        "sizeMin": size_min,
        "sizeMax": float(attr("size", "max", str(size_min))),
        "fallSpeed": round(fall, 3),
        "driftX": round(float(attr("velocity", "x", "0")) * 1000.0, 3) + 0.0,
        "driftZ": round(-float(attr("velocity", "z", "0")) * 1000.0, 3) + 0.0,
        "spreadDeg": float(attr("spreading", "angle", "0")),
        "rate": rate,
        "lifetime": lifetime,
    }
    if (el.get("lightning") or "").strip().lower() in ("true", "y", "yes", "1"):
        weather["lightning"] = True  # carried for completeness; not rendered (docs/divergences.md)
    return weather


def _ints(raw: Optional[str], default: Sequence[int]) -> list[int]:
    if not raw or not raw.strip():
        return list(default)
    return [int(float(p)) for p in re.split(r"[\s,]+", raw.strip()) if p]


def _floats(raw: Optional[str], default: Sequence[float]) -> list[float]:
    if not raw or not raw.strip():
        return list(default)
    return [float(p) for p in re.split(r"[\s,]+", raw.strip()) if p]


def parse_environment(scene_path: Path, is_during_day: bool) -> dict[str, Any]:
    """Raw environment values (STK units) from scene.xml."""
    root = ET.parse(scene_path).getroot()
    env: dict[str, Any] = {"isDuringDay": is_during_day}
    sun = root.find("sun")
    if sun is None:
        env.update({key: list(value) for key, value in STK_DEFAULT_SUN.items()})
    else:
        sx, sy, sz = _floats(sun.get("xyz"), (0.0, 10.0, 10.0))[:3]
        env["ambient"] = _ints(sun.get("ambient"), (255, 255, 255))[:3]
        env["sunDiffuse"] = _ints(sun.get("sun-diffuse"), (255, 255, 255))[:3]
        env["sunSpecular"] = _ints(sun.get("sun-specular"), (255, 255, 255))[:3]
        # STK +Z forward -> Roblox -Z forward.
        env["sunPosition"] = [sx, sy, -sz]
        if (sun.get("fog") or "").strip().lower() in ("true", "y", "yes", "1"):
            env["fog"] = {
                "color": _ints(sun.get("fog-color"), (255, 255, 255))[:3],
                "startM": float(sun.get("fog-start", "0")),
                "endM": float(sun.get("fog-end", "1000")),
                "maxFraction": float(sun.get("fog-max", "1")),
            }
    sky_color = root.find("sky-color")
    if sky_color is not None:
        env["skyColor"] = _ints(sky_color.get("rgb"), (0, 0, 0))[:3]
    box = root.find("sky-box")
    if box is not None:
        names = (box.get("texture") or "").split()
        if len(names) == 6:
            env["skyBoxFiles"] = dict(zip(STK_SKYBOX_ORDER, names))
    weather = parse_weather(root, scene_path.parent)
    if weather is not None:
        env["weather"] = weather
    shaft = root.find("lightshaft")
    if shaft is not None:
        env["lightshaft"] = {
            "color": _ints(shaft.get("color"), (255, 255, 255))[:3],
            "opacity": float(shaft.get("opacity", "1")),
        }
    return env


MAX_SCENE_LIGHTS = 64
_FIRE_EMITTER_KEYWORDS = ("fire", "flame", "torch", "lava", "spark", "magma", "lantern", "candle", "ember")


def _is_fire_emitter(el: ET.Element) -> bool:
    kind = (el.get("kind") or "").lower()
    eid = (el.get("id") or "").lower()
    hay = f"{kind} {eid}"
    if "smoke" in hay and not any(k in hay for k in ("fire", "flame", "torch", "lava", "spark", "magma")):
        return False
    return any(k in hay for k in _FIRE_EMITTER_KEYWORDS)


def _particle_emitter_color(kind_file: str, track_dir: Path, assets_root: Optional[Path]) -> list[int]:
    if kind_file:
        fname = Path(kind_file).name
        for base in (track_dir, (assets_root / "gfx") if assets_root is not None else None):
            if base is not None:
                p = base / fname
                if p.is_file():
                    try:
                        proot = ET.parse(p).getroot()
                        cnode = proot.find("color")
                        if cnode is not None and cnode.get("min"):
                            cols = _ints(cnode.get("min"), (255, 165, 70))[:3]
                            if len(cols) == 3:
                                return cols
                    except Exception:
                        pass
    return [255, 165, 70]


def _parse_light_elem(el: ET.Element) -> dict[str, Any]:
    xyz = _floats(el.get("xyz"), (0.0, 0.0, 0.0))[:3]
    color = _ints(el.get("color"), (255, 220, 180))[:3]
    distance = float(el.get("distance", "15.0"))
    energy = float(el.get("energy", "1.0"))
    out: dict[str, Any] = {
        "xyz": (xyz[0], xyz[1], xyz[2]),
        "color": color,
        "distance": distance,
        "energy": energy,
        "kind": "point",
    }
    if (el.get("type") or "").strip().lower() == "spot":
        hpr = _floats(el.get("hpr"), (0.0, 0.0, 0.0))[:3]
        yaw = math.radians(hpr[1])
        pitch = math.radians(hpr[0])
        dx = math.sin(yaw) * math.cos(pitch)
        dy = -math.sin(pitch)
        dz = math.cos(yaw) * math.cos(pitch)
        out["kind"] = "spot"
        out["dir"] = (dx, dy, -dz)
        out["angle"] = float(el.get("outer-cone", el.get("angle", "60.0")))
    return out


def parse_scene_lights(
    scene_path: Path,
    assets_root: Optional[Path] = None,
    ignored_libraries: frozenset[str] = frozenset(),
    is_during_day: bool = True,
) -> list[dict[str, Any]]:
    """Extract STK ``<light>``, fire/torch ``<particle-emitter>``, and ``forcedbloom``/``glow`` nodes.

    Upstream reference: ``src/tracks/track.cpp:L2555-L2590`` (STK 1.5 rev 18627).
    Converts positions to Roblox studs (``S = diag(1, 1, -1)``), scales brightness/range to stud scale,
    merges co-located duplicate emitters (within 2.5 studs) keeping the stronger light, and caps at 64.
    """
    root = ET.parse(scene_path).getroot()
    track_dir = scene_path.parent
    raw: list[dict[str, Any]] = []

    for el in root.findall("light"):
        lid = (el.get("id") or "").strip()
        cond = (el.get("if") or "").strip().lower()
        # Skip reverse-only lights (e.g. `LightBlueR.001` or `if="isTrackReverse"`/`isNetworkingR`) so they
        # don't crowd out forward lights under the MAX_SCENE_LIGHTS cap (e.g. the-valley-of-liquorice).
        if cond in ("istrackreverse", "isreverse", "istreverse", "isnetworkingr"):
            continue
        if re.search(r"R\.\d+$", lid):
            continue
        raw.append(_parse_light_elem(el))

    for el in root.findall("particle-emitter"):
        if _is_fire_emitter(el):
            xyz = _floats(el.get("xyz"), (0.0, 0.0, 0.0))[:3]
            color = _particle_emitter_color(el.get("kind") or "", track_dir, assets_root)
            raw.append(
                {
                    "xyz": (xyz[0], xyz[1], xyz[2]),
                    "color": color,
                    "distance": 18.0,
                    "energy": 1.4,
                    "kind": "point",
                }
            )

    for el in root.findall("object"):
        forced_bloom = (el.get("forcedbloom") or "").strip().lower() in ("true", "y", "yes", "1")
        glow_raw = el.get("glow")
        if forced_bloom or glow_raw:
            xyz = _floats(el.get("xyz"), (0.0, 0.0, 0.0))[:3]
            color = _ints(glow_raw, (255, 120, 45))[:3] if glow_raw else [255, 120, 45]
            raw.append(
                {
                    "xyz": (xyz[0], xyz[1], xyz[2]),
                    "color": color,
                    "distance": 24.0,
                    "energy": 1.6,
                    "kind": "point",
                }
            )

    if assets_root is not None:
        lib_cache: dict[str, list[dict[str, Any]]] = {}
        for lib in root.findall(".//library"):
            name = (lib.get("name") or "").strip()
            if not name or name in ignored_libraries:
                continue
            if name not in lib_cache:
                lib_lights: list[dict[str, Any]] = []
                lib_dir = assets_root / "library" / name
                for xml_name in ("node.xml", "scene.xml"):
                    xml_path = lib_dir / xml_name
                    if xml_path.is_file():
                        lib_root = ET.parse(xml_path).getroot()
                        for ll in lib_root.findall(".//light"):
                            lib_lights.append(_parse_light_elem(ll))
                        for pe in lib_root.findall(".//particle-emitter"):
                            if _is_fire_emitter(pe):
                                pxyz = _floats(pe.get("xyz"), (0.0, 0.0, 0.0))[:3]
                                pcol = _particle_emitter_color(pe.get("kind") or "", lib_dir, assets_root)
                                lib_lights.append(
                                    {
                                        "xyz": (pxyz[0], pxyz[1], pxyz[2]),
                                        "color": pcol,
                                        "distance": 18.0,
                                        "energy": 1.4,
                                        "kind": "point",
                                    }
                                )
                        break
                lib_cache[name] = lib_lights
            cached = lib_cache[name]
            if not cached:
                continue
            l_xyz = _floats(lib.get("xyz"), (0.0, 0.0, 0.0))[:3]
            l_hpr = _floats(lib.get("hpr"), (0.0, 0.0, 0.0))[:3]
            l_scl = _floats(lib.get("scale"), (1.0, 1.0, 1.0))[:3]
            parent_tr = ((l_xyz[0], l_xyz[1], l_xyz[2]), (l_hpr[0], l_hpr[1], l_hpr[2]), (l_scl[0], l_scl[1], l_scl[2]))
            avg_scl = (abs(l_scl[0]) + abs(l_scl[1]) + abs(l_scl[2])) / 3.0
            for item in cached:
                w_pos, _, _ = compose_stk_transforms(parent_tr, (item["xyz"], (0.0, 0.0, 0.0), (1.0, 1.0, 1.0)))
                entry = dict(item)
                entry["xyz"] = w_pos
                entry["distance"] = item["distance"] * max(avg_scl, 0.25)
                raw.append(entry)

    # Filter negligible micro-lights and sort strongest-first for deterministic spatial deduplication.
    candidates: list[tuple[float, list[float], list[int], float, float, dict[str, Any]]] = []
    energy_scale = 0.85 if is_during_day else 1.35
    min_b, max_b = (0.75, 2.4) if is_during_day else (1.0, 3.2)
    for item in raw:
        pos = item["xyz"]
        color = item["color"]
        distance = float(item["distance"])
        energy = float(item["energy"])
        if distance < 2.5 and energy < 0.35:
            continue
        rbx = stk_to_rbx_pos(pos[0], pos[1], pos[2])
        rbx_pos = [round(rbx[0], 2), round(rbx[1], 2), round(rbx[2], 2)]
        score = distance * max(energy, 0.1)
        rbx_range = round(min(max(distance * 1.5, 18.0), 60.0), 1)
        rbx_brightness = round(min(max(energy * energy_scale, min_b), max_b), 2)
        c_clamped = [max(0, min(255, int(c))) for c in color]
        # Desaturate extreme monochromatic STK phase lights (e.g. liquorice LightBlue RGB(2,0,255)) so Roblox PBR
        # retains natural red/green reflectance on karts, hats, and road markings instead of harsh color wash.
        peak = max(c_clamped)
        if peak - min(c_clamped) >= 180:
            c_clamped = [round(c + (peak - c) * 0.50) for c in c_clamped]
            rbx_brightness = min(rbx_brightness, 1.8)
        candidates.append((score, rbx_pos, c_clamped, rbx_brightness, rbx_range, item))

    candidates.sort(key=lambda c: (-c[0], c[1][0], c[1][1], c[1][2]))

    kept: list[dict[str, Any]] = []
    for _, pos, color, brightness, rbx_range, item in candidates:
        if any(math.dist(pos, existing["pos"]) < 2.5 for existing in kept):
            continue
        light: dict[str, Any] = {
            "pos": pos,
            "color": [max(0, min(255, int(c))) for c in color],
            "brightness": brightness,
            "range": rbx_range,
        }
        if item.get("kind") == "spot" and item.get("dir"):
            d = item["dir"]
            light["kind"] = "spot"
            light["dir"] = [round(float(d[0]), 4), round(float(d[1]), 4), round(float(d[2]), 4)]
            light["angle"] = round(float(item.get("angle", 60.0)), 1)
        kept.append(light)
        if len(kept) >= MAX_SCENE_LIGHTS:
            break

    kept.sort(key=lambda pl: (pl["pos"][0], pl["pos"][1], pl["pos"][2]))
    return kept


def build_tunnel_fill_lights(
    env: dict[str, Any],
    driveline_centers: Sequence[dict[str, Any]],
    existing_lights: Sequence[dict[str, Any]],
    has_lava: bool = False,
) -> list[dict[str, Any]]:
    """Synthesize warm fill PointLights along dark/enclosed tracks (e.g. volcanic tunnels) when scene.xml
    has fewer than 12 lights, and fill wide (>55 stud) unlit gaps on night tracks."""
    if not driveline_centers:
        return []
    fog = env.get("fog") or {}
    fog_col = fog.get("color") or [255, 255, 255]
    dark_fog = (
        bool(fog)
        and float(fog.get("startM", 1000.0)) <= 80.0
        and float(fog.get("maxFraction", 0.0)) >= 0.9
        and max(fog_col) <= 90
    )
    is_night = not env.get("isDuringDay", True)
    night_gap_fill = is_night and len(existing_lights) >= 12
    night_unlit = is_night and len(existing_lights) < 4
    if not night_gap_fill and (len(existing_lights) >= 12 or (not has_lava and not dark_fog and not night_unlit)):
        return []
    warm = has_lava or (bool(fog) and fog_col[0] > fog_col[2])
    fill_color = [255, 160, 95] if warm else [220, 228, 245]
    min_existing_dist = 55.0 if night_gap_fill else 15.0
    min_spacing = 45.0 if night_gap_fill else 35.0
    out: list[dict[str, Any]] = []
    last_pos: Optional[list[float]] = None
    for pt in driveline_centers:
        pos = [round(float(pt["x"]), 2), round(float(pt.get("y", 0.0)) + 3.5, 2), round(-float(pt["z"]), 2)]
        if last_pos is not None and math.dist(pos, last_pos) < min_spacing:
            continue
        if any(math.dist(pos, ex["pos"]) < min_existing_dist for ex in existing_lights):
            continue
        out.append(
            {
                "pos": pos,
                "color": list(fill_color),
                "brightness": 1.25 if night_gap_fill else 1.6,
                "range": 58.0 if night_gap_fill else 48.0,
            }
        )
        last_pos = pos
        if len(out) >= 24:
            break
    return out


def sky_texture_names(env: dict[str, Any]) -> list[str]:
    return sorted(set(env.get("skyBoxFiles", {}).values()))


def _rgb(c: Sequence[int]) -> str:
    return f"{{ {c[0]}, {c[1]}, {c[2]} }}"


def weather_lua(weather: dict[str, Any]) -> str:
    fields: list[str] = []
    for key, value in weather.items():
        if isinstance(value, bool):
            text = "true" if value else "false"
        elif isinstance(value, str):
            text = f'"{value}"'
        elif isinstance(value, list):
            text = _rgb(value)
        else:
            text = f"{value:g}"
        fields.append(f"{key} = {text}")
    return "{ " + ", ".join(fields) + " }"


def environment_lua(env: dict[str, Any], sky_ids: Optional[dict[str, str]] = None) -> list[str]:
    """Lua lines assigning ``SandtrackData.environment`` (module name is rewritten by the emitter).

    ``sky_ids`` maps sky texture file name to the ``rbxassetid://`` id of its (substitute) image.
    """
    lines = ["SandtrackData.environment = table.freeze({"]
    lines.append(f"\tisDuringDay = {'true' if env['isDuringDay'] else 'false'},")
    if not env["isDuringDay"] or env.get("isNight") is True:
        lines.append("\tisNight = true,")
    if env.get("headlights") is not None:
        lines.append(f"\theadlights = {'true' if env['headlights'] else 'false'},")
    for key in ("ambient", "sunDiffuse", "sunSpecular"):
        if key in env:
            lines.append(f"\t{key} = {_rgb(env[key])},")
    if "sunPosition" in env:
        p = env["sunPosition"]
        lines.append(f"\tsunPosition = {{ {p[0]}, {p[1]}, {p[2]} }},")
    fog = env.get("fog")
    if fog:
        lines.append(
            f"\tfog = {{ color = {_rgb(fog['color'])}, startM = {fog['startM']}, endM = {fog['endM']}, "
            f"maxFraction = {fog['maxFraction']} }},"
        )
    if "skyColor" in env:
        lines.append(f"\tskyColor = {_rgb(env['skyColor'])},")
    if "exposureCompensation" in env:
        lines.append(f"\texposureCompensation = {float(env['exposureCompensation'])},")
    if "sunTintStrength" in env:
        lines.append(f"\tsunTintStrength = {float(env['sunTintStrength'])},")
    post_fx = env.get("postFx")
    if post_fx:
        fields = ", ".join(f"{k} = {float(post_fx[k])}" for k in sorted(post_fx))
        lines.append(f"	postFx = {{ {fields} }},")
    files = env.get("skyBoxFiles")
    if files and sky_ids:
        faces = ", ".join(f'{face} = "{sky_ids.get(files[face], "")}"' for face in SKY_FACES)
        lines.append(f"\tskyBox = {{ {faces} }},")
    weather = env.get("weather")
    if weather:
        lines.append(f"\tweather = {weather_lua(weather)},")
    shaft = env.get("lightshaft")
    if shaft:
        lines.append(f"\tlightshaft = {{ color = {_rgb(shaft['color'])}, opacity = {shaft['opacity']} }},")
    point_lights = env.get("pointLights")
    if point_lights:
        lines.append("\tpointLights = {")
        for pl in point_lights:
            p = pl["pos"]
            c = pl["color"]
            extra_f = ""
            if pl.get("kind") == "spot" and pl.get("dir"):
                d = pl["dir"]
                extra_f = f', kind = "spot", dir = {{ {d[0]}, {d[1]}, {d[2]} }}, angle = {pl.get("angle", 60.0)}'
            lines.append(
                f"\t\t{{ pos = {{ {p[0]}, {p[1]}, {p[2]} }}, color = {_rgb(c)}, "
                f"brightness = {pl['brightness']}, range = {pl['range']}{extra_f} }},"
            )
        lines.append("\t},")
    lines.append("})")
    return lines


def music_id(music_files: Sequence[str]) -> str:
    """MusicCatalog id for a track: first ``.music`` file's stem (``egypt.music`` -> ``egypt``)."""
    return Path(music_files[0]).stem if music_files else ""
