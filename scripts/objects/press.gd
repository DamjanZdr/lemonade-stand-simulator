class_name Press
extends Interactable
## Fruit press: player deposits scoops, then presses to extract juice into a pitcher.
## A pitcher must be snapped to the PitcherSnapPoint before pressing works.

var fruit_type: String = ""
var fruit_count: float = 0.0

var _pressing: bool = false
var _press_progress: float = 0.0
var _press_duration: float = 1.5
var _pressed_so_far: float = 0.0
var _drop_busy: bool = false
## The host drives every press (mutates the pitcher and fruit_count). Clients
## only mirror it: _press_remote marks a run that animates but never mutates.
var _press_remote: bool = false
## Peer that asked for the current press, so only they see the result hint.
var _press_initiator_peer: int = 1

const SNAP_DISTANCE: float = 1.5
## Mirrored presses end on the host's finish call; this is a fallback when
## that call never arrives (host left), so clients can't stay locked.
const REMOTE_PRESS_GRACE: float = 3.0
const ANIM_FPS: float = 30.0
const FRAME_PRESS_START: float = 0.0
const FRAME_PRESS_END: float = 10.0
const FRAME_OPEN_END: float = 20.0

# Fruit juice colors (absolute, no water blend)
const FRUIT_COLORS: Dictionary = {
	"lemon": Color(1.0, 0.9, 0.3, 1.0),
	"raspberry": Color(0.85, 0.15, 0.35, 1.0),
	"strawberry": Color(1.0, 0.2, 0.4, 1.0),
	"blueberry": Color(0.3, 0.1, 0.6, 1.0),
	"peach": Color(1.0, 0.7, 0.5, 1.0),
	"watermelon": Color(0.9, 0.1, 0.2, 1.0),
}

var _snapped_pitcher: Pitcher = null
## Net_id of a pitcher that was snapped on the host but hasn't been
## replicated to this peer yet. Resolved in _process so clients catch
## the snap even if the spawn RPC arrives after the sync_property RPC.
var _pending_snap_pitcher_net_id: int = -1

@onready var _mesh: Node3D = $PressMesh
@onready var _juice_particles: GPUParticles3D = $ParticleMarker/JuiceParticles
@onready var _juice_end_marker: Marker3D = get_node_or_null("ParticleEndMarker")
@onready var _snap_point: Marker3D = $PitcherSnapPoint
@onready var _model: Node3D = $press
@onready var _anim_player: AnimationPlayer = (
	_model.find_child("AnimationPlayer", true) if _model else null
)
var _merged_anim: Animation = null
const MERGED_ANIM_NAME: String = "merged/PressingMerged"


func _ready() -> void:
	add_to_group("press")
	add_to_group("container")
	var p := Pickupable.setup_for_container(self, "press")
	# Override can_pick_up: only allow pickup when the press is empty
	# (no fruits, no snapped pitcher, not pressing). Otherwise the
	# player's primary interact should call press.interact() to squeeze
	# fruits or pick up the pitcher.
	p.can_pickup_callback = func(player: Node) -> bool:
		if player == null or player.get("held_item") != HeldItem.NONE:
			return false
		if not can_player_use(player):
			return false
		return fruit_count <= 0.0 and not _pressing and not has_snapped_pitcher()
	_build_merged_animation()


## Solve droplet lifetime so particles die at ParticleEndMarker's height.
## JuiceParticles runs in world space (local_coords=false), so the fall
## distance is measured between the markers' global positions — the
## placed press's scale is already baked into that. If the marker is
## absent the scene's default lifetime is used.
func _setup_juice_stream() -> void:
	if _juice_particles == null or _juice_end_marker == null:
		return
	var ppm := _juice_particles.process_material as ParticleProcessMaterial
	if ppm == null:
		return
	# Sphere emission scales with the node (cloud instead of stream) and a
	# stale editor save can reintroduce it — pin to point at runtime.
	ppm.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_POINT
	var d: float = _juice_particles.global_position.distance_to(
		_juice_end_marker.global_position
	)
	if d <= 0.0:
		return
	var v0: float = ppm.initial_velocity_max
	var g: float = absf(ppm.gravity.y)
	var t: float
	if g > 0.01:
		t = (-v0 + sqrt(v0 * v0 + 2.0 * g * d)) / g
	else:
		t = d / maxf(v0, 0.01)
	_juice_particles.lifetime = clampf(t, 0.1, 5.0)


