class_name PlayerController
extends Node
## Handles movement, camera look, input, animation, network position sync,
## and priceboard camera focus for the parent Player.

@onready var _player: Player = get_parent() as Player


func _ready() -> void:
	if _player == null:
		push_warning("PlayerController: parent is not a Player")
	if not SettingsManager.gameplay_changed.is_connected(_on_gameplay_settings_changed):
		SettingsManager.gameplay_changed.connect(_on_gameplay_settings_changed)


const MOUSE_SENSITIVITY: float = 0.002
## Head/neck yaw limit before the body rotates to catch up.
const NECK_YAW_MAX: float = 0.8
## How quickly the body rotates to match the _player.head when the neck hits its limit.
const NECK_YAW_CATCHUP_SPEED: float = 8.0
var _in_priceboard_mode := false
var _sync_pos_timer: float = 0.0
var _last_synced_pos: Vector3 = Vector3.ZERO
var _last_synced_rot: Vector3 = Vector3.ZERO
var _last_synced_pitch: float = 0.0
var _last_synced_yaw: float = 0.0
var _last_synced_crouch: bool = false
var _last_synced_sprint: bool = false
const SYNC_MIN_INTERVAL: float = 0.05 # Max 20 updates/sec while moving
const SYNC_POS_THRESHOLD: float = 0.1 # Min movement (meters) to trigger sync
# Remote player interpolation target (set by RPC, lerped toward in _process)
var _net_target_pos: Vector3 = Vector3.ZERO
var _net_target_rot: Vector3 = Vector3.ZERO
var _has_net_target: bool = false
var _net_head_pitch: float = 0.0
var _net_head_yaw: float = 0.0
# Camera-relative yaw and pitch. The body rotates to catch up once the _player.head
# yaw exceeds the neck limit; storing them prevents incremental rotations
# from introducing unwanted roll into the _player.head/_player.camera.
var _look_yaw: float = 0.0
## Mouse deltas accumulated by _unhandled_input, applied at the next
## physics tick so head.rotation stays aligned with physics interpolation.
var _pending_look: Vector2 = Vector2.ZERO
var _look_pitch: float = 0.0
const NET_LERP_SPEED: float = 12.0 # How fast remote players snap to target


func _on_gameplay_settings_changed() -> void:
	if _player != null and _player.is_multiplayer_authority() and _player.camera != null:
		_player.camera.fov = SettingsManager.get_fov()
# Animation state


var _current_anim: String = "Idle"
var _crouch_frozen: bool = false
var _was_moving: bool = false
var _prev_sync_pos: Vector3 = Vector3.ZERO
var _is_sprinting: bool = false
# Emote wheel + one-shot emote lock
const EMOTE_WHEEL_SCENE := preload("res://scenes/ui/emote_wheel.tscn")
var _emote_wheel: EmoteWheel = null
var _emote_wheel_open := false
var _emote_lock := 0.0
var _emote_legs_allowed := false
var _emote_lock_tick := -1
# Emote showcase camera: while the wheel is open / an emote plays we just
# switch `current` to the EmoteCamera node placed in player.tscn.
var _emote_camera_active := false
var _emote_cam: Camera3D = null
## The EmoteCamera's authored local transform — reapplied on top of a
## player-position + entry-yaw anchor each frame while the camera is out,
## so the framing is identical every time and never swings with body yaw.
var _emote_cam_rest_local := Transform3D.IDENTITY
var _emote_cam_entry_yaw := 0.0
## Extra time the emote camera lingers after the clip ends before the
## switch back to first person.
var _emote_cam_exit_delay := 0.0
var _time_since_sync: float = 0.0
const SYNC_ROT_THRESHOLD: float = 0.05 # Min _player.rotation (radians) to trigger sync
var _priceboard_tween: Tween = null
var _priceboard_camera_original_local: Transform3D
var _priceboard_camera_original_fov := 70.0
var _priceboard_camera_original_top_level := false
var _priceboard_hid_hud := false

# --- First-person view bob ---
# Driven by distance travelled, so the bob rate always matches actual
# ground speed (and thus roughly the Walk/Run/Crouch anim cadence).
var _bob_phase: float = 0.0
var _bob_strength: float = 0.0
var _cam_base_pos: Vector3 = Vector3.ZERO
var _cam_base_set: bool = false
const BOB_STEP_LENGTH: float = 2.5 # meters per full left-right bob cycle
const BOB_AMP_Y_WALK: float = 0.025
const BOB_AMP_Y_RUN: float = 0.042
const BOB_AMP_Y_CROUCH: float = 0.012
const BOB_LATERAL_RATIO: float = 0.9
const BOB_GLOBAL_SCALE: float = 0.7


