--!strict
-- tests/NoPluginWrites.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- SurfaceAppearance map properties need Plugin capability: a runtime Script that writes them throws
-- "lacking capability Plugin" (Studio command-bar runs mask it). Fail if src/ ever assigns them.

local fs = require("@lune/fs")
local AddonVisualPlan = require("../src/shared/addons/AddonVisualPlan")

local PROPS = { "ColorMap", "NormalMap", "MetalnessMap", "RoughnessMap", "AlphaMode" }

local function scan(dir: string, hits: { string })
	for _, name in fs.readDir(dir) do
		local path = dir .. "/" .. name
		if fs.isDir(path) then
			scan(path, hits)
		elseif string.match(name, "%.luau?$") then
			local lineNo = 0
			for line in string.gmatch(fs.readFile(path) .. "\n", "([^\n]*)\n") do
				lineNo += 1
				if string.match(line, "^%s*%-%-") == nil then
					for _, prop in PROPS do
						if string.match(line, "%." .. prop .. "%s*=[^=]") then
							table.insert(hits, string.format("%s:%d: %s", path, lineNo, line))
						end
					end
				end
			end
		end
	end
end

return {
	{
		name = "src/ never writes Plugin-only SurfaceAppearance properties",
		fn = function()
			local hits: { string } = {}
			scan("src", hits)
			assert(#hits == 0, "Plugin-only writes:\n" .. table.concat(hits, "\n"))
		end,
	},
	{
		name = "AddonVisualPlan still yields an Image url for TextureID (the runtime-safe path)",
		fn = function()
			local resolver = {
				load = function()
					return nil
				end,
			} :: any
			local plan = AddonVisualPlan.build({ TextureImageId = "123", AlphaMode = 1 }, resolver)
			assert(plan.imageUrl == "rbxassetid://123", "image url")
			assert(plan.alphaTransparency, "alpha flag kept for the offline serializer")
		end,
	},
}
