extends Node3D
## Randomizes the visual appearance of an NPC each time randomize_appearance() is called.
## Picks gender, a random hairstyle, hair color, and per-surface clothing color — giving
## virtually unlimited unique customer looks from the same base mesh + attribute GLBs.

## When non-zero, randomize_appearance() uses this seed for deterministic
## results across all peers (multiplayer sync). Set before _ready().
var appearance_seed: int = 0

# ── Animation speed controls (editable per-instance in the Inspector) ──────────
@export_group("Animation Speeds")
@export var walk_speed: float = 1.0
@export var idle_speed: float = 1.0
@export var idle_alt_speed: float = 1.0 # Idle_001
@export var look_around_speed: float = 1.0
@export var talk_speed: float = 1.0

# ── Eye look-at ─────────────────────────────────────────────────────────────────
@export_group("Eye Look-At")
## How close the player must be (in world units) for NPCs to track them.
@export var eye_look_range: float = 6.0
## Maximum eye rotation in degrees.
@export var eye_look_max_deg: float = 22.0
## How quickly the eyes lerp to their target rotation (higher = snappier).
@export var eye_look_speed: float = 6.0

const HAIR_COLORS: Array[Color] = [
	Color(0.08, 0.04, 0.01), # black
	Color(0.18, 0.09, 0.03), # dark brown
	Color(0.42, 0.25, 0.08), # medium brown
	Color(0.65, 0.45, 0.15), # light brown
	Color(0.88, 0.74, 0.28), # blonde
	Color(0.72, 0.20, 0.05), # auburn / red
	Color(0.55, 0.55, 0.55), # grey
	Color(0.92, 0.92, 0.90), # white / silver
]

## Named palettes matching the names used in npc_roster.txt — a roster
## line can reference any of these keys.
const HAIR_COLOR_MAP: Dictionary = {
	"black": Color(0.08, 0.04, 0.01),
	"dark_brown": Color(0.18, 0.09, 0.03),
	"brown": Color(0.42, 0.25, 0.08),
	"light_brown": Color(0.65, 0.45, 0.15),
	"blonde": Color(0.88, 0.74, 0.28),
	"auburn": Color(0.72, 0.20, 0.05),
	"ginger": Color(0.85, 0.35, 0.05),
	"grey": Color(0.55, 0.55, 0.55),
	"white": Color(0.92, 0.92, 0.90),
}

## Fat system: fat_npc.tscn is the hand-authored "max fat" skeleton —
## every bone's authored pose scale there is the target at fat=1.0,
## and an NPC's fat value lerps between default (1.0) and that target.
## Retweaking the fat_npc scene automatically updates every NPC.
const FAT_SCENE_PATH := "res://scenes/customer/fat_npc.tscn"
const BoneScaler := preload("res://scripts/npc/npc_bone_scaler.gd")

## bone_name -> authored fat pose scale, loaded once from fat_npc.tscn.
static var _fat_scales: Dictionary = { }
## "man"/"woman" -> accessory_name -> authored fat transform, loaded once
## from fat_npc.tscn alongside the bone scales.
static var _fat_accessories: Dictionary = { }
static var _fat_loaded := false
## This instance's default (fat=0) accessory transforms, captured lazily so
## re-applying appearance can't drift. gender/name -> Transform3D.
var _base_accessory_transforms: Dictionary = { }
## Cross-gender hair clone (roster "f<n>"/"m<n>" specs) — freed and rebuilt
## on every apply_appearance call.
var _cross_hair: Node3D = null

const SKIN_COLOR_MAP: Dictionary = {
	"pale": Color(0.97, 0.86, 0.73),
	"fair": Color(0.92, 0.75, 0.60),
	"tan": Color(0.78, 0.58, 0.40),
	"olive": Color(0.70, 0.54, 0.38),
	"brown": Color(0.48, 0.33, 0.21),
	"dark": Color(0.29, 0.19, 0.13),
	# Special skins for specific roster NPCs (not human tones).
	"orange": Color(0.95, 0.55, 0.15),
	"blue": Color(0.25, 0.45, 0.95),
	"green": Color(0.42, 0.65, 0.25),
}

const CLOTH_COLOR_MAP: Dictionary = {
	"red": Color(0.80, 0.20, 0.20),
	"blue": Color(0.20, 0.40, 0.85),
	"green": Color(0.15, 0.55, 0.20),
	"yellow": Color(0.85, 0.75, 0.10),
	"purple": Color(0.55, 0.10, 0.55),
	"orange": Color(0.95, 0.50, 0.05),
	"charcoal": Color(0.20, 0.20, 0.22),
	"black": Color(0.05, 0.05, 0.06),
	"brown": Color(0.40, 0.25, 0.12),
	"grey": Color(0.88, 0.88, 0.88),
	"white": Color(0.95, 0.95, 0.95),
	"tan": Color(0.72, 0.48, 0.28),
	"teal": Color(0.05, 0.32, 0.35),
	"maroon": Color(0.60, 0.15, 0.10),
	"navy": Color(0.10, 0.22, 0.45),
	"pink": Color(0.85, 0.40, 0.55),
	"sky": Color(0.25, 0.55, 0.75),
	"lime": Color(0.40, 0.70, 0.30),
}

