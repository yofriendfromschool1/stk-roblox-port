--!strict
-- src/shared/race/modes/ArenaModeTuning.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Constants for 3-Strikes Battle, Free For All, Capture the Flag and Soccer (STK 1.5 rev 18627).
-- No magic numbers in the mode modules: every value here cites its upstream origin.

local ArenaModeTuning = {}

-- ===== Three Strikes Battle (src/modes/three_strikes_battle.cpp) =====
-- reset(): every kart starts with 3 lives; spare tire karts have none (:L112-L120)
ArenaModeTuning.LIVES = 3
-- kartHit(): eliminated when lives < 1 (:L244)
ArenaModeTuning.ELIMINATED_BELOW_LIVES = 1

-- reset(): first spare-tire-kart spawn time by difficulty (:L102-L106)
ArenaModeTuning.STA_FIRST_SPAWN_SECONDS = table.freeze({ best = 40, hard = 30, medium = 25, easy = 20 })
-- spawnSpareTireKarts(): inc_factor / lifespan by difficulty (:L638-L646); `default` is medium
ArenaModeTuning.STA_INC_FACTOR = table.freeze({ best = 0.7, hard = 0.65, easy = 0.6, medium = 0.55 })
ArenaModeTuning.STA_LIFESPAN_SECONDS = table.freeze({ best = 17.5, hard = 21.66, easy = 24.0, medium = 27.5 })
-- spawnSpareTireKarts(): spawn only when ratio = karts_with_1_or_2_lives / (inc_factor * 2) >= 1.5 (:L660-L661)
ArenaModeTuning.STA_MIN_RATIO = 1.5
-- loadCustomModels(): spare tire karts exist only with more than 4 karts on an arena with > 500 nodes,
-- at most floor(karts * 0.8) of them (:L683-L690)
ArenaModeTuning.STA_MIN_KARTS_EXCLUSIVE = 4
ArenaModeTuning.STA_MIN_NODES_EXCLUSIVE = 500
ArenaModeTuning.STA_KART_FRACTION = 0.8
-- SpareTireAI::update: setSlowdown(MS_DECREASE_AI, 0.5) (spare_tire_ai.cpp:L73). OpenKart models the
-- spare tire as a navmesh follower (docs/divergences.md), not a kart: speed = this fraction of
-- OpenKart's AI cruise speed.
ArenaModeTuning.STA_SPEED_FRACTION = 0.5
-- Contact radius for SpareTireAI::crashed (metres). Kart-vs-kart contact distance of two karts
-- (kart length ~ 1.5 m half extent each); OpenKart approximation of the Bullet contact.
ArenaModeTuning.STA_CONTACT_RADIUS_M = 1.8
-- Vertical window for the same contact (metres): the navmesh height-testing range, graph.cpp:L44-L45 (-1 .. 5)
ArenaModeTuning.STA_CONTACT_HEIGHT_M = 3.0
-- A kart with 3 lives gets "You can have at most 3 lives!" (spare_tire_ai.cpp:L147-L151): no life added.
ArenaModeTuning.MAX_LIVES = 3

-- world_with_rank.cpp:L175-L215 getRescuePositionIndex: CLEAR_SPAWN_RANGE2 = 25 (5 m squared)
ArenaModeTuning.CLEAR_SPAWN_RANGE2 = 25

-- ===== Free For All (src/modes/free_for_all.cpp) =====
-- handleScoreInServer :L115-L121: hitter +1; self-hit / unknown hitter -1 (the victim does not lose a point)
ArenaModeTuning.FFA_SCORE_HIT = 1
ArenaModeTuning.FFA_SCORE_SELF_HIT = -1
-- src/network/server_config.hpp:L293-L296 hit-limit default 20 (0 disables the limit)
ArenaModeTuning.FFA_HIT_LIMIT = 20
-- src/network/server_config.hpp:L297-L300 time-limit-ffa default 360 s (online)
ArenaModeTuning.FFA_TIME_LIMIT_ONLINE = 360
-- src/config/user_config.hpp:L445 FFA time limit default 3 min (offline)
ArenaModeTuning.FFA_TIME_LIMIT_OFFLINE = 180
-- FreeForAll::update: eliminated karts rank last (score forced to INT_MIN)
ArenaModeTuning.ELIMINATED_SCORE = -2147483648

