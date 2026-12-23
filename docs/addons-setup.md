# Add-ons: weekly sync and live publishing

Official SuperTuxKart add-ons are checked weekly, converted to standalone zero-script `.rbxmx` Models, published
through Open Cloud and streamed into the game on demand (`src/server/AddonService.lua`). Players install them from
the main menu's Add-Ons screen; no republish of the place is needed.

## Flow

1. **Weekly check** (`.github/workflows/addon-weekly-check.yml`, Sundays 06:00 UTC): fetches the official catalog,
   keeps approved final releases that pass `assets/addons_blocklist.json`, diffs against `assets/addons_ledger.json`,
   dry-run converts the first candidates and commits `docs/addon-staging-report.md` straight to `main` when it
   changed, with `docs/addon-staging-seen.json` (the add-on revisions already reported). The run's summary in the
   Actions tab lists the brand-new and revised add-ons since the last report, then the report. There is no PR and
   no notification of new add-ons. The commit is outside `Add-on publish`'s trigger paths and never edits the
   allowlist: nothing is uploaded.
2. **Review**: inspect textures and the license (AGENTS.md ToS gate). Add the upstream id to
   `assets/addons_allowlist.json`:
   `{"addons": {"some-track": {"tos_verified": true, "license": "CC-BY-SA 4.0", "auto_update": true}}}`.
   `license` is required when upstream left it empty. `auto_update` lets later revisions publish without a new review.
   `"skip_icon": true` uploads no thumbnail, for an add-on whose only offending image is its screenshot.
   `"icon_file": "<repo path>"` uploads that image as the thumbnail instead (see `tools/stk2rbx/render_arena_thumbnail.py`).
3. **Publish** (`.github/workflows/addon-publish.yml`, on a push to `main` touching the allowlist, or manually):
   uploads textures, meshes and the Model, updates `assets/addons_ledger.json` / `addons_catalog.json` /
   `src/shared/addons/AddonCatalogFallback.lua` / `assets/CREDITS.md`, and pushes the catalog to the DataStore
   `OpenKart_AddonCatalog_v1`, entry `catalog`. Running servers pick it up within 10 minutes.

## GitHub secrets (Settings > Secrets and variables > Actions)

| Secret | Value |
| --- | --- |
| `ROBLOX_OPEN_CLOUD_API_KEY` | Open Cloud API key (scopes below) |
| `ROBLOX_UNIVERSE_ID` | Universe id of the experience that reads the catalog |
| `ROBLOX_CREATOR_ID` | User id (or group id) that owns the uploaded assets |
| `ROBLOX_CREATOR_TYPE` | Optional: `User` (default) or `Group` |

## API key scopes

Create the key at the Creator Hub (Open Cloud > API Keys):

- **Assets**: `asset:read` and `asset:write` (shown as `assets:read` / `assets:write` in some views).
- **DataStores** on the experience: `universe-datastores.objects:read` and `universe-datastores.objects:update`
  (v2 read/update). No create scope is needed: the entry is written with `allowMissing=true`.
- Add the GitHub runner's access (leave the IP allowlist empty or use `0.0.0.0/0`; runner IPs change).

In Studio, enable *Game Settings > Security > Enable Studio Access to API Services* to test the live catalog;
without it the game uses `AddonCatalogFallback.lua`.

## Local commands

    python tools/stk2rbx/addon_sync.py --check --dry-run            # counts only
    python tools/stk2rbx/addon_sync.py --check --stage --dry-run    # staging report
    python tools/stk2rbx/addon_sync.py --publish --dry-run          # convert allowlisted add-ons, no uploads

## Full catalog and the audit

`online_assets.xml` is served cut off by upstream itself (413,696 bytes, about 526 of roughly 1,870 entries, with a
matching `Content-Length`): HTTP/1.1, gzip, a cache-busting query and retries all return the same bytes. `addon_sync`
therefore falls back to the same server's complete export, `dl/xml/assets.xml` (every revision, with community
ratings), rewrites its legacy `http://addons` download hosts to the live one, and commits that as
`assets/online_assets_snapshot.xml`. The export can lag the primary feed by up to a day.