const CLOTHING_COLORS: Array[Color] = [
	Color(0.80, 0.20, 0.20), # red
	Color(0.20, 0.40, 0.85), # blue
	Color(0.15, 0.55, 0.20), # green
	Color(0.85, 0.75, 0.10), # yellow
	Color(0.55, 0.10, 0.55), # purple
	Color(0.95, 0.50, 0.05), # orange
	Color(0.20, 0.20, 0.22), # charcoal
	Color(0.88, 0.88, 0.88), # light grey
	Color(0.72, 0.48, 0.28), # tan / khaki
	Color(0.05, 0.32, 0.35), # teal
	Color(0.60, 0.15, 0.10), # maroon
	Color(0.10, 0.22, 0.45), # navy
	Color(0.85, 0.40, 0.55), # pink
	Color(0.25, 0.55, 0.75), # sky blue
	Color(0.40, 0.70, 0.30), # lime green
]

## Mesh surface names that represent individual clothing pieces.
## Each matching surface gets its own independently-picked random color.
const CLOTHING_SURFACES: Array[String] = [
	"pants",
	"shirt",
	"top",
	"dress",
	"skirt",
	"jacket",
	"shorts",
	"blouse",
	"trousers",
	"suit",
	"coat",
	"sweater",
	"pullover",
	"shoes",
]

## Set by randomize_appearance() — drives voice pitch for dialogue SFX.
var is_female: bool = false
## This NPC's personal voice pitch — picked once from the same seed so
## every dialogue line sounds like the same voice on all peers.
var voice_pitch: float = 1.0

@onready var _man: Node3D = $man
@onready var _woman: Node3D = $woman
@onready var _newman: Node3D = $newman
@onready var _man_mesh: MeshInstance3D = $man/Armature/Skeleton3D/MaleMesh
@onready var _woman_mesh: MeshInstance3D = $woman/Armature/Skeleton3D/FemaleMesh
@onready var _man_hairs: Node3D = $man/Armature/Skeleton3D/Head/Hairstyles
@onready var _woman_hairs: Node3D = $woman/Armature/Skeleton3D/Head/Hairstyles
@onready var _man_accessories: Node3D = $man/Armature/Skeleton3D/Head/Accessories
@onready var _woman_accessories: Node3D = $woman/Armature/Skeleton3D/Head/Accessories
@onready var _man_anim: AnimationPlayer = $man/AnimationPlayer
@onready var _woman_anim: AnimationPlayer = $woman/AnimationPlayer
@onready var _newman_anim: AnimationPlayer = $newman/AnimationPlayer
@onready var _man_left_eye: MeshInstance3D = $man/Armature/Skeleton3D/Head/LeftEyeMale
@onready var _man_right_eye: MeshInstance3D = $man/Armature/Skeleton3D/Head/RightEyeMale
@onready var _man_head: Node3D = $man/Armature/Skeleton3D/Head
@onready var _man_left_marker: Marker3D = $man/Armature/Skeleton3D/Head/LeftEyeMale/Marker3D
@onready var _man_right_marker: Marker3D = $man/Armature/Skeleton3D/Head/RightEyeMale/Marker3D
@onready var _woman_left_eye: MeshInstance3D = $woman/Armature/Skeleton3D/Head/LeftEyeFemale
@onready var _woman_right_eye: MeshInstance3D = $woman/Armature/Skeleton3D/Head/RightEyeFemale
@onready var _woman_head: Node3D = $woman/Armature/Skeleton3D/Head
@onready var _woman_left_marker: Marker3D = $woman/Armature/Skeleton3D/Head/LeftEyeFemale/Marker3D
@onready var _woman_right_marker: Marker3D = $woman/Armature/Skeleton3D/Head/RightEyeFemale/Marker3D


func _ready() -> void:
	_base_scale_y = scale.y
	_check_timer = randf() * 0.2
	_eye_update_timer = randf() * _EYE_UPDATE_INTERVAL
	_disable_cast_shadows()
	_copy_extra_animations()
	# Hide the newman node — it's only used as an animation source.
	if _newman:
		_newman.visible = false
	_setup_visibility_lod()


## Pauses bone animation and eye tracking while this peer can't see the NPC —
## purely local/visual, so host AI and other peers' views are unaffected.
func _setup_visibility_lod() -> void:
	var notifier := VisibleOnScreenNotifier3D.new()
	notifier.aabb = AABB(Vector3(-0.5, 0.0, -0.5), Vector3(1.0, 2.0, 1.0))
	add_child(notifier)
	notifier.screen_entered.connect(_on_screen_visibility_changed.bind(true))
	notifier.screen_exited.connect(_on_screen_visibility_changed.bind(false))
	# The signals only fire on transitions — NPCs spawning offscreen would
	# keep animating forever, so seed the initial state after a frame.
	_apply_visibility_lod_state.call_deferred(notifier)


