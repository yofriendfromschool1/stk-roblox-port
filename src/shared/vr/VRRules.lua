--!strict
-- src/shared/vr/VRRules.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_avatar.cpp:L244-L300 (VRAvatar::scan): a kart with a head or arms has
-- a driver whose own body follows the headset; only karts without one get procedural gloves. Pure.

local KartSkeletonMath = require("../kart/KartSkeletonMath")
local VRRig = require("./VRRig")

local VRRules = {}

export type RigClass = "driver" | "rigidDriver" | "characterless"

-- Rest positions of every joint in skeleton space (parent-relative bind poses accumulated down the chain).
function VRRules.restPositions(rows: VRRig.JointRows): { { number } }
	local quats = KartSkeletonMath.restWorldQuats(rows)
	local cache: { [number]: { number } } = {}
	local function resolve(i: number, depth: number): { number }
		local cached = cache[i]
		if cached ~= nil then
			return cached
		end
		local row = rows[i]
		local parent = row[2] :: number
		local result: { number }
		if parent == 0 or depth > 64 then
			result = { row[7] :: number, row[8] :: number, row[9] :: number }
		else
			local pp = resolve(parent, depth + 1)
			local rx, ry, rz =
				KartSkeletonMath.qrotate(quats[parent], row[7] :: number, row[8] :: number, row[9] :: number)
			result = { pp[1] + rx, pp[2] + ry, pp[3] + rz }
		end
		cache[i] = result
		return result
	end
	local out: { { number } } = {}
	for i = 1, #rows do
		out[i] = resolve(i, 0)
	end
	return out
end

function VRRules.analyze(rows: VRRig.JointRows): VRRig.Result
	return VRRig.analyze(rows, VRRules.restPositions(rows))
end

function VRRules.classify(result: VRRig.Result?, hasDriverGroup: boolean): RigClass
	if result ~= nil and (result.head ~= nil or result.arms[1] ~= nil or result.arms[2] ~= nil) then
		return "driver"
	end
	return if hasDriverGroup then "rigidDriver" else "characterless"
end

-- Who draws first-person gloves: only the local VR player, and only when the kart has no arms to drive. Other players
-- never see floating hands.
function VRRules.showLocalHands(result: VRRig.Result?, isLocalVrPlayer: boolean): boolean
	return isLocalVrPlayer and (result == nil or (result.arms[1] == nil and result.arms[2] == nil))
end

-- Whether the avatar pose is replicated for this kart: a character that can be posed.
function VRRules.replicatesPose(class: RigClass): boolean
	return class == "driver"
end

return VRRules
