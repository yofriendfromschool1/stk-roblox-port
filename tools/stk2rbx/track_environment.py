# SPDX-License-Identifier: GPL-3.0-or-later
"""Per-track lighting, fog and sky metadata from scene.xml / track.xml for ``<Id>Data.lua``.

Upstream references (STK 1.5):
  - src/tracks/track.cpp:L2419-L2550  scene.xml ``<sun>``, ``<sky-box>``, ``<sky-color>``, fog attributes
  - src/tracks/track.cpp:L2224-L2240  sky box textures: top, bottom, then the four sides
  - src/graphics/irr_driver.cpp:L1722-L1728  addSkyBox(top, bottom, left, right, front, back)
"""

from __future__ import annotations

import re
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Optional, Sequence

SKY_FACES = ("top", "bottom", "left", "right", "front", "back")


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
    if sun is not None:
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
            env["skyBoxFiles"] = dict(zip(SKY_FACES, names))
    shaft = root.find("lightshaft")
    if shaft is not None:
        env["lightshaft"] = {
            "color": _ints(shaft.get("color"), (255, 255, 255))[:3],
            "opacity": float(shaft.get("opacity", "1")),
        }
    return env


def sky_texture_names(env: dict[str, Any]) -> list[str]:
    return sorted(set(env.get("skyBoxFiles", {}).values()))


def _rgb(c: Sequence[int]) -> str:
    return f"{{ {c[0]}, {c[1]}, {c[2]} }}"


def environment_lua(env: dict[str, Any], sky_ids: Optional[dict[str, str]] = None) -> list[str]:
    """Lua lines assigning ``SandtrackData.environment`` (module name is rewritten by the emitter).

    ``sky_ids`` maps sky texture file name to the ``rbxassetid://`` id of its (substitute) image.
    """
    lines = ["SandtrackData.environment = table.freeze({"]
    lines.append(f"\tisDuringDay = {'true' if env['isDuringDay'] else 'false'},")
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
    files = env.get("skyBoxFiles")
    if files and sky_ids:
        faces = ", ".join(f'{face} = "{sky_ids.get(files[face], "")}"' for face in SKY_FACES)
        lines.append(f"\tskyBox = {{ {faces} }},")
    shaft = env.get("lightshaft")
    if shaft:
        lines.append(f"\tlightshaft = {{ color = {_rgb(shaft['color'])}, opacity = {shaft['opacity']} }},")
    lines.append("})")
    return lines


def music_id(music_files: Sequence[str]) -> str:
    """MusicCatalog id for a track: first ``.music`` file's stem (``egypt.music`` -> ``egypt``)."""
    return Path(music_files[0]).stem if music_files else ""
