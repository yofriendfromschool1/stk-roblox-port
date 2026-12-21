# Artist Debug mode

STK's artist debug mode (`user_config.hpp:L1407`) with its debug flags, flight keys and quick-launch command-line flags,
rebuilt for Roblox. Everything here is **solo / offline only**: flight, the free-fly camera and quick launch are refused
in every multiplayer session, on the client *and* on the server.

## Turning it on

Options > Interface:

| Row | Meaning | Locked until |
|---|---|---|
| **Artist Debug Mode** | master switch (default off) | - |
| **Check Debug (`--check-debug`)** | draws the track's check lines and prints crossings | Artist Debug Mode is on |
| **Track Debug (`--track-debug`)** | draws the main and additional drivelines | Artist Debug Mode is on |

The two sub-rows are greyed out and read as unchecked while the mode is off. The stored choice survives, but
`SettingsSchema.artistDebugEffective` (and `ArtistDebug.effective`) force both flags inactive until the mode is on, as
STK reads `--check-debug` only inside `if (m_artist_debug_mode)` (`main.cpp:L1126-L1132`).

In **Studio only**, the attributes `OpenKartQL_artistDebug`, `OpenKartQL_checkDebug` and `OpenKartQL_trackDebug`
(boolean, on `Workspace`, `ReplicatedStorage` or the `LocalPlayer`) switch the same flags on without touching saved
settings.

## Artist Debug menu (F7)

With the mode on, **F7** (or the `ARTIST (F7)` button at the top right) opens the menu:

- **First-person / free-fly camera** (also `Ctrl+F2` on, `Ctrl+F1` off, as in `debug.cpp:L1475-L1496`)
- **Show hidden collision geometry** - makes the track's collision `Surfaces` visible on this client only
- **Check Debug** / **Track Debug** - the same switches as the options page
- **Quick launch / cutscene** - track id (`-t`), karts on track (`-k`), *Race now* (`-R`), **Launch now**, and
  **Replay track intro** (`--cutscene`)

## Flight and cameras (solo only)

| Keys | Effect |
|---|---|
| `I` / `K` | the kart flies up / down (`debug.cpp:L1674-L1689`) |
| free-fly camera: `W A S D` | move |
| free-fly camera: `Q` / `E` | turn left / right (smoothed) |
| free-fly camera: `I` / `K` | up / down |
| free-fly camera: right mouse drag, `Shift` | look around, move 3x faster |

Kart flight steps the kart's height at 6.6 m/s (STK's terminal flight speed: gravity flips to +8 m/s^2 in
`moveable.cpp:L132` and `kart.cpp:L2963` damps velocity by 0.99 per 120 Hz step). It runs after the physics step on both
the client (prediction) and the server, so they agree. A flown race can never set a ghost or highscore
(`GhostRecorder.markCheated`).

### The multiplayer block

`ArtistDebug.isMultiplayer` is true for any play mode other than single player, an online lobby session, a hosted
(reserved) server, a split-screen second player, or **another human in the same server** (a public server counts). In
all of them:

- **Client:** `ArtistDebugClient` re-evaluates `ArtistDebug.clientMayFly` every frame, so entering multiplayer drops out
  of the free-fly camera and stops requesting flight on the very next frame.
- **Server:** the flight request has no remote of its own. It rides the ordinary input packet (`NetCodec` `FLAG_FLY`,
  where the brake / nitro bits mean down / up; no extra bytes). The server re-derives permission on every tick from its
  own session state and the player's cached saved settings (`ArtistDebug.acceptFlyAxis`), never from anything the client
  sends, and drops the request otherwise.
- **Camera watchdog (`CameraGuard`, commit `dc9e4d8`):** stands down only while `ArtistDebug.watchdogPaused` is true, that
  is only for an engaged *solo* free-fly camera; never in multiplayer.

## Check Debug

Every check line is drawn as a translucent wall (1 m below to 4 m above the line, `check_line.cpp:L86-L90`): **red while
armed for the local kart, white while not** (STK draws grey; `check_line.cpp:L134-L136`). The armed set is the kart's
`nextCheckpoint` group. Each crossing of the local kart prints, for example:

```
[OpenKart][CheckDebug] racer=Tux crossed checkline 1 (activate, group 1) -> armed group 2, lap 0/3
```

Only the local racer's crossings are printed (the client predicts them; STK prints every kart's from the server loop).

## Track Debug

Draws the main driveline loop (green), every additional branch (orange) and the links from branches to the main loop
(magenta), from the same `drivelineQuadCenters` / `drivelineBranches` the AI and rescue code use (the converted
`quads.xml` / `graph.xml`). A summary line is printed once per track.

## Quick launch and cutscene flags

Roblox has no command line, so STK's flags (`main.cpp:L580-L582, L1620-L1705`) are attributes named `OpenKartQL_<flag>`,
read from `Workspace`, `ReplicatedStorage` or the `LocalPlayer` once, as soon as the boot screen ends on the menu:

| Attribute | STK flag | Effect |
|---|---|---|
| `OpenKartQL_noStartScreen` (bool) | `-N` / `--no-start-screen` | skip the menus; start a solo race on the chosen track |
| `OpenKartQL_raceNow` (bool) | `-R` / `--race-now` | also skip the track intro and ready-set-go (race starts at GO); implies `-N` |
| `OpenKartQL_trackId` (string) | `-t` / `--track` | any built-in track id or installed add-on track id |
| `OpenKartQL_kartCount` (number) | `-k` / `--numkarts` | karts on the track including you (clamped 1-20) |
| `OpenKartQL_cutscene` (string) | `--cutscene=NAME` | replay that track's intro with no AI karts (see divergence); implies `-N` |

Example (Studio command bar, edit mode, then press Play): `workspace:SetAttribute("OpenKartQL_raceNow", true)`,
`workspace:SetAttribute("OpenKartQL_trackId", "zengarden")`, `workspace:SetAttribute("OpenKartQL_kartCount", 6)`.

Guards: quick launch is **ignored in any multiplayer state**, and outside Studio it needs Artist Debug Mode. It goes
through the same `START_RACE` remote and server sanitizer as the menu's Start Race button; the server re-validates the
`quickLaunch` payload (`ArtistDebug.serverQuickLaunch`) and refuses it in multiplayer.

The F7 menu fires the same request.

## Code map

| Module | Role |
|---|---|
| `src/shared/debug/ArtistDebug.lua` | gate, multiplayer predicates (client and server), watchdog pause, quick-launch rules |
| `src/shared/debug/FreeFlyMath.lua` | key mapping, free-fly camera integration, kart flight step |
| `src/shared/debug/CheckDebug.lua` | check-line active / colour state, crossing log line |
| `src/shared/debug/TrackDebug.lua` | main / additional driveline polylines |
| `src/client/debug/ArtistDebugClient.lua` | menu, views, camera, flight request, quick-launch driver |
| `tests/ArtistDebug.spec.luau` | gate, multiplayer block, colours, crossing log, quick launch |
