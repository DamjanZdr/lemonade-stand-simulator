class_name Pedestrian
extends CharacterBody3D
## A neighbourhood pedestrian that follows a PedestrianPath in order.
## At convertable waypoints it rolls a popularity-based chance to join the queue.
## On success it walks directly to the reserved queue slot (same NPC, visually continuous)
## and signals the spawner when it arrives. After the last waypoint it despawns.
##
## Multiplayer: the host is authoritative for all NPC state. Clients receive
## state-change RPCs (spawn, waypoint advance, queue routing, offer, serve,
## resume, despawn) and simulate walking locally between state changes.
## This avoids syncing positions every frame — clients walk independently
## until the host tells them something changed.

@export var walk_speed: float = 2.2

signal wants_to_join(pedestrian: Pedestrian)

var _waypoints: Array[PedestrianWaypoint] = []
var _waypoint_idx: int = 0

## Cached waypoint world-positions for client-side simulation (no need to
## reference the actual PedestrianWaypoint nodes on clients).
var _waypoint_positions: Array[Vector3] = []

## When true the pedestrian has diverted to a queue slot and ignores waypoints.
var _routing_to_queue: bool = false
var _queue_target: Vector3 = Vector3.ZERO
var _queue_arrived_cb: Callable = Callable() # called once the pedestrian reaches the slot
## Each pedestrian gets one chance to convert. Prevents multiple rolls per
## route and keeps the "came to buy" count bounded by total pedestrians.
var _conversion_attempted: bool = false

@onready var _npc: Node3D = $NPCBody


## Public wrapper for playing an animation on the NPC body.
## Used by external tools (e.g. NpcNamer) that shouldn't access _npc directly.
func play_npc_anim(anim_name: String) -> void:
	if _npc != null and is_instance_valid(_npc):
		_npc.call_deferred("play_anim", anim_name)


enum PedestrianState {
	WALKING,
	OFFERED,
	SERVING,
}
var _state: PedestrianState = PedestrianState.WALKING


## Read-only view of the internal state for serialization/sync —
## _state stays private to the walking sim itself.
func get_ped_state() -> int:
	return int(_state)


## WorldSync snapshot restore: applies a synced state through the same
## path live state syncs use.
func apply_client_state(new_state: int, anim: String) -> void:
	_sync_state(new_state, anim)

## Stun timer: when > 0, the pedestrian is down (Fall animation, holding last frame).
var _stun_timer: float = 0.0
const _STUN_DOWN_DURATION: float = 2.0

## Recovery: playing Fall in reverse to get back up.
var _recovering: bool = false
var _recover_timer: float = 0.0

## State saved before stun to restore after recovery.
var _pre_stun_state: PedestrianState = PedestrianState.WALKING
var _pre_stun_anim: String = "Walk"

## Upright rotation of NPCBody (saved before Fall animation).
var _npc_base_rot: Vector3 = Vector3.ZERO

var _offered_by_player: Node3D = null
var _offer_patience_max: float = 45.0
var _offer_patience: float = 0.0

var _facing_target: Basis = Basis.IDENTITY
var _is_rotating_to_face: bool = false
const _ROTATION_SPEED: float = 10.0

var _resume_waypoint_idx: int = 0
var _feedback_timer: float = 0.0
var _ground_y: float = 0.0
var _visual_ground_offset: float = 0.0
var _ground_snapped: bool = false
var _snap_attempts: int = 0
var _playable_area: Area3D = null
var _playable_snapped: bool = false
var _people_manager: Node = null
## Client-side: recipes of cups optimistically removed from hand while a
## free-sample serve request is in flight, so a rejected serve restores them.
var _pending_serve_recipes: Dictionary = { }

var _bubble_viewport: SubViewport = null
var _bubble_sprite: Sprite3D = null
var _ui_label: Label = null
var _prompt_label: RichTextLabel = null
var _prompt_active := false
var _ui_panel: Panel = null
var _patience_circle: Sprite3D = null
var _patience_progress: TextureProgressBar = null
var _last_patience_percent: int = -1

const _OFFER_TEXT := "A free lemonade? Sure, I would love that!"

## Order-bubble world rendering: the UI panel renders at BUBBLE_UI_SCALE×
## font resolution into a SubViewport, shown on a billboarded Sprite3D.
## The bubble joins group "npc_bubble" so the outline overlay can skip
## drawing hover outlines over its screen area.
const BUBBLE_UI_SCALE: float = 4.0
const BUBBLE_PIXEL_SIZE: float = 0.0013
const BUBBLE_LOCAL_POS := Vector3(0.0, 1.3, 0.0)
const MOUSE_ICON_PATH := "res://assets/textures/ui/upgrades/mouse indicator.png"

## Set by WorldSync spawn state before _ready(). Forwarded to NPCBody
## so all peers see the same hair/clothing/gender.
var appearance_seed: int = 0

## Roster index (from npc_roster.txt) set by spawn state. -1 = anonymous
## NPC → falls back to seeded random appearance.
var npc_id: int = -1


## Roster name for this NPC, or "" for anonymous NPCs. Used by the
## interaction hint ("Talk to X").
func npc_display_name() -> String:
	if npc_id >= 0 and NpcRoster.has_id(npc_id):
		return NpcRoster.display_name(NpcRoster.get_entry(npc_id))
	return ""


