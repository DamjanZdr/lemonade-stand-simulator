class_name Customer
extends CharacterBody3D
## Runtime-spawned NPC. Walks to queue spot, waits, receives/rejects lemonade, leaves.

enum CustomerState {
	WALKING,
	WAITING,
	RECEIVING,
	REACTING,
	LEAVING,
	AWAITING_PAYMENT,
}

var queue_position: Vector3 = Vector3.ZERO
var queue_slot: int = 0 # 0 = active (faces counter), 1+ = queued (faces front of queue)
var queue_face_dir: Vector3 = Vector3(1, 0, 0) # set by spawner
var counter_face_dir: Vector3 = Vector3(0, 0, 1) # set by spawner
var patience_max: float = Balancing.PATIENCE_BASE
var patience: float = 0.0
var _order_taken: bool = false


## Read-only view for snapshot serialization — the flag itself stays
## private to the order flow.
func is_order_taken() -> bool:
	return _order_taken


## WorldSync snapshot restore: applies the synced state + order-taken
## flag through the same path live syncs use.
func apply_client_state(new_state: int, anim: String, order_taken: bool) -> void:
	_order_taken = order_taken
	_sync_state(new_state, anim)
var serve_patience_max: float = Balancing.PATIENCE_BASE
var state: CustomerState = CustomerState.WALKING
## Stun timer: when > 0, the customer is down (Fall animation, holding last frame).
var _stun_timer: float = 0.0
const _STUN_DOWN_DURATION: float = 2.0

## Order-bubble world rendering: the UI panel renders at BUBBLE_UI_SCALE×
## font resolution into a SubViewport, shown on a billboarded Sprite3D.
## The bubble joins group "npc_bubble" so the outline overlay can skip
## drawing hover outlines over its screen area.
const BUBBLE_UI_SCALE: float = 4.0
const BUBBLE_PIXEL_SIZE: float = 0.0013
const BUBBLE_LOCAL_POS := Vector3(0.0, 1.3, 0.0)
const MOUSE_ICON_PATH := "res://assets/textures/ui/upgrades/mouse indicator.png"
const CASH_ICON_PATH := "res://assets/textures/ui/products/cash.png"

## Recovery: playing Fall in reverse to get back up.
var _recovering: bool = false
var _recover_timer: float = 0.0

## State saved before stun to restore after recovery.
var _pre_stun_state: CustomerState = CustomerState.WALKING
var _pre_stun_anim: String = "Walk"

## Upright rotation of NPCBody (saved before Fall animation).
var _npc_base_rot: Vector3 = Vector3.ZERO
## Remaining order: fruit_type -> cups still needed. Set by the spawner
## before the customer engages; mutated as the price-check removes items
## and as cups are correctly served.
var order: Dictionary = { }
## Which stand this customer is queued at / buying from. Set by the
## CustomerSpawner that spawned this customer. Used to credit payment to
## the correct stand instead of a single shared pot once there's more than
## one stand in the world.
var stand: StandUnit = null


## Price for a fruit type. Once the customer has seen and agreed to the
## order's prices (price check ran), the price they saw is locked in —
## a priceboard change afterwards must not change what they pay.
func _get_price(fruit_type: String) -> float:
	if _locked_prices.has(fruit_type):
		return _locked_prices[fruit_type]
	if stand:
		return stand.get_price(fruit_type)
	return GameState.get_price(fruit_type)
## True once the one-time price-check reaction has run for this visit.


var _price_checked: bool = false
## True while the price-check's sequence of "too expensive"/"so cheap"
## messages is being shown, to block serving/re-triggering.
var _price_checking: bool = false
## Sum of the price paid for each correctly-matched cup served so far.
var _accumulated_price: float = 0.0
## Per-fruit prices snapshotted at the moment the customer saw and
## accepted the order. The priceboard only affects customers whose
## price check hasn't run yet.
var _locked_prices: Dictionary = { }
## First quality complaint hit across all correctly-served cups (e.g.
## too_sweet); empty string means everything served was spot-on so far.
var _best_complaint: String = ""
## Immutable cup snapshots and axis complaints, retained until feedback is shown.
var _served_evaluations: Array[Dictionary] = []
var _outcome: String = ""
var _waiting_for_change: bool = false
var _change_callable: Callable = Callable()
var _change_due_cents: int = 0
var _change_voice_played: bool = false
var _last_tendered_cents: int = 0
var _serving_peer_id: int = 1
## The stand member who clicked to collect payment and is running the
## till. 0 until someone claims the waiting customer — the serving peer
## and the paying peer can be different players.
var _paying_peer_id: int = 0
var _served_by_assistant: bool = false
## What the customer handed over (in dollars), shown alongside how much is
## still owed while the player makes change.
var _payment_amount: float = 0.0
## Tip credited on top of the sale when this customer is a regular
## (10 perfect cups in the stand's NPC collection).
var _tip_amount: float = 0.0
## Cash actually kept after making change (price + tip minus any over-tender);
## -1 when no change step ran and the price itself is the revenue.
var _sale_revenue: float = -1.0
var _feedback_text: String = ""
## Parallel broadcast form of _feedback_text — clients resolve it into
## their own language instead of receiving the host's translated string.
var _feedback_spec: Variant = null
## Client-side: recipes of cups optimistically removed from hand while a
## serve request is in flight, so a rejected serve can restore them.
var _pending_serve_recipes: Dictionary = { }
var _facing_target: Basis = Basis.IDENTITY
var _is_rotating_to_face: bool = false
const _ROTATION_SPEED: float = 10.0

var _leave_waypoints: Array[PedestrianWaypoint] = []
var _leave_waypoint_idx: int = 0

const _ENGAGE_LOOK_RANGE: float = 3.5
var _engaged_with_player: bool = false
var _engaged_player: Node3D = null
var _default_facing_target: Basis = Basis.IDENTITY
var _pending_disengage: bool = false
var _talk_anim_playing: bool = false

@onready var emoji_anchor: Node3D = $EmojiAnchor
@onready var emoji_display: Node = $EmojiAnchor/EmojiDisplay
@onready var order_label: Label3D = $EmojiAnchor/OrderLabel
@onready var _npc: Node3D = $NPCBody

var _bubble_viewport: SubViewport = null
var _bubble_sprite: Sprite3D = null
var _ui_label: Label = null
var _prompt_label: RichTextLabel = null
var _prompt_active := false
var _ui_panel: Panel = null

var _patience_circle: Sprite3D = null
var _patience_progress: TextureProgressBar = null
var _order_icon: TextureRect = null
var _order_count_label: Label = null
var _order_unknown_label: Label = null
var _order_dialogue_left: float = 0.0
var _last_patience_percent: int = -1

# Throttle patience-bar network sync: only send when the ratio changes by
# at least 5% or 0.5s has elapsed. The bar depletes slowly, so per-frame
# reliable RPCs are wasteful and scale badly with customer count.
var _last_patience_sync_ratio: float = -1.0
var _last_patience_sync_ms: int = 0
const PATIENCE_SYNC_THRESHOLD: float = 0.05
const PATIENCE_SYNC_INTERVAL_MS: int = 500

var _preserve_appearance: bool = false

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


func preserve_appearance() -> void:
	_preserve_appearance = true


func refresh_stand_patience() -> void:
	var sunroof_bonus: float = UpgradeManager.get_effect_total_for_stand(
		"sunroof",
		stand.name if stand != null else "",
	)
	var bonus: float = 1.0 + sunroof_bonus
	serve_patience_max = Balancing.PATIENCE_BASE * bonus # Phase 2
	patience_max = Balancing.PATIENCE_BASE * bonus * 0.5 # Phase 1
	patience = patience_max


func _ready() -> void:
	_ground_y = global_position.y
	_visual_ground_offset = _measure_visual_ground_offset()
	_ground_sample_timer = randf() * _GROUND_SAMPLE_INTERVAL
	up_direction = Vector3.UP
	floor_max_angle = deg_to_rad(60.0)
	floor_snap_length = 0.3
	floor_constant_speed = true
	floor_stop_on_slope = false
	floor_block_on_wall = false
	# Sunroof belongs to the stand this customer is headed to.
	refresh_stand_patience()
	EventBus.debug_force_happy_serve.connect(debug_force_happy)
	if not NetworkManager.peer_disconnected.is_connected(_on_peer_disconnected):
		NetworkManager.peer_disconnected.connect(_on_peer_disconnected)
	if npc_id >= 0 and NpcRoster.has_id(npc_id):
		_npc.apply_appearance(NpcRoster.get_entry(npc_id))
	elif not _preserve_appearance:
		if appearance_seed != 0:
			_npc.appearance_seed = appearance_seed
		_npc.randomize_appearance()
	_npc.play_anim("Walk")
	_build_order_bubble()
	_build_patience_circle()
	_refresh_patience_bar(1.0)
	# Hide legacy order/patience nodes if they still exist in the scene.
	for legacy_name in [
		"PatienceBar",
		"PatienceBarBG",
		"EmojiAnchor/OrderLabel",
		"EmojiAnchor/OrderPanel",
	]:
		var node := get_node_or_null(legacy_name)
		if node:
			node.visible = false
	# Ensure both hand-held cash pickups start hidden. They are purely
	# visual — clicking the customer body drives the payment flow, so the
	# bill itself must never eat interaction raycasts.
	for cp_name in ["CashPoint/CashPickup", "CashPoint2/CashPickup"]:
		var cp := _npc.get_node_or_null(cp_name) as CashPickup
		if cp:
			cp.visible = false
			cp.interactive = false
			cp.hide_on_interact = true
	add_to_group("customers")
	_ignore_pedestrian_collisions()
	# Clients don't need collision — positions are synced from host.
	# Disabling collision shapes saves physics processing on clients.
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		_disable_collision()
		# Grace period for the stale-sync watchdog starts at spawn; the
		# first host transform batch should arrive within ~100-200 ms.
		_last_net_sync_msec = Time.get_ticks_msec()


