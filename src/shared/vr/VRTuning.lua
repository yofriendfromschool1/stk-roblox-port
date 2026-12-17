--!strict
-- src/shared/vr/VRTuning.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart VR constants that are not settings. Where a value comes from the reference port it cites
-- stk-vr-1.5 (v1.5-vr.1); the rest are Roblox ergonomics choices logged in docs/divergences.md "VR support".

local VRTuning = {}

-- Camera / rig ----------------------------------------------------------------------------------------------------

-- Seat: eye above the driver's head bone, as a fraction of the kart's height (vr_avatar.cpp:L664-L673).
VRTuning.EYE_ABOVE_HEAD_FRACTION = 0.12
-- Default seat without a driver head, from the kart's box (vr_camera.hpp:L43-L51, vr_camera.cpp:L86-L94).
VRTuning.EYE_HEIGHT_FRACTION = 0.80
VRTuning.EYE_REAR_FRACTION = 0.10 -- behind the kart's origin
VRTuning.EYE_MIN_HEIGHT = 0.62
-- A hidden local head is sunk this far below its rest pose (a skinned mesh cannot be scaled to zero per bone).
VRTuning.LOCAL_HEAD_SINK = 1.1

-- Look back ----------------------------------------------------------------------------------------------------------

VRTuning.LOOK_BACK_ENTER_DEG = 115 -- the "Rear fire angle" default
VRTuning.LOOK_BACK_HYSTERESIS_DEG = 8
-- A gaze this close to straight up / down has no usable heading.
VRTuning.LOOK_BACK_MIN_HORIZONTAL = 0.2

-- Drift -----------------------------------------------------------------------------------------------------------------

-- Steering magnitude at which a held drift button engages, and how long a press waits for it.
VRTuning.DRIFT_STEER_THRESHOLD = 0.18
VRTuning.DRIFT_BUFFER_SECONDS = 0.25

-- Pose replication -----------------------------------------------------------------------------------------------------

VRTuning.POSE_SEND_HZ = 25
VRTuning.POSE_STALE_SECONDS = 1.0 -- a remote pose not refreshed for this long is dropped
VRTuning.POSE_SERVER_MIN_INTERVAL = 1 / 40 -- the server drops packets from one player arriving faster than this
VRTuning.POSE_SMOOTH_RATE = 18 -- 1/s: how fast a remote driver follows the newest packet
-- Neck limits (degrees) for the replicated head.
VRTuning.HEAD_YAW_LIMIT_DEG = 120
VRTuning.HEAD_PITCH_LIMIT_DEG = 75
VRTuning.HEAD_ROLL_LIMIT_DEG = 45
VRTuning.WHEEL_MAX_DEG = 270 -- widest "Full lock"
-- Hands are clamped to this box around the seat anchor, kart-local studs ({ min, max } per axis; -Z is forward).
VRTuning.HAND_BOX_MIN = { -1.6, -1.2, -1.8 }
VRTuning.HAND_BOX_MAX = { 1.6, 1.4, 1.2 }

return VRTuning
