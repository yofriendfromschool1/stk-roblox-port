--!strict
-- src/shared/addons/AddonKartPreview.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure logic of the Kart Select 3D preview for add-on karts (zero Roblox API, unit-tested in tests/Addons.spec.luau).
--
-- An add-on kart's mesh template only exists once the server has streamed the add-on in (AddonService
-- `PrepareAddon` -> ReplicatedStorage.Assets.Karts.<id> with `MeshesHydrated`). The preview therefore shows the stock
-- Tux as a *temporary* placeholder, asks the server to hydrate the add-on kart (retrying the server's request
-- cooldown) and swaps the real model in as soon as it has replicated. Tux never stays up once the add-on model exists.

local AddonKartPreview = {}

AddonKartPreview.PLACEHOLDER_ID = "tux"
AddonKartPreview.ID_PREFIX = "addon_"
AddonKartPreview.MAX_ATTEMPTS = 4
AddonKartPreview.RETRY_SECONDS = 1.6 -- AddonService PREPARE_COOLDOWN_SECONDS (1.5) plus a margin
AddonKartPreview.TEMPLATE_TIMEOUT_SECONDS = 8
AddonKartPreview.POLL_SECONDS = 0.2

export type Deps = {
	-- True once the kart's template is present and carries its hydrated meshes.
	isHydrated: (kartId: string) -> boolean,
	-- AddonClient.prepare: yields; (ok, reason).
	prepare: (kartId: string) -> (boolean, string?),
	wait: (seconds: number) -> (),
	-- False once the player moved on to another kart (the result is then discarded).
	isCurrent: () -> boolean,
}

function AddonKartPreview.isAddonKart(kartId: string): boolean
	return string.sub(kartId, 1, #AddonKartPreview.ID_PREFIX) == AddonKartPreview.ID_PREFIX
end

-- Which template to put on the turntable right now: the kart's own once hydrated, else (add-ons only) Tux.
function AddonKartPreview.initialShowId(kartId: string, hydrated: boolean): string
	if hydrated or not AddonKartPreview.isAddonKart(kartId) then
		return kartId
	end
	return AddonKartPreview.PLACEHOLDER_ID
end

-- Yields. True when `kartId`'s hydrated template is available for the preview.
function AddonKartPreview.hydrate(deps: Deps, kartId: string): boolean
	if deps.isHydrated(kartId) then
		return true
	end
	if not AddonKartPreview.isAddonKart(kartId) then
		return false
	end
	local prepared = false
	for _ = 1, AddonKartPreview.MAX_ATTEMPTS do
		if not deps.isCurrent() then
			return false
		end
		local ok, reason = deps.prepare(kartId)
		if ok then
			prepared = true
			break
		end
		if reason ~= "slow down" then
			return false
		end
		deps.wait(AddonKartPreview.RETRY_SECONDS)
	end
	if not prepared then
		return false
	end
	local waited = 0.0
	while not deps.isHydrated(kartId) do
		if waited >= AddonKartPreview.TEMPLATE_TIMEOUT_SECONDS or not deps.isCurrent() then
			return false
		end
		deps.wait(AddonKartPreview.POLL_SECONDS)
		waited += AddonKartPreview.POLL_SECONDS
	end
	return true
end

return AddonKartPreview