## Subtle camera bob — vertical dips twice per step cycle, lateral sway
## once (left foot / right foot). Amplitude follows the current gait.
func _update_view_bob(delta: float) -> void:
	var cam := _player.camera
	if cam == null:
		return
	if not _cam_base_set:
		_cam_base_pos = cam.position
		_cam_base_set = true
	# Priceboard focus owns the camera — while top_level is set, writing
	# cam.position would teleport it to world origin, so touch nothing.
	if _in_priceboard_mode:
		_bob_strength = 0.0
		return
	if _player.is_stunned() or _player.stun_recover_timer > 0.0:
		_bob_strength = 0.0
		if cam.position != _cam_base_pos:
			cam.position = _cam_base_pos
		return
	var horizontal_vel := Vector3(_player.velocity.x, 0.0, _player.velocity.z).length()
	var moving := _player.is_on_floor() and horizontal_vel > 0.5
	_bob_strength = lerpf(_bob_strength, 1.0 if moving else 0.0, minf(delta * 8.0, 1.0))
	if moving:
		var prev_step := int(_bob_phase / PI)
		_bob_phase += horizontal_vel * delta * TAU / BOB_STEP_LENGTH
		# A foot lands each half cycle — play a step at every PI crossing.
		if int(_bob_phase / PI) != prev_step:
			_play_footstep()
	if _bob_strength < 0.001:
		if cam.position != _cam_base_pos:
			cam.position = _cam_base_pos
		return
	var amp_y := BOB_AMP_Y_WALK
	if _player.is_crouching:
		amp_y = BOB_AMP_Y_CROUCH
	elif _is_sprinting:
		amp_y = BOB_AMP_Y_RUN
	var bob := Vector3(
		sin(_bob_phase) * amp_y * BOB_LATERAL_RATIO,
		sin(_bob_phase * 2.0) * amp_y,
		0.0,
	)
	cam.position = _cam_base_pos + bob * _bob_strength * BOB_GLOBAL_SCALE


## Footstep SFX at each bob half-cycle. Concrete everywhere; dirt when
## standing on grass (CSGBox3D / "grass_surface" group in neighborhood).
func _play_footstep() -> void:
	var key := "step_concrete_%d" % randi_range(1, 3)
	if _is_on_grass(_get_ground_collider()):
		key = "step_dirt_%d" % randi_range(1, 2)
	AudioManager.play_sfx(key, _player.global_position, -1.0, 0.08)


## Grass under the player's feet? Collider type/group/name on the floor
## contact or its ancestors — "grass" covers GrassPatch* nodes, "csgbox"
## covers collision bodies CSG generates under the CSGBox3D's name.
## Fallback: grass patches are visuals whose floor collider can be a
## generated road/sidewalk body — so also test the feet against every
## grass multimesh's world-space footprint.
func _is_on_grass(ground: Node) -> bool:
	var node := ground
	while node != null:
		if (
			node is CSGBox3D or node.is_in_group("grass_surface")
			or "grass" in node.name.to_lower() or "csgbox" in node.name.to_lower()
		):
			return true
		node = node.get_parent()
	var feet := _player.global_position
	for a in _get_grass_aabbs():
		if (
			feet.x >= a.position.x + 0.05 and feet.x <= a.end.x - 0.05
			and feet.z >= a.position.z + 0.05 and feet.z <= a.end.z - 0.05
			and feet.y >= a.position.y - 0.5 and feet.y <= a.end.y + 0.4
		):
			return true
	return false


var _grass_aabbs: Array[AABB] = []
var _grass_aabbs_root: Node = null


func _get_grass_aabbs() -> Array[AABB]:
	var root := get_tree().current_scene
	if root == _grass_aabbs_root:
		return _grass_aabbs
	_grass_aabbs_root = root
	_grass_aabbs.clear()
	if root == null:
		return _grass_aabbs
	for grass_root in root.find_children("Grass", "Node3D", true, false):
		for child in grass_root.get_children():
			if child is MultiMeshInstance3D:
				_grass_aabbs.append(child.global_transform * child.get_aabb())
	return _grass_aabbs


## What the player is standing on: the floor contact from the last
## move_and_slide is ground truth; a raycast is the fallback.
func _get_ground_collider() -> Node:
	for i in _player.get_slide_collision_count():
		var kc := _player.get_slide_collision(i)
		if kc.get_normal().y > 0.7:
			return kc.get_collider() as Node
	var space_state := _player.get_world_3d().direct_space_state
	var query := PhysicsRayQueryParameters3D.create(
		_player.global_position + Vector3.UP * 0.5,
		_player.global_position + Vector3.DOWN * 1.5,
	)
	query.exclude = [_player.get_rid()]
	var hit := space_state.intersect_ray(query)
	return hit.get("collider") as Node if not hit.is_empty() else null


