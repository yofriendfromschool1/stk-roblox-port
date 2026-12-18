--!strict
-- src/shared/vr/VRRig.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_rig.hpp:L52-L414 (VR::Rig::analyze). Finds the head, the arm chains
-- and the steering wheel bone of a driver's skeleton from bone names, parents and rest positions.
--
-- STK drivers use very different rigs: "Arm1.R/Arm2.R/Arm3.R/Hand.R" (Tux), "Upper_Arm.L/Forearm.L/Hand.L/Index.L"
-- (Sara, Kiki), flat "DEF-ARM.L" skeletons (Beastie, Konqi), French "Bras-R.001" (Wilber, Nolok), "Paw.R" (Amanda),
-- wing chains (Adiumy, Pidgin), front legs (Xue), fins (Puffy) and mirrored left/right names (Suzanne). Every bone of
-- an arm belongs to its upper / lower / hand group, fingers included, so no part of a hand is left behind.

local VRRig = {}

-- Joint rows of the generated kart skeleton tables: { name, parent (0 = none), qx, qy, qz, qw, tx, ty, tz }.
export type JointRows = { { any } }

export type Finger = "thumb" | "index" | "middle" | "ring" | "little"

export type Arm = {
	upper: { number },
	lower: { number },
	hand: { number }, -- includes the finger bones
	shoulder: number, -- joint the arm swings about
	elbow: number?, -- nil: one segment arm
	wrist: number?, -- nil: the end of the arm is estimated
}

export type Result = {
	head: number?,
	headParts: { number }, -- head and everything on it
	arms: { [number]: Arm? }, -- [1] left, [2] right
	steer: number?,
}

-- Lower case without trailing ".001" / "_02" / "01" numbering.
function VRRig.baseName(name: string): string
	local n = string.lower(name)
	while true do
		local stem = string.match(n, "^(.-)%d+$")
		if stem == nil or stem == "" then
			return n
		end
		if string.match(stem, "[%._%-]$") ~= nil then
			stem = string.sub(stem, 1, -2)
		end
		if stem == "" then
			return n
		end
		n = stem
	end
end

local function has(s: string, t: string): boolean
	return string.find(s, t, 1, true) ~= nil
end

-- -1 left, 1 right, 0 unknown (by name only).
function VRRig.sideByName(name: string): number
	local n = VRRig.baseName(name)
	if has(n, "left") then
		return -1
	end
	if has(n, "right") then
		return 1
	end
	if #n < 2 then
		return 0
	end
	local last, prev = string.sub(n, -1), string.sub(n, -2, -2)
	if string.match(prev, "[%._%-%d]") == nil then
		return 0
	end
	return if last == "l" then -1 elseif last == "r" then 1 else 0
end

-- Alphabetic words of a name: "DEF-EYE.L" -> def, eye, l.
local function words(name: string): { string }
	local out: { string } = {}
	for w in string.gmatch(string.lower(name), "%a+") do
		table.insert(out, w)
	end
	return out
end

local EXCLUDED = { "kart", "armature", "handle", "steer", "volant", "hindleg", "lamp" }

-- Names that never belong to a driver's arm.
local function excluded(n: string): boolean
	for _, t in EXCLUDED do
		if has(n, t) then
			return true
		end
	end
	return table.find(words(n), "ik") ~= nil
end

function VRRig.fingerOf(name: string): Finger?
	local n = VRRig.baseName(name)
	if has(n, "thumb") or has(n, "pouce") then
		return "thumb"
	end
	if has(n, "index") then
		return "index"
	end
	if has(n, "little") or has(n, "pinky") then
		return "little"
	end
	if table.find(words(n), "ring") ~= nil then
		return "ring"
	end
	if has(n, "finger") then
		return "middle"
	end
	return nil
end

local function isHandName(n: string): boolean
	return has(n, "hand") or has(n, "wrist") or has(n, "paw")
end

local function isForearmName(s: string): boolean
	local n, full = VRRig.baseName(s), string.lower(s)
	return has(n, "forearm")
		or has(n, "fore_arm")
		or has(n, "lowerarm")
		or has(n, "lower_arm")
		or has(n, "frontleg.lower")
		or has(n, "elbow")
		or has(full, "bras-1")
		or has(full, "arm2")
		or has(full, "arm3")
end

local function isUpperArmName(s: string): boolean
	local n, full = VRRig.baseName(s), string.lower(s)
	if isForearmName(s) then
		return false
	end
	if has(n, "upperarm") or has(n, "upper_arm") or has(n, "frontleg.upper") or has(n, "bras") or has(full, "arm1") then
		return true
	end
	return table.find(words(n), "arm") ~= nil