`tools/stk2rbx/addon_audit.py` sorts every approved, current add-on that is not yet allowlisted into Ready, Needs
review and Blocked and writes `docs/addon-audit-report.md` (human) and `build/addon_audit.json` (machine, with the
allowlist entries it would propose). It never edits `assets/addons_allowlist.json`. Ready means the automated gates
passed (open license, no IP/ToS keyword, clean dry-run conversion, laps count); a person still looks at every texture
before adding an id with `tos_verified: true`.

    python -I tools/stk2rbx/addon_audit.py                  # audit (downloads archives, ~2 h for the full catalog)
    python -I tools/stk2rbx/addon_audit.py --report-only    # rebuild the report from build/addon_audit/cache

Publish in waves: add at most one wave of approved ids to the allowlist, then run *Add-on publish* from the Actions tab.
`max_batch` (default 8, 240-minute job timeout) caps how many publish per run; a push that adds more than 8 ids publishes the first 8 and the
rest follow on the next run.

## Rules that hold everywhere

- No URL, e-mail address or donation text may appear in a Model, the catalog, the Lua fallback, CREDITS or any UI.
  `addon_sync.py` blanks such strings and `AddonCatalog.lua` does it again at runtime.
- Add-on music maps to an already-uploaded verified STK track; add-ons never consume audio upload quota.
- A Model never contains a Script or ModuleScript; `AddonLoader` also strips any it finds.

## Known gaps (see docs/divergences.md)

- Add-on karts (`.spm`) are converted and hydrated at runtime; a kart whose meshes fail to load shows the stock Tux.
  Legacy `.b3d` add-on karts have no converter and are not allowlisted.
- Track visuals are uploaded as one glb Model per submesh and swapped in at load time. Alpha materials use a
  serialized `SurfaceAppearance`, flat banners UV-scroll through `SurfaceGui`, and animated objects and zippers work
  as on built-in tracks (docs/divergences.md, 2026-12-10). Texture scrolling on solid objects and published-server
  feel still need a human check.

## Currently allowlisted

**217 allowlisted add-ons** across Waves 1–16 (**75 racing tracks, 25 battle arenas, 26 soccer fields, and 91 karts**); see `assets/addons_allowlist.json`, `assets/addons_ledger.json`, `assets/addons_catalog.json`, and `src/shared/addons/AddonCatalogFallback.lua`.

Add-on karts support shared base-STK / CC0 texture reuse (`load_base_texture_ids`), multi-texture wheel splitting, `<speed-weighted-objects>` scale/rotation transforms, multi-armature `joints_used` skinning, NUL-trimmed `.spm` texture names, and flat/vertex-color hydration (`AddonAppearance.applyKart`).

