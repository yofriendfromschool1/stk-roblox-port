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


def _parse_light_elem(el: ET.Element) -> tuple[tuple[float, float, float], list[int], float, float]:
    xyz = _floats(el.get("xyz"), (0.0, 0.0, 0.0))[:3]
    color = _ints(el.get("color"), (255, 220, 180))[:3]
    distance = float(el.get("distance", "15.0"))
    energy = float(el.get("energy", "1.0"))
    return (xyz[0], xyz[1], xyz[2]), color, distance, energy


def parse_scene_lights(
    scene_path: Path,
    assets_root: Optional[Path] = None,
    ignored_libraries: frozenset[str] = frozenset(),
) -> list[dict[str, Any]]:
    """Extract STK ``<light>`` nodes from ``scene.xml`` and referenced ``<library>`` ``node.xml`` files.

    Upstream reference: ``src/tracks/track.cpp:L2555-L2590`` (STK 1.5 rev 18627).
    Converts positions to Roblox studs (``S = diag(1, 1, -1)``), filters negligible micro-lights, and
    merges co-located duplicate emitters (within 2.5 studs) keeping the stronger light.
    """
    root = ET.parse(scene_path).getroot()
    raw: list[tuple[tuple[float, float, float], list[int], float, float]] = []

    for el in root.findall("light"):
        raw.append(_parse_light_elem(el))

    if assets_root is not None:
        lib_cache: dict[str, list[tuple[tuple[float, float, float], list[int], float, float]]] = {}
        for lib in root.findall(".//library"):
            name = (lib.get("name") or "").strip()
            if not name or name in ignored_libraries:
                continue
            if name not in lib_cache:
                lib_lights: list[tuple[tuple[float, float, float], list[int], float, float]] = []
                lib_dir = assets_root / "library" / name
                for xml_name in ("node.xml", "scene.xml"):
                    xml_path = lib_dir / xml_name
                    if xml_path.is_file():
                        lib_root = ET.parse(xml_path).getroot()
                        for ll in lib_root.findall(".//light"):
                            lib_lights.append(_parse_light_elem(ll))
                        break
                lib_cache[name] = lib_lights
            cached = lib_cache[name]
            if not cached:
                continue
            l_xyz = _floats(lib.get("xyz"), (0.0, 0.0, 0.0))[:3]
            l_hpr = _floats(lib.get("hpr"), (0.0, 0.0, 0.0))[:3]
            l_scl = _floats(lib.get("scale"), (1.0, 1.0, 1.0))[:3]
            parent_tr = ((l_xyz[0], l_xyz[1], l_xyz[2]), (l_hpr[0], l_hpr[1], l_hpr[2]), (l_scl[0], l_scl[1], l_scl[2]))
            for c_pos, c_color, c_dist, c_energy in cached:
                w_pos, _, _ = compose_stk_transforms(parent_tr, (c_pos, (0.0, 0.0, 0.0), (1.0, 1.0, 1.0)))
                avg_scl = (abs(l_scl[0]) + abs(l_scl[1]) + abs(l_scl[2])) / 3.0
                raw.append((w_pos, c_color, c_dist * max(avg_scl, 0.25), c_energy))

    # Filter negligible micro-lights and sort strongest-first for deterministic spatial deduplication.
    candidates: list[tuple[float, list[float], list[int], float, float]] = []
    for pos, color, distance, energy in raw:
        if distance < 2.5 and energy < 0.35:
            continue
        rbx = stk_to_rbx_pos(pos[0], pos[1], pos[2])
        rbx_pos = [round(rbx[0], 2), round(rbx[1], 2), round(rbx[2], 2)]
        score = distance * max(energy, 0.1)
        rbx_range = round(min(max(distance * 1.5, 16.0), 56.0), 1)
        rbx_brightness = round(min(max(energy * 1.35, 0.9), 3.2), 2)
        candidates.append((score, rbx_pos, color, rbx_brightness, rbx_range))

    candidates.sort(key=lambda item: (-item[0], item[1][0], item[1][1], item[1][2]))

    kept: list[dict[str, Any]] = []
    for _, pos, color, brightness, rbx_range in candidates:
        if any(math.dist(pos, existing["pos"]) < 2.5 for existing in kept):
            continue
        kept.append(
            {
                "pos": pos,
                "color": [max(0, min(255, int(c))) for c in color],
                "brightness": brightness,
                "range": rbx_range,
            }
        )

    kept.sort(key=lambda pl: (pl["pos"][0], pl["pos"][1], pl["pos"][2]))
    return kept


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
            lines.append(
                f"\t\t{{ pos = {{ {p[0]}, {p[1]}, {p[2]} }}, color = {_rgb(c)}, "
                f"brightness = {pl['brightness']}, range = {pl['range']} }},"
            )
        lines.append("\t},")
    lines.append("})")
    return lines


def music_id(music_files: Sequence[str]) -> str:
    """MusicCatalog id for a track: first ``.music`` file's stem (``egypt.music`` -> ``egypt``)."""
    return Path(music_files[0]).stem if music_files else ""