func _process(delta: float) -> void:
	_update_snap()

	# On clients, resolve a pending snap once the pitcher has been
	# replicated to this peer (the spawn RPC may arrive after the
	# sync_property RPC that set _pending_snap_pitcher_net_id).
	if _snapped_pitcher == null and _pending_snap_pitcher_net_id != -1:
		var pitcher := WorldSync.find_node_by_net_id(_pending_snap_pitcher_net_id)
		if pitcher != null and pitcher is Pitcher:
			_snapped_pitcher = pitcher as Pitcher
			if _snap_point != null:
				_snapped_pitcher.global_position = _snap_point.global_position

	if _pressing:
		_press_progress += delta
		if _press_remote:
			# Host drives the pitcher; this peer only animates.
			if _press_progress >= _press_duration + REMOTE_PRESS_GRACE:
				_end_press_visuals()
			elif _press_progress <= _press_duration:
				_update_press_animation()
			return
		# Incrementally add fruit juice to the pitcher as the press goes down
		if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher) and fruit_count > 0.0:
			var per_fruit := _press_duration / fruit_count
			var target_pressed := floorf(_press_progress / per_fruit)
			target_pressed = minf(target_pressed, fruit_count)
			if target_pressed > _pressed_so_far:
				var to_add := target_pressed - _pressed_so_far
				var ok := _snapped_pitcher.add_ingredient(fruit_type, to_add)
				if ok:
					_pressed_so_far = target_pressed
				else:
					_finish_press()
					return

		if _press_progress >= _press_duration:
			_finish_press()
			return
		# Drive the pressing animation segment (frame 0-10)
		_update_press_animation()


func _update_press_animation() -> void:
	if _anim_player == null or _merged_anim == null:
		return
	var press_segment := FRAME_PRESS_END / ANIM_FPS # 10/30 = 0.333s
	var t := (_press_progress / _press_duration) * press_segment
	_anim_player.seek(t, true)


func _update_snap() -> void:
	## Keep snapped pitcher aligned; clear if lost.
	if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher):
		if not _snapped_pitcher.global_position.is_equal_approx(_snap_point.global_position):
			_snapped_pitcher.global_position = _snap_point.global_position
		return
	_snapped_pitcher = null


