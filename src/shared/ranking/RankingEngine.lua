--!strict
-- src/shared/ranking/RankingEngine.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/network/protocols/ranking.cpp:L27-L488 and
-- src/network/protocols/server_lobby.cpp:L2354-L2413 (STK 1.5).

export type RankingProfile = {
	userId: number,
	displayName: string,
	rawScore: number,
	score: number,
	maxScore: number,
	deviation: number,
	disconnectsHi: number,
	disconnectsLo: number,
	racesPlayed: number,
	wins: number,
	updatedAt: number,
}

export type RaceParticipant = {
	userId: number,
	displayName: string?,
	isAI: boolean?,
	isEliminated: boolean,
	timeSec: number,
	handicap: boolean?,
	profile: RankingProfile?,
}

export type PlayerDelta = {
	userId: number,
	displayName: string,
	oldPoints: number,
	newPoints: number,
	delta: number,
	oldRawScore: number,
	newRawScore: number,
	rawDelta: number,
	oldDeviation: number,
	newDeviation: number,
	maxPoints: number,
	racesPlayed: number,
	wins: number,
	eliminated: boolean,
	profile: RankingProfile,
}

export type EligibilityOptions = {
	isOnline: boolean,
	isRanked: boolean,
	hasPassword: boolean,
	raceType: string,
	participants: { RaceParticipant },
}

local RankingEngine = {}

-- ranking.cpp:L31-L38
RankingEngine.BASE_RANKING_POINTS = 4000.0
RankingEngine.BASE_RATING_DEVIATION = 1000.0
RankingEngine.MIN_RATING_DEVIATION = 100.0
RankingEngine.BASE_RD_PER_DISCONNECT = 15.0
RankingEngine.VAR_RD_PER_DISCONNECT = 3.0
RankingEngine.MAX_SCALING_TIME = 360.0
RankingEngine.BASE_POINTS_PER_SECOND = 0.25
RankingEngine.HANDICAP_OFFSET = 2000.0
-- ranking.cpp:L46
RankingEngine.INITIAL_SCORE = RankingEngine.BASE_RANKING_POINTS
	- 3.0 * RankingEngine.BASE_RATING_DEVIATION
	+ 3.0 * RankingEngine.MIN_RATING_DEVIATION -- 1300.0

local function isFiniteNumber(v: any): boolean
	return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function sanitizeU32(v: any): number
	if not isFiniteNumber(v) then
		return 0
	end
	return bit32.band(math.floor(v), 0xFFFFFFFF)
end

local function popcount32(n: number): number
	local x = bit32.band(n, 0xFFFFFFFF)
	local count = 0
	while x ~= 0 do
		x = bit32.band(x, x - 1)
		count += 1
	end
	return count
end

local function popcount64(hi: number, lo: number): number
	return popcount32(hi) + popcount32(lo)
end

local function shiftDisconnects64(hi: number, lo: number, isEliminated: boolean): (number, number)
	local carry = bit32.rshift(lo, 31)
	local nextHi = bit32.bor(bit32.lshift(hi, 1), carry)
	local nextLo = bit32.bor(bit32.lshift(lo, 1), if isEliminated then 1 else 0)
	return nextHi, nextLo
end

-- ranking.cpp:L43-L51
function RankingEngine.createDefaultProfile(userId: number, displayName: string?): RankingProfile
	local uid = math.floor(userId)
	local name = if type(displayName) == "string" and #displayName > 0
		then string.sub(displayName, 1, 48)
		else ("Player " .. tostring(uid))
	return {
		userId = uid,
		displayName = name,
		rawScore = RankingEngine.BASE_RANKING_POINTS,
		score = RankingEngine.INITIAL_SCORE,
		maxScore = RankingEngine.INITIAL_SCORE,
		deviation = RankingEngine.BASE_RATING_DEVIATION,
		disconnectsHi = 0,
		disconnectsLo = 0,
		racesPlayed = 0,
		wins = 0,
		updatedAt = 0,
	}
end

