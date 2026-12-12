--!strict
-- tests/VfxAssets.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local fs = require("@lune/fs")
local serde = require("@lune/serde")
local KartGfxConfig = require("../src/shared/kart/KartGfxConfig")
local SlipstreamVfxMath = require("../src/shared/kart/SlipstreamVfxMath")
local VfxAssets = require("../src/shared/vfx/VfxAssets")

return {
	{
		name = "VFX texture ids match assets/vfx/roblox_assets.json in both directions",
		fn = function()
			local manifest = serde.decode("json", fs.readFile("assets/vfx/roblox_assets.json"))
			for name, id in manifest.textures do
				assert(VfxAssets.textures[name] == id, "manifest drift: " .. name)
			end
			for name, id in VfxAssets.textures do
				assert(manifest.textures[name] == id, "missing from manifest: " .. name)
			end
		end,
	},
	{
		name = "every effect texture resolves",
		fn = function()
			for name, kind in KartGfxConfig.kinds do
				-- Engine built-ins (rbxasset://) are used as-is and have no uploaded id.
				if string.sub(kind.texture, 1, 11) ~= "rbxasset://" then
					assert(VfxAssets.get(kind.texture) ~= "", name)
				end
			end
			local params = SlipstreamVfxMath.evaluate(nil)
			assert(VfxAssets.get(params.stream.texture) ~= "", "stream")
			assert(VfxAssets.get(params.bonus.texture) ~= "", "bonus")
			assert(VfxAssets.get("slipstream2_rot.png") ~= "", "ready")
			assert(VfxAssets.get("skidmarks_cc0.png") ~= "", "skid marks")
		end,
	},
}
