--!strict
-- tests/Addons.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Add-on streaming core: live catalog over fallback, per-player library, loader hydration + LRU, registration.

local serde = require("@lune/serde")

local AddonCatalog = require("../src/shared/addons/AddonCatalog")
local AddonCatalogFallback = require("../src/shared/addons/AddonCatalogFallback")
local AddonHydrationReport = require("../src/shared/addons/AddonHydrationReport")
local AddonImage = require("../src/shared/addons/AddonImage")
local AddonKartPreview = require("../src/shared/addons/AddonKartPreview")
local AddonLibrary = require("../src/shared/addons/AddonLibrary")
local AddonLoader = require("../src/shared/addons/AddonLoader")
local AddonLru = require("../src/shared/addons/AddonLru")
local AddonMetadata = require("../src/shared/addons/AddonMetadata")
local AddonPaging = require("../src/shared/addons/AddonPaging")
local AddonRegistry = require("../src/shared/addons/AddonRegistry")
local AddonVisualPlan = require("../src/shared/addons/AddonVisualPlan")
local CatalogData = require("../src/shared/menu/CatalogData")
local KartSelectMath = require("../src/shared/menu/KartSelectMath")
local KartTuning = require("../src/shared/KartTuning")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local SkinIconResolver = require("../src/shared/menu/SkinIconResolver")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function entry(id: string, kind: string, assetId: string, revision: number?, name: string?): { [string]: any }
	return {
		id = id,
		type = kind,
		name = name or id,
		designer = "Tester",
		license = "CC-BY-SA 4.0",
		revision = revision or 1,
		modelAssetId = assetId,
		iconAssetId = "",
		description = "",
	}
end

local function catalogOf(...: { [string]: any }): any
	return { version = 1, updatedAt = "t", addons = { ... } }
end

-- ---- fake Instances ---------------------------------------------------------------------------------------------

type Fake = any

local function node(className: string, name: string, children: { Fake }?, value: string?): Fake
	local n: Fake = { ClassName = className, Name = name, Value = value, kids = children or {}, destroyed = false }
	function n.GetChildren(self: Fake)
		return self.kids
	end
	function n.FindFirstChild(self: Fake, childName: string)
		for _, k in self.kids do
			if k.Name == childName then
				return k
			end
		end
		return nil
	end
	function n.GetDescendants(self: Fake)
		local out = {}
		local function walk(x: Fake)
			for _, k in x.kids do
				table.insert(out, k)
				walk(k)
			end
		end
		walk(self)
		return out
	end
	function n.Destroy(self: Fake)
		self.destroyed = true
		local function mark(x: Fake)
			for _, k in x.kids do
				k.destroyed = true
				mark(k)
			end
		end
		mark(self)
	end
	return n
end

local function strChunks(prefix: string, text: string, size: number): { Fake }
	local out = {}
	local i = 1
	local n = 1
	while i <= #text do
		table.insert(
			out,
			node("StringValue", string.format("%s_%04d", prefix, n), nil, string.sub(text, i, i + size - 1))
		)
		i += size
		n += 1
	end
	return out
end

local function trackModel(trackId: string, withScript: boolean?): Fake
	local meta = {
		schema = 1,
		kind = "track",
		trackData = { trackId = trackId, name = "Fake", defaultLaps = 2 },
	}
	local col =
		serde.encode("json", { { material = "m", materialStem = "m", center = { 0, 0, 0 }, verts = {}, tris = {} } })
	local kids = {
		node("Folder", "Metadata", strChunks("Part", serde.encode("json", meta), 17)), -- tiny chunks: join order matters
		node("Folder", "Collision", { node("StringValue", "Chunk_0001", nil, col) }),
	}
	if withScript then
		table.insert(kids, node("Script", "Evil", nil))
		table.insert(kids, node("Folder", "Nested", { node("ModuleScript", "AlsoEvil", nil) }))
	end
	return node("Model", trackId, kids)
end

local function kartModel(): Fake
	local meta = { schema = 1, kind = "kart", kartData = { kartId = "x", kartType = "heavy" } }
	return node("Model", "kart", { node("Folder", "Metadata", strChunks("Part", serde.encode("json", meta), 40)) })
end

local function makeLoader(cat: any, loads: { number }, models: { [number]: Fake }, evicted: { string }): any
	local holder = AddonCatalog.newHolder(cat)
	return AddonLoader.new({
		getCatalog = function()
			return holder.merged
		end,
		loadAsset = function(id: number): any
			table.insert(loads, id)
			local m = models[id]
			if m == nil then
				error("no such asset")
			end
			return m
		end,
		jsonDecode = function(s: string): any
			return serde.decode("json", s)
		end,
		isScript = function(inst: any): boolean
			return inst.ClassName == "Script" or inst.ClassName == "ModuleScript" or inst.ClassName == "LocalScript"
		end,
		trackCapacity = 2,
		kartCapacity = 3,
		onEvict = function(loaded)
			table.insert(evicted, loaded.entry.id)
		end,
	} :: any)