func _ready() -> void:
	_ground_y = global_position.y
	_visual_ground_offset = _measure_visual_ground_offset()
	_ground_sample_timer = randf() * _GROUND_SAMPLE_INTERVAL
	up_direction = Vector3.UP
	floor_max_angle = deg_to_rad(60.0)
	floor_snap_length = 1.5
	_connect_playable_area()
	floor_constant_speed = true
	floor_stop_on_slope = false
	floor_block_on_wall = false
	# Named roster NPCs get their fixed look; anonymous NPCs randomize.
	if npc_id >= 0 and NpcRoster.has_id(npc_id):
		_npc.apply_appearance(NpcRoster.get_entry(npc_id))
	else:
		if appearance_seed != 0:
			_npc.appearance_seed = appearance_seed
		_npc.randomize_appearance()
	_npc.play_anim("Walk")
	_build_order_bubble()
	_build_patience_circle()
	_hide_order_bubble()
	_patience_circle.visible = false
	add_to_group("pedestrians")
	_ignore_customer_collisions()
	# Clients don't need collision — positions are synced from host.
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		_disable_collision()
		# Grace period for the stale-sync watchdog starts at spawn; the
		# first host transform batch should arrive within ~100-200 ms.
		_last_net_sync_msec = Time.get_ticks_msec()


func _connect_playable_area() -> void:
	if _playable_area != null:
		return
	if get_tree() == null or get_tree().current_scene == null:
		return
	_playable_area = get_tree().current_scene.find_child("PlayableArea", true, false) as Area3D
	if _playable_area == null:
		return
	_playable_area.monitoring = true
	_playable_area.set_collision_mask_value(5, true)
	_playable_area.body_entered.connect(_on_playable_area_entered)


func _on_playable_area_entered(body: Node3D) -> void:
	if body != self or _playable_snapped:
		return
	_playable_snapped = true


## Called by PedestrianSpawner right after instantiation.
## On the host: sets up waypoints and syncs the route to clients.
## On clients: called with empty waypoints; use setup_client() instead.
func setup(waypoints: Array[PedestrianWaypoint], start_index: int = 0) -> void:
	_waypoints = waypoints
	_waypoint_idx = start_index
	# Cache positions (unused on clients now — server-authoritative sync)
	_waypoint_positions.clear()
	for wp in waypoints:
		_waypoint_positions.append(wp.global_position)


## Called by PedestrianSpawner after a slot is reserved.
## The pedestrian stops following waypoints and walks straight to [target].
## [on_arrive] is called once it gets there.
func walk_to_queue(target: Vector3, on_arrive: Callable) -> void:
	_routing_to_queue = true
	_ground_snapped = false
	_snap_attempts = 0
	_queue_target = target
	_queue_arrived_cb = on_arrive
	_npc.play_anim("Walk")
	if multiplayer.has_multiplayer_peer():
		_sync_walk_to_queue.rpc(target)


## Update queue target position (host only). Syncs to clients.
func update_queue_target(target: Vector3) -> void:
	_queue_target = target
	if multiplayer.has_multiplayer_peer():
		_sync_queue_target.rpc(target)


func get_route_continuation() -> Dictionary:
	return { "waypoints": _waypoints, "next_index": _waypoint_idx + 1 }


func _process(delta: float) -> void:
	# Clients early-return from _physics_process (host-authoritative sim),
	# so the OFFERED countdown never runs for joiners and the patience
	# circle stays full. Tick a visual-only estimate here — the real
	# timeout stays host-side; when it fires the host syncs the state
	# change and the circle hides.
	if (
		multiplayer.has_multiplayer_peer() and not multiplayer.is_server()
		and _state == PedestrianState.OFFERED
	):
		_offer_patience = maxf(_offer_patience - delta, 0.0)
		_refresh_patience_bar(_offer_patience / _offer_patience_max)


func _physics_process(delta: float) -> void:
	# Server-authoritative: only the host runs NPC simulation.
	# Clients receive position+rotation via WorldSync and interpolate.
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		_physics_client_interpolate(delta)
		return

	if _playable_area == null:
		_connect_playable_area()

	velocity.y = 0.0
	_update_ground_height(delta)
	global_position.y = _ground_y

	if _is_rotating_to_face:
		var t := minf(delta * _ROTATION_SPEED, 1.0)
		var q := basis.get_rotation_quaternion().slerp(_facing_target.get_rotation_quaternion(), t)
		basis = Basis(q)
		if q.dot(_facing_target.get_rotation_quaternion()) > 0.999:
			basis = _facing_target
			_is_rotating_to_face = false

	# Tick stun timer — Fall animation plays once, then holds last frame.
	if _stun_timer > 0.0:
		_stun_timer = maxf(_stun_timer - delta, 0.0)
		velocity.x = 0.0
		velocity.z = 0.0
		move_and_slide()
		global_position.y = _ground_y
		# When stun ends, play Fall in reverse to get back up.
		if _stun_timer <= 0.0 and _npc != null and is_instance_valid(_npc):
			_recovering = true
			_recover_timer = _npc.get_anim_length("Fall")
			_npc.play_anim_reverse("Fall", 0.3)
			if multiplayer.has_multiplayer_peer():
				_sync_recover_start.rpc()
		return

	# Recovery: wait for Fall reverse to finish, then resume animation for current state.
	if _recovering:
		_recover_timer = maxf(_recover_timer - delta, 0.0)
		velocity.x = 0.0
		velocity.z = 0.0
		move_and_slide()
		global_position.y = _ground_y
		if _recover_timer <= 0.0:
			_recovering = false
			var resume_anim := _anim_for_state(_state)
			if _npc != null and is_instance_valid(_npc):
				_npc.play_anim_blend(resume_anim, 0.3)
			if multiplayer.has_multiplayer_peer():
				_sync_recover_done.rpc(_state, resume_anim)
			else:
				sync_state(_state, resume_anim)
		return

	match _state:
		PedestrianState.WALKING:
			if _routing_to_queue:
				if global_position.distance_to(_queue_target) < 0.35:
					_routing_to_queue = false
					velocity = Vector3.ZERO
					if _queue_arrived_cb.is_valid():
						_queue_arrived_cb.call()
				else:
					_walk_toward(_queue_target, delta)
				_apply_motion(delta)
				return

			if _waypoints.is_empty() or _waypoint_idx >= _waypoints.size():
				_apply_motion(delta)
				return

			var target := _waypoints[_waypoint_idx].global_position
			if global_position.distance_to(target) < 0.55:
				_arrive()
			else:
				_walk_toward(target, delta)

		PedestrianState.OFFERED:
			velocity = Vector3.ZERO
			if is_instance_valid(_offered_by_player):
				_facing_target = _face_basis(_offered_by_player.global_position)
				_is_rotating_to_face = true
			_offer_patience -= delta
			if _offer_patience <= 0.0:
				_offer_timeout()
			else:
				_refresh_patience_bar(_offer_patience / _offer_patience_max)

		PedestrianState.SERVING:
			velocity = Vector3.ZERO
			_feedback_timer -= delta
			if _feedback_timer <= 0.0:
				_resume_walking()

	_apply_motion(delta)