func _exit_tree() -> void:
	# Clean up any remaining change-flow signal connections so stale
	# ONE_SHOT connections don't get consumed by the next customer's
	# change_finalized event.
	if EventBus.change_tendered_updated.is_connected(_forward_change_tendered):
		EventBus.change_tendered_updated.disconnect(_forward_change_tendered)
	if EventBus.change_finalized.is_connected(_forward_change_finalized):
		EventBus.change_finalized.disconnect(_forward_change_finalized)
	if EventBus.change_tendered_updated.is_connected(_on_change_tendered):
		EventBus.change_tendered_updated.disconnect(_on_change_tendered)
	if _change_callable.is_valid() and EventBus.change_finalized.is_connected(_change_callable):
		EventBus.change_finalized.disconnect(_change_callable)
	if NetworkManager.peer_disconnected.is_connected(_on_peer_disconnected):
		NetworkManager.peer_disconnected.disconnect(_on_peer_disconnected)


func _on_peer_disconnected(peer_id: int) -> void:
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		return
	if not _waiting_for_change or _paying_peer_id != peer_id or state != CustomerState.REACTING:
		return
	# Paying peer disconnected mid-change: return to AWAITING_PAYMENT so
	# another stand member can collect payment instead of softlocking Slot 0.
	_paying_peer_id = 0
	_last_tendered_cents = 0
	_change_voice_played = false
	state = CustomerState.AWAITING_PAYMENT
	_hide_order_bubble()
	if _patience_circle != null:
		_patience_circle.visible = true
	if _patience_progress != null:
		_patience_progress.value = _patience_progress.max_value
	_refresh_order_indicator()
	if _npc != null and is_instance_valid(_npc) and not is_stunned():
		_npc.start_payment_pose(_npc.global_position + Vector3(0, 1.0, 0.5))
	_show_held_cash()
	if multiplayer.has_multiplayer_peer():
		_sync_payment_info.rpc(_payment_amount, _change_due_cents)
	sync_state(CustomerState.AWAITING_PAYMENT, "Idle")


func _physics_process(delta: float) -> void:
	_tick_order_dialogue(delta)
	# Server-authoritative: only the host runs customer simulation.
	# Clients interpolate toward synced positions.
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		_physics_client_interpolate(delta)
		return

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
		if _recover_timer <= 0.0:
			_recovering = false
			var resume_anim := _anim_for_state(state)
			if _npc != null and is_instance_valid(_npc):
				_npc.play_anim_blend(resume_anim, 0.3)
				if state == CustomerState.AWAITING_PAYMENT:
					_npc.start_payment_pose(_npc.global_position + Vector3(0, 1.0, 0.5))
			if multiplayer.has_multiplayer_peer():
				_sync_recover_done.rpc(state, resume_anim)
			else:
				sync_state(state, resume_anim)
		return

	match state:
		CustomerState.WALKING:
			_walk_toward(queue_position, delta)
			if global_position.distance_to(queue_position) < 0.25:
				velocity = Vector3.ZERO
				state = CustomerState.WAITING
				_begin_smooth_facing()
				_npc.play_anim("Idle")
				_default_facing_target = _facing_target
				_emit_arrival()
				sync_state(CustomerState.WAITING, "Idle")
		CustomerState.WAITING:
			patience -= delta
			var ratio := patience / patience_max
			_refresh_patience_bar(ratio)
			EventBus.customer_patience_changed.emit(self, ratio)
			if _engaged_with_player:
				var should_disengage := not is_instance_valid(_engaged_player)
				if not should_disengage:
					var dist := global_position.distance_to(_engaged_player.global_position)
					should_disengage = dist > _ENGAGE_LOOK_RANGE
				if should_disengage:
					if _talk_anim_playing:
						_pending_disengage = true
					else:
						_disengage_player()
				else:
					_facing_target = _face_basis(_engaged_player.global_position)
					_is_rotating_to_face = true
			if patience <= 0.0:
				_resolve("timeout")
		CustomerState.LEAVING:
			if _leave_waypoints.is_empty():
				_walk_toward(
					Vector3(global_position.x, global_position.y, Balancing.CUSTOMER_DESPAWN_Z),
					delta,
				)
				if global_position.z <= Balancing.CUSTOMER_DESPAWN_Z:
					WorldSync.despawn_networked(self)
			elif _leave_waypoint_idx >= _leave_waypoints.size():
				WorldSync.despawn_networked(self)
			else:
				var target := _leave_waypoints[_leave_waypoint_idx].global_position
				_walk_toward(target, delta)
				if global_position.distance_to(target) < 0.55:
					_leave_waypoint_idx += 1
					if _leave_waypoint_idx >= _leave_waypoints.size():
						WorldSync.despawn_networked(self)

	_apply_motion(delta)


func _apply_motion(delta: float) -> void:
	# Only walking/leaving customers need collision/floor snap. While waiting/receiving/reacting
	# the customer is stationary (velocity = 0), so just translate.
	match state:
		CustomerState.WAITING, CustomerState.RECEIVING, CustomerState.REACTING:
			velocity.y = 0.0
			global_position.y = _ground_y
			global_position += velocity * delta
		_:
			move_and_slide()
			# NPCs have collision_mask=0 (no floor detection), so re-lock Y
			# after move_and_slide to prevent drift from any source.
			global_position.y = _ground_y


func is_stunned() -> bool:
	return _stun_timer > 0.0 or _recovering


func _anim_for_state(s: CustomerState) -> String:
	match s:
		CustomerState.WALKING, CustomerState.LEAVING:
			return "Walk"
		CustomerState.WAITING, CustomerState.AWAITING_PAYMENT:
			return "Idle"
		_:
			return "Talk"


## Stun the customer (host-authoritative). Called when hit by thrown trash.
## The NPC plays Fall, holds the last frame for _STUN_DOWN_DURATION seconds,
## then plays Fall in reverse to get back up and resumes their current state.
func stun(_duration: float) -> void:
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		return
	_pre_stun_state = state
	_pre_stun_anim = _anim_for_state(state)
	_stun_timer = _STUN_DOWN_DURATION
	_recovering = false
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
	_pre_stun_state = state
	_pre_stun_anim = _anim_for_state(state)
	_stun_timer = duration
	_recovering = false
	if _npc != null and is_instance_valid(_npc):
		_npc_base_rot = _npc.rotation
		_npc.play_anim_once("Fall", 0.2)


func _walk_toward(target: Vector3, delta: float) -> void:
	var dir := (target - global_position).normalized()
	dir.y = 0.0
	velocity.x = dir.x * Balancing.CUSTOMER_WALK_SPEED
	velocity.z = dir.z * Balancing.CUSTOMER_WALK_SPEED
	if dir.length_squared() > 0.01:
		var target_basis := Basis.looking_at(dir, Vector3.UP)
		var t := minf(delta * _ROTATION_SPEED, 1.0)
		var q := basis.get_rotation_quaternion().slerp(target_basis.get_rotation_quaternion(), t)
		basis = Basis(q)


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
	# Ignore hits on the delivery truck — NPCs must not snap onto it.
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


# ── Client-side interpolation (server-authoritative) ─────────────────────────
var _net_target_pos: Vector3 = Vector3.ZERO
var _net_target_rot: Vector3 = Vector3.ZERO
var _has_net_target: bool = false
## Client-side: msec timestamp of the last transform sync received from the
## host (or of local spawn if none received yet). Used to self-remove stale
## copies that no longer exist on the host.
var _last_net_sync_msec: int = 0
var _ground_y: float = 0.0
var _visual_ground_offset: float = 0.0
var _ground_sample_timer: float = 0.0
const _GROUND_SAMPLE_INTERVAL: float = 0.12
const _NET_LERP_SPEED: float = 12.0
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
	if _is_rotating_to_face:
		var t := minf(delta * _ROTATION_SPEED, 1.0)
		var q := basis.get_rotation_quaternion().slerp(_facing_target.get_rotation_quaternion(), t)
		basis = Basis(q)
		if q.dot(_facing_target.get_rotation_quaternion()) > 0.999:
			basis = _facing_target
			_is_rotating_to_face = false
	if _has_net_target:
		var t := clampf(_NET_LERP_SPEED * delta, 0.0, 1.0)
		global_position = global_position.lerp(_net_target_pos, t)
		var curr_q := basis.get_rotation_quaternion()
		var target_q := Quaternion.from_euler(_net_target_rot)
		basis = Basis(curr_q.slerp(target_q, t))


