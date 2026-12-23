# OpenKart Architectural Decisions

This log records Month 1+ engineering decisions and any future changes to baseline assumptions (`AGENTS.md`).

---

## 1. `120 Hz` Fixed-Timestep Accumulator (`src/shared/sim/FixedStep.lua`)
- **Decision:** Run deterministic physics simulation at `PHYSICS_FPS = 120` (`FIXED_DT = 1 / 120 s`) via an accumulator decoupled from variable `RunService.Heartbeat` `dt` (`MAX_FRAME_DT = 0.25 s`, `MAX_SUBSTEPS = 8`, remainder carry, debt drop + callback when capped).
- **Rationale:** Matches STK `1.5` (`data/stk_config.xml:L147`, `src/main_loop.cpp:L460-L463`), preserves integer 120 Hz tick timers (`Skidding`, `MaxSpeed`, timed knockback/rotation, nitro), and never assumes a fixed 60 Hz `Heartbeat` rate.
- **Multiplayer Clock & Debt-Shedding Invariants:**
  - `MAX_SUBSTEPS = 8` caps simulation at `8 / 120 ≈ 66.7 ms` per frame (`~15 fps`), shedding excess accumulator debt below `~15 fps`.
  - **Single authoritative clock:** Server `simTick` is the single authoritative simulation clock. When the server sheds debt (`onDebtDropped`), it must broadcast its authoritative `simTick` + snapshot so clients reconcile to the server's tick count rather than their own.
  - **Wall-clock race timers:** Race clocks, split times, and lap timers must use wall-clock time (`workspace:GetServerTimeNow()`), never accumulated simulation ticks (`simTick * FIXED_DT`), so a lagging server never yields slower race times.

## 2. Pure-Luau Rigid-Body Integrator & SI Metric Internal Units
- **Decision:** Kart chassis motion (`position`, `orientation`, `linearVel`, `angularVel`), suspension spring-damper forces, and tire forces are integrated in pure Luau using SI metric units (`m`, `kg`, `s`, `N`, `rad`), querying track geometry via an injected `WorldQuery` interface and writing interpolated anchored `CFrame`s for visual/collider presentation.
- **Rationale:** Enables identical execution in headless Lune tests (`lune run tests/run.luau`) and Roblox Server/Client prediction & reconciliation.

## 3. World Scale Lock (`METERS_PER_STUD = 1.0`)
- **Decision (Locked):** Boundary scale is locked to **`METERS_PER_STUD = 1.0`** (`1 stud = 1.0 m`) in [Units.lua](../src/shared/Units.lua) and [coords.py](../tools/stk2rbx/coords.py), paired with pure STK kart + driver meshes (`Players.CharacterAutoLoads = false`, no Roblox Humanoids/avatars, no Roblox Terrain). See `## Scale: METERS_PER_STUD = 1.0` below.
- **Rationale & Tiling Roadmap:** At `1.0 m/stud`, `sandtrack_track.spm` (`1724.9 × 232.7 × 1287.5 m`) fits within Roblox's `2048`-stud `BasePart.Size` cap on all three axes without spatial chunking. Other upstream tracks whose mesh or submesh bounds exceed `2048 m` still require spatial bucketing, so the spatial tiler remains on the `tools/stk2rbx` roadmap for multi-track support.

## 4. `rojo serve` vs. `rojo build` Workflow
- **Decision:** Keep `rojo serve` as the live Studio development loop, and treat `rojo build default.project.json -o openkart-dev.rbxl` as a CI/verification/publish build artifact only (never hand-edit `.rbxl` files).
- **Rationale:** Changes to `default.project.json` (e.g., adding `ReplicatedStorage.Assets.Items`) require restarting `rojo serve` and reconnecting the Studio plugin to avoid live-session vs. `.rbxl` build drift (`AGENTS.md` corresponding-source rule).

## 4.1 Baked `.rbxmx` MeshParts & Cached HUD Presentation
- **Decision:** Export converted kart models with native `MeshPart.InitialSize` (`MeshSize`) baked into `assets/roblox/karts/tux.rbxmx` instead of `.model.json` so built places skip runtime `InsertService:CreateMeshPartAsync` network fetches (keeping parallel `task.spawn` hydration in `KartAssetHydrator` only as a dev fallback when `MeshSize == 0`), drop the unused `Workspace.Tracks` Rojo mount (`461` redundant BaseParts), throttle HUD timer text to `10 Hz`, and cache HUD property writes so `CanvasGroup` radial masks only re-rasterize when values change. See [perf-baseline.md](perf-baseline.md) for measured Studio server 20-kart query timings.