-- ===== Capture The Flag (src/modes/capture_the_flag.cpp, ctf_flag.cpp) =====
-- capture_the_flag.cpp:L44 g_capture_length (metres, 3-D distance kart -> flag)
ArenaModeTuning.CTF_CAPTURE_LENGTH = 2.0
-- capture_the_flag.cpp:L45 g_captured_score (kart points for a capture)
ArenaModeTuning.CTF_CAPTURED_SCORE = 10
-- src/race/race_manager.cpp:L137 / src/network/server_config.hpp:L283-L286 flag-return-timeout
ArenaModeTuning.CTF_FLAG_RETURN_SECONDS = 20
-- src/race/race_manager.cpp:L138 / server_config.hpp:L288-L291 flag-deactivated-time
ArenaModeTuning.CTF_FLAG_DEACTIVATED_SECONDS = 3
-- server_config.hpp:L302-L305 capture-limit default 5 (0 = time only)
ArenaModeTuning.CTF_CAPTURE_LIMIT = 5
-- server_config.hpp:L306-L309 time-limit-ctf default 600 s
ArenaModeTuning.CTF_TIME_LIMIT = 600
-- ctf_flag.cpp:L29 g_kart_flag_offset: carried flag offset in the kart frame (x, y, z) in STK axes
ArenaModeTuning.CTF_KART_FLAG_OFFSET = table.freeze({ 0, 0.2, -0.5 })
-- capture_the_flag.cpp:update swatter reset: a squashed kart is moved to its start 8 s after the squash
ArenaModeTuning.CTF_SQUASH_RESET_SECONDS = 8
-- getDroppedFlagTrans :L427-L447: drop-flag ray starts 1 m above the kart and reaches 10000 m down
ArenaModeTuning.CTF_DROP_RAY_UP_M = 1.0
-- capture_the_flag.cpp:L450-L454 team colours
ArenaModeTuning.TEAM_COLOR_RED = table.freeze({ 255, 0, 0 })
ArenaModeTuning.TEAM_COLOR_BLUE = table.freeze({ 0, 0, 255 })

-- ===== Soccer (src/modes/soccer_world.cpp) =====
-- src/config/user_config.hpp:L453-L455 numgoals default 3
ArenaModeTuning.SOCCER_GOALS_TO_WIN = 3
-- src/config/user_config.hpp:L459-L461 soccer-time-limit default 3 minutes
ArenaModeTuning.SOCCER_TIME_LIMIT = 180
-- soccer_world.cpp:L492-L493 / soccer_world.hpp:L243-L247 goal phase length (seconds)
ArenaModeTuning.SOCCER_GOAL_PHASE_SECONDS = 3
-- soccer_world.cpp:L451-L456: karts and ball are reset one TICK before the goal phase ends
ArenaModeTuning.SOCCER_RESET_TICKS_BEFORE_END = 1
-- soccer_world.cpp:L812-L838: off-navmesh ball reset after 2 s, scheduled 2 s ahead
ArenaModeTuning.SOCCER_BALL_OFF_NAVMESH_SECONDS = 2
-- src/tracks/track.cpp:L659-L663 soccer maximum players
ArenaModeTuning.SOCCER_MAX_PLAYERS = 8
-- world.cpp:L1585-L1604 slot rule (1-based pos_index): blue = 1 + 2 * n, red = 2 + 2 * n
ArenaModeTuning.SOCCER_BLUE_FIRST_SLOT = 1
ArenaModeTuning.SOCCER_RED_FIRST_SLOT = 2
ArenaModeTuning.SOCCER_SLOT_STRIDE = 2

