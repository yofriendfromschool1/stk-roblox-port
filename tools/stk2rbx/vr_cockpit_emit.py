# SPDX-License-Identifier: GPL-3.0-or-later
"""Per-kart VR cockpit measurements from the pinned kart meshes.

ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_avatar.cpp:L300-L560 (VRAvatar::findWheel: the visible steering wheel's
hub, column and radius from the vertices skinned to the steering bone) and src/vr/vr_dash.cpp:L446-L560
(VRDash::fit: move the dashboard so the kart's own bodywork does not stand in front of the gauges).

The reference measures these at load from the vertex buffers; a Roblox client cannot read them cheaply, so they are
measured here and written to src/shared/vr/VRKartCockpit.lua. All points are in skeleton space (the space of the
generated kart skeleton tables: STK model space with Z negated).

    lune run tools/vr/rig_skips            # which joints are head / arm (VRRig)
    python -m tools.stk2rbx.vr_cockpit_emit
"""

from __future__ import annotations

import json
import math
import xml.etree.ElementTree as ET
from pathlib import Path

from .kart_anim import SkinSampler, read_animation_frames
from .spm_armature import affine_inverse, mat_apply, mat_mul, read_spm_armatures

REPO = Path(__file__).resolve().parents[2]
KARTS_ROOT = Path(r"C:\dev\stk-assets\karts")
SKIPS = REPO / "tools" / "vr" / "rig_skips.json"
OUT = REPO / "src" / "shared" / "vr" / "VRKartCockpit.lua"

Vec = tuple[float, float, float]


def add(a: Vec, b: Vec) -> Vec:
    return (a[0] + b[0], a[1] + b[1], a[2] + b[2])


def sub(a: Vec, b: Vec) -> Vec:
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def mul(a: Vec, s: float) -> Vec:
    return (a[0] * s, a[1] * s, a[2] * s)


def dot(a: Vec, b: Vec) -> float:
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def cross(a: Vec, b: Vec) -> Vec:
    return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])


def length(a: Vec) -> float:
    return math.sqrt(dot(a, a))


def norm(a: Vec) -> Vec:
    n = length(a)
    return mul(a, 1.0 / n) if n > 1e-12 else (0.0, 0.0, 0.0)


def rbx(v: Vec) -> Vec:
    return (v[0], v[1], -v[2])


def flat_axis(points: list[Vec]) -> Vec:
    """The direction in which the wheel's vertices spread least (power iteration on trace*I - covariance)."""
    mean = mul((sum(p[0] for p in points), sum(p[1] for p in points), sum(p[2] for p in points)), 1.0 / len(points))
    m = [[0.0] * 3 for _ in range(3)]
    for p in points:
        d = sub(p, mean)
        for i in range(3):
            for j in range(3):
                m[i][j] += d[i] * d[j]
    trace = m[0][0] + m[1][1] + m[2][2]
    axis: Vec = (0.1, 0.6, -0.8)
    for _ in range(64):
        if trace <= 0.0:
            break
        axis = norm(tuple(trace * axis[i] - sum(m[i][j] * axis[j] for j in range(3)) for i in range(3)))  # type: ignore[arg-type]
    return axis