func interact(player: Node) -> void:
	var p := player as Player
	if p == null:
		return
	# Only the stand that owns this press can interact with it.
	if not can_player_use(player):
		return
	# Fruit is still flying into the press: it hasn't landed in fruit_count
	# yet, so an empty-hand click would read the press as empty and yank the
	# pitcher out from under the drop.
	if _drop_busy:
		return

	# Deposit fruit scoops into press
	if p.held_item == HeldItem.SUPPLY_BOX \
			and p.held_item_data.get("source") == "bin_scoop":
		if _pressing:
			EventBus.interaction_hint_changed.emit("Wait for the press to finish")
			return
		var itype: String = p.held_item_data.get("ingredient_type", "")
		var amount: float = p.held_item_data.get("amount", 0.0)
		if not _is_fruit(itype):
			EventBus.interaction_hint_changed.emit("Only fruits go in the press!")
			return
		# Cannot mix fruit types
		if fruit_count > 0.0 and fruit_type != itype:
			EventBus.interaction_hint_changed.emit(
				tr("Cannot mix %s with %s!") % [tr(itype.capitalize()), tr(fruit_type.capitalize())],
			)
			return
		if not has_snapped_pitcher():
			EventBus.interaction_hint_changed.emit("Place a pitcher in the press first!")
			return
		if not _pitcher_accepts_fruit_type(itype):
			EventBus.interaction_hint_changed.emit("Pitcher cannot accept this fruit!")
			return
		# Reserve pitcher capacity for fruit already waiting in the press. This
		# prevents loading 10 more fruit when the pitcher already contains 5.
		var capacity := _remaining_load_capacity()
		if capacity <= 0.0:
			EventBus.interaction_hint_changed.emit("Pitcher has no room for more fruit!")
			return
		var start_pos := _get_hand_pos(player)
		if amount > capacity:
			# Only load what fits; the rest stays in the scoop.
			p.inventory.update_held_amount(amount - capacity)
			_animate_fruit_drop(itype, capacity, start_pos)
		else:
			p.inventory.clear_held()
			_animate_fruit_drop(itype, amount, start_pos)
		return

	# Start pressing if fruits inside, hands empty, and a valid pitcher is snapped
	if p.held_item == HeldItem.NONE and fruit_count > 0.0 and not _pressing:
		if _snapped_pitcher == null or not is_instance_valid(_snapped_pitcher):
			EventBus.interaction_hint_changed.emit("Snap a pitcher to the press first!")
			return
		if not _can_press_into_pitcher(_snapped_pitcher):
			# Pressing is impossible in this state, so the only useful LMB
			# action is ejecting the pitcher — the take-pitcher branch below
			# only runs when the press has no fruit, which used to leave a
			# loaded press + bad pitcher permanently stuck.
			EventBus.interaction_hint_changed.emit(
				"Pitcher is locked, incompatible, or has insufficient space — removing it!"
			)
			_take_snapped_pitcher(p)
			return
		if WorldSync.is_host():
			_start_press(multiplayer.get_unique_id())
		else:
			# The host validates and drives the press, then mirrors it here.
			WorldSync.request_container_action(self, "press_start", [])
		return

	# Pick up pitcher from press if press is empty
	if (
		p.held_item == HeldItem.NONE and fruit_count <= 0.0 \
				and not _pressing
		and has_snapped_pitcher()
	):
		_take_snapped_pitcher(p)
		return

	# Pick up the press container (only if empty, no snapped pitcher, and not pressing)
	if (
		p.held_item == HeldItem.NONE and fruit_count <= 0.0 \
				and not _pressing
		and not has_snapped_pitcher()
	):
		p.pickup_container(self, "press")


func interact_secondary(player: Node) -> void:
	var p := player as Player
	if p == null or p.held_item != HeldItem.NONE or _pressing or _drop_busy:
		return
	if not can_player_use(player):
		return
	if has_snapped_pitcher():
		_take_snapped_pitcher(p)
		return
	if fruit_count <= 0.0:
		p.pickup_container(self, "press")


func _take_snapped_pitcher(player: Player) -> void:
	var pitcher := _snapped_pitcher
	_snapped_pitcher = null
	_pending_snap_pitcher_net_id = -1
	WorldSync.sync_property(self, "_pending_snap_pitcher_net_id", -1)
	pitcher.visible = false
	pitcher.set_pitcher_visible(false)
	player.pickup_container(pitcher, "pitcher")


func _get_pitcher_hint() -> String:
	if _snapped_pitcher == null or not is_instance_valid(_snapped_pitcher):
		return ""
	var vol := _snapped_pitcher.get_liquid_volume()
	if vol <= 0.0:
		return tr(" (pitcher empty)")
	return tr(" (pitcher: %s, %.1f liq)") % [_snapped_pitcher.get_contents_string(), vol]


