![](https://github.com/yofriendfromschool1/stk-roblox-port/blob/main/OpenKart.jpg?raw=true)

# OpenKart
- https://www.roblox.com/games/90228466903424/OpenKart
**Unofficial port of [SuperTuxKart](https://supertuxkart.net/) (`1.5`) to Roblox.**
- https://youtu.be/9AQnYQfpDjg
- **Upstream source:** https://github.com/supertuxkart/stk-code (pinned tag `1.5`, commit `1fb491f507216c5d181ccd85f29ff08eca003827`)
- **Upstream assets:** `https://svn.code.sf.net/p/supertuxkart/code/stk-assets` (pinned SVN revision `18627`)
- **License:** GNU General Public License v3.0 or later ([LICENSE](LICENSE)) for all OpenKart source code; imported/converted media carries per-file Creative Commons / open licenses tracked in [assets/CREDITS.md](assets/CREDITS.md).
- **Trademark notice:** `"SuperTuxKart"` trademark permission is currently **PENDING** ([docs/upstream.md](docs/upstream.md)). **`OpenKart`** is the fallback title until upstream permission is granted.

---

## Current Status

OpenKart is **live on Roblox** and in the post-launch playtesting stage. Shipped so far:

- **Content:** all official SuperTuxKart 1.5 racing tracks, battle arenas, soccer fields and characters, converted offline by `tools/stk2rbx`.
- **Game modes:** Normal Race, Time Trial (with ghost replays and server-side ghost anti-spoofing), Follow the Leader, Grand Prix, Easter Egg Hunt, Battle (3 Strikes / Free-For-All), Capture the Flag, Soccer (with ball cam and negative-friction arenas), interactive **STK Tutorial** (`Pidgin`), and Ranked / multiplayer lobbies with vote fast-start, live join, spectating, and AFK lobby kick.
- **Official Add-Ons:** **201 allowlisted add-ons** across Waves 1–14 (**70 racing tracks, 22 battle arenas, 26 soccer fields, and 83 karts**; `186` published in `assets/addons_ledger.json`, `17` queued for `Add-on publish`: 15 Wave 14 entries and 2 re-queued Sara karts) published via Open Cloud and hydrated at runtime from the DataStore catalog + `AddonCatalogFallback.lua`. A weekly sync checks the official STK catalog and commits a staging report to `main`; a maintainer reviews licenses and textures and adds the id to `assets/addons_allowlist.json` (manual ToS/license gate); Open Cloud then publishes the add-on with alpha transparency, UV-scrolling banners, add-on zipper pads, animated props, and `.spm` karts. Details: [docs/addons-setup.md](docs/addons-setup.md).
- **Achievements & Roblox Badges:** 23 in-game achievements (the official STK set plus OpenKart cup trophies and milestones). **All 22 badgeable achievements** are wired to real Roblox Badge IDs under Universe `10778819290` in `src/shared/achievements/BadgeConfig.lua` and active in-game (retroactive sync on join). The checklist is generated: [docs/roblox-badges-checklist.md](docs/roblox-badges-checklist.md).
- **UI & presentation:** STK-style boot kart-showcase loading screen, Main Menu with square Add-Ons tile, separate local **Highscores** (`OpenKartHighscores_v1`) and global **Rankings** (Glicko-like Top 50), 6-tab **Help** screen, **FOV slider** (60–110°), **weather particles**, upright pickup respawn holograms, and **username-first** (`player.Name`) player display.
- **Graphics:** optional real-time shadows, with track ambient scaled so shadowed scenes stay readable.
- **Input:** keyboard, gamepad and touch (tilt or on-screen wheel) controls.

Things may still be buggy, more playtesting is needed, and **contributors are welcome**. Feel and visuals need human playtests; automated checks do not replace them.

---

## In-Game Screenshots

### All Characters
![All ported characters](ingamescreenshots/allcharacters.png)

### All Racing Tracks
![All ported racing tracks](ingamescreenshots/allracetracks.png)

### Black Forest (In-Game)
![Black Forest in-game](ingamescreenshots/blackforestingame.png)

### Cocoa Temple (In-Game)
![Cocoa Temple in-game](ingamescreenshots/cocoatempleingame.png)

### Hacienda (In-Game)
![Hacienda in-game](ingamescreenshots/haciendaingame.png)

---

## Roadmap

### Next / upcoming
1. **Public playtesting & bug hunting:** recruit more testers to catch gameplay, physics, networking and mobile/gamepad edge cases, and reach Roblox's threshold of 100 highly engaged 16+ players to unlock **Kids & Select**, which opens OpenKart to under-16 and unverified accounts.
2. **Expand ToS-compliant official STK Add-Ons:** continue reviewing licenses and textures across the official catalog and progressively allowlist more IP-clean tracks, karts, battle arenas and soccer fields beyond the current 201 allowlisted add-ons.
3. **Ongoing polish** (open items logged as "Pending" in [docs/divergences.md](docs/divergences.md)): `CM_FALLING`, close-up and leader camera modes, per-class explosion duration, basketball expiry blast, reverse race mode, lightning/weather sound, texture scrolling on solid add-on objects, and Story mode / overworld / challenges that remain out of scope for now.

### Shipped
- Kart solver, drift/skid tiers, slipstream, items and attachments, STK camera, FOV slider, AI karts with difficulty levels
- All official tracks, characters, battle arenas, soccer fields, and the interactive **STK Tutorial** (`Pidgin`)
- Race modes: Normal Race, Time Trial + ghosts (with server-side anti-spoofing), Follow the Leader, Grand Prix, Easter Egg Hunt, Battle, Capture the Flag, Soccer (including negative-friction arenas)
- Server-authoritative netcode, ranked lobbies and global **Rankings**, separate local **Highscores**, vote fast-start, live join, spectating, and AFK lobby kick
- Music and sound effects, responsive HUD/menus (boot kart-showcase loading screen, Main Menu with square Add-Ons tile, 6-tab Help screen), touch and gamepad controls
- Official Add-Ons pipeline (weekly sync, Open Cloud publishing, runtime hydration) with **201 allowlisted add-ons** across Waves 1–14 (70 tracks, 22 arenas, 26 soccer fields, 83 karts)
- Achievements, cup trophies and **all 22/22 Roblox Badges** wired under Universe `10778819290`
- Username-first player display, weather particles, upright pickup respawn holograms, and real-time shadows

---

## Repository Layout

- `src/` — Luau source (`shared/`, `server/`, `client/`) synced via Rojo
- `tests/` — Headless Lune test suite (`tests/run.luau`)
- `tools/stk2rbx/` — Offline Python 3 converter for STK XML tracks, drivelines, checkpoints, `.spm`/`.b3d` meshes, and the add-on sync/publish pipeline (`addon_sync.py`)
- `assets/` — Converted Roblox models (`assets/roblox/`) and per-file license ledger ([assets/CREDITS.md](assets/CREDITS.md))
- `docs/` — Engineering specs and generated reports (do not hand-edit `roblox-badges-checklist.md` or `addon-staging-report.md`) ([physics-spec.md](docs/physics-spec.md)), [port-map.md](docs/port-map.md), [upstream.md](docs/upstream.md), [decisions.md](docs/decisions.md), [divergences.md](docs/divergences.md)

---

## Corresponding Source Build Prerequisites

To build and verify the complete place file from a fresh clone:

1. **Rokit toolchain** (`rokit.toml`): `rojo 7.8.1`, `wally 0.3.2`, `stylua 2.6.0`, `selene 0.32.0`, `luau-lsp 1.70.1`, `lune 0.11.1`.
2. **Roblox Luau type definitions** (`types/globalTypes.d.luau`, checked into the repo from `https://luau-lsp.pages.dev/type-definitions/globalTypes.None.d.luau`). Required for `luau-lsp analyze`; a missing definitions file is a hard verification failure.
3. **Python 3.10+** (standard library only — runs `tools/stk2rbx`).
4. **SVN** (or `python -m tools.stk2rbx fetch` over HTTPS) + out-of-repo checkouts:
   - `stk-code` tag `1.5` at `C:\dev\stk-code`
   - `stk-assets` revision `18627` at `C:\dev\stk-assets` (see [docs/upstream.md](docs/upstream.md))

---

## Development & Verification Commands

Convert the Month 1 spike track (`sandtrack`) and build the place file:

```powershell
python -m tools.stk2rbx convert C:\dev\stk-assets\tracks\sandtrack --out assets/roblox/tracks/sandtrack.model.json --report build/sandtrack-report.json
rojo sourcemap default.project.json --output sourcemap.json
rojo build default.project.json -o openkart-dev.rbxl
```

Live Studio workflow:
- Run `rojo serve default.project.json` and connect via the Rojo Studio plugin. **Restart `rojo serve` and reconnect** whenever `default.project.json` changes; never hand-edit `.rbxl`.

Run all automated checks before committing (confirm `types/globalTypes.d.luau` loads cleanly with zero definitions errors):

```powershell
python -m unittest discover -s tools/stk2rbx -v   # or: python -m pytest tools/stk2rbx
stylua --check src/ tests/
selene src/ tests/
luau-lsp analyze --definitions=@roblox=types/globalTypes.d.luau --sourcemap sourcemap.json src/
lune run tests/run.luau
```