func net_set_target(pos: Vector3, rot: Vector3) -> void:
	_net_target_pos = pos
	_net_target_rot = rot
	_has_net_target = true
	_last_net_sync_msec = Time.get_ticks_msec()


## Host: sync a state change + animation to clients.
## Called when the host changes the customer's state (WALKING→WAITING, etc.)
func sync_state(new_state: int, anim: String) -> void:
	if not multiplayer.has_multiplayer_peer():
		return
	_sync_state.rpc(new_state, anim)


@rpc("authority", "call_local", "reliable")
func _sync_state(new_state: int, anim: String) -> void:
	if multiplayer.is_server():
		return
	state = new_state as CustomerState
	if not is_stunned() and _npc != null and is_instance_valid(_npc):
		_npc.play_anim(anim)
	if state == CustomerState.AWAITING_PAYMENT:
		# Cash badge + held-out bill — mirrors the host's _wait_for_payment_click.
		if _patience_circle != null:
			_patience_circle.visible = true
		if _patience_progress != null:
			_patience_progress.value = _patience_progress.max_value
		if not is_stunned():
			_npc.start_payment_pose(_npc.global_position + Vector3(0, 1.0, 0.5))
		_show_held_cash()
	# The patience meter is only meaningful while waiting — hide it once
	# the customer has been resolved or is walking away. RECEIVING still
	# counts as waiting (wrong-item rejection), so it stays visible there.
	elif state == CustomerState.REACTING or state == CustomerState.LEAVING:
		if _patience_circle != null:
			_patience_circle.visible = false
	_refresh_order_indicator()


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
	state = new_state as CustomerState
	if _npc != null and is_instance_valid(_npc):
		_npc.play_anim_blend(anim, 0.3)
		if state == CustomerState.AWAITING_PAYMENT:
			_npc.start_payment_pose(_npc.global_position + Vector3(0, 1.0, 0.5))
	_refresh_order_indicator()


## Host: sync the engaged (talking + facing) state to clients.
func sync_engaged(player_pos: Vector3) -> void:
	if not multiplayer.has_multiplayer_peer():
		return
	_sync_engaged.rpc(player_pos)


@rpc("authority", "call_local", "reliable")
func _sync_engaged(player_pos: Vector3) -> void:
	if multiplayer.is_server():
		return
	_npc.play_anim("Talk")
	_facing_target = _face_basis(player_pos)
	_is_rotating_to_face = true


## Yaw-only facing toward a world position — looking_at with the raw
## offset tilts the model when the player is on a step or curb, and a
## near-zero offset leaves facing arbitrary.
func _face_basis(target_pos: Vector3) -> Basis:
	var dir := target_pos - global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return basis
	return Basis.looking_at(dir.normalized(), Vector3.UP)


## Client → host: request to show order to this customer.
## The host processes it and syncs the state change back to all clients.
func request_show_order(peer_id: int) -> void:
	if multiplayer.is_server():
		var player := _find_player_by_peer(peer_id)
		if player != null:
			show_order_to_player(player)
	else:
		_request_show_order.rpc_id(1, peer_id)


@rpc("any_peer", "reliable")
func _request_show_order(peer_id: int) -> void:
	if not multiplayer.is_server():
		return
	var player := _find_player_by_peer(peer_id)
	if player != null:
		show_order_to_player(player)


## Client → host: request to serve a filled cup to this customer.
func request_serve(peer_id: int, recipe: Dictionary) -> void:
	if multiplayer.is_server():
		var player := _find_player_by_peer(peer_id)
		if player != null:
			player.held_item_data["recipe"] = recipe
			try_serve(player)
	else:
		if state == CustomerState.AWAITING_PAYMENT:
			# Cup click on a bill-out customer collects payment instead —
			# no serve request, so the cup never leaves the hand.
			request_collect_payment(peer_id)
			return
		var player := WorldSync.get_local_player()
		if player != null:
			player.held_item_data["serve_pending"] = true
			# Optimistic: the cup leaves the hand now; _serve_result
			# restores it if the host didn't consume it (e.g. the price
			# check ran instead of accepting the cup).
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


func try_serve(player: Node) -> void:
	## Called when the player (holding CUP_FILLED) clicks this customer.
	if is_stunned():
		return
	if state == CustomerState.AWAITING_PAYMENT:
		# Holding out the bill — a cup click still means "collect payment",
		# not "take another cup".
		collect_payment(player)
		return
	if state != CustomerState.WAITING:
		return
	if patience <= 0.0:
		return
	var p := player as Player
	if p == null or p.held_item != HeldItem.CUP_FILLED:
		return
	if stand != null and not stand.can_be_served_by(p):
		# Real multiplayer only: this customer belongs to a different
		# stand than the one this player is assigned to. Silently ignore
		# — solo/offline play is unaffected (can_be_served_by always
		# returns true there).
		return

	if not _price_checked:
		# The first cup click is still a conversation: discover the NPC,
		# face the player, report the question, and keep the cup in hand.
		show_order_to_player(p)
		return
	if _price_checking or order.is_empty():
		return

	var recipe: Dictionary = p.held_item_data.get("recipe", { })
	var fruit_type: String = recipe.get("fruit_type", "")

	# Water-only cups are a scam — the customer refuses to pay and leaves.
	if fruit_type == "" or recipe.get("fruit_count", 0.0) <= 0.0:
		p.inventory.clear_held()
		_reject_water_scam()
		return

	if not order.has(fruit_type) or order[fruit_type] <= 0:
		# Wrong item: doesn't count toward the order, and the cup is wasted.
		p.inventory.clear_held()
		_reject_wrong_item(fruit_type)
		return

	_serving_peer_id = p.get_multiplayer_authority()
	p.inventory.clear_held()
	_apply_serve(recipe, fruit_type)


## Shared serve bookkeeping for player and assistant serves: evaluates
## the cup, logs feedback/analytics, decrements the order, and resolves
## the customer when it's empty.
func _apply_serve(recipe: Dictionary, fruit_type: String) -> void:
	var result := RecipeEvaluator.evaluate_detailed(recipe, GameState.temperature, fruit_type, true)
	OnboardingManager.enforce_guaranteed_feedback(stand, recipe, result)
	Analytics.record_batch_feedback(stand, recipe, result.complaints, false, get_instance_id())
	_served_evaluations.append(
		{
			"snapshot": recipe.duplicate(true),
			"complaints": result.complaints.duplicate(),
			"requested_fruit": fruit_type,
			"temperature": GameState.temperature,
			"ice_ratio": (
				stand.ice_degrees_per_scoop
				if stand != null
				else GameState.ice_degrees_per_scoop
			),
			"fruit_delta": result.fruit_delta,
			"sugar_delta": result.sugar_delta,
			"ice_delta": result.ice_delta,
			"fruit_high": result.fruit_high,
			"sugar_high": result.sugar_high,
			"ice_high": result.ice_high,
		}
	)
	OnboardingManager.report(
		stand,
		"customer_served",
		{ "type": "served", "fruit_type": fruit_type },
	)
	if fruit_type != "lemon":
		OnboardingManager.report(stand, "second_fruit_served", { "fruit_type": fruit_type })
	if _best_complaint == "" and not result.complaints.is_empty():
		_best_complaint = result.complaints[0]
	_accumulated_price += _get_price(fruit_type)
	order[fruit_type] -= 1
	if order[fruit_type] <= 0:
		order.erase(fruit_type)

	if not order.is_empty():
		# Still waiting on more cups — stay put and refresh what's left.
		# Each served cup refills patience so multi-cup orders don't time
		# out while the player mixes a fresh pitcher mid-order.
		patience = serve_patience_max
		_refresh_patience_bar(1.0)
		_show_order()
		return

	var outcome := "happy" if _best_complaint == "" else _best_complaint
	_engaged_with_player = false
	_engaged_player = null
	_hide_order_bubble()
	_resolve(outcome)


func order_ready() -> bool:
	## True once the price check ran and the order has cups left to serve.
	## Used by Assistant servers to decide between taking the order and
	## fetching a cup.
	return _price_checked and not order.is_empty()


