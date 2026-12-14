--!strict
-- src/shared/achievements/BadgeBridge.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roblox BadgeService adapter with the service injected, so it is unit-testable. Uses the async API only
-- (AwardBadgeAsync / CheckUserBadgesAsync); every call is pcall-wrapped and batched to stay inside rate limits.

export type ServiceLike = {
	AwardBadgeAsync: (self: any, userId: number, badgeId: number) -> boolean,
	CheckUserBadgesAsync: (self: any, userId: number, badgeIds: { number }) -> { number },
}

export type Config = {
	service: ServiceLike,
	getBadgeId: (achievementId: string) -> number?,
	wait: ((seconds: number) -> ())?,
	warn: ((message: string) -> ())?,
}

export type Bridge = {
	award: (self: Bridge, userId: number, achievementId: string) -> boolean,
	syncPlayer: (self: Bridge, userId: number, unlockedIds: { string }) -> number,
	[string]: any,
}

local BadgeBridge = {}
BadgeBridge.__index = BadgeBridge

-- CheckUserBadgesAsync accepts at most 10 ids per call; AwardBadgeAsync is spaced out to respect the rate limit.
BadgeBridge.CHECK_BATCH = 10
BadgeBridge.AWARD_SPACING_SEC = 0.35

function BadgeBridge.new(cfg: Config): Bridge
	local self = setmetatable({
		_cfg = cfg,
		_done = {} :: { [number]: { [number]: boolean } }, -- userId -> badgeId -> awarded or owned this session
	}, BadgeBridge)
	return (self :: any) :: Bridge
end

local function remember(self: any, userId: number, badgeId: number)
	local row = self._done[userId]
	if row == nil then
		row = {}
		self._done[userId] = row
	end
	row[badgeId] = true
end

local function pause(self: any)
	local w = self._cfg.wait
	if w ~= nil then
		w(BadgeBridge.AWARD_SPACING_SEC)
	end
end

local function note(self: any, msg: string)
	local w = self._cfg.warn
	if w ~= nil then
		w(msg)
	end
end

-- Award the badge linked to one achievement. Returns true only when this call awarded it. Unconfigured achievements
-- (nil badge id) and badges already handled this session return false without touching BadgeService.
function BadgeBridge.award(self: any, userId: number, achievementId: string): boolean
	local badgeId = self._cfg.getBadgeId(achievementId)
	if badgeId == nil or userId <= 0 then
		return false
	end
	local row = self._done[userId]
	if row ~= nil and row[badgeId] then
		return false
	end
	-- Marked before the call: it yields, and a second caller must not send the same award meanwhile.
	remember(self, userId, badgeId)
	local ok, result = pcall(function()
		return self._cfg.service:AwardBadgeAsync(userId, badgeId)
	end)
	if not ok then
		self._done[userId][badgeId] = nil -- throttled or failed: a later call may try again
		note(self, "[Badges] AwardBadgeAsync failed for " .. achievementId .. ": " .. tostring(result))
		return false
	end
	return result == true
end

-- Retroactive sync: for every unlocked achievement that has a configured badge, ask Roblox which the player already
-- owns (batches of 10) and award only the missing ones. Returns the number newly awarded.
function BadgeBridge.syncPlayer(self: any, userId: number, unlockedIds: { string }): number
	if userId <= 0 then
		return 0
	end
	local wanted: { number } = {}
	local idByBadge: { [number]: string } = {}
	for _, achId in unlockedIds do
		local badgeId = self._cfg.getBadgeId(achId)
		if badgeId ~= nil and idByBadge[badgeId] == nil then
			idByBadge[badgeId] = achId
			table.insert(wanted, badgeId)
		end
	end
	local awarded = 0
	local i = 1
	while i <= #wanted do
		local batch: { number } = {}
		for j = i, math.min(i + BadgeBridge.CHECK_BATCH - 1, #wanted) do
			table.insert(batch, wanted[j])
		end
		i += BadgeBridge.CHECK_BATCH
		local ok, owned = pcall(function()
			return self._cfg.service:CheckUserBadgesAsync(userId, batch)
		end)
		if not ok or type(owned) ~= "table" then
			note(self, "[Badges] CheckUserBadgesAsync failed: " .. tostring(owned))
			pause(self) -- likely throttled: do not send the next batch at once
			continue
		end
		local ownedSet: { [number]: boolean } = {}
		for _, b in owned do
			ownedSet[b] = true
			remember(self, userId, b)
		end
		for _, badgeId in batch do
			if not ownedSet[badgeId] then
				if BadgeBridge.award(self, userId, idByBadge[badgeId]) then
					awarded += 1
				end
				pause(self)
			end
		end
		pause(self)
	end
	return awarded
end

return BadgeBridge
