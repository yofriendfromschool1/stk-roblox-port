--!nocheck
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Studio-side resolver for tools/stk2rbx/track_upload.py. Run through MCP `execute_luau`; the Python helper
-- prepends `local REQUEST_JSON = [==[ ... ]==]` with a list of {kind = "model" | "decal", assetId = "..."}.
-- Prints one line `RESOLVED_JSON:<json>` with, per request, meshId + meshSize (models) or imageId (decals).
local HttpService = game:GetService("HttpService")
local InsertService = game:GetService("InsertService")

local request = HttpService:JSONDecode(REQUEST_JSON)
local results = {}

local function imageIdFrom(url: string): string?
	local id = string.match(url, "id=(%d+)") or string.match(url, "rbxassetid://(%d+)")
	return id and ("rbxassetid://" .. id) or nil
end

for _, item in request do
	local ok, err = pcall(function()
		local container = InsertService:LoadAsset(tonumber(item.assetId))
		if item.kind == "model" then
			local part = container:FindFirstChildWhichIsA("MeshPart", true)
			assert(part, "no MeshPart in asset")
			table.insert(results, {
				assetId = item.assetId,
				meshId = part.MeshId,
				meshSize = { part.MeshSize.X, part.MeshSize.Y, part.MeshSize.Z },
			})
		else
			local decal = container:FindFirstChildWhichIsA("Decal", true)
			assert(decal, "no Decal in asset")
			local imageId = imageIdFrom(decal.Texture)
			assert(imageId, "unreadable Decal.Texture " .. decal.Texture)
			table.insert(results, { assetId = item.assetId, imageId = imageId })
		end
		container:Destroy()
	end)
	if not ok then
		table.insert(results, { assetId = item.assetId, error = tostring(err) })
	end
end

print("RESOLVED_JSON:" .. HttpService:JSONEncode(results))
