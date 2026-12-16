--!strict
-- src/shared/vr/VRTuning.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only VR constants. STK 1.5 has no VR mode, so nothing here is ported: every value is an OpenKart comfort or
-- ergonomics choice, logged in docs/divergences.md "VR support". Kept apart from KartTuning so the solver and its
-- upstream citations stay free of non-upstream numbers.

local VRTuning = {}

-- Camera / rig ----------------------------------------------------------------------------------------------------

-- Default Camera.HeadScale while a kart is driven. Roblox: 1 stud = 0.3 m / HeadScale, so 0.3 renders OpenKart's
-- 1 stud ~ 1 m karts at true 1:1 scale (1.0 made karts look 3.3x too small). The player can fine-tune it in Options ->
-- VR (SettingsSchema.VR_HEAD_SCALE_MIN..MAX); VRService.AutomaticScaling is forced Off so Roblox never overrides it.
VRTuning.HEAD_SCALE = 0.30
-- Reference scale: studs in this module's kart-local distances are stated for HeadScale 0.3 (1 stud = 1 m).
VRTuning.REFERENCE_HEAD_SCALE = 0.30
-- Eye position above / ahead of the driver's head bone, kart-local studs (+Y up, -Z forward).
VRTuning.EYE_UP = 0.22
VRTuning.EYE_FORWARD = 0.12 -- ahead of the neck / head centre, never inside the helmet or torso
-- Characterless karts: seat position as a fraction of the kart's length / height (kart-local, -Z forward).
VRTuning.SEAT_HEIGHT_FRACTION = 0.8
VRTuning.SEAT_REAR_FRACTION = 0.06
-- A hidden local head is sunk this far below its rest pose (a skinned mesh cannot be scaled to zero per bone).
VRTuning.LOCAL_HEAD_SINK = 1.1

-- Look back --------------------------------------------------------------------------------------------------------

-- Horizontal angle between the kart's forward vector and the HMD's gaze at which items fire / drop backwards.
VRTuning.LOOK_BACK_ENTER_DEG = 105
-- Hysteresis: once looking back, the flag drops below this angle (keeps a head resting near the limit from flickering).
VRTuning.LOOK_BACK_EXIT_DEG = 95
-- A gaze this close to straight up / down has no usable heading.
VRTuning.LOOK_BACK_MIN_HORIZONTAL = 0.2

-- Steering wheel ---------------------------------------------------------------------------------------------------

