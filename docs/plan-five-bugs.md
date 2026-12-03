<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Plan: nitro cap, fortmagma laps, minigolf lighting/ball texture, movable-prop damping

Status: PLAN ONLY, awaiting approval. Nothing has been edited except this file.
Upstream pin: STK 1.5 rev 18627 (`../stk-code`, `../stk-assets`).

## Findings so far (static reads only)

### 1. Nitro
- Upstream re-issues `increaseMaxSpeed(MS_INCREASE_NITRO, ...)` every tick while `increase_speed` is true
  (`kart.cpp:L2268-L2295`). `duration` is reset every tick, so fade-out (`max_speed.cpp` `SpeedIncrease::update`,
  `m_duration < -m_fade_out_time`) only starts after re-issuing stops.
- `Nitro.lua` (`Nitro.update`) and `MaxSpeed.lua` (`updateIncreaseEntry`, `MaxSpeed.update`) look like faithful
  ports of that logic, so the sag is NOT obvious from reading. Candidate causes to test, in order:
  a. `KartSolver.lua:L2056-L2068`: `Nitro.update` runs between `MaxSpeed.update(1)` and `MaxSpeed.update(0)`, but
     `Nitro.isControlEngaged` needs `input.accel > 0`. Check whether the nitro key or accel drops out of the
     input at the client or server (prediction input packing).
  b. `isOnGround` gating (`kart.cpp:L2268`): any airborne tick stops re-issue and starts fade. `effectiveCapSpeed`
     in `MaxSpeed.update` flips to `MAX_SPEED_AIRBORNE` in the air, so check the ground flag flicker on bumps.
  c. `KartSolver.lua:L2081-L2084`: `getActualWheelForce` adds `additionalEngineForce` only below the top gear
     ratio and scales it by `overGearAddForceMult` above it. `applyAirFriction` (`L1445`) then subtracts a
     nonlinear drag that may exceed 300 N engine force near `max + 5`.
     This is a plausible real hover-above-cap cause. Compare against `kart.cpp:L2738-L2773`.
  d. `energyToMinRatio < 1` (low reserve) shortens `duration`; only matters if re-issue stops.
- Step 0 is a Lune repro that logs per-tick speed, `currentMaxSpeed`, `nitro.active`, `minNitroTicks`, and
  `isOnGround`. The fix targets whatever the repro shows. I will not guess.
- Constraints: stay in `Nitro.lua`/`KartSolver.lua`, fixed 120 Hz, no new snapshot fields (or update
  `captureNetState`/`applyNetState` plus the round-trip test).

### 2. Fortmagma checks (`scene.xml:L543-L553`)
- Chain: lap(0) -> line1 -> line2 -> {3,4} -> lap. `min-height` is 22.48-41.15, so the lines sit high.
- `CheckManager.crossesCheckLine` (`L46-L85`) uses `min(p1.y,p2.y)-1` .. `max(p1.y,p2.y)+4`, the same band as
  `check_line.cpp:L86-L103`. `track_emit.py:L343-L346` sets both endpoints' Y to `min-height`.
- Upstream also keeps a taller `m_check_plane[2]` (over = 10 m, `check_line.cpp:L108-L120`), used only when
  `ignore-height` is set. Fortmagma does not set `ignore-height`. So a 1:1 port is already as strict as STK.
- Likely misses: a kart over a lava jump is more than 4 m above `min-height`, or the discrete-step segment test
  tunnels at speed, or `byGroup[progress.nextCheckpoint]` skips a branch (line 2 -> lines 3 and 4 share group 3/4).
- Step: build a Lune route replay over the exported `FortmagmaData.checkpoints` (not `*CollisionData.lua`) for
  both branches, with a jump-height sweep, to find the real failure before changing anything.
- If it is height, widen only for fortmagma (or honor an explicit per-track override) and log it in
  `docs/divergences.md`.

### 3. Minigolf lighting
- Upstream `<sun>` (`scene.xml:L156`): ambient `45 58 87`, diffuse `238 255 151`, specular `255 255 255`, fog
  `93 118 153`, fog 75-300 m.
