--!strict
-- src/shared/track/TrackObjectTuning.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Upstream constants for IPO curves, cannons, animated (kinematic) track objects and movable physics
-- objects. Every value cites the pinned STK 1.5 source (rev 18627 pin, see docs/upstream.md).

local TrackObjectTuning = {}

-- ---------------------------------------------------------------------------------------------
-- IPO curves (src/animations/ipo.cpp, animation_base.cpp)
-- ---------------------------------------------------------------------------------------------
TrackObjectTuning.ipo = table.freeze({
	-- Default frame rate when an <object> has no `fps` attribute (animation_base.cpp:L32-L33).
	DEFAULT_FPS = 25,
	-- Default speed of a LocXYZ curve when `speed` is absent (ipo.cpp:L151-L152).
	DEFAULT_CURVE_SPEED = 30.0,
	-- Bezier -> polyline approximation: stop splitting at this estimated length (ipo.cpp:L231),
	-- recursion limit (ipo.cpp:L224) and Euler steps for the length estimate (ipo.cpp:L261).
	BEZIER_MAX_SEGMENT_LENGTH = 0.2,
	BEZIER_MAX_RECURSION = 6,
	BEZIER_LENGTH_STEPS = 10,
	-- Blender frame 1 is time 0 (ipo.cpp:L113).
	FIRST_FRAME = 1,
})

-- ---------------------------------------------------------------------------------------------
-- Cannons (src/tracks/check_line.cpp, check_cannon.cpp, src/karts/cannon_animation.cpp)
-- ---------------------------------------------------------------------------------------------
TrackObjectTuning.cannon = table.freeze({
	-- Trigger plane band along the road normal: 1 m under / 4 m over the start line (check_line.cpp:L86-L103);
	-- rubber balls test with `ignoreHeight`, which uses 10 m over (check_line.cpp:L108-L120, check_cannon.cpp:L161-L167).
	PLANE_UNDER_M = 1.0,
	PLANE_OVER_M = 4.0,
	PLANE_OVER_IGNORE_HEIGHT_M = 10.0,
	-- Curve time used with t = 0 to define the start-line plane side test (cannon_animation.cpp:L130-L135).
	START_PLANE_PROBE_T = 0.1,
	-- Each tick the kart's up vector moves 5 % toward world up (cannon_animation.cpp:L292-L295).
	UP_BLEND = 0.05,
	-- Steering shifts the lateral line fraction by steer * dt * 2.0 per second (cannon_animation.cpp:L327-L329).
	STEER_FRACTION_RATE = 2.0,
	-- Rubber ball height above the ground decays by this factor per tick (cannon_animation.cpp:L335-L339).
	BALL_HEIGHT_DECAY = 0.95,
	-- OpenKart implementation constants (no upstream value, see docs/divergences.md): the kart keeps the offset it
	-- had from the curve when it entered, so it can end the flight a few cm below the landing surface. Bullet's
	-- wheel rays push it back out; here a probe ray finds the floor and raises the kart to sit 10 cm above it
	-- (a landing 5 cm under a desk top otherwise bounces off the desk lip: Studio replay on olivermath).
	LANDING_PROBE_UP_M = 0.5,
	LANDING_PROBE_DOWN_M = 0.3,
	LANDING_CLEARANCE_M = 0.1,
})

-- ---------------------------------------------------------------------------------------------
-- Movable physics objects and animated obstacles (src/physics/physical_object.cpp, physics.cpp)
-- ---------------------------------------------------------------------------------------------
-- OpenKart-only (docs/divergences.md "Spell Lab"): upstream tests the exact mesh through Bullet. The add-on teleport
-- pads (`on-kart-collision` -> `Kart::teleportExact`) use a generous cylinder so a kart is never "missed".
TrackObjectTuning.teleport = table.freeze({
	-- Metres added to the mesh radius, and above the mesh top / below its base.
	PAD_RADIUS_M = 6.0,
	REACH_ABOVE_M = 8.0,
	REACH_BELOW_M = 3.0,
})

-- OpenKart-only (docs/divergences.md "Spell Lab"): horizontal travel guard for the star discs, as a fraction of radius.
TrackObjectTuning.moverClamp = table.freeze({
	LATERAL_RADIUS_FRACTION = 0.5,
})