func _apply_visibility_lod_state(notifier: VisibleOnScreenNotifier3D) -> void:
	if is_instance_valid(notifier):
		_on_screen_visibility_changed(notifier.is_on_screen())


func _on_screen_visibility_changed(on_screen: bool) -> void:
	if _active_anim != null:
		# play() calls while paused still set assigned_animation, so the
		# correct clip resumes when the NPC comes back on screen.
		_active_anim.playback_active = on_screen
	set_process(on_screen)


func _disable_cast_shadows() -> void:
	## NPCs are small and numerous; shadows from every mesh tank the shadow-map pass.
	for node: Node in find_children("*", "GeometryInstance3D", true, false):
		var gi := node as GeometryInstance3D
		if gi:
			gi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF


## Copy animations (Crouch, Fall, etc.) from the newman AnimationPlayer
## into both man and woman AnimationPlayers. The newman node is added to
## the scene as a local copy of newman.glb (which has all animations).
## Existing animations are not overwritten.
func _copy_extra_animations() -> void:
	if _newman_anim == null:
		return
	for lib_name in _newman_anim.get_animation_library_list():
		var src_lib := _newman_anim.get_animation_library(lib_name)
		for anim_name in src_lib.get_animation_list():
			if anim_name == &"RESET":
				continue
			var anim := src_lib.get_animation(anim_name)
			if anim == null:
				continue
			_merge_anim(_man_anim, anim_name, anim)
			_merge_anim(_woman_anim, anim_name, anim)


func _merge_anim(player: AnimationPlayer, anim_name: String, anim: Animation) -> void:
	if player == null:
		return
	if player.has_animation(anim_name):
		return # Don't overwrite existing (Walk, Idle, Talk already work)
	var lib := player.get_animation_library("")
	lib.add_animation(anim_name, anim.duplicate())


const _EYE_SCALE := 0.30564013

var _active_anim: AnimationPlayer = null

var anim_player: AnimationPlayer:
	get:
		return _active_anim
var _left_eye: MeshInstance3D = null
var _right_eye: MeshInstance3D = null
var _left_marker: Marker3D = null
var _right_marker: Marker3D = null
# Marker direction in eye-LOCAL space, captured once — stable regardless of eye rotation.
var _left_rest_dir := Vector3.ZERO
var _right_rest_dir := Vector3.ZERO
var _eye_rot_l := Quaternion.IDENTITY
var _eye_rot_r := Quaternion.IDENTITY
var _player_cache: Node3D = null
var _camera_cache: Camera3D = null
var _is_near_player: bool = false
var _check_timer: float = 0.0
var _eye_update_timer: float = 0.0
## Authored scene scale — captured in _ready so roster height is a
## multiplier on it (NPCBody imports ~11x oversize, scene compensates).
var _base_scale_y: float = -1.0
const _EYE_UPDATE_INTERVAL: float = 0.05


func _get_player_camera() -> Camera3D:
	if _camera_cache and is_instance_valid(_camera_cache):
		return _camera_cache
	if _player_cache == null:
		return null
	_camera_cache = _player_cache.find_child("Camera3D", true, false) as Camera3D
	return _camera_cache


func _ensure_player() -> bool:
	if _player_cache and is_instance_valid(_player_cache):
		return true
	if get_tree().current_scene == null:
		return false
	_player_cache = WorldSync.get_local_player() as Node3D
	_camera_cache = null
	return _player_cache != null


func _is_player_near() -> bool:
	if not _ensure_player():
		return true
	return global_position.distance_to(_player_cache.global_position) <= 25.0


func randomize_appearance() -> void:
	# Use a seeded RNG if appearance_seed is set (multiplayer sync).
	var rng := RandomNumberGenerator.new()
	if appearance_seed != 0:
		rng.seed = appearance_seed
	else:
		rng.randomize()
	var male := rng.randi() % 2 == 0
	is_female = not male
	# One consistent pitch per NPC — seeded so all peers agree.
	voice_pitch = (1.45 if is_female else 1.0) + rng.randf_range(-0.08, 0.08)
	_man.visible = male
	_woman.visible = not male
	_active_anim = _man_anim if male else _woman_anim
	_left_eye = _man_left_eye if male else _woman_left_eye
	_right_eye = _man_right_eye if male else _woman_right_eye
	_left_marker = _man_left_marker if male else _woman_left_marker
	_right_marker = _man_right_marker if male else _woman_right_marker
	# Capture forward direction in eye-local space from the marker's local position.
	# This is stable — it doesn't change when the eye mesh rotates.
	_left_rest_dir = (
		_left_marker.position.normalized()
		if _left_marker.position.length() > 0.001
		else Vector3(0, 0, 1)
	)
	_right_rest_dir = (
		_right_marker.position.normalized()
		if _right_marker.position.length() > 0.001
		else Vector3(0, 0, 1)
	)
	_eye_rot_l = Quaternion.IDENTITY
	_eye_rot_r = Quaternion.IDENTITY

	var hairs: Node3D = _man_hairs if male else _woman_hairs
	var body: MeshInstance3D = _man_mesh if male else _woman_mesh

	_pick_hair_seeded(hairs, HAIR_COLORS[rng.randi() % HAIR_COLORS.size()], rng)
	_tint_clothing_seeded(body, rng)


