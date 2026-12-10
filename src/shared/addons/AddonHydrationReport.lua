--!strict
-- src/shared/addons/AddonHydrationReport.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Tally of what an add-on's Visuals actually hydrated at load time, so the server log always says whether the
-- meshes, props, textures and sky really arrived (OpenKart-original; no STK counterpart).

export type Report = {
	visualsOk: number,
	visualsTotal: number,
	propsOk: number,
	propsTotal: number,
	texturesOk: number,
	texturesTotal: number,
	firstErr: string?,
}

local AddonHydrationReport = {}

function AddonHydrationReport.new(): Report
	return {
		visualsOk = 0,
		visualsTotal = 0,
		propsOk = 0,
		propsTotal = 0,
		texturesOk = 0,
		texturesTotal = 0,
		firstErr = nil,
	}
end

-- Library props / placed objects are named Prop_* or Aux_* by the converter; everything else is track mesh.
function AddonHydrationReport.isProp(name: string): boolean
	return string.sub(name, 1, 5) == "Prop_" or string.sub(name, 1, 4) == "Aux_"
end

-- meshOk: the glb MeshPart was cloned in. wantsTexture: the placeholder named an image; textureOk: it resolved.
function AddonHydrationReport.record(
	report: Report,
	name: string,
	meshOk: boolean,
	wantsTexture: boolean,
	textureOk: boolean,
	err: string?
)
	if AddonHydrationReport.isProp(name) then
		report.propsTotal += 1
		if meshOk then
			report.propsOk += 1
		end
	else
		report.visualsTotal += 1
		if meshOk then
			report.visualsOk += 1
		end
	end
	if wantsTexture then
		report.texturesTotal += 1
		if textureOk then
			report.texturesOk += 1
		end
	end
	if err ~= nil and report.firstErr == nil then
		report.firstErr = err
	end
end

function AddonHydrationReport.format(id: string, revision: any, report: Report, sky: boolean): string
	return string.format(
		"[AddonService] loaded %s rev=%s visuals=%d/%d props=%d/%d textures=%d/%d sky=%s firstErr=%s",
		id,
		tostring(revision),
		report.visualsOk,
		report.visualsTotal,
		report.propsOk,
		report.propsTotal,
		report.texturesOk,
		report.texturesTotal,
		if sky then "yes" else "no",
		report.firstErr or "none"
	)
end

return AddonHydrationReport
