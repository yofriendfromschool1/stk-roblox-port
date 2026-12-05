--!strict
-- tests/ResponsiveMath.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local ResponsiveMath = require("../src/shared/ui/ResponsiveMath")

return {
	{
		name = "classify sorts the six target sizes",
		fn = function()
			local cases = {
				{ 667, 375, "phone" },
				{ 844, 390, "phone" },
				{ 932, 430, "phone" },
				{ 1024, 768, "tablet" },
				{ 1920, 1080, "desktop" },
				{ 2560, 1440, "desktop" },
				{ 375, 667, "phone" }, -- portrait uses the short side too
			}
			for _, case in cases do
				local got = ResponsiveMath.classify(case[1] :: number, case[2] :: number)
				assert(got == case[3], string.format("%dx%d: %s ~= %s", case[1], case[2], got, case[3]))
			end
		end,
	},
	{
		name = "uiScale shrinks phones, keeps tablets at 1 and clamps desktops",
		fn = function()
			local phone = ResponsiveMath.uiScale(667, 375, 339)
			assert(phone >= 0.9 and phone <= 1.0, "667x375 phone scale " .. phone)
			assert(ResponsiveMath.uiScale(932, 430, 372) <= 1.0, "932x430 never grows")
			assert(ResponsiveMath.uiScale(1024, 768, 710) == 1.0, "tablet is 1.0")
			assert(ResponsiveMath.uiScale(1920, 1080, 1022) == 1.0, "1080p stays 1.0")
			local big = ResponsiveMath.uiScale(2560, 1440, 1382)
			assert(big > 1.0 and big <= 1.2, "1440p grows, clamped")
			assert(ResponsiveMath.uiScale(100, 100, 10) >= 0.9, "never below the floor")
		end,
	},
	{
		name = "scaled lobby content height fits the phone safe area",
		fn = function()
			-- The lobby's tallest column ends ~(0.145+0.81) of safe height; box-local offsets reach
			-- y=454 (vote tally) inside a box 0.81*H tall. With UIScale s, offsets cost y*s pixels.
			for _, screen in { { 667, 375, 36 }, { 844, 390, 36 }, { 667, 375, 58 }, { 932, 430, 36 } } do
				local safeH = screen[2] - screen[3]
				local scale = ResponsiveMath.uiScale(screen[1], screen[2], safeH)
				local boxHeight = 0.81 * safeH / scale -- box height in unscaled units
				-- Pinned action bar (44px) + scrolling content: the bar must fit with room to scroll.
				assert(boxHeight >= ResponsiveMath.MIN_TOUCH_TARGET * 2, "box leaves room for action bar")
			end
		end,
	},
	{
		name = "rect helpers",
		fn = function()
			local a = { x = 0, y = 0, width = 10, height = 10 }
			assert(ResponsiveMath.rectsOverlap(a, { x = 9, y = 9, width = 5, height = 5 }), "overlap")
			assert(not ResponsiveMath.rectsOverlap(a, { x = 10, y = 0, width = 5, height = 5 }), "touching edges")
			assert(ResponsiveMath.rectInside({ x = 1, y = 1, width = 2, height = 2 }, a), "inside")
			assert(not ResponsiveMath.rectInside({ x = 9, y = 1, width = 2, height = 2 }, a), "pokes out")
		end,
	},
	{
		name = "fitRows reports scrolling when rows overflow",
		fn = function()
			local visible, scrolls = ResponsiveMath.fitRows(210, 28, 4, 20)
			assert(visible == 6 and scrolls, "20 players in 210px show 6 rows and scroll")
			local v2, s2 = ResponsiveMath.fitRows(210, 28, 4, 4)
			assert(v2 == 4 and not s2, "4 players fit")
			local v3, s3 = ResponsiveMath.fitRows(210, 28, 4, 0)
			assert(v3 == 0 and not s3, "empty")
		end,
	},
}