## Shorten the body and enlarge the head so the NPC reads as a kid
## (player-style proportions). Skin is untouched — assistants call this
## after randomize_appearance().
func apply_kid_proportions(height_mult: float = 0.8, head_mult: float = 1.18) -> void:
	if _base_scale_y < 0.0:
		_base_scale_y = scale.y
	scale.y = _base_scale_y * clampf(height_mult, 0.6, 1.0)
	_apply_body_bones(0.0, clampf(head_mult, 0.85, 1.25))


func play_anim(anim_name: String) -> void:
	if _active_anim == null:
		return
	if not _active_anim.has_animation(anim_name):
		return
	# Don't restart the same animation — prevents glitchy restarts on
	# clients when state sync RPCs arrive repeatedly.
	if _active_anim.assigned_animation == anim_name and _active_anim.is_playing():
		return
	var anim := _active_anim.get_animation(anim_name)
	if anim:
		# Talk and Fall play once, everything else loops
		if anim_name == "Talk" or anim_name == "Fall":
			anim.loop_mode = Animation.LOOP_NONE
		else:
			anim.loop_mode = Animation.LOOP_LINEAR
	# Apply per-animation speed from exported parameters.
	var speed_map := {
		"Walk": walk_speed,
		"Idle": idle_speed,
		"Idle_001": idle_alt_speed,
		"LookAround": look_around_speed,
		"Talk": talk_speed,
	}
	_active_anim.speed_scale = speed_map.get(anim_name, 1.0)
	_active_anim.play(anim_name)


## Play an animation once with a crossfade blend, then it stops on the
## last frame. Used for Fall (ragdoll) — plays once at 2x speed, holds
## last frame. Minimal blend for snappy start.
func play_anim_once(anim_name: String, blend: float = 0.05) -> void:
	if _active_anim == null:
		return
	if not _active_anim.has_animation(anim_name):
		return
	var anim := _active_anim.get_animation(anim_name)
	if anim:
		anim.loop_mode = Animation.LOOP_NONE
	_active_anim.speed_scale = 2.0
	_active_anim.play(anim_name, blend)


## Play an animation in reverse with a crossfade blend. Used to recover
## from Fall — plays Fall backwards so the NPC gets back up smoothly.
func play_anim_reverse(anim_name: String, blend: float = 0.3) -> void:
	if _active_anim == null:
		return
	if not _active_anim.has_animation(anim_name):
		return
	var anim := _active_anim.get_animation(anim_name)
	if anim:
		anim.loop_mode = Animation.LOOP_NONE
	_active_anim.speed_scale = 1.0
	_active_anim.play_backwards(anim_name, blend)


## Get the length of an animation, or 0 if it doesn't exist.
func get_anim_length(anim_name: String) -> float:
	if _active_anim == null or not _active_anim.has_animation(anim_name):
		return 0.0
	return _active_anim.get_animation(anim_name).length


## Crossfade from the current animation to a new one with blending.
func play_anim_blend(anim_name: String, blend: float = 0.3) -> void:
	if _active_anim == null:
		return
	if not _active_anim.has_animation(anim_name):
		return
	var anim := _active_anim.get_animation(anim_name)
	if anim:
		if anim_name == "Talk" or anim_name == "Fall":
			anim.loop_mode = Animation.LOOP_NONE
		else:
			anim.loop_mode = Animation.LOOP_LINEAR
	var speed_map := {
		"Walk": walk_speed,
		"Idle": idle_speed,
		"Idle_001": idle_alt_speed,
		"LookAround": look_around_speed,
		"Talk": talk_speed,
	}
	_active_anim.speed_scale = speed_map.get(anim_name, 1.0)
	_active_anim.play(anim_name, blend)


func pause_anim() -> void:
	if _active_anim != null:
		_active_anim.playback_active = false


func resume_anim(anim_name: String = "Walk") -> void:
	if _active_anim == null:
		return
	if _active_anim.assigned_animation != anim_name:
		_active_anim.play(anim_name)
	_active_anim.playback_active = true


func get_active_skeleton() -> Skeleton3D:
	if _man.visible:
		return $man/Armature/Skeleton3D as Skeleton3D
	return $woman/Armature/Skeleton3D as Skeleton3D


func get_cash_point_name() -> String:
	return "CashPoint" if _man.visible else "CashPoint2"