-- ===== Ball / puck physics (src/physics/physical_object.cpp, triangle_mesh.cpp, kart.cpp, Bullet) =====
-- physical_object.cpp:L116-L130 Settings::init defaults
ArenaModeTuning.BODY_DEFAULT_FRICTION = 0.5
ArenaModeTuning.BODY_DEFAULT_RESTITUTION = 0.0
ArenaModeTuning.BODY_DEFAULT_ANGULAR_DAMPING = 0.5
-- track.cpp:L536 default gravity (m/s^2); a track.xml `gravity` attribute overrides it
ArenaModeTuning.BALL_GRAVITY = 9.80665
-- triangle_mesh.cpp:L199 the track mesh body has restitution 0.8; Bullet combines restitutions as a product
-- (btManifoldResult::calculateCombinedRestitution)
ArenaModeTuning.TRACK_RESTITUTION = 0.8
-- stk_config.xml:L148 default-track-friction 0.5 (track.xml `friction` overrides); combined friction is also
-- the product of both bodies (btManifoldResult::calculateCombinedFriction)
ArenaModeTuning.TRACK_FRICTION = 0.5
-- kart_characteristics.xml:L133 kart-friction 0.0: a kart contact adds no tangential friction
ArenaModeTuning.KART_FRICTION = 0.0
-- A negative body friction (experimental-plane field 4's puck, -0.3) gives Bullet a friction limit of the wrong sign
-- (btSequentialImpulseConstraintSolver.cpp:L1050-L1051), so each contact pushes the body along its motion by
-- |mu| * normal impulse instead of slowing it. Not applied below MIN_SPEED (a puck at rest stays on its spot). STK has
-- no ceiling; OpenKart stops the push at MAX_SPEED so wall rays cannot be tunnelled (docs/divergences.md).
ArenaModeTuning.NEGATIVE_FRICTION_MIN_SPEED = 0.05
ArenaModeTuning.NEGATIVE_FRICTION_MAX_SPEED = 25.0
-- A kart whose up axis has less +Y than this is riding a wall or ceiling: its ball contact is solved in 3D
ArenaModeTuning.KART_BALL_TILTED_UP_Y = 0.7
-- stk_config.xml:L480 collision restitution="0:1.0 5:1.0 20:0.2" (speed m/s -> restitution), set each frame
-- by kart.cpp:L1454 and linearly interpolated (InterpolationArray)
ArenaModeTuning.KART_RESTITUTION_CURVE = table.freeze({
	table.freeze({ 0.0, 1.0 }),
	table.freeze({ 5.0, 1.0 }),
	table.freeze({ 20.0, 0.2 }),
})
-- Bullet btContactSolverInfo::m_restitutionVelocityThreshold: slower impacts do not bounce
ArenaModeTuning.RESTITUTION_VELOCITY_THRESHOLD = 0.2
-- Bullet sphere inertia (btSphereShape::calculateLocalInertia): I = 0.4 * m * r^2
ArenaModeTuning.SPHERE_INERTIA_FACTOR = 0.4
-- btCylinderShape::calculateLocalInertia: the moment about the cylinder's own axis is m r^2 / 2. The puck's angular
-- factor (0, 1, 0) leaves only this yaw spin, so it is the only inertia the port needs for the puck.
ArenaModeTuning.CYLINDER_AXIS_INERTIA_FACTOR = 0.5
-- Planes closer than this (normals within COPLANAR_MAX_ANGLE_DEG and offsets within COPLANAR_MAX_OFFSET_M) are one
-- contact: the fan of rays often hits the same triangle several times, and Bullet keeps a single manifold point.
ArenaModeTuning.COPLANAR_MAX_ANGLE_DEG = 2.0
ArenaModeTuning.COPLANAR_MAX_OFFSET_M = 0.01
-- stk_config.xml:L147 physics fps = 120: the ball steps at the same fixed rate as the karts
ArenaModeTuning.BALL_STEP_ITERATIONS = 4
-- Contact fan: rays are cast this far beyond the shape support so a body starting in contact is still seen
-- (OpenKart: Bullet's discrete contact margin is 0.04 m; the swept fan replaces it)
ArenaModeTuning.BALL_RAY_MARGIN_M = 0.05
-- soccer_world.hpp:L181-L185 ballNotMoving() is true when a horizontal velocity component is exactly 0 (Bullet
-- sleeping zeroes it at rest); OpenKart has no sleeping, so "at rest" is a horizontal speed below this (m/s)
ArenaModeTuning.BALL_REST_SPEED = 0.05

-- ===== Teams (src/network/remote_kart_info.hpp:L36-L38) =====
ArenaModeTuning.TEAM_RED = 0
ArenaModeTuning.TEAM_BLUE = 1
ArenaModeTuning.TEAM_NONE = -1

-- ===== Arena AI (src/karts/controller/arena_ai.cpp) =====
ArenaModeTuning.AI_OFFROAD_RESCUE_SECONDS = 5 -- :L111
-- Not in STK: a bot that has not left this circle for this long is rescued (docs/divergences.md).
ArenaModeTuning.AI_NO_PROGRESS_SECONDS = 6
ArenaModeTuning.AI_NO_PROGRESS_RADIUS_M = 3.0
ArenaModeTuning.AI_STUCK_SECONDS = 1.5 -- checkIfStuck :L305-L339
ArenaModeTuning.AI_STUCK_SECONDS_EASY = 2.0
ArenaModeTuning.AI_STUCK_SPEED_MPS = 3.0
ArenaModeTuning.AI_UNSTUCK_BRAKE_SECONDS = 1.0 -- gettingUnstuck :L404
ArenaModeTuning.AI_UTURN_MAX_SECONDS = 1.5 -- :L367-L390
ArenaModeTuning.AI_UTURN_END_ANGLE = 0.2
ArenaModeTuning.AI_BRAKE_MIN_SPEED = 5.0 -- configSpeed :L341-L364
ArenaModeTuning.AI_EASY_HANDICAP = 0.7
-- Not in STK: a target inside the kart's turning circle is reached by backing up first, instead of orbiting it
-- (docs/divergences.md). Speed below which the kart reverses (configSpeed's MIN_SPEED, :L341-L364), the margin over
-- the tightest circle at which it drives forward again, and the longest one backing move.
ArenaModeTuning.AI_BACKUP_SPEED_MPS = 5.0
ArenaModeTuning.AI_BACKUP_CLEAR_FACTOR = 1.3
ArenaModeTuning.AI_BACKUP_MAX_SECONDS = 1.0
ArenaModeTuning.AI_BACKUP_COOLDOWN_SECONDS = 1.0
ArenaModeTuning.AI_BACKUP_ORBIT_SECONDS = 2.5 -- circling another kart for this long before backing off from it
ArenaModeTuning.AI_NITRO_MIN_SPEED = 15.0 -- :L147-L151
ArenaModeTuning.AI_NITRO_MIN_TURN_RADIUS = 30.0
-- The same two gates for an urgent CTF objective (CtfAI; not in STK, docs/divergences.md)
ArenaModeTuning.CTF_AI_RESCUE_LEVEL_M = 30.0 -- CTF bots are rescued to a start this close in height to the flags
ArenaModeTuning.AI_URGENT_NITRO_MIN_SPEED = 8.0
ArenaModeTuning.AI_URGENT_NITRO_MIN_TURN_RADIUS = 20.0
ArenaModeTuning.AI_TURN_TRIANGLE_TOLERANCE = 0.1 -- updateAimingPosition :L173-L244
ArenaModeTuning.AI_PATH_LOOKAHEAD_NODES = 6 -- determinePath :L657-L716
ArenaModeTuning.AI_SKID_MAX_DISTANCE = 10.0 -- doSkiddingTest :L635-L650
ArenaModeTuning.AI_SKID_MIN_ANGLE = 0.15
ArenaModeTuning.AI_PERFECT_AIM_ANGLE = 0.2 -- useItems :L443
ArenaModeTuning.AI_ITEM_DISTANCE_SCALE = 0.8 -- :L440
ArenaModeTuning.AI_MIN_BUBBLE_TIME = 2.0 -- :L435

-- ===== Soccer AI (src/karts/controller/soccer_ai.cpp) =====
ArenaModeTuning.SOCCER_AI_PATH_DISTANCE = 10.0 -- determineBallAimingPosition :L238
ArenaModeTuning.SOCCER_AI_ROTATE_SLOPE_STEP = math.pi / 6 -- rotateSlope :L476-L491

-- ===== Rescue positions =====
-- three_strikes: a non-automatic rescue counts as a hit (rescue_animation.cpp:L79-L82)
ArenaModeTuning.RESCUE_COUNTS_AS_HIT = true

-- Server tick rate shared with FixedStep (src/shared/sim/FixedStep.lua, main_loop.cpp:L460-L463)
ArenaModeTuning.TICKS_PER_SECOND = 120

return table.freeze(ArenaModeTuning)