Rejected in review: `among-us`, `car-park`, `casino-city` (blocklist), `linux-mint-soccer` (logo modelled into the field) and `alternative-tux` (legacy `.b3d`; converts since Wave 14 and is allowlisted in Wave 15). Wave 10: `golem-bight` is blocklisted (its track mesh carries realistic bare muscular anatomical figures from Sketchfab models, which Roblox moderation would not accept); `months` is held for four Free Art License tree textures. Wave 11: the rest of the pool was rejected for STK logos or text on used textures (`cz45-tricycle`, `cz45-city-drifter`, `chyby`, `timtux`, `papillon_1`, `autumn-road-2`, `race-the-halls`, `circuit-board`), a game emblem (`volcano-remake`), real-world branding (`linux-van`, `guinovan`, `vmax`, `gopher-kart`), a tobacco pipe (`sherlock-tux`), or unclear licenses (`mountain-soccer--updated-`, `ample-anthill`, `llsp02`); `nasty-void`, `color-road` and `color-dream` are held for skies made from Pexels photos. `ottomobile` and `domino` ship without wheel meshes and `cz45-loaf-bread` with empty (0.05 stud) ones; the kart presentation, rear-view mirror and VR rig only walk the wheel parts that exist, so none needs an id list. Wave 12: `shifting-sands--timewarp-` and `supertournament-field` are allowlisted with a neutral CC0 texture written over their logo flag (`stkflag_stkVertical_a.png`) and `Logo.jpg` banner during conversion (`ADDON_TEXTURE_REPLACEMENTS`; the upstream zips are never edited). `dune_buggy` is held because "STK 10" is modelled as 3D letters on the hood, so a clean icon would not make the kart clean; `ancestral-nolok_1` is held for the grawlix speech bubble in `AAARH.png`; `rainy-swamp` is held because its sky and ground textures come from `scary-swamp-x`, whose license only covers music. Ten more ids are blocklisted: `mozilla--2023-` (trademark), `licar` (promo for a third-party game), `cyberkart_3` (real marque), `alunya-the-cat` (unmodified eMule kart, unlicensed icon), `bublle-racer` (Pidgin edit by CrystalTheEevee), and `quad-rider` plus the four Moria's Race drivers (`mike-fast-from-moria-s-race`, `moria-on-neonspeedster`, `fredy-funny-from-moria-s-race`, `sharon-from-moria-s-race`) for realistic human heads. The software-mascot karts (`old-konqi`, `old-pidgin`, `beastie`, `hexley`, `katie_1`, `ancestral-kiki` and the like) stay allowed but unlisted, as in Waves 9 and 11.

### Wave 13 (2026-12-21)
Allowlisted 15 (171 -> 186): tracks `on-the-beach-x`, `mesa-canyon`, `foggy-bridge`, `autumn-road-2`, `months`, `circuit-board`, `icy-racing-maze`, `color-road`, `nasty-void`, `supertux-raceway`; soccer field `babyfball`; karts `sara-the-racer`, `sara-the-wizard`, `timtux`, `astro-flat-earth`. Their logo-, caption- and Pexels-bearing textures are replaced during conversion (`ADDON_TEXTURE_REPLACEMENTS`, see docs/divergences.md) and five have a clean `icon_file`. Five ids are blocklisted: `ancestral-nolok_1` (grawlix bubble), `dune_buggy` (3D "STK 10" letters), `ninachu` (Pokemon-derived textures), `cz45-city-drifter` (real car and grawlix text) and `torx_1` ("TORX" is a registered hardware mark). `rainy-swamp` stays held. The software-mascot karts stay allowed but unlisted. Add-on kart ids always carry the `addon_` prefix, so `addon_sara_the_racer` / `addon_sara_the_wizard` cannot collide with the built-in `sara_the_racer` (Pepper) and `sara_the_wizard` (Sara).

### Wave 14 (2026-12-21)
Allowlisted 15 (186 -> 201): tracks `the-island`, `old-xr591`, `litspore-moor`, `classic-volcano`, `old-fort-magma_1`; arenas `champs-castle`, `the-plains`, `mall`; soccer fields `another-soccer-field`, `bizarre-darkness`; karts `blue-fire`, `amazing-panda`, `race-monster`, `gooey`, `argo2`. `the-island`'s sea sheet is replaced by self-authored CC0 water (no license grant), and `argo2` has a rendered `icon_file` (`python -m tools.stk2rbx.render_kart_icon`). Seven ids are blocklisted: `golfgti` (Volkswagen Golf replica), `penny_1` and `penya` (Volkswagen Beetle bodies), `old-mozilla`, `transmission`, `elephpant` and `minix` (software brands or their logos). `astroplane` (a paper plane printed with a national flag) is neither allowlisted nor blocklisted. The software-mascot karts stay allowed but unlisted.