func get_hand_global_pos(hand_name: String = "Hand.L") -> Vector3:
	var skel := get_active_skeleton()
	if skel == null:
		return global_position
	var idx := skel.find_bone(hand_name)
	if idx < 0:
		return global_position
	return skel.to_global(skel.get_bone_global_pose(idx).origin)


func start_payment_pose(_target_world_pos: Vector3) -> void:
	var skel := get_active_skeleton()
	if skel == null:
		return
	# Stop animation so bone poses aren't overwritten every frame.
	if _active_anim != null:
		_active_anim.stop()
	# Exact left-arm pose values from the editor.
	var upper := skel.find_bone("UpperArm.L")
	var forearm := skel.find_bone("Forearm.L")
	var hand := skel.find_bone("Hand.L")
	if upper >= 0:
		skel.set_bone_pose_rotation(upper, Quaternion(0.079505, -0.500881, -0.996835, -0.073285))
	if forearm >= 0:
		skel.set_bone_pose_rotation(forearm, Quaternion(0.268259, -0.000267, -0.266304, 2.115031))
	if hand >= 0:
		skel.set_bone_pose_rotation(hand, Quaternion(-0.119877, -1.080266, 0.089036, 1.313535))
		skel.set_bone_pose_position(hand, Vector3(0, 2.771, 0.29))


func stop_payment_pose() -> void:
	var skel := get_active_skeleton()
	if skel == null:
		return
	# Reset the 3 posed bones back to their REST pose so animation takes over cleanly.
	for bone_name in ["UpperArm.L", "Forearm.L", "Hand.L"]:
		var idx := skel.find_bone(bone_name)
		if idx >= 0:
			var rest := skel.get_bone_rest(idx)
			skel.set_bone_pose_rotation(idx, rest.basis.get_rotation_quaternion())
			skel.set_bone_pose_position(idx, rest.origin)


func _process(delta: float) -> void:
	_check_timer -= delta
	if _check_timer <= 0.0:
		_check_timer = 0.2
		_is_near_player = _is_player_near()

	if _is_near_player:
		_eye_update_timer -= delta
		if _eye_update_timer <= 0.0:
			_eye_update_timer = _EYE_UPDATE_INTERVAL
			_update_eye_look(_EYE_UPDATE_INTERVAL)


func _update_eye_look(delta: float) -> void:
	if _left_eye == null or _left_rest_dir == Vector3.ZERO:
		return

	if not is_instance_valid(_player_cache):
		_player_cache = WorldSync.get_local_player() as Node3D
		_camera_cache = null
	if _player_cache == null:
		return

	var dist := _left_eye.global_position.distance_to(_player_cache.global_position)
	# Far-away NPCs only keep rotating back to neutral; skip math once they're there.
	if dist > eye_look_range:
		var left_neutral := absf(_eye_rot_l.dot(Quaternion.IDENTITY)) > 0.9999
		var right_neutral := absf(_eye_rot_r.dot(Quaternion.IDENTITY)) > 0.9999
		if left_neutral and right_neutral:
			return

	var cam := _get_player_camera()
	var aim := cam.global_position if cam else _player_cache.global_position + Vector3(0, 1.7, 0)
	var t := clampf(eye_look_speed * delta, 0.0, 1.0)
	var target_l := Quaternion.IDENTITY
	var target_r := Quaternion.IDENTITY
	if dist <= eye_look_range:
		target_l = _target_eye_rot(_left_eye, _left_rest_dir, aim, dist)
		target_r = _target_eye_rot(_right_eye, _right_rest_dir, aim, dist)

	_eye_rot_l = _eye_rot_l.slerp(target_l, t)
	_eye_rot_r = _eye_rot_r.slerp(target_r, t)
	_apply_eye(_left_eye, _eye_rot_l)
	_apply_eye(_right_eye, _eye_rot_r)


## Computes the world-space rotation that swings the eye's rest-forward toward aim.
## Uses parent basis + local rest direction so it's stable under eye rotation.
func _target_eye_rot(
	eye: MeshInstance3D,
	rest_local: Vector3,
	aim: Vector3,
	dist: float,
) -> Quaternion:
	if dist > eye_look_range:
		return Quaternion.IDENTITY
	var par := eye.get_parent() as Node3D
	if par == null:
		return Quaternion.IDENTITY
	# Reconstruct world-space rest-forward from the parent's (Head bone) basis.
	# Does NOT use the eye's own basis so it stays stable as we rotate it.
	var rest_fwd := (par.global_transform.basis * rest_local).normalized()
	var want_fwd := (aim - eye.global_position).normalized()
	var ang := rest_fwd.angle_to(want_fwd)
	if ang < 0.001:
		return Quaternion.IDENTITY
	var clamped_fwd := rest_fwd.slerp(
		want_fwd, minf(deg_to_rad(eye_look_max_deg) / ang, 1.0)
	).normalized()
	var clamped_ang := rest_fwd.angle_to(clamped_fwd)
	if clamped_ang < 0.001:
		return Quaternion.IDENTITY
	var axis := rest_fwd.cross(clamped_fwd)
	if axis.length_squared() < 0.0001:
		return Quaternion.IDENTITY
	return Quaternion(axis.normalized(), clamped_ang)