def find_wheel(arms, sampler: SkinSampler, frames: dict[str, int]):
    """Hub (rim centre), column (towards the driver) and radius, STK model space, straight ahead."""
    steer = next(
        (i for i, n in enumerate(sampler.names) if "steer" in n.lower() or "volant" in n.lower()),
        None,
    )
    if steer is None:
        return None
    mesh = arms[0]
    pts = [mesh.vertex_positions[v] for v, (js, _) in enumerate(mesh.vertex_skin) if js[0] == steer]
    if len(pts) < 8:
        return None
    lo = tuple(min(p[i] for p in pts) for i in range(3))
    hi = tuple(max(p[i] for p in pts) for i in range(3))
    centre: Vec = mul(add(lo, hi), 0.5)  # type: ignore[arg-type]
    straight = frames.get("straight", -1)
    left = frames.get("left", -1)
    posed = None
    hub = axis = None
    left_turn = 0.0
    from_animation = False
    if straight >= 0:
        posed = sampler.skin_matrices(straight)[steer]
        centre = mat_apply(posed, centre)
        if left >= 0 and left != straight:
            turn = mat_mul(sampler.skin_matrices(left)[steer], affine_inverse(posed))
            n = (turn[2][1] - turn[1][2], turn[0][2] - turn[2][0], turn[1][0] - turn[0][1])
            sine = 0.5 * length(n)
            angle = math.atan2(sine, 0.5 * (turn[0][0] + turn[1][1] + turn[2][2] - 1))
            if angle > 0.09 and sine > 0.02:
                n = norm(n)
                moved = mat_apply(turn, centre)
                d = sub(moved, centre)
                d = sub(d, mul(n, dot(d, n)))
                r = sub(mul(cross(d, n), 0.5 / math.tan(angle * 0.5)), mul(d, 0.5))
                hub = sub(centre, r)
                axis = n
                left_turn = angle
                from_animation = True
    if not from_animation:
        axis = flat_axis(pts)
        if posed is not None:
            axis = norm(sub(mat_apply(posed, axis), mat_apply(posed, (0.0, 0.0, 0.0))))
        hub = centre
    assert axis is not None and hub is not None
    # towards the driver: backwards (STK model space has +Z forward)
    if axis[2] > 0.0:
        axis = mul(axis, -1)
        left_turn = -left_turn
    if not from_animation and -0.35 < -axis[2] < 0.35 and -axis[2] < 0.35:
        axis = norm((0.0, 0.55, -0.84))
    rim = [mat_apply(posed, p) if posed is not None else p for p in pts]

    def radial(p: Vec) -> float:
        d = sub(p, hub)
        return length(sub(d, mul(axis, dot(d, axis))))

    outer = max(radial(p) for p in rim)
    ring = [p for p in rim if radial(p) > 0.75 * outer]
    if ring:
        mean = mul((sum(p[0] for p in ring), sum(p[1] for p in ring), sum(p[2] for p in ring)), 1.0 / len(ring))
        centre = add(hub, mul(axis, dot(sub(mean, hub), axis)))
    else:
        centre = hub
    return {
        "joint": sampler.names[steer],
        "hub": centre,
        "axis": axis,
        "radius": outer,
        "leftLockDeg": math.degrees(left_turn),
        "source": "animation" if from_animation else "shape",
    }


# Dashboard fit ----------------------------------------------------------------------------------------------------
# Same layout as src/shared/vr/VRCockpitLayout.lua (vr_dash.hpp:L27-L45), in Roblox axes (-Z forward).

DOWN, FWD = 0.195, 0.52
CHW, CHH, CRIGHT, CDOWN, SHW, SHH = 0.130, 0.065, 0.255, 0.010, 0.051, 0.0595
PLACES = [
    (1.0, 0.0), (0.8, 0.0), (1.0, 0.025), (0.8, 0.025), (0.65, 0.0), (1.0, 0.05), (0.8, 0.05), (0.65, 0.025),
    (1.0, 0.075), (0.65, 0.05), (0.8, 0.075), (0.65, 0.075), (0.5, 0.05), (0.5, 0.09),
]


def facing(centre: Vec, eye: Vec):
    n = norm(sub(eye, centre))
    r = norm(sub((1.0, 0.0, 0.0), mul(n, n[0])))
    u = norm(cross(n, r))
    if u[1] < 0:
        u = mul(u, -1)
    return r, u


def blocked(tris, a: Vec, b: Vec) -> bool:
    d = sub(b, a)
    for p0, p1, p2 in tris:
        e1, e2 = sub(p1, p0), sub(p2, p0)
        p = cross(d, e2)
        det = dot(e1, p)
        if abs(det) < 1e-10:
            continue
        s = sub(a, p0)
        u = dot(s, p) / det
        if u < 0.0 or u > 1.0:
            continue
        q = cross(s, e1)
        v = dot(d, q) / det
        if v < 0.0 or u + v > 1.0:
            continue
        t = dot(e2, q) / det
        if 0.02 < t < 1.0:
            return True
    return False


def fit_dash(tris, eye: Vec, wheel_z: float | None):
    near = []
    for t in tris:
        mid = mul(add(add(t[0], t[1]), t[2]), 1.0 / 3.0)
        if length(sub(mid, eye)) < 1.0 and mid[2] < eye[2] + 0.15:
            near.append(t)
    best, chosen = 1 << 20, (1.0, 0.0)
    for distance, raised in PLACES:
        centre = add(eye, (0.0, (raised - DOWN) * distance, -FWD * distance))
        if wheel_z is not None:
            centre = (centre[0], centre[1], min(centre[2], wheel_z - 0.10 * distance))
        s = distance
        cr, cu = facing(centre, eye)
        side = add(centre, mul((CRIGHT, -CDOWN, 0.01), s))
        kr, ku = facing(side, eye)
        count = 0
        for row in range(3):
            for col in range(5):
                x, y = (col - 2) * 0.45, (row - 1) * 0.6 + 0.1
                point = add(centre, mul(add(mul(cr, x * CHW), mul(cu, y * CHH)), s))
                count += 2 if blocked(near, eye, point) else 0
                point = add(side, mul(add(mul(kr, x * 2.0 * SHW), mul(ku, y * SHH)), s))
                count += 1 if blocked(near, eye, point) else 0
        if count < best:
            best, chosen = count, (distance, raised)
        if count == 0:
            break
    return chosen, best


