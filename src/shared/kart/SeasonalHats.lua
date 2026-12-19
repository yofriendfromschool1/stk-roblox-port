--!strict
-- src/shared/kart/SeasonalHats.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/main.cpp:L424-L504 (handleXmasMode, isEasterMode, handleEasterEarMode) and
-- src/karts/kart_model.cpp:L234-L246, L564-L578 (STK 1.5 rev 18627).
-- Pure-Luau seasonal holiday hat date evaluator and STK->Roblox <hat> transform helper (zero Roblox API).

local Math3D = require("../sim/Math3D")
local Units = require("../Units")

export type HatId = "christmas_hat" | "easter_ears"

export type HatAnchor = {
	position: { number }, -- STK { x, y, z }
	rotation: { number }, -- STK Irrlicht Euler degrees { rx, ry, rz }
	scale: { number }, -- STK { sx, sy, sz }
	bone: string,
}

export type RobloxHatTransform = {
	localPos: { number }, -- Roblox studs { x, y, z }
	rotDeg: { number }, -- Roblox XYZ degrees { rx, ry, rz }
	scale: { number }, -- { sx, sy, sz }
	bone: string,
}

local SeasonalHats = {}

SeasonalHats.DEFAULT_EASTER_WINDOW_DAYS = 5

-- Christmas hats are shown between 17 December and 5 January (main.cpp:L436-L438).
function SeasonalHats.isChristmasDate(day: number, month: number): boolean
	return (month == 12 and day >= 17) or (month == 1 and day <= 5)
end

-- Exact Gregorian Easter Sunday Computus from main.cpp:L460-L471.
function SeasonalHats.computeEasterDate(year: number): (number, number)
	local a = year % 19
	local b = math.floor(year / 4)
	local c = math.floor(b / 25) + 1
	local d = math.floor((c * 3) / 4)
	local e = ((a * 19) - math.floor((c * 8 + 5) / 25) + d + 15) % 30
	e += math.floor((29578 - a - e * 32) / 1024)
	e -= ((year % 7) + b - d + e + 2) % 7
	d = math.floor(e / 32)
	local easterDay = e - d * 31
	local easterMonth = d + 3
	return easterDay, easterMonth
end

-- True when (day, month, year) falls within `beforeAfterDays` (default 5) of Easter Sunday (main.cpp:L452-L490).
function SeasonalHats.isEasterDate(day: number, month: number, year: number, beforeAfterDays: number?): boolean
	local window = if beforeAfterDays ~= nil then beforeAfterDays else SeasonalHats.DEFAULT_EASTER_WINDOW_DAYS
	local easterDay, easterMonth = SeasonalHats.computeEasterDate(year)

	local startDay = easterDay - window
	local startMonth = easterMonth
	if startDay < 1 then
		startDay += 31 -- Month is April, going into March (main.cpp:L477)
		startMonth -= 1
	end

	local endDay = easterDay + window
	local endMonth = easterMonth
	local monthLength = if endMonth == 3 then 31 else 30
	if endDay > monthLength then
		endDay -= monthLength
		endMonth += 1
	end

	return (month > startMonth or (month == startMonth and day >= startDay))
		and (month < endMonth or (month == endMonth and day <= endDay))
end

-- Resolves which seasonal hat (if any) is active on (day, month, year).
-- `forceHoliday` ("christmas" | "easter") is for deterministic testing/overrides.
function SeasonalHats.resolveHatId(
	day: number,
	month: number,
	year: number,
	enabled: boolean?,
	forceHoliday: string?
): HatId?
	if enabled == false then
		return nil
	end
	if forceHoliday == "christmas" then
		return "christmas_hat"
	elseif forceHoliday == "easter" then
		return "easter_ears"
	end
	if SeasonalHats.isEasterDate(day, month, year, SeasonalHats.DEFAULT_EASTER_WINDOW_DAYS) then
		return "easter_ears"
	end
	if SeasonalHats.isChristmasDate(day, month) then
		return "christmas_hat"
	end
	return nil
end