## Applies a world-space rotation on top of the eye's rest pose (scale-only basis).
func _apply_eye(eye: MeshInstance3D, world_rot: Quaternion) -> void:
	var par := eye.get_parent() as Node3D
	if par == null:
		return
	var p_basis := par.global_transform.basis
	# Convert world-space rotation to parent-local: L = P⁻¹ · Rw · P
	var local_rot := p_basis.inverse() * Basis(world_rot) * p_basis
	eye.transform = Transform3D(
		local_rot * Basis.from_scale(Vector3.ONE * _EYE_SCALE),
		eye.transform.origin,
	)


func _pick_hair(hairs: Node3D, color: Color) -> void:
	var children := hairs.get_children()
	if children.is_empty():
		return
	var chosen: int = randi() % children.size()
	for i in children.size():
		var child := children[i] as Node3D
		if child == null:
			continue
		child.visible = i == chosen
		if i == chosen:
			_tint_meshes_in(child, color)


func _pick_hair_seeded(hairs: Node3D, color: Color, rng: RandomNumberGenerator) -> void:
	var children := hairs.get_children()
	if children.is_empty():
		return
	var chosen: int = rng.randi() % children.size()
	for i in children.size():
		var child := children[i] as Node3D
		if child == null:
			continue
		child.visible = i == chosen
		if i == chosen:
			_tint_meshes_in(child, color)


## Applies a fixed roster appearance instead of randomizing. The def
## comes from NpcRoster.get_entry(); unknown color names are skipped so
## a typo in the roster file degrades gracefully instead of crashing.
func apply_appearance(def: Dictionary) -> void:
	var male: bool = str(def.get("gender", "m")) == "m"
	is_female = not male
	var name_hash: int = int(str(def.get("name", "")).hash())
	voice_pitch = ((1.45 if is_female else 1.0) + (name_hash % 161 - 80) / 1000.0)
	_man.visible = male
	_woman.visible = not male
	_active_anim = _man_anim if male else _woman_anim
	_left_eye = _man_left_eye if male else _woman_left_eye
	_right_eye = _man_right_eye if male else _woman_right_eye
	_left_marker = _man_left_marker if male else _woman_left_marker
	_right_marker = _man_right_marker if male else _woman_right_marker
	_left_rest_dir = (
		_left_marker.position.normalized()
		if _left_marker.position.length() > 0.001
		else Vector3(0, 0, 1)
	)
	_right_rest_dir = (
		_right_marker.position.normalized()
		if _right_marker.position.length() > 0.001
		else Vector3(0, 0, 1)
	)
	_eye_rot_l = Quaternion.IDENTITY
	_eye_rot_r = Quaternion.IDENTITY

	var body: MeshInstance3D = _man_mesh if male else _woman_mesh

	var hair_color: Color = _palette_color(
		HAIR_COLOR_MAP,
		str(def.get("hair_color", "brown")),
		Color(0.42, 0.25, 0.08),
	)
	_apply_hair_def(male, str(def.get("hair", "1")), hair_color)
	_apply_accessory(
		_man_accessories if male else _woman_accessories,
		str(def.get("accessory", "")),
		hair_color,
	)

	var mesh := body.mesh as ArrayMesh
	if mesh != null:
		for i in mesh.get_surface_count():
			var surface := mesh.surface_get_name(i).to_lower()
			var color_name := ""
			match surface:
				"skin":
					color_name = str(def.get("skin", ""))
					if _has_palette_color(SKIN_COLOR_MAP, color_name):
						_set_surface_color(
							body, i, _palette_color(SKIN_COLOR_MAP, color_name, Color.WHITE)
						)
				"shirt", "top", "dress", "skirt", "jacket", "shorts", "blouse", \
						"trousers", "suit", "coat", "sweater", "pullover":
					color_name = str(def.get("shirt", ""))
				"pants":
					color_name = str(def.get("pants", ""))
				"shoes":
					color_name = str(def.get("shoes", ""))
			if color_name != "" and _has_palette_color(CLOTH_COLOR_MAP, color_name):
				_set_surface_color(
					body, i, _palette_color(CLOTH_COLOR_MAP, color_name, Color.WHITE)
				)

	# Eyelids: the eye meshes carry a small "Skin" surface around the
	# eyeball — tint it to match the roster skin tone.
	var skin_name := str(def.get("skin", ""))
	if _has_palette_color(SKIN_COLOR_MAP, skin_name):
		var skin_color: Color = _palette_color(SKIN_COLOR_MAP, skin_name, Color.WHITE)
		for eye: MeshInstance3D in [
			_man_left_eye,
			_man_right_eye,
			_woman_left_eye,
			_woman_right_eye,
		]:
			var eye_mesh := eye.mesh as ArrayMesh if eye else null
			if eye_mesh == null:
				continue
			for i in eye_mesh.get_surface_count():
				if eye_mesh.surface_get_name(i).to_lower() == "skin":
					_set_surface_color(eye, i, skin_color)

	# Height is a subtle Y-scale multiplier — NPCBody's authored scale is
	# ~0.09 (the model imports ~11x oversize), so multiply, never assign.
	if _base_scale_y < 0.0:
		_base_scale_y = scale.y
	scale.y = _base_scale_y * clampf(float(def.get("height", 1.0)), 0.85, 1.15)
	var head_scale := clampf(float(def.get("head", 1.0)), 0.85, 1.25)
	var fat := clampf(float(def.get("fat", 0.0)), 0.0, 1.0)
	if not is_equal_approx(head_scale, 1.0) or fat > 0.0:
		_apply_body_bones(fat, head_scale)
		if get_active_skeleton() == null:
			# Fallback: scale the attachment node (affects hair + eyes,
			# which is most of the visible head anyway).
			var head_node := _man_head if male else _woman_head
			if head_node and not is_equal_approx(head_scale, 1.0):
				head_node.scale = Vector3.ONE * head_scale