## Host-only entry: an Assistant NPC serves a filled cup. Same rules as
## try_serve minus the player — payment auto-resolves to exact change in
## _resolve so no change minigame opens.
func try_serve_assistant(recipe: Dictionary) -> bool:
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		return false
	if state != CustomerState.WAITING or patience <= 0.0:
		return false
	if _price_checking or order.is_empty():
		return false
	var fruit_type: String = recipe.get("fruit_type", "")
	if fruit_type == "" or recipe.get("fruit_count", 0.0) <= 0.0:
		return false
	if not order.has(fruit_type) or order[fruit_type] <= 0:
		return false
	_served_by_assistant = true
	# Route the regular-tip toast to the peer that owns this stand.
	_serving_peer_id = multiplayer.get_unique_id()
	if multiplayer.has_multiplayer_peer():
		for pl in get_tree().get_nodes_in_group("player"):
			if pl.get("assigned_stand") == stand:
				_serving_peer_id = pl.get_multiplayer_authority()
				break
	_apply_serve(recipe, fruit_type)
	return true


func force_timeout() -> void:
	## Called by DayManager / spawner when day ends.
	_resolve("timeout")


func _resolve(outcome: String) -> void:
	_outcome = outcome
	state = CustomerState.REACTING
	if _patience_circle != null:
		_patience_circle.visible = false
	_npc.play_anim("Talk")
	sync_state(CustomerState.REACTING, "Talk")
	# Record non-paying outcomes immediately. For paying outcomes, defer the
	# cup/sale stats until after the player has given change so achievements
	# trigger at the end of the interaction.
	# A scam (plain water) means the customer refuses to pay at all — even
	# for earlier good cups of a multi-cup order. Paying them out while the
	# day stats treated "scam" as not-bought credited untracked revenue.
	var pays := outcome not in ["timeout", "scam"] and _accumulated_price > 0.0
	if not pays:
		_record_customer_served(outcome)
	EventBus.customer_served.emit(self, outcome)
	_feedback_spec = {
		"outcome": outcome,
		"evals": _served_evaluations.duplicate(true),
	}
	_feedback_text = _feedback_for_outcome(outcome)
	# Only pay for cups actually received — a customer who never got a single
	# correctly-ordered cup (timeout, or everything priced them out) pays
	# nothing.
	if pays:
		_tip_amount = _compute_tip()
		var price := _accumulated_price
		if _served_by_assistant:
			# Assistant serves settle instantly — the customer pays exact,
			# no change UI. Tips still apply; credit and move on.
			_credit_sale(price + _tip_amount)
			_notify_tip()
			_record_customer_served(outcome)
			_show_feedback_then_leave()
			return
		# The money controller on the player's camera handles change-making.
		var payment := _customer_payment(price)
		var change_due := roundf((payment - price) * 100.0) / 100.0
		_change_due_cents = roundi(change_due * 100.0)
		_change_voice_played = false
		# Every paying customer holds their cash out for collection —
		# the badge flips to $ and waits for a click. Exact payers
		# (change_due == 0) skip the till UI when collected, but the
		# physical hand-off still happens: money doesn't teleport.
		# They block the queue meanwhile — the customers behind keep
		# burning patience.
		_payment_amount = payment
		_last_tendered_cents = 0
		_wait_for_payment_click()
	else:
		# Non-paying outcome (timeout, priced out). Still show their
		# feedback line while the Talk anim plays so they don't mime
		# silently.
		if _feedback_text != "":
			_set_order_text(_feedback_spec)
		var serve_bonus: float = UpgradeManager.get_effect_total("speed_serve")
		var interval: float = 1.8 * (1.0 - serve_bonus)
		var tween := create_tween()
		tween.tween_interval(interval)
		tween.tween_callback(_start_leaving)


func _wait_for_payment_click() -> void:
	## Show the feedback line first, then flip the badge to $ and wait —
	## payment pose held — until a stand member clicks to run the till.
	## No patience drain here: the blocked queue behind them is the clock.
	if _feedback_text != "":
		_set_order_text(_feedback_spec)
		await get_tree().create_timer(3.0).timeout
	# force_timeout during the feedback window re-resolves as "timeout" —
	# bail instead of flipping a leaving customer to the $ badge.
	if not is_inside_tree() or _outcome == "timeout" or state != CustomerState.REACTING:
		return
	_feedback_text = ""
	_feedback_spec = null
	_hide_order_bubble()
	state = CustomerState.AWAITING_PAYMENT
	if _patience_circle != null:
		_patience_circle.visible = true
	if _patience_progress != null:
		# Keep the ring as the badge backdrop — full circle, like a
		# fresh customer, so the cash icon sits in it.
		_patience_progress.value = _patience_progress.max_value
	_refresh_order_indicator()
	_npc.start_payment_pose(_npc.global_position + Vector3(0, 1.0, 0.5))
	_show_held_cash()
	_waiting_for_change = true
	if multiplayer.has_multiplayer_peer():
		_sync_payment_info.rpc(_payment_amount, _change_due_cents)
	sync_state(CustomerState.AWAITING_PAYMENT, "Idle")


## Client → host: request to collect this customer's payment and run the till.
func request_collect_payment(peer_id: int) -> void:
	if multiplayer.is_server():
		var player := _find_player_by_peer(peer_id)
		if player != null:
			collect_payment(player)
	else:
		_request_collect_payment.rpc_id(1, peer_id)


@rpc("any_peer", "reliable")
func _request_collect_payment(peer_id: int) -> void:
	if not multiplayer.is_server() or multiplayer.get_remote_sender_id() != peer_id:
		return
	var player := _find_player_by_peer(peer_id) as Player
	if player != null:
		collect_payment(player)


func collect_payment(player: Node) -> void:
	## Host-only: a stand member clicked the $-badged customer. First click
	## wins — whoever clicks starts the money exchange on their screen.
	if state != CustomerState.AWAITING_PAYMENT or not _waiting_for_change or is_stunned():
		return
	if stand != null and not stand.can_be_served_by(player):
		return
	_paying_peer_id = player.get_multiplayer_authority()
	state = CustomerState.REACTING
	_refresh_order_indicator()
	if _patience_circle != null:
		_patience_circle.visible = false
	sync_state(CustomerState.REACTING, "Talk")
	var change_due := _change_due_cents / 100.0
	if _change_due_cents == 0:
		# Exact payment — no till, no change to make. The click simply
		# collects the cash: credit the full payment and send them off.
		if AudioManager.has_method("play_sfx"):
			AudioManager.play_sfx("cash", global_position, -1.0, 0.1)
		_credit_sale(_payment_amount + _tip_amount)
		_notify_tip()
		_record_customer_served(_outcome)
		_hide_held_cash()
		_leave_after_change()
		return
	if _paying_peer_id == multiplayer.get_unique_id():
		_begin_change(_paying_peer_id, _payment_amount, change_due)
	else:
		_begin_change.rpc_id(_paying_peer_id, _paying_peer_id, _payment_amount, change_due)


func _credit_sale(amount: float) -> void:
	if stand != null:
		stand.request_add_money_from_sale(amount)
	else:
		GameState.add_money_from_sale(amount)


func _record_customer_served(outcome: String) -> void:
	## Route popularity/cup/sale stats to the correct stand/GameState.
	var pop_delta := _compute_popularity_delta(outcome, _served_evaluations)
	if stand != null:
		var bought := outcome not in ["timeout", "too_expensive", "wrong_order", "scam"]
		if bought:
			stand.day_customers_bought += 1
			stand.day_revenue += (
				_sale_revenue if _sale_revenue >= 0.0 else _accumulated_price + _tip_amount
			)
			# Any completed sale counts — exact payers and assistant serves
			# never open the change UI but still resolved a paid order.
			OnboardingManager.report(stand, "payment_collected", { "type": "payment" })
		match outcome:
			"happy":
				stand.day_happy += 1
			"timeout":
				stand.day_timeouts += 1
			"too_expensive":
				stand.day_too_expensive += 1
			"wrong_order":
				stand.day_wrong_order += 1
			"scam":
				stand.day_scams += 1
		# Complaint tallies are per axis: a customer whose cups missed on
		# both sugar and ice counts toward both rows in the day report.
		var complained_fruit := false
		var complained_sugar := false
		var complained_ice := false
		for eval in _served_evaluations:
			var complaints: Array = eval.get("complaints", [])
			if "too_strong" in complaints or "not_enough_fruit" in complaints:
				complained_fruit = true
			if "too_sweet" in complaints or "not_sweet_enough" in complaints:
				complained_sugar = true
			if "too_cold" in complaints or "not_cold_enough" in complaints:
				complained_ice = true
		if complained_fruit:
			stand.day_complaints_fruit += 1
		if complained_sugar:
			stand.day_complaints_sugar += 1
		if complained_ice:
			stand.day_complaints_ice += 1
	# Always route through the owning stand. The legacy GameState is kept in
	# sync inside StandUnit.on_customer_served() for the primary stand.
	if stand != null:
		stand.request_customer_served(outcome, pop_delta, _served_evaluations.size())
		stand.record_npc_encounter(npc_id, _perfect_serve_fruits(), _serving_peer_id)
		if outcome == "timeout":
			OnboardingManager.report(stand, "customer_lost")


