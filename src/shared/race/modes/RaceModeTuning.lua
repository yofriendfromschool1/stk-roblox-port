--!strict
-- src/shared/race/modes/RaceModeTuning.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Constants for Follow the Leader, Easter Egg Hunt and Grand Prix (STK 1.5 rev 18627).
-- No magic numbers in the mode modules: every value here cites its upstream origin.

local ItemTuning = require("../../ItemTuning")

local RaceModeTuning = {}

-- ported from data/stk_config.xml:L94-L95 <follow-the-leader intervals="30 20 10" time-per-kart="0"/>
-- (loaded at src/config/stk_config.cpp:L343-L346). The last interval repeats for all remaining karts.
RaceModeTuning.FTL_INTERVALS = table.freeze({ 30, 20, 10 })
RaceModeTuning.FTL_TIME_PER_KART = 0

-- ported from src/modes/follow_the_leader.hpp:L21 LEADER_HIT_TIME (seconds added per leader explosion/rescue)
RaceModeTuning.LEADER_HIT_TIME = 5.0

-- ported from src/modes/follow_the_leader.cpp:L92 (reset) m_is_over_delay = 2.0f
-- (the constructor at :L49 uses 5.0f, but every race start goes through reset(); see docs/decisions.md)
RaceModeTuning.FTL_END_DELAY = 2.0

-- ported from src/modes/follow_the_leader.cpp:L41 setNumLaps(99999)
RaceModeTuning.FTL_LAPS = 99999

-- ported from src/modes/follow_the_leader.cpp:L196 (switchToFastMusic when 3 karts remain)
RaceModeTuning.FTL_FAST_MUSIC_KARTS = 3

-- ported from src/modes/follow_the_leader.cpp:L252-L266 / race_setup_screen.cpp:L225-L227 (minimum 3 karts)
RaceModeTuning.FTL_MIN_KARTS = 3

-- ported from src/karts/controller/skidding_ai.cpp:L2077-L2083 (brake when closer than 2 to the leader)
RaceModeTuning.FTL_BRAKE_LEADER_DISTANCE = 2.0

-- OpenKart follower pacing (not in STK, which only brakes inside FTL_BRAKE_LEADER_DISTANCE; docs/divergences.md).
-- A follower may drive up to leaderSpeed + (gap - holdGapMeters) * closingPerMeter.
RaceModeTuning.FTL_FOLLOW = table.freeze({
	holdGapMeters = 6.0, -- two kart lengths
	closingPerMeter = 1.0, -- (m/s) of closing speed per metre of spare gap
	coastMarginMps = 0.5, -- over the wanted speed by this: lift off
	brakeMarginMps = 3.0, -- over by this: brake
	minSpeedMps = 4.0, -- a follower behind the leader keeps rolling, above the 2 m/s stuck-rescue speed
	brakeMinSpeedMps = 5.0, -- skidding_ai.cpp:L2009-L2015 MIN_SPEED: never brake towards reverse
	noBoostGapMeters = 15.0, -- no nitro or zipper this close behind
	-- Past this gap a follower is no longer held back on the player's account: it rubber-bands as if it were the gap
	-- behind the player (upstream only ever paces against the player, skidding_ai.cpp:L1950-L1961).
	catchUpGapMeters = 30.0,
})

-- ported from src/karts/controller/skidding_ai.cpp:L1945-L1948 (FTL leader: target_overall_distance = 999999.9f)
RaceModeTuning.FTL_LEADER_TARGET_DISTANCE = 999999.9

-- ported from src/karts/controller/skidding_ai.cpp:L2232-L2236 (FTL AI nitro reserve cap)
RaceModeTuning.FTL_NITRO_RESERVE_CAP = 2.0

-- ported from src/states_screens/race_gui.cpp:L460-L466 (timer turns orange <= 3 s, yellow <= 8 s)
RaceModeTuning.FTL_TIMER_ORANGE_SEC = 3.0
RaceModeTuning.FTL_TIMER_YELLOW_SEC = 8.0

-- ported from data/stk_config.xml:L19 m_max_karts = 20 (FTL start slots count back from this)
RaceModeTuning.MAX_KARTS = 20

-- Easter eggs use Item::hitKart with m_distance_2 (src/items/item.cpp:L228, item.hpp:L404-L413): the same
-- squared radius as every other item pickup, with the vertical delta halved.
RaceModeTuning.EGG_DISTANCE_SQUARED = ItemTuning.geometry.DISTANCE_SQUARED
RaceModeTuning.EGG_VERTICAL_SCALE = 0.5

-- ported from data/stk_config.xml:L58-L87 <points points="..."/> (30 entries, added one per kart count)
RaceModeTuning.GP_POINTS = table.freeze({
	0,
	1,
	1,
	2,
	2,
	1,
	3,
	1,
	3,
	4,
	1,
	2,
	5,
	1,
	3,
	6,
	4,
	2,
	7,
	1,
	8,
	1,
	2,
	1,
	9,
	4,
	1,
	10,
	2,
	12,
})

-- Race.Difficulty -> STK difficulty index order (race_manager.hpp DIFFICULTY_FIRST..DIFFICULTY_LAST)
RaceModeTuning.DIFFICULTY_ORDER = table.freeze({ "easy", "medium", "hard", "best" })
RaceModeTuning.DIFFICULTY_TO_STK = table.freeze({
	novice = "easy",
	intermediate = "medium",
	expert = "hard",
	best = "best",
})

return table.freeze(RaceModeTuning)