func set_current_animation(animation_name: String) -> void:
	_current_anim = animation_name


## Lock locomotion animation while an emote clip plays (set on every peer).
## legs_allowed = the emote only owns the upper body, so the lower-body
## AnimationPlayer keeps running the locomotion pick underneath.
func set_emote_lock(duration: float, legs_allowed: bool = false) -> void:
	_emote_lock = duration
	_emote_legs_allowed = legs_allowed
	# A fresh emote cancels any pending camera hand-back from the last one.
	_emote_cam_exit_delay = 0.0
	# Force _update_anim to re-pick the locomotion clip once the lock ends.
	_current_anim = ""


func _exit_tree() -> void:
	if _emote_wheel != null and is_instance_valid(_emote_wheel):
		_emote_wheel.queue_free()
		_emote_wheel = null
	_emote_wheel_open = false


func is_emote_wheel_open() -> bool:
	return _emote_wheel_open


func close_emote_wheel() -> void:
	if _emote_wheel_open:
		_finish_emote_wheel("")


func _open_emote_wheel() -> void:
	if _emote_wheel_open:
		return
	if _emote_wheel == null:
		_emote_wheel = EMOTE_WHEEL_SCENE.instantiate()
		_emote_wheel.emote_picked.connect(_on_emote_wheel_picked)
		var hud := get_tree().get_first_node_in_group("hud")
		(hud if hud != null else get_tree().root).add_child(_emote_wheel)
	_emote_wheel_open = true
	_emote_wheel.open()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	_enter_emote_camera()


func _finish_emote_wheel(pick: String) -> void:
	_emote_wheel_open = false
	_emote_wheel.close()
	if Input.mouse_mode == Input.MOUSE_MODE_VISIBLE:
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	if pick != "":
		# The linger may have already handed the camera back before this
		# pick — re-enter so the next emote is always shown.
		if not _emote_camera_active:
			_enter_emote_camera()
		_player.play_emote(pick)
	else:
		# Cancelled from the dead zone — return the camera now.
		_exit_emote_camera()


## Click-to-pick path from the wheel; "" means the dead zone was clicked.
func _on_emote_wheel_picked(anim_name: String) -> void:
	if _emote_wheel_open:
		_finish_emote_wheel(anim_name)


## Switch the active camera to the EmoteCamera node. It goes top_level and
## gets re-anchored each frame to player position + entry yaw, so body
## rotation or neck catch-up can't swing the framing mid-emote.
func _enter_emote_camera() -> void:
	if _emote_camera_active or _player.camera == null:
		return
	if _emote_cam == null:
		_emote_cam = _player.get_node_or_null("EmoteCamera") as Camera3D
		if _emote_cam == null:
			return
		_emote_cam_rest_local = _emote_cam.transform
		# Same exposure/DOF attributes as the gameplay camera — without them
		# the emote view tonemaps completely differently.
		_emote_cam.attributes = _player.camera.attributes
		# Same cull mask — skips the layer-2 outline-fill meshes.
		_emote_cam.cull_mask = _player.camera.cull_mask
	# Anchor to the body yaw — the head can be turned off-center, which made
	# the framing unpredictable. The authored angle is relative to facing.
	_emote_cam_entry_yaw = _player.global_rotation.y
	_emote_camera_active = true
	_emote_cam.top_level = true
	_emote_cam.current = true
	# The local player's own model is hidden in first person — show it while
	# the emote camera is up or there'd be nothing to look at.
	if _player.visuals != null:
		_player.visuals.visible = true


## Drop out of the emote showcase view immediately (wheel and camera) so a
## gameplay UI that lives on the FPS camera, like the change tray, is seen.
func exit_emote_view() -> void:
	close_emote_wheel()
	_exit_emote_camera()


func _exit_emote_camera() -> void:
	if not _emote_camera_active:
		return
	_emote_camera_active = false
	_emote_cam_exit_delay = 0.0
	_emote_cam.top_level = false
	_emote_cam.transform = _emote_cam_rest_local
	_player.camera.current = true
	if _player.visuals != null:
		_player.visuals.visible = false


## Keep the emote camera glued to the authored framing, anchored at the
## player's position and the look direction captured on wheel-open.
func _update_emote_camera(delta: float) -> void:
	if not _emote_camera_active:
		return
	# Don't tick the hand-back down while the wheel is open — the player is
	# mid-pick; if the delay expired here, the next emote would play with no
	# camera. Wheel-close paths handle the exit themselves.
	if _emote_cam_exit_delay > 0.0 and not _emote_wheel_open:
		_emote_cam_exit_delay = maxf(_emote_cam_exit_delay - delta, 0.0)
		if _emote_cam_exit_delay <= 0.0:
			_exit_emote_camera()
			return
	var anchor := Transform3D(
		Basis(Vector3.UP, _emote_cam_entry_yaw),
		_player.global_position,
	)
	_emote_cam.global_transform = anchor * _emote_cam_rest_local


