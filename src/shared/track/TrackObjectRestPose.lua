--!strict
-- src/shared/track/TrackObjectRestPose.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/animations/three_d_animation.cpp:L86-L135, src/tracks/track_object_presentation.cpp (STK 1.5)
-- Remembers each animated part's scene-file rest pose the first time the part is seen. STK scene nodes always
-- start from their authored pose; the Roblox port moves the same MeshParts client-side every frame, so a later
-- re-collect (race restart on an unchanged track model) must not re-read the part's current, animated CFrame.
-- Generic over the part type (no Roblox API) so Lune tests can use plain tables.

local TrackObjectRestPose = {}

export type Cache = { [any]: any }

function TrackObjectRestPose.create(): Cache
	-- Strong keys on purpose: Roblox may collect the Luau wrapper of a live Instance from a weak table, and a
	-- re-collect would then bake the animated pose in as the rest pose. The caller drops the cache with its model.
	return {}
end

--- Returns the rest data stored for `part`, calling `capture()` only on the first sight of that part instance.
function TrackObjectRestPose.remember<T>(cache: Cache, part: any, capture: () -> T): T
	local stored = cache[part]
	if stored == nil then
		stored = capture()
		cache[part] = stored
	end
	return stored :: T
end

return table.freeze(TrackObjectRestPose)