func _apply_motion(_delta: float) -> void:
	# Always use move_and_slide() — it handles floor following,
	# slopes, and surface transitions natively via CharacterBody3D.
	move_and_slide()
	# NPCs have collision_mask=0 (no floor detection), so re-lock Y to the
	# ground reference after movement to prevent drift/sinking.
	global_position.y = _ground_y


func _update_ground_height(delta: float) -> void:
	_ground_sample_timer -= delta
	if _ground_sample_timer > 0.0:
		return
	_ground_sample_timer = _GROUND_SAMPLE_INTERVAL
	var origin := global_position
	var query := PhysicsRayQueryParameters3D.create(
		origin + Vector3.UP * 1.5,
		origin + Vector3.DOWN * 2.5,
		3,
	)
	query.exclude = [get_rid()]
	var hit := get_world_3d().direct_space_state.intersect_ray(query)
	# Ignore hits on the delivery truck — otherwise the ray lands on the
	# truck's grid and the NPC snaps upward for a frame ("jumping" the truck).
	var hit_node := hit.get("collider") as Node
	while hit_node != null:
		if hit_node is DeliveryTruck:
			return
		hit_node = hit_node.get_parent()
	if not hit.is_empty() and (hit.get("normal", Vector3.UP) as Vector3).y > 0.5:
		_ground_y = (hit.get("position", origin) as Vector3).y + _visual_ground_offset


func _measure_visual_ground_offset() -> float:
	var lowest_y := INF
	for node in _npc.find_children("*", "MeshInstance3D", true, false):
		var mesh_instance := node as MeshInstance3D
		if mesh_instance == null or mesh_instance.mesh == null or not mesh_instance.visible:
			continue
		var bounds := mesh_instance.mesh.get_aabb()
		for x in [bounds.position.x, bounds.end.x]:
			for y in [bounds.position.y, bounds.end.y]:
				for z in [bounds.position.z, bounds.end.z]:
					var point := mesh_instance.global_transform * Vector3(x, y, z)
					lowest_y = minf(lowest_y, point.y)
	return maxf(0.0, global_position.y - lowest_y) if lowest_y < INF else 0.0


# ── Client-side interpolation ─────────────────────────────────────────────────
## Server-authoritative approach (like Schedule 1 / FishNet):
## The host runs all NPC logic and periodically syncs position+rotation
## via WorldSync.sync_transform(). Clients interpolate smoothly toward
## the received position. No client-side simulation — just interpolation.
## State changes (offered, serving, resume) use separate RPCs.

## Target position/rotation received from host via WorldSync.
## Client interpolates global_position toward this every frame.
var _net_target_pos: Vector3 = Vector3.ZERO
var _net_target_rot: Vector3 = Vector3.ZERO
var _has_net_target: bool = false
## Client-side: msec timestamp of the last transform sync received from the
## host (or of local spawn if none received yet). Used to self-remove stale
## copies that no longer exist on the host.
var _last_net_sync_msec: int = 0
var _ground_sample_timer: float = 0.0
const _GROUND_SAMPLE_INTERVAL: float = 0.12
const _NET_LERP_SPEED: float = 12.0 # How fast to interpolate toward target
## The host syncs every live NPC at ~10 Hz; a client copy that hasn't
## received a target for this long is a zombie from a missed despawn.
const _NET_STALE_MSEC: int = 8000


func _physics_client_interpolate(delta: float) -> void:
	# Self-cleanup: if the host hasn't synced this NPC for a while it no
	# longer exists there (missed despawn or lookup failure), so remove the
	# stale copy instead of leaving it walking in place forever.
	if Time.get_ticks_msec() - _last_net_sync_msec > _NET_STALE_MSEC:
		queue_free()
		return

	# Handle facing rotation (e.g. when offered/serving)
	if _is_rotating_to_face:
		var t := minf(delta * _ROTATION_SPEED, 1.0)
		var q := basis.get_rotation_quaternion().slerp(_facing_target.get_rotation_quaternion(), t)
		basis = Basis(q)
		if q.dot(_facing_target.get_rotation_quaternion()) > 0.999:
			basis = _facing_target
			_is_rotating_to_face = false

	# Interpolate position toward the last received target from the host
	if _has_net_target:
		var t := clampf(_NET_LERP_SPEED * delta, 0.0, 1.0)
		global_position = global_position.lerp(_net_target_pos, t)
		# Smoothly rotate toward target rotation
		var curr_q := basis.get_rotation_quaternion()
		var target_q := Quaternion.from_euler(_net_target_rot)
		basis = Basis(curr_q.slerp(target_q, t))

	# When walking, keep the walk animation playing; when stopped, idle.
	# Skip if stunned or recovering — the Fall animation is playing via
	# _sync_stun and should not be overridden by Walk/Idle.
	if _state == PedestrianState.WALKING and _stun_timer <= 0.0 and not _recovering:
		var dist_to_target := global_position.distance_to(_net_target_pos)
		if dist_to_target > 0.05:
			_npc.play_anim("Walk")
		else:
			_npc.play_anim("Idle")