func get_hint(player: Node) -> String:
	var p := player as Player
	if p == null:
		return ""
	if _drop_busy:
		return ""
	if _pressing:
		return tr("Press | pressing %s...") % tr(fruit_type.capitalize())
	if p.held_item == HeldItem.SUPPLY_BOX \
			and p.held_item_data.get("source") == "bin_scoop":
		var itype: String = p.held_item_data.get("ingredient_type", "")
		if not _is_fruit(itype):
			return "Press | only accepts fruits"
		if fruit_count > 0.0 and fruit_type != itype:
			return tr("Press | cannot mix fruit types (has %.0f %s)") % [
				fruit_count,
				tr(fruit_type.capitalize()),
			]
		if not has_snapped_pitcher():
			return "Press | place a pitcher first"
		if not _pitcher_accepts_fruit_type(itype):
			return "Press | pitcher cannot accept this fruit"
		return tr("Press | LMB: add %s (room for %.0f)") % [
			tr(itype.capitalize()),
			_remaining_load_capacity(),
		]
	if fruit_count > 0.0:
		if not has_snapped_pitcher():
			return tr("Press | snap a pitcher! (%.0f %s ready)") % [
				fruit_count,
				tr(fruit_type.capitalize()),
			]
		if not _can_press_into_pitcher(_snapped_pitcher):
			return tr("Press | pitcher incompatible%s") % _get_pitcher_hint()
		return tr("Press | LMB: press %s into pitcher%s") % [
			"%.0f %s" % [fruit_count, tr(fruit_type.capitalize())],
			_get_pitcher_hint(),
		]
	if fruit_count <= 0.0 and has_snapped_pitcher():
		return tr("Pitcher | LMB: pick up%s") % _get_pitcher_hint()
	if fruit_count <= 0.0 and not has_snapped_pitcher():
		return "Press | LMB: pick up"
	return "Press | has fruit or pitcher — cannot pick up"


func _is_fruit(ingredient_type: String) -> bool:
	var path := "res://resources/data/" + ingredient_type + ".tres"
	if not ResourceLoader.exists(path):
		return false
	var res := load(path)
	return res is IngredientData


func _get_press_duration() -> float:
	if fruit_type.is_empty() or fruit_count <= 0.0:
		return 1.5
	var path := "res://resources/data/" + fruit_type + ".tres"
	if not ResourceLoader.exists(path):
		return 1.5 * fruit_count
	var data := load(path) as IngredientData
	if data == null:
		return 1.5 * fruit_count
	var duration := data.press_time_per_fruit * fruit_count
	var press_bonus: float = UpgradeManager.get_effect_total_for_node("press_speed", self)
	if press_bonus > 0.0:
		duration /= (1.0 + press_bonus)
	return duration


func _build_merged_animation() -> void:
	if _anim_player == null:
		return
	var lib := _anim_player.get_animation_library("")
	if lib == null:
		return
	var anim_pressing := lib.get_animation("Pressing")
	var anim_cyl := lib.get_animation("Cylinder_011Action")
	if anim_pressing == null or anim_cyl == null:
		return

	# Pick the track with the most keys for each path
	var track_best: Dictionary = { }
	for i in range(anim_pressing.get_track_count()):
		var path: NodePath = anim_pressing.track_get_path(i)
		var count: int = anim_pressing.track_get_key_count(i)
		track_best[path] = [anim_pressing, i, count]
	for i in range(anim_cyl.get_track_count()):
		var path: NodePath = anim_cyl.track_get_path(i)
		var count: int = anim_cyl.track_get_key_count(i)
		if track_best.has(path):
			if count > track_best[path][2]:
				track_best[path] = [anim_cyl, i, count]
		else:
			track_best[path] = [anim_cyl, i, count]

	_merged_anim = Animation.new()
	_merged_anim.resource_name = "PressingMerged"
	_merged_anim.length = anim_pressing.length

	for path in track_best.keys():
		var src: Animation = track_best[path][0]
		var src_idx: int = track_best[path][1]
		var track_type: int = src.track_get_type(src_idx)
		var new_track: int = _merged_anim.add_track(track_type)
		_merged_anim.track_set_path(new_track, path)
		_merged_anim.track_set_interpolation_type(
			new_track,
			src.track_get_interpolation_type(src_idx),
		)
		_merged_anim.track_set_enabled(new_track, true)
		var key_count: int = src.track_get_key_count(src_idx)
		for k in range(key_count):
			var time: float = src.track_get_key_time(src_idx, k)
			var value: Variant = src.track_get_key_value(src_idx, k)
			_merged_anim.track_insert_key(new_track, time, value)

	var merged_lib := AnimationLibrary.new()
	merged_lib.add_animation("PressingMerged", _merged_anim)
	_anim_player.add_animation_library("merged", merged_lib)


