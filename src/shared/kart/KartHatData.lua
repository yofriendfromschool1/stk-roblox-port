--!strict
-- src/shared/kart/KartHatData.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- AUTO-GENERATED from ../stk-assets/karts/*/kart.xml <hat> elements (STK 1.5 rev 18627).
-- ported from src/karts/kart_model.cpp:L234-L246.

local SeasonalHats = require("./SeasonalHats")

local KartHatData = {}

KartHatData.karts = table.freeze({
	["adiumy"] = table.freeze({
		position = table.freeze({ -0.000021, 0.736534, -0.029566 }),
		rotation = table.freeze({ -13.554229, 0.031168, 0.002432 }),
		scale = table.freeze({ 1.228442, 1.228442, 1.228442 }),
		bone = "Head",
	}),
	["amanda"] = table.freeze({
		position = table.freeze({ -0.000000, 0.816800, -0.129318 }),
		rotation = table.freeze({ 2.862415, -0.000008, -0.000002 }),
		scale = table.freeze({ 0.700000, 0.700000, 0.700000 }),
		bone = "Head",
	}),
	["beastie"] = table.freeze({
		position = table.freeze({ -0.000000, 0.804531, -0.181460 }),
		rotation = table.freeze({ 13.300222, -0.000000, 0.000000 }),
		scale = table.freeze({ 0.716809, 0.716809, 0.716809 }),
		bone = "DEF-HEAD",
	}),
	["emule"] = table.freeze({
		position = table.freeze({ 0.000624, 0.716163, -0.078974 }),
		rotation = table.freeze({ 9.158274, -0.000005, 0.000012 }),
		scale = table.freeze({ 1.000000, 1.000000, 1.000000 }),
		bone = "Head",
	}),
	["gavroche"] = table.freeze({
		position = table.freeze({ 0.000000, 0.615823, -0.091768 }),
		rotation = table.freeze({ -13.469466, 0.000000, 0.000000 }),
		scale = table.freeze({ 1.000000, 1.000000, 1.000000 }),
		bone = "Head",
	}),
	["gnu"] = table.freeze({
		position = table.freeze({ 0.003708, 1.084066, -0.035620 }),
		rotation = table.freeze({ 9.833382, -0.466672, 1.279527 }),
		scale = table.freeze({ 1.000000, 1.000000, 1.000000 }),
		bone = "Head",
	}),
	["kiki"] = table.freeze({
		position = table.freeze({ 0.000052, 0.887938, -0.092067 }),
		rotation = table.freeze({ -3.469422, -0.000007, -0.000003 }),
		scale = table.freeze({ 0.621410, 0.621410, 0.621410 }),
		bone = "Head",
	}),
	["konqi"] = table.freeze({
		position = table.freeze({ 0.000000, 0.752611, -0.057084 }),
		rotation = table.freeze({ -3.018598, -0.000000, 0.000000 }),
		scale = table.freeze({ 1.083600, 1.083600, 1.083600 }),
		bone = "DEF-HEAD",
	}),
	["nolok"] = table.freeze({
		position = table.freeze({ -0.015675, 0.643097, 0.036730 }),
		rotation = table.freeze({ -2.207904, -0.000007, -0.000011 }),
		scale = table.freeze({ 1.000000, 1.000000, 1.000000 }),
		bone = "Head",
	}),
	["pidgin"] = table.freeze({
		position = table.freeze({ -0.008356, 0.571420, -0.123584 }),
		rotation = table.freeze({ 2.356898, -0.600481, -0.027335 }),
		scale = table.freeze({ 1.000000, 1.000010, 1.000000 }),
		bone = "Head",
	}),
	["sara_the_wizard"] = table.freeze({
		position = table.freeze({ 0.001154, 0.912441, 0.000260 }),
		rotation = table.freeze({ 3.673096, 0.000335, 1.513430 }),
		scale = table.freeze({ 1.000000, 1.000000, 1.000000 }),
		bone = "Head",
	}),
	["suzanne"] = table.freeze({
		position = table.freeze({ 0.006090, 0.690562, -0.075912 }),
		rotation = table.freeze({ 1.561133, 4.812912, -0.435586 }),
		scale = table.freeze({ 1.000000, 1.000000, 1.000000 }),
		bone = "Head",
	}),
	["tux"] = table.freeze({
		position = table.freeze({ -0.000000, 0.690000, -0.030000 }),
		rotation = table.freeze({ -7.594650, 0.000002, 0.000016 }),
		scale = table.freeze({ 1.000000, 1.000000, 1.000000 }),
		bone = "Head",
	}),
	["wilber"] = table.freeze({
		position = table.freeze({ -0.001583, 0.784978, -0.100542 }),
		rotation = table.freeze({ 22.169512, 0.000008, 0.000011 }),
		scale = table.freeze({ 0.559255, 0.559254, 0.559254 }),
		bone = "Head",
	}),
	["xue"] = table.freeze({
		position = table.freeze({ -0.004588, 0.831128, 0.226894 }),
		rotation = table.freeze({ 6.387587, 0.000001, -0.000004 }),
		scale = table.freeze({ 1.000000, 1.000000, 1.000000 }),
		bone = "head",
	}),
}) :: { [string]: SeasonalHats.HatAnchor }

return KartHatData