## Called by WorldSync when a transform sync arrives. Sets the
## interpolation target instead of snapping position directly.
func net_set_target(pos: Vector3, rot: Vector3) -> void:
	_net_target_pos = pos
	_net_target_rot = rot
	_has_net_target = true
	_last_net_sync_msec = Time.get_ticks_msec()


# ── Multiplayer RPCs (host → clients) ────────────────────────────────────────
## Host: advance to next waypoint. Clients don't need this — they follow
## the host's position via WorldSync.sync_transform() interpolation.
func _advance_waypoint() -> void:
	_waypoint_idx += 1
	if _waypoint_idx >= _waypoints.size():
		# Despawn via WorldSync so clients remove this pedestrian too
		WorldSync.despawn_networked(self)
		return


func resume_route() -> void:
	_advance_waypoint()
	if is_instance_valid(self) and _npc != null and is_instance_valid(_npc):
		_npc.play_anim("Walk")


## Host: NPC was offered a free lemonade and stopped. Synced to clients.
func sync_offered(player_pos: Vector3) -> void:
	if not multiplayer.has_multiplayer_peer():
		return
	_sync_offered.rpc(player_pos)


## Host: NPC was served and is now in serving state. Synced to clients.
func sync_serving() -> void:
	if not multiplayer.has_multiplayer_peer():
		return
	_sync_serving.rpc()


## Host: update the feedback/order text on the NPC's bubble for clients.
func sync_show_order_text(spec: Variant) -> void:
	if not multiplayer.has_multiplayer_peer():
		return
	_sync_show_order_text.rpc(spec)


## Host: NPC resumed walking (after offer timeout or serving done). Synced.
func sync_resume(waypoint_idx: int) -> void:
	if not multiplayer.has_multiplayer_peer():
		return
	_sync_resume.rpc(waypoint_idx)


## Host: sync an arbitrary state change + animation to clients.
func sync_state(new_state: int, anim: String) -> void:
	if not multiplayer.has_multiplayer_peer():
		return
	_sync_state.rpc(new_state, anim)


@rpc("authority", "call_local", "reliable")
func _sync_state(new_state: int, anim: String) -> void:
	if multiplayer.is_server():
		return
	_state = new_state as PedestrianState
	if not is_stunned() and _npc != null and is_instance_valid(_npc):
		_npc.play_anim(anim)


## Host: start the recovery (Fall in reverse) on clients.
@rpc("authority", "call_local", "reliable")
func _sync_recover_start() -> void:
	if multiplayer.is_server():
		return
	_stun_timer = 0.0
	_recovering = true
	if _npc != null and is_instance_valid(_npc):
		_npc.play_anim_reverse("Fall", 0.3)


## Host: finish stun recovery on clients and resume the current state's animation.
@rpc("authority", "call_local", "reliable")
func _sync_recover_done(new_state: int, anim: String) -> void:
	if multiplayer.is_server():
		return
	_stun_timer = 0.0
	_recovering = false
	_state = new_state as PedestrianState
	if _npc != null and is_instance_valid(_npc):
		_npc.play_anim_blend(anim, 0.3)


@rpc("authority", "call_local", "reliable")
func _sync_walk_to_queue(target: Vector3) -> void:
	if multiplayer.is_server():
		return
	_routing_to_queue = true
	_ground_snapped = false
	_snap_attempts = 0
	_queue_target = target
	_npc.play_anim("Walk")


@rpc("authority", "call_local", "reliable")
func _sync_queue_target(target: Vector3) -> void:
	if multiplayer.is_server():
		return
	_queue_target = target


## Yaw-only facing toward a world position — looking_at with the raw
## offset tilts the model when the player is on a step or curb, and a
## near-zero offset leaves facing arbitrary.
func _face_basis(target_pos: Vector3) -> Basis:
	var dir := target_pos - global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return basis
	return Basis.looking_at(dir.normalized(), Vector3.UP)


@rpc("authority", "call_local", "reliable")
func _sync_offered(player_pos: Vector3) -> void:
	if multiplayer.is_server():
		return
	_state = PedestrianState.OFFERED
	velocity = Vector3.ZERO
	_facing_target = _face_basis(player_pos)
	_is_rotating_to_face = true
	_show_order_text(tr(_OFFER_TEXT))
	_offer_patience = _offer_patience_max
	if _patience_circle:
		_patience_circle.visible = true
		_refresh_patience_bar(1.0)
	_npc.play_anim("Talk")


@rpc("authority", "call_local", "reliable")
func _sync_serving() -> void:
	if multiplayer.is_server():
		return
	_state = PedestrianState.SERVING
	velocity = Vector3.ZERO
	_hide_order_bubble()
	if _patience_circle:
		_patience_circle.visible = false
	_npc.play_anim("Talk")


@rpc("authority", "call_local", "reliable")
func _sync_show_order_text(spec: Variant) -> void:
	if multiplayer.is_server():
		return
	_show_order_text(RecipeEvaluator.loc_text(spec))


@rpc("authority", "call_local", "reliable")
func _sync_resume(waypoint_idx: int) -> void:
	if multiplayer.is_server():
		return
	_state = PedestrianState.WALKING
	_is_rotating_to_face = false
	_waypoint_idx = waypoint_idx
	_hide_order_bubble()
	if _patience_circle:
		_patience_circle.visible = false
	_npc.play_anim("Walk")


func _ensure_people_manager() -> bool:
	if _people_manager != null and is_instance_valid(_people_manager):
		return true
	if get_tree() == null or get_tree().current_scene == null:
		return false
	_people_manager = get_tree().current_scene.find_child("PeopleManager", true, false)
	return _people_manager != null


func _get_convert_chance() -> float:
	if _ensure_people_manager():
		return _people_manager.call("get_pedestrian_convert_chance", GameState.popularity)
	return Balancing.pedestrian_convert_chance(GameState.popularity)