func set_highlight(on: bool) -> void:
	# Always clear tracked outlines first — a previously highlighted pitcher
	# may have been unsnapped and carried away since, and _apply_outline can
	# no longer reach it once it leaves this subtree.
	_clear_highlight_outlines()
	if not on:
		return
	# When a pitcher is snapped, highlight the pitcher (not the press body)
	# unless the player is holding fruit (in which case highlight the press).
	if has_snapped_pitcher():
		var player := WorldSync.get_local_player() as Player
		var holding_fruit := false
		if player != null and player.held_item == HeldItem.SUPPLY_BOX \
				and player.held_item_data.get("source") == "bin_scoop":
			holding_fruit = true
		if holding_fruit:
			_apply_outline(self, true)
		else:
			_apply_outline(_snapped_pitcher, true)
	else:
		_apply_outline(self, true)


func has_snapped_pitcher() -> bool:
	return _snapped_pitcher != null and is_instance_valid(_snapped_pitcher)


func _pitcher_accepts_fruit_type(itype: String) -> bool:
	if not has_snapped_pitcher():
		return false
	# A fully-drained pitcher is reusable even if cups_poured/SERVING
	# weren't reset (e.g. drained via a path that skipped _clear_and_return).
	if _snapped_pitcher.cups_poured > 0 \
			or _snapped_pitcher.state == Pitcher.PitcherState.SERVING:
		if not _snapped_pitcher.is_fully_empty():
			return false
	if _snapped_pitcher.water > 0.0:
		return false
	return _snapped_pitcher.fruit_type.is_empty() or _snapped_pitcher.fruit_type == itype


func _remaining_load_capacity() -> float:
	if not has_snapped_pitcher():
		return 0.0
	return maxf(
		0.0,
		Balancing.PITCHER_MAX_LIQUID - _snapped_pitcher.get_liquid_volume() - fruit_count,
	)


func snap_pitcher(pitcher: Pitcher, onboarding_stand: StandUnit = null) -> void:
	_snapped_pitcher = pitcher
	_pending_snap_pitcher_net_id = WorldSync.get_net_id(pitcher)
	var report_stand := (
		onboarding_stand if onboarding_stand != null else OnboardingManager.stand_for_node(self)
	)
	OnboardingManager.report(report_stand, "pitcher_placed", { "type": "press" })
	if _snap_point != null:
		_snapped_pitcher.global_position = _snap_point.global_position


func sync_snapped_pitcher() -> void:
	WorldSync.sync_property(self, "_pending_snap_pitcher_net_id", _pending_snap_pitcher_net_id)


## Client → host: request to snap a held pitcher to this press. The host
## spawns the pitcher at the snap point, applies the recipe state, snaps
## it, and syncs to all clients. This is the authoritative path — clients
## never snap locally because WorldSync.request_spawn() returns null on
## clients.
func apply_pitcher_snap_request(recipe: Dictionary, stand_owner: String) -> bool:
	if not is_multiplayer_authority():
		return false
	if has_snapped_pitcher() or not can_snap_pitcher(recipe):
		return false
	# Spawn the pitcher at the snap point.
	var snap_pos := get_snap_global_position()
	var snap_rot := Vector3.ZERO
	var state: Dictionary = {
		"_net_groups": ["container", "pitcher"],
		"_net_scale": Vector3.ONE * 0.1008,
		"fruit_type": recipe.get("fruit_type", ""),
		"fruit_count": recipe.get("fruit_count", recipe.get("lemons", 0.0)),
		"sugar": recipe.get("sugar", 0.0),
		"ice": recipe.get("ice", 0.0),
		"water": recipe.get("water", 0.0),
		"cups_poured": recipe.get("cups_poured", 0),
	}
	if stand_owner != "":
		state["stand_owner"] = stand_owner
	var pitcher := WorldSync.request_spawn(
		"res://scenes/objects/pitcher.tscn",
		snap_pos,
		snap_rot,
		state,
	) as Pitcher
	if pitcher == null:
		return false
	# Apply the placement scale so the host's pitcher matches clients.
	pitcher.scale = Vector3.ONE * 0.1008
	# Apply recipe state (request_spawn on host returns the instance, but
	# _ready() has already run with defaults, so we re-apply the recipe).
	pitcher.fruit_type = recipe.get("fruit_type", "")
	pitcher.fruit_count = recipe.get("fruit_count", recipe.get("lemons", 0.0))
	pitcher.sugar = recipe.get("sugar", 0.0)
	pitcher.ice = recipe.get("ice", 0.0)
	pitcher.water = recipe.get("water", 0.0)
	pitcher.cups_poured = recipe.get("cups_poured", 0)
	if pitcher.cups_poured > 0:
		pitcher.state = Pitcher.PitcherState.SERVING
	elif pitcher.fruit_count > 0.0 and pitcher.water > 0.0:
		pitcher.state = Pitcher.PitcherState.COMPLETE
	else:
		pitcher.state = Pitcher.PitcherState.PREPPING
	pitcher.set_pitcher_visible(true)
	pitcher.sync_fill_display()
	pitcher.call_deferred("update_label")
	# Snap the pitcher to the press and sync to all clients.
	snap_pitcher(pitcher, OnboardingManager.find_stand(stand_owner))
	sync_snapped_pitcher()
	return true