function RankingEngine.sanitizeProfile(raw: any, userId: number, fallbackName: string?): RankingProfile
	local def = RankingEngine.createDefaultProfile(userId, fallbackName)
	if type(raw) ~= "table" then
		return def
	end
	local name = if type(raw.displayName) == "string" and #raw.displayName > 0
		then string.sub(raw.displayName, 1, 48)
		else def.displayName
	local rawScore = if isFiniteNumber(raw.rawScore) then raw.rawScore else def.rawScore
	local deviation = if isFiniteNumber(raw.deviation)
		then math.max(RankingEngine.MIN_RATING_DEVIATION, raw.deviation)
		else def.deviation
	local score = if isFiniteNumber(raw.score) then math.max(0.0, raw.score) else def.score
	local maxScore = if isFiniteNumber(raw.maxScore)
		then math.max(score, raw.maxScore)
		else math.max(score, def.maxScore)
	local racesPlayed = if isFiniteNumber(raw.racesPlayed) then math.max(0, math.floor(raw.racesPlayed)) else 0
	local wins = if isFiniteNumber(raw.wins) then math.max(0, math.floor(raw.wins)) else 0
	local updatedAt = if isFiniteNumber(raw.updatedAt) then math.max(0, math.floor(raw.updatedAt)) else 0
	return {
		userId = def.userId,
		displayName = name,
		rawScore = rawScore,
		score = score,
		maxScore = maxScore,
		deviation = deviation,
		disconnectsHi = sanitizeU32(raw.disconnectsHi),
		disconnectsLo = sanitizeU32(raw.disconnectsLo),
		racesPlayed = racesPlayed,
		wins = wins,
		updatedAt = updatedAt,
	}
end

-- server_lobby.cpp:L2354-L2389
function RankingEngine.isMatchEligible(opts: EligibilityOptions): (boolean, string?, { RaceParticipant })
	local humans: { RaceParticipant } = {}
	for _, p in ipairs(opts.participants) do
		if p.isAI ~= true and isFiniteNumber(p.userId) and p.userId > 0 then
			table.insert(humans, p)
		end
	end
	if not opts.isOnline then
		return false, "OFFLINE_MATCH", humans
	end
	if opts.hasPassword then
		return false, "PRIVATE_LOBBY", humans
	end
	if not opts.isRanked then
		return false, "UNRANKED_SERVER", humans
	end
	if opts.raceType ~= "NORMAL_RACE" and opts.raceType ~= "TIME_TRIAL" then
		return false, "UNRANKED_MODE", humans
	end
	if #humans < 2 then
		return false, "NOT_ENOUGH_PLAYERS", humans
	end
	local anyFinisher = false
	for _, p in ipairs(humans) do
		if not p.isEliminated then
			anyFinisher = true
			break
		end
	end
	if not anyFinisher then
		return false, "ALL_DISCONNECTED", humans
	end
	return true, nil, humans
end

-- ranking.cpp:L283-L288
function RankingEngine.getModeFactor(isTimeTrial: boolean): number
	if isTimeTrial then
		return 1.0
	end
	return 0.75
end

-- ranking.cpp:L294-L305
function RankingEngine.getModeSpread(isTimeTrial: boolean): number
	if isTimeTrial then
		return 1.0
	end
	return 1.25
end

-- ranking.cpp:L314-L317
function RankingEngine.getTimeSpread(timeSec: number): number
	return math.sqrt(120.0 / math.max(timeSec, 0.001))
end

-- ranking.cpp:L324-L327
function RankingEngine.scalingValueForTime(timeSec: number): number
	return math.max(0.0, timeSec) * RankingEngine.BASE_POINTS_PER_SECOND
end

-- ranking.cpp:L335-L347
function RankingEngine.computeH2HResult(player1Time: number, player2Time: number): number
	local maxTime = math.max(player1Time, player2Time)
	local minTime = math.max(math.min(player1Time, player2Time), 0.001)
	local result = (maxTime - minTime) / (minTime / 20.0)
	result = math.min(1.0, 0.5 + result)
	if player2Time <= player1Time then
		result = 1.0 - result
	end
	return result
end

-- ranking.cpp:L388-L419
function RankingEngine.computeDataAccuracy(
	player1Rd: number,
	player2Rd: number,
	player1RawScore: number,
	player2RawScore: number,
	playerCount: number,
	handicapUsed: boolean
): number
	local accuracy = player1Rd / (math.sqrt(player2Rd) * math.sqrt(RankingEngine.MIN_RATING_DEVIATION))
	local strongLower = if player1RawScore > player2RawScore
		then player1RawScore - 350.0 - (player1Rd / 2.0)
		else player2RawScore - 350.0 - (player2Rd / 2.0)
	local weakUpper = if player1RawScore > player2RawScore
		then player2RawScore + 350.0 + (player2Rd / 2.0)
		else player1RawScore + 350.0 + (player1Rd / 2.0)

	if weakUpper < strongLower then
		local diff = (strongLower - weakUpper) / (RankingEngine.BASE_RANKING_POINTS / 2.0)
		local expectedResult = 1.0 / (1.0 + (10.0 ^ diff))
		expectedResult = math.max(0.05, 2.0 * expectedResult)
		accuracy *= expectedResult
	end

	local playerCountModifier = 2.0 / math.sqrt(math.max(1, playerCount))
	accuracy *= playerCountModifier

	if handicapUsed then
		accuracy *= 0.25
	end
	return accuracy
end