func _arrive() -> void:
	if _waypoint_idx == 2:
		_npc.resume_anim("Walk")
	if _waypoint_idx == 5:
		_npc.pause_anim()
	if _state != PedestrianState.WALKING:
		return
	var wp := _waypoints[_waypoint_idx]

	if wp.convertable:
		# The spawner decides which stand (if any) wins this pedestrian.
		# Only attempt conversion once per pedestrian so the numbers stay
		# predictable: total customers can never exceed total pedestrians.
		if not _conversion_attempted:
			_conversion_attempted = true
			wants_to_join.emit(self)
		else:
			# Already tried here and were rejected / offered a sample — keep
			# walking past this waypoint instead of getting stuck.
			_advance_waypoint()
		return
	_advance_waypoint()


func _walk_toward(target: Vector3, delta: float) -> void:
	var dir := (target - global_position).normalized()
	dir.y = 0.0
	velocity.x = dir.x * walk_speed
	velocity.z = dir.z * walk_speed
	if dir.length_squared() > 0.01:
		var target_basis := Basis.looking_at(dir, Vector3.UP)
		var t := minf(delta * 10.0, 1.0)
		var q := basis.get_rotation_quaternion().slerp(target_basis.get_rotation_quaternion(), t)
		basis = Basis(q)


func is_stunned() -> bool:
	return _stun_timer > 0.0 or _recovering


func _anim_for_state(s: PedestrianState) -> String:
	match s:
		PedestrianState.WALKING:
			return "Walk"
		PedestrianState.OFFERED, PedestrianState.SERVING:
			return "Talk"
		_:
			return "Idle"


func can_interact() -> bool:
	return _state == PedestrianState.WALKING and not is_stunned()


## Stopped by a player and waiting for the free sample cup.
func is_awaiting_sample() -> bool:
	return _state == PedestrianState.OFFERED and not is_stunned()


## Stun the pedestrian (host-authoritative). Called when hit by thrown trash.
## The NPC plays Fall, holds the last frame for _STUN_DOWN_DURATION seconds,
## then plays Fall in reverse to get back up and resumes their current state.
func stun(_duration: float) -> void:
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		return
	_pre_stun_state = _state
	_pre_stun_anim = _anim_for_state(_state)
	_stun_timer = _STUN_DOWN_DURATION
	_recovering = false
	# Play the Fall animation once (plays, then holds last frame).
	if _npc != null and is_instance_valid(_npc):
		_npc_base_rot = _npc.rotation
		_npc.play_anim_once("Fall", 0.2)
	# Sync to clients so they see the fall.
	if multiplayer.has_multiplayer_peer():
		_sync_stun.rpc(_STUN_DOWN_DURATION)


## Client-side: apply the fall from host sync.
@rpc("authority", "call_local", "reliable")
func _sync_stun(duration: float) -> void:
	if multiplayer.is_server():
		return # Host already applied it
	_pre_stun_state = _state
	_pre_stun_anim = _anim_for_state(_state)
	_stun_timer = duration
	_recovering = false
	if _npc != null and is_instance_valid(_npc):
		_npc_base_rot = _npc.rotation
		_npc.play_anim_once("Fall", 0.2)


## Client → host: request to offer free lemonade to this pedestrian.
## The host processes it and syncs the state change back to all clients.
func request_offer(peer_id: int) -> void:
	if multiplayer.is_server():
		# Already the host — process directly
		var player := _find_player_by_peer(peer_id)
		if player != null:
			offer_free_lemonade(player)
	else:
		_request_offer.rpc_id(1, peer_id)


@rpc("any_peer", "reliable")
func _request_offer(peer_id: int) -> void:
	if not multiplayer.is_server():
		return
	var player := _find_player_by_peer(peer_id)
	if player != null:
		offer_free_lemonade(player)


## Client → host: request to serve a filled cup to this pedestrian.
func request_serve(peer_id: int, recipe: Dictionary) -> void:
	if multiplayer.is_server():
		var player := _find_player_by_peer(peer_id)
		if player != null:
			# Set recipe data on the host's copy of the player for try_serve
			player.held_item_data["recipe"] = recipe
			try_serve(player)
	else:
		var player := WorldSync.get_local_player()
		if player != null:
			player.held_item_data["serve_pending"] = true
			# Optimistic: the cup leaves the hand now; _serve_result
			# restores it if the host didn't consume it.
			_pending_serve_recipes[peer_id] = recipe.duplicate(true)
			player.inventory.clear_held()
			get_tree().create_timer(3.0).timeout.connect(_expire_pending_serve.bind(peer_id))
		_request_serve.rpc_id(1, peer_id, recipe)


@rpc("any_peer", "reliable")
func _request_serve(peer_id: int, recipe: Dictionary) -> void:
	if not multiplayer.is_server() or multiplayer.get_remote_sender_id() != peer_id:
		return
	var player := _find_player_by_peer(peer_id) as Player
	if player != null:
		player.held_item = HeldItem.CUP_FILLED
		player.held_item_data = { "recipe": recipe }
		try_serve(player)
		var consumed := player.held_item == HeldItem.NONE
		if not consumed:
			player.inventory.clear_held()
		_serve_result.rpc_id(peer_id, consumed)


@rpc("authority", "reliable")
func _serve_result(consumed: bool) -> void:
	var player := WorldSync.get_local_player() as Player
	if player == null:
		return
	player.held_item_data.erase("serve_pending")
	var stored: Dictionary = _pending_serve_recipes.get(player.get_multiplayer_authority(), { })
	_pending_serve_recipes.erase(player.get_multiplayer_authority())
	if consumed:
		if player.held_item == HeldItem.CUP_FILLED:
			player.inventory.clear_held()
	elif player.held_item == HeldItem.NONE and not stored.is_empty():
		# Optimistic clear was wrong — put the cup back in hand.
		var cup_color: Color = stored.get("color", Color(0.0, 0.0, 0.0, -1.0))
		player.inventory.set_held(
			HeldItem.CUP_FILLED,
			{ "recipe": stored },
			Cup.make_hand_mesh(true, cup_color),
		)


