--!strict
-- src/shared/addons/AddonMetadata.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Reads the chunked `StringValue` JSON a zero-script add-on Model carries (tools/stk2rbx/addon_sync.py writes it).
-- Layout: Model/Metadata/Part_0001.. (one JSON document split in order) and Model/Collision/Chunk_0001..
-- (each one JSON array of collision chunks). Works on anything with GetChildren/Name/ClassName/Value, so
-- Lune tests can pass plain tables.

export type Node = {
	Name: string,
	ClassName: string,
	Value: any?,
	GetChildren: (Node) -> { Node },
	FindFirstChild: (Node, string) -> Node?,
}

export type Hydrated = {
	schema: number,
	kind: string, -- "track" | "kart"
	trackData: { [string]: any }?,
	kartData: { [string]: any }?,
	arenaData: { [string]: any }?, -- arena / soccer add-ons: goals, ball, navmesh (arena_emit_data format)
	eggs: { [string]: any }?, -- racing add-ons whose author placed Easter eggs: difficulty -> positions (EasterEggSets)
	collision: { any },
}

local AddonMetadata = {}

AddonMetadata.SCHEMA = 1
AddonMetadata.CHUNK_CHARS = 60000
AddonMetadata.MAX_TOTAL_CHARS = 8 * 1024 * 1024

local function stringChildren(folder: Node): { Node }
	local out: { Node } = {}
	for _, child in ipairs(folder:GetChildren()) do
		if child.ClassName == "StringValue" and type(child.Value) == "string" then
			table.insert(out, child)
		end
	end
	table.sort(out, function(a, b)
		return a.Name < b.Name
	end)
	return out
end

function AddonMetadata.joinChunks(folder: Node?): string?
	if folder == nil then
		return nil
	end
	local parts: { string } = {}
	local total = 0
	for _, child in ipairs(stringChildren(folder)) do
		local value = child.Value :: string
		total += #value
		if total > AddonMetadata.MAX_TOTAL_CHARS then
			return nil
		end
		table.insert(parts, value)
	end
	if #parts == 0 then
		return nil
	end
	return table.concat(parts)
end

-- `jsonDecode` is HttpService.JSONDecode in Studio and serde in Lune; it may throw.
function AddonMetadata.hydrate(model: Node, jsonDecode: (string) -> any): (Hydrated?, string?)
	local raw = AddonMetadata.joinChunks(model:FindFirstChild("Metadata"))
	if raw == nil then
		return nil, "missing Metadata"
	end
	local okMeta, meta = pcall(jsonDecode, raw)
	if not okMeta or type(meta) ~= "table" then
		return nil, "Metadata is not valid JSON"
	end
	if meta.schema ~= AddonMetadata.SCHEMA then
		return nil, "unsupported metadata schema"
	end
	local kind = meta.kind
	if kind ~= "track" and kind ~= "kart" then
		return nil, "unknown metadata kind"
	end
	local collision: { any } = {}
	local colFolder = model:FindFirstChild("Collision")
	if colFolder ~= nil then
		for _, child in ipairs(stringChildren(colFolder)) do
			local okCol, arr = pcall(jsonDecode, child.Value :: string)
			if not okCol or type(arr) ~= "table" then
				return nil, "Collision chunk " .. child.Name .. " is not valid JSON"
			end
			for _, chunk in ipairs(arr) do
				table.insert(collision, chunk)
			end
		end
	end
	if kind == "track" then
		local td = meta.trackData
		if type(td) ~= "table" or type(td.trackId) ~= "string" then
			return nil, "track metadata lacks trackData"
		end
		local arena = if type(meta.arenaData) == "table" then meta.arenaData else nil
		return {
			schema = meta.schema,
			kind = kind :: string,
			trackData = td,
			kartData = nil,
			arenaData = arena,
			eggs = if type(meta.eggs) == "table" then meta.eggs else nil,
			collision = collision,
		},
			nil
	end
	if type(meta.kartData) ~= "table" then
		return nil, "kart metadata lacks kartData"
	end
	return {
		schema = meta.schema,
		kind = kind :: string,
		trackData = nil,
		kartData = meta.kartData,
		arenaData = nil,
		eggs = nil,
		collision = collision,
	},
		nil
end

return AddonMetadata