## Loads the authored max-fat bone scales from fat_npc.tscn (once).
static func _load_fat_scales() -> Dictionary:
	if _fat_loaded:
		return _fat_scales
	_fat_loaded = true
	var scene := load(FAT_SCENE_PATH) as PackedScene
	if scene == null:
		push_warning("npc_appearance: fat_npc scene missing at %s" % FAT_SCENE_PATH)
		return _fat_scales
	var inst := scene.instantiate()
	var skel := inst.find_child("Skeleton3D", true, false) as Skeleton3D
	if skel != null:
		for i in skel.get_bone_count():
			var s := skel.get_bone_pose_scale(i)
			if not s.is_equal_approx(Vector3.ONE):
				_fat_scales[skel.get_bone_name(i)] = s
	for gender in ["man", "woman"]:
		var acc := inst.get_node_or_null(
			NodePath("%s/Armature/Skeleton3D/Head/Accessories" % gender)
		) as Node3D
		if acc == null:
			continue
		var gender_map: Dictionary = { }
		for c in acc.get_children():
			if c is Node3D:
				gender_map[c.name] = c.transform
		_fat_accessories[gender] = gender_map
	inst.free()
	return _fat_scales


## Installs an NpcBoneScaler on the active skeleton: each authored fat
## bone lerps from 1.0 toward its fat_npc scale by the NPC's fat value.
## The roster head_scale multiplies on top of that on the Head bone.
func _apply_body_bones(fat: float, head_scale: float) -> void:
	var skel := get_active_skeleton()
	if skel == null:
		return
	var scaler := skel.get_node_or_null("NpcBoneScaler") as SkeletonModifier3D
	if scaler == null:
		scaler = BoneScaler.new()
		scaler.name = "NpcBoneScaler"
		skel.add_child(scaler)
	scaler.clear()
	for bone_name: String in _load_fat_scales():
		var mul := Vector3.ONE.lerp(_fat_scales[bone_name] as Vector3, fat)
		if bone_name == "Head":
			mul *= head_scale
		scaler.set_bone_scale(bone_name, mul)
	# Head on a non-fat body still honors the roster head_scale.
	if fat <= 0.0 and not is_equal_approx(head_scale, 1.0):
		scaler.set_bone_scale("Head", Vector3.ONE * head_scale)
	_apply_accessory_fat(is_female, fat)


## Lerps each Head/Accessories node's transform between this scene's authored
## fat=0 pose and fat_npc.tscn's authored fat=1 pose, by `fat` — the same
## slider the bone scaler uses. Accessory names match across the two scenes.
func _apply_accessory_fat(female: bool, fat: float) -> void:
	var accessories := _woman_accessories if female else _man_accessories
	if accessories == null:
		return
	_load_fat_scales()
	var targets: Dictionary = _fat_accessories.get("woman" if female else "man", { })
	for child in accessories.get_children():
		var n := child as Node3D
		if n == null:
			continue
		var key := "%s/%s" % ["f" if female else "m", n.name]
		if not _base_accessory_transforms.has(key):
			_base_accessory_transforms[key] = n.transform
		var base: Transform3D = _base_accessory_transforms[key]
		n.transform = base.interpolate_with(targets.get(n.name, base), fat)


## Name-or-hex color resolution shared by the roster palettes: a field
## either names a palette key or carries a raw html color ("8bc7d5").
static func _has_palette_color(map: Dictionary, color_name: String) -> bool:
	return map.has(color_name) or Color.html_is_valid(color_name)


