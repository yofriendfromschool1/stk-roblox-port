--!strict
-- src/shared/debug/ArtistDebug.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/config/user_config.hpp:L1407-L1409 (m_artist_debug_mode), src/main.cpp:L1126-L1132 (--check-debug only
-- inside `if (m_artist_debug_mode)`), src/main.cpp:L580-L582, L1620-L1705 (-N / -R / -t / -k / --cutscene) and
-- src/utils/debug.cpp:L1674-L1689 (I / K fly the local player kart) (STK 1.5).
-- Pure rules for OpenKart's Artist Debug mode: the gate behind every artist feature, the multiplayer hard block on
-- flight and the free-fly camera (used by BOTH the client and the server), the camera-watchdog pause, and the Roblox
-- equivalents of STK's quick-launch flags. Zero Roblox API.

local ArtistDebug = {}

-- What a machine knows about the session it is in. The client fills it from ClientSessionState and Players, the
-- server from its own session state; both then ask the same predicates.
export type SessionContext = {
	playMode: string, -- MenuFlow.PlayMode: "SINGLEPLAYER" | "LOCAL_2P" | "ONLINE"
	inLobbySession: boolean, -- an online lobby drives this match
	isReservedServer: boolean, -- hosted (public/private) lobby server
	localP2Active: boolean, -- split-screen second player
	humanPlayerCount: number, -- Players:GetPlayers() on this server
	spectator: boolean?,
}

export type ArtistSettingsLike = {
	artistDebug: { enabled: boolean?, checkDebug: boolean?, trackDebug: boolean? }?,
}

--- Anything that is not a lone human in a plain single-player session is multiplayer: an online lobby, a hosted
--- server, a second local player, another human in the server, or any play mode other than single player.
function ArtistDebug.isMultiplayer(ctx: SessionContext): boolean
	return ctx.playMode ~= "SINGLEPLAYER"
		or ctx.inLobbySession
		or ctx.isReservedServer
		or ctx.localP2Active
		or ctx.humanPlayerCount > 1
end

--- The Artist Debug flags in force (the Check / Track sub-flags are forced off while the mode is off).
function ArtistDebug.effective(
	settings: ArtistSettingsLike?
): { enabled: boolean, checkDebug: boolean, trackDebug: boolean }
	local raw = if settings ~= nil then settings.artistDebug else nil
	if raw == nil or raw.enabled ~= true then
		return { enabled = false, checkDebug = false, trackDebug = false }
	end
	return { enabled = true, checkDebug = raw.checkDebug == true, trackDebug = raw.trackDebug == true }
end

--- True when flight and the free-fly camera may run on this machine: Artist Debug on, a plain solo session, and not
--- a spectator. The client calls this every frame and drops out of flight the moment it turns false.
function ArtistDebug.clientMayFly(settings: ArtistSettingsLike?, ctx: SessionContext): boolean
	if not ArtistDebug.effective(settings).enabled then
		return false
	end
	if ctx.spectator == true then
		return false
	end
	return not ArtistDebug.isMultiplayer(ctx)
end

--- The server's own check, run on every flight input it receives. It does not trust the client: the settings are the
--- server's cached copy of the player's saved settings and the context is the server's own session state.
function ArtistDebug.serverMayFly(settings: ArtistSettingsLike?, ctx: SessionContext): boolean
	if not ArtistDebug.effective(settings).enabled then
		return false
	end
	return not ArtistDebug.isMultiplayer(ctx)
end

--- The vertical flight the server will simulate: the client's request when allowed, otherwise none.
function ArtistDebug.acceptFlyAxis(requested: number?, settings: ArtistSettingsLike?, ctx: SessionContext): number
	if requested == nil or requested == 0 or requested ~= requested then
		return 0
	end
	if not ArtistDebug.serverMayFly(settings, ctx) then
		return 0
	end
	return if requested > 0 then 1 else -1
end

--- The camera watchdog (CameraGuard) may stand down ONLY while a solo Artist Debug free-fly camera is engaged.
function ArtistDebug.watchdogPaused(
	settings: ArtistSettingsLike?,
	ctx: SessionContext,
	freeFlyEngaged: boolean
): boolean
	return freeFlyEngaged and ArtistDebug.clientMayFly(settings, ctx)
end

-- Quick launch -------------------------------------------------------------------------------------------------------

