--!strict
-- tools/credits_ledger.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Reads the asset table of assets/CREDITS.md into the plain-text rows the in-game About screen
-- shows. Shared by tools/gen_credits_data.luau and tests/CreditsData.spec.luau.

export type Row = {
	asset: string,
	author: string,
	license: string,
	scope: string,
}

export type RawRow = {
	asset: string,
	upstream: string,
	author: string,
	license: string,
	scope: string,
}

local COLUMNS = 7

local CreditsLedger = {}

local function trim(text: string): string
	return string.match(text, "^%s*(.-)%s*$") :: string
end

-- A parenthesised segment that only points at a line of a licence or source file
local function isCitation(segment: string): boolean
	local lower = string.lower(segment)
	return string.find(lower, "licen[sc]e[s]?%.txt") ~= nil
		or string.find(lower, "stkskin%.xml") ~= nil
		or string.find(segment, "^%s*L%d+") ~= nil
		or string.find(segment, "%.%a+:L%d+") ~= nil
end

local function stripCitations(text: string): string
	return (
		string.gsub(text, "%b()", function(group: string): string
			local inner = stripCitations(string.sub(group, 2, -2))
			local kept = {}
			local depth = 0
			local start = 1
			local function take(last: number)
				local segment = trim(string.sub(inner, start, last))
				if segment ~= "" and not isCitation(segment) then
					table.insert(kept, segment)
				end
			end
			for index = 1, #inner do
				local char = string.sub(inner, index, index)
				if char == "(" then
					depth += 1
				elseif char == ")" then
					depth -= 1
				elseif depth == 0 and (char == "," or char == ";") then
					take(index - 1)
					start = index + 1
				end
			end
			take(#inner)
			return if #kept > 0 then "(" .. table.concat(kept, ", ") .. ")" else ""
		end)
	)
end

-- Markdown and citation noise out; names, licences and notes stay
function CreditsLedger.clean(text: string): string
	local spans: { string } = {}
	local out = string.gsub(text, "`([^`]*)`", function(code: string): string
		table.insert(spans, code)
		return "\1" .. tostring(#spans) .. "\1"
	end)
	out = string.gsub(out, "%*", "")
	out = string.gsub(out, "\1(%d+)\1", function(index: string): string
		return spans[tonumber(index) :: number]
	end)
	out = string.gsub(out, "%s*<[^<>]*>", "") -- contact addresses are not needed for attribution
	-- Strip off-site URLs and domain suffixes per Roblox Community Standards (no off-site links in UI)
	out = string.gsub(out, "https?://[^%s%),;]+", "")
	out = string.gsub(out, "www%.[^%s%),;]+", "")
	out = string.gsub(out, "([%w%-]+)%.[cC][oO][mM]%f[%s%p%z]", "%1")
	out = string.gsub(out, "([%w%-]+)%.[nN][eE][tT]%f[%s%p%z]", "%1")
	out = string.gsub(out, "([%w%-]+)%.[oO][rR][gG]%f[%s%p%z]", "%1")
	out = string.gsub(out, "([%w%-]+)%.[iI][oO]%f[%s%p%z]", "%1")
	out = string.gsub(out, "([%w%-]+)%.[gG][gG]%f[%s%p%z]", "%1")
	out = string.gsub(out, "([%w%-]+)%.[tT][vV]%f[%s%p%z]", "%1")
	out = stripCitations(out)
	out = string.gsub(out, ":L%d+%-L%d+", "")
	out = string.gsub(out, ":L%d+", "")
	out = string.gsub(out, "%s+", " ")
	out = string.gsub(out, ",%s*%)", ")")
	-- Close the gap a removed citation leaves before punctuation, but keep " .spm"
	out = string.gsub(out, " ([,;%.])%f[%s%z%)]", "%1")
	return trim(out)
end

-- Table rows below the header, still in Markdown. Errors on a row with the wrong column count.
function CreditsLedger.parseRaw(markdown: string): { RawRow }
	local rows: { RawRow } = {}
	local seenSeparator = false
	for line in string.gmatch(markdown, "[^\r\n]+") do
		if string.find(line, "^## Add%-ons") then
			break -- the generated add-on table (addon_sync.py) has its own, shorter columns
		end
		if string.sub(line, 1, 1) ~= "|" then
			continue
		end
		if string.find(line, "^|[%-:| ]+$") then
			seenSeparator = true
			continue
		end
		if not seenSeparator then
			continue
		end
		local cells = string.split(line, "|")
		assert(#cells == COLUMNS + 2, "CREDITS.md row does not have " .. COLUMNS .. " columns: " .. line)
		table.insert(rows, {
			asset = trim(cells[2]),
			upstream = trim(cells[3]),
			author = trim(cells[4]),
			license = trim(cells[6]),
			scope = trim(cells[7]),
		})
	end
	return rows
end

function CreditsLedger.parse(markdown: string): { Row }
	local rows: { Row } = {}
	for _, raw in CreditsLedger.parseRaw(markdown) do
		table.insert(rows, {
			asset = CreditsLedger.clean(raw.asset),
			author = CreditsLedger.clean(raw.author),
			license = CreditsLedger.clean(raw.license),
			scope = CreditsLedger.clean(raw.scope),
		})
	end
	return rows
end

return table.freeze(CreditsLedger)