end

return {
	{
		name = "live DataStore catalog overrides the bundled fallback without a republish",
		fn = function()
			local fallback = catalogOf(entry("addon_a", "track", "111", 1, "Old A"), entry("addon_b", "kart", "222"))
			local holder = AddonCatalog.newHolder(fallback)
			assertEqual(#holder.merged.addons, 2, "fallback loaded")
			local ok = AddonCatalog.refresh(holder, function()
				return true,
					catalogOf(
						entry("addon_a", "track", "999", 2, "New A"),
						entry("addon_c", "arena", "333"),
						{ id = "addon_b", type = "kart", removed = true }
					)
			end)
			assertTrue(ok and holder.lastRefreshOk, "refresh ok")
			local a = AddonCatalog.find(holder.merged, "addon_a")
			assertTrue(
				a ~= nil and a.modelAssetId == "999" and a.revision == 2 and a.name == "New A",
				"live wins by id"
			)
			assertTrue(AddonCatalog.find(holder.merged, "addon_b") == nil, "removed entry retracted")
			assertTrue(AddonCatalog.find(holder.merged, "addon_c") ~= nil, "live-only entry added")
			-- A later failed read keeps the last good live copy.
			local ok2 = AddonCatalog.refresh(holder, function()
				return false, nil
			end)
			assertTrue(not ok2 and not holder.lastRefreshOk, "failed read reported")
			assertEqual((AddonCatalog.find(holder.merged, "addon_a") :: any).modelAssetId, "999", "last good copy kept")
			-- An empty (unpublished) store leaves the fallback standing.
			local empty = AddonCatalog.newHolder(fallback)
			assertTrue(
				AddonCatalog.refresh(empty, function()
					return true, nil
				end),
				"empty store ok"
			)
			assertEqual(#empty.merged.addons, 2, "fallback stands")
		end,
	},
	{
		name = "catalog normalisation drops URLs and malformed entries",
		fn = function()
			local cat = AddonCatalog.normalize(
				catalogOf(
					entry("addon_ok", "track", "123"),
					entry("bad id!", "track", "123"),
					entry("addon_nonnumeric", "track", "12x"),
					entry("addon_badtype", "boat", "123"),
					{
						id = "addon_url",
						type = "track",
						modelAssetId = "55",
						name = "Visit www.example.com",
						designer = "a@b.c",
						license = "https://x",
						description = "see example.org",
					}
				)
			)
			assertTrue(cat ~= nil, "normalised")
			assertEqual(#(cat :: any).addons, 2, "only valid entries remain")
			local u = AddonCatalog.find(cat :: any, "addon_url") :: any
			assertEqual(u.name, "addon_url", "URL-ish name falls back to the id")
			assertEqual(u.designer, "", "email dropped")
			assertEqual(u.license, "", "url license dropped")
			assertEqual(u.description, "", "url description dropped")
		end,
	},
	{
		name = "catalog filter honours tabs, search and the installed set",
		fn = function()
			local cat = AddonCatalog.normalize(
				catalogOf(
					entry("addon_t1", "track", "1", 1, "Sand Dunes"),
					entry("addon_t2", "track", "2", 1, "Ice"),
					entry("addon_k1", "kart", "3", 1, "Zoom"),
					entry("addon_s1", "soccer", "4", 1, "Pitch"),
					entry("addon_a1", "arena", "5", 1, "Pit")
				)
			) :: any
			assertEqual(#AddonCatalog.filter(cat, "Tracks", "", {}), 2, "tracks tab")
			assertEqual(#AddonCatalog.filter(cat, "Tracks", "sand", {}), 1, "search")
			assertEqual(#AddonCatalog.filter(cat, "Karts", "", {}), 1, "karts tab")
			assertEqual(#AddonCatalog.filter(cat, "Soccer", "", {}), 1, "soccer tab")
			assertEqual(#AddonCatalog.filter(cat, "Arenas", "", {}), 1, "arenas tab")
			assertEqual(#AddonCatalog.filter(cat, "Installed", "", { addon_k1 = true }), 1, "installed tab")
		end,
	},
	{
		name = "per-player install/uninstall persists and untrusted ids are rejected",
		fn = function()
			local data: { [string]: any } = {}
			local store = {
				GetAsync = function(_self: any, key: string): any
					return data[key]
				end,
				SetAsync = function(_self: any, key: string, value: any): any
					data[key] = value
					return nil
				end,
			}
			local holder =
				AddonCatalog.newHolder(catalogOf(entry("addon_a", "track", "1"), entry("addon_b", "kart", "2")))
			local lib = AddonLibrary.new(function(): any
				return store
			end, function()
				return holder.merged
			end)
			local ok1 = AddonLibrary.setInstalled(lib, 42, "addon_a", true)
			assertTrue(ok1, "install trusted id")
			local ok2, why = AddonLibrary.setInstalled(lib, 42, "addon_evil", true)
			assertTrue(not ok2 and why == "unknown add-on", "id outside the catalog rejected")
			local ok3 = AddonLibrary.setInstalled(lib, 42, "../etc", true)
			assertTrue(not ok3, "malformed id rejected")
			assertTrue(not AddonLibrary.setInstalled(lib, 42, 12345 :: any, true), "non-string id rejected")
			assertEqual(#data["InstalledAddons_42"], 1, "persisted under InstalledAddons_<userId>")
			-- New session (new library object) reads the persisted list.
			local lib2 = AddonLibrary.new(function(): any
				return store
			end, function()
				return holder.merged
			end)
			assertTrue(AddonLibrary.load(lib2, 42)[1] == "addon_a", "persisted list reloaded")
			assertTrue(AddonLibrary.isInstalled(lib2, 42, "addon_a"), "installed flag")
			AddonLibrary.setInstalled(lib2, 42, "addon_b", true)
			AddonLibrary.setInstalled(lib2, 42, "addon_a", false)
			assertEqual(#data["InstalledAddons_42"], 1, "uninstall persisted")
			assertEqual(data["InstalledAddons_42"][1], "addon_b", "remaining entry")
			-- Other players are independent.
			assertEqual(#AddonLibrary.load(lib2, 7), 0, "separate library per user")
		end,
	},
	{
		name = "library falls back to the session when DataStores fail",
		fn = function()
			local holder = AddonCatalog.newHolder(catalogOf(entry("addon_a", "track", "1")))
			local failing = {
				GetAsync = function(): any
					error("API disabled")
				end,
				SetAsync = function(): any
					error("API disabled")
				end,
			}
			local lib = AddonLibrary.new(function(): any
				return failing
			end, function()
				return holder.merged
			end)
			assertTrue(AddonLibrary.setInstalled(lib, 5, "addon_a", true), "install still succeeds in-session")
			assertTrue(AddonLibrary.isInstalled(lib, 5, "addon_a"), "kept for the session")
			assertTrue(lib.persisted[5] == false, "flagged as not persisted")
			local noStore = AddonLibrary.new(function(): any
				return nil
			end, function()
				return holder.merged
			end)
			assertTrue(AddonLibrary.setInstalled(noStore, 5, "addon_a", true), "no store at all")
		end,
	},
	{
		name = "metadata chunks are rejoined in order and hydrated",
		fn = function()
			local h, err = AddonMetadata.hydrate(trackModel("addon_x"), function(s)
				return serde.decode("json", s)
			end)
			assertTrue(h ~= nil, "hydrated: " .. tostring(err))
			assertEqual((h :: any).trackData.trackId, "addon_x", "track id")
			assertEqual((h :: any).trackData.defaultLaps, 2, "laps")
			assertEqual(#(h :: any).collision, 1, "collision chunks parsed")
			local bad = AddonMetadata.hydrate(node("Model", "m", {}), function(s)
				return serde.decode("json", s)
			end)
			assertTrue(bad == nil, "missing Metadata rejected")
			local kh = AddonMetadata.hydrate(kartModel(), function(s)
				return serde.decode("json", s)
			end)
			assertEqual((kh :: any).kartData.kartType, "heavy", "kart data")
		end,
	},
	{
		name = "loader rejects untrusted ids, strips scripts and hydrates metadata",
		fn = function()
			local cat = catalogOf(entry("addon_t", "track", "100"))
			local loads: { number } = {}
			local models = { [100] = trackModel("addon_t", true) }
			local loader = makeLoader(cat, loads, models, {})
			local none, why = AddonLoader.request(loader, "addon_unknown", nil)
			assertTrue(none == nil and why == "untrusted add-on", "unknown id")
			local spoof = AddonLoader.request(loader, "addon_t", "99999")
			assertTrue(spoof == nil, "client-claimed asset id that differs from the catalog is refused")
			assertEqual(#loads, 0, "nothing loaded for untrusted requests")
			local loaded, err = AddonLoader.request(loader, "addon_t", "100")
			assertTrue(loaded ~= nil, "trusted load: " .. tostring(err))
			assertEqual(loads[1], 100, "loaded the catalog's asset id")
			assertEqual((loaded :: any).strippedScripts, 2, "both scripts stripped")
			assertTrue(models[100]:FindFirstChild("Evil").destroyed, "Script destroyed")
			assertEqual((loaded :: any).hydrated.trackData.trackId, "addon_t", "hydrated")
			AddonLoader.request(loader, "addon_t", nil)
			assertEqual(#loads, 1, "second request served from cache")
		end,
	},
	{
		name = "loader LRU evicts the least recently used template first (6/16 caps scaled to 2/3 in test)",
		fn = function()
			local cat = catalogOf(
				entry("addon_t1", "track", "1"),
				entry("addon_t2", "track", "2"),
				entry("addon_t3", "track", "3"),
				entry("addon_k1", "kart", "11"),
				entry("addon_k2", "kart", "12"),
				entry("addon_k3", "kart", "13"),
				entry("addon_k4", "kart", "14")
			)
			local models: { [number]: Fake } = {
				[1] = trackModel("addon_t1"),
				[2] = trackModel("addon_t2"),
				[3] = trackModel("addon_t3"),
				[11] = kartModel(),
				[12] = kartModel(),
				[13] = kartModel(),
				[14] = kartModel(),
			}
			local evicted: { string } = {}
			local loader = makeLoader(cat, {}, models, evicted)
			AddonLoader.request(loader, "addon_t1", nil)
			AddonLoader.request(loader, "addon_t2", nil)
			AddonLoader.request(loader, "addon_t1", nil) -- t1 is now most recent
			AddonLoader.request(loader, "addon_t3", nil)
			assertEqual(evicted[1], "addon_t2", "t2 was least recently used")
			assertTrue(models[2].destroyed, "evicted Model destroyed")
			assertTrue(AddonLoader.get(loader, "addon_t2") == nil, "evicted from cache")
			-- Karts have their own pool.
			for _, id in { "addon_k1", "addon_k2", "addon_k3", "addon_k4" } do
				AddonLoader.request(loader, id, nil)
			end
			assertEqual(evicted[2], "addon_k1", "oldest kart evicted")
			assertEqual(#evicted, 2, "track pool untouched by kart loads")
			-- Pinned (running race) templates survive pressure.
			AddonLoader.pin(loader, "addon_t1", true)
			models[2] = trackModel("addon_t2")
			AddonLoader.request(loader, "addon_t2", nil)
			AddonLoader.request(loader, "addon_t3", nil)
			assertTrue(AddonLoader.get(loader, "addon_t1") ~= nil, "pinned track kept")
		end,
	},
	{
		name = "loader reports load and metadata failures without caching them",
		fn = function()
			local cat = catalogOf(entry("addon_t", "track", "100"), entry("addon_m", "kart", "200"))
			local models: { [number]: Fake } = { [200] = trackModel("addon_wrongkind") }
			local loader = makeLoader(cat, {}, models, {})
			local a, errA = AddonLoader.request(loader, "addon_t", nil)
			assertTrue(a == nil and errA ~= nil, "asset that fails to load")
			local b, errB = AddonLoader.request(loader, "addon_m", nil)
			assertTrue(b == nil and errB == "metadata kind mismatch", "kind must match catalog type")
			assertTrue(AddonLoader.get(loader, "addon_m") == nil, "failure not cached")
			assertTrue(models[200].destroyed, "rejected Model destroyed")
		end,
	},
	{
		name = "LRU keeps order and never evicts pinned keys",
		fn = function()
			local lru = AddonLru.new(2)
			AddonLru.touch(lru, "a")
			AddonLru.touch(lru, "b")
			AddonLru.setPinned(lru, "a", true)
			local ev = AddonLru.touch(lru, "c")
			assertEqual(ev[1], "b", "pinned a skipped, b evicted")
			assertEqual(AddonLru.size(lru), 2, "size")
			AddonLru.remove(lru, "a")
			assertTrue(not AddonLru.has(lru, "a"), "removed")
		end,
	},
	{
		name = "registered add-ons pass the same session sanitising as built-in content",
		fn = function()
			local before = #CatalogData.tracks
			local data = {
				trackId = "addon_demo",
				name = "Demo",
				voidResetYMeters = -50,
				defaultLaps = 2,
				startTransforms = {
					{ slot = 0, pos = { x = 0, y = 0, z = 0 }, yawRad = 0 },
					{ slot = 1, pos = { x = 1, y = 0, z = 0 }, yawRad = 0 },
				},
				minimapBounds = { minX = 0, maxX = 1, minZ = 0, maxZ = 1, range = 1 },
				drivelineQuadCenters = { { x = 0, y = 0, z = 0 } },
				checkpoints = {},
				items = {},
			}
			assertTrue(
				not TrackRegistry.registerDynamic({ trackId = "sandtrack", name = "x" }),
				"malformed data rejected"
			)
			assertTrue(not TrackRegistry.registerDynamic({ trackId = "sandtrack" }), "no clobbering a built-in track")
			assertTrue(TrackRegistry.registerDynamic(data), "dynamic track registered")
			assertTrue(TrackRegistry.has("addon_demo"), "visible to TrackRegistry")
			local sandCfg = TrackRegistry.get("sandtrack")
			assertEqual(sandCfg.trackId, "sandtrack", "built-in untouched")
			local e = AddonCatalog.normalizeEntry(entry("addon_demo", "track", "7")) :: any
			AddonRegistry.registerTrack(e, 2)
			assertEqual(#CatalogData.tracks, before + 1, "listed once")
			AddonRegistry.registerTrack(e, 4)
			assertEqual(#CatalogData.tracks, before + 1, "re-register does not duplicate")
			local cfg = MenuFlow.sanitizeSessionConfig({ trackId = "addon_demo", raceType = "NORMAL_RACE" })
			assertEqual(cfg.trackId, "addon_demo", "server sanitiser keeps a registered add-on track")
			local k = AddonCatalog.normalizeEntry(entry("addon_kart", "kart", "8")) :: any
			AddonRegistry.registerKart(k, "medium")
			AddonRegistry.registerKart(k, "heavy") -- the server's real class replaces the menu placeholder
			assertEqual(KartTuning.getKartSpec("addon_kart").className, "heavy", "class updated for prediction parity")
			assertEqual(MenuFlow.sanitizeSessionConfig({ kartId = "addon_kart" }).kartId, "addon_kart", "kart accepted")
			local addonOnly = KartSelectMath.filterKarts(CatalogData.karts, "all", "", "addons")
			assertEqual(#addonOnly, 1, "Add-Ons filter lists only add-on karts")
			AddonRegistry.unregister("addon_demo")
			AddonRegistry.unregister("addon_kart")
			TrackRegistry.unregisterDynamic("addon_demo")
			assertEqual(#CatalogData.tracks, before, "unregistered")
			assertEqual(
				MenuFlow.sanitizeSessionConfig({ kartId = "addon_kart" }).kartId,
				"tux",
				"falls back after removal"
			)
			assertTrue(not TrackRegistry.has("addon_demo"), "dynamic track gone")
		end,
	},
	{
		name = "add-on kart hitbox from converter dims applies on both register paths and is clamped",
		fn = function()
			local k = AddonCatalog.normalizeEntry(entry("addon_dimkart", "kart", "11")) :: any
			local dims = AddonRegistry.dimsFromKartData({ dims = { width = 0.9, height = 0.7, length = 1.6 } })
			assertTrue(dims ~= nil, "valid dims parse")
			assertEqual((dims :: any).cogShiftY, 0.35, "cogShiftY is half the height")
			assertTrue(
				AddonRegistry.dimsFromKartData({ dims = { width = "x", height = 1, length = 1 } }) == nil,
				"junk"
			)
			assertTrue(AddonRegistry.dimsFromKartData({}) == nil, "absent dims keep the standard box")
			assertEqual(
				(AddonRegistry.dimsFromKartData({ dims = { width = 99, height = 0, length = 1 } }) :: any).width,
				3,
				"max clamp"
			)
			assertEqual(
				(AddonRegistry.dimsFromKartData({ dims = { width = 99, height = 0, length = 1 } }) :: any).height,
				0.3,
				"min clamp"
			)
			-- Client path: listed from the catalog with the standard box, then the runtime payload measures it.
			AddonRegistry.registerKart(k, "medium")
			assertEqual(
				KartTuning.getKartSpec("addon_dimkart").dims.length,
				KartTuning.karts.tux.dims.length,
				"standard box first"
			)
			AddonRegistry.registerKart(k, "medium", dims)
			assertEqual(KartTuning.getKartSpec("addon_dimkart").dims.length, 1.6, "measured length applied")
			assertEqual(KartTuning.getKartSpec("addon_dimkart").dims.width, 0.9, "measured width applied")
			AddonRegistry.unregister("addon_dimkart")
		end,
	},
	{
		name = "decal ids resolve to their image id once, image ids and junk pass through safely",
		fn = function()
			local loads = 0
			local destroyed = 0
			local resolver = AddonImage.new(function(assetId: number): any
				loads += 1
				if assetId == 111 then
					return { texture = "http://www.roblox.com/asset/?id=222" }
				elseif assetId == 333 then
					return { texture = nil } -- already an Image: no Decal inside
				end
				error("asset not loadable")
			end, function(wrapper: any): string?
				return wrapper.texture
			end, function(_wrapper: any)
				destroyed += 1
			end)
			assertEqual(AddonImage.resolve(resolver, "111"), "rbxassetid://222", "decal -> image")
			assertEqual(AddonImage.resolve(resolver, "111"), "rbxassetid://222", "cached")
			assertEqual(loads, 1, "one load per decal id")
			assertEqual(destroyed, 1, "wrapper destroyed")
			assertEqual(AddonImage.resolve(resolver, "333"), "rbxassetid://333", "image id kept")
			assertEqual(AddonImage.resolve(resolver, "999"), "rbxassetid://999", "load failure keeps the id")
			assertEqual(AddonImage.resolve(resolver, "abc"), "", "non-digit rejected")
			assertEqual(AddonImage.resolve(resolver, nil), "", "nil rejected")
			assertEqual(AddonImage.resolveDigits(resolver, "111"), "222", "digits form for iconAssetId")
			assertEqual(AddonImage.resolveDigits(resolver, ""), "", "no icon stays empty")
		end,
	},
	{
		name = "visual plan: Image id -> url + roughness, flat tint only without an id, prop scale, copied attributes",
		fn = function()
			local resolver = AddonImage.new(function(_id: number): any
				error("not loadable")
			end, function(_w: any): string?
				return nil
			end, function(_w: any) end)
			local textured = AddonVisualPlan.build({
				TextureImageId = "87680775094116",
				RoughnessImageId = "95967558727570",
				AlphaMode = 1,
				DoubleSided = true,
				PropScaleX = 3,
				PropScaleY = 3,
				PropScaleZ = 3,
			}, resolver)
			assertEqual(textured.imageUrl, "rbxassetid://87680775094116", "image id becomes the url")
			assertTrue(textured.wantsTexture, "textured visual wants a texture")
			assertEqual(textured.roughnessUrl, "rbxassetid://95967558727570", "matte roughness map")
			assertTrue(textured.alphaTransparency and textured.doubleSided, "alpha + double sided flags")
			assertTrue(textured.propScale ~= nil and (textured.propScale :: any).y == 3, "prop scale kept")
			local flat = AddonVisualPlan.build({ FlatR = 150, FlatG = 146, FlatB = 138 }, resolver)
			assertEqual(flat.imageUrl, "", "no id, no url")
			assertTrue(not flat.wantsTexture, "flat visual does not want a texture")
			assertEqual((flat.flat :: any).r, 150, "flat tint red")
			assertTrue(AddonVisualPlan.build({ TextureImageId = "abc" }, resolver).imageUrl == "", "junk id rejected")
			assertTrue(not AddonVisualPlan.isCopiedAttribute("TextureImageId"), "id plumbing not copied")
			assertTrue(AddonVisualPlan.isCopiedAttribute("ImportFlipY180"), "other attributes copied")
		end,
	},
	{
		name = "kart select preview shows Tux only while an add-on kart streams in, then swaps to the add-on model",
		fn = function()
			assertEqual(AddonKartPreview.initialShowId("addon_wilber", false), "tux", "placeholder while loading")
			assertEqual(AddonKartPreview.initialShowId("addon_wilber", true), "addon_wilber", "own model once hydrated")
			assertEqual(AddonKartPreview.initialShowId("gnu", false), "gnu", "stock karts never use the placeholder")
			local hydrated: { [string]: boolean } = {}
			local prepareCalls = 0
			local waited = 0.0
			local function deps(
				refusals: number,
				replicateAfter: number,
				current: (() -> boolean)?
			): AddonKartPreview.Deps
				return {
					isHydrated = function(id: string): boolean
						return hydrated[id] == true
					end,
					prepare = function(id: string): (boolean, string?)
						prepareCalls += 1
						if prepareCalls <= refusals then
							return false, "slow down"
						end
						hydrated[id] = replicateAfter <= 0
						return true, nil
					end,
					wait = function(seconds: number)
						waited += seconds
						if waited >= replicateAfter and replicateAfter > 0 then
							hydrated["addon_wilber"] = true
						end
					end,
					isCurrent = current or function()
						return true
					end,
				}
			end
			-- Server throttles the first request: the preview waits out the cooldown and retries.
			assertTrue(AddonKartPreview.hydrate(deps(1, 0, nil), "addon_wilber"), "hydrates after a throttled attempt")
			assertEqual(prepareCalls, 2, "one retry")
			assertTrue(waited >= AddonKartPreview.RETRY_SECONDS, "waited the server cooldown")
			-- Model replicates a moment after PrepareAddon returned.
			hydrated = {}
			prepareCalls, waited = 0, 0.0
			assertTrue(
				AddonKartPreview.hydrate(deps(0, 0.6, nil), "addon_wilber"),
				"polls until the template replicates"
			)
			-- A hard refusal (not installed) keeps Tux and does not spin.
			hydrated = {}
			prepareCalls = 0
			local refused = {
				isHydrated = function(_id: string): boolean
					return false
				end,
				prepare = function(_id: string): (boolean, string?)
					prepareCalls += 1
					return false, "not installed"
				end,
				wait = function(_seconds: number) end,
				isCurrent = function()
					return true
				end,
			}
			assertTrue(not AddonKartPreview.hydrate(refused, "addon_wilber"), "refusal keeps the placeholder")
			assertEqual(prepareCalls, 1, "no retry on a hard refusal")
			-- The player moved to another kart: stop asking.
			prepareCalls = 0
			assertTrue(not AddonKartPreview.hydrate(
				deps(0, 0, function()
					return false
				end),
				"addon_wilber"
			), "stale preview abandoned")
			assertEqual(prepareCalls, 0, "no request for a kart that is no longer highlighted")
			-- Already hydrated: no request at all.
			hydrated = { addon_wilber = true }
			assertTrue(AddonKartPreview.hydrate(deps(0, 0, nil), "addon_wilber"), "ready")
			assertEqual(prepareCalls, 0, "cached template needs no request")
		end,
	},
	{
		name = "HUD and kart-select portraits resolve an add-on kart's published iconAssetId",
		fn = function()
			local withIcon = AddonCatalog.normalizeEntry(entry("addon_iconkart", "kart", "21")) :: any
			withIcon.iconAssetId = "135114728085962"
			local noIcon = AddonCatalog.normalizeEntry(entry("addon_plainkart", "kart", "22")) :: any
			AddonRegistry.registerKart(withIcon, "medium")
			AddonRegistry.registerKart(noIcon, "medium")
			assertEqual(
				SkinIconResolver.getKartIcon("addon_iconkart", "Classic"),
				"rbxassetid://135114728085962",
				"portrait uses the add-on icon (registered after the resolver loaded)"
			)
			assertEqual(
				SkinIconResolver.getKartIcon("addon_iconkart", "Cartoon"),
				"rbxassetid://135114728085962",
				"same icon on the Cartoon skin"
			)
			assertEqual(
				SkinIconResolver.getKartIcon("addon_plainkart", "Classic"),
				SkinIconResolver.getKartIcon("tux", "Classic"),
				"an add-on without a thumbnail falls back to Tux"
			)
			assertEqual(
				SkinIconResolver.getKartIcon("tux", "Classic"),
				SkinIconResolver.getKartIcon(nil, "Classic"),
				"stock lookup unchanged"
			)
			AddonRegistry.unregister("addon_iconkart")
			AddonRegistry.unregister("addon_plainkart")
			assertEqual(
				SkinIconResolver.getKartIcon("addon_iconkart", "Classic"),
				SkinIconResolver.getKartIcon("tux", "Classic"),
				"unregistered add-on no longer has a portrait"
			)
		end,
	},
	{
		name = "converted map metadata (track and arena shapes) registers cleanly",
		fn = function()
			-- Key shape of the published altura-geohatia / advanced-course / battle-island Models: no
			-- `materials`, `trackObjects` or `cannons` entries.
			for _, id in { "addon_zz_track", "addon_zz_arena" } do
				local data = {
					defaultLaps = 3,
					startTransforms = {
						{ pos = { x = 0, y = 1, z = 0 }, yawRad = 0 },
						{ pos = { x = 0, y = 1, z = 4 }, yawRad = 0 },
					},
					trackId = "claimed_by_model",
					name = "Zz",
					minimapBounds = { minX = -1, maxX = 1, minZ = -1, maxZ = 1, range = 2 },
					cannons = {},
					items = {},
					drivelineQuadNormals = {},
					environment = {
						isDuringDay = true,
						skyBox = {
							top = "rbxassetid://1",
							bottom = "rbxassetid://2",
							left = "rbxassetid://3",
							right = "rbxassetid://4",
							front = "rbxassetid://5",
							back = "rbxassetid://6",
						},
					},
					drivelineQuadCenters = { { x = 0, y = 0, z = 0 } },
					checkpoints = {},
					drivelineBranches = {},
					voidResetYMeters = -20,
				}
				data.trackId = id -- AddonService.registerLoaded: the catalog id wins
				assertTrue(TrackRegistry.registerDynamic(data), "registerDynamic " .. id)
				assertTrue(TrackRegistry.has(id), "registered " .. id)
				assertEqual(TrackRegistry.get(id).trackId, id, "config " .. id)
				local env = TrackRegistry.get(id).environment :: any
				assertEqual(env.skyBox.top, "rbxassetid://1", "add-on sky box reaches the client environment " .. id)
				assertEqual(env.skyBox.back, "rbxassetid://6", "sky box back face " .. id)
				TrackRegistry.unregisterDynamic(id)
				assertTrue(not TrackRegistry.has(id), "unregistered " .. id)
			end
		end,
	},
	{
		name = "hydration report counts meshes, props, textures and prints the load line",
		fn = function()
			local r = AddonHydrationReport.new()
			AddonHydrationReport.record(r, "Submesh_00_ground", true, true, true, nil)
			AddonHydrationReport.record(r, "Submesh_01_wall", false, false, false, "no mesh")
			AddonHydrationReport.record(r, "Prop_001_tree_0", true, true, false, nil)
			AddonHydrationReport.record(r, "Aux_002_sign_0", true, false, false, "boom")
			assertEqual(r.visualsOk, 1, "visualsOk")
			assertEqual(r.visualsTotal, 2, "visualsTotal")
			assertEqual(r.propsOk, 2, "propsOk")
			assertEqual(r.propsTotal, 2, "propsTotal")
			assertEqual(r.texturesOk, 1, "texturesOk")
			assertEqual(r.texturesTotal, 2, "texturesTotal")
			assertEqual(r.firstErr, "no mesh", "first error wins")
			assertEqual(
				AddonHydrationReport.format("addon_x", 3, r, true),
				"[AddonService] loaded addon_x rev=3 visuals=1/2 props=2/2 textures=1/2 sky=yes firstErr=no mesh",
				"load line"
			)
			assertEqual(
				AddonHydrationReport.format("addon_y", 1, AddonHydrationReport.new(), false),
				"[AddonService] loaded addon_y rev=1 visuals=0/0 props=0/0 textures=0/0 sky=no firstErr=none",
				"empty load line"
			)
		end,
	},
	{
		name = "add-on browser pages slice the list and clamp the page number",
		fn = function()
			local list = {}
			for i = 1, 30 do
				list[i] = i
			end
			local function check(page: number, wantPage: number, first: number?, count: number, pages: number)
				local items, current, pageCount = AddonPaging.slice(list, page)
				assertEqual(current, wantPage, "page for " .. page)
				assertEqual(pageCount, pages, "page count for " .. page)
				assertEqual(#items, count, "items on " .. page)
				assertEqual(items[1], first, "first item on " .. page)
			end
			assertEqual(AddonPaging.PAGE_SIZE, 12, "page size")
			check(1, 1, 1, 12, 3)
			check(2, 2, 13, 12, 3)
			check(3, 3, 25, 6, 3) -- short last page
			check(0, 1, 1, 12, 3) -- Prev on the first page
			check(4, 3, 25, 6, 3) -- Next on the last page, or the list shrank under the current page

			list = {}
			check(5, 1, nil, 0, 1) -- empty tab or search

			for i = 1, 24 do
				list[i] = i
			end
			check(3, 2, 13, 12, 2) -- exact multiple has no empty trailing page

			local custom, current, pageCount = AddonPaging.slice(list, 2, 10)
			assertEqual(custom[#custom], 20, "custom page size")
			assertEqual(current, 2, "custom page")
			assertEqual(pageCount, 3, "custom page count")
		end,
	},
	{
		name = "add-on license labels never show a raw feed file path, in the fallback catalog or after normalizing",
		fn = function()
			local rawPaths = {
				"/addons/2/valley/license.json",
				"/addons/1/earthglider/license.json",
				"addons/2/x/license.json",
				"C:\\addons\\x\\license.txt",
				"license.json",
				"  /addons/3/y/License.txt",
			}
			for _, raw in rawPaths do
				assertTrue(AddonCatalog.isRawLicensePath(raw), "raw path detected: " .. raw)
				assertEqual(AddonCatalog.cleanLicense(raw), "", "raw path dropped: " .. raw)
			end
			for _, label in
				{
					"CC0",
					"GPL-3.0",
					"CC-BY-4.0",
					"CC0 + CC-BY-SA-3.0 + CC-BY-4.0 + CC-BY-3.0",
					"CC-BY-SA-4.0 + GPL-3.0",
				}
			do
				assertTrue(not AddonCatalog.isRawLicensePath(label), "label kept: " .. label)
				assertEqual(AddonCatalog.cleanLicense(label), label, "label unchanged: " .. label)
			end
			assertEqual(AddonCatalog.cleanLicense("https://example.org/license"), "", "URL dropped")
			assertEqual(AddonCatalog.cleanLicense(nil), "", "non-string dropped")
			local normalized = AddonCatalog.normalizeEntry(entry("addon_x", "track", "123", 1, "X"))
			assertTrue(normalized ~= nil, "entry normalizes")
			local raw = entry("addon_y", "kart", "456", 1, "Y")
			raw.license = "/addons/2/y/license.json"
			local cleaned = AddonCatalog.normalizeEntry(raw) :: any
			assertEqual(cleaned.license, "", "normalizeEntry drops a raw path")

			local count = 0
			for _, e in (AddonCatalogFallback :: any).addons do
				count += 1
				assertTrue(string.find(e.license, "/addons/", 1, true) == nil, "fallback license path: " .. e.id)
				assertTrue(not AddonCatalog.isRawLicensePath(e.license), "fallback license looks like a path: " .. e.id)
				assertTrue(e.license ~= "", "fallback license label present: " .. e.id)
			end
			assertTrue(count >= 143, "fallback holds every allowlisted add-on, got " .. count)
		end,
	},
}