## One entry per clean (zero-complaint) cup. Repeats are kept: a regular
## can require several perfect cups of the same fruit, and
## record_npc_encounter counts each entry toward that fruit's slot.
## Non-serve outcomes move nothing.
func _perfect_serve_fruits() -> Array:
	var out: Array = []
	for eval in _served_evaluations:
		if (eval.get("complaints", []) as Array).is_empty():
			var f := str(eval.get("requested_fruit", ""))
			if f != "":
				out.append(f)
	return out


func _compute_popularity_delta(outcome: String, evaluations: Array) -> float:
	## Flat penalties when the customer never got (or refused) a paid drink.
	match outcome:
		"timeout":
			return -Balancing.POPULARITY_LOSS_TIMEOUT
		"too_expensive", "wrong_order":
			return -Balancing.POPULARITY_LOSS_NO_SERVICE
		"scam":
			return -Balancing.POPULARITY_LOSS_SCAM

	## Paying customers: average per-axis scores across the order's cups so
	## multi-cup orders don't multiply popularity gain — consistency matters,
	## not order size. If a metric did not generate a complaint this cup, it
	## scores as if it were perfect.
	var delta := 0.0
	for eval in evaluations:
		var complaints: Array = eval.get("complaints", [])
		# Total deviation across every axis the customer actually complained
		# about — direction doesn't matter, 2 sweet + 1 short on fruit = 3 off.
		# Uncomplained axes count as perfect: mild misses they didn't notice
		# shouldn't cost reputation.
		var total_off := 0
		if "too_strong" in complaints or "not_enough_fruit" in complaints:
			total_off += roundi(float(eval.get("fruit_delta", 0.0)))
		if "too_sweet" in complaints or "not_sweet_enough" in complaints:
			total_off += roundi(float(eval.get("sugar_delta", 0.0)))
		if "too_cold" in complaints or "not_cold_enough" in complaints:
			total_off += roundi(float(eval.get("ice_delta", 0.0)))
		var table := Balancing.POPULARITY_DEVIATION_SCORES
		delta += table[clampi(total_off, 0, table.size() - 1)]
	if not evaluations.is_empty():
		delta /= float(evaluations.size())
	return delta


@rpc("authority", "reliable")
func _begin_change(paying_peer_id: int, payment: float, change_due: float) -> void:
	# Only activate the money UI on the peer that claimed this customer's
	# payment. The paying peer ID is passed as a parameter because
	# _paying_peer_id is only set on the host (not synced to clients).
	if multiplayer.get_unique_id() != paying_peer_id:
		return
	if not EventBus.change_tendered_updated.is_connected(_forward_change_tendered):
		EventBus.change_tendered_updated.connect(_forward_change_tendered)
	if not EventBus.change_finalized.is_connected(_forward_change_finalized):
		EventBus.change_finalized.connect(_forward_change_finalized, CONNECT_ONE_SHOT)
	EventBus.sale_initiated.emit(payment, change_due)


func _forward_change_tendered(tendered_cents: int, due_cents: int) -> void:
	_last_tendered_cents = tendered_cents
	_receive_change_tendered.rpc_id(1, tendered_cents, due_cents)


func _forward_change_finalized(_earned: float) -> void:
	if EventBus.change_tendered_updated.is_connected(_forward_change_tendered):
		EventBus.change_tendered_updated.disconnect(_forward_change_tendered)
	_receive_change_finalized.rpc_id(1, _last_tendered_cents)


@rpc("any_peer", "call_local", "reliable")
func _receive_change_tendered(tendered_cents: int, due_cents: int) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	if not multiplayer.is_server() or sender != _paying_peer_id:
		return
	if due_cents != _change_due_cents:
		return
	_on_change_tendered(tendered_cents, due_cents)


@rpc("any_peer", "call_local", "reliable")
func _receive_change_finalized(tendered_cents: int) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	if not multiplayer.is_server() or sender != _paying_peer_id:
		return
	if not _waiting_for_change or tendered_cents < _change_due_cents:
		return
	_last_tendered_cents = tendered_cents
	# Over-tendering can't take the sale below zero (it previously drove the
	# stand's money negative), and the day report logs what was really kept.
	var earned := maxf(0.0, float(roundi(_payment_amount * 100.0) - tendered_cents) / 100.0)
	_sale_revenue = earned + _tip_amount
	_credit_sale(earned + _tip_amount)
	_notify_tip()
	_record_customer_served(_outcome)
	_leave_after_change()


func _leave_after_change() -> void:
	if not _waiting_for_change:
		return
	_waiting_for_change = false
	# Clean up: disconnect signals if still connected, kill fallback tween.
	if _change_callable.is_valid() and EventBus.change_finalized.is_connected(_change_callable):
		EventBus.change_finalized.disconnect(_change_callable)
	_change_callable = Callable()
	if EventBus.change_tendered_updated.is_connected(_on_change_tendered):
		EventBus.change_tendered_updated.disconnect(_on_change_tendered)
	# Also clean up the forwarding connections from _begin_change so stale
	# ONE_SHOT connections don't get consumed by the next customer's
	# change_finalized event.
	if EventBus.change_tendered_updated.is_connected(_forward_change_tendered):
		EventBus.change_tendered_updated.disconnect(_forward_change_tendered)
	if EventBus.change_finalized.is_connected(_forward_change_finalized):
		EventBus.change_finalized.disconnect(_forward_change_finalized)
	# Only count correct change when the player tendered exactly what was
	# due — overpaying is still a completed sale (with a thank-you) but not
	# a "correct change" for the onboarding task.
	if _last_tendered_cents == _change_due_cents and _change_due_cents >= 0:
		OnboardingManager.report(
			stand,
			"correct_change",
			{
				"type": "change",
				"tendered_cents": _last_tendered_cents,
				"due_cents": _change_due_cents,
			},
		)
	elif _last_tendered_cents > _change_due_cents:
		var extra := float(_last_tendered_cents - _change_due_cents) / 100.0
		var key := (
			"And thanks for the extra $%.2f!"
			if _feedback_text != ""
			else "Thanks for the extra $%.2f!"
		)
		var line_spec := { "k": key, "a": [extra] }
		if _feedback_spec != null:
			_feedback_spec = { "lines": [_feedback_spec, line_spec] }
		else:
			_feedback_spec = line_spec
		_feedback_text = _loc(_feedback_spec)
	if _feedback_text == "":
		# Feedback already played before the money changed hands — close
		# the interaction with a thank-you beat instead of re-showing it.
		_feedback_spec = { "k": "Thank you!" }
		_feedback_text = tr("Thank you!")
	# Every completed sale shows feedback (and reports evaluations for
	# mastery) — previously only exact-change customers lingered to talk.
	_show_feedback_then_leave()


func _start_leaving() -> void:
	state = CustomerState.LEAVING
	_engaged_with_player = false
	_engaged_player = null
	if _patience_circle != null:
		_patience_circle.visible = false
	_hide_order_bubble()
	_npc.stop_payment_pose()
	_hide_held_cash()
	_npc.play_anim("Walk")
	EventBus.customer_left.emit(self, _outcome)
	sync_state(CustomerState.LEAVING, "Walk")


func _notify_tip() -> void:
	## Let the paying peer's HUD know a regular left a tip — they ran the
	## till. Exact/assistant sales never open it, so fall back to the
	## serving peer there.
	if _tip_amount <= 0.0:
		return
	var who := npc_display_name()
	var tip_peer := _paying_peer_id if _paying_peer_id != 0 else _serving_peer_id
	if tip_peer == multiplayer.get_unique_id():
		EventBus.npc_tip_earned.emit(_tip_amount, who)
	elif tip_peer != 0:
		_tip_notify.rpc_id(tip_peer, _tip_amount, who)


@rpc("authority", "reliable")
func _tip_notify(amount: float, who: String) -> void:
	EventBus.npc_tip_earned.emit(amount, who)


func _compute_tip() -> float:
	## Regulars (10/10 perfect cups) tip per cup they paid for.
	if stand == null or npc_id < 0 or not NpcRoster.has_id(npc_id):
		return 0.0
	var entry: Dictionary = stand.get_npc_collection().get(npc_id, { })
	if not StandUnit.npc_is_regular(entry):
		return 0.0
	var rarity := str(NpcRoster.get_entry(npc_id).get("rarity", "common"))
	return _accumulated_price * float(NpcRoster.RARITY_TIP_PCT.get(rarity, 0.0))


static func _add_pay_weight(weights: Dictionary, cents: int, w: float) -> void:
	weights[cents] = float(weights.get(cents, 0.0)) + w