func can_snap_pitcher(recipe: Dictionary) -> bool:
	if has_snapped_pitcher():
		return false
	var fcount: float = recipe.get("fruit_count", recipe.get("lemons", 0.0))
	var water: float = recipe.get("water", 0.0)
	var sugar: float = recipe.get("sugar", 0.0)
	var ice: float = recipe.get("ice", 0.0)
	if fcount == 0.0 and water == 0.0 and sugar == 0.0 and ice == 0.0:
		return true
	var ftype: String = recipe.get("fruit_type", "")
	# A pitcher with sugar/ice but no fruit juice can never accept pressed
	# fruit — its fruit_type is "" so it would snap fine but then fail
	# _can_press_into_pitcher() forever, wedging the press. Reject it.
	if water == 0.0 and ftype != "" and (fruit_type == "" or ftype == fruit_type):
		return true
	return false


func get_pitcher_snap_hint(recipe: Dictionary) -> String:
	if has_snapped_pitcher():
		return "Press | already has a pitcher"
	if not can_snap_pitcher(recipe):
		return "Press | pitcher incompatible"
	return "Press | LMB: snap pitcher"


func get_snap_global_position() -> Vector3:
	if _snap_point == null:
		return global_position
	return _snap_point.global_position


func _can_press_into_pitcher(pitcher: Pitcher) -> bool:
	if pitcher.cups_poured > 0 or pitcher.state == Pitcher.PitcherState.SERVING:
		if not pitcher.is_fully_empty():
			return false
	if pitcher.get_liquid_volume() + fruit_count > Balancing.PITCHER_MAX_LIQUID:
		return false
	## Empty pitcher is always valid.
	if (
		pitcher.fruit_count == 0.0 and pitcher.water == 0.0 \
				and pitcher.sugar == 0.0
		and pitcher.ice == 0.0
	):
		return true
	## Otherwise: no water yet, and same fruit type.
	return pitcher.water == 0.0 and pitcher.fruit_type == fruit_type


## True while this press is squeezing into [param pitcher] (mirrored to peers).
func is_pressing_into(pitcher: Node) -> bool:
	return _pressing and _snapped_pitcher != null and _snapped_pitcher == pitcher


## True while the press must not be picked up or emptied.
func is_busy() -> bool:
	return _pressing or fruit_count > 0.0


## Host-only: broadcast the authoritative fruit load to every peer (and so to
## world snapshots and saves, which read the host's values).
func _sync_fruit_state() -> void:
	if not WorldSync.is_host():
		return
	WorldSync.sync_properties(self, { "fruit_type": fruit_type, "fruit_count": fruit_count })


## Host-only: apply fruit a client dropped into the press. Always rebroadcasts
## so the client's optimistic value is corrected even when this is rejected.
func host_apply_load(itype: String, amount: float) -> void:
	if not WorldSync.is_host():
		return
	if amount > 0.0 and _is_fruit(itype) and (fruit_count <= 0.0 or fruit_type == itype):
		fruit_type = itype
		fruit_count += amount
	_sync_fruit_state()


