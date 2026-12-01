--!strict
-- src/shared/audio/MusicInformation.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/audio/music_information.cpp:L66-L123, src/audio/music_ogg.cpp:L276-L280 and
-- src/io/xml_node.cpp:L426-L435 (STK 1.5).
-- Reads a .music file's fields and turns its loop points into a playable region (pure Luau).

export type Fields = {
	title: string,
	composer: string,
	file: string,
	gain: number,
	fast: boolean,
	fastFilename: string,
	loopStart: number,
	loopEnd: number, -- <= 0 means the end of the file
	fastLoopStart: number,
	fastLoopEnd: number,
}

export type LoopRegion = {
	enabled: boolean, -- false when the whole file loops anyway
	loopStart: number,
	loopEnd: number,
}

local MusicInformation = {}

local ENTITIES: { [string]: string } = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

local function xmlDecode(raw: string): string
	return (
		string.gsub(raw, "&(#?x?%w+);", function(name: string): string
			local hex = string.match(name, "^#x(%x+)$")
			local code = if hex then tonumber(hex, 16) else tonumber(string.match(name, "^#(%d+)$") or "")
			if code then
				return utf8.char(code)
			end
			return ENTITIES[name] or "&" .. name .. ";"
		end)
	)
end

-- XMLNode::get(bool) (xml_node.cpp:L432-L433)
local function parseBool(value: string): boolean
	local first = string.sub(value, 1, 1)
	return first == "T"
		or first == "t"
		or first == "Y"
		or first == "y"
		or value == "#t"
		or value == "#T"
		or value == "1"
end

-- Returns nil when the text has no <music> element. Defaults follow the MusicInformation
-- constructor (music_information.cpp:L73-L88).
function MusicInformation.parse(xmlText: string): Fields?
	local body = string.match(xmlText, "<music%f[%s/>](.-)>")
	if not body then
		return nil
	end
	local attributes: { [string]: string } = {}
	-- selene: allow(manual_table_clone)
	for name, value in string.gmatch(body, '([%w%-]+)%s*=%s*"([^"]*)"') do
		attributes[name] = value or ""
	end
	local function number(name: string, default: number): number
		return tonumber(attributes[name] or "") or default
	end
	return {
		title = xmlDecode(attributes["title"] or ""),
		composer = xmlDecode(attributes["composer"] or ""),
		file = attributes["file"] or "",
		gain = number("gain", 1.0),
		fast = parseBool(attributes["fast"] or ""),
		fastFilename = attributes["fast-filename"] or "",
		loopStart = number("loop-start", 0.0),
		loopEnd = number("loop-end", -1.0),
		fastLoopStart = number("fast-loop-start", 0.0),
		fastLoopEnd = number("fast-loop-end", -1.0),
	}
end

-- The stream seeks back to loopStart on reaching loopEnd, or the end of the file when loopEnd is
-- not positive (music_ogg.cpp:L276-L280). Values outside the file are clamped to it.
function MusicInformation.resolveLoopRegion(loopStart: number, loopEnd: number, timeLength: number): LoopRegion
	if timeLength <= 0 then
		return { enabled = false, loopStart = 0.0, loopEnd = 0.0 }
	end
	local finish = if loopEnd <= 0 or loopEnd > timeLength then timeLength else loopEnd
	local start = math.max(0.0, loopStart)
	if start >= finish then
		start = 0.0
	end
	return { enabled = start > 0 or finish < timeLength, loopStart = start, loopEnd = finish }
end

return table.freeze(MusicInformation)