## Update the player's animation based on movement state.
## Jump plays only while ascending; transitions to Idle/Walk when falling.
## Crouch freezes at frame 0 when standing, plays forward when crouch-walking.
func _update_anim(delta: float = 0.0) -> void:
	if _player.visuals == null:
		return
	# Emote clip owns the main AnimationPlayer until its lock expires.
	# _update_anim can fire twice in a tick (e.g. crouch toggle + main path),
	# so the countdown only runs once per physics frame.
	var was_locked := _emote_lock > 0.0
	var tick := Engine.get_physics_frames()
	if tick != _emote_lock_tick:
		_emote_lock_tick = tick
		_emote_lock = maxf(_emote_lock - delta, 0.0)
	if was_locked and _emote_lock <= 0.0:
		# Emote finished — release the leg player and start the camera's
		# half-second linger before the switch back.
		_player.visuals.stop_lower_anim()
		if _emote_camera_active:
			_emote_cam_exit_delay = 0.5
	# Stun/recovery animation is driven by _physics_process (Fall once,
	# then Fall in reverse). Don't let the per-frame _process override it.
	if _player.is_stunned() or _player.stun_recover_timer > 0.0:
		return

	var on_floor: bool
	if _player.is_multiplayer_authority():
		on_floor = _player.is_on_floor()
	else:
		on_floor = absf(_player.velocity.y) < 0.5

	var horizontal_vel := Vector3(_player.velocity.x, 0, _player.velocity.z).length()
	var moving := horizontal_vel > 0.5

	# Determine target animation and speed
	var target_anim: String
	var target_speed: float = 1.0

	if not on_floor:
		if _player.velocity.y > 0.5:
			# Ascending: play Jump animation
			target_anim = "Jump"
			target_speed = 1.0
		else:
			# Falling or at peak: transition to Idle/Walk/Run
			if moving:
				target_anim = "Run" if _is_sprinting else "Walk"
				target_speed = 2.85 if _is_sprinting else 2.3
			else:
				target_anim = "Idle"
				target_speed = 1.0
	elif _player.is_crouching:
		target_anim = "Crouch"
		if moving:
			# Crouch-walking: play forward at walk speed
			target_speed = 2.3
		else:
			# Stationary crouch: freeze at frame 0 (the crouched pose)
			target_speed = 0.0
	elif moving:
		target_anim = "Run" if _is_sprinting else "Walk"
		target_speed = 2.85 if _is_sprinting else 2.3
	else:
		target_anim = "Idle"
		target_speed = 1.0

	# While an emote owns the upper body, the locomotion pick still runs —
	# it just drives the leg-only player instead of the main one. Full-body
	# emotes (backflip) keep their leg tracks and get no lower override.
	if _emote_lock > 0.0:
		if _emote_legs_allowed:
			_player.visuals.play_lower_anim(target_anim, target_speed)
		return

	# Apply animation
	if _current_anim != target_anim:
		# Use longer blend when transitioning FROM Jump so it doesn't feel too short
		var blend: float = 0.6 if _current_anim == "Jump" else 0.25
		_player.visuals.play_anim_speed(target_anim, target_speed, blend)
		_current_anim = target_anim
	elif target_anim == "Walk" or target_anim == "Crouch" or target_anim == "Run":
		_player.visuals.set_anim_speed(target_speed)


## Apply crouch visual: lower the head/camera and update animation.
## The Crouch animation handles the body pose; this just lowers the
## camera for the first-person view.
var _head_base_y: float = 0.0
var _head_base_set: bool = false
const CROUCH_DROP: float = 0.6
const FALL_CAMERA_DROP: float = 1.2
var _stun_head_tween: Tween = null


func _apply_crouch_visual() -> void:
	if not _head_base_set:
		_head_base_y = _player.head.position.y
		_head_base_set = true
	var target_y: float = _head_base_y - CROUCH_DROP if _player.is_crouching else _head_base_y
	var tween := _player.create_tween()
	tween.set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	tween.tween_property(_player.head, "position:y", target_y, 0.15)


func is_in_priceboard_mode() -> bool:
	return _in_priceboard_mode