## Host-only: validate a client's press request against host state.
func host_request_press_start(sender: int) -> void:
	if not WorldSync.is_host() or _pressing or fruit_count <= 0.0:
		return
	if not has_snapped_pitcher() or not _can_press_into_pitcher(_snapped_pitcher):
		return
	_start_press(sender)


func _start_press(initiator_peer: int = 1) -> void:
	_pressing = true
	_press_remote = false
	_press_initiator_peer = initiator_peer
	_press_progress = 0.0
	_pressed_so_far = 0.0
	_press_duration = _get_press_duration()
	if WorldSync.is_host():
		WorldSync.sync_call(
			self, "_remote_press_started", [fruit_type, fruit_count, _press_duration]
		)
	_play_press_start_visuals()


## Client mirror of a host-driven press: animate, SFX and particles only.
func _remote_press_started(ftype: String, fcount: float, duration: float) -> void:
	if WorldSync.is_host():
		return
	fruit_type = ftype
	fruit_count = fcount
	_pressing = true
	_press_remote = true
	_press_progress = 0.0
	_pressed_so_far = 0.0
	_press_duration = duration
	_play_press_start_visuals()


## Client mirror of the host finishing a press.
func _remote_press_finished(initiator_peer: int, pressed: float, ftype: String) -> void:
	if WorldSync.is_host():
		return
	_end_press_visuals()
	if initiator_peer == multiplayer.get_unique_id():
		EventBus.interaction_hint_changed.emit(
			tr("Pressed %.0f %s into pitcher!") % [pressed, tr(ftype.capitalize())],
		)


func _end_press_visuals() -> void:
	_pressing = false
	_press_remote = false
	_press_progress = 0.0
	if _mesh:
		_mesh.position.y = 0.0
	if _juice_particles != null:
		_juice_particles.emitting = false
	if _anim_player != null and _merged_anim != null:
		_anim_player.play(MERGED_ANIM_NAME)
		_anim_player.seek(FRAME_PRESS_END / ANIM_FPS, true)
	if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher):
		_snapped_pitcher.end_press_eraser_animation()


func _play_press_start_visuals() -> void:
	AudioManager.play_sfx("press_fruits", global_position, _press_duration)
	# Start merged animation at frame 0 and pause so we can drive it manually
	if _anim_player != null and _merged_anim != null:
		_anim_player.play(MERGED_ANIM_NAME)
		_anim_player.pause()
		_anim_player.seek(FRAME_PRESS_START / ANIM_FPS, true)
	if _juice_particles != null:
		var ppm := _juice_particles.process_material as ParticleProcessMaterial
		if ppm != null:
			ppm.color = FRUIT_COLORS.get(fruit_type, Color(1.0, 0.9, 0.3, 1.0))
		_setup_juice_stream()
		_juice_particles.emitting = true
	# Preview the fruit color on the pitcher so liquid shows correct color immediately
	if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher) and fruit_count > 0.0:
		if _snapped_pitcher.fruit_type == "":
			_snapped_pitcher.fruit_type = fruit_type
		_snapped_pitcher.update_liquid_color()
		var target_vol := _snapped_pitcher.get_liquid_volume() + fruit_count
		_snapped_pitcher.start_press_eraser_animation(target_vol, _press_duration)