static func _customer_payment(price: float) -> float:
	## Realistic tender habits: nobody hands over $1.45 for a $1 lemonade.
	## Customers either count out exact change (no change owed — the money
	## just comes to the stand), round up to the next dollar in small
	## bills, or hand the smallest single bill covering the price — with
	## larger bills getting progressively rarer. Weighted merge means
	## overlapping candidates (e.g. round-up == covering bill) stack
	## naturally instead of double-counting.
	var price_cents := roundi(price * 100.0)
	var weights: Dictionary = {}

	# Exact change. Round-dollar prices are naturally paid exact in bills,
	# so the exact case weighs much heavier there; odd-cent prices need
	# someone counting coins, which fewer people bother with.
	_add_pay_weight(weights, price_cents, 40.0 if price_cents % 100 == 0 else 15.0)

	# Round up to the next dollar in small bills (ones/twos) — common for
	# odd prices when the customer carries small bills.
	if price_cents % 100 != 0:
		var roundup := (price_cents / 100 + 1) * 100
		_add_pay_weight(weights, roundup, 22.0)

	# The bill ladder: smallest single bill covering the price is the most
	# common overpayment, larger bills progressively rarer. Strictly
	# greater-than so a $1 price doesn't treat the exact $1 bill as the
	# "covering" overpayment — that case is the exact bucket above.
	var ladder: Array = []
	for b in [100, 200, 500, 1000, 2000, 5000]:
		if b > price_cents:
			ladder.append(b)
	if ladder.is_empty():
		ladder.append((price_cents / 100 + 1) * 100)
	var bill_weights := [48.0, 20.0, 8.0]
	for i in mini(ladder.size(), bill_weights.size()):
		_add_pay_weight(weights, ladder[i], bill_weights[i])

	# Weighted pick.
	var total := 0.0
	for w: float in weights.values():
		total += w
	var roll := randf() * total
	var acc := 0.0
	var best := price_cents
	for cents: int in weights.keys():
		acc += float(weights[cents])
		if roll <= acc:
			best = cents
			break
	return float(best) / 100.0


func _on_change_tendered(tendered_cents: int, _due_cents: int) -> void:
	_last_tendered_cents = tendered_cents
	var remaining := _change_due_cents - tendered_cents
	if remaining > 0:
		# Speak once per change interaction — repeated coin clicks only
		# update the amount text, so no fresh blurb for each one.
		_set_order_text(
			{
				"k": "I gave you $%.2f. You still owe me $%.2f",
				"a": [_payment_amount, remaining / 100.0],
			},
			not _change_voice_played,
		)
		_change_voice_played = true
	else:
		# "Thank you!" is instantly replaced by the feedback line — skip
		# its voice so two blurbs don't stack.
		_set_order_text({ "k": "Thank you!" }, false)


## Show the bill in the customer's outstretched hand while they wait for
## a stand member to run the till. Uses the gender-matching CashPoint.
func _show_held_cash() -> void:
	if _npc == null or not is_instance_valid(_npc):
		return
	var cp := _npc.get_node_or_null(_npc.get_cash_point_name() + "/CashPickup") as CashPickup
	if cp == null:
		return
	cp.setup(_payment_amount, _change_due_cents / 100.0)
	cp.visible = true


func _hide_held_cash() -> void:
	if _npc == null or not is_instance_valid(_npc):
		return
	for cp_name: String in ["CashPoint/CashPickup", "CashPoint2/CashPickup"]:
		var cp := _npc.get_node_or_null(cp_name) as CashPickup
		if cp:
			cp.visible = false


@rpc("authority", "reliable")
func _sync_payment_info(payment: float, change_cents: int) -> void:
	if multiplayer.is_server():
		return
	_payment_amount = payment
	_change_due_cents = change_cents
	if state == CustomerState.AWAITING_PAYMENT:
		_show_held_cash()


func _show_feedback_then_leave() -> void:
	# Only real, correctly paid customer transactions are mastery-eligible.
	for evaluation in _served_evaluations:
		var payload := evaluation.duplicate(true)
		payload["eligible"] = true
		OnboardingManager.report(stand, "customer_feedback", payload)
	_served_evaluations.clear()
	_npc.stop_payment_pose()
	_hide_held_cash()
	if _feedback_text != "":
		_npc.play_anim("Talk")
		_set_order_text(_feedback_spec)
		await get_tree().create_timer(3.0).timeout
	if not is_inside_tree():
		return
	_start_leaving() # switches to the Walk animation itself


func _feedback_for_outcome(outcome: String) -> String:
	## Specific feedback for quality complaints is based on how far the drink
	## was from the ideal recipe on the relevant axis.
	return RecipeEvaluator.outcome_feedback_text(outcome, _served_evaluations)


func debug_force_happy() -> void:
	if state != CustomerState.WAITING:
		return
	# Simulate paying for whatever's left in the order, skipping the price
	# check/serving flow entirely — this is a debug shortcut.
	for fruit_type: String in order.keys():
		_accumulated_price += _get_price(fruit_type) * order[fruit_type]
	order.clear()
	_resolve("happy")


func step_forward(new_pos: Vector3) -> void:
	## Called by the spawner when a closer queue slot opens up.
	_is_rotating_to_face = false # cancel any in-progress facing rotation
	# Moving up in the queue restores 20% of max patience — the customer
	# feels the line is making progress.
	patience = minf(patience + patience_max * 0.2, patience_max)
	_refresh_patience_bar(patience / patience_max)
	if state == CustomerState.WALKING:
		queue_position = new_pos # redirect mid-walk to the closer spot
	elif state == CustomerState.WAITING:
		queue_position = new_pos
		state = CustomerState.WALKING
		_npc.play_anim("Walk")
		sync_state(CustomerState.WALKING, "Walk")


## Called by CustomerSpawner when spawning a pedestrian-converted customer.
## Skips the walk-in phase — customer is already at the slot position.
func start_waiting() -> void:
	state = CustomerState.WAITING
	_begin_smooth_facing()
	_default_facing_target = _facing_target
	_npc.play_anim("Idle")
	_emit_arrival()


## Emits customer_arrived exactly once per customer. Queue compaction can
## push a customer back into WALKING and re-enter WAITING — without this
## guard every step forward would recount them. Also increments the
## owning stand's daily customer total at arrival time.
var _arrival_counted := false


func _emit_arrival() -> void:
	if _arrival_counted:
		return
	_arrival_counted = true
	EventBus.customer_arrived.emit(self)
	if stand != null and is_instance_valid(stand):
		stand.day_customers_arrived += 1


func show_order_to_player(player: Node) -> void:
	## Ask for the order, with empty hands or before serving the first cup.
	if is_stunned():
		return
	if state == CustomerState.AWAITING_PAYMENT:
		collect_payment(player)
		return
	if state != CustomerState.WAITING:
		return
	if stand != null and not stand.can_be_served_by(player):
		return
	# Talking to this customer counts as discovering the NPC. Host-only —
	# request_show_order's callers both run on the server.
	if stand != null:
		stand.record_npc_encounter(npc_id)
	var was_already_engaged := _engaged_with_player
	_engaged_with_player = true
	_engaged_player = player
	if not _price_checked:
		_run_price_check_and_show_order()
	elif not _price_checking:
		_show_order()
	if not was_already_engaged:
		OnboardingManager.report(stand, "customer_asked", { "type": "asked" })
		_npc.play_anim("Talk")
		_talk_anim_playing = true
		# Connect to animation finished to know when Talk ends
		if not _npc.anim_player.is_connected("animation_finished", _on_talk_finished):
			_npc.anim_player.connect("animation_finished", _on_talk_finished)
	_facing_target = _face_basis(player.global_position)
	_is_rotating_to_face = true
	# Sync Talk animation + facing to clients
	sync_engaged(player.global_position)
	# Reset patience for phase 2: waiting to be served
	if not _order_taken:
		_order_taken = true
		patience_max = serve_patience_max
		patience = patience_max
		_refresh_patience_bar(1.0)
	_refresh_order_indicator()
	if multiplayer.has_multiplayer_peer() and multiplayer.is_server():
		_sync_patience.rpc(patience / patience_max, order, _order_taken)


func _disengage_player() -> void:
	_engaged_with_player = false
	_engaged_player = null
	_pending_disengage = false
	_npc.play_anim("Idle")
	_facing_target = _default_facing_target
	_is_rotating_to_face = true


func _on_talk_finished(anim_name: String) -> void:
	if anim_name == "Talk":
		_talk_anim_playing = false
		if _pending_disengage:
			_disengage_player()


func set_route_continuation(waypoints: Array[PedestrianWaypoint], next_index: int) -> void:
	_leave_waypoints = waypoints
	_leave_waypoint_idx = next_index


func _begin_smooth_facing() -> void:
	## Slot 0 is the active customer — they face the counter.
	## All others face toward the front of the queue.
	if queue_slot == 0:
		_facing_target = Basis.looking_at(counter_face_dir, Vector3.UP)
	else:
		_facing_target = Basis.looking_at(queue_face_dir, Vector3.UP)
	_is_rotating_to_face = true


func _refresh_patience_bar(ratio: float) -> void:
	if _patience_progress == null:
		return
	var percent := int(ratio * 100.0)
	if percent == _last_patience_percent:
		return
	_last_patience_percent = percent
	_patience_progress.value = ratio * _patience_progress.max_value