TrackObjectTuning.object = table.freeze({
	-- PhysicalObject::Settings defaults (physical_object.cpp:L113-L130): mass 0 makes the body static.
	DEFAULT_MASS = 0.0,
	DEFAULT_FRICTION = 0.5,
	DEFAULT_RESTITUTION = 0.0,
	DEFAULT_LINEAR_DAMPING = 0.0,
	DEFAULT_ANGULAR_DAMPING = 0.5,
	-- Track gravity default (track.cpp:L536).
	GRAVITY = 9.80665,
	-- <network max-moveable-objects> (data/stk_config.xml:L263); once more than this many dynamic
	-- objects have been initialised every later track object is hidden and disabled
	-- (track_object_manager.cpp:L68-L101).
	MAX_MOVEABLE_OBJECTS = 15,
	-- Bullet's btRigidBodyConstructionInfo sleep thresholds (btRigidBody.h:L153-L154) and gDeactivationTime
	-- (btRigidBody.cpp:L25): a body slower than both for 2 s falls asleep.
	LINEAR_SLEEP_SPEED = 0.8,
	SLEEP_TICKS = 240,
	-- OpenKart-only (no upstream value, docs/divergences.md): a movable only starts its 2 s rest timer below
	-- sqrt(0.0625) = 0.25 x the Bullet threshold, i.e. 0.2 m/s, compared as speed^2 against
	-- LINEAR_SLEEP_SPEED^2 * this. Carried over unchanged from the first port of `TrackObjectWorld`.
	SLEEP_SPEED_SQ_FACTOR = 0.0625,
	-- A movable is sent to clients only when position, velocity or spin changed by more than this
	-- (physical_object.cpp:L841-L871).
	NET_SEND_EPSILON = 0.01,
	-- Dynamic bodies spawn half their height above the object origin (physical_object.cpp:L561-L565).
	-- OpenKart-only contact tolerances (no upstream equivalent; Bullet resolves contacts in 3-D):
	-- a kart this far above an object's top is driving over it rather than into it.
	STEP_OVER_CLEARANCE_M = 0.2,
	-- A grounded kart whose origin is within this height band of a mover's top face rides it (the origin rests
	-- about 0.29 m above the ground); the reach pads the broad-phase circle.
	DECK_CARRY_BELOW_M = 0.1,
	DECK_CARRY_ABOVE_M = 0.7,
	DECK_CARRY_REACH_M = 1.0,
	MIN_VERTICAL_OVERLAP_M = 0.05,
	-- Horizontal penetration below this is treated as touching.
	CONTACT_TOLERANCE_M = 0.0,
	-- Ray margin above/below the resting height used for the movable ground test.
	GROUND_RAY_MARGIN_M = 0.25,
	-- OpenKart-only damping (docs/divergences.md, engine limit): Bullet dissipates a hit movable's energy through
	-- tumbling and 3-D contact friction. This solver keeps boxes upright and spheres rolling without slip, so an
	-- untuned hit would skate or roll tens of metres (volcano_island road_close signs, minigolf golf balls).
	-- Impulse an explosion gives a movable (stk_config.xml:L252 `explosion impulse-objects`).
	EXPLOSION_IMPULSE = 500.0,
	-- Horizontal speed a kart impact may give a movable (m/s).
	MAX_IMPACT_SPEED_MPS = 9.0,
	-- OpenKart-only: bodies at or below this mass (kg) skip the cap above. The kart-vs-prop impulse already follows the
	-- mass ratio (`KartSolver.applyObstacleContact`); clamping a light body (gran_paradiso beach balls, mass 5.0,
	-- scene.xml) after the kart gave up its share left the ball slower than the kart, so the kart re-collided every
	-- tick, bled from 22 to ~5 m/s and drove through the ball. Heavier bodies (crates, signs, 15 kg golf balls) keep it.
	LIGHT_BODY_MAX_MASS_KG = 8.0,
	-- Boxes: ground drag = friction * this * g (stand-in for tumbling losses).
	BOX_DRAG_FRICTION_MULT = 3.0,
	-- Spheres: extra constant rolling-resistance deceleration on top of angular damping (m/s^2).
	SPHERE_ROLL_DECEL_MPS2 = 2.0,
})

return table.freeze(TrackObjectTuning)