func _finish_press() -> void:
	# Play the "opening back up" segment, stop particles, end the eraser
	# animation regardless of whether the pitcher moved away.
	_end_press_visuals()
	var local_initiator := _press_initiator_peer == multiplayer.get_unique_id()
	var pressed_type := fruit_type

	if _snapped_pitcher == null or not is_instance_valid(_snapped_pitcher):
		if local_initiator:
			EventBus.interaction_hint_changed.emit("Pitcher moved away during press!")
		# Whatever was already squeezed went into the vanished pitcher — keep
		# only the unpressed remainder so it can't be pressed a second time.
		fruit_count = maxf(0.0, fruit_count - _pressed_so_far)
		if fruit_count <= 0.0:
			fruit_type = ""
		var pressed_before_loss := _pressed_so_far
		_pressed_so_far = 0.0
		_sync_fruit_state()
		WorldSync.sync_call(
			self, "_remote_press_finished",
			[_press_initiator_peer, pressed_before_loss, pressed_type],
		)
		return

	# Add any remaining amount that wasn't added during incremental pressing.
	# If the pitcher filled early, whatever wouldn't fit stays in the press
	# so no fruit is silently lost.
	var leftover := 0.0
	if _pressed_so_far < fruit_count:
		var remaining := fruit_count - _pressed_so_far
		if not _snapped_pitcher.add_ingredient(fruit_type, remaining):
			leftover = remaining

	var pressed := fruit_count - leftover
	if local_initiator:
		EventBus.interaction_hint_changed.emit(
			tr("Pressed %.0f %s into pitcher!") % [pressed, tr(fruit_type.capitalize())],
		)
	OnboardingManager.report(
		OnboardingManager.stand_for_node(self),
		"fruit_pressed",
		{ "type": fruit_type, "amount": pressed },
	)
	fruit_count = leftover
	if leftover <= 0.0:
		fruit_type = ""
	_pressed_so_far = 0.0
	_sync_fruit_state()
	WorldSync.sync_call(
		self, "_remote_press_finished", [_press_initiator_peer, pressed, pressed_type]
	)


func _animate_fruit_drop(itype: String, amount: float, start_pos: Vector3) -> void:
	# Teammates see the throw too (cosmetic only; the host applies the load).
	WorldSync.sync_call(
		self, "_remote_fruit_drop", [itype, start_pos, multiplayer.get_unique_id()]
	)
	_play_fruit_drop_visual(itype, start_pos, _on_fruit_landed.bind(itype, amount))


## Cosmetic throw arc into the press. [param on_landed] runs when it lands.
func _play_fruit_drop_visual(itype: String, start_pos: Vector3, on_landed: Callable) -> void:
	_drop_busy = true
	var fruit_mesh := _make_fruit_mesh(itype)
	add_child(fruit_mesh)
	var target_local := Vector3.ZERO
	var press_area := _model.get_node_or_null("PressArea") as Node3D
	if press_area:
		target_local = to_local(press_area.global_position)
	var tween := _animate_throw_arc(fruit_mesh, start_pos, target_local)
	if tween:
		tween.finished.connect(
			func():
				fruit_mesh.queue_free()
				_drop_busy = false
				AudioManager.play_sfx("fruit_in_crate", global_position)
				on_landed.call(),
		)
	else:
		fruit_mesh.queue_free()
		_drop_busy = false
		on_landed.call()


## Another peer threw fruit into this press: play the arc, change nothing.
func _remote_fruit_drop(itype: String, start_pos: Vector3, initiator_peer: int) -> void:
	if initiator_peer == multiplayer.get_unique_id():
		return
	_play_fruit_drop_visual(itype, start_pos, func(): pass)


func _on_fruit_landed(itype: String, amount: float) -> void:
	if WorldSync.is_host():
		host_apply_load(itype, amount)
	else:
		# Optimistic local value for the hint; the host's broadcast of its
		# authoritative fruit_count overwrites it.
		fruit_type = itype
		fruit_count += amount
		WorldSync.request_container_action(self, "press_load", [itype, amount])
	OnboardingManager.report(
		OnboardingManager.stand_for_node(self),
		"fruit_loaded",
		{ "type": itype, "amount": amount },
	)
	EventBus.interaction_hint_changed.emit(
		tr("%s in press: %.0f") % [tr(fruit_type.capitalize()), fruit_count],
	)


func _make_fruit_mesh(itype: String) -> Node3D:
	var path := "res://assets/models/props/%s.glb" % itype
	var s := load(path) as PackedScene
	if s:
		var inst := s.instantiate() as Node3D
		inst.scale = Vector3.ONE * 0.075
		return inst
	var m := MeshInstance3D.new()
	var sphere := SphereMesh.new()
	sphere.radius = 0.038
	sphere.height = 0.076
	m.mesh = sphere
	return m