-- ranking.cpp:L261-L267
function RankingEngine.disconnectsFloor(disconnectCount: number): number
	if disconnectCount >= 3 then
		local n = disconnectCount - 3
		return (disconnectCount - 2) * RankingEngine.BASE_RD_PER_DISCONNECT
			+ RankingEngine.VAR_RD_PER_DISCONNECT * (n * (n + 1)) / 2.0
	end
	return 0.0
end

-- ranking.cpp:L56-L276
function RankingEngine.computeNewRankings(
	participants: { RaceParticipant },
	isTimeTrial: boolean,
	nowEpochSec: number?
): { PlayerDelta }
	local humans: { RaceParticipant } = {}
	for _, p in ipairs(participants) do
		if p.isAI ~= true and isFiniteNumber(p.userId) and p.userId > 0 then
			table.insert(humans, p)
		end
	end
	local playerCount = #humans
	if playerCount < 2 then
		return {}
	end
	local anyFinisher = false
	local bestFinishTime = math.huge
	for _, p in ipairs(humans) do
		if not p.isEliminated then
			anyFinisher = true
			local t = if isFiniteNumber(p.timeSec) and p.timeSec > 0 then p.timeSec else 0.001
			if t < bestFinishTime then
				bestFinishTime = t
			end
		end
	end
	if not anyFinisher then
		return {}
	end

	local nowTs = if isFiniteNumber(nowEpochSec) then math.floor(nowEpochSec :: number) else os.time()
	local profiles: { RankingProfile } = table.create(playerCount)
	local prevRawScores: { number } = table.create(playerCount)
	local newRawScores: { number } = table.create(playerCount)
	local prevScores: { number } = table.create(playerCount)
	local prevDeviations: { number } = table.create(playerCount)
	local newDeviations: { number } = table.create(playerCount)
	local disconnectCounts: { number } = table.create(playerCount)
	local rawChanges: { number } = table.create(playerCount)
	local times: { number } = table.create(playerCount)
	local eliminated: { boolean } = table.create(playerCount)
	local handicaps: { boolean } = table.create(playerCount)

	for i = 1, playerCount do
		local p = humans[i]
		local prof = RankingEngine.sanitizeProfile(p.profile, p.userId, p.displayName)
		if type(p.displayName) == "string" and #p.displayName > 0 then
			prof.displayName = string.sub(p.displayName, 1, 48)
		end
		profiles[i] = prof
		prevRawScores[i] = prof.rawScore
		newRawScores[i] = prof.rawScore
		prevScores[i] = prof.score
		prevDeviations[i] = prof.deviation
		newDeviations[i] = prof.deviation
		rawChanges[i] = 0.0
		eliminated[i] = p.isEliminated == true
		handicaps[i] = p.handicap == true
		times[i] = if isFiniteNumber(p.timeSec) and p.timeSec > 0 then p.timeSec else 0.001

		-- ranking.cpp:L108-L120
		prof.racesPlayed += 1
		local nextHi, nextLo = shiftDisconnects64(prof.disconnectsHi, prof.disconnectsLo, eliminated[i])
		prof.disconnectsHi = nextHi
		prof.disconnectsLo = nextLo
		disconnectCounts[i] = popcount64(nextHi, nextLo)
	end

	local modeFactor = RankingEngine.getModeFactor(isTimeTrial)
	local modeSpread = RankingEngine.getModeSpread(isTimeTrial)

	-- ranking.cpp:L130-L251
	for i = 1, playerCount do
		local p1Raw = newRawScores[i]
		if handicaps[i] then
			p1Raw -= RankingEngine.HANDICAP_OFFSET
		end
		local p1Rd = prevDeviations[i]

		if eliminated[i] and disconnectCounts[i] >= 3 then
			newDeviations[i] = prevDeviations[i]
				+ RankingEngine.BASE_RD_PER_DISCONNECT
				+ RankingEngine.VAR_RD_PER_DISCONNECT * (disconnectCounts[i] - 3)
		end

		for j = 1, playerCount do
			if i == j or (eliminated[i] and eliminated[j]) then
				continue
			end
			local p2Raw = newRawScores[j]
			if handicaps[j] then
				p2Raw -= RankingEngine.HANDICAP_OFFSET
			end
			local p2Rd = prevDeviations[j]
			local handicapUsed = handicaps[i] or handicaps[j]
			local accuracy = RankingEngine.computeDataAccuracy(p1Rd, p2Rd, p1Raw, p2Raw, playerCount, handicapUsed)

			local t1 = times[i]
			local t2 = times[j]
			local result: number
			if eliminated[i] then
				result = 0.0
				t1 = t2 * 1.2
			elseif eliminated[j] then
				result = 1.0
				t2 = t1 * 1.2
			else
				result = RankingEngine.computeH2HResult(t1, t2)
			end

			local maxTime = math.min(RankingEngine.MAX_SCALING_TIME, math.max(t1, t2))
			local importance = accuracy * modeFactor * RankingEngine.scalingValueForTime(maxTime)
			local diff = p2Raw - p1Raw
			local spread = (RankingEngine.BASE_RANKING_POINTS / 2.0)
				* modeSpread
				* RankingEngine.getTimeSpread(math.min(t1, t2))
			local expectedResult = 1.0 / (1.0 + (10.0 ^ (diff / spread)))

			rawChanges[i] += importance * (result - expectedResult)

			if not eliminated[i] then
				local rdChangeFactor = accuracy * 0.0016
				local rdChange = -prevDeviations[i] * rdChangeFactor
				local upset = math.abs(result - expectedResult)
				if upset > 0.5 then
					local normUpset = math.max(0.02, 2.0 - 2.0 * upset)
					rdChange += RankingEngine.MIN_RATING_DEVIATION * rdChangeFactor / normUpset
				end
				newDeviations[i] += rdChange
			end
		end
	end

	-- ranking.cpp:L254-L275
	local deltas: { PlayerDelta } = table.create(playerCount)
	for i = 1, playerCount do
		local prof = profiles[i]
		local updatedRaw = newRawScores[i] + rawChanges[i]
		if not isFiniteNumber(updatedRaw) then
			updatedRaw = prevRawScores[i]
		end
		prof.rawScore = updatedRaw

		local floor = RankingEngine.MIN_RATING_DEVIATION + RankingEngine.disconnectsFloor(disconnectCounts[i])
		local updatedRd = math.max(newDeviations[i], floor)
		if not isFiniteNumber(updatedRd) then
			updatedRd = prevDeviations[i]
		end
		prof.deviation = updatedRd

		local rawPublicScore = prof.rawScore - 3.0 * updatedRd + 3.0 * RankingEngine.MIN_RATING_DEVIATION
		-- Floor at 0.0 for Roblox OrderedDataStore non-negative integer compatibility (docs/divergences.md).
		local updatedScore = if isFiniteNumber(rawPublicScore) then math.max(0.0, rawPublicScore) else prevScores[i]
		prof.score = updatedScore
		if updatedScore > prof.maxScore then
			prof.maxScore = updatedScore
		end
		if not eliminated[i] and math.abs(times[i] - bestFinishTime) <= 1e-6 then
			prof.wins += 1
		end
		prof.updatedAt = nowTs

		deltas[i] = {
			userId = prof.userId,
			displayName = prof.displayName,
			oldPoints = prevScores[i],
			newPoints = updatedScore,
			delta = updatedScore - prevScores[i],
			oldRawScore = prevRawScores[i],
			newRawScore = prof.rawScore,
			rawDelta = prof.rawScore - prevRawScores[i],
			oldDeviation = prevDeviations[i],
			newDeviation = updatedRd,
			maxPoints = prof.maxScore,
			racesPlayed = prof.racesPlayed,
			wins = prof.wins,
			eliminated = eliminated[i],
			profile = prof,
		}
	end
	return deltas