-- Roblox has no command line, so STK's flags (main.cpp:L580-L582, L687) are read from attributes named
-- OpenKartQL_<flag> on Workspace, ReplicatedStorage or the LocalPlayer, and from the Artist Debug menu.
ArtistDebug.QL_ATTRIBUTE_PREFIX = "OpenKartQL_"
ArtistDebug.QL_FLAGS =
	{ "noStartScreen", "raceNow", "trackId", "kartCount", "cutscene", "artistDebug", "checkDebug", "trackDebug" }
-- stk_config.xml max-karts; the server's sanitizer clamps again.
ArtistDebug.MAX_KARTS = 20

export type QuickLaunchRequest = {
	noStartScreen: boolean, -- -N / --no-start-screen: skip the menus (main.cpp:L1698-L1700)
	raceNow: boolean, -- -R / --race-now: also skip ready-set-go (world_status.cpp:L90-L93, L416-L419) (main.cpp:L1701-L1705)
	trackId: string?, -- -t / --track (main.cpp:L1620)
	kartCount: number?, -- -k / --numkarts: karts on the track including the player (main.cpp:L1684-L1696)
	cutscene: string?, -- --cutscene=NAME (main.cpp:L1660-L1669)
}

local function asBool(value: any): boolean
	return value == true
end

local function asString(value: any): string?
	if type(value) == "string" and #value > 0 and #value <= 64 then
		return value
	end
	return nil
end

--- Reads the flags through `get(flagName)`. Returns nil when nothing asks for a quick launch. As in main.cpp, -R and
--- --cutscene imply -N, so every returned request has noStartScreen = true.
function ArtistDebug.readQuickLaunch(get: (string) -> any): QuickLaunchRequest?
	local cutscene = asString(get("cutscene"))
	local raceNow = asBool(get("raceNow"))
	local noStartScreen = asBool(get("noStartScreen")) or raceNow or cutscene ~= nil
	if not noStartScreen then
		return nil
	end
	local kartCount: number? = nil
	local rawCount = get("kartCount")
	if type(rawCount) == "number" and rawCount == rawCount then
		kartCount = math.clamp(math.floor(rawCount), 1, ArtistDebug.MAX_KARTS)
	end
	return {
		noStartScreen = true,
		raceNow = raceNow,
		trackId = asString(get("trackId")) or cutscene,
		kartCount = if cutscene ~= nil then 0 else kartCount, -- a cutscene has no karts (main.cpp:L1665-L1666)
		cutscene = cutscene,
	}
end

--- Quick launch never bypasses multiplayer rules: only a solo session, and only in Studio or with Artist Debug on.
function ArtistDebug.quickLaunchAllowed(isStudio: boolean, settings: ArtistSettingsLike?, ctx: SessionContext): boolean
	if ArtistDebug.isMultiplayer(ctx) then
		return false
	end
	return isStudio or ArtistDebug.effective(settings).enabled
end

--- The START_RACE payload for a request (it goes through the same remote and server sanitizer as the menu's Start
--- button). Fields left nil fall back to MenuFlow's defaults on the server.
function ArtistDebug.buildStartConfig(req: QuickLaunchRequest): { [string]: any }
	local config: { [string]: any } = { playMode = "SINGLEPLAYER", raceType = "NORMAL_RACE" }
	if req.trackId ~= nil then
		config.trackId = req.trackId
	end
	if req.kartCount ~= nil then
		config.aiCount = math.max(0, req.kartCount - 1)
	end
	if req.cutscene ~= nil then
		config.laps = 1
	end
	config.quickLaunch = { raceNow = req.raceNow, cutscene = req.cutscene }
	return config
end

export type ServerQuickLaunch = { raceNow: boolean, cutscene: string? }

--- Server side: validates the payload's `quickLaunch` table. nil (ignore it) unless the session is solo and the player
--- is in Studio or has Artist Debug on. A cutscene preview keeps the track intro, so it never skips it.
function ArtistDebug.serverQuickLaunch(
	raw: any,
	isStudio: boolean,
	settings: ArtistSettingsLike?,
	ctx: SessionContext
): ServerQuickLaunch?
	if type(raw) ~= "table" then
		return nil
	end
	if not ArtistDebug.quickLaunchAllowed(isStudio, settings, ctx) then
		return nil
	end
	local cutscene = asString(raw.cutscene)
	return { raceNow = raw.raceNow == true and cutscene == nil, cutscene = cutscene }
end

return ArtistDebug