- Ambient `45 58 87` is genuinely dark, so a 1:1 port is dark. Brightening is a logged divergence (engine limit:
  Roblox has no STK per-light shadow/fill). Tunnel `<light>` nodes were not found by my grep of `scene.xml`
  (only the sun matched `<light`/`<sun`).
  I still need to check the library/`.spm` side and `track_emit.py` light export for point lights.
- Plan: raise `Lighting.Ambient`/`OutdoorAmbient`/`ExposureCompensation` for this track in the registry or
  emitter, and add tunnel `PointLight`s from upstream light nodes if any exist, otherwise a few fill lights
  placed from converter-derived tunnel bounds (not hand-placed in Studio).

### 4. Golf ball texture
- Scene objects use `model="Golfball.spm"` (`scene.xml:L120-L134`, 8 balls, `mass=15`) and the cannon uses
  `Golfball_cannon.spm`.
- To check: whether the export binds mesh and texture for `kind="movable"` (the emitter's movable path writes
  only half-extents, no mesh/texture fields), so the runtime likely renders a plain sphere `Part`.
- Fix: carry the model's mesh and material texture into the movable spec. Reuse `roblox_assets.json` entries if
  the texture is already uploaded. Only if it is not, open exactly one PNG (golf ball), do the `AGENTS.md` ToS
  check (no URLs, donation text, QR, or logos), upload with `--tos-verified`, and add `assets/CREDITS.md`
  (with the coverage-scope column).

### 5. Movable props
- The runtime is `src/shared/sim/TrackObjectWorld.lua` (custom solver, `stepMovables` at `L612`), not Roblox
  physics, so `CustomPhysicalProperties` does not apply. Damping and friction come from the emitted spec or
  from `TrackObjectTuning.object.DEFAULT_*`.
- Upstream `physical_object.cpp:L605-L609` sets friction/restitution/damping from the XML. Hits only push a kart
  into the body (impulse by `applyObstacleContact`, `TrackObjectWorld.lua:L568-L574`).
- Likely causes:
  - Boxes (volcano signs, `mass=30`, `scene.xml:L41-L48`) slide with `friction*g*dt` deceleration, and a low
    default friction makes that long.
  - Spheres (golf balls) only lose speed through `angularDamping` on the ground (`L653-L663`), so a low default
    means long rolls.
  - No cap on impulse transferred from a kart.
- Plan: first read `TrackObjectTuning` defaults and compare them with Bullet defaults (`btRigidBody` damping
  0/0, friction 0.5, so STK itself has little damping and the Bullet contact solver provides the stopping
  power). Then:
  - add rolling-resistance and box-ground-drag terms that reproduce Bullet's observed stopping distance
    (documented in `divergences.md`);
  - cap the kart-to-object impulse using STK mass ratios;
  - keep upstream `reset`/`reset-when-below`.
- Server and client run the same shared step, so parity is preserved. Add Lune coverage.

## Work order
1. Lune repros for nitro and fortmagma (failing first).
2. Fix nitro (`Nitro.lua`/`KartSolver.lua`) plus test (a).
3. Fix fortmagma check handling plus route test (b).
4. Movable props in `TrackObjectWorld.lua` and `track_emit.py`, plus tests.
5. Minigolf lighting and golf ball mesh/texture (emitter, registry, ToS gate if upload needed). Regenerate the
   track data via `tools/stk2rbx`, not by hand.
6. Update `docs/divergences.md`, `docs/port-map.md`, and `docs/decisions.md`.
7. Run `test_stk2rbx.py`, `stylua --check`, `selene`, `luau-lsp analyze`, `lune run tests/run.luau`, and `rojo build`.
   Paste the real output.
8. Studio MCP text-only checks (nitro 3 s speed log, fortmagma lap sweep, minigolf lighting/ball mesh+texture
   plus displacement, volcano signs displacement). No screenshots. Say that visuals and feel need a human playtest.
9. Commit only task files and push (never force, never `.rbxl`).

## Open questions
- Brightness target for minigolf: match STK's sun literally (dark), or accept a logged divergence to brighten?
  I recommend the divergence, as the request implies.
- Fortmagma: OK to add a track-specific vertical-tolerance divergence if the replay shows jumps above the 4 m band?