`Add-on publish` takes at most 8 entries per run, so 17 queued entries need more than one run (`workflow_dispatch` for the rest). Check after publishing: `bizarre-darkness` (two cannons behind "TELEPORT" signs; 387 of its 767 navmesh triangles are slivers, so watch the bots), `old-fort-magma_1` (a 33 m drop skips about a quarter of the lap without crossing a check line; one white slab has no texture upstream), `litspore-moor` (187k triangles; its 9 zippers), and the four static-pose karts.

### Egg Hunt maps (2026-12-22)
13 published tracks have eggs placed by their author and carry `modes: ["egghunt"]`: `calm-luminous-lagoon`, `four-paths`, `hawkgale-motorway`, `icy-downhill`, `litspore-moor`, `marine-remains`, `mesa-canyon`, `on-the-beach-x`, `spell-lab`, `stormy-pier`, `supertux-raceway`, `tall-8`, `velstoo`. A new or updated track gets the mode by itself when it is published. An `easter_eggs.xml` without eggs (`the-island`, `classic-volcano`, `parkade` and others) does not count.

### Wave 15 (2026-12-22)
Allowlisted 15 (201 -> 216): tracks `old-around-the-lighthouse`, `the-old-mine`, `old-green-hill`, `old-blackhill-mansion`; arenas `parkade`, `lava-island_1`, `interplanetary-war` (Battle only: no `ctf` or `soccer` flag upstream); karts `alternative-tux`, `egg-car`, `bryan`, `gato-de-terno_1`, `plane`, `tarentula`, `dana`, `skirpy`. Four karts have a logo or lettering painted out (`ADDON_TEXTURE_REPLACEMENTS`), and `interplanetary-war` has a rendered `icon_file` because its own screenshot shows a race HUD. `furcorn` is blocklisted (a character from a commercial game).

Held: `dirty-stunts`, `shipyard-tower`, `rhomboor`, `dale-tunnel` (stock textures relabelled CC-BY); `circle-of-destiny`, `adventure-track`, `green-canyon`, `fast-valley`, `dry-sand` (stock textures with no grant found); `las-dunas-stadium` (STK logos on about ten textures); `magic-cross` (no license for the track itself); `the-lost-subsea`, `nostalgia`, `old-star-track` (see-through surfaces come out solid or missing); `old-shifting-sands` (one check line, 77 % cut). Two converter gaps hold a map each: painted vertex colours are dropped on textured meshes (`cz45-hillside`) and `materials.xml` `mask=` is ignored (`old-zen-garden-0-8-x`).

Check after publishing: possible shortcuts across open ground on `old-green-hill`, `old-around-the-lighthouse` and `old-blackhill-mansion`, the dark `the-old-mine`, and the bots on `lava-island_1` and `interplanetary-war` (no upstream navmesh).

## Material gaps (2026-12-22): which live maps would change

