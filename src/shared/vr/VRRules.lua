--!strict
-- src/shared/vr/VRRules.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). Which kart rigs the VR driver can pose, which joints it may move,
-- and who sees the VR hands. Pure, so the rules can be tested against every kart skeleton table.
--
-- Most kart skeletons are flat (every joint has parent 0: the exporter bakes each joint's animation in kart space), so
-- arms are found by joint name and rest position, never by hierarchy.

local KartSkeletonMath = require("../kart/KartSkeletonMath")

local VRRules = {}

export type RigClass = "ik" | "headOnly" | "rigidDriver" | "characterless"

export type Chain = { upper: number, lower: number, hand: number }

export type Fingers = { thumb: { number }, index: { number }, grip: { number } }

export type Rig = {
	class: RigClass,
	head: number?,
	neck: number?,
	torso: number?,
	chains: { Chain }, -- complete arm chains, one per hand
	shoulders: { number }, -- joints that follow the torso
	headFollowers: { number }, -- eyes, jaw, mouth ... that follow the head
	fingers: { [number]: Fingers }, -- by hand joint
}

-- Joint rows follow the generated skeleton tables: joints[i] = { name, parent (0 = none), qx, qy, qz, qw, tx, ty, tz }.
export type JointRows = { { any } }

local LOCKED_PATTERNS = {
	"hip",
	"pelvis",
	"thigh",
	"shin",
	"foot",
	"feet",
	"toe",
	"knee",
	"ankle",
	"leg",
	"tail",
	"kart",
	"steer",
	"wheel",
}

-- Joints the VR driver never moves: the pelvis and legs stay seated, and the kart / steering wheel are not the driver.
function VRRules.isLockedJoint(name: string): boolean
	local lower = string.lower(name)
	for _, pattern in LOCKED_PATTERNS do
		if string.find(lower, pattern, 1, true) ~= nil then
			return true
		end
	end
	return false
end

-- Lowercase alphanumeric tokens of a joint name: "DEF-FOREARM01.L" -> { "def", "forearm01", "l" }.
local function tokens(name: any): { string }
	local out: { string } = {}
	for token in string.gmatch(string.lower(tostring(name)), "%a+%d*") do
		table.insert(out, token)
	end
	return out
end

local function hasToken(list: { string }, wanted: string): boolean
	return table.find(list, wanted) ~= nil
end

local function hasIkToken(name: string): boolean
	return string.find(string.lower(name), "[%.%-_ ]ik%f[%W]") ~= nil
end

type ArmRole = "upper" | "lower" | "hand"

local function armRole(name: string): ArmRole?
	if hasIkToken(name) then
		return nil
	end
	local list = tokens(name)
	for i, token in list do
		local previous = list[i - 1]
		if string.match(token, "^hand%d*$") ~= nil then
			return "hand"
		elseif string.match(token, "^forearm%d*$") ~= nil or token == "lowerarm" or token == "arm2" then
			return "lower"
		elseif token == "arm" and (previous == "lower" or previous == "fore") then
			return "lower"
		elseif token == "upperarm" or token == "arm" or token == "arm1" then
			return "upper"
		end
	end
	return nil
end

local HEAD_FOLLOWER_TOKENS = {
	jaw = true,
	ear = true,
	ears = true,
	hair = true,
	beak = true,
	bill = true,
	hat = true,
	horn = true,
	nose = true,
	brow = true,
	tongue = true,
	antenna = true,
	crest = true,
	comb = true,
	teeth = true,
	tooth = true,
	cheek = true,
	chin = true,
}

local function isHeadFollowerName(name: string): boolean
	for _, token in tokens(name) do
		local alpha = string.match(token, "^%a+")
		if alpha ~= nil then
			if
				HEAD_FOLLOWER_TOKENS[alpha]
				or string.sub(alpha, 1, 3) == "eye"
				or string.sub(alpha, 1, 5) == "mouth"
				or string.sub(alpha, 1, 3) == "lip"
			then
				return true
			end
		end
	end
	return false
end

local function isHeadName(name: string): boolean
	local n = string.lower(name)
	return string.find(n, "head", 1, true) ~= nil
		and string.find(n, "gd-", 1, true) == nil
		and string.find(n, "light", 1, true) == nil
		and not hasIkToken(name)
end

-- Rest positions of every joint in skeleton space (parent-relative bind poses accumulated down the chain).
function VRRules.restPositions(rows: JointRows): { { number } }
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

local function dist(a: { number }, b: { number }): number
	local dx, dy, dz = a[1] - b[1], a[2] - b[2], a[3] - b[3]
	return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- Finds the head, torso, shoulders and the arm chains (upper arm, forearm, hand) of a skeleton.
function VRRules.analyze(rows: JointRows, hasDriverGroup: boolean): Rig
	local positions = VRRules.restPositions(rows)

	local head: number? = nil
	for i, row in rows do
		local name = tostring(row[1])
		if isHeadName(name) and not VRRules.isLockedJoint(name) then
			if head == nil or #name < #tostring(rows[head][1]) then
				head = i
			end
		end
	end

	local neck: number? = nil
	local torso: number? = nil
	for i, row in rows do
		local list = tokens(row[1])
		if neck == nil and (hasToken(list, "neck") and not VRRules.isLockedJoint(tostring(row[1]))) then
			neck = i
		end
		for _, token in list do
			if string.match(token, "^spine%d*$") ~= nil or token == "torso" or token == "chest" then
				-- The highest spine-like joint is the one the upper body turns on.
				if torso == nil or positions[i][2] > positions[torso][2] then
					torso = i
				end
			end
		end
	end

	-- Role candidates.
	local uppers: { number } = {}
	local lowers: { number } = {}
	local hands: { number } = {}
	local shoulders: { number } = {}
	local headFollowers: { number } = {}
	for i, row in rows do
		local name = tostring(row[1])
		if not VRRules.isLockedJoint(name) then
			local role = armRole(name)
			if role == "upper" then
				table.insert(uppers, i)
			elseif role == "lower" then
				table.insert(lowers, i)
			elseif role == "hand" then
				table.insert(hands, i)
			elseif
				hasToken(tokens(name), "shoulder") or string.find(string.lower(name), "shoulder", 1, true) ~= nil
			then
				table.insert(shoulders, i)
			end
			if i ~= head and isHeadFollowerName(name) then
				table.insert(headFollowers, i)
			end
		end
	end

	-- Pair every hand with its nearest forearm and that forearm's nearest upper arm (each joint used once).
	local chains: { Chain } = {}
	table.sort(hands, function(a: number, b: number): boolean
		return #tostring(rows[a][1]) < #tostring(rows[b][1])
	end)
	local usedLower: { [number]: boolean } = {}
	local usedUpper: { [number]: boolean } = {}
	for _, hand in hands do
		local bestLower, bestLowerDist = nil, math.huge
		for _, lower in lowers do
			local d = dist(positions[hand], positions[lower])
			if not usedLower[lower] and d < bestLowerDist then
				bestLower, bestLowerDist = lower, d
			end
		end
		if bestLower ~= nil then
			local bestUpper, bestUpperDist = nil, math.huge
			for _, upper in uppers do
				local d = dist(positions[bestLower], positions[upper])
				if not usedUpper[upper] and d < bestUpperDist then
					bestUpper, bestUpperDist = upper, d
				end
			end
			if bestUpper ~= nil then
				usedLower[bestLower] = true
				usedUpper[bestUpper] = true
				table.insert(chains, { upper = bestUpper, lower = bestLower, hand = hand })
			end
		end
	end

	local fingers = VRRules.assignFingers(rows, positions, chains)

	local class: RigClass
	if head ~= nil and #chains >= 2 then
		class = "ik"
	elseif head ~= nil then
		class = "headOnly"
	elseif hasDriverGroup then
		class = "rigidDriver"
	else
		class = "characterless"
	end
	return {
		class = class,
		head = head,
		neck = neck,
		torso = torso,
		chains = chains,
		shoulders = shoulders,
		headFollowers = headFollowers,
		fingers = fingers,
	}
end

-- Finger joints go to the nearest hand (a flat skeleton has no hand -> finger hierarchy), grouped into thumb / index /
-- grip (every other finger), each ordered from the hand outward.
function VRRules.assignFingers(rows: JointRows, positions: { { number } }, chains: { Chain }): { [number]: Fingers }
	local result: { [number]: Fingers } = {}
	for _, chain in chains do
		result[chain.hand] = { thumb = {}, index = {}, grip = {} }
	end
	if #chains == 0 then
		return result
	end
	local reach = 0.0
	for _, chain in chains do
		reach = math.max(reach, dist(positions[chain.hand], positions[chain.lower]))
	end
	local entries: { { joint: number, hand: number, d: number, group: string } } = {}
	for i, row in rows do
		local name = tostring(row[1])
		if not VRRules.isLockedJoint(name) and armRole(name) == nil then
			local lower = string.lower(name)
			local group: string? = nil
			if string.find(lower, "thumb", 1, true) ~= nil then
				group = "thumb"
			elseif string.find(lower, "index", 1, true) ~= nil then
				group = "index"
			elseif
				string.find(lower, "finger", 1, true) ~= nil
				or string.find(lower, "little", 1, true) ~= nil
				or string.find(lower, "ring", 1, true) ~= nil
				or string.find(lower, "pinky", 1, true) ~= nil
			then
				group = "grip"
			end
			if group ~= nil then
				local bestHand, bestDist = nil, math.huge
				for _, chain in chains do
					local d = dist(positions[chain.hand], positions[i])
					if d < bestDist then
						bestHand, bestDist = chain.hand, d
					end
				end
				-- A finger belongs to a hand it is close to (a few forearm lengths at most).
				if bestHand ~= nil and bestDist <= math.max(reach * 2, 0.5) then
					table.insert(entries, { joint = i, hand = bestHand, d = bestDist, group = group })
				end
			end
		end
	end
	table.sort(entries, function(a, b)
		if a.d ~= b.d then
			return a.d < b.d
		end
		return a.joint < b.joint
	end)
	for _, e in entries do
		table.insert((result[e.hand] :: any)[e.group], e.joint)
	end
	return result
end

-- The steering wheel joint ("STEERING-WHEEL", "Steer", "hc.steering", "SteerWheel", ...), if the rig has one.
function VRRules.findSteeringJoint(rows: JointRows): number?
	local best: number? = nil
	for i, row in rows do
		local name = string.lower(tostring(row[1]))
		if string.find(name, "steer", 1, true) ~= nil then
			if best == nil or #name < #string.lower(tostring(rows[best][1])) then
				best = i
			end
		end
	end
	return best
end

-- Classification for kart models that have no skeleton table at all (rigid-fit karts, add-ons without Bones).
function VRRules.classifyWithoutSkeleton(hasDriverGroup: boolean): RigClass
	return if hasDriverGroup then "rigidDriver" else "characterless"
end

-- The hand with the smaller kart-local X (kart +X = right) is the driver's left hand: karts face forward, so geometry
-- decides the side rather than the ".L" / ".R" suffix, which add-on rigs name inconsistently.
function VRRules.leftIsFirst(firstX: number, secondX: number): boolean
	return firstX < secondX
end

-- Local-only hands --------------------------------------------------------------------------------------------------

-- Who draws first-person VR hands: only the local VR player, and only when the kart has no arms they can drive.
-- Other players never see floating hands: those karts show the replicated character, or nothing.
function VRRules.showLocalHands(class: RigClass, isLocalVrPlayer: boolean): boolean
	return isLocalVrPlayer and class ~= "ik"
end

function VRRules.showRemoteHands(_class: RigClass): boolean
	return false
end

-- True when the local player's own head must be hidden so the VR camera never sits inside it.
function VRRules.hideLocalHead(class: RigClass, isLocalVrPlayer: boolean): boolean
	return isLocalVrPlayer and class ~= "characterless"
end

-- Whether the avatar pose is replicated for this kart: a character that can be posed.
function VRRules.replicatesPose(class: RigClass): boolean
	return class == "ik" or class == "headOnly"
end

-- Steering ------------------------------------------------------------------------------------------------------------

export type SteeringMode = "both" | "wheel" | "stick"

VRRules.STEERING_MODES = { "both", "wheel", "stick" } :: { SteeringMode }

local STEERING_LABELS: { [string]: string } = { both = "Both", wheel = "Wheel Grab", stick = "Thumbstick" }

function VRRules.steeringLabel(mode: SteeringMode): string
	return STEERING_LABELS[mode] or STEERING_LABELS.both
end

function VRRules.allowsWheel(mode: SteeringMode): boolean
	return mode == "both" or mode == "wheel"
end

function VRRules.allowsStick(mode: SteeringMode): boolean
	return mode == "both" or mode == "stick"
end

-- Both: a hand on the wheel steers, otherwise the thumbstick does. Wheel Grab ignores the stick, Thumbstick the wheel.
function VRRules.combineSteer(mode: SteeringMode, wheelSteer: number, wheelHeld: boolean, stickSteer: number): number
	if mode == "wheel" then
		return if wheelHeld then wheelSteer else 0
	elseif mode == "stick" then
		return stickSteer
	end
	return if wheelHeld then wheelSteer else stickSteer
end

return VRRules