## The serve result never arrived — restore the optimistically-removed
## cup so it isn't lost to a dropped RPC.
func _expire_pending_serve(peer_id: int) -> void:
	if not _pending_serve_recipes.has(peer_id):
		return
	var stored: Dictionary = _pending_serve_recipes[peer_id]
	_pending_serve_recipes.erase(peer_id)
	var player := WorldSync.get_local_player() as Player
	if player == null or player.get_multiplayer_authority() != peer_id:
		return
	if player.held_item != HeldItem.NONE:
		return
	var cup_color: Color = stored.get("color", Color(0.0, 0.0, 0.0, -1.0))
	player.inventory.set_held(
		HeldItem.CUP_FILLED,
		{ "recipe": stored },
		Cup.make_hand_mesh(true, cup_color),
	)


## Find a player node by peer ID. Players are named by peer ID under Players/.
func _find_player_by_peer(peer_id: int) -> Node:
	var players := get_tree().current_scene.get_node_or_null("Players")
	if players == null:
		return null
	return players.get_node_or_null(str(peer_id))


func offer_free_lemonade(player: Node) -> void:
	if _state != PedestrianState.WALKING or _routing_to_queue or is_stunned():
		return
	_state = PedestrianState.OFFERED
	_offered_by_player = player as Node3D
	# Talking counts as discovering the NPC; charge it to the offerer's
	# stand (matters in versus where two stands exist).
	var offerer := player as Player
	if offerer != null and offerer.assigned_stand != null \
			and is_instance_valid(offerer.assigned_stand):
		offerer.assigned_stand.record_npc_encounter(npc_id)
	_resume_waypoint_idx = _waypoint_idx
	velocity = Vector3.ZERO
	_offer_patience = _offer_patience_max
	_show_order_text(tr(_OFFER_TEXT))
	if _patience_circle:
		_patience_circle.visible = true
		_refresh_patience_bar(1.0)
	_npc.play_anim("Talk")
	if _offered_by_player:
		_facing_target = _face_basis(_offered_by_player.global_position)
		_is_rotating_to_face = true
	# Sync to clients
	sync_offered(_offered_by_player.global_position if _offered_by_player else global_position)


func try_serve(player: Node) -> void:
	if _state != PedestrianState.OFFERED or is_stunned():
		return
	var p := player as Player
	if p == null or p.held_item != HeldItem.CUP_FILLED:
		return
	var recipe: Dictionary = p.held_item_data.get("recipe", { })
	p.inventory.clear_held()
	_state = PedestrianState.SERVING
	_offered_by_player = null
	_hide_order_bubble()
	if _patience_circle:
		_patience_circle.visible = false

	# Free-sample NPCs give deterministic feedback — every off-ideal axis is
	# named, no unhappy-chance rolls hiding real problems.
	var result := RecipeEvaluator.evaluate_detailed(recipe, GameState.temperature, "", true)
	# Free samples count the same way — a clean cup marks that fruit on
	# their bar.
	if p.assigned_stand != null and is_instance_valid(p.assigned_stand):
		var f := str(recipe.get("fruit_type", ""))
		p.assigned_stand.record_npc_encounter(
			npc_id,
			[f] if result.complaints.is_empty() and f != "" else [],
			p.get_multiplayer_authority(),
		)
		OnboardingManager.report(p.assigned_stand, "sample_served")
	Analytics.record_batch_feedback(
		p.assigned_stand,
		recipe,
		result.complaints,
		true,
		get_instance_id(),
	)
	# Broadcast as a spec, not the translated string — each peer renders
	# the feedback in its own language (see RecipeEvaluator.loc_text).
	var feedback_spec := {
		"fb": {
			"complaints": result.complaints.duplicate(),
			"deltas": {
				"snapshot": { "fruit_type": str(recipe.get("fruit_type", "")) },
				"fruit_delta": result.fruit_delta,
				"sugar_delta": result.sugar_delta,
				"ice_delta": result.ice_delta,
			},
		},
	}
	_show_order_text(RecipeEvaluator.loc_text(feedback_spec))

	# Free lemonade samples give a small popularity boost for any real drink;
	# plain water gives nothing.
	var fruit_count := float(recipe.get("fruit_count", recipe.get("lemons", 0.0)))
	var fruit_type := str(recipe.get("fruit_type", ""))
	if fruit_count > 0.0 and fruit_type != "":
		var stand_name := ""
		if p.assigned_stand != null and is_instance_valid(p.assigned_stand):
			stand_name = p.assigned_stand.name
		Balancing.adjust_popularity_for_stand(stand_name, 2.0)

	# Sync to clients — serving first so its hide doesn't clobber the feedback text
	sync_serving()
	sync_show_order_text(feedback_spec)
	_npc.play_anim("Talk")
	_feedback_timer = 2.5


func _offer_timeout() -> void:
	_hide_order_bubble()
	if _patience_circle:
		_patience_circle.visible = false
	_resume_walking()


func _resume_walking() -> void:
	_state = PedestrianState.WALKING
	_offered_by_player = null
	_offer_patience = 0.0
	_is_rotating_to_face = false
	_waypoint_idx = _resume_waypoint_idx
	_hide_order_bubble()
	if _patience_circle:
		_patience_circle.visible = false
	_npc.play_anim("Walk")
	# Sync to clients
	sync_resume(_waypoint_idx)


func _show_order_text(text: String) -> void:
	if _ui_label == null:
		return
	_prompt_active = false
	if _prompt_label:
		_prompt_label.visible = false
	_ui_label.text = text
	_ui_label.visible = true
	if text != "" and _npc != null:
		AudioManager.play_npc_dialogue(global_position, _npc.voice_pitch)
	if _ui_panel:
		_resize_order_panel()