end

local function isWingName(n: string): boolean
	return has(n, "wing") or has(n, "flipper") or has(n, "nageoire")
end

local function isHeadName(name: string): boolean
	local n = VRRig.baseName(name)
	if string.sub(n, 1, 4) == "def-" then
		n = string.sub(n, 5)
	end
	return (string.match(n, "([^%.]*)$")) == "head"
end

local HEAD_PART_WORDS: { [string]: boolean } = {}
for _, w in
	string.split(
		"eye eyes eyeball eyelid lid brow eyebrow eyebrows jaw mouth beak ear ears hair hairside hairback hat tongue nose teeth lip lips moustache mustache",
		" "
	)
do
	HEAD_PART_WORDS[w] = true
end

local UPPER, LOWER, HAND = 1, 2, 3

function VRRig.analyze(rows: JointRows, positions: { { number } }): Result
	local count = #rows
	local function nameOf(i: number): string
		return tostring(rows[i][1])
	end
	local function parentOf(i: number): number
		return rows[i][2] :: number
	end
	local function isAncestor(ancestor: number, j: number): boolean
		local p, guard = parentOf(j), 0
		while p > 0 and guard < 64 do
			if p == ancestor then
				return true
			end
			p, guard = parentOf(p), guard + 1
		end
		return false
	end
	local function depthOf(j: number): number
		local d, p = 0, parentOf(j)
		while p > 0 and d < 64 do
			d, p = d + 1, parentOf(p)
		end
		return d
	end

	local result: Result = { head = nil, headParts = {}, arms = {}, steer = nil }

	-- steering wheel
	for i = 1, count do
		local n = string.lower(nameOf(i))
		if has(n, "steer") or has(n, "volant") then
			result.steer = i
			break
		end
	end

	-- head
	for i = 1, count do
		if isHeadName(nameOf(i)) then
			result.head = i
			break
		end
	end
	local head = result.head
	if head ~= nil then
		local hasChildren = false
		local inHeadParts: { [number]: boolean } = {}
		for i = 1, count do
			if i == head or isAncestor(head, i) then
				table.insert(result.headParts, i)
				inHeadParts[i] = true
				hasChildren = hasChildren or i ~= head
			end
		end
		-- Flat skeletons (no children under head) and sibling face bones parented to the neck (e.g. Xue's ears):
		-- collect face/head accessories by name without touching kart props.
		local headParent = parentOf(head)
		for i = 1, count do
			if inHeadParts[i] then
				continue
			end
			local isSibling = headParent > 0 and parentOf(i) == headParent
			if hasChildren and not isSibling then
				continue
			end
			local n = string.lower(nameOf(i))
			if has(n, "kart") or has(n, "gd-") then
				continue
			end
			for _, w in words(n) do
				if HEAD_PART_WORDS[w] then
					table.insert(result.headParts, i)
					inHeadParts[i] = true
					break
				end
			end
		end
	end

	-- arm bones by name
	local seg: { number } = table.create(count, 0)
	local side: { number } = table.create(count, 0)
	for i = 1, count do
		local n = VRRig.baseName(nameOf(i))
		if excluded(n) then
			continue
		end
		local s = VRRig.sideByName(nameOf(i))
		if s == 0 then
			continue
		end
		if VRRig.fingerOf(nameOf(i)) ~= nil or isHandName(n) then
			seg[i] = HAND
		elseif isForearmName(nameOf(i)) then
			seg[i] = LOWER
		elseif isUpperArmName(nameOf(i)) then
			seg[i] = UPPER
		end
		if seg[i] ~= 0 then
			side[i] = s
		end
	end

	-- A numbered child of an upper arm with the same name is the forearm ("Bras-R" -> "Bras-R.001").
	for i = 1, count do
		local p = parentOf(i)
		if
			seg[i] == UPPER
			and p > 0
			and side[p] == side[i]
			and seg[p] == UPPER
			and VRRig.baseName(nameOf(p)) == VRRig.baseName(nameOf(i))
		then
			seg[i] = LOWER
		end
	end

	-- wings / fins (no arm bones at all on that side)
	local tip: { number } = { 0, 0 }
	for s = 1, 2 do
		local want = if s == 1 then -1 else 1
		if table.find(side, want) ~= nil then
			continue
		end
		for i = 1, count do
			local n = VRRig.baseName(nameOf(i))
			if
				not excluded(n)
				and isWingName(n)
				and VRRig.sideByName(nameOf(i)) == want
				and (tip[s] == 0 or depthOf(i) > depthOf(tip[s]))
			then
				tip[s] = i
			end
		end
	end
	for s = 1, 2 do
		if tip[s] == 0 then
			continue
		end
		local want = if s == 1 then -1 else 1
		-- chain from the tip towards the body: named wing bones, or generic bones that do not also carry the other wing
		local chain = { tip[s] }
		local p = parentOf(tip[s])
		while p > 0 and #chain < 3 do
			local n = VRRig.baseName(nameOf(p))
			local other = tip[3 - s]
			local shared = other > 0 and isAncestor(p, other)
			local generic = string.sub(n, 1, 4) == "bone"
			if shared or not (isWingName(n) or generic) then
				break
			end
			table.insert(chain, 1, p)
			p = parentOf(p)
		end
		for k, joint in chain do
			seg[joint] = if k == 1 then UPPER elseif k == 2 then LOWER else HAND
			side[joint] = want
		end
	end

	-- unnamed bones hanging off an arm bone (Suzanne's "Bone.005" hand below "LowerArm.L")
	for s = 1, 2 do
		local want = if s == 1 then -1 else 1
		local namedHand = false
		for i = 1, count do
			namedHand = namedHand or (side[i] == want and seg[i] == HAND and isHandName(VRRig.baseName(nameOf(i))))
		end
		for i = 1, count do
			if seg[i] ~= 0 or excluded(VRRig.baseName(nameOf(i))) then
				continue
			end
			local p, guard = parentOf(i), 0
			while p > 0 and guard < 64 do
				if side[p] == want and seg[p] ~= 0 then
					seg[i] = if seg[p] == LOWER and not namedHand then HAND else seg[p]
					side[i] = want
					break
				end
				p, guard = parentOf(p), guard + 1
			end
		end
	end

	-- assemble
	local function assemble(want: number): Arm?
		local groups: { { number } } = { {}, {}, {} }
		for i = 1, count do
			if side[i] == want and seg[i] ~= 0 then
				table.insert(groups[seg[i]], i)
			end
		end
		for _, group in groups do
			table.sort(group, function(a: number, b: number): boolean
				local da, db = depthOf(a), depthOf(b)
				if da ~= db then
					return da < db
				end
				return string.lower(nameOf(a)) < string.lower(nameOf(b))
			end)
		end
		local upper, lower, hand = groups[UPPER], groups[LOWER], groups[HAND]
		if #upper == 0 then
			upper, lower = lower, upper -- only a forearm: let it be the single segment
		end
		if #upper == 0 then
			return nil
		end
		local shoulder, elbow = upper[1], lower[1]
		-- Hierarchical rigs: exclude disconnected prop bones (e.g. Kiki's win/lose Hand.R.001) once real arm-chain
		-- hand bones exist under the shoulder/elbow. Flat skeletons have parent == 0 everywhere so none are dropped.
		local hasAttachedHand = false
		for _, i in hand do
			if isAncestor(shoulder, i) or (elbow ~= nil and isAncestor(elbow, i)) then
				hasAttachedHand = true
				break
			end
		end
		if hasAttachedHand then
			local attached: { number } = {}
			for _, i in hand do
				if isAncestor(shoulder, i) or (elbow ~= nil and isAncestor(elbow, i)) then
					table.insert(attached, i)
				end
			end
			hand = attached
		end
		local wrist: number? = nil
		-- the wrist is the bone called hand / paw descending from elbow (if hierarchical), else any hand / paw, else root
		if elbow ~= nil then
			for _, i in hand do
				if
					wrist == nil
					and isAncestor(elbow, i)
					and isHandName(VRRig.baseName(nameOf(i)))
					and VRRig.fingerOf(nameOf(i)) == nil
				then
					wrist = i
				end
			end
		end
		for _, i in hand do
			if wrist == nil and isHandName(VRRig.baseName(nameOf(i))) and VRRig.fingerOf(nameOf(i)) == nil then
				wrist = i
			end
		end
		for _, i in hand do
			if wrist == nil and VRRig.fingerOf(nameOf(i)) == nil then
				wrist = i
			end
		end
		return { upper = upper, lower = lower, hand = hand, shoulder = shoulder, elbow = elbow, wrist = wrist }
	end
	local left, right = assemble(-1), assemble(1)
	-- Trust the geometry over the names when they disagree (Suzanne).
	if left ~= nil and right ~= nil and positions[left.shoulder][1] > positions[right.shoulder][1] + 0.02 then
		left, right = right, left
	end
	result.arms[1] = left
	result.arms[2] = right
	return result
end

return VRRig