func enter_priceboard_focus(
	focus_transform: Transform3D,
	focus_fov: float = -1.0,
	hide_hud: bool = true,
) -> void:
	# Only snapshot the FPS camera's local transform/FOV/top_level on initial
	# entry — re-entering while already focused (e.g. clicking another board or
	# machine, or re-entering mid-exit tween) would otherwise save top_level=true
	# and permanently detach the camera to world origin (0, 0, 0).
	if not _in_priceboard_mode:
		_priceboard_camera_original_local = _player.camera.transform
		_priceboard_camera_original_fov = _player.camera.fov
		_priceboard_camera_original_top_level = _player.camera.top_level
		_priceboard_hid_hud = false
	_in_priceboard_mode = true
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	_player.camera.top_level = true
	var hud := get_tree().get_first_node_in_group("hud")
	if hide_hud and hud != null and hud.has_method("set_hud_visible"):
		_priceboard_hid_hud = true
		hud.set_hud_visible(false)
	if _priceboard_tween != null and _priceboard_tween.is_valid():
		_priceboard_tween.kill()
	_priceboard_tween = _player.create_tween()
	_priceboard_tween.set_trans(Tween.TRANS_QUAD)
	_priceboard_tween.set_ease(Tween.EASE_IN_OUT)
	_priceboard_tween.tween_property(_player.camera, "global_transform", focus_transform, 0.4)
	if focus_fov > 0.0:
		_priceboard_tween.parallel().tween_property(_player.camera, "fov", focus_fov, 0.4)


func exit_priceboard_focus() -> void:
	if not _in_priceboard_mode:
		return
	var target_global := _player.head.global_transform * _priceboard_camera_original_local
	if _priceboard_tween != null and _priceboard_tween.is_valid():
		_priceboard_tween.kill()
	_priceboard_tween = _player.create_tween()
	_priceboard_tween.set_trans(Tween.TRANS_QUAD)
	_priceboard_tween.set_ease(Tween.EASE_IN_OUT)
	_priceboard_tween.tween_property(_player.camera, "global_transform", target_global, 0.4)
	_priceboard_tween.parallel().tween_property(
		_player.camera,
		"fov",
		_priceboard_camera_original_fov,
		0.4,
	)
	_priceboard_tween.finished.connect(_on_priceboard_tween_finished)


func _on_priceboard_tween_finished() -> void:
	_player.camera.top_level = _priceboard_camera_original_top_level
	_player.camera.transform = _priceboard_camera_original_local
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	_in_priceboard_mode = false
	if _priceboard_hid_hud:
		var hud := get_tree().get_first_node_in_group("hud")
		if hud and hud.has_method("set_hud_visible"):
			hud.set_hud_visible(true)
		_priceboard_hid_hud = false


func _unhandled_input(event: InputEvent) -> void:
	if not _player.is_multiplayer_authority():
		return
	if _in_priceboard_mode:
		return
	# ESC menu open: ignore all gameplay input (except ui_cancel for toggle).
	if EventBus.esc_menu_open and not event.is_action("ui_cancel"):
		return

	# Hold-to-open emote wheel: frees the cursor, pick lands on release.
	if event.is_action_pressed("emote_wheel") \
			and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		_open_emote_wheel()
	elif event.is_action_released("emote_wheel") and _emote_wheel_open:
		_finish_emote_wheel(_emote_wheel.hovered_anim)

	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		# Only accumulate the delta here — the actual head.rotation write
		# happens at the physics tick in _physics_process. Writing the
		# transform at input rate desyncs physics interpolation (head yaw is
		# raw while the body yaw it compensates for is interpolated), which
		# shows up as camera jitter, especially on the body catch-up turn
		# when movement starts.
		_pending_look += event.relative

	if event.is_action_pressed("ui_cancel"):
		if Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		else:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED

	# Dev-only test key: P pops the money tray out / retracts it.
	if (
		event is InputEventKey
		and event.pressed
		and not event.echo
		and event.keycode == KEY_P
		and (OS.is_debug_build() or GameState.DEV_TOOLS)
		and get_viewport().gui_get_focus_owner() == null
	):
		_player.toggle_money_tray_test()

	if event.is_action_pressed("primary_interact"):
		if Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
			if _player.interaction != null:
				_player.interaction.set_primary_held(true)
				_player.interaction.primary_interact()
	elif event.is_action_released("primary_interact"):
		if _player.interaction != null:
			_player.interaction.set_primary_held(false)

	if event.is_action_pressed("secondary_interact") and \
			Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		if _player.interaction != null:
			_player.interaction.secondary_interact()

	# Mouse wheel turns the placement ghost 15 degrees per notch while a
	# valid preview is showing — nothing is consumed otherwise.
	if event is InputEventMouseButton and event.pressed \
			and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED \
			and _player.placement != null:
		if event.button_index == MOUSE_BUTTON_WHEEL_UP:
			_player.placement.rotate_ghost(-1.0)
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			_player.placement.rotate_ghost(1.0)