func _build_order_bubble() -> void:
	# SubViewport-rendered panel on a billboarded Sprite3D — the bubble is
	# a fixed-size world-space element (same pattern as the patience
	# circle) that draws through geometry via no_depth_test.
	_bubble_viewport = SubViewport.new()
	_bubble_viewport.name = "OrderBubbleViewport"
	_bubble_viewport.transparent_bg = true
	# Only render while the bubble sprite is actually showing — with
	# ~20 NPCs live, UPDATE_ALWAYS was dozens of hidden viewport passes
	# every frame for no benefit.
	_bubble_viewport.render_target_update_mode = SubViewport.UPDATE_WHEN_VISIBLE
	_bubble_viewport.disable_3d = true
	_bubble_viewport.size = Vector2i(64, 64)
	add_child(_bubble_viewport)

	_ui_panel = Panel.new()
	_ui_panel.name = "OrderPanel"
	_ui_panel.visible = false
	_ui_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.0, 0.0, 0.0, 0.78)
	var corner := int(5 * BUBBLE_UI_SCALE)
	sb.corner_radius_top_left = corner
	sb.corner_radius_top_right = corner
	sb.corner_radius_bottom_left = corner
	sb.corner_radius_bottom_right = corner
	_ui_panel.add_theme_stylebox_override("panel", sb)
	_bubble_viewport.add_child(_ui_panel)

	_ui_label = Label.new()
	_ui_label.name = "OrderLabel"
	_ui_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_ui_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_ui_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	# Render at BUBBLE_UI_SCALE× font size — Control scaling would just
	# bitmap-upscale the rasterized glyphs and look pixelated.
	_ui_label.add_theme_font_size_override("font_size", int(12 * BUBBLE_UI_SCALE))
	_ui_label.visible = false
	_ui_panel.add_child(_ui_label)

	# Interact prompt — same panel, but a RichTextLabel so it can carry
	# the LMB mouse icon inline like the HUD hints do.
	_prompt_label = RichTextLabel.new()
	_prompt_label.name = "PromptLabel"
	_prompt_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_prompt_label.bbcode_enabled = true
	_prompt_label.fit_content = true
	_prompt_label.scroll_active = false
	_prompt_label.autowrap_mode = TextServer.AUTOWRAP_OFF
	_prompt_label.add_theme_font_size_override("normal_font_size", int(12 * BUBBLE_UI_SCALE))
	_prompt_label.add_theme_font_size_override("bold_font_size", int(12 * BUBBLE_UI_SCALE))
	_prompt_label.visible = false
	# Parented to the viewport, not the panel — the prompt renders with
	# no panel behind it, so it must outlive _ui_panel being hidden.
	_bubble_viewport.add_child(_prompt_label)

	_bubble_sprite = Sprite3D.new()
	_bubble_sprite.name = "OrderBubble"
	_bubble_sprite.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_bubble_sprite.double_sided = true
	_bubble_sprite.no_depth_test = true
	# Same as customer.gd — draw last among transparents so nearby
	# transparent meshes (pitcher liquid) can't paint over the bubble.
	_bubble_sprite.render_priority = 127
	_bubble_sprite.shaded = false
	_bubble_sprite.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_bubble_sprite.pixel_size = BUBBLE_PIXEL_SIZE
	_bubble_sprite.position = BUBBLE_LOCAL_POS
	_bubble_sprite.texture = _bubble_viewport.get_texture()
	_bubble_sprite.visible = false
	_bubble_sprite.add_to_group("npc_bubble")
	add_child(_bubble_sprite)
	_apply_ui_tonemap_comp(_bubble_sprite)
	if not Engine.is_editor_hint():
		# Bound method, not a lambda: the connection must die with this NPC
		# instead of piling up on the EventBus autoload.
		EventBus.exposure_changed.connect(_on_exposure_changed_bubble)


func _build_patience_circle() -> void:
	var viewport := SubViewport.new()
	viewport.name = "PatienceViewport"
	viewport.transparent_bg = true
	viewport.render_target_update_mode = SubViewport.UPDATE_WHEN_VISIBLE
	viewport.disable_3d = true
	viewport.size = Vector2i(128, 128)
	add_child(viewport)

	var tex := _create_ring_texture(128, 0.15)

	_patience_progress = TextureProgressBar.new()
	_patience_progress.name = "PatienceProgress"
	_patience_progress.size = Vector2(128, 128)
	_patience_progress.fill_mode = TextureProgressBar.FILL_CLOCKWISE
	_patience_progress.nine_patch_stretch = false
	_patience_progress.texture_progress = tex
	_patience_progress.tint_progress = Color.WHITE
	_patience_progress.max_value = 1000.0
	_patience_progress.value = 1000.0
	_patience_progress.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	viewport.add_child(_patience_progress)

	_patience_circle = Sprite3D.new()
	_patience_circle.name = "PatienceCircle"
	_patience_circle.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_patience_circle.double_sided = true
	_patience_circle.no_depth_test = true
	_patience_circle.render_priority = 127
	_patience_circle.shaded = false
	_patience_circle.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_patience_circle.pixel_size = 0.0012
	_patience_circle.position = Vector3(0, 2.2, 0)
	_patience_circle.texture = viewport.get_texture()
	add_child(_patience_circle)
	_apply_ui_tonemap_comp(_patience_circle)
	if not Engine.is_editor_hint():
		EventBus.exposure_changed.connect(_on_exposure_changed_patience)


func _on_exposure_changed_bubble(exposure: float) -> void:
	if _bubble_sprite != null:
		_apply_ui_tonemap_comp(_bubble_sprite, exposure)


func _on_exposure_changed_patience(exposure: float) -> void:
	if _patience_circle != null:
		_apply_ui_tonemap_comp(_patience_circle, exposure)


func _apply_ui_tonemap_comp(sprite: Sprite3D, exposure: float = 1.0) -> void:
	var mat := ShaderMaterial.new()
	mat.shader = Customer.get_ui_tonemap_shader()
	mat.set_shader_parameter("tex", sprite.texture)
	mat.set_shader_parameter("boost", 1.0 / exposure)
	mat.render_priority = 127
	sprite.material_override = mat