## 5. Offline Track Conversion Boundary (`tools/stk2rbx`) & Reflection Audit
- **Decision:** Track layouts, drivelines, checkpoints, items, and meshes are parsed offline from pinned `stk-assets` by `tools/stk2rbx` (pure Python 3 stdlib, GPLv3+) into Rojo `.model.json` / converted assets. Driveline quads and checkpoints are emitted strictly as non-collidable, non-touchable query volumes (`CanCollide = false`, `CanTouch = false`, `CanQuery = true`, `Transparency = 1`).
- **Never audit geometry from Studio `BasePart.Size`:** Roblox silently clamps `BasePart.Size` to `2048` studs per axis (for example, `MainTrack`'s raw `6543.5 × 831.2 × 4598.1`-stud extent is truncated to `2048 × 831.2 × 2048` in Studio). Always perform bounding-box and cap audits directly from source `.spm`/`.b3d` files and emitted converter JSON/reports (`RawSizeStuds*` attributes and `build/*-report.json`), never by reading `BasePart.Size` back from Studio.
- **Reflection & Winding Mandate:** Converting left-handed Irrlicht (`+Z` forward) to right-handed Roblox (`-Z` forward) applies `S = diag(1, 1, -1)`, which is an **improper reflection (`det(S) = -1`)**. Therefore `flip_triangle_winding` (`i0, i1, i2` → `i0, i2, i1`) is mathematically mandatory and must never be removed, or converted meshes will render inside-out. (By contrast, orientation matrices transform via similarity `S * R_irr * S`, so `det(R_rbx) = det(S)^2 * det(R_irr) = +1`.)
- **`sandtrack_track.spm` Empirical Triangle Audit (`11,444` tris across `16` submeshes):**
  - `11,230` triangles agree directly (`dot > 0`) with stored outward vertex normals after `S` + `flip_triangle_winding`.
  - `178` zero-dot triangles (`148` `road.jpg`, `20` `sand.png`, `10` `texture_egypte.jpg`) all have `area = 0.00000000 m²` (degenerate zero-area slivers; safe to strip on mesh export).
  - `36` negative average-normal-dot triangles (`0` in `road.jpg` out of `3,064` road triangles; `30` in `texture_egypte.jpg`, `2` in `camel_col.jpg`, `2` in `sand.png`, `2` in `woodPost.png`): `3` are degenerate micro-tris (`area <= 1e-6 m²`) and `33` are valid triangles with mixed-sign per-vertex smooth normals spanning sharp creases. **`0 / 11,444` non-degenerate triangles have all three vertex normals opposing the geometric face normal**, confirming zero flipped submeshes and zero track surface winding holes (`test_sandtrack_spm_winding_audit` in `tools/stk2rbx/test_stk2rbx.py`).

## 6. Next-Phase Sequencing: Materials, Greybox Surface Patches & Thin-Mesh Probe
- **Decision:** Validate STK handling on real per-material physics parameters (`materials.xml`: sand slowdown, non-colliding water pass-through, reset triggers, `pyramidwall` high adhesion) in `KartSolver` + Lune tests and a material-patch greybox arena first, alongside ONE small `road.jpg` thin-mesh collision probe from `sandtrack_track.spm` (`tools/stk2rbx/road_probe.py`) before building the full `.spm` exporter and spatial tiler (still required for tracks exceeding `2048 m`).
- **Rationale:** `KartSolver` + `Skidding` + `MaxSpeed` can be tested offline in Lune and interactively on color-coded surface patches while verifying Roblox thin-mesh raycast collision fidelity (`PreciseConvexDecomposition` / `.glb`) on real STK road triangles before investing in full textured visual track export.

## 7. Thin-Mesh Collision Probe Findings (`sandtrack` `road.jpg`)
- **Probe Setup:** Extracted ONE contiguous 64-triangle `road.jpg` patch (`10.58 × 1.15 × 34.45` studs at `1.0 m/stud`) from `sandtrack_track.spm` (rev `18627`) via [road_probe.py](../tools/stk2rbx/road_probe.py), applying `S = diag(1, 1, -1)` (`det = -1`) and `flip_triangle_winding`. Emitted [sandtrack_road_patch.glb](../build/probes/sandtrack_road_patch.glb) and [SandtrackRoadProbeData.lua](../src/shared/track/SandtrackRoadProbeData.lua).
- **Studio Empirical Measurements (`MeshPart`, `PreciseConvexDecomposition`):**
  - Server downward raycasts hit **`64 / 64` triangles (`100%`, zero holes)** with **`64 / 64` upward outward normals (`MinNormY = 0.9904`)** and true road grade normals (e.g., `(-0.00, 1.00, 0.03)`).
  - `CreateMeshPartAsync` preserves the mesh's local vertex origin `(0, 0, 0)` (does not re-center to bounding-box midpoint), while `PreciseConvexDecomposition` thickens zero-thickness single-sided shells slightly into thin convex hulls (`0.0257–0.1341 m` thickness, max upward hull offset `+0.0945 m` over exact triangle centroids).
  - **Runtime `EditableMesh` vs `.glb` Import Boundary:** Client console logged `EditableMesh is not accessible. Go to the Security Tab in Experience Settings to enable this API.` Thus runtime `EditableMesh` works only as a Studio server probe; production track imports will use offline `.glb` → Roblox `MeshPart` AssetIds (with spatial tiling retained on the roadmap for tracks exceeding `2048 m` on any axis).

## Scale: METERS_PER_STUD = 1.0
Decision: pure STK kart meshes + STK driver models. No visible Roblox avatars.
Rationale: 1:1 asset fidelity. STK karts include driver models; substituting R15
avatars is a divergence, not a port. Physics is unaffected (solver is SI-native).
Consequences:
- Players.CharacterAutoLoads = false; no Humanoid, no default character scripts.
- Do NOT use Roblox Terrain (4-stud voxels = 4 m at this scale). Meshes only.
- Optional avatar-display mode may be added later as an explicit divergence.

## 8. Server-Authoritative Slipstream Detection & Snapshot Replication (`src/shared/sim/Slipstream.lua`)
- **Decision:** Run STK 1.5 slipstream wake detection, credit accumulation/decay, and boost activation **server-authoritatively** on the 120 Hz simulation tick in `GreyboxKartServer.lua` alongside `KartSolver.resolveKartKartCollisions` (never on the client from snapshot-lagged `remoteKartStates`), replicating `MaxSpeed.increases["SLIPSTREAM"]` and the optional slipstream state block in `GreyboxProtocol.lua` (with `forceSnapshot = true` on boost trigger).
- **Rationale:** Client `remoteKartStates` are frozen at the last 30 Hz server snapshot and do not advance tick-by-tick during client 120 Hz prediction/reconciliation, so the client cannot guarantee reading all kart poses at the same sim tick. Server-authoritative detection preserves exact same-tick multi-kart geometry while client prediction/reconciliation advances the replicated `SLIPSTREAM` `MaxSpeed` entry seamlessly.

## 9. Snapshot Input Acknowledgement Follows the Server Tick (superseded by section 33; `InputAckClock` removed)
- **Decision:** A snapshot's `lastInputSeq` names the client tick the server state corresponds to (`serverTick + offset - 2`), not the highest input packet received. The per-player offset is the minimum of `packetSeq - 1 - serverTick` over the last `60` packets, and is shifted at once when the server sheds `FixedStep` debt.
- **Rationale:** The server holds the latest input across several ticks. Acknowledging only that packet's seq made the client replay ticks the snapshot already contained, by a different amount on almost every `30 Hz` snapshot. In a Studio playtest at `~239 FPS` this produced corrections up to `0.37 m` and `10.6%` RMS kart render-speed error, which read as camera judder at high refresh rates (the reconciliation-off bisect, `F8`, was smooth).
- **Limits (historical):** The server applied inputs on arrival (no per-tick input buffer), so latency jitter and client hitches still caused corrections. Section 33 replaces this.

## 10. Chase Camera Math Is Pure Luau (`src/shared/camera/CameraNormal.lua`)
- **Decision:** Per-frame follow-camera math lives in a Roblox-API-free port of STK `CameraNormal`, with state in STK space and one `S = diag(1,1,-1)` conversion on output. It is fed the same smoothed pose as the kart model; the client writes `Camera.CFrame` from its output. The invented Normal/Close/Far scales and the vertical comfort filter are gone; the presets are STK's Standard and Drone chase (saved Normal/Close load as Standard, Far as Drone). `FrameTrace` plus `src/client/diagnostics/FrameTraceProbe.lua` capture Studio frame/tick traces (`Workspace` attribute `OpenKartFrameTrace`).
- **Rationale:** Lets the upstream formulas and frame pacing at `540` and `60` FPS be tested headlessly.

## 11. Kart-Kart Contact: Solve Iterated, Effects Once, Attachments Server-Only (`src/shared/sim/KartSolver.lua`)
- **Decision:** After all karts step, `resolveKartKartPenetration` records contacts, then iterates separation along a per-tick contact normal chosen from start-of-tick positions. `applyKartKartEffects` runs once per recorded pair. The predicting client passes `applyAttachments = false`; `attachmentPrevOwnerId` is kept in `captureNetState` but not encoded on the wire.
- **Rationale:** A single pass left up to `0.18 m` of overlap in 3-4 kart chains under nitro (headless harness), and re-running effects on correction passes moved a bomb through several karts in one tick. Bomb ownership is a game result, so only the server decides it.


## 12. Nearby Remote Karts Are Predicted and Drawn on the Local Kart's Time Base (`src/shared/net/RemoteKartPrediction.lua`)
- **Decision:** The client steps up to `3` remotes within `10 m` with `KartSolver.step` and the server's held input (throttle/brake in the two spare bits of the rank byte; steer, nitro and drift state were already on the wire). Others coast on their velocity. Remotes are drawn at predicted time inside `6 m` of the local kart, from `RemoteInterp` beyond `16 m`, and smoothstep-blended between; rescue and explosion animations always use `RemoteInterp`. These four values are netcode presentation constants with no STK equivalent.
- **Rationale:** Remotes were drawn `0.10 s` plus latency in the past while the local kart was drawn ahead, so karts that were separated in the simulation overlapped by about `0.8 m` on screen and read as driving through each other (`tests/KartContactLatency.spec.luau`). Coasting remotes also drifted `0.13`-`0.25 m` from the server over a `100 ms` round trip; solver stepping measured `0.005`-`0.07 m` in the same harness.
- **Limits:** A nearby kart visibly shifts forward as it enters the blend band. Remotes beyond the `3` nearest in a pile-up still coast.

## 13. Local Kart Corrections Use a Critically Damped Spring (`src/shared/net/CorrectionSpring.lua`)
- **Decision:** A server correction becomes a position, velocity and rotation error that a critically damped spring removes. STK's skid-visual smoothing is ported beside it. STK's `SmoothNetworkBody` was measured and not used (divergences.md).
- **Rationale:** The camera follows the drawn kart rigidly. The former exponential residual swapped in a new error on each `30 Hz` snapshot, stepping the drawn velocity by `error / 0.10 s` in one frame; this only shows with real latency, so it was invisible in Studio. In `tests/CameraHighFps.spec.luau` at `540 FPS` with `0.3`-`1.5 m` bursts the worst camera velocity step is under `1.0 m/s` with the spring against `14.2 m/s` before.
- **Replay cost:** With about `110 ms` simulated ping, each snapshot replays about `20` ticks in one frame. In Studio the median replay simulation time was `5.55 ms` against a `3.9 ms` median frame. Computing each snapshot kart's track distance once and skipping the projectile proxy rebuild when nothing is in flight gave `4.20 ms` (separate race runs, so approximate). The rest is mostly nearby-kart prediction (§12), the local solver and contact resolution, and still lengthens about `31` frames a second.
- **Limits:** The cause was found by code trace and headless harness, not captured on a published server. Remote karts still use the exponential smoother. A mispredicted impact can draw the local kart briefly past the contact, bounded by the `8 m/s` velocity carry.

## 14. AI Never Reverses; Stuck Karts Are Rescued (`src/shared/ai/AIController.lua`)
- **Decision:** Follow STK 1.5: the AI brakes only while its signed speed is above `5 m/s`, and a kart below `2 m/s` for over `2 s`, or hitting terrain `3` times over more than `3 s`, is rescued. No reverse-unwedge manoeuvre. The track node advances forward only, with an off-road search when the kart is on no nearby quad.
- **Rationale:** An absolute-speed brake condition held the brake on a kart already sliding backwards, which the solver treats as reverse thrust, and the old progress gate kept such a kart from ever being rescued. Upstream leaves reverse recovery as a TODO (`skidding_ai.cpp:L2164`).
- **State:** Crash ticks live in `AIState` (like STK's controller member) and round-trip through `captureNet`/`applyNet`. They are not packed into player snapshots. `wallCrashed` is recomputed by every solver step.

## 15. One Touch Layout at a Time, With STK's Finger Trails (`src/shared/input/TouchControlsMath.lua`)
- **Decision:** Touch input is global `UserInputService` touch tracking hit-tested by a pure port of `MultitouchDevice::updateDeviceState`. Layouts are `steering_wheel` (default), `accelerometer`, `gyroscope` and the OpenKart-only `buttons`; exactly one layout group is visible. The wheel now maps finger position linearly as upstream does (`multitouch_device.cpp:L358-L397`), replacing the earlier drag-angle mapping, and braking needs more than half deflection (`player_controller.cpp:L196`).
- **Rationale:** Per-button handlers trapped a finger on its first button, so drift could not slide onto nitro, and the wheel was shown beside a second accelerate/brake pair that STK does not have.
- **Limits:** Fingers held across a pause, race exit or layout switch must be lifted and pressed again. Tilt layouts have not run on a real device.

## 16. Graphics Settings Override the Place's Lighting on Each Client (`src/client/SettingsApplier.lua`)
- **Decision:** The applier adopts the place's own `Lighting` effects (`Bloom`, `SunRays`, `DepthOfField`, `Atmosphere`) and properties, snapshots their authored values once as attributes, and sets them locally from the player's graphics settings. It creates an effect only when the place has none.
- **Rationale:** The earlier applier toggled duplicate `OpenKartClient*` effects, so switching an option off left the place's own effect running. Client property writes never replicate, so each player's settings stay private and the server's place is unchanged.
- **Limits:** Server-side changes to those properties during a session would be overridden by the next settings change. Studio edit-mode values are unaffected.

## 17. Kart VFX Derive From Replicated State; No Snapshot Bytes (`src/client/kart/KartEffects.lua`)
- **Decision:** Skid, nitro, zipper, skid-mark and slipstream visuals are computed on each client from data it already holds. Pure rules live in `KartGfxMath`, `SkidMarkMath` and `SlipstreamVfxMath`; the client modules only own Roblox instances. Slipstream funnels are drawn after every kart has been posed.
- **Rationale:** The snapshot payload is already close to the unreliable-remote limit with a full grid. The state upstream reads is either replicated (`skidState`, `skidTier`, `nitroActive`, `slipstreamTime`, bonus time) or can be inferred from positions and a rising slipstream time.
- **Limits:** Other karts' zipper boosts show no fire, and a remote funnel's target is the nearest kart ahead in reach rather than the server's choice (divergences.md).

## 18. One Client Owner for Music (`src/shared/audio/MusicDirector.lua`, `src/client/MusicPlayer.lua`)
- **Decision:** A pure director turns session phase and race state into "which track, at what volume" each frame; `MusicPlayer` is the only code that touches music `Sound`s and reuses exactly two (two only for the fast-music crossfade). A track declares `musicId` in `TrackRegistry`; gain and fast music live on the `MusicCatalog` entry, as in STK's `.music` files. The fanfare and finish sounds moved from `SfxEvents` to the director because they are sequenced against the music.
- **Rationale:** Stopping every unwanted stream before starting the next in one place makes overlapping or leaked tracks impossible across menu, lobby, race, results and rematch, and keeps the sequencing testable under Lune.
- **Limits:** Music and sequencing sounds are held in `SoundService.OpenKart_AudioCache` after first use so they start on time; the cache grows with the number of distinct tracks played in a session.

## 19. Every Race Opens With STK's 3 s Track Intro (`src/shared/sim/RaceState.lua`)
- **Decision:** `TRACK_INTRO_PHASE` is race ticks `0..359`; Ready, Set, Go and the later phases follow from it, and code uses the `RaceState.*_TICK` constants rather than literal ticks. `MusicDirector` owns the intro sound; `MusicPlayer` gets race state only after the first server snapshot of a race.
- **Rationale:** Upstream plays the sound with music on and stops it when a race resets, which is the director's job. A freshly built client state reads as the intro, so without the snapshot gate a mid-race join would replay it.
- **Limits:** Every race now starts 3 s later than before.

## 20. In-Game Credits Are Generated From the Asset Ledger (`tools/gen_credits_data.luau`)
- **Decision:** `assets/CREDITS.md` and `MusicCatalog` are the sources; the generated `src/shared/about/CreditsData.lua` is committed, and `tests/CreditsData.spec.luau` fails when it no longer matches the ledger.
- **Rationale:** Players need CC-BY and GPL attribution inside the experience, and a hand-kept second copy would drift.
- **Limits:** Run the generator after editing the ledger or the music catalog.

## 21. One Track Is Loaded at a Time; Track Data Is Split by Audience (`GreyboxKartServer.lua`, `TrackRegistry.lua`)
- **Decision:** Track templates live in `ServerStorage.Assets.Tracks`; the server hydrates one lazily and clones only the active track into `Workspace.OpenKartActiveTrack` (`ensureTrackLoaded`, called by `applySessionStart`). Chunk vertex data (`*CollisionData.lua`) lives under `src/server/trackdata/` behind `TrackCollisionRegistry`; replicated `src/shared/track/<Id>Data.lua` carries driveline, checkpoints, minimap, materials, music and `environment`. `TrackIndex.lua` (generated) lists the tracks in menu order.
- **Rationale:** Megabytes of collision vertices never replicate, a menu or lobby race start now swaps geometry (it used to swap data only), and 21 tracks do not sit in Workspace at once.
- **Limits:** The simulation pauses while a new track's collision chunks build. `OpenKartSwitchTrack` now restarts the session on the new track. The `MainTrack` references in decision 5 and `tools/debug_viz.luau` are historical: the converter has never emitted one.

## 22. Per-Track Lighting, Sky and Surface Materials (`src/client/TrackEnvironment.lua`, `SurfaceMaterials.lua`)
- **Decision:** `TrackEnvironment` snapshots the place's Lighting/Atmosphere/Sky on first use, restores it before each apply, and owns one tagged `Sky`. Sandtrack carries no `environment`, so it keeps the place baseline. `SurfaceMaterials.register/setActive` select the per-track `materials` table.
- **Rationale:** A track switch must not leak lighting, sky or surface behaviour from the previous track.

## 23. Random Track Resolves on the Server (`MenuFlow.sanitizeSessionConfig`, `LobbyState.resolveVoting`)
- **Decision:** `"random"` is a menu/lobby pseudo-track; menu state keeps it, and the server replaces it with a playable id (injectable `pick` for tests) when the race is built. Selecting a track loads its `defaultLaps`.

## 24. Swatter Parts Live in Joint-Local Space; Visual Math Is Pure Luau (`SwatterVisualMath`, `tools/stk2rbx/spm_armature.py`)
- **Decision:** `convert-items` reads the `SPMA` skeleton of `swatter.spm` / `swatter_anim.spm`, splits the swatter mesh per joint in joint-local coordinates (`inverse(W_j(bind))`) and emits both clips as `SwatterAnimData.lua`. `SwatterVisualMath` (zero Roblox API) samples keyframes like `ge_animation.hpp`, composes `W_j = W_parent * T * R * S`, converts once with `S = diag(1,1,-1)` and returns an orthonormal rotation plus per-axis scale per joint. `KartPresentation` draws each part with that transform and scales its `Size` about the joint origin.
- **Rationale:** STK skins vertices with `W_j(frame) * inverse(W_j(bind))` (`sp_mesh.cpp:L148-L166`), so joint-local parts reproduce it exactly, including the impact squash (a keyframed scale on the head joint), which a rigid swing could not. The pose, aim, frame and fling math is testable in Lune without Studio. The previous swing used invented pitch angles (`-0.25`/`1.35` rad) and treated the bomb tilt, which STK applies in degrees, as radians.
- **Gum marks:** the forced skid state follows `m_bubblegum_ticks > 0`, so it is derived from `ItemEffectState` on the local kart and from two spare bits of the remote kart's powerup byte. Nolok's gum (green marks) is recorded on the dropped item when it is dropped, mirroring `getPreviousOwner()`.

## 25. Thunderbird Is a Skinned Mesh Driven Through Roblox Bones; Attachments Zoom In on the Render Clock (`RefereeVisualMath`, `AttachmentZoomMath`)
- **Decision:** `convert-items` reads both armatures of `thunderbird.spm` (`spm_armature.read_spm_armatures`), writes the 150-vertex bird as a skinned glTF (30 joints, STK skin weights, `inverse(W_j(bind))` inverse bind matrices) and emits the keys of the start and rescue loops as `RefereeAnimData.lua`. The traffic light stays a rigid part moved by armature 0. `RefereeVisualMath` (zero Roblox API) samples the clips with the shared `SpmClipMath` (the swatter's keyframe math, now parent-order independent because the thunderbird lists `neck` before `trunk`) and returns the `Bone.Transform` of every bird bone. `AttachmentZoomMath` ports the `0.7 s` zoom-in of `Attachment::updateGraphics`.
- **Rationale:** `49` of the `150` bird vertices are blended across up to four joints, so rigid per-joint parts would tear while the wings flap. Roblox's importer keeps the skin and the bone names but chooses its own bone orientations (each bone's `-Z` points along the bone), so the rest frames it produced are committed (`tools/stk2rbx/data/referee_bone_rest.json`) and `Bone.Transform_j = W_j^-1 * D_p^-1 * D_j * W_j` is solved against them, where `D_j = G * S_j * G^-1` is the STK skin matrix mapped into the part frame `G x = (-0.2x, 0.2y, 0.2z) - partCenter` (all 30 bone positions match, `test_stk2rbx.py`). Runtime `Bone`s on a `CreateMeshPartAsync` part deform the mesh, so the template needs no nested `Bone` emission. Zoom elapsed time comes from a render-clock latch so it is identical at 60 and 540 FPS and needs no snapshot bytes.
- **Found, not changed:** `kart_emit.RBX_MATERIAL_TOKENS` maps `SmoothPlastic` to `256`, which is Roblox's `Plastic` token (`SmoothPlastic` is `272`), so every item `.rbxmx` imports as `Plastic`. The referee traffic light is switched to `Neon` at runtime.
- **Upload:** the skinned body is Model asset `104788740020251` (MeshId `rbxassetid://126947757880399`); the unskinned mesh `105683098751269` / model `104006565081298` it replaces stays on the account unused (Open Cloud cannot delete Models).

## 26. Track Objects: Tick-Driven Movers, Server-Authoritative Movables, Cannon Flight as an Item Effect (`TrackObjectWorld`, `CannonAnimation`, `TrackObjects` remote)
- **Decision:** IPO movers are pure functions of `ticks / 120` since GO (`ThreeDAnimation.poseAtTick`), evaluated analytically on the server and on every client, and never replicated. Movable bodies (<= 15, `stk_config.xml:L263`) are simulated by the server only and synced as deltas over a separate reliable `TrackObjects` RemoteEvent; clients render the last authoritative state. The cannon flight is an `ItemEffectState` effect (`EFFECT_CANNON = 5`) so it shares input suppression, replay and the net round trip with explosion and rescue; `isRescuing` covers it so check lines, edge rescue and the AI stuck watchdog are bypassed.
- **Rationale:** the unreliable snapshot is already near its size limit with 7 AI, so nothing per-object may ride in it; the cannon payload (85 bytes) exists only during a flight. Clients replay past ticks against the current world, so movers must be analytic shapes, not moved Parts. Wall-clock time (`tick()`, `os.clock()`) would desynchronise server and client.
- **Alternatives rejected:** Bullet-style engine physics for movables (non-deterministic across server and client); streaming mover poses in snapshots (size); a dedicated cannon state machine outside `ItemEffectState` (duplicates replay and net code).
- **Found live (Studio, olivermath):** a cannon landing a few cm under a surface made the overlap guard bounce the kart, hence the landing probe in `KartSolver.liftOutOfSurface`. The chassis-overlap query never reports floors, so it cannot be used for this.
- **Addendum (library objects):** `track_scene.resolve_track_objects` walks `scene.xml` once in document order and expands each `<library>` in place, recursively with the composed parent transform, because upstream pushes objects in that order and the 15-movable cap disables whichever come last (`track_object_manager.cpp:L71-L102`). Library movables are unparented with the parent transform baked in (`track_object.cpp:L268-L305`); library movers keep their local IPO and carry `parentPos` / `parentHpr` / `parentScale`. `TrackObjectWorld.create` builds `collidable` / `dynamic` / `animated` lists from the bodies enabled at load, and `collideKart` rejects kart/body pairs whose horizontal centres are farther apart than kart circumradius + `boundRadius` (exact: `tests/LibraryTrackObjects.spec.luau` sweeps it against `testContact`). Restart Race rebuilds the world from frozen specs; nothing in it holds a connection.

## 27. Oversized Track Submeshes Are Tiled, Never Shrunk (`tools/stk2rbx/mesh_tiling.py`)
- **Decision:** a visual submesh larger than 2000 studs on any axis is clipped on an X/Y/Z grid into tiles (`Submesh_NN_<tex>_t<i>_<j>_<k>`), each its own glb, mesh and `MeshPart` at upstream scale. `track_emit` fails the export if a submesh part would still exceed 2048 studs.
- **Rationale:** Roblox shrinks an imported mesh uniformly to fit 2048 studs, but `MeshPart.Size` clamps per axis, so Black Forest `forest_trees` (4150 x 1040 x 4361 m) was placed 2.1x too steep with squashed UVs: blotchy neon hillsides. Found live: `CreateEditableMeshAsync` gave 1948.6 x 488.2 x 2048 for a part sized 2048 x 1039.6 x 2048. Only `black_forest` was affected (every other committed `Submesh_` `meshSize` is under 2048).
- **Limits:** `AuxSmallClouds2` has a 2048-wide mesh but is placed through the scaled-instance path, so it is not tiled. The old single-mesh asset stays on the account, unused. Lighting (`Brightness` 3 from the sun diffuse, `sunTintStrength`) is unchanged; it still reads more saturated than the upstream `sshot.jpg`, which is a separate feel question.

## 28. Slanted-Wall Parity: Rescue Tilts onto the Quad Normal, Zipper Scales In-Plane Velocity, Bowling Gravity Follows `has-gravity` Normals (`CheckManager`, `KartSolver`, `Flyable`)
- **Decision:** (1) `add_quad_normals.py` / `track_emit.py` emit `drivelineQuadNormals` (plus per-branch `normals`); `KartSolver.rescueTargetRotation` builds `shortestArc(Y, normal) * yaw`, and `findRescueGround` probes along `-normal`, so a kart rescued onto Cocoa Temple's slanted wall lands flush. (2) Zipper boosts keep upstream's `btKart::adjustSpeed` (in-plane velocity scaled about the surface normal); the plane normal is now the sum of the contacting wheels' normals instead of wheel 1 alone, the standing-start branch is projected onto that plane, and the item zipper uses the same routine instead of adding raw forward. (3) Bowling balls carry `gravUp`; on `has-gravity` materials it becomes the surface normal each tick, otherwise world up.
- **Rationale:** the request asked for the zipper boost "strictly along the kart's forward vector" and for balls that stick to every slanted wall. Upstream does neither (`btKart.cpp:L963-L993` scales the velocity; `flyable.cpp:L497-L500` uses the normal only for `has-gravity`), so those parts were not copied. AI karts already get floor zippers through the identical solver path (live trace on `cocoa_temple`: 226 pad ticks, boosts clamped to `(base + increase) * AI cap`, as `skidding_ai.cpp:L337-L340` does upstream); no AI-specific defect was found, so none was "fixed" and tests assert parity instead.
- **Limits:** zipper `min-speed` on `cocoa_temple` pads (`zipperMinSpeed = 37`) scales whatever direction the kart is sliding, as upstream; a kart sliding sideways on the wall can still be pushed sideways by design. A sideways jerk that survives the rescue-orientation fix needs a human playtest. Five tracks still lack quad normals (see `divergences.md`). Cake gravity (`cake.cpp:L84-L87` rotates it by the kart basis) is untouched.

## 29. Responsive UI via `ScreenInsets` Layers + Clamped `UIScale` (`ResponsiveUI`, `ResponsiveMath`)
- **Decision:** every interactive gui uses `IgnoreGuiInset = false` with `ScreenInsets = CoreUISafeInsets` (engine-applied; the hand-written `GetGuiInset` offsets in `MenuGui`, `RacePausedDialog` and `GameHud` are gone) and every non-interactive full-bleed layer uses `ScreenInsets = None`. The menu and pause sub-panels sit in a root whose `UIScale` is `ResponsiveMath.uiScale` and whose size is `1 / scale`, so `fromScale` layouts still fill the safe area.
- **Rationale:** measured in Studio (iPhone 17 Pro simulation, 750x381, top bar 58 px): safe area `750x323`; the lobby's Ready / Start / vote buttons were off-screen with fixed offsets. `GuiBase2d.AbsolutePosition` and `InputObject.Position` share one coordinate system (origin below the top bar) for every ScreenGui, so the full-height touch gui and the inset HUD gui stay comparable.
- **Limits:** phone `UIScale` stays at `0.9-1.0` on purpose (scrolling handles fit, a smaller scale would shrink buttons below tappable size); secondary lobby buttons (`+` / `-`, mode and difficulty) are about 30-35 px; real-notch landscape insets and touch feel need a human check on a phone.

## 30. Lobby Voting: STK Picker, Shared Kart/Track Window, Unanimous 5 s Fast-Start (`VoteResolver`, `LobbyState.evaluateVoting`)
- **Decision:** `START_LOBBY_RACE` opens one `30 s` window (`server_config.hpp:L169-L170`) in which players pick a kart and vote `{trackId, laps, reverse}` (`server_lobby.cpp:L2099, L2155`). `LobbyState.evaluateVoting` runs after every vote, join, leave and server tick; the instant "everyone voted" resolve was removed. Resolution follows `handleAllVotes` (`L3276-L3404`): nothing before the last 35 % of the window, strict-majority early end on all three axes, otherwise at the timeout the vote for the top track whose laps are closest to the lap winner; ties pick uniformly at random (`findMajorityValue`, `L3408-L3440`); no votes means a random track with its default laps (`L2028-L2080`). Laps of `0` or `> 20` reset to `3` (`L3212-L3215`).
- **OpenKart addition:** when all admitted players voted identically and `> 5 s` remain, `endsAt` is clamped to `now + 5` and the previous end time is stored; a changed vote inside the window restores it, and a leave or join re-evaluates at once. The majority early end is suppressed while the clamp runs. A solo player therefore fast-starts 5 s after voting.
- **Per-player kart:** the kart each player picked in the window is used for their kart and sent to their own client (`broadcastSessionState`); before this every human drove the default kart.
- **Why a separate pure module:** the picker needs deterministic tests (`tests/LobbyVoting.spec.luau`, injected `rng` and clock); `findMajorityValue` takes `rng(n)` in `[0, n-1]`.
- **Wire detail:** RemoteEvents turn non-sequential numeric keys into strings, so the client (`OnlineFlow.normalizeSnapshot`) converts `voting.votes` keys back to numbers.

## 31. Race Modes: Follow the Leader, Easter Egg Hunt, Grand Prix (`src/shared/race/modes/*`, `ModeDirector`, `ModeState` remote)
- **Decision:** `SessionConfig.raceType` gains `FOLLOW_THE_LEADER` and `EASTER_EGG_HUNT`; `SessionConfig.gpId` is STK's major mode (`""` = still choosing a cup). Rules live in pure modules (`FollowTheLeader`, `EasterEggHunt`, `GrandPrix`, constants in `RaceModeTuning` with upstream `file:line`); `ModeDirector` glues them to the server loop and is covered by Lune tests.
- **Wire:** a reliable `ModeState` RemoteEvent (event driven plus a `0.5 s` refresh while the FTL clock runs) carries FTL time/eliminations, egg progress and Grand Prix standings; the 30 Hz kart snapshot format is unchanged. Clients extrapolate clocks from `sentAt` while `running`.
- **Eliminated karts:** removed from standings, flyable targets, collision and stepping (`ModeDirector.isEliminated`); clients drop them from the remote list, and the local kart is hidden with input suppressed. They are marked finished so the existing "all players finished" path ends the race.
- **Egg hunt laps:** `raceClock.totalLaps = 99999` (as FTL) so `CheckManager` never finishes a kart; the hunt ends through `ModeDirector`.
- **FTL end delay:** `FTL_END_DELAY = 2.0` (`follow_the_leader.cpp:L92`, set in `reset()`); the constructor value `5.0` (`:L49`) is replaced by every race start.
- **Grand Prix grid:** later races sort karts by score ascending (lowest first), ties by larger total time first (`race_manager.hpp:L357-L361`), FTL leader fixed at slot 1.
- **Mode items:** `ItemTuning.modes` gets `FOLLOW_THE_LEADER` (ftl weights) and `EASTER_EGG_HUNT` (soccer weights, bonus boxes on), per `powerup_manager.cpp:L528-L547`.

## 32. Battle and Soccer Modes (`ArenaSession`, `SoccerBall`, `ArenaGraph`, `ArenaMode*`)
- **Decision:** `SessionConfig.raceType` gains `THREE_STRIKES`, `FREE_FOR_ALL`, `CAPTURE_THE_FLAG` and `SOCCER`; their options ride in `SessionConfig.arena` (goal target / time limit / hit limit / capture limit / red AI count / team). Capture the Flag is offered online only (`race_setup_screen.cpp`); offline it falls back to Free For All.
- **Glue:** `ArenaSession` (pure Luau) owns one match: mode rules, the ball, the navmesh AI and team slots. The server calls `ArenaSession.step` once per fixed tick after kart-kart contacts and applies its events (`eliminate`, `finishAll`, `place`); `ModeDirector` only holds a reference (`attachArena`) so `ModeState` carries the HUD snapshot and eliminated karts drop out of the existing loops.
- **Frames:** the simulation stays in the STK frame (metres, +Z forward). Generated arena data is emitted in Roblox studs with `S = diag(1,1,-1)` and converted back by `ArenaData` at load; only presentation mirrors Z again.
- **Wire:** the ball / puck rides each kart snapshot at the same tick (section 33); scores, clock, flags, lives and spare tires ride the reliable `ModeState` (0.5 s refresh, 0.1 s while spare tires are out).
- **Hits:** a hit is a new explosion / squash effect on a kart (flyable owner or swatter attacker credited when known, otherwise a self / unknown hit) or any rescue; `Flyable` passes the owner id to `onExplode` / `onSquash`.
- **Rescue:** soccer karts return to their start slot, battle karts to the start farthest from every other kart (`BattleSpawn`).
- **Soccer tie:** a tie at time-up is a draw, as in STK (no overtime); the brief's sudden-death overtime was rejected by the user.
- **Tracks:** `icy_soccer_field` is the verification slice (exported textured since 2026-12-06; the flat-colour stop-gap is gone and guarded by a converter test). Racing menus never list arena tracks; arena modes list only their own kind (`MenuFlow.tracksFor`). `olivermath` also hosts CTF through its flag bases.

## 33. Netcode for 150-200 ms RTT (`NetCodec`, `ServerInputBuffer`, `ClientLeadClock`, `PredictionCheck`)
- **Inputs:** `KartInputU` is an `UnreliableRemoteEvent` carrying a `buffer`: one entry per 120 Hz client tick, run-length packed, repeating every tick the server has not acknowledged (12 to 32). The client predicts with the same quantized values. A held throttle packs into 11 bytes.
- **Server:** one input per server tick from a per-player jitter buffer (`seq = tick + offset`), so the acknowledgement is exact. A missing tick holds the last input; after 0.5 s the kart coasts. The mapping is rebuilt only when it stays wrong (hitch, load screen, stall).
- **Lead:** the server reports the worst queue depth; the client runs its fixed step at 0.985-1.03x until that depth is 4 ticks, so the lead is RTT/2 + observed jitter + 4 ticks without a clock handshake. RTT shown on F3 comes from an echoed timestamp.
- **Reconcile (amends section 13; the rewind rules are amended by section 36):** the client keeps its prediction when position, rotation and velocity at the acknowledged tick are within 0.15 studs / 0.5 deg / 0.1 m/s and the discrete state matches. It still rewinds with projectiles in flight, a kart within 5 m, a ball mismatch, or after 1 s. `CorrectionSpring` omega is 30 (about 0.12 s) and only errors above 8 studs snap. Correction bursts therefore change camera velocity faster than before (test limit 1.5 -> 3.0 m/s per 540 FPS frame).
- **Snapshots:** local kart state stays f64; remote karts are quantized (see the distance tiers below); payloads over 850 bytes are fragmented, so a large grid no longer loses every snapshot. The soccer ball rides the same snapshot.
- **Ball:** predicted at the local kart's tick and rewound and replayed with it, rather than interpolated in the past: an interpolated ball would trail the kart touching it by about 175 ms.
- **Goal phase:** the server pins karts in place, so the client predicts the same hold, and a goal reset bumps `resetSeq` so the teleport snaps. Without this every snapshot of the phase rewound.
- **Diagnosis (extended by section 36):** F3 shows why the last rewind happened (pose, a state field, projectile, ball, nearby kart, resync). Reconciles/s counts only rewinds where the pose had actually diverged.
- **Remote karts:** Hermite interpolation, delay of transit + 80-110 ms by measured jitter, extrapolation capped at 60 ms (was 200 ms). Near-field prediction (section 12) is unchanged.
- **Distance tiers (`SnapshotThrottle`, `RemoteRoster`):** per receiver and per remote kart, by the receiver's nearest viewpoint: under 150 studs every periodic snapshot (30 Hz), 150-350 every second (15 Hz), beyond 350 every fourth (7.5 Hz); within 6 studs every snapshot, including extra event ones. Never thinned: the receiver's own state and acks, the ball, projectiles and items, and the one-shot events on their own remotes.
- **Promotion:** a lap, item, attachment, hit, cannon or rescue change is sent at once; a teleport, speed jump, nitro start, rescue or explosion also holds full rate for 0.5 s; moving into a closer tier sends at once. Rank, drift state and kart bump shoves wait for the kart's slot: treating them as events doubled the far rate.
- **Short records:** most updates carry only id, pose, velocity, flags and rank (27 bytes for an AI kart); the full record (40+) goes on change and every 0.2 s. Remote positions are 24-bit millimetres.
- **Per-kart interpolation:** the client merges every packet as it arrives (the frame loop keeps only the newest), and draws each kart further back by its own arrival interval minus 33 ms (second longest of the last four, so one loss does not count), slewed at 0.25 s/s so a tier change never jumps.
- **Zero-packing:** each snapshot is packed losslessly (mask byte plus non-zero bytes per 8) before fragmentation. Local state stays f64: f32 would have saved more but breaks bit-identical replay.
- **Measured (Studio, 12 karts, sandtrack, autopilot):** payload 40 KB/s before (34-49 per 10 s window); 23 KB/s after (21-30, the top during sustained pack contact, when extra snapshots reach 54/s). Spread out 15-17 KB/s. Remote-event framing overhead is not counted.
- **Limits:** Studio can only simulate 0.5% loss; the 5% case is covered by `tests/NetLatency.spec.luau`. A lost fragment drops that whole snapshot.

## 34. Soccer Ball Camera (`BallCam`, `BallCamState`, `BallCamHud`)
- **Source:** STK's soccer camera, `camera_normal.cpp:L371-L386`. Pure Luau in STK space, blended over `CameraNormal`'s output.
- **Controls:** toggle on `C`, gamepad `ButtonL1`, or the soccer-only touch button; rebindable. Rebinding now swaps with whichever action already used the key.
- **Behaviour:** yaw is held within 2.5 m of the ball; aim pitch is limited to -25..+16 deg so the kart stays in view; look-back shows the normal reverse view; the goal phase shows the follow camera and the toggle returns afterwards.

## 35. Spectate Mode and Mid-Match Live Join (`LiveJoinPolicy`, `SpectatorRoster`, `SpectateTargets`, `LiveJoinHold`, `SpectateController`)
- **Source:** `server_lobby.cpp:L1158-L1293` (`canLiveJoinNow`, `liveJoinRequest`), `L1400-L1493` (`finishedLoadingLiveJoinClient`), `race_manager.hpp:L941-L946` (`supportsLiveJoining`), `client_lobby.cpp:L1541-L1624` (`changeSpectateTarget`), `kart.cpp:L1427-L1440` (live-join hover).
- **Who may drive (`LiveJoinPolicy.evaluate`, checked in this order):** a ranked match never accepts a live join (OpenKart addition, see divergences); the race must be in its RACE phase and not over, and a lap mode past 90% leader progress is closed (`server_lobby.cpp:L1186`); only Soccer, Capture the Flag and Free For All can be joined while driving, Normal Race, Time Trial, Follow the Leader and 3 Strikes are spectate-only (`server_lobby.cpp:L1236-L1241`); and the arena needs a free start slot. Everyone else watches. The user chose STK's mode gate and its 3 s hover over a broader join and a 2 s ghost.
- **Arrival:** a player who arrives while a match is `LOADING` / `RACING` gets no kart entry (`spawnForPlayer` -> `beginSpectating`). `LobbyState.admitSpectator` admits them when the server has room and no password stands in the way (settings are locked mid-match, which keeps `addPlayer` from admitting anyone). They are never part of the load gate, the ranked roster, the arena session or the auto-return count.
- **Loading:** a spectator is sent the `LOADING` phase on their own (`spectatorLoading`), so the existing LoadingScreen and preload run unchanged; their `ClientAssetsLoaded` ack starts the stream and cannot delay the racers.
- **Wire:** a spectator packet is the normal snapshot with `EXT_SPECTATOR` set and an all-zero own-kart block, plus the race clock for track objects (`GreyboxProtocol.packSpectatorSnapshot`). `NetCodec` zero-packing reduces the block to a few bytes per 8, so no second format was needed and the player packet is byte-identical. The 12-kart spectator frame stays under one 850 B packet (`tests/LiveJoin.spec.luau`).
- **Distance tiers:** each spectator has its own `SnapshotThrottle`; its eye is the watched kart (the first kart until one is chosen), sent by `SPECTATE_TARGET`. With no eye every kart would fall into the far tier.
- **Target cycling:** `SpectateTargets` orders karts by rank, skips eliminated ones, wraps both ways and falls back to the kart that followed a watched kart that left. Input is an Input Action System context created while spectating: `Left` / `Q` / `ButtonL1` and `Right` / `E` / `ButtonR1`, plus `< Prev` / `Next >` buttons for touch. The context and HUD are destroyed on any other phase.
- **Live join (`liveJoinPlayer`):** re-checks the policy on the server, takes the smaller team (red on a tie, `server_lobby.cpp:L1351`) and the next free slot (a returning player keeps their team and slot), registers the kart (`ArenaSession.addLiveKart`, FFA score 0), then creates a normal entry at the arena start pose. The race clock and every other kart's tick are untouched; other receivers get the kart as its first full record, and the joiner's own input buffer starts fresh, so nobody rewinds.
- **Hover:** the kart is pinned `3.0 m` above its start for `3 s` (`LiveJoinHold`, `KartTuning.liveJoin`). It is keyed on the race tick, which both the server and the predicting client know, and is applied after each kart step including replays.
- **Round end:** `handleReturnToLobby` hands every spectator back (`SpectatorRoster.endRound`, `LobbyState.returnToLobby` clears the flag) and creates an entry for any player without one, so they take part in the next kart select and vote. A spectator who leaves, or who presses Back to Lobby, is removed from the roster, and the lobby room offers a `Spectate` button while a match runs.
- **Server list:** `ReservedLobbyService` publishes `matchStatus` (`LOBBY` / `IN_RACE` / `IN_MATCH`); Find Servers prefixes the name with `In Race` / `In Match`.

## 36. Soccer input stalls: rewind gate, input latch, replay cost (`RewindGate`, `FlyableReach`, `InputLatch`, `GoalHoldPrediction`, `WindowStats`)
Players saw intermittent delays between inputs in Soccer on `oasis` and `lasdunassoccer`. Measured in Studio (6 AI, autopilot, `FrameTraceProbe` plus the `OpenKartRewind_*` counters, 20 s): the delay was a client frame stall, not input capture, the server input buffer or raycasts.
- **Measured before:** Oasis at 164 ms RTT: 327 full rewinds (16.4/s, 250 of them "projectile"), 27 replayed ticks each, replay frames 7.9 ms p50 / 14.4 ms max, the next frame 10.7 ms against 4.0 ms, 15% of wall time replaying. Las Dunas at 25 ms RTT: 191 rewinds (9.6/s), replay frames 20.3 ms p50 / 27.4 ms max, 1.45 ms per replayed tick (Oasis 0.28). Server buffer depth stayed 4-6 (target 4), lead rate 1.000, no missed or late input. Every `CanQuery` part is under `Surfaces` (5,698 on Las Dunas, 6,283 on Oasis) and raycast, blockcast and box queries cost 1-8 us, so collision setup was not the cause.
- **Rewind gate (`RewindGate`):** section 33 rewound on every snapshot while any projectile existed anywhere, a kart was within 5 m, or the ball disagreed. Reasons are now divergence (pose, state, ball), mandatory (input mapping changed; a projectile the kart owns or that `FlyableReach` says can touch it) or precaution. A precaution rewinds at most once per 8 snapshots for a projectile that cannot reach the kart (3.75/s), once per 4 for a kart within 5 m (7.5/s), and still once a second as the resync. A rewind of any kind resets the budget. The local flyable world keeps stepping live between re-syncs, so a deferred snapshot costs a new remote projectile at most about 270 ms of extra appearance delay and nothing else.
- **`FlyableReach`:** straight-line horizontal closest approach of the projectile to the kart over the replay window plus the deferral allowance, against the explosion radius (`ItemTuning.bomb.RADIUS` 6.0, `kart_characteristics.xml:L301`) plus a kart half-extent (3.0) plus the largest projectile radius (basketball 0.92). A basketball, which steers, uses its top speed (30 + `MAX_SPEED_OFFSET` 29 m/s) in any direction. A bounce that turns a projectile toward the kart inside the horizon is not predicted; it falls back to the divergence rewind, as before the change.
- **Replay cost:** `TrackObjectWorld.setSimMoverTick` poses only the movers kart contact can touch. `lasdunassoccer` has 126 visual-only IPO bodies that were re-posed twice a tick on the client (live and replay) and the server; nothing reads them and `TrackObjectPresenter` animates from the clock. Replay went from 1.45 to 0.27 ms per tick there.
- **Input latch (`InputLatch`):** fire presses, rescue and the Studio nitro grant wait until a fixed tick takes them. Before, `InputMapper.sample` merged a fire press into the frame's input, so a press that landed on a frame running no 120 Hz tick (48% of frames at 240 fps) was lost; N queued presses now give N fire edges (a release tick separates them, because `KartSolver.stepWithItems` acts on a rising edge). Touch taps are drained while input is suppressed or the touch GUI is hidden, so a menu tap no longer fires on the first driving frame.
- **Goal reset (`GoalHoldPrediction`):** the server resets karts and re-enables the ball one tick before the goal phase ends, but the mode state saying so trailed by up to its 0.5 s refresh, so the predicted ball stayed off and every snapshot rewound on a ball mismatch. The kart reset (a `place` snapshot) now releases the hold for kart and ball, and `ArenaSession` marks itself dirty on the tick the phase ends.
- **F3 counters:** `Input->Sim` (p50/max over 1 s, from the key press or the first changed input to the tick that sent it), `Replay` (p50/max ms and ticks), `Rewinds/s` including deferred ones, and `Late/Drop` (server missed and late inputs since the race started, from two wrapping bytes behind the `EXT_INPUT_STATS` flag, +2 B a snapshot; client presses discarded). All are also `OpenKartNet_*` attributes in Studio, and `OpenKartRewindDeferred_<reason>` counts deferrals.
- **Measured after (same setup):** Oasis 164 ms RTT: 34 rewinds in 20 s (1.7/s, 31 deferred projectile and 12 deferred kart snapshots), replay 2.1% of wall time, no missed or late input after warm-up, buffer depth 4-6. Las Dunas: 42 rewinds in 20 s (2.1/s), replay frames 3.1 ms p50 / 5.2 ms max, 0.6% of wall time. `Input->Sim` of simulated fire taps: 5 ms typical, 20 ms worst (a double tap in one frame), none dropped.
- **Limits:** no human feel check at real 150-200 ms on a published server. A remote projectile first appears up to 270 ms later than with a rewind per snapshot, only while it cannot reach the local kart. The 11 `state` divergence rewinds in 20 s on Las Dunas (the last one reported `state: rng`: server-side item and random events the client did not predict) are untouched.

## 37. Kart driver / steering animation without re-uploading meshes (`KartAnimMath`, `KartAnimator`, `KartAnimData`)

- **Question:** can STK's skeletal `.spm` animation drive Roblox `Bone.Transform` without re-uploading every kart? **No.** Probing all 18 built-in `kart.xml` / `.spm` pairs: every kart is a skinned `SPMA` mesh (12 to 52 joints, 1 to 3 armatures) with `<animations>` frames, but the exported meshes are static and only Tux and Kiki have a separate `Driver` part. The driver and the steering wheel are skinned into several submeshes (for Tux the wheel is `231` vertices of `engine.png` on the `Steer` bone). Bones would need a skinned re-export plus re-upload of the Body *and* Driver meshes for all 18 karts and every add-on, and a Roblox bone-rest calibration per mesh. Only re-exporting the Driver meshes would not be enough.
- **Decision:** replay STK's skeleton offline and fit one rigid transform per animated part group and sampled frame (`tools/stk2rbx/kart_anim.py`, Horn's method on skinned vertices, STK's own keyframe interpolation, `ge_animation.hpp:L193-L253`). Output is `KartAnimData.lua` (built-ins, regenerated by `kart_roster_upload.regenerate_bounds`, no mesh upload) or a `KartAnimJson` attribute (add-ons). `KartAnimMath` is the pure state machine; `KartAnimator` applies the result to `KartPresentation` part CFrames.
- **Result:** 14 of 18 karts get an animated driver group, 3 of them also a whole-part steering wheel. Tux driver fit RMS: steer `2.4 cm`, win `4.4 cm`, lose `3.8 cm`, jump `7.4 cm`. Gavroche, Puffy, Wilber and Xue are not animated. Rigid fits damp partial motions (Tux's head turns `30 deg` in STK; the fit rotates the whole driver about `4.7 deg`).
- **If true bones are wanted later:** extend `kart_emit` to export the skinned Body / Driver GLBs, upload them, solve per-kart bone rest frames the way `referee_bone_rest.json` does, and drive `Bone.Transform` from the same `KartAnimMath` clip state. The state machine, clip selection and overlays carry over unchanged.
- **Limits:** no human feel or visual check; hit / boost / landing overlay amplitudes are not from STK.

## 38. Kart skeleton animation through real Roblox Bones (`kart_skin.py`, `KartSkeletonMath`, `KartAnimator`) — supersedes the rigid-fit path of #37

- **Why it changed:** a human asked for true STK skeletal animation (head, arms, tail, wings, steering wheel) instead of rigid fits that damp partial motion. #37 judged the skinned re-export too costly; it was done anyway: 90 skinned part meshes across the 18 built-in karts.
- **Export (`tools/stk2rbx/kart_skin.py`, `kart_emit.convert_kart`):** a part is skinned when at least `8` of its vertices move more than `1.5 cm` in a played clip (steer strip, backpedal, win, lose, jump); the other parts, the wheels and zero-thickness quads stay static meshes and were not re-uploaded. The skeleton of a part is the joints its vertices use (influence `>= 2%`, the importer drops noise-weight bones) plus their ancestors. Every joint pose is **rigid**: rotation (polar factor) and translation taken from STK's forward-kinematics world matrices, converted with `S = diag(1, 1, -1)`, so no glTF node carries a scale and no joint is inside-out (`det = +1` is tested). `inverseBindMatrices` are `inverse(W_j(bind))`. Roblox cannot scale a bone, so a joint whose world scale falls below `15%` of its bind scale (Gnu flute / lamp, Nolok bullet, Puffy windows, Emule glasses) is moved `300` studs down instead.
- **Data:** `src/shared/kart/skeleton/<kart>.lua` (generated) holds the parent-relative bind pose of every joint and, per animated joint, sparse keys of `d = bind^-1 * pose` (Douglas-Peucker thinned to `0.01 rad` / `0.004` studs). Add-ons carry the same table as chunked `KartSkeletonJson<n>` string attributes on their first skinned part (`<= 15000` chars each). `compact_skeleton_chunks` thins it until it fits.
- **Runtime math:** `Bone.Transform = Q^-1 * d * Q`. Roblox's importer re-orients each bone frame by a fixed rotation `Q` (and turns meshes 180 degrees about Y, `importFlipY180`); `KartAnimator` measures `Q` per bone from the real `Bone.CFrame` chain at bind time, so no per-mesh calibration file is needed (unlike `referee_bone_rest.json`). Translation is rotated by `Q^-1` only.
- **Hydration:** `KartAssetHydrator` loads a skinned part with `AssetService:LoadAssetAsync(KartModelAssetId)` because `InsertService:CreateMeshPartAsync` returns the mesh without its Bones (measured). A runtime Script cannot write `CollisionFidelity` / `RenderFidelity` on that part (PluginOrOpenCloud capability); the part keeps the asset defaults, it never collides. If the load fails the part falls back to the static mesh and `KartAnimator` falls back to the rigid-fit `KartAnimData` (kept as the fallback for exactly this).
- **State machine unchanged:** `KartAnimMath` still decides mode, steer smoothing, finish latch, jump trigger and the hit / boost / landing overlays; `KartSkeletonMath` turns its mode and clip time into an STK frame and samples the tracks. The jump -> drive blend (`kart_model.cpp:L1131-L1132`) lerps from the pose that was on screen. Overlays still move the driver parts as one rigid group about a pivot (parts with at least `30%` moving vertices and less than `50%` weight on `car`/`kart`/steer joints). A kart without win / lose frames keeps the procedural hop / slump.
- **Verified in Studio (2026-12-11):** for all 18 karts, with the real hydrator and animator, at 13 STK frames each: identity `Transform` reproduces the bind pose (`<= 0.00001` studs), animated bone positions match forward kinematics (`<= 0.00016` studs) and rotations (`<= 0.0011 rad`). A 7-AI Hacienda race shows 8 karts with Bones changing every frame (`5.7 ms` average frame, `207 FPS` in the HUD); the player's `Steer` bone turned `10 deg`, head `5 deg` while steering.
- **Found and fixed on the way:** `assertSubmeshBounds` compared the raw `MeshSize` with the `0.05` padded size, which failed for thin parts (Beastie `Body_8`, `0.0419`) and for flat quads; it now accepts the raw or the padded extent.
- **Limits:** no human feel check; `Bone.Transform` has no scale, so squash / stretch and breathing scale keys are dropped (Beastie, Konqi forearms `0.6x` to `1.6x`); Beastie and Konqi keep `~580 KB` of per-frame mocap each; the steering wheel animates only where its joint is skinned into a moving part; kart-select `selection-start` / `selection-end` clips (5 karts) are not exported and the `MenuBackdrop` turntable shows the rest pose.

## 39. Kart animations switch, alpha / glass kart parts, and a resilient add-on catalog fetch (`KartAnimToggle`, `kart_emit.kart_part_treatment`, `addon_sync.fetch_online_assets_text`)
- **Decision:** `Options > Graphics > Kart animations` (default on) skips the skeleton animation and rests the bones; four karts get per-part render treatments (alpha `SurfaceAppearance`, glass transparency, hidden or mode-only props) instead of new meshes; the add-on sync retries the catalog download with backoff, checks `Content-Length`, falls back to `build/online_assets.cache.xml`, and only as a last resort repairs the cut XML (never publishing from a repaired partial feed).
- **Why:** low-end devices need a way to drop the per-frame `Bone.Transform` cost; `MeshPart.TextureID` ignores PNG alpha, which made Pidgin's feathers, Puffy's canopy and Wilber's lenses opaque; a mid-truncated `online_assets.xml` crashed `addon_sync` with `ParseError: unclosed token`.
- **Thunderbird:** the skinned rescue bird and the start referee already play the real `thunderbird.spm` wing loop (decision of 09b8c98); this change only moved the rescue-frame selection into `RefereeVisualMath.rescueFrameForTicks` so Lune can test it.
- **Addendum 2026-12-12:** upstream serves `online_assets.xml` cut at `413696` bytes (the server's `Content-Length` matches the cut body), so retries cannot fix it and CI saw the same. `addon_sync` therefore publishes from the repaired partial feed (whole entries only; an entry older than the ledger is never re-published, `apply_partial_feed_guard`) instead of refusing. Pidgin's feather fan is a static mesh because a skinned part thinner than `0.05` studs was drawn about `1.1` studs above the kart.

## 40. Full add-on catalog feed, audit gate and wave publishing (`addon_sync.load_catalog_source`, `addon_audit.py`, `addon-publish.yml`)
- **Decision:** when `online_assets.xml` arrives cut off, `addon_sync` reads the same server's complete `dl/xml/assets.xml` (legacy `http://addons` URLs rewritten to the live download host) before the cache, the snapshot or the repaired partial feed; `OnlineAddon` carries the community `rating`. `addon_audit.py` classifies every not-yet-allowlisted approved add-on (Ready / Needs review / Blocked) into `docs/addon-audit-report.md` and never edits the allowlist. *Add-on publish* takes `max_batch` (default `15`, was `5`).
- **Why:** the primary feed lost about 70 % of the catalog to a server-side cut that no client change fixes, so only the ~526 first entries were ever visible; adding hundreds of add-ons by hand-checking each one is not reviewable, while the AGENTS.md texture gate and ToS gate stay human decisions; 15 add-ons fit the 90 minute job limit.
- **Not changed:** the Add-Ons browser still renders every matching card at once (tabs + search, no paging); the DataStore entry is nowhere near its 4 MiB limit (measured in the audit report).

## 41. Purge of five copyrighted kart ports; cutout split and lap fixes for add-ons (`addons_blocklist.json`, `mesh_tiling.split_by_transparency`, `CheckManager`)

- **Purged:** `force`, `hotrod`, `iron-eagle`, `jalapeno`, `lightning` were copies of copyrighted vehicles that passed the metadata and license gates. They are removed from the allowlist, ledger, catalog, fallback and credits, their ids are in `blocked_ids`, and every `CrystalDaEevee` kart port now audits as REVIEW.
- **Why:** a GPL `License.txt` in an archive says nothing about who owns the modelled vehicle; only a person looking at the model can tell.
- **Add-on rendering and laps:** see the two 2026-12-12 entries in [divergences.md](divergences.md) (cutout split, lap line width, rescue clamp over the `other-ids` graph).

## 42. Lap rejection log for driven karts; "A Secret (Soccer)" purged

- **Lap report not reproduced:** a player reported that `waphin` laps never count after `f6fcc21`. Studio races on 2026-12-12 through the real client-input path counted Lap 1 -> 2 -> 3, with 7 AI, at an 18 m/s ramp approach and after a forced rescue on the ramp lip; reversed order also walks cleanly. No lap logic was changed. The server now prints each lap a player finishes and warns when a player passes the start line without it counting (`CheckManager.describeRejectedLapPass`: which check group is still armed, or that the kart went beside or above the line). Lines start with `[OpenKart][Lap]`.
- **No rescue change:** the climb ramps are `cannon.png` zippers. The earlier soft-lock came from a headless drive that never activated the track materials.
- **Purged:** `a-secret--soccer-`; its own `license.txt` says the sprites belong to Pizza Tower and the Tour De Pizza team. Removed from allowlist, ledger, catalog, fallback and credits; the id and "pizza tower" are blocklisted. The live catalog drops it at the next *Add-on publish* run; a place built before this commit still lists it from its bundled fallback until republished.

## 43. Playtest fixes resolved at runtime where possible (`ArenaNavGen`, moving decks, reverse tyres)

- **Arena navmesh at load, not at export:** `AddonService` generates a roaming graph for battle / CTF arenas without `navmesh.xml`, so already published arenas work without a re-upload. Soccer is excluded.
- **Movers as decks:** wheel rays and a per-tick carry are computed from the mover's animation on both sides; no new snapshot state, no physics parts.
- **Reverse only:** upstream's no-slip side constraint applies while reversing. Forward driving keeps the Pacejka curve.
- **Needs a re-upload:** the skin-weight fix (`liz`, and built-in karts with unweighted vertices) and the full-path material rule (`usc19`) are converter changes; published Models keep the old data until re-published.

## 44. Add-on driving fixes live in the converter, keyed per add-on (`collision_prisms`, `slopeGripMinDot`, height windows)

- **Curved collision (`pipe-arena`):** Roblox's convex decomposition of a chunk that wraps part of a pipe stood up to 2.25 m inside it. Its `has-gravity` chunks are exported as one closed prism per flat convex patch (`ADDON_PRISM_COLLISION`); the drivable face is the source triangle. About 5,900 collision parts instead of 2,000. Other add-ons keep their chunks.
- **Tube ramp (`gogi-kavaro`):** its ramp materials are prisms too, because one chunk holding the floor and ceiling rims sealed the tube's mouth; the rim above the ground gets an apron (docs/divergences.md). Wedged karts were found only by driving with chassis sweeps, not by ray profiles.
- **`gogi-kavaro`, second round:** every material but its boundary walls and round props is now prisms (about 3,000 parts). Splitting two materials left an invisible hump at the top of the centre ramp. Its sheets are wound either way, so prism depth goes downwards: against the winding, one ramp sat 0.12 above its source. Low ramp ends are also filled solid to the ground, since a kart wedged under or on the side edge of a sheet cannot reverse.
- **Generated arena navmesh:** flooded only within 24 m of the starts and items (outer scenery had left 16 m cells and frozen bots), up to 1,500 nodes, and no node where something hangs under 1.2 m.
- **Steep ramps (`gogi-kavaro`):** grip is a per-material value the converter writes, not a global tuning change (docs/divergences.md).
- **AI height window (`what-a-great-game`):** driveline points carry quads.xml `<height-testing>`; without it the AI lost the banked road and drove back for a lower one. Built-in tracks export unchanged.
- **Pipe walls:** on a `has-gravity` surface, floor-or-wall is judged against the kart's up, not world up.

## 45. Online AFK removal, field of view, upright respawn markers, marine-remains and bea_1 (`AfkPolicy`, `collision_prisms`, `kart_skin.swap_twins`)

- **AFK:** a player idle for 30 s of driving (warned at 20 s) is benched: their kart leaves the match and they see the online lobby. The connection and everyone else's match stay. The countdown and loading do not count. STK's equivalent is a 60 s kick from the server.
- **Field of view:** the player's setting (60-110, default 70) is the base; each camera preset keeps its offset from Standard.
- **`marine-remains`:** road, ramp, gantry and glass materials are exported as prisms. Confirmed by driving: with whole chunks the player and all three AI karts stopped at the foot of the water exit ramp.
- **`bea_1`:** duplicate driver armatures swapped by scale are folded onto the drive copy in the converter.

## 46. Banana respawn marker; vertex-painted add-on meshes and flat sky colour (`PickupHologramMath`, `addon_sync`)

- **Banana:** a collected peel gets the same upright ring, growth and white-dot burst as boxes and nitro, using STK's `icon-banana.png` in the banana glow yellow.
- **Vertex colours:** carried on the mesh (glTF `COLOR_0`), not baked into a texture: Open Cloud keeps the bytes unchanged (checked with a three-colour test upload), so STK's gradients survive. The built-in tracks keep their palette-texture bake.
- **Sky colour:** the converter bakes a one-colour sky box, so it also works on places published before this change.

## 47. Falling weather particles (`WeatherMath`, `WeatherController`, `WeatherParticles`)

- **Data:** `environment.weather` on both stock track modules and add-on metadata, written by the converter (`track_environment.parse_weather`). The stock `rain.xml` / `snow.xml` values are copied into the converter because the publish job has no stk-code checkout.
- **Level:** shown only at Particle effects = Enabled, as STK does.

## 48. Time-trial ghost wins are judged from the server's own ghost store (`AchievementService`)

The client names which stored ghosts to race; `AchievementService.onRaceStart` reads their times from `GhostStore` at once (before this run can save a new personal best) and `onRaceEnd` compares them with the server's finish time. Missing or late records count as not beaten. `GreyboxKartServer` no longer computes a time trial's place or "beat the ghost" at all.
## 49. The tutorial is the upstream track; high scores and rankings are separate

- **Tutorial:** converted from `tracks/tutorial` instead of running on Hacienda with invented objectives. Internal tracks go in `TrackIndex.hidden`: loadable by id, listed nowhere.
- **Rankings vs Highscores:** Rankings stays the online leaderboard; Highscores is the player's own best times, stored server-side per player.
- **Gold driver:** the two time-trial ghosts must belong to two different drivers; your own global ghost and personal best are one.

## 50. Wave 5 add-on kart export and hydration fixes (`kart_emit`, `spm_armature`, `kart_skin`, `addon_sync`, `AddonAppearance`)

- **Speed-weighted object transforms (`kart_emit.py`):** `<speed-weighted-objects>` now apply `scale` and `rotation` (`lm * rm * sm`, `kart_model.cpp:L852-L860`), fixing oversized `gear.spm` parts on `kiki--cyber-squirrel-`.
- **Multi-armature `joints_used` & bind scale (`spm_armature.py`, `kart_anim.py`, `kart_skin.py`):** `SpmArmature.joint_offset` accumulates `joints_used` rather than `joint_total` (`sp_mesh_loader.cpp:L710-L725`), `SkinSampler` uses `affine_inverse` for scaled bind matrices, and `analyze_rig` maps vertex skin indices through `JointTable.skin_to_global`.
- **NUL-trimmed SPM texture names & shared base-STK/CC0 reuse (`kart_emit.py`, `mesh_inspect.py`, `addon_sync.py`):** `.spm` material strings stop at the first NUL byte while preserving UV flags (`the-black-hole` `hole.png`), `load_base_texture_ids` includes shared `cc0_*`/`stk*` kart textures, and multi-texture add-on wheels split per material around `wheel_pivot_studs` (`old-car`).
- **Kart flat/vertex color hydration (`AddonAppearance.applyKart`, `AddonService.lua`):** untextured add-on kart meshes apply `VertexColors` white or `FlatR/G/B` `SmoothPlastic` without resetting textured parts.

## 51. VR support (`src/shared/vr/*`, `src/client/vr/*`, `VrPoseRelay`)

- **Pure modules, thin glue:** wheel, head turn, camera motion, haptics, pose packets, rig rules, IK and the controller layout are pure Luau under `src/shared/vr/` (tested in `tests/VRSupport.spec.luau`); `VRSession` / `VRRigApply` / `VRHands` are the only Roblox-API code.
- **Inert without a headset:** every entry point is gated on `VRService.VREnabled`. `VRSession.force(true, provider)` simulates one in Studio (used for the verification probes, not shipped behaviour).
- **Input path:** VR controllers arrive as `Gamepad1`; while VR is active `InputMapper.createLive` maps them through `VRSession.map` instead of the pad bindings, and `InputMapper.combine` takes the VR source as an optional fourth input so the item look-back (button or head turn) is separate from the camera flip.
- **Rigs by name and position, never hierarchy** (flat skeletons); every driven bone gets an absolute world target from its rest pose, so the same code poses flat and hierarchical rigs.
- **Settings:** `vr = { steeringMode, haptics, cameraMotion }` in `SettingsSchema` (old saves load with the defaults), edited in `Options > VR`.
- **Pose relay is cosmetic:** server never reads it for gameplay; AFK / lap / pickup rules are untouched.

## VR: port of stk-vr-1.5 (2026-12-17)

Supersedes section 51 and the 2026-12-15 overhaul below where they differ.

- **The reference is the design:** VR behaviour, numbers and settings come from `stk-vr-1.5`, the user's OpenXR port; OpenKart choices are listed in `docs/divergences.md` "VR support".
- **Pure maths, thin glue:** settings, wheel, comfort, rig analysis, arm solve and cockpit geometry are Lune-tested modules under `src/shared/vr/`; `src/client/vr/` only turns them into instances.
- **Bones, not IKControl:** the kart drivers are skinned kart meshes, not Humanoid rigs; the solver writes their own bones.
- **Per-kart measurements are generated** (`tools/stk2rbx/vr_cockpit_emit.py`), never hand-placed.
- **Settings keys are the reference's** (`settings.vr.vr_*`), with a one-time migration from the old four options.
- **HUD and cockpit meet in `VRHudBridge`:** the race HUD keeps computing the values; in Dash mode the dashboard shows them and borrows the mini-map.

## VR overhaul (2026-12-15)

- **HeadScale 0.30, AutomaticScaling Off:** OpenKart's 1 stud ~ 1 m karts need `Camera.HeadScale = 0.3` (Roblox: 1 stud = 0.3 m / HeadScale); `vr.headScale` (0.22-0.45) fine-tunes it. Replaces the earlier HeadScale 1.
- **No fingers anywhere in VR:** the character's own arm bones are IK-driven; karts without arms get featureless mittens. The pose packet is 33 bytes (no curl).
- **One button per action:** A drift (buffered by `VRDrift`), B nitro, X fire, Y look back, L3 rescue, R3 recenter; grips only grab the wheel.
- **Mirror is VR-only and floating:** no housing / stalk / per-kart eligibility; a client-only glass with a PlayerGui `SurfaceGui` and a capped, sliced `ViewportFrame` feed.
- **VR UI on world-space panels:** `VRPanels.mount` adopts a ScreenGui's children into a `SurfaceGui`; menus in front, HUD on a dash below the wheel. VR boot preload is capped at 2 s (`LoadingModel.bootPlan`).
- **VR mirrors upright with gradient sky (`VRMirrors`):** Roblox `ViewportFrame` blanks on negative `UDim2` sizes, locks `IsMirrored` to `RobloxScriptSecurity`, and does not render `Sky` instances. Mirrors render upright (`FLIP_WITH_NEGATIVE_SIZE = false`) over a vertical sky-to-horizon `UIGradient` backdrop while syncing proxy `CFrame`, `Color`, and `Transparency` directly.

## 42. Multiplayer server liveness, host migration, live join & authority guards (2026-12-17)

- **Short TTL + immediate teardown:** Reserved lobby entries use `75 s` TTL / `20 s` refresh / `65 s` stale filter (`ReservedLobbyFilter`) and are explicitly deleted from MemoryStore on last-player departure, creator teleport failure, and `game:BindToClose` so empty servers disappear immediately.
- **Host migration:** Leaving clears `preferredHostUserId`; host election prioritizes active admitted non-benched/non-spectating players; `hostUserId` replicates in both `SessionState` and `LobbyState` so Lobby, Pause, and Results controls update live (including host `"End match"` and `"Kick"`).
- **Live-join reactivity:** `GreyboxKartServer` pushes `SessionState` to spectators whenever `liveJoinDecision()` changes (such as `SET_PHASE -> GO_PHASE` or a slot opening), applies `LiveJoinHold` hover height immediately before the first snapshot, and syncs `matchStatus` on race load/start.
- **Per-player leave vs host-only match end:** In multiplayer sessions, `START_RACE` and `GP_NEXT` are blocked, `RETURN_TO_MENU` only removes the requesting player (teleporting them back to a public server on live reserved servers), non-host `RETURN_TO_LOBBY` removes only that player's kart cleanly while others race on, and the Results screen hides `Restart` / `Setup New Race`.

## Add-on license labels, per-kart engine sounds and the boost bars (2026-12-19)

- **License resolution:** `addon_sync.resolve_license` (allowlist `license`, then archive `License.txt`, then a clean feed label) feeds the ledger, catalog, Luau fallback and credits; `build_catalog` and `AddonCatalog.cleanLicense` are second guards. Editing `assets/addons_ledger.json` re-triggers the *Add-on publish* workflow (it watches that path), whose `--publish --push-datastore` run rewrites the catalog from the repaired ledger and pushes it to the `OpenKart_AddonCatalog_v1` DataStore even with nothing new to publish. A manual `workflow_dispatch` with `dry_run` off does the same.
- **Engine and skid sounds** come from `kart.xml` through `catalog_emit.py` into `CatalogData.lua`; unknown (add-on) karts keep `engine_large` and the shared skid.
- **Boost bars:** `HudState.stepBoostBars` feeds `BoostBars.lua` from the local kart's telemetry and `MaxSpeed` state, the three bars are created lazily by `BoostBarsPanel.render`, and the Options toggle (`ui.showBoostStats`, key kept for saved settings) now defaults on. They replace the earlier text panel (nitro / skid / zipper usage counters), which is removed.

## Installed-only add-on preload and add-on load path (2026-12-21)

- **Preload scope:** `AddonService.preloadInstalled` queues only ids in a player's installed list (`AddonLibrary`) that exist, un-retracted, in the server catalog, on join and on install (`AddonPreload.enqueueInstalled`). The rest of the ~217-entry catalog is never loaded. Ids are deduplicated across players and against loads in flight; concurrency 2, per-lane budgets 3 tracks / 8 karts (of the 6 / 16 LRU slots, so a preload never evicts a template), paused while an explicit `ensureLoaded` (a pick, a race loading) runs or a race phase is active; a retry once on failure, then given up.
- **Single flight:** `AddonLoader.request` and `AddonService.ensureLoaded` use `SingleFlight`: a second request for an add-on that is loading waits for the first (it used to fail with "already loading"); registration and template building also run once.
- **Submeshes:** the distinct `MeshModelAssetId` glbs of an add-on load concurrently (5 at a time) before hydration instead of one `LoadAssetAsync` per placeholder in sequence; the mesh cache is deduplicated per id and freed with the last add-on that references it (it was never freed).
- **Collision chunks:** add-on tracks build their chunk MeshParts once into `AddonChunkCache` (LRU 3, running race pinned, dropped with the add-on) and every round clones the template; installed tracks get theirs built ahead of time while no race runs. Stock tracks are unchanged.
- **Catalog reply:** icon resolution no longer blocks `GetAddonCatalog` (it resolved every entry's thumbnail with a sequential `LoadAssetAsync` on the first call); installed icons resolve in the background first, the others only while a browser refresh asks for them.
- **Remote payloads:** `AddonRuntime` goes only to players that do not hold the registration (re-sent after 30 s); late joiners get only add-ons somebody asked for, not merely preloaded ones. `PrepareAddon` skips its 1.5 s cooldown for an add-on that is already loaded. The previous race track is unpinned when the next is pinned (`releaseRace` was never called, so pins accumulated).
- **Client:** `AddonClient` warms installed add-ons' thumbnails (and an installed kart's template once streamed) with `ContentProvider:PreloadAsync` in the background; uninstalled add-ons are never preloaded.

## Add-on Wave 13: replace instead of hold, and upload licensed stock textures (2026-12-21)
- A flagged texture in an otherwise clean add-on is replaced during conversion (`ADDON_TEXTURE_REPLACEMENTS`) rather than holding the add-on back, as in Wave 12; the replacement kinds now include in-place edits of the existing PNG (`erase_text`, `clear_rect`, `fill_rect`) so a wheel sheet or map keeps its look minus the printed text. Raw files with ToS text go on the upload hash denylist; license-only swaps (Pexels sky, Free Art License trees) do not.
- A stock STK texture with a per-file stanza in `textures/licenses.txt` is uploaded once as an Image and registered in `assets/stock_textures_roblox.json` instead of every add-on flat-tinting it; textures without a stanza stay flat-tinted (or get a CC0 substitute).
- Add-on icons that cannot be the archive's own are rendered offline from the sanitised extracted copy (`icon_file`), never `skip_icon`.

## Wave 13 playtest fixes (2026-12-21)
Root causes are in `docs/divergences.md` (section "Wave 13 playtest fixes"). Two runtime changes came out of them: movables now collide with static track geometry (`TrackObjectWorld.collideWalls`, every track), and two opt-in per-track data flags (`edgeRescueDefersToReset`, `rescueStepsBack`) that add-ons turn on from `addon_sync.py`. The step-back rescue is native behaviour (`track_sector.cpp:L144-L159`) that we kept opt-in until the other tracks are play-tested.

## Add-on Wave 14: fix the icon renderer, credit a named source, replace an ungranted texture (2026-12-21)
- The offline kart icon renderer is now a committed tool (`tools/stk2rbx/render_kart_icon.py`, with orientation tests). The throwaway script behind the Wave 13 icons drew karts mirrored and from underneath, so the two Sara icons were re-rendered and re-queued with the ledger's `republish` flag (a changed `icon_file` alone does not republish).
- An "Attribution" license with no version is accepted when the archive names the author: the name is credited (`old-xr591` arc pictures). A texture with no grant at all is replaced by a self-authored CC0 one and reported as a license replacement, not a ToS one (`LICENSE_GAP_KINDS`); it needs no upload denylist entry.
- Real vehicle bodies and software brands are blocklisted by id. A national flag alone is not treated as a brand, so `astroplane` is only left unlisted.

## 2026-12-21: weekly add-on report goes straight to `main`

- The staging PR opened by `GITHUB_TOKEN` waited on workflow approval, so the weekly check now commits its report to `main`. The human gate is unchanged: only an edit to `assets/addons_allowlist.json` publishes anything.
- New and revised add-ons are found against `docs/addon-staging-seen.json`, not the committed feed snapshot: publish runs commit the snapshot, and a second writer could make their ledger rebase conflict.

## 2026-12-22: add-on arenas carry their modes in the catalog

- A map can host several modes (`bizarre-darkness`: Battle, CTF, Soccer), so arena and soccer catalog entries have a `modes` list taken from the upstream `track.xml` flags. `type` stays as it was: it decides the loader, the minimap and old clients' tabs.
- The menus need the list before a map is loaded. CTF used to ask `ArenaData`, which only exists once the Model has streamed in, so no add-on arena was ever offered.
- An entry without `modes` behaves as before. A live DataStore entry without them keeps the bundled ones.

## 2026-12-22: CTF bots get objectives; FTL distances are unwrapped

- CTF roles live in a pure module (`src/shared/ai/CtfAI.lua`) that only chooses where to drive; `ArenaAI` still drives and fires. Battle, soccer and 3 Strikes are untouched by it.
- The new arena navigation recovery (nearest-quad sector, crash-based stuck, steering reverse, backing out of orbits) applies to Battle, 3 Strikes and CTF only; soccer keeps its tuned behaviour (`ArenaAI.State.soccer`).
- Follow the Leader reads its own signed distances (`FtlPace.Tracker`). `AIController.totalDistance` counts a kart behind the start line as nearly a lap ahead; normal races keep using it unchanged.
- Arena AI changes are measured with a headless match simulation (`tests/support/CtfSim.luau`; real collision for built-in arenas, the navmesh as floor and walls for add-ons unless converted collision chunks are passed in).
- The simulation's chassis is an exact oriented box against the collision triangles (`tests/support/ChunkWorld.luau`). The earlier centre-point wall test let karts pass rail-fence ends that pin them in Studio.
- For add-ons the simulation needs the published collision steps (`split_curved_collision`, hole patches) and the add-on's own materials; without them gravity walls and reset floors are wrong. Its sweeps still differ from Studio's `Blockcast`, so confirm wall-heavy arenas live.
- The simulation follows the server's per-mode setup: gated (`modeCond`) geometry only in its mode, and the track's surface materials (boosters, resets). Without both it reported flags as sealed off that players could reach.
- A kart behind the start line reads a negative distance (`race/LapDistance`), as STK's overall distance does.

## 2026-12-22: tipped karts hold walls again; add-on Wave 15

- **Walls follow STK's rule:** a wheel ray along the kart's underside is contact at any speed, and `has-gravity` turns gravity and self-righting even with no wheel down. The 3 m/s cutoff from `c8d6649` is gone. The one deliberate exception stays: a wall *beside* an upright kart does not catch it (requested for `pipe-arena`).
- **A borrowed base arena is credited:** `lava-island_1` and `interplanetary-war` are built on Battle Island, which their archives do not say, so its author is credited next to theirs.
- **Collision model against Studio:** the one-hull-per-chunk model predicted 60 % of `parkade`'s floor proud; Studio's decomposition had none, with or without the prism rule. The model finds suspects, Studio decides.

## 2026-12-22: Egg Hunt on add-ons that ship their own eggs

- **One source for the rule:** the converter's `egg_modes` decides from the map's own `easter_eggs.xml`, writes `modes: ["egghunt"]` to the ledger and catalog, and puts the positions in the Model's metadata. The selector reads the catalog, so an installed map is listed before its Model has loaded; the match reads the positions from the loaded Model (`EasterEggSets`).
- **`modes` now also describes racing tracks**, but only with `egghunt`. A track entry without it is a plain racing track, and arenas and soccer fields can never carry it.
- **No mass republish:** the converter had been writing the eggs into every Model since 2026-12-09 and nothing read them. The 13 live Models were checked in Studio; their catalog entries only needed the mode.

## 2026-12-22: menus follow STK 1.5's screens

- **Flow:** Singleplayer opens the kart selection, then difficulty and mode, track, race setup; back walks the same way. "Setup New Race" after a race starts at the mode screen, since the kart is chosen.
- **One module per screen:** kart, track, race setup and profile left `MenuGui.client.lua`, which only wires them together now. Shared looks live in `SkinWidgets`; the online screens take theirs from `OnlineWidgets`, so a skin change reaches all of them.
- **Peach stays the default look** (the owner's decision, 2026-12-23), as in STK. Ruby was the default for one day; settings version 5 moves the players it had switched back.
- **News is data, not a feed:** a post is an entry at the top of `NewsData.POSTS`. A test holds the date format, the order, plain wording and Roblox's no-links rule.
- **Selection clips are appended, not re-exported:** the kart converter has moved on since the official karts were uploaded, so a re-export would replace meshes that have nothing to do with the preview.

## 2026-12-23: add-on Wave 16 and films

- **Only finished maps are added:** `cz45-hillside` went in after its pictures were cleaned and AI karts had lapped it in Studio. `on-an-iceberg` was withdrawn: its ogre's skin sheets show a bare chest and bare buttocks. `old-zen-garden-0-8-x` stays out (13 ungranted textures, a shortcut worth about 30 % of a lap).
- **Skin sheets are reviewed for nudity, at full size:** looking for text and logos is not enough, and a texture is judged as a flat picture, not as it looks on the model. Both ogre sheets are on the upload denylist.
- **A texture that is never solid is a film, not a cutout:** glass, water and an aurora are blended, leaves and nets stay cut out. The line is alpha 200 because goal nets reach 242 and the most solid water in the catalog 194.
- **Published maps are not touched by the new rule** until the owner asks for a republish; the list is in docs/addons-setup.md.