def measure(kart: str, skips: list[str]):
    kart_dir = KARTS_ROOT / kart
    model = ET.parse(kart_dir / "kart.xml").getroot().get("model-file")
    frames, _ = read_animation_frames(kart_dir / "kart.xml")
    arms = read_spm_armatures(kart_dir / str(model))
    sampler = SkinSampler(arms)
    mesh = arms[0]
    wheel = find_wheel(arms, sampler, frames)

    mats = sampler.skin_matrices(frames.get("straight", 0))
    posed = [rbx(sampler.skin_vertex(mats, p, js, ws)) for p, (js, ws) in zip(mesh.vertex_positions, mesh.vertex_skin)]
    lo = [min(p[i] for p in posed) for i in range(3)]
    hi = [max(p[i] for p in posed) for i in range(3)]
    width, height, depth = hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]

    # Eye anchor as the runtime places it (vr_avatar.cpp:L650-L680): above the head bone, else the default seat.
    eye: Vec = (0.0, max(0.62, height * 0.8), depth * 0.10)
    head = next((i for i, n in enumerate(sampler.names) if n.lower().split(".")[-1] == "head" or n.lower() == "def-head"), None)
    if head is not None:
        for a in arms:
            local = head - a.joint_offset
            if 0 <= local < a.used_count:
                bind = sampler.bind[arms.index(a)][local]
                origin = (bind[0][3], bind[1][3], bind[2][3])
                at = rbx(mat_apply(mats[head], origin))
                at = add(at, (0.0, height * 0.12, 0.0))
                if max(0.3, height * 0.3) < at[1] < max(1.2, height * 1.6) and abs(at[0]) < 0.5 * width + 0.2:
                    eye = at

    skip = set(skips)
    if wheel is not None:
        skip.add(wheel["joint"])

    def solid(v: int) -> bool:
        return sampler.names[mesh.vertex_skin[v][0][0]] not in skip if mesh.vertex_skin[v][0][0] >= 0 else True

    tris = []
    idx = mesh.indices
    for i in range(0, len(idx) - 2, 3):
        a, b, c = idx[i], idx[i + 1], idx[i + 2]
        if solid(a) and solid(b) and solid(c):
            tris.append((posed[a], posed[b], posed[c]))

    wheel_z = None
    if wheel is not None:
        hub = rbx(wheel["hub"])
        if hub[2] < eye[2] and length(sub(hub, eye)) < 0.8:
            wheel_z = hub[2]
    fit, hidden = fit_dash(tris, eye, wheel_z)
    return wheel, fit, hidden


def fmt(v: Vec) -> str:
    return "{ " + ", ".join(f"{c:.4f}" for c in v) + " }"


def main() -> int:
    skips = json.loads(SKIPS.read_text(encoding="utf-8"))
    lines = [
        "--!strict",
        "-- src/shared/vr/VRKartCockpit.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        "-- AUTO-GENERATED by tools/stk2rbx/vr_cockpit_emit.py from the pinned STK 1.5 kart meshes. Do not edit by hand.",
        "-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_avatar.cpp:L300-L560 and src/vr/vr_dash.cpp:L446-L560.",
        "-- wheel: the model's steering wheel in skeleton space (hub = middle of the rim, axis points at the driver).",
        "-- dash: how far the dashboard is pulled in / raised so the bodywork does not hide the gauges.",
        "",
        "export type Wheel = { joint: string, hub: { number }, axis: { number }, radius: number }",
        "export type Kart = { wheel: Wheel?, dash: { distance: number, raise: number } }",
        "",
        "-- stylua: ignore",
        "local karts: { [string]: Kart } = {",
    ]
    for kart in sorted(skips):
        wheel, fit, hidden = measure(kart, skips[kart])
        entry = f'\t["{kart}"] = {{ '
        if wheel is not None:
            entry += (
                f'wheel = {{ joint = "{wheel["joint"]}", hub = {fmt(rbx(wheel["hub"]))}, '
                f'axis = {fmt(rbx(wheel["axis"]))}, radius = {wheel["radius"]:.4f} }}, '
            )
        entry += f"dash = {{ distance = {fit[0]}, raise = {fit[1]} }} }},"
        lines.append(entry)
        info = "no wheel" if wheel is None else (
            f"wheel r={wheel['radius']:.3f} from {wheel['source']}, left lock {wheel['leftLockDeg']:.0f} deg"
        )
        print(f"{kart}: {info}; dash {fit}, {hidden} of 45 sight points blocked")
    lines += ["}", "", "return karts", ""]
    OUT.write_text("\n".join(lines), encoding="utf-8", newline="\n")
    print("wrote", OUT)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