func _resize_order_panel() -> void:
	if _ui_panel == null or _ui_label == null:
		return
	var content: Control = _prompt_label \
			if _prompt_label != null and _prompt_label.visible else _ui_label
	var label_size := content.get_combined_minimum_size()
	var pad := Vector2(8, 4) * BUBBLE_UI_SCALE
	_ui_panel.size = label_size + pad * 2
	_ui_label.position = pad
	_ui_label.size = label_size
	if _prompt_label:
		_prompt_label.position = pad
		_prompt_label.size = label_size
	# The label already renders at BUBBLE_UI_SCALE× font size, so the
	# viewport matches the panel one-to-one.
	if _bubble_viewport != null:
		_bubble_viewport.size = Vector2i(_ui_panel.size.ceil())
	_ui_panel.visible = true
	if _bubble_sprite:
		_bubble_sprite.visible = true


func _hide_order_bubble() -> void:
	_prompt_active = false
	if _ui_panel:
		_ui_panel.visible = false
	if _ui_label:
		_ui_label.visible = false
	if _prompt_label:
		_prompt_label.visible = false
	if _bubble_sprite:
		_bubble_sprite.visible = false


## Shows a world-space "Talk to X" prompt where the dialogue bubble
## appears, driven by the interactable's highlight. Local-only — never
## synced, so it can't fight the order bubble on other peers.
func _is_regular(p: Node) -> bool:
	## True when this NPC's perfect-cup counter is maxed for the
	## interacting player's stand.
	var s: Node = p.get("assigned_stand") if p != null else null
	if s == null or npc_id < 0:
		return false
	var entry: Dictionary = s.get_npc_collection().get(npc_id, { })
	return StandUnit.npc_is_regular(entry)


func show_interact_prompt(player: Node) -> void:
	if _prompt_active or _ui_label == null or _ui_panel == null:
		return
	# A real dialogue/order bubble is already up — don't stomp it.
	if _ui_panel.visible:
		return
	var who := npc_display_name()
	var p := player as Player
	var action: String
	if p != null and p.held_item == HeldItem.CUP_FILLED:
		action = "serve %s lemonade" % who if who != "" else "serve lemonade"
	elif who != "":
		action = "talk to %s" % who
	else:
		action = "talk"
	var icon_h := int(12 * BUBBLE_UI_SCALE)
	if _is_regular(p):
		action += "  [color=#e84855][font_size=%d]♥[/font_size][/color]" % icon_h
	var icon: Texture2D = load(MOUSE_ICON_PATH)
	var icon_w := int(icon_h * float(icon.get_width()) / float(icon.get_height()))
	_prompt_label.text = "[img=%dx%d]%s[/img]  %s" % [icon_w, icon_h, MOUSE_ICON_PATH, action]
	_prompt_active = true
	_ui_label.visible = false
	_prompt_label.visible = true
	_resize_order_panel()


func hide_interact_prompt() -> void:
	if not _prompt_active:
		return
	_hide_order_bubble()


func _refresh_patience_bar(ratio: float) -> void:
	if _patience_progress == null:
		return
	var percent := int(ratio * 100.0)
	if percent == _last_patience_percent:
		return
	_last_patience_percent = percent
	_patience_progress.value = ratio * _patience_progress.max_value


func _ignore_customer_collisions() -> void:
	if not is_inside_tree():
		return
	for node in get_tree().get_nodes_in_group("customers"):
		var other := node as CollisionObject3D
		if other == null or other == self or not is_instance_valid(other):
			continue
		PhysicsServer3D.body_add_collision_exception(get_rid(), other.get_rid())
		PhysicsServer3D.body_add_collision_exception(other.get_rid(), get_rid())


## Disables physics collision on clients while keeping collision shapes
## enabled for raycast interaction. Called on clients since NPC
## positions are synced from the host.
func _disable_collision() -> void:
	collision_layer = 0
	collision_mask = 0


func _create_white_texture(size: int = 4) -> ImageTexture:
	var img := Image.create(size, size, false, Image.FORMAT_RGBA8)
	img.fill(Color.WHITE)
	return ImageTexture.create_from_image(img)


static var _ring_texture_cache: Dictionary = { }


func _create_ring_texture(size: int = 128, inner_ratio: float = 0.15) -> ImageTexture:
	var key := "%d_%.3f" % [size, inner_ratio]
	if _ring_texture_cache.has(key):
		return _ring_texture_cache[key]
	var img := Image.create(size, size, false, Image.FORMAT_RGBA8)
	img.fill(Color(1, 1, 1, 0))
	var center := int(size / 2.0)
	var outer := int(size / 2.0)
	var inner := int(outer * inner_ratio)
	var outer_sq := outer * outer
	var inner_sq := inner * inner
	for x in range(size):
		var dx := x - center
		var dx_sq := dx * dx
		for y in range(size):
			var d_sq := dx_sq + (y - center) * (y - center)
			if d_sq <= outer_sq and d_sq >= inner_sq:
				img.set_pixel(x, y, Color.WHITE)
	var tex := ImageTexture.create_from_image(img)
	_ring_texture_cache[key] = tex
	return tex


func _create_rounded_panel_texture(
	width: int,
	height: int,
	color: Color,
	corner: int,
) -> ImageTexture:
	var img := Image.create(width, height, false, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))
	var r := clampi(corner, 0, int(mini(width, height) / 2.0))
	for x in range(width):
		var nx := clampi(x, r, width - r - 1)
		var dx := x - nx
		var dx_sq := dx * dx
		for y in range(height):
			var ny := clampi(y, r, height - r - 1)
			var dy := y - ny
			if dx_sq + dy * dy <= r * r:
				img.set_pixel(x, y, color)
	return ImageTexture.create_from_image(img)
