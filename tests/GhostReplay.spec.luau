--!strict
-- tests/GhostReplay.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local GhostCodec = require("../src/shared/replay/GhostCodec")
local GhostPlayback = require("../src/shared/replay/GhostPlayback")
local GhostRecorder = require("../src/shared/replay/GhostRecorder")
local GhostStoreCore = require("../src/shared/replay/GhostStoreCore")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local RaceState = require("../src/shared/sim/RaceState")

local function quatAngleDeg(a: Math3D.Quat, b: Math3D.Quat): number
	local qa = Math3D.quatNormalize(a)
	local qb = Math3D.quatNormalize(b)
	local dot = math.clamp(math.abs(qa.w * qb.w + qa.x * qb.x + qa.y * qb.y + qa.z * qb.z), 0.0, 1.0)
	return 2.0 * math.deg(math.acos(dot))
end

local function makeMockBackend(opts: { failAll: boolean? }?)
	local failAll = opts ~= nil and opts.failAll == true
	local dataStores: { [string]: { [string]: any } } = {}
	local orderedStores: { [string]: { [string]: number } } = {}
	local nowSec = 100.0
	local calls = {
		getAsync = 0,
		setAsync = 0,
		getSorted = 0,
	}

	local backend: GhostStoreCore.Backend = {
		clock = function()
			return nowSec
		end,
		wait = function(_sec: number) end,
		warnOnce = function(_msg: string) end,
		getDataStore = function(name: string)
			if failAll then
				error("DataStore API disabled")
			end
			if dataStores[name] == nil then
				dataStores[name] = {}
			end
			local bucket = dataStores[name]
			return {
				GetAsync = function(_self: any, key: string): any
					calls.getAsync += 1
					return bucket[key]
				end,
				SetAsync = function(_self: any, key: string, value: any): any
					calls.setAsync += 1
					bucket[key] = value
					return true
				end,
			}
		end,
		getOrderedDataStore = function(name: string)
			if failAll then
				error("OrderedDataStore API disabled")
			end
			if orderedStores[name] == nil then
				orderedStores[name] = {}
			end
			local bucket = orderedStores[name]
			return {
				GetAsync = function(_self: any, key: string): any
					calls.getAsync += 1
					return bucket[key]
				end,
				SetAsync = function(_self: any, key: string, value: number): any
					calls.setAsync += 1
					bucket[key] = value
					return true
				end,
				GetSortedAsync = function(_self: any, isAscending: boolean, pageSize: number)
					calls.getSorted += 1
					local items: { { key: string, value: number } } = {}
					for k, v in bucket do
						table.insert(items, { key = k, value = v })
					end
					table.sort(items, function(a, b)
						if a.value ~= b.value then
							return if isAscending then a.value < b.value else a.value > b.value
						end
						return a.key < b.key
					end)
					local page: { { key: string, value: number } } = {}
					for i = 1, math.min(#items, pageSize) do
						table.insert(page, items[i])
					end
					return {
						GetCurrentPage = function(_pSelf: any)
							return page
						end,
					}
				end,
			}
		end,
	}

	return {
		backend = backend,
		calls = calls,
		advanceClock = function(sec: number)
			nowSec += sec
		end,
	}
end

return {
	{
		name = "GhostCodec 3600-frame (3-minute) round-trip accuracy and size",
		fn = function()
			local samples: { GhostCodec.GhostSample } = table.create(3600)
			for i = 1, 3600 do
				local t = (i - 1) * GhostCodec.SAMPLE_DT
				local px: number
				local py: number
				local pz: number
				if i >= 1800 and i <= 1830 then
					-- Stationary span to exercise RLE repeat compression
					px = 120.0
					py = 2.5
					pz = -40.0
				elseif i > 1830 then
					-- Rescue/cannon jump discontinuity followed by banked curve
					local t2 = (i - 1830) * GhostCodec.SAMPLE_DT
					px = 40.0 * math.cos(t2 * 0.25)
					py = 4.0 + 1.5 * math.sin(t2 * 0.4)
					pz = 40.0 * math.sin(t2 * 0.25)
				else
					px = 80.0 * math.sin(t * 0.30)
					py = 3.0 * math.sin(t * 0.20)
					pz = 80.0 * (1.0 - math.cos(t * 0.30))
				end
				local yaw = math.sin(t * 0.30) * 1.4
				local pitch = math.sin(t * 0.45) * 0.08
				local roll = math.cos(t * 0.35) * 0.12
				local q = Math3D.quatMul(
					Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yaw),
					Math3D.quatMul(
						Math3D.quatFromAxisAngle({ x = 1, y = 0, z = 0 }, pitch),
						Math3D.quatFromAxisAngle({ x = 0, y = 0, z = 1 }, roll)
					)
				)
				samples[i] = {
					pos = { x = px, y = py, z = pz },
					rot = q,
					steer = math.sin(t * 1.1),
					skidding = (i % 90) < 25,
					nitro = (i % 150) < 30,
					zipper = (i % 240) < 12,
				}
			end

			local meta: GhostCodec.GhostMetadata = {
				userId = 123456,
				displayName = "TuxRacer",
				kartId = "tux",
				trackId = "sandtrack",
				laps = 3,
				reverse = false,
				totalTimeMs = 179950,
				bestLapMs = 58420,
				recordedAt = 1700000000,
				version = GhostCodec.VERSION,
			}

			local encoded, encErr = GhostCodec.encode(meta, samples)
			assert(encoded ~= nil and encErr == nil, "Encode failed: " .. tostring(encErr))
			assert(#encoded < 40000, string.format("Payload too large: %d bytes", #encoded))
			assert(#encoded <= 31000, string.format("Expected compact <= 31 KB payload, got %d", #encoded))

			local decoded, decErr = GhostCodec.decode(meta, encoded :: string)
			assert(decoded ~= nil and decErr == nil, "Decode failed: " .. tostring(decErr))
			assert(#decoded.samples == 3600, "Sample count mismatch")
			assert(decoded.meta.userId == 123456 and decoded.meta.kartId == "tux", "Metadata mismatch")

			local maxPosErr = 0.0
			local maxAngleErr = 0.0
			for i = 1, 3600 do
				local orig = samples[i]
				local dec = decoded.samples[i]
				local pErr = Math3D.len(Math3D.sub(orig.pos, dec.pos))
				if pErr > maxPosErr then
					maxPosErr = pErr
				end
				local aErr = quatAngleDeg(orig.rot, dec.rot)
				if aErr > maxAngleErr then
					maxAngleErr = aErr
				end
				assert(orig.skidding == dec.skidding, "skidding flag mismatch at " .. i)
				assert(orig.nitro == dec.nitro, "nitro flag mismatch at " .. i)
				assert(orig.zipper == dec.zipper, "zipper flag mismatch at " .. i)
				assert(math.abs(orig.steer - dec.steer) <= 0.16, "steer quant mismatch at " .. i)
			end

			assert(maxPosErr < 0.05, string.format("maxPosErr %.4f >= 0.05", maxPosErr))
			assert(maxAngleErr < 1.0, string.format("maxAngleErr %.4f deg >= 1.0", maxAngleErr))
		end,
	},
	{
		name = "GhostPlayback fractional interpolation, finish clamp, and live split delta",
		fn = function()
			local samples: { GhostCodec.GhostSample } = {}
			local centers = {}
			for i = 1, 21 do
				local x = (i - 1) * 1.0
				samples[i] = {
					pos = { x = x, y = 0, z = 0 },
					rot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, (i - 1) * 0.05),
					steer = 0.25,
					skidding = false,
					nitro = false,
					zipper = false,
				}
				centers[i] = { x = x, y = 0, z = 0 }
			end
			-- Add a rescue teleport jump at sample 22..23
			samples[22] = {
				pos = { x = 40.0, y = 5.0, z = 0 },
				rot = Math3D.quatIdentity(),
				steer = 0,
				skidding = false,
				nitro = false,
				zipper = false,
			}
			samples[23] = {
				pos = { x = 41.0, y = 5.0, z = 0 },
				rot = Math3D.quatIdentity(),
				steer = 0,
				skidding = false,
				nitro = false,
				zipper = false,
			}
			centers[22] = { x = 40.0, y = 5.0, z = 0 }
			centers[23] = { x = 41.0, y = 5.0, z = 0 }

			local meta: GhostCodec.GhostMetadata = {
				userId = 7,
				displayName = "Ghost",
				kartId = "tux",
				trackId = "sandtrack",
				laps = 1,
				reverse = false,
				totalTimeMs = 1100,
				bestLapMs = 1100,
				recordedAt = 0,
				version = 1,
			}
			local encoded = GhostCodec.encode(meta, samples)
			assert(encoded ~= nil, "Encode failed")
			local decoded = GhostCodec.decode(meta, encoded :: string)
			assert(decoded ~= nil, "Decode failed")

			-- Before GO: hidden at start
			local pre = GhostPlayback.sampleAt(decoded :: GhostCodec.DecodedGhost, 0.0)
			assert(not pre.visible and not pre.finished, "Pre-start should be hidden")

			-- Fractional timestamp between sample 5 (t=0.20, x=4.0) and sample 6 (t=0.25, x=5.0)
			local mid = GhostPlayback.sampleAt(decoded :: GhostCodec.DecodedGhost, 0.225, 5)
			assert(mid.visible and not mid.finished, "Mid-run should be visible and active")
			assert(math.abs(mid.pos.x - 4.5) < 0.05, string.format("Expected x~4.5, got %.4f", mid.pos.x))
			assert(mid.speedMps > 15.0, "Expected derived speed > 15 m/s")

			-- Across discontinuity (sample 21 at t=1.00 -> sample 22 at t=1.05): linear fallback, no overshoot
			local disc = GhostPlayback.sampleAt(decoded :: GhostCodec.DecodedGhost, 1.025, 20)
			assert(disc.pos.x >= 19.9 and disc.pos.x <= 40.1, "Discontinuity should stay bounded")

			-- Past finish: clamps cleanly
			local fin = GhostPlayback.sampleAt(decoded :: GhostCodec.DecodedGhost, 5.0, 20)
			assert(fin.finished and fin.speedMps == 0.0, "Finish should clamp cleanly")
			assert(math.abs(fin.pos.x - 41.0) < 0.05, "Finish pos should clamp to last sample")

			-- Live split delta on a closed-loop circular track (radius 40 m)
			local circleCenters = {}
			local numPts = 64
			local radius = 40.0
			for i = 1, numPts do
				local ang = ((i - 1) / numPts) * math.pi * 2.0
				circleCenters[i] = { x = radius * math.sin(ang), y = 0, z = radius * math.cos(ang) }
			end
			local circleSamples: { GhostCodec.GhostSample } = {}
			for i = 1, 25 do
				local ang = ((i - 1) / numPts) * math.pi * 2.0
				circleSamples[i] = {
					pos = { x = radius * math.sin(ang), y = 0, z = radius * math.cos(ang) },
					rot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, ang),
					steer = 0,
					skidding = false,
					nitro = false,
					zipper = false,
				}
			end
			local cMeta: GhostCodec.GhostMetadata = {
				userId = 8,
				displayName = "CircleGhost",
				kartId = "tux",
				trackId = "sandtrack",
				laps = 1,
				reverse = false,
				totalTimeMs = 1200,
				bestLapMs = 1200,
				recordedAt = 0,
				version = 1,
			}
			local cEnc = GhostCodec.encode(cMeta, circleSamples)
			assert(cEnc ~= nil, "Circle encode failed")
			local cDec = GhostCodec.decode(cMeta, cEnc :: string)
			assert(cDec ~= nil, "Circle decode failed")
			local dists = GhostPlayback.computeTrackDistances(cDec :: GhostCodec.DecodedGhost, circleCenters)
			local targetDist = dists[11] -- reached by ghost at t = 0.50s
			local ahead = GhostPlayback.computeLiveDelta(cDec :: GhostCodec.DecodedGhost, dists, targetDist, 0.35, 8)
			assert(ahead.valid and ahead.deltaSec < -0.05, "Player ahead should produce negative delta")

			local behind = GhostPlayback.computeLiveDelta(cDec :: GhostCodec.DecodedGhost, dists, dists[6], 0.60, 12)
			assert(behind.valid and behind.deltaSec > 0.2, "Player behind should produce positive delta")
		end,
	},
	{
		name = "GhostRecorder anti-cheat and completion validation",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local st = KartSolver.createState(prof, { x = 0, y = 0, z = 0 }, 0)
			local rec = GhostRecorder.create({
				userId = 42,
				displayName = "Tester",
				kartId = "tux",
				trackId = "sandtrack",
				laps = 1,
				reverse = false,
				minSaneTimeMs = 500,
			})
			for i = 0, 120 do
				local tick = RaceState.GO_TICK + i
				st.pos.z = i * 0.25
				GhostRecorder.recordTick(rec, tick, st)
			end
			st.race.lap = 1
			st.race.raceFinished = true
			st.race.finishTick = RaceState.GO_TICK + 120
			local okRes = GhostRecorder.finish(rec, st.race.finishTick, st, 30.0, 1000)
			assert(okRes.ok and okRes.meta ~= nil and okRes.payload ~= nil, "Clean run should encode")

			local cheatedRec = GhostRecorder.create({
				userId = 42,
				displayName = "Cheater",
				kartId = "tux",
				trackId = "sandtrack",
				laps = 1,
				reverse = false,
			})
			GhostRecorder.markCheated(cheatedRec, "debugGrantNitro")
			local badRes = GhostRecorder.finish(cheatedRec, RaceState.GO_TICK + 120, st, 30.0, 1000)
			assert(not badRes.ok and badRes.reason == "debugGrantNitro", "Cheated run must be rejected")
		end,
	},
	{
		name = "GhostStoreCore PB overwrite, Top-10 global leaderboard, TTL cache, and offline fallback",
		fn = function()
			local mock = makeMockBackend({ failAll = false })
			local store = GhostStoreCore.new(mock.backend)
			local cfgKey = GhostStoreCore.makeConfigKey("sandtrack", 3, false)

			local function makeRun(uid: number, ms: number): (GhostCodec.GhostMetadata, string)
				local m: GhostCodec.GhostMetadata = {
					userId = uid,
					displayName = "P" .. tostring(uid),
					kartId = "tux",
					trackId = "sandtrack",
					laps = 3,
					reverse = false,
					totalTimeMs = ms,
					bestLapMs = math.floor(ms / 3),
					recordedAt = 1000,
					version = 1,
				}
				return m, "BLOB_" .. tostring(uid) .. "_" .. tostring(ms)
			end

			-- PB overwrite only on faster run
			local m1, p1 = makeRun(101, 60000)
			local r1 = store:submitRun(101, cfgKey, m1, p1)
			assert(r1.isNewPB and r1.persisted and r1.storageMode == "cloud", "First run should be cloud PB")

			local mSlow, pSlow = makeRun(101, 65000)
			local rSlow = store:submitRun(101, cfgKey, mSlow, pSlow)
			assert(not rSlow.isNewPB, "Slower run must not overwrite PB")
			local pbBlob = store:fetchBlob(cfgKey, "pb", 101)
			assert(pbBlob ~= nil and pbBlob.meta.totalTimeMs == 60000, "PB should stay 60000ms")

			local mFast, pFast = makeRun(101, 55000)
			local rFast = store:submitRun(101, cfgKey, mFast, pFast)
			assert(rFast.isNewPB and rFast.prevPbMs == 60000, "Faster run must overwrite PB")

			-- Fill Top 10 with users 102..110 (times 56000..64000)
			for i = 1, 9 do
				local m, p = makeRun(101 + i, 55000 + i * 1000)
				local res = store:submitRun(101 + i, cfgKey, m, p)
				assert(res.isNewTop10, "Top 10 slot should accept player " .. tostring(101 + i))
			end

			-- 11th slower player (70000) does not enter Top 10
			local m11Slow, p11Slow = makeRun(200, 70000)
			local r11Slow = store:submitRun(200, cfgKey, m11Slow, p11Slow)
			assert(not r11Slow.isNewTop10, "Slower 11th run must not enter Top 10")

			-- Faster 11th player (54000) takes #1
			local m11Fast, p11Fast = makeRun(201, 54000)
			local r11Fast = store:submitRun(201, cfgKey, m11Fast, p11Fast)
			assert(r11Fast.isNewTop10 and r11Fast.globalRank == 1, "Faster run should take #1")

			local list = store:listForConfig(101, cfgKey)
			assert(
				#list.globalTop10 == 10 and list.globalTop10[1].userId == 201,
				"Top 10 should have 10 entries with #1 = 201"
			)

			-- TTL cache check: repeated listForConfig within 5 min makes 0 new DataStore calls
			local beforeGets = mock.calls.getAsync
			local beforeSorted = mock.calls.getSorted
			local _ = store:listForConfig(101, cfgKey)
			assert(
				mock.calls.getAsync == beforeGets and mock.calls.getSorted == beforeSorted,
				"TTL cache should serve list without DataStore calls"
			)

			-- Offline / API-disabled fallback
			local offlineMock = makeMockBackend({ failAll = true })
			local offlineStore = GhostStoreCore.new(offlineMock.backend)
			local om, op = makeRun(999, 48000)
			local oRes = offlineStore:submitRun(999, cfgKey, om, op)
			assert(
				oRes.isNewPB and not oRes.persisted and oRes.storageMode == "session",
				"Offline fallback should save to session"
			)
			local oList = offlineStore:listForConfig(999, cfgKey)
			assert(
				oList.personalBest ~= nil and #oList.globalTop10 == 1 and not oList.persisted,
				"Offline fallback should serve session ghosts"
			)
			local oBlob = offlineStore:fetchBlob(cfgKey, "pb", 999)
			assert(oBlob ~= nil and oBlob.payload == op, "Offline fallback should return session blob")
		end,
	},
}