end

function RankingEngine.displayPoints(score: number): number
	if not isFiniteNumber(score) then
		return 0
	end
	return math.max(0, math.floor(score + 0.5))
end

function RankingEngine.formatRankBadge(rank: number?, points: number): string
	local pts = RankingEngine.displayPoints(points)
	if rank ~= nil and rank > 0 then
		return string.format("#%d • %d pts", math.floor(rank), pts)
	end
	return string.format("%d pts", pts)
end

function RankingEngine.formatCompactPill(rank: number?, points: number): string
	local pts = RankingEngine.displayPoints(points)
	if rank ~= nil and rank > 0 then
		return string.format("#%d • %d", math.floor(rank), pts)
	end
	return string.format("%d pts", pts)
end

function RankingEngine.formatDelta(delta: number): string
	if not isFiniteNumber(delta) then
		return "0"
	end
	local rounded = math.round(delta)
	if rounded > 0 then
		return string.format("+%d", rounded)
	elseif rounded < 0 then
		return string.format("%d", rounded)
	end
	return "0"
end

function RankingEngine.reasonLabel(reason: string?): string
	if reason == "NOT_ENOUGH_PLAYERS" then
		return "Solo / <2 humans"
	elseif reason == "PRIVATE_LOBBY" then
		return "Private lobby"
	elseif reason == "UNRANKED_SERVER" then
		return "Unranked server"
	elseif reason == "UNRANKED_MODE" then
		return "Unranked mode"
	elseif reason == "OFFLINE_MATCH" then
		return "Offline race"
	elseif reason == "ALL_DISCONNECTED" then
		return "All players disconnected"
	end
	return "Unranked"
end

return table.freeze(RankingEngine)