## Host: sync patience ratio to clients so they see the meter deplete.
func sync_patience(ratio: float) -> void:
	# Throttle: the progress bar changes slowly, so avoid a reliable RPC
	# every 0.07s for every waiting customer.
	var now := Time.get_ticks_msec()
	var elapsed := now - _last_patience_sync_ms
	var delta := absf(ratio - _last_patience_sync_ratio)
	if delta < PATIENCE_SYNC_THRESHOLD and elapsed < PATIENCE_SYNC_INTERVAL_MS:
		return
	_last_patience_sync_ratio = ratio
	_last_patience_sync_ms = now
	if multiplayer.has_multiplayer_peer():
		_sync_patience.rpc(ratio, order, _order_taken)


@rpc("authority", "call_local", "reliable")
func _sync_patience(ratio: float, remaining: Dictionary = { }, revealed: bool = false) -> void:
	if multiplayer.is_server():
		return
	order = remaining.duplicate(true)
	_order_taken = revealed
	_refresh_order_indicator()
	if _patience_progress != null:
		_patience_progress.value = ratio * _patience_progress.max_value
	_last_patience_percent = int(ratio * 100.0)


func _tick_order_dialogue(delta: float) -> void:
	if _order_dialogue_left <= 0.0:
		return
	_order_dialogue_left = maxf(0.0, _order_dialogue_left - delta)
	var player := WorldSync.get_local_player() as Node3D
	if player != null and player.global_position.distance_to(global_position) > _ENGAGE_LOOK_RANGE:
		_order_dialogue_left = 0.0
	if _order_dialogue_left <= 0.0:
		if _ui_panel != null:
			_ui_panel.visible = false
		if _bubble_sprite != null:
			_bubble_sprite.visible = false


func _refresh_order_indicator() -> void:
	if _order_icon == null:
		return
	if state == CustomerState.AWAITING_PAYMENT:
		# Same bubble slot as the order icon — just shows the cash badge,
		# nudged up, with the ring tinted a vibrant money green.
		var cash := load(CASH_ICON_PATH) as Texture2D
		if _order_icon.texture != cash:
			_order_icon.texture = cash
		_order_icon.position = Vector2(32, 34)
		_order_icon.visible = true
		_order_count_label.visible = false
		_order_unknown_label.visible = false
		if _patience_progress != null:
			_patience_progress.tint_progress = Color(0.35, 0.95, 0.4)
		return
	_order_icon.position = Vector2(32, 44)
	if _patience_progress != null:
		_patience_progress.tint_progress = Color.WHITE
	_order_unknown_label.visible = not _order_taken
	_order_icon.visible = _order_taken and not order.is_empty()
	_order_count_label.visible = _order_icon.visible
	if not _order_icon.visible:
		return
	var fruit: String = str(order.keys()[0])
	var path := "res://assets/textures/ui/products/" + fruit + ".png"
	if ResourceLoader.exists(path):
		var texture := load(path) as Texture2D
		if _order_icon.texture != texture:
			_order_icon.texture = texture
	else:
		_order_icon.texture = null
	_order_count_label.text = str(int(order[fruit]))


## Broadcast text travels as a spec (key + args) instead of a finished
## string so each peer translates it into its own language — otherwise
## the host's locale bleeds into every client's NPC bubbles.
func _loc(spec: Variant) -> String:
	if spec is Dictionary and spec.get("order", false):
		return _order_phrase()
	return RecipeEvaluator.loc_text(spec)


func _order_phrase() -> String:
	var parts: Array[String] = []
	for fruit_type: String in order.keys():
		var qty: int = order[fruit_type]
		if qty == 1:
			parts.append(tr("1 %s lemonade") % tr(fruit_type.capitalize()))
		else:
			parts.append(tr("%d of %s lemonade") % [qty, tr(fruit_type.capitalize())])
	return tr("Can I please have %s?") % (" %s " % tr("and")).join(parts)


func _set_order_text(spec: Variant, with_voice: bool = true, temporary: bool = false) -> void:
	var text := _loc(spec)
	_order_dialogue_left = 5.0 if temporary else 0.0
	if _ui_label == null:
		return
	_prompt_active = false
	if _prompt_label:
		_prompt_label.visible = false
	_ui_label.text = text
	_ui_label.visible = true
	# New dialogue line shown — play a voice blurb (positional, all peers).
	if with_voice and text != "" and _npc != null:
		AudioManager.play_npc_dialogue(global_position, _npc.voice_pitch)
	if _ui_panel:
		# Resize synchronously rather than deferring — a deferred resize
		# leaves a 1-frame window where the sprite shows the stale size.
		_resize_order_panel()
	# Sync any bubble text change to clients so they see change/feedback/wrong-item messages.
	if multiplayer.has_multiplayer_peer() and multiplayer.is_server():
		sync_show_order(spec, with_voice, temporary)


func _show_order() -> void:
	_refresh_order_indicator()
	if order.is_empty():
		_set_order_text("")
		return
	_set_order_text({ "order": true }, true, true)


## Host: sync the order bubble text to clients so they see it too.
func sync_show_order(spec: Variant, with_voice: bool = true, temporary: bool = false) -> void:
	if not multiplayer.has_multiplayer_peer():
		return
	_sync_show_order.rpc(spec, with_voice, temporary, order, _order_taken)


@rpc("authority", "call_local", "reliable")
func _sync_show_order(
	spec: Variant,
	with_voice: bool = true,
	temporary: bool = false,
	remaining: Dictionary = { },
	revealed: bool = false,
) -> void:
	if multiplayer.is_server():
		return
	order = remaining.duplicate(true)
	_order_taken = revealed
	_refresh_order_indicator()
	if _loc(spec) == "":
		_order_dialogue_left = 0.0
		# Hide directly — do NOT call _hide_order_bubble() because that
		# would call sync_show_order("") again → infinite recursion
		_prompt_active = false
		if _ui_panel:
			_ui_panel.visible = false
		if _ui_label:
			_ui_label.visible = false
		if _prompt_label:
			_prompt_label.visible = false
		if _bubble_sprite:
			_bubble_sprite.visible = false
	else:
		_set_order_text(spec, with_voice, temporary)


func _run_price_check_and_show_order() -> void:
	## Runs once per visit, before the order is ever shown. Each fruit type
	## in the order is compared against its "ideal" base price; the further
	## the current price is from that, the higher the chance the customer
	## reacts (dropping that fruit if it's too expensive, or just commenting
	## if it's a steal). Reacted-to fruits are shown one at a time for 3s.
	if _price_checked:
		if not _price_checking:
			_show_order()
		return
	_price_checked = true
	_price_checking = true

	var messages: Array = []
	for fruit_type: String in order.keys().duplicate():
		var price := _get_price(fruit_type)
		# Lock the price the customer is reacting to — they pay what they
		# agreed to even if the board changes while they're waiting.
		_locked_prices[fruit_type] = price
		var ideal := RecipeEvaluator.get_base_price(fruit_type)
		var max_price := RecipeEvaluator.get_price_max(fruit_type)
		if ideal <= 0.0:
			continue
		if price > max_price:
			messages.append(
				{ "k": "The %s is too expensive!", "a": [ { "fruit": fruit_type } ] }
			)
			order.erase(fruit_type)
		elif price > ideal:
			var price_range := max_price - ideal
			var chance := 1.0 if price_range <= 0.0 else (price - ideal) / price_range
			if randf() < clampf(chance, 0.0, 1.0):
				messages.append(
					{ "k": "The %s is too expensive!", "a": [ { "fruit": fruit_type } ] }
				)
				order.erase(fruit_type)

	for msg: Variant in messages:
		if not is_inside_tree() or _outcome != "":
			return
		_npc.play_anim("Talk")
		_set_order_text(msg)
		await get_tree().create_timer(3.0).timeout

	_price_checking = false
	# Patience ran out (or the day ended) mid-message: the customer already
	# resolved and is leaving — don't reopen the order over that.
	if not is_inside_tree() or _outcome != "":
		return
	if order.is_empty():
		_resolve("too_expensive") # will switch to the Walk animation itself
		return
	_npc.play_anim("Idle")
	_show_order()


func _reject_wrong_item(fruit_type: String) -> void:
	## Serving something the customer didn't ask for: doesn't count toward
	## the order, doesn't cost them anything either — just a brief callout,
	## then back to waiting on whatever's still left.
	state = CustomerState.RECEIVING
	_npc.play_anim("Talk")
	sync_state(CustomerState.RECEIVING, "Talk")
	_set_order_text(
		{
			"k": "I didn't ask for %s!",
			"a": [ { "fruit": fruit_type } if fruit_type != "" else "that" ],
		}
	)
	await get_tree().create_timer(3.0).timeout
	# A timeout/day-end resolved them during the callout: leave it alone.
	if not is_inside_tree() or _outcome != "" or state != CustomerState.RECEIVING:
		return
	state = CustomerState.WAITING
	_npc.play_anim("Idle")
	sync_state(CustomerState.WAITING, "Idle")
	_show_order()