func _process(delta: float) -> void:
	_update_stun_animation(delta)
	# Remote players: interpolate toward network target and update animation
	if not _player.is_multiplayer_authority():
		_time_since_sync += delta
		# If no position RPC arrived recently, the authority has stopped
		# moving ΓÇö snap _player.velocity to zero immediately so walk->idle is instant
		if _time_since_sync > 0.15:
			_player.velocity = Vector3.ZERO
		else:
			# Decay _player.velocity for smooth interpolation between RPCs
			_player.velocity = _player.velocity.move_toward(Vector3.ZERO, 10.0 * delta)
		# Smoothly interpolate toward the network target position
		if _has_net_target:
			var t := clampf(NET_LERP_SPEED * delta, 0.0, 1.0)
			_player.global_position = _player.global_position.lerp(_net_target_pos, t)
			_player.global_rotation.y = lerp_angle(_player.global_rotation.y, _net_target_rot.y, t)
		# Update neck/_player.head bones so other players see where this player is looking.
		# Apply immediately for this frame, then deferred after AnimationPlayer
		# has updated so the pose isn't overwritten by the current animation.
		if _player.visuals != null and _player.visuals.visible:
			var neck_yaw := _player.global_rotation.y + _net_head_yaw
			_player.visuals.set_look_target(neck_yaw, _net_head_pitch, _player.global_rotation.y)
		_update_anim(delta)
	else:
		# Local player: update neck/_player.head bones based on _player.camera look direction.
		# PlayerVisuals applies the pose in _physics_process after the
		# AnimationPlayer has updated so the pose isn't overwritten.
		if _player.visuals != null and _player.visuals.visible:
			var cam_yaw := _player.head.global_rotation.y
			var cam_pitch := _player.head.rotation.x
			var body_yaw := _player.global_rotation.y
			_player.visuals.set_look_target(cam_yaw, cam_pitch, body_yaw)
		if _player.interaction != null and not _player.is_money_mode():
			_player.interaction.poll_hint()
			_player.interaction.update_rapid_fire(delta)
		_player.placement.update_ghost()
		_update_view_bob(delta)
		_update_emote_camera(delta)


func _update_stun_animation(delta: float) -> void:
	if _player.stun_timer > 0.0:
		if not _player.stun_fall_played:
			_player.stun_fall_played = true
			_player.stun_recovering = true
			_current_anim = "Fall"
			if _player.visuals:
				_player.visuals.play_anim_once("Fall", 0.05)
			# Drop the camera to match the body falling.
			if not _head_base_set:
				_head_base_y = _player.head.position.y
				_head_base_set = true
			if _stun_head_tween:
				_stun_head_tween.kill()
			_stun_head_tween = _player.create_tween()
			_stun_head_tween.set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
			_stun_head_tween.tween_property(
				_player.head,
				"position:y",
				_head_base_y - FALL_CAMERA_DROP,
				0.4,
			)
		_player.stun_timer = maxf(_player.stun_timer - delta, 0.0)
		if _player.stun_timer <= 0.0 and _player.stun_recovering:
			_player.stun_recovering = false
			if _player.visuals:
				_player.visuals.play_anim_reverse("Fall", 0.3)
				_player.stun_recover_timer = _player.visuals.get_anim_length("Fall")
			# Raise the camera back up as the character recovers.
			if _stun_head_tween:
				_stun_head_tween.kill()
			_stun_head_tween = _player.create_tween()
			_stun_head_tween.set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
			# Recover to the eye height of the current stance: a player
			# stunned while crouched is still crouched afterwards.
			var eye_y := _head_base_y - (CROUCH_DROP if _player.is_crouching else 0.0)
			_stun_head_tween.tween_property(_player.head, "position:y", eye_y, 0.3)
		return
	if _player.stun_recover_timer <= 0.0:
		return
	_player.stun_recover_timer = maxf(_player.stun_recover_timer - delta, 0.0)
	if _player.stun_recover_timer <= 0.0:
		_current_anim = ""
		_update_anim(delta)


