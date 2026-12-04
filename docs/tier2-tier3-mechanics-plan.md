# Implementation Plan: Remaining Tier 2 & Tier 3 STK 1.5 Track Mechanics

> **Status (library objects):** library movables and library moving obstacles are ported and tested (`tools/stk2rbx/track_scene.py`, `TrackObjectWorld`, `tests/LibraryTrackObjects.spec.luau`); the five tracks below no longer carry Tier 3 mechanics in `docs/track-audit.md`. Their tier counts below are the original audit. Porting and uploading `candela_city`, `cocoa_temple`, `cornfield_crossing` and `gran_paradiso_island` is still to do, and the music for `candela_city` and `cocoa_temple` is unlicensed upstream (see the audit notes for the fallbacks).

## Goal Description
Implement the shared simulation, converter (`tools/stk2rbx`), AI, and server/client presentation mechanics required to unblock the final 6 unported SuperTuxKart 1.5 (SVN rev 18627) tracks in `docs/track-audit.md`:
- `black_forest` (Tier 2): `sfx-emitter×17`
- `candela_city` (Tier 3): `library-moving-obstacle×2`, `sfx-emitter×1`, `billboard×12`
- `cocoa_temple` (Tier 3): `library-movable-physics×200`, `sfx-emitter×9`, `action-trigger×11`
- `cornfield_crossing` (Tier 3): `library-movable-physics×126`
- `gran_paradiso_island` (Tier 3): `library-movable-physics×149`, `sfx-emitter×2`, `action-trigger×4`
- `hacienda` (Tier 3): `library-movable-physics×4`, `billboard×1`

All material flags used by these 6 tracks (`reset`, `falling-effect`, `ignore`, `slowdown`, `high-adhesion`, `has-gravity`, `zipper`, `mudwater.png`) are already handled in `src/shared/track/SurfaceMaterials.lua` and `src/shared/sim/KartSolver.lua`. No tracks will be batch-ported in this phase; this plan builds and verifies the shared mechanics and pipeline only.

## User Review Required
> [!IMPORTANT]
> **Audio asset policy for `sfx-emitter`:** Upstream `sfx-emitter` nodes reference `.ogg` files (e.g., `exotic-birds.ogg`, `river_loop.ogg`, `waterfall_loop_2.ogg`, `cow.ogg`, `steamLocomotive.ogg`, `airplane_jetEngine.ogg`, `sara_airport_pa.ogg`, `lenautile_restaurant.ogg`). Until each track's ambient SFX are audited and uploaded to `SfxCatalog.lua`, `TrackSfxPresenter` will gracefully skip emitters whose `sound` stem is not registered in `SfxCatalog` (zero console/sound load errors).

> [!NOTE]
> **AngelScript `action-trigger` actions:** Upstream `TrackObjectPresentationActionTrigger` invokes AngelScript callbacks (`track_object_presentation.cpp:L1210-L1226`). Across all remaining tracks, the only `action-trigger` is `stklib_monkeyCheering_a::throwBanana` (`cocoa_temple` ×11, `gran_paradiso_island` ×4). We will implement the full deterministic `CheckTrigger` / `CheckSphere` / `CheckCylinder` runtime and dispatch known trigger actions (including `throwBanana` visual/event pulse) in pure Luau rather than embedding an AngelScript interpreter (logged in `docs/divergences.md` as an accepted engine-limit divergence).

## Proposed Changes

### 1. Converter Pipeline (`tools/stk2rbx`)