function SeasonalHats.resolveTodayHatId(enabled: boolean?): HatId?
	if enabled == false then
		return nil
	end
	local now = os.date("*t")
	if type(now) ~= "table" then
		return nil
	end
	return SeasonalHats.resolveHatId(now.day :: number, now.month :: number, now.year :: number, enabled)
end

-- Converts STK kart.xml <hat position rotation scale bone> (kart_model.cpp:L234-L246) into Roblox studs & axes.
-- STK +Z forward maps to Roblox -Z via reflection S = diag(1, 1, -1):
-- position (x, y, z) -> (x, y, -z) in studs; Irrlicht XYZ degrees (rx, ry, rz) -> (-rx, -ry, rz) or (rx, -ry, -rz)
-- under S * R * S: S * Rx(a) * S = Rx(-a)? Wait: S flips Z, so rotation in YZ plane (X axis) flips sign,
-- rotation in XZ plane (Y axis) flips sign, rotation in XY plane (Z axis) keeps sign:
-- det(S)=-1 -> S * R(rx, ry, rz) * S has angles (-rx, -ry, rz) in Irrlicht order, or we can conjugate the quaternion:
-- for q = (w, qx, qy, qz), S * q * S = (w, -qx, -qy, qz).
function SeasonalHats.anchorToRoblox(anchor: HatAnchor): RobloxHatTransform
	local p = anchor.position
	local r = anchor.rotation
	local s = anchor.scale
	return {
		localPos = {
			Units.metersToStuds(p[1] or 0),
			Units.metersToStuds(p[2] or 0),
			Units.metersToStuds(-(p[3] or 0)),
		},
		rotDeg = {
			-(r[1] or 0),
			-(r[2] or 0),
			r[3] or 0,
		},
		scale = {
			s[1] or 1,
			s[2] or 1,
			s[3] or 1,
		},
		bone = anchor.bone,
	}
end

-- Conjugates an STK-frame quaternion by S = diag(1, 1, -1) into Roblox-frame quaternion.
function SeasonalHats.stkQuatToRoblox(q: Math3D.Quat): Math3D.Quat
	return { w = q.w, x = -q.x, y = -q.y, z = q.z }
end

export type RigidFrame = {
	pos: Math3D.Vec3,
	rot: Math3D.Quat,
}

function SeasonalHats.composeRigid(a: RigidFrame, b: RigidFrame): RigidFrame
	return {
		pos = Math3D.add(a.pos, Math3D.quatRotateVec(a.rot, b.pos)),
		rot = Math3D.quatNormalize(Math3D.quatMul(a.rot, b.rot)),
	}
end

function SeasonalHats.invertRigid(a: RigidFrame): RigidFrame
	local invRot = Math3D.quatConjugate(a.rot)
	local negPos = Math3D.scale(a.pos, -1)
	return {
		pos = Math3D.quatRotateVec(invRot, negPos),
		rot = invRot,
	}
end

-- Computes the hat transform relative to the target bone's animated local frame so that at rest
-- (boneAnimLocal == restBoneLocal, partOffset == identity) the hat sits exactly at `anchor` in kart-origin space:
--   H_kart(t) = O * P * B_anim * (P * B_rest)^-1 * A
-- (matches upstream kart_model.cpp:L564-L578, L1446-L1495).
function SeasonalHats.computeHatInBoneLocal(
	bonePartLocal: RigidFrame,
	restBoneLocal: RigidFrame,
	anchor: RigidFrame
): RigidFrame
	local restBoneKart = SeasonalHats.composeRigid(bonePartLocal, restBoneLocal)
	return SeasonalHats.composeRigid(SeasonalHats.invertRigid(restBoneKart), anchor)
end

function SeasonalHats.composeBoneHatRoot(
	partOffset: RigidFrame,
	bonePartLocal: RigidFrame,
	boneAnimLocal: RigidFrame,
	hatInBoneLocal: RigidFrame
): RigidFrame
	local animBoneKart = SeasonalHats.composeRigid(bonePartLocal, boneAnimLocal)
	return SeasonalHats.composeRigid(partOffset, SeasonalHats.composeRigid(animBoneKart, hatInBoneLocal))
end

return table.freeze(SeasonalHats)
