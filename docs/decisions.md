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

## 9. Snapshot Input Acknowledgement Follows the Server Tick (`src/shared/net/InputAckClock.lua`)
- **Decision:** A snapshot's `lastInputSeq` names the client tick the server state corresponds to (`serverTick + offset - 2`), not the highest input packet received. The per-player offset is the minimum of `packetSeq - 1 - serverTick` over the last `60` packets, and is shifted at once when the server sheds `FixedStep` debt.
- **Rationale:** The server holds the latest input across several ticks. Acknowledging only that packet's seq made the client replay ticks the snapshot already contained, by a different amount on almost every `30 Hz` snapshot. In a Studio playtest at `~239 FPS` this produced corrections up to `0.37 m` and `10.6%` RMS kart render-speed error, which read as camera judder at high refresh rates (the reconciliation-off bisect, `F8`, was smooth).
- **Limits:** The server still applies inputs on arrival (no per-tick input buffer), so latency jitter and client hitches can still cause isolated corrections.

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