#### [MODIFY] `tools/stk2rbx/track_emit.py` (and helper `tools/stk2rbx/track_scene.py` as needed)
- **Library-nested `movable` physics & `animation` movers** (ported from `src/tracks/track_object.cpp:L160-L168, L268-L326`, `src/physics/physical_object.cpp:L68-L160`):
  - Traverse `<library>` instances in `tracks/<id>/scene.xml` into `library/<name>/node.xml`.
  - For `<object type="movable">` children (e.g., `stklib_aztekVase_a`, `stklib_fitchBarrel_a`):
    - Compose world transform in STK space `T_world = T_parent_lib * T_child` (matching `track_object.cpp:L268-L305` unparenting for Bullet) before applying `S = diag(1, 1, -1)` when emitting to Roblox coordinates.
    - Preserve `if="false"` (`ifCond = "false"`) so smash-shard children (like `stklib_fitchBarrel_a`'s 7 shards) stay disabled and do not consume the 16-body dynamic cap (`track_object_manager.cpp:L78-L90`).
    - Assign deterministic unique IDs (`Lib_<index>_<childId>`) and tag matching visual `Props` `MeshPart`s in `emit_track_rbxmx` with `TrackObjectId` so `TrackObjectPresenter` drives their `CFrame` and visibility.
  - For `<object type="animation">` children with `<curve>` and non-ghost/non-none `interaction` (e.g., `candela_city`'s `gfx_fireworkTubeBlueSparks_a`):
    - Emit as `kind = "mover"` in `trackObjects` with `parentPos`, `parentHpr`, `parentScale` (in STK space, converted via `S = diag(1, 1, -1)` at evaluation time or pre-composed) so local IPO curves evaluate in library-local space and transform cleanly into world space.
- **Action Triggers** (ported from `src/tracks/track_object.cpp:L178-L184`, `src/tracks/track_object_presentation.cpp:L1103-L1174`):
  - Parse `<object type="action-trigger">` at both track level and inside `<library>` (`node.xml`, transforming `m_init_xyz` by `lm * rm * sm` per `track_object_presentation.cpp:L1136-L1155`).
  - Emit `actionTriggers` table in `<Id>Data.lua` (omitted when empty so existing committed `<Id>Data.lua` files remain byte-identical) with fields: `id`, `triggerType` (`"point"` | `"cylinder"`), `pos` (STK metres, `S = diag(1, 1, -1)` applied at runtime or stored in STK metres consistent with `checkpoints`/`cannons`), `distance` / `radius`, `height`, `action`, `reenableTimeoutSec`, `libraryId`, `libraryName`, `triggeredObject`.
- **Positional SFX Emitters** (ported from `src/tracks/track_object.cpp:L169-L177`, `src/tracks/track_object_presentation.cpp:L658-L727`):
  - Parse `<object type="sfx-emitter">` (track-level and library-level) with `sound`, `pos`, `rolloff` (default `0.5`), `volume` (default `1.0`), `maxDist` (default `390.0`), `playWhenNear` (default `false`), `distance` (default `1.0`), `conditions`.
  - Emit `sfxEmitters` table in `<Id>Data.lua` only when non-empty.
- **Billboards** (ported from `src/tracks/track_object.cpp:L185-L188`, `src/tracks/track_object_presentation.cpp:L802-L828`):
  - Parse `<object type="billboard">` (track-level and library-level, composing `pos` with parent library transform).
  - Emit `billboards` table in `<Id>Data.lua` only when non-empty, with `id`, `texture`, `imageId`, `pos`, `width`, `height`, `fadeout`, `fadeStart` (default `50.0`), `fadeEnd` (default `150.0`).

---

### 2. Shared Pure-Luau Simulation & Triggers (`src/shared/`)

#### [NEW] `src/shared/race/CheckTrigger.lua`
Pure-Luau deterministic trigger evaluator (zero Roblox API, 120 Hz tick-derived timers — never `tick()`/`os.clock()`):
- **`CheckTrigger` (point sphere)** — ported from `src/tracks/check_trigger.cpp:L28-L55`:
  - Triggers when `(kartPos - center)^2 < distance^2` and `currentTick >= lastTriggeredTick + COOLDOWN_TICKS` (`COOLDOWN_TICKS = 240`, i.e., `2000 ms` at 120 Hz per `check_trigger.cpp:L46`).
  - Also enforces `TrackObjectPresentationActionTrigger`'s `reenable-timeout` (`track_object_presentation.cpp:L1126-L1128, L1200-L1205`): `currentTick >= reenableAtTick`, updating `reenableAtTick = currentTick + math.round(reenableTimeoutSec * 120)`.
- **`CheckSphere`** — ported from `src/tracks/check_sphere.cpp:L33-L73`:
  - Tracks per-kart `isInside[kartId]` and triggers on outside→inside or inside→outside transitions (`(oldDist2 >= r2 and newDist2 < r2) or (oldDist2 < r2 and newDist2 >= r2)`).
- **`CheckCylinder`** — ported from `src/tracks/check_cylinder.cpp:L29-L81`:
  - 2D XZ enter/leave cylinder check matching upstream `check_cylinder.cpp:L65-L75`.
- **State & Net Parity:**
  - `CheckTrigger.create(specs)` / `CheckTrigger.reset(world)`
  - `CheckTrigger.stepKart(world, kartId, oldPos, newPos, currentTick)` -> returns list of fired trigger events `{ triggerId, action, triggeredObject, kartId, tick }`
  - `CheckTrigger.captureNetState(world)` / `CheckTrigger.applyNetState(world, netState)` for exact deterministic rollback/reconciliation round-trips.

#### [MODIFY] `src/shared/sim/TrackObjectWorld.lua`
- Support optional parent-library transform (`parentPos`, `parentHpr`, `parentScale`) on `mover` specs so library-nested IPO animations (`library-moving-obstacle`) compose `T_parent * T_ipo(t)` identically on server and client.
- Expose `TrackObjectWorld.getActiveHazardPositions(world)` returning world-space `{ pos, radius, kind }` for active `explode` / `reset` / `flatten` movers so `AIController` can steer around them.

#### [MODIFY] `src/shared/track/TrackRegistry.lua`
- Extend `TrackConfig` with optional fields (defaulting to `{}`):
  - `actionTriggers: { CheckTrigger.TriggerSpec }`
  - `sfxEmitters: { SfxEmitterSpec }`
  - `billboards: { BillboardSpec }`
- Preserve all new fields in `TrackRegistry.getOriented(trackId, reverse)`.

#### [MODIFY] `src/shared/sim/KartSolver.lua` & `src/shared/race/CheckManager.lua`
- Keep `KartSolver.captureNetState` / `KartSolver.applyNetState` deterministic and compatible; verify no regressions on material flags (`has-gravity`, `high-adhesion`, `zipper`, `slowdown`, `reset`, `falling-effect`).

#### [MODIFY] `src/shared/ai/AIController.lua`
- Accept optional active hazard movers (`explode`/`reset`/`flatten` from `TrackObjectWorld.getActiveHazardPositions`) in AI steering evaluation so AI karts bias laterally away from approaching moving hazards along the driveline without oscillating or leaving the road.

---

### 3. Server & Client Integration (`src/server/`, `src/client/`)

#### [MODIFY] `src/server/GreyboxKartServer.lua`
- Instantiate `CheckTrigger` world on track load (`CheckTrigger.create(activeTrack.actionTriggers)`), reset on race restart / track switch, and step for all player and AI karts at 120 Hz alongside `TrackObjectWorld.collideKart`.
- Replicate triggered action events to clients via a lightweight `TrackTriggers` RemoteEvent (or piggybacked on `TrackObjects` sync) and pass `TrackObjectWorld.getActiveHazardPositions(trackObjectWorld)` to AI updates.

#### [MODIFY] `src/client/GreyboxKartClient.client.lua`
- Run matching `CheckTrigger` prediction for the local kart during 120 Hz simulation/reconciliation and reset cleanly on track switch.
- Mount & tear down client presenters for:
  - **Positional SFX emitters** (`TrackSfxPresenter.lua` [NEW]): anchored `CanCollide = false, CanQuery = false` parts with `Sound` instances (`RollOffMode = Inverse`, `RollOffMaxDistance`, `Volume`, `Looped`), skipping un-uploaded sounds cleanly (zero errors), triggering `playWhenNear` emitters via `CheckTrigger`, and destroying all parts on track switch.
  - **Billboards** (`BillboardPresenter.lua` [NEW]): anchored `CanCollide = false, CanQuery = false` parts with `BillboardGui` + `ImageLabel`, applying STK's `fadeout` linear alpha ramp (`track_object_presentation.cpp:L835-L858`) in `RenderStepped`, and destroying all parts on track switch.
  - **Library movers/movables** (`TrackObjectPresenter.lua`): ensure `Props` children tagged with `TrackObjectId` are discovered and driven alongside `Visuals` children, and reset cleanly on track switch.

---

### 4. Documentation & Divergences
#### [MODIFY] `docs/divergences.md`
- Log the AngelScript `action-trigger` -> pure-Luau action dispatch divergence (engine limit: Roblox has no AngelScript VM) and the un-uploaded `sfx-emitter` graceful skip behavior.

## Verification Plan

### Automated Tests
1. **Python converter unit tests:**
   - Add tests in `tools/stk2rbx/test_stk2rbx.py` covering:
     - Library-nested `movable` physics extraction with `T_parent * T_child` composition and `S = diag(1, 1, -1)` handedness, plus `if="false"` preservation (`stklib_fitchBarrel_a` pattern).
     - Library-nested IPO `mover` extraction (`gfx_fireworkTubeBlueSparks_a` pattern).
     - `action-trigger` (`point` and `cylinder`, both track-level and library-level with `lm * rm * sm` transform).
     - `sfx-emitter` and `billboard` parsing & emission (and verifying empty lists emit nothing).
   - Run: `python -m unittest tools/stk2rbx/test_stk2rbx.py`
2. **Deterministic Luau unit tests (Lune):**
   - Add `tests/CheckTrigger.spec.luau` testing `CheckTrigger` (240-tick cooldown, `reenableTimeout`, distance² check), `CheckSphere` (enter/exit transitions), `CheckCylinder` (2D XZ enter/exit), `captureNetState` / `applyNetState` round-trip, and `reset()`.
   - Extend `tests/TrackObjectWorld.spec.luau` for library-parented IPO movers, `if="false"` library movables not consuming the 16-body cap, and `getActiveHazardPositions`.
   - Extend `tests/AIController` / `tests/CannonAI.spec.luau` (or new `tests/HazardAI.spec.luau`) verifying AI lateral avoidance of approaching `explode` movers.
   - Run full verification suite:
     ```powershell
     if (!(Test-Path types/globalTypes.d.luau)) { throw "Missing types/globalTypes.d.luau" }
     stylua --check src/ tests/
     selene src/ tests/
     luau-lsp analyze --definitions=@roblox=types/globalTypes.d.luau --sourcemap sourcemap.json src/
     lune run tests/run.luau
     rojo build -o OpenKart.rbxl
     ```

### Manual Verification
- After implementation (and later when porting the 6 tracks), human playtesting in Roblox Studio is required to verify feel, AI avoidance smoothness, billboard fadeout visuals, and 3D positional audio attenuation.