-- A hand within this distance of the wheel centre can grab it.
VRTuning.WHEEL_GRAB_RADIUS = 0.75
-- Hand rotation about the wheel axis that gives full steering lock.
VRTuning.WHEEL_LOCK_DEG = 90
VRTuning.WHEEL_DEADZONE_DEG = 3
-- A released wheel returns to centre at this rate (degrees per second).
VRTuning.WHEEL_RETURN_DEG_PER_S = 540
-- Steering wheel tilt toward the driver (degrees from vertical) and its position relative to the seat anchor
-- (kart-local studs) on karts without a wheel of their own.
VRTuning.WHEEL_TILT_DEG = 30
VRTuning.CHARACTERLESS_WHEEL_FORWARD = 0.5
VRTuning.CHARACTERLESS_WHEEL_DOWN = 0.28
VRTuning.CHARACTERLESS_WHEEL_RADIUS = 0.26
-- Haptic click every this many degrees of wheel travel.
VRTuning.WHEEL_DETENT_DEG = 15
-- Thumbstick steering dead zone (same as the gamepad's, InputMapper.GAMEPAD_DEADZONE).
VRTuning.STICK_DEADZONE = 0.2
VRTuning.TRIGGER_THRESHOLD = 0.35

-- Horn pad: a compact disc at the wheel hub, well inside the rim (CHARACTERLESS_WHEEL_RADIUS). Kart-local studs
-- (1 stud ~ 1 m at HeadScale 0.3): radius in the wheel plane, depth toward the driver and behind the hub.
VRTuning.HORN_PAD_RADIUS = 0.1
VRTuning.HORN_PAD_FRONT = 0.14
VRTuning.HORN_PAD_BEHIND = 0.08
-- A hand has to leave the pad by this much more than it entered before it can tap again.
VRTuning.HORN_PAD_EXIT_MARGIN = 0.03
VRTuning.HORN_PAD_COOLDOWN_SECONDS = 0.45

-- Drift -----------------------------------------------------------------------------------------------------------------

-- Steering magnitude (after the dead zone) at which a pressed drift button engages, and how long a press waits for it.
VRTuning.DRIFT_STEER_THRESHOLD = 0.18
VRTuning.DRIFT_BUFFER_SECONDS = 0.25

-- Camera motion ------------------------------------------------------------------------------------------------------

VRTuning.BUMP_MAX_OFFSET = 0.045 -- studs of vertical cockpit travel
VRTuning.BUMP_MAX_PITCH_DEG = 1.4
VRTuning.BUMP_MAX_ROLL_DEG = 1.8
VRTuning.BUMP_STIFFNESS = 90 -- spring (1/s^2)
VRTuning.BUMP_DAMPING = 11 -- damper (1/s)
VRTuning.LANDING_KICK = 0.012 -- studs of dip per stud/s of landing speed, capped by BUMP_MAX_OFFSET
VRTuning.ROUGHNESS_GAIN = 0.0009 -- studs per (stud/s of suspension travel)
VRTuning.LEAN_ROLL_GAIN = 0.035 -- degrees of roll per unit steer * speed fraction
VRTuning.LEAN_PITCH_GAIN = 0.6 -- degrees of pitch per m/s^2 of acceleration (clamped by BUMP_MAX_PITCH_DEG)

-- Haptics ------------------------------------------------------------------------------------------------------------

VRTuning.HAPTIC_UPDATE_HZ = 60
VRTuning.HAPTIC_WHEEL_DETENT = { amplitude = 0.18, duration = 0.03 }
VRTuning.HAPTIC_LANDING = { amplitude = 0.55, duration = 0.12 }
VRTuning.HAPTIC_ITEM_HIT = { amplitude = 1.0, duration = 0.35 }
VRTuning.HAPTIC_HORN = { amplitude = 0.7, duration = 0.08 } -- the hand that tapped the horn pad
VRTuning.HAPTIC_ZIPPER = { amplitude = 0.8, duration = 0.25 }
VRTuning.HAPTIC_DRIFT_LOCK = { amplitude = 0.85, duration = 0.06 } -- crisp tick on the drift hand when it engages
VRTuning.HAPTIC_NITRO_START = { amplitude = 0.5, duration = 0.15 }
VRTuning.HAPTIC_NITRO_HOLD = 0.12 -- steady rumble while nitro burns
VRTuning.HAPTIC_DRIFT_TIER = {
	{ amplitude = 0.22, duration = 0.08 },
	{ amplitude = 0.36, duration = 0.1 },
	{ amplitude = 0.5, duration = 0.12 },
}
VRTuning.HAPTIC_ROUGH_GAIN = 0.0012 -- rumble amplitude per stud/s of suspension travel
VRTuning.HAPTIC_ROUGH_MAX = 0.35

-- Pose replication -----------------------------------------------------------------------------------------------------

VRTuning.POSE_SEND_HZ = 25
VRTuning.POSE_STALE_SECONDS = 1.0 -- a remote pose not refreshed for this long is dropped
VRTuning.POSE_SERVER_MIN_INTERVAL = 1 / 40 -- the server drops packets from one player arriving faster than this
-- Neck and torso limits (degrees): the pelvis and legs never move, so these keep the upper body inside the seat.
VRTuning.HEAD_YAW_LIMIT_DEG = 120
VRTuning.HEAD_PITCH_LIMIT_DEG = 75
VRTuning.HEAD_ROLL_LIMIT_DEG = 45
VRTuning.TORSO_LEAN_LIMIT_DEG = 22
VRTuning.TORSO_TWIST_LIMIT_DEG = 35
VRTuning.TORSO_FOLLOW = 0.4 -- fraction of the head's lean / twist the torso takes
-- Hands are clamped to this box around the seat anchor, kart-local studs ({ min, max } per axis; -Z is forward).
VRTuning.HAND_BOX_MIN = { -1.6, -1.2, -1.8 }
VRTuning.HAND_BOX_MAX = { 1.6, 1.4, 1.2 }

return VRTuning
