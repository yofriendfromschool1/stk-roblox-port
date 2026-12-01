--!strict
-- tests/HudAndProtocol.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local HudNotifications = require("../src/shared/hud/HudNotifications")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

return {
	{
		name = "HudNotifications: no start-boost toast and rescue suppresses duplicate edges",
		fn = function()
			local ns = HudNotifications.createState()
			-- Match start: lap 0, no toast
			HudNotifications.step(ns, {
				inRacing = true,
				racePhase = "RACE_PHASE",
				raceTick = 240,
				resetSeq = 1,
				lap = 0,
				totalLaps = 3,
				raceFinished = false,
				startupPenaltyTicks = 0,
				rescueTicks = 0,
			}, 1.0)
			assertEqual(ns.subToastText, "", "no start-boost toast at Go!")

			-- Lap 1 -> LAP 2 toast
			HudNotifications.step(ns, {
				inRacing = true,
				racePhase = "RACE_PHASE",
				raceTick = 300,
				resetSeq = 1,
				lap = 1,
				totalLaps = 3,
				raceFinished = false,
				startupPenaltyTicks = 0,
				rescueTicks = 0,
			}, 2.0)
			assertEqual(ns.lapToastText, "LAP 2", "lap edge triggers LAP 2")

			-- Rescue clears subToast and suppresses edge during/after rescue
			HudNotifications.step(ns, {
				inRacing = true,
				racePhase = "RACE_PHASE",
				raceTick = 360,
				resetSeq = 1,
				lap = 1,
				totalLaps = 3,
				raceFinished = false,
				startupPenaltyTicks = 0,
				rescueTicks = 120,
			}, 3.0)
			assertEqual(ns.subToastText, "", "no toast during rescue")
			HudNotifications.step(ns, {
				inRacing = true,
				racePhase = "RACE_PHASE",
				raceTick = 480,
				resetSeq = 1,
				lap = 1,
				totalLaps = 3,
				raceFinished = false,
				startupPenaltyTicks = 0,
				rescueTicks = 0,
			}, 4.0)
			assertEqual(ns.subToastText, "", "no duplicate toast exiting rescue")
		end,
	},
	{
		name = "GreyboxProtocol: RemoteKartState heldPowerup and heldPowerupCount round-trip",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "intermediate")
			local ks = KartSolver.createState(prof, { x = 0, y = 0.5, z = 0 }, 0)
			local netState = KartSolver.captureNetState(ks)
			local remotes: { GreyboxProtocol.RemoteKartState } = {
				{
					id = "dummy",
					kartId = "adiumy",
					pos = { 1, 2, 3 },
					rot = { 1, 0, 0, 0 },
					linVel = { 0, 0, 0 },
					speed = 0,
					steer = 0,
					attachmentType = 0,
					plungerFaceTicks = 0,
					isSquashed = false,
					rank = 2,
					heldPowerup = 3,
					heldPowerupCount = 2,
				},
			}
			local buf = GreyboxProtocol.packSnapshot(10, 1, 1, netState, "", remotes, 1.0)
			local unpacked = GreyboxProtocol.unpackSnapshot(buf, nil)
			assertTrue(unpacked ~= nil and unpacked.remoteKarts ~= nil, "unpacked remoteKarts")
			if unpacked ~= nil and unpacked.remoteKarts ~= nil then
				assertEqual(unpacked.remoteKarts[1].heldPowerup, 3, "heldPowerup round-trip")
				assertEqual(unpacked.remoteKarts[1].heldPowerupCount, 2, "heldPowerupCount round-trip")
			end
		end,
	},
}