func _reject_water_scam() -> void:
	## The player served plain water — refuse to pay and leave.
	state = CustomerState.RECEIVING
	_npc.play_anim("Talk")
	sync_state(CustomerState.RECEIVING, "Talk")
	_set_order_text(
		{ "k": "This is not lemonade, it's stale water. Why are you trying to scam me?" }
	)
	await get_tree().create_timer(3.0).timeout
	if not is_inside_tree() or _outcome != "":
		return
	_engaged_with_player = false
	_engaged_player = null
	_hide_order_bubble()
	_resolve("scam")


func _resize_order_panel() -> void:
	if _ui_panel == null or _ui_label == null:
		return
	var content: Control = _prompt_label \
			if _prompt_label != null and _prompt_label.visible else _ui_label
	var label_size := content.get_combined_minimum_size()
	var pad := Vector2(8, 4) * BUBBLE_UI_SCALE
	_ui_panel.size = label_size + pad * 2
	_ui_label.position = pad
	# The label's own size never got updated here, so as the text got shorter
	# (e.g. an item removed from the order) it kept centering within its old,
	# stale bounds instead of the new (smaller) panel — causing the text to
	# drift out of alignment with the panel around it.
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
	sync_show_order("")


## Shows a world-space "Talk to X" prompt where the dialogue bubble
## appears, driven by the interactable's highlight. Local-only — never
## synced, so it can't fight the order bubble on other peers.
func _is_regular() -> bool:
	## True when this NPC's perfect-cup counter is maxed for this stand.
	if stand == null or npc_id < 0:
		return false
	var entry: Dictionary = stand.get_npc_collection().get(npc_id, { })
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
	if state == CustomerState.AWAITING_PAYMENT:
		action = "collect payment"
	elif p != null and p.held_item == HeldItem.CUP_FILLED:
		action = "serve %s lemonade" % who if who != "" else "serve lemonade"
	elif who != "":
		action = "talk to %s" % who
	else:
		action = "take order"
	var icon_h := int(12 * BUBBLE_UI_SCALE)
	if _is_regular():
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
	_prompt_active = false
	# Local-only hide — NOT _hide_order_bubble(), which would broadcast a
	# sync to clear the order bubble on every peer.
	if _ui_panel:
		_ui_panel.visible = false
	if _ui_label:
		_ui_label.visible = false
	if _prompt_label:
		_prompt_label.visible = false
	if _bubble_sprite:
		_bubble_sprite.visible = false


func _build_order_bubble() -> void:
	# Hide the scene's Label3D — we use a SubViewport-rendered panel on a
	# billboarded Sprite3D instead, so the bubble is a fixed-size
	# world-space element (same pattern as the patience circle).
	order_label.visible = false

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
	# Draw after every other transparent object — no_depth_test ignores
	# the depth buffer, but nearby transparent meshes (e.g. the pitcher's
	# liquid) sort later and would still paint over the bubble.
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
	viewport.size = Vector2i(192, 192)
	add_child(viewport)

	var tex := _create_ring_texture(192, 0.84)

	_patience_progress = TextureProgressBar.new()
	_patience_progress.name = "PatienceProgress"
	_patience_progress.size = Vector2(192, 192)
	_patience_progress.texture_under = _create_ring_texture(192, 0.0)
	_patience_progress.tint_under = Color(0.08, 0.09, 0.11, 1.0)
	_patience_progress.fill_mode = TextureProgressBar.FILL_CLOCKWISE
	_patience_progress.nine_patch_stretch = false
	_patience_progress.texture_progress = tex
	_patience_progress.tint_progress = Color.WHITE
	_patience_progress.max_value = 1000.0
	_patience_progress.value = 1000.0
	_patience_progress.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	viewport.add_child(_patience_progress)

	_order_icon = TextureRect.new()
	_order_icon.position = Vector2(32, 44)
	_order_icon.size = Vector2(128, 128)
	_order_icon.self_modulate = Color.WHITE
	_order_icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_order_icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	viewport.add_child(_order_icon)
	_order_count_label = Label.new()
	_order_count_label.position = Vector2(108, 24)
	_order_count_label.size = Vector2(52, 60)
	_order_count_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var count_font := FontVariation.new()
	count_font.base_font = ThemeDB.fallback_font
	count_font.variation_embolden = 1.2
	_order_count_label.add_theme_font_override("font", count_font)
	_order_count_label.add_theme_font_size_override("font_size", 56)
	_order_count_label.add_theme_constant_override("outline_size", 0)
	viewport.add_child(_order_count_label)
	_order_unknown_label = Label.new()
	_order_unknown_label.text = "?"
	_order_unknown_label.position = Vector2(32, 32)
	_order_unknown_label.size = Vector2(128, 128)
	_order_unknown_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_order_unknown_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_order_unknown_label.add_theme_font_size_override("font_size", 88)
	_order_unknown_label.add_theme_constant_override("outline_size", 0)
	viewport.add_child(_order_unknown_label)
	_refresh_order_indicator()

	_patience_circle = Sprite3D.new()
	_patience_circle.name = "PatienceCircle"
	_patience_circle.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_patience_circle.double_sided = true
	_patience_circle.no_depth_test = true
	_patience_circle.render_priority = 127
	_patience_circle.shaded = false
	_patience_circle.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_patience_circle.pixel_size = 0.00165
	_patience_circle.position = Vector3(0, 2.2, 0)
	_patience_circle.texture = viewport.get_texture()
	add_child(_patience_circle)
	_apply_ui_tonemap_comp(_patience_circle)
	if not Engine.is_editor_hint():
		EventBus.exposure_changed.connect(_on_exposure_changed_patience)


func _ignore_pedestrian_collisions() -> void:
	if not is_inside_tree():
		return
	for node in get_tree().get_nodes_in_group("pedestrians"):
		var other := node as CollisionObject3D
		if other == null or not is_instance_valid(other):
			continue
		PhysicsServer3D.body_add_collision_exception(get_rid(), other.get_rid())
		PhysicsServer3D.body_add_collision_exception(other.get_rid(), get_rid())


## Disables physics collision on clients while keeping collision shapes
## enabled for raycast interaction (highlighting, talking to NPCs).
## Called on clients since NPC positions are synced from the host.
func _disable_collision() -> void:
	# Remove from all collision layers/masks so the body doesn't
	# physically collide with anything, but keep the shape enabled
	# so raycasts can still hit it for interaction.
	collision_layer = 0
	collision_mask = 0


func _create_white_texture(size: int = 4) -> ImageTexture:
	var img := Image.create(size, size, false, Image.FORMAT_RGBA8)
	img.fill(Color.WHITE)
	return ImageTexture.create_from_image(img)


static var _ring_texture_cache: Dictionary = { }


func _create_ring_texture(size: int = 128, inner_ratio: float = 0.65) -> ImageTexture:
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


static var _ui_tonemap_shader: Shader


static func get_ui_tonemap_shader() -> Shader:
	if _ui_tonemap_shader == null:
		_ui_tonemap_shader = Shader.new()
		_ui_tonemap_shader.code = (
			"shader_type spatial;\n"
			+ "render_mode unshaded, cull_disabled, depth_test_disabled, fog_disabled;\n"
			+ "uniform sampler2D tex : source_color;\n"
			+ "uniform float boost = 1.0;\n"
			# Billboard manually — material_override drops Sprite3D's own
			# billboard flag, leaving the quad mirrored when seen from behind.
			+ "void vertex() {\n"
			+ "\tMODELVIEW_MATRIX = VIEW_MATRIX * mat4(INV_VIEW_MATRIX[0],"
			+ " INV_VIEW_MATRIX[1], INV_VIEW_MATRIX[2], MODEL_MATRIX[3]);\n"
			+ "\tMODELVIEW_NORMAL_MATRIX = mat3(MODELVIEW_MATRIX);\n"
			+ "}\n"
			+ "void fragment() {\n"
			+ "\tvec4 c = texture(tex, UV);\n"
			+ "\tALBEDO = c.rgb * boost;\n"
			+ "\tALPHA = c.a;\n"
			+ "}\n"
		)
	return _ui_tonemap_shader


func _on_exposure_changed_bubble(exposure: float) -> void:
	if _bubble_sprite != null:
		_apply_ui_tonemap_comp(_bubble_sprite, exposure)


func _on_exposure_changed_patience(exposure: float) -> void:
	if _patience_circle != null:
		_apply_ui_tonemap_comp(_patience_circle, exposure)


func _apply_ui_tonemap_comp(sprite: Sprite3D, exposure: float = 1.0) -> void:
	var mat := ShaderMaterial.new()
	mat.shader = get_ui_tonemap_shader()
	mat.set_shader_parameter("tex", sprite.texture)
	mat.set_shader_parameter("boost", 1.0 / exposure)
	# The override replaces the sprite's internal material, so the node's
	# own render_priority no longer applies — set it on the material so the
	# bubble still draws after other transparents (pitcher glass/liquid).
	mat.render_priority = 127
	sprite.material_override = mat