static func _palette_color(map: Dictionary, color_name: String, fallback: Color) -> Color:
	if map.has(color_name):
		return map[color_name]
	if Color.html_is_valid(color_name):
		return Color.html(color_name)
	return fallback


func _show_hair_index(hairs: Node3D, index: int, color: Color) -> void:
	var children := hairs.get_children()
	if children.is_empty():
		return
	# index <= 0 hides every style (bald); out-of-range clamps to the ends.
	var chosen := -1 if index <= 0 else clampi(index - 1, 0, children.size() - 1)
	for i in children.size():
		var child := children[i] as Node3D
		if child == null:
			continue
		child.visible = i == chosen
		if i == chosen:
			_tint_meshes_in(child, color)


## Applies a roster hair spec: a plain index picks from this body's own
## styles, "f<n>"/"m<n>" borrows from the opposite body (cloned under
## this body's head bone so it follows this skeleton's animation), and
## index <= 0 leaves them bald.
func _apply_hair_def(male: bool, spec: String, color: Color) -> void:
	if _cross_hair != null and is_instance_valid(_cross_hair):
		_cross_hair.queue_free()
	_cross_hair = null
	var own_hairs := _man_hairs if male else _woman_hairs
	var index := int(spec)
	var other: Node3D = null
	var lead := spec.substr(0, 1).to_lower()
	if lead == "f" or lead == "m":
		index = int(spec.substr(1))
		if lead == "f" and male:
			other = _woman_hairs
		elif lead == "m" and not male:
			other = _man_hairs
	if other == null:
		_show_hair_index(own_hairs, index, color)
		return
	for child in own_hairs.get_children():
		child.visible = false
	var styles := other.get_children()
	if index < 1 or styles.is_empty():
		return
	_cross_hair = styles[clampi(index - 1, 0, styles.size() - 1)].duplicate()
	own_hairs.add_child(_cross_hair)
	_cross_hair.visible = true
	# Borrowed styles sit a hair higher than the same-gender authored
	# transforms — nudge down a touch.
	_cross_hair.position.y -= 0.2
	_tint_meshes_in(_cross_hair, color)


## Shows the named accessory under Head/Accessories (matched case-insensitively,
## e.g. "large_beard" -> "LargeBeard"); all siblings stay hidden. Beards,
## goatees and hair-like spikes are tinted to the NPC's hair color; other
## accessories keep their own material. A "#hex" suffix overrides the
## tint (e.g. "goatee#000000" always renders black regardless of hair).
## Empty name hides everything (default for NPCs without an accessory).
func _apply_accessory(accessories: Node3D, accessory_name: String, hair_color: Color) -> void:
	if accessories == null:
		return
	var tint_color := hair_color
	var spec := accessory_name
	if "#" in spec:
		var parts := spec.split("#")
		spec = parts[0]
		if parts.size() > 1 and Color.html_is_valid(parts[1]):
			tint_color = Color.html(parts[1])
	var wanted := spec.to_lower().replace("_", "").replace(" ", "")
	var lower := spec.to_lower()
	for child in accessories.get_children():
		var mesh_node := child as MeshInstance3D
		if mesh_node == null:
			continue
		mesh_node.visible = (
			not spec.is_empty()
			and mesh_node.name.to_lower().replace("_", "").replace(" ", "") == wanted
		)
		if mesh_node.visible and (
			"beard" in lower or "spike" in lower or "goatee" in lower
		):
			var mat := StandardMaterial3D.new()
			mat.albedo_color = tint_color
			mesh_node.material_override = mat


func _set_surface_color(body: MeshInstance3D, surface: int, color: Color) -> void:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	body.set_surface_override_material(surface, mat)


## Each clothing surface picks its own independent random color.
func _tint_clothing(body: MeshInstance3D) -> void:
	var mesh := body.mesh as ArrayMesh
	if mesh == null:
		return
	for i in mesh.get_surface_count():
		if mesh.surface_get_name(i).to_lower() in CLOTHING_SURFACES:
			var mat := StandardMaterial3D.new()
			mat.albedo_color = CLOTHING_COLORS[randi() % CLOTHING_COLORS.size()]
			body.set_surface_override_material(i, mat)


func _tint_clothing_seeded(body: MeshInstance3D, rng: RandomNumberGenerator) -> void:
	var mesh := body.mesh as ArrayMesh
	if mesh == null:
		return
	for i in mesh.get_surface_count():
		if mesh.surface_get_name(i).to_lower() in CLOTHING_SURFACES:
			var mat := StandardMaterial3D.new()
			mat.albedo_color = CLOTHING_COLORS[rng.randi() % CLOTHING_COLORS.size()]
			body.set_surface_override_material(i, mat)


## Applies a uniform color to all MeshInstance3D nodes inside a GLB-instanced hair node.
func _tint_meshes_in(root: Node3D, color: Color) -> void:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	for node in root.find_children("*", "MeshInstance3D", true, false):
		(node as MeshInstance3D).material_override = mat
