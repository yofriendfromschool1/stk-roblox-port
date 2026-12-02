--!strict
-- tests/HudAndProtocol.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local HudNotifications = require("../src/shared/hud/HudNotifications")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local ItemTuning = require("../src/shared/ItemTuning")
local ItemWorld = require("../src/shared/items/ItemWorld")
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
	{
		name = "GreyboxProtocol: remote karts replicate stuck bubblegum, its Nolok origin and an exploding flag beside heldPowerup 10",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "intermediate")
			local ks = KartSolver.createState(prof, { x = 0, y = 0.5, z = 0 }, 0)
			local netState = KartSolver.captureNetState(ks)
			local function remote(id: string, overrides: { [string]: any }): GreyboxProtocol.RemoteKartState
				local rk: any = {
					id = id,
					kartId = "tux",
					pos = { 1, 2, 3 },
					rot = { 1, 0, 0, 0 },
					linVel = { 0, 0, 0 },
					speed = 0,
					steer = 0,
					attachmentType = 0,
					plungerFaceTicks = 0,
					isSquashed = false,
					rank = 2,
					heldPowerup = 0,
					heldPowerupCount = 0,
				}
				for k, v in overrides do
					rk[k] = v
				end
				return rk
			end
			local remotes = {
				remote("a", {
					heldPowerup = 10,
					heldPowerupCount = 1,
					bubblegumStuck = true,
					bubblegumNolok = true,
					isExploding = true,
				}),
				remote("b", { heldPowerup = 7, bubblegumStuck = true, bubblegumNolok = false }),
				remote("c", { heldPowerup = 0 }),
				remote("d", { heldPowerup = 10, bubblegumNolok = true }),
			}
			local unpacked =
				GreyboxProtocol.unpackSnapshot(GreyboxProtocol.packSnapshot(10, 1, 1, netState, "", remotes, 1.0), nil)
			assertTrue(unpacked ~= nil and unpacked.remoteKarts ~= nil, "unpacked remoteKarts")
			local out = (unpacked :: GreyboxProtocol.TelemetryPacket).remoteKarts :: { GreyboxProtocol.RemoteKartState }
			assertEqual(out[1].heldPowerup, 10, "heldPowerup 10 survives the shared byte")
			assertEqual(out[1].bubblegumStuck, true, "a: stuck")
			assertEqual(out[1].bubblegumNolok, true, "a: Nolok gum")
			assertEqual(out[1].isExploding, true, "a: exploding")
			assertEqual(out[2].heldPowerup, 7, "b: swatter id")
			assertEqual(out[2].bubblegumStuck, true, "b: stuck")
			assertEqual(out[2].bubblegumNolok, false, "b: ordinary pink gum")
			assertEqual(out[2].isExploding, false, "b: not exploding")
			assertEqual(out[3].bubblegumStuck, false, "c: clean tyres")
			assertEqual(out[3].bubblegumNolok, false, "c: not Nolok")
			assertEqual(out[4].bubblegumStuck, false, "d: origin alone does not force marks")
			assertEqual(out[4].bubblegumNolok, true, "d: origin round-trips")
		end,
	},
	{
		name = "GreyboxProtocol: remote swatter keeps hasTarget separate from a bearing of exactly zero",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "intermediate")
			local netState = KartSolver.captureNetState(KartSolver.createState(prof, { x = 0, y = 0.5, z = 0 }, 0))
			local function swatterKart(
				id: string,
				hasTarget: boolean,
				yaw: number,
				bombMode: boolean
			): GreyboxProtocol.RemoteKartState
				return {
					id = id,
					kartId = "tux",
					pos = { 0, 0, 0 },
					rot = { 1, 0, 0, 0 },
					linVel = { 0, 0, 0 },
					speed = 0,
					steer = 0,
					attachmentType = ItemTuning.ATTACHMENT_SWATTER,
					attachmentTicksLeft = 500,
					swatterPhase = ItemTuning.SWATTER_PHASE_TO_TARGET,
					swatterAnimTicks = 480,
					swatterBombMode = bombMode,
					swatterHasTarget = hasTarget,
					swatterTargetYawRad = yaw,
					plungerFaceTicks = 0,
					isSquashed = false,
					rank = 1,
				}
			end
			local remotes = {
				swatterKart("front", true, 0.0, false),
				swatterKart("none", false, 0.0, false),
				swatterKart("left", true, -1.25, false),
				swatterKart("bomb", false, 0.0, true),
			}
			local unpacked =
				GreyboxProtocol.unpackSnapshot(GreyboxProtocol.packSnapshot(10, 1, 1, netState, "", remotes, 1.0), nil)
			assertTrue(unpacked ~= nil and unpacked.remoteKarts ~= nil, "unpacked remoteKarts")
			local out = (unpacked :: GreyboxProtocol.TelemetryPacket).remoteKarts :: { GreyboxProtocol.RemoteKartState }
			assertEqual(out[1].swatterHasTarget, true, "front target exists")
			assertEqual(out[1].swatterTargetYawRad, 0.0, "bearing 0")
			assertEqual(out[2].swatterHasTarget, false, "no target")
			assertEqual(out[3].swatterHasTarget, true, "left target exists")
			assertTrue(math.abs((out[3].swatterTargetYawRad :: number) + 1.25) < 1e-3, "left bearing")
			assertEqual(out[3].swatterPhase, ItemTuning.SWATTER_PHASE_TO_TARGET, "phase")
			assertEqual(out[4].swatterBombMode, true, "bomb mode bit is independent of the target bit")
			assertEqual(out[4].swatterHasTarget, false, "bomb mode without a target")
		end,
	},
	{
		name = "GreyboxProtocol: the local gum effect and a dropped Nolok gum item keep their Nolok flag through a snapshot",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "intermediate")
			for _, fromNolok in { true, false } do
				local ks = KartSolver.createState(prof, { x = 0, y = 0.5, z = 0 }, 0)
				assertTrue(KartSolver.applyBubblegumHit(ks, 0, fromNolok), "gum hit")
				local itemWorld = ItemWorld.createEmpty("NORMAL_RACE")
				ItemWorld.dropBubblegum(itemWorld, { x = 5, y = 0, z = 5 }, 3, nil, fromNolok)
				ItemWorld.dropBubblegum(itemWorld, { x = 9, y = 0, z = 5 }, 3, nil, not fromNolok)
				local netState = KartSolver.captureNetState(ks, itemWorld)
				local unpacked =
					GreyboxProtocol.unpackSnapshot(GreyboxProtocol.packSnapshot(10, 1, 1, netState, "", nil, 1.0), nil)
				assertTrue(unpacked ~= nil, "unpacked")
				local ns = (unpacked :: GreyboxProtocol.TelemetryPacket).netState
				assertEqual(
					ns.itemEffect.effectType,
					ItemEffectState.EFFECT_BUBBLEGUM_SLOW,
					"effect type is not corrupted by the flag bit"
				)
				assertEqual(ns.itemEffect.bubblegumNolok, fromNolok, "effect keeps Nolok origin")
				local restored = KartSolver.createState(prof, { x = 0, y = 0.5, z = 0 }, 0)
				KartSolver.applyNetState(restored, ns)
				assertTrue(ItemEffectState.isBubblegumStuck(restored.itemEffect), "stuck after the round trip")
				assertEqual(restored.itemEffect.bubblegumNolok, fromNolok, "applyNetState keeps the origin")

				local snap = ns.itemWorldSnapshot :: ItemWorld.ItemWorldSnapshot
				assertEqual(#snap.dynamicItems, 2, "both gum items replicate")
				assertEqual(snap.dynamicItems[1].fromNolok, fromNolok, "first item origin")
				assertEqual(snap.dynamicItems[2].fromNolok, not fromNolok, "second item origin")
				assertEqual(snap.dynamicItems[1].itemType, "bubblegum", "item type not corrupted by the flag bit")
			end
		end,
	},
}