func _physics_process(delta: float) -> void:
	if not _player.is_multiplayer_authority():
		# Remote players' position/_player.rotation come from RPC sync
		# instead of local physics simulation.
		return

	# Apply accumulated mouse-look at the physics tick so head.rotation
	# writes are tick-aligned with physics interpolation. Kept before the
	# mode early-returns so looking around still works in money/ESC/stun
	# states that skip _update_body_yaw.
	# Discovery announcements / duck dialogue freeze the view: drop mouse
	# deltas gathered meanwhile instead of applying them first (the guard
	# further down only ran after this block had already turned the head).
	if EventBus.announcement_open or EventBus.duck_dialogue_open:
		_pending_look = Vector2.ZERO
	if _pending_look != Vector2.ZERO:
		var sens := MOUSE_SENSITIVITY * SettingsManager.get_mouse_sensitivity()
		_look_yaw = wrap_angle(_look_yaw - _pending_look.x * sens)
		_look_pitch = clampf(_look_pitch - _pending_look.y * sens, -PI / 2.1, PI / 2.1)
		_pending_look = Vector2.ZERO
		_player.head.rotation = Vector3(_look_pitch, _look_yaw, 0)

	if _in_priceboard_mode:
		_player.velocity = Vector3.ZERO
		_player.move_and_slide()
		_try_sync_position(delta)
		return

	# Money/change mode: freeze movement so the player can't walk away
	# while making change for a customer.
	if _player.is_money_mode():
		_player.velocity.x = move_toward(_player.velocity.x, 0, 20.0 * delta)
		_player.velocity.z = move_toward(_player.velocity.z, 0, 20.0 * delta)
		_player.move_and_slide()
		_update_anim(delta)
		return

	# ESC menu open: freeze movement.
	if EventBus.esc_menu_open:
		_player.velocity.x = move_toward(_player.velocity.x, 0, 20.0 * delta)
		_player.velocity.z = move_toward(_player.velocity.z, 0, 20.0 * delta)
		_player.move_and_slide()
		_update_anim(delta)
		return

	# Discovery announcement / duck dialogue: freeze movement and don't
	# apply look input.
	if EventBus.announcement_open or EventBus.duck_dialogue_open:
		_player.velocity.x = move_toward(_player.velocity.x, 0, 20.0 * delta)
		_player.velocity.z = move_toward(_player.velocity.z, 0, 20.0 * delta)
		_player.move_and_slide()
		_update_anim(delta)
		_pending_look = Vector2.ZERO
		return

	if _player.stun_recover_timer > 0.0:
		_player.velocity.x = move_toward(_player.velocity.x, 0, 20.0 * delta)
		_player.velocity.z = move_toward(_player.velocity.z, 0, 20.0 * delta)
		_player.move_and_slide()
		return

	var stunned := _player.is_stunned()
	# Crouch toggle (CTRL or C). Not while stunned: the stun tween owns the
	# head height, and a toggle mid-stun left the camera at the wrong eye level.
	if not stunned and Input.is_action_just_pressed("crouch"):
		_player.is_crouching = not _player.is_crouching
		_apply_crouch_visual()
		_update_anim(delta)

	if not _player.is_on_floor():
		_player.velocity.y -= _player.gravity * delta
	else:
		if not stunned and Input.is_action_just_pressed("jump") and not _player.is_crouching:
			_player.velocity.y = _player.jump_velocity

	# Stunned: can't move while the shared visual timer handles the animation.
	if stunned:
		_player.velocity.x = move_toward(_player.velocity.x, 0, 20.0 * delta)
		_player.velocity.z = move_toward(_player.velocity.z, 0, 20.0 * delta)
		_player.move_and_slide()
		return

	var input_dir := Input.get_vector("move_left", "move_right", "move_forward", "move_back")
	# Movement follows the head's yaw only. Use the horizontal projections of
	# the head's right/forward basis vectors so looking up/down doesn't shrink
	# the forward/back component of diagonal movement.
	var right := _player.head.global_transform.basis.x
	right.y = 0.0
	right = right.normalized()
	var forward := -_player.head.global_transform.basis.z
	forward.y = 0.0
	forward = forward.normalized()
	var direction := (right * input_dir.x - forward * input_dir.y)
	if direction.length_squared() > 0.0:
		direction = direction.normalized()
	_is_sprinting = (
		Input.is_action_pressed("sprint") and direction != Vector3.ZERO and not _player.is_crouching
	)
	# Crouch halves speed; sprint uses the multiplier (now faster).
	var speed := _player.move_speed * (
		(0.5 if _player.is_crouching else 1.0)
		* (_player.sprint_multiplier if _is_sprinting else 1.0)
		* _player.duck_speed_boost
	)
	_player.velocity.x = (
		direction.x * speed
		if direction
		else move_toward(_player.velocity.x, 0, speed)
	)
	_player.velocity.z = (
		direction.z * speed
		if direction
		else move_toward(_player.velocity.z, 0, speed)
	)
	_player.move_and_slide()
	_update_body_yaw(delta, direction)
	_try_sync_position(delta)
	if _player.interaction != null:
		_player.interaction.update_frame_lookups()
	_player.placement.update_ghost()
	_update_anim(delta)