The converter now keeps vertex colours on textured meshes, merges `mask=` images and honours the old `alpha="Y"` flags
(`docs/divergences.md` "Add-on material gaps"). Published bundles keep their old look until they are republished. All 125
live maps were converted with the old and the new code and compared. The first seven maps were republished on 2026-12-23
(owner's decision); the others were left as they are.

| Add-on | What changes |
|---|---|
| `old-around-the-lighthouse`, `stormy-pier` | Red-striped lighthouse and brown piers instead of white ones |
| `on-the-beach-x` | Teal sea bed instead of beige rock |
| `the-island` | Palm leaves cut out instead of solid cards (the only live map with `mask=`) |
| `months` | Red and white tyre walls |
| `marine-remains` | The boat gets its wood colour |
| `kart-corner` | Goals in their team colours |
| `foggy-bridge`, `shifting-sands--timewarp-`, `metal-island-2` | The author's shading on cliffs, temples and sea |
| `cave-x--redesign-`, `rv-cardboard-castle`, `shrooms-mine` | Visibly darker shading, as in STK; a matter of taste |

`sand-playground` would gain a black patch around the buried car (painted by its author). `knock-knock-phantom` changes
slightly. The other maps change by less than can be seen, or not at all. No live map uses the old `alpha="Y"` flags.

Add-on karts do not go through this code. `default-cube-v2` and `icy` name a `mask=` texture the kart converter ignores.

## Kart preview animation (2026-12-22): which add-on karts would change

The 21 were republished on 2026-12-23 (owner's decision), in three runs (8 + 8 + 5). All 21 published models were loaded in
Studio afterwards: each holds moving keyframes inside its selection range, and `xochita` was watched on the kart screen.

- **Got their own selection clip (21):** `astronaut`, `biker-cowboy`, `black-shadow`, `bob-the-pig`, `carrot`, `default-cube-v2`, `gato-de-terno_1`, `icy`, `kate`, `katie`, `kiki-cyber-squirrel`, `liz`, `mechatux`, `negative-xue`, `pingmy`, `racehicle`, `sepia`, `turbobox`, `tux_1`, `xenia`, `xochita`. Before, they played their winning loop.
- **Need `.b3d` skeleton support in the converter first, then a republish (9):** `alternative-tux`, `amazing-panda`, `blue-fire`, `bryan`, `dana`, `gooey`, `race-monster`, `skirpy`, `tarentula`. They are static in races too.
- The other 61 gain nothing from a republish.

### Mandatory picture review (every wave, no exceptions)
Nothing enters `assets/addons_allowlist.json`, and `tos_verified` may not be set, before a person or Claude has looked at **every picture the add-on uploads**: mesh textures, sky, particles, menu icon and screenshot. Checking for text and logos is not enough.

1. **List what is uploaded.** Convert offline and take `ConversionResult.textures` plus the icon. Do not go by file name: `Corps.png` is French for "body". Names such as `corps`, `body`, `skin`, `nude`, `breast`, `torso`, `flesh`, `textile`, `cloth` are looked at first, and the rest still follows.
2. **Look at each one at its own size**, not only on a contact sheet. At 240 px the ogre sheets of `on-an-iceberg` passed as harmless.
3. **Judge the flat picture.** Moderation sees the UV sheet alone, without the model. Reject or replace: bare breasts, nipples, buttocks, genitals; underwear, lingerie or swimwear; flesh-toned body unwraps that read as nude; organs, ribs, wounds, blood; masked or starred words; drugs, alcohol, real people and characters of other brands; user names.
4. **Find the figures.** Render every character, spectator, creature and statue in the archive from the front and the back: separate meshes, `stklib_*` library props, and figures modelled into the track mesh.
5. **Anything doubtful waits for the owner** with its picture. A replacement goes through `ADDON_TEXTURE_REPLACEMENTS`, and the raw file's sha256 goes into `TOS_BLOCKED_SHA256S`.
6. **Write it down:** the wave's section names the date, how many pictures were viewed and what was held.

### Wave 16 (2026-12-23)
Allowlisted 1 (216 -> 217), owner's decision: track `cz45-hillside`. **Quarantined, candidate for the blocklist: `on-an-iceberg`**, whose ogre has skin sheets with a bare chest (`Corps.png`) and bare buttocks (`Jambes.png`); not allowed on Roblox. It needs the ogre removed or repainted before it can be considered again. Pictures replaced (the iceberg's are ready but unused): the code strip and the "COOL POP" advert on the hillside sign sheet, both logos on the iceberg's start banner, and its moon (`ADDON_TEXTURE_REPLACEMENTS`). Both menu pictures were taken in Studio from the converted maps, because the authors' screenshots show the old advert and the old moon. Held: `old-zen-garden-0-8-x` (13 textures without a grant, a shortcut worth about 30 % of a lap).

Driven in Studio before publishing, on the converted collision: of five AI karts each, three finished two laps of `cz45-hillside` and four finished two laps of `on-an-iceberg`, the others were still on their second when the recording ended; every full lap counted and no kart was rescued, stuck or sent the wrong way. On `on-an-iceberg`, crossing the lap line without the checkpoints counted nothing.

### Live maps that would gain from the film rule (2026-12-23, not republished, waiting for the owner)
Until 2026-12-23 a blended texture that is never at least half opaque was not drawn at all (see docs/divergences.md, "Add-on Wave 16"). A republish would bring back:

| Map | What is missing today |
|---|---|
| `tall-8`, `battle-at-the-tall-8`, `beyond-the-lighthouse` | Waterfall and water |
| `rocky-splash-effect` | Waterfall |
| `old-egypt`, `shifting-sands--timewarp-` | Oasis water |
| `valley`, `old-blackhill-mansion` | Water; the mansion also its swamp surface and clouds |
| `spell-lab`, `mall`, `air-hockey`, `vivid-vacuum` | Glass |
| `the-valley-of-liquorice` | A blue force field |
| `old-fort-magma_1`, `stormy-pier`, `old-around-the-lighthouse` | Light beams and glows |

These are drawn today, but solid instead of see-through: `battle-island--redesign-`, `hairpin-hills`, `knock-knock-phantom`, `bouncy-plungers`, `the-old-mine`, `marine-remains`, `whip-cliff`, `on-the-beach-x`. `negative-land` was not checked (its conversion takes too long for the scan). The glass of the karts `biker-cowboy` and `earthglider` goes through the kart exporter, which this rule does not touch.

## Wave 16 review (screened 2026-12-23)

| Add-on | License and credits | Printed text, logos | Laps and shortcuts | Needed before publishing |
|---|---|---|---|---|
| `cz45-hillside` | GPL-3.0 for every file, all by CannerZ45 (`License.txt`) | One sheet, `signs_tex.png`: made-up adverts. "TRACK REPLAY" carries a strip of Morse and binary code that nobody has decoded; "COOL POP" looks like a cola brand's bottle and label. No links, no STK logo | Checkpoints at 23, 58, 90 % of a 2.2 km lap. No drivable cut found; the cliffs reset | Paint over the code strip (`fill_rect`); decide on "COOL POP" |
| `on-an-iceberg` (withdrawn, see above) | Track GPL / CC-BY-SA by Rudy Phelippeau. Credit also Clint Bellanger (axe, CC-BY-SA 3.0), nubux (ogre, CC-BY 3.0), Lamoot (trout, CC-BY 3.0), Wayne Dennis (sign, CC-BY-SA 3.0), Mike Koenig (waterfall sound, CC-BY 3.0). Recoloured stock textures fall under the track's own grant. **`full_moon.png` is "based on" a picture from BZFlag and the file does not say under which license** | `baniere.png` (start banner) shows the SuperTuxKart logo twice. "CHECK" and arrows are fine | Checkpoints at 33 and 64 % of a 2.0 km lap. Snow slows karts to 15 %, so crossing the fields does not pay; one cut from 65 to 86 % saves about 7 % | Replace the two logos on the banner; self-authored moon |
| `old-zen-garden-0-8-x` | Jean-Manuel Clemencon (Samuncle) and the authors in `License.txt`. **13 textures it uses have no grant anywhere:** `bugslight`, `dynamic_clouds`, `lantern_light`, `paperlantern`, `rock_grey`, `sky_color`, `star-back`, `sun`, `sunset_color`, `tree_zen`, `water_light2`, `waterlily`, `waterparticles` | None found | Checkpoints at 42 and 86 % of a 0.7 km lap. **87 m over the grass skip the cave loop (about 30 % of the lap)** and still pass every checkpoint | CC0 stand-ins for the 13 textures (six exist for the built-in Zen Garden); one more checkpoint in the cave |

All three convert cleanly offline. Cuts were searched with straight lines over the
converted collision, with slow and reset surfaces counted; curved routes and jumps were not tried.