## Only sync position when the player has actually moved, rotated, or
## changed their look direction beyond a threshold. While standing still
## and not looking around, no RPCs are sent at all.
## While moving, syncs are throttled to max 20/sec (0.05s interval).
func _try_sync_position(delta: float) -> void:
	_sync_pos_timer += delta
	if _sync_pos_timer < SYNC_MIN_INTERVAL:
		return
	var pos_delta := _player.global_position.distance_to(_last_synced_pos)
	var rot_delta := absf(_player.global_rotation.y - _last_synced_rot.y)
	var pitch_delta := absf(_player.head.rotation.x - _last_synced_pitch)
	var yaw_delta := absf(_player.head.rotation.y - _last_synced_yaw)
	if (
		pos_delta < SYNC_POS_THRESHOLD and rot_delta < SYNC_ROT_THRESHOLD \
				and pitch_delta < 0.05
		and yaw_delta < 0.05 and _player.is_crouching == _last_synced_crouch
		and _is_sprinting == _last_synced_sprint
	):
		return # Haven't moved/looked/changed state enough, skip
	_sync_pos_timer = 0.0
	_last_synced_pos = _player.global_position
	_last_synced_rot = _player.global_rotation
	_last_synced_pitch = _player.head.rotation.x
	_last_synced_yaw = _player.head.rotation.y
	_last_synced_crouch = _player.is_crouching
	_last_synced_sprint = _is_sprinting
	if not multiplayer.has_multiplayer_peer():
		return
	_sync_position.rpc(
		_player.global_position,
		_player.global_rotation,
		_is_sprinting,
		_player.head.rotation.x,
		_player.head.rotation.y,
		_player.is_crouching,
	)


## Rotate the body to face movement direction when moving, and catch up
## when the head turns past the neck limit.
## The _player.camera stays steady because the body turn is subtracted
## from _look_yaw and the _player.head is re-set as a clean Euler vector.
const BODY_TURN_SPEED: float = 6.0


func _update_body_yaw(delta: float, move_dir: Vector3 = Vector3.ZERO) -> void:
	# 1. If moving, smoothly rotate body toward the camera/head direction.
	# This way, walking forward makes the front face forward, and walking
	# backward makes the back face backward — the body always faces the
	# camera direction, not the movement direction.
	if move_dir != Vector3.ZERO:
		var cam_yaw := _player.head.global_rotation.y
		var body_yaw := _player.rotation.y
		var diff := wrap_angle(cam_yaw - body_yaw)
		var max_turn := BODY_TURN_SPEED * delta
		var turn := clampf(diff, -max_turn, max_turn)
		_player.rotation.y = wrap_angle(body_yaw + turn)
		_look_yaw = wrap_angle(_look_yaw - turn)
	# 2. If head exceeds neck limit, rotate body to catch up.
	# This keeps the body aligned with the camera/head direction.
	if absf(_look_yaw) > NECK_YAW_MAX:
		var excess: float = _look_yaw - sign(_look_yaw) * NECK_YAW_MAX
		var max_turn2: float = NECK_YAW_CATCHUP_SPEED * delta
		var turn2: float = clampf(excess, -max_turn2, max_turn2)
		_player.rotation.y = wrap_angle(_player.rotation.y + turn2)
		_look_yaw = wrap_angle(_look_yaw - turn2)
	_player.head.rotation = Vector3(_look_pitch, _look_yaw, 0)


## Wrap an angle to the [-PI, PI] range.
func wrap_angle(angle: float) -> float:
	while angle > PI:
		angle -= TAU
	while angle < -PI:
		angle += TAU
	return angle


## Simple position sync RPC. Only the authority sends; all other peers
## receive and set the interpolation target (smoothed in _process).
@rpc("authority", "call_local", "unreliable")
func _sync_position(
	pos: Vector3,
	rot: Vector3,
	sprinting: bool = false,
	head_pitch: float = 0.0,
	head_yaw: float = 0.0,
	crouching: bool = false,
) -> void:
	if _player.is_multiplayer_authority():
		return # We're the authority, we already have the right position
	# Compute _player.velocity from position delta so animations work on remote players
	var delta_pos := pos - _prev_sync_pos
	_player.velocity = delta_pos / (
		get_process_delta_time() if get_process_delta_time() > 0 else 0.016
	)
	_prev_sync_pos = pos
	_is_sprinting = sprinting
	_player.is_crouching = crouching
	_time_since_sync = 0.0
	# Set interpolation target instead of snapping directly
	_net_target_pos = pos
	_net_target_rot = rot
	_has_net_target = true
	# Update neck/_player.head bones on the remote player's visual model
	_net_head_pitch = head_pitch
	_net_head_yaw = head_yaw
