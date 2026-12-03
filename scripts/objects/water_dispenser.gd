class_name WaterDispenser
extends Interactable
## Water dispenser: holds water that fills pitchers. Refilled from shop water boxes.
## Pitcher snaps to Marker3D. Click to fill. Tap handle rotates during fill.

var water_fillings: int = 10
var max_fillings: int = 10

@export var fill_time_per_pitcher: float = 2.0

var _is_filling: bool = false
var _fill_progress: float = 0.0
var _fill_amount: float = 0.0
var _snapped_pitcher: Pitcher = null
var _pending_snap_pitcher_net_id: int = -1
var _tap_tween: Tween = null
var _last_display_fillings: float = -1000.0

@onready var _water_mesh: MeshInstance3D = $CSGCombiner3D/Water
@onready var _tap_mesh: MeshInstance3D = $"water dispenser/TapObject"
@onready var _snap_point: Marker3D = $Marker3D
@onready var _juice_particles: GPUParticles3D = get_node_or_null(
	"ParticleMarker/JuiceParticles"
)
@onready var _juice_end_marker: Marker3D = get_node_or_null("ParticleEndMarker")

const TAP_Y_CLOSED: float = 110.0
const TAP_Y_OPEN: float = 250.0
const WATER_COLOR: Color = Color(0.29411766, 0.5411765, 1.0, 1.0)

## Water level is shown by clipping the tank mesh at a local height via the
## liquid_clip shader + a cap disc — the CSG-eraser look without rebuilds.
## scale.y would squash the tank's shaped profile and float mid-mesh (its
## pivot is near the center, not the bottom).
var _water_bottom: float = 0.0
var _water_top: float = 1.0
var _water_profile: PackedVector2Array
var _water_mat: ShaderMaterial = null
var _water_cap: MeshInstance3D = null
var _water_display: float = 0.0
var _water_node_scale: Vector3 = Vector3.ONE
var _water_node_pos: Vector3 = Vector3.ZERO


func _ready() -> void:
	add_to_group("water_dispenser")
	add_to_group("container")
	# Fixed authored appliance (like the stand/computer) — never swept,
	# freed, or respawned; only its net_id/state syncs.
	add_to_group("fixed_object")
	# Assign stand ownership based on parent StandUnit.
	var parent := get_parent()
	if parent != null and parent is StandUnit:
		stand_owner = parent.name
	if _water_mesh != null and _water_mesh.mesh != null:
		var aabb := _water_mesh.mesh.get_aabb()
		_water_bottom = aabb.position.y
		_water_top = aabb.end.y
		_water_profile = LiquidFill.build_profile(_water_mesh.mesh)
		_water_node_scale = _water_mesh.scale
		_water_node_pos = _water_mesh.position
		_water_mesh.scale = _water_node_scale # undo any stale runtime squash
		_water_mesh.position = _water_node_pos
		_water_mat = LiquidFill.make_material(WATER_COLOR)
		_water_mesh.material_override = _water_mat
		_water_cap = _water_mesh.get_parent().get_node_or_null("WaterCap") as MeshInstance3D
		if _water_cap == null:
			_water_cap = LiquidFill.make_cap(_water_mat)
			_water_cap.name = "WaterCap"
			_water_mesh.get_parent().add_child(_water_cap)
		_water_cap.material_override = _water_mat
	_update_water_visual()


## Sets the displayed fill fraction in one write (mesh-local clip + cap).
func _set_water_level(t: float) -> void:
	if _water_mesh == null:
		return
	_water_display = clampf(t, 0.0, 1.0)
	LiquidFill.apply(
		_water_mesh, _water_cap, _water_mat, _water_profile,
		_water_bottom, _water_top, _water_display, WATER_COLOR,
		_water_node_scale.y, _water_node_pos.y, _water_node_scale.x
	)


func _apply_water_display(t: float) -> void:
	_set_water_level(t)


## Host-only: apply a refill and sync to all clients.
func apply_refill(to_add: int) -> void:
	water_fillings = mini(water_fillings + to_add, max_fillings)
	_update_water_visual()
	WorldSync.sync_property(self, "water_fillings", water_fillings)
	WorldSync.sync_call(self, "_update_water_visual")


## Settles a water-box deposit after the host confirms it (clients) or
## immediately (host path). The held box is decremented by the APPLIED
## amount so clamped/dropped requests can't silently eat units.
func on_deposit_confirmed(applied: float, player: Node = null) -> void:
	if player == null:
		player = WorldSync.get_local_player()
	if player == null or player.inventory == null:
		return
	if player.held_item != HeldItem.SUPPLY_BOX:
		return
	if (
		player.held_item_data.get("source", "") != "delivery"
		or player.held_item_data.get("ingredient_type", "") != "water"
	):
		return
	var remaining := maxf(0.0, float(player.held_item_data.get("amount", 0.0)) - applied)
	if remaining > 0.0:
		player.inventory.update_held_amount(remaining)
	else:
		player.inventory.make_held_trash(Balancing.TRASH_REFUND_EMPTY_BOX, "empty_box")


## Host-only: apply finishing a fill and sync to all clients.
## Idempotent: every peer's _process can trigger a finish, and clients
## relay it to the host via request_container_action("finish_fill"), so a
## second invocation would double-add water. Guard on _is_filling.
func apply_finish_fill() -> void:
	if not _is_filling:
		return
	_is_filling = false
	_fill_progress = 0.0
	if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher):
		_snapped_pitcher.locked_by_dispenser = false
	water_fillings = maxi(water_fillings - 1, 0)
	_update_water_visual()
	if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher):
		var water_before := _snapped_pitcher.water
		_snapped_pitcher.water += _fill_amount
		GameLog.log(
			"[Dispenser] finish_fill %s: water %.2f->%.2f liq=%.2f amount=%.2f"
			% [
				str(_snapped_pitcher.name),
				water_before,
				_snapped_pitcher.water,
				_snapped_pitcher.get_liquid_volume(),
				_fill_amount,
			]
		)
		_snapped_pitcher.update_label()
		_snapped_pitcher.end_press_eraser_animation()
		_snapped_pitcher.update_liquid_color()
		EventBus.pitcher_ingredient_added.emit("water", _fill_amount)
		OnboardingManager.report(
			OnboardingManager.stand_for_node(self),
			"pitcher_water_filled",
			{ "type": "water", "snapshot": _snapped_pitcher.get_recipe_snapshot() },
		)
		OnboardingManager.report(
			OnboardingManager.stand_for_node(self),
			"pitcher_prepared",
			{ "snapshot": _snapped_pitcher.get_recipe_snapshot() },
		)
		if _snapped_pitcher.fruit_count > 0.0 and _snapped_pitcher.water > 0.0 \
				and _snapped_pitcher.state == Pitcher.PitcherState.PREPPING:
			_snapped_pitcher.state = Pitcher.PitcherState.COMPLETE
			EventBus.pitcher_state_changed.emit(int(_snapped_pitcher.state))
		# Sync the pitcher's updated water/state to all clients so they
		# see the fill result. Without this, only the host's pitcher has
		# the updated water amount.
		WorldSync.sync_properties(
			_snapped_pitcher,
			{
				"fruit_type": _snapped_pitcher.fruit_type,
				"fruit_count": _snapped_pitcher.fruit_count,
				"water": _snapped_pitcher.water,
				"sugar": _snapped_pitcher.sugar,
				"ice": _snapped_pitcher.ice,
				"cups_poured": _snapped_pitcher.cups_poured,
				"state": _snapped_pitcher.state,
				"locked_by_dispenser": _snapped_pitcher.locked_by_dispenser,
			},
		)
		# Unsuppress eraser updates on all peers — _play_fill_visual set
		# _suppress_eraser_updates via start_press_eraser_animation on every
		# peer, but only the host cleared it, leaving client fill visuals
		# permanently frozen at whatever level the eraser last animated to.
		WorldSync.sync_call(_snapped_pitcher, "end_press_eraser_animation")
		WorldSync.sync_call(_snapped_pitcher, "sync_fill_display")
		WorldSync.sync_call(_snapped_pitcher, "update_label")
	# Return tap to closed on every peer, and stop their local fill state.
	_close_tap()
	WorldSync.sync_call(self, "_remote_fill_finished")
	WorldSync.sync_property(self, "water_fillings", water_fillings)
	WorldSync.sync_call(self, "_update_water_visual")


## Client mirror of the host finishing a fill (the client's own _process may
## not have reached t >= 1 yet, e.g. a slower fill-rate view).
func _remote_fill_finished() -> void:
	if WorldSync.is_host():
		return
	_is_filling = false
	_fill_progress = 0.0
	_close_tap()


@rpc("any_peer", "call_local", "reliable")
func _rpc_request_refill(to_add: int) -> void:
	if not is_multiplayer_authority():
		return
	apply_refill(to_add)


@rpc("any_peer", "call_local", "reliable")
func _rpc_request_start_fill(water_amount: float) -> void:
	if not is_multiplayer_authority():
		return
	start_fill(water_amount)


@rpc("any_peer", "call_local", "reliable")
func _rpc_request_finish_fill() -> void:
	if not is_multiplayer_authority():
		return
	apply_finish_fill()


@rpc("any_peer", "call_local", "reliable")
func _rpc_request_take_pitcher() -> void:
	if not is_multiplayer_authority():
		return
	# Host doesn't take the pitcher for the client — just clears the snap
	# reference so the host knows it's gone. The client picks it up locally.
	if _snapped_pitcher != null:
		if is_instance_valid(_snapped_pitcher):
			_snapped_pitcher.locked_by_dispenser = false
		_snapped_pitcher = null
		_is_filling = false
		_fill_progress = 0.0
		reset_tap()


func _process(delta: float) -> void:
	_update_snap()
	if _juice_particles != null and _juice_particles.emitting != _is_filling:
		if _is_filling:
			_setup_juice_stream()
		_juice_particles.emitting = _is_filling
	if _snapped_pitcher == null and _pending_snap_pitcher_net_id != -1:
		var pitcher := WorldSync.find_node_by_net_id(_pending_snap_pitcher_net_id)
		if pitcher is Pitcher:
			_snapped_pitcher = pitcher as Pitcher
			_snapped_pitcher.global_position = _snap_point.global_position
	if _is_filling and _snapped_pitcher != null and is_instance_valid(_snapped_pitcher):
		# Water Dispenser branch speeds up filling for the stand that
		# owns this appliance.
		var fill_rate := 1.0 + UpgradeManager.get_effect_total_for_stand(
			"water_dispenser",
			stand_owner,
		)
		_fill_progress += delta * fill_rate
		var t := _fill_progress / fill_time_per_pitcher
		if t >= 1.0:
			_finish_fill()
		else:
			# Smoothly decrease dispenser water visual as pitcher fills
			var display_fillings := float(water_fillings) - t
			_update_water_visual(display_fillings)


func _update_snap() -> void:
	if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher):
		if not _snapped_pitcher.global_position.is_equal_approx(_snap_point.global_position):
			_snapped_pitcher.locked_by_dispenser = false
			_snapped_pitcher = null
			if _is_filling:
				_is_filling = false
				_fill_progress = 0.0
				reset_tap()
			return
		return
	if _snapped_pitcher != null:
		if is_instance_valid(_snapped_pitcher):
			_snapped_pitcher.locked_by_dispenser = false
		_snapped_pitcher = null
		if _is_filling:
			_is_filling = false
			_fill_progress = 0.0
			reset_tap()


func _update_water_visual(display_fillings: float = -1.0) -> void:
	if _water_mesh == null:
		return
	if display_fillings >= 0.0 and abs(display_fillings - _last_display_fillings) < 0.05:
		return
	_last_display_fillings = display_fillings
	var t: float
	if display_fillings >= 0.0:
		t = display_fillings / float(max_fillings)
	else:
		t = float(water_fillings) / float(max_fillings)
	_set_water_level(t)


## Solve droplet lifetime so particles die at ParticleEndMarker's height.
## JuiceParticles runs in world space (local_coords=false), so the fall
## distance is measured between the markers' global positions. If the
## marker is absent the scene's default lifetime is used. Solved at max
## emission speed so the fastest drops still die at the marker.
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


## Detaches the snapped pitcher server-side without unlocking it — used
## when a client takes the pitcher itself (the local pickup owns the
## unlock). Also cancels a pending snap and any in-progress fill.
func clear_snap() -> void:
	_snapped_pitcher = null
	_pending_snap_pitcher_net_id = -1
	_is_filling = false
	_fill_progress = 0.0
	reset_tap()


func reset_tap() -> void:
	if _tap_tween and _tap_tween.is_valid():
		_tap_tween.kill()
	if _tap_mesh:
		_tap_mesh.rotation_degrees.y = TAP_Y_CLOSED


@warning_ignore("unused_parameter")
func interact(player: Node) -> void:
	var p := player as Player
	if p == null:
		return
	# Only the stand that owns this dispenser can interact with it.
	if not can_player_use(player):
		return

	# Refill dispenser from water supply box
	if p.held_item == HeldItem.SUPPLY_BOX:
		var itype: String = p.held_item_data.get("ingredient_type", "")
		if itype == "water":
			# A box can only be deposited into a dispenser on the same stand.
			var box_owner: String = p.held_item_data.get("box_stand_owner", "")
			if box_owner != "" and stand_owner != "" and box_owner != stand_owner:
				EventBus.interaction_hint_changed.emit(
					"Can only refill your own stand's dispenser!"
				)
				return
			if water_fillings >= max_fillings:
				EventBus.interaction_hint_changed.emit("Dispenser is full!")
				return
			# Units already promised to in-flight client requests don't count.
			var qty: float = WorldSync.get_depositable_amount(p)
			if qty <= 0.0:
				return
			var space: int = max_fillings - water_fillings
			if space <= 0:
				return
			var start_pos := _get_hand_pos(player)
			var to_add: int = 1
			var prev_display := _water_display
			var expected_fillings := mini(water_fillings + to_add, max_fillings)
			# Route through host for authoritative state; the held box is
			# settled when the host confirms how much actually landed.
			if WorldSync.is_host():
				apply_refill(to_add)
				on_deposit_confirmed(float(to_add), p)
			else:
				WorldSync.reserve_deposit(p, float(to_add))
				WorldSync.request_container_action(self, "refill", [to_add])
			_animate_water_drop(start_pos, to_add, prev_display, expected_fillings)
			return

	# Place pitcher on dispenser — handled by player script ghost placement
	if p.held_item == HeldItem.CONTAINER:
		return

	# Empty hands interactions
	if p.held_item == HeldItem.NONE:
		# Start filling if pitcher snapped, has space, and we have water
		if (
			_snapped_pitcher != null and is_instance_valid(_snapped_pitcher)
			and not _is_filling and not _snapped_pitcher.locked_by_dispenser
		):
			# Once cups have been poured the recipe is locked — no more
			# water until the pitcher is emptied.
			var locked := _snapped_pitcher.cups_poured > 0 \
					or _snapped_pitcher.state == Pitcher.PitcherState.SERVING
			var space := Balancing.PITCHER_MAX_LIQUID - _snapped_pitcher.get_liquid_volume()
			if space > 0.0 and not locked:
				if water_fillings <= 0:
					EventBus.interaction_hint_changed.emit(
						"Dispenser empty! Buy water boxes from the shop.",
					)
					return
				if not WorldSync.is_host():
					# Lock locally during RTT so no local yank happens before
					# the host starts the pour; auto-unlock if the host rejects
					# or the RPC drops without starting _is_filling.
					var locked_pitcher: Pitcher = _snapped_pitcher
					locked_pitcher.locked_by_dispenser = true
					var self_ref: WeakRef = weakref(self)
					var pitcher_ref: WeakRef = weakref(locked_pitcher)
					get_tree().create_timer(2.0).timeout.connect(
						func():
							var me := self_ref.get_ref() as WaterDispenser
							var pit := pitcher_ref.get_ref() as Pitcher
							if me != null and pit != null and not me._is_filling:
								pit.locked_by_dispenser = false,
					)
					WorldSync.request_container_action(self, "start_fill", [space])
				else:
					start_fill(space)
				return

		# No pitcher snapped — nothing to fill or take.
		if _snapped_pitcher == null or not is_instance_valid(_snapped_pitcher):
			return
		# Pitcher full or otherwise take it
		if _is_filling or _snapped_pitcher.locked_by_dispenser:
			EventBus.interaction_hint_changed.emit("Wait for the pitcher to finish filling")
			return
		var pitcher := _snapped_pitcher
		pitcher.locked_by_dispenser = false
		_snapped_pitcher = null
		_pending_snap_pitcher_net_id = -1
		WorldSync.sync_property(self, "_pending_snap_pitcher_net_id", -1)
		if not WorldSync.is_host():
			WorldSync.request_container_action(self, "take_pitcher", [])
		p.pickup_container(pitcher, "pitcher")
		return
		# The dispenser itself is a fixed appliance — it can't be picked up
		# or moved, only pitchers snapped to it can be taken.


@warning_ignore("unused_parameter")
func interact_secondary(player: Node) -> void:
	var p := player as Player
	if p == null or not can_player_use(player):
		return
	if p.held_item != HeldItem.NONE:
		return
	# Take pitcher from dispenser
	if (
		_snapped_pitcher != null and is_instance_valid(_snapped_pitcher)
		and not _is_filling and not _snapped_pitcher.locked_by_dispenser
	):
		var pitcher := _snapped_pitcher
		pitcher.locked_by_dispenser = false
		_snapped_pitcher = null
		_pending_snap_pitcher_net_id = -1
		WorldSync.sync_property(self, "_pending_snap_pitcher_net_id", -1)
		if not WorldSync.is_host():
			WorldSync.request_container_action(self, "take_pitcher", [])
		p.pickup_container(pitcher, "pitcher")
		return
	# The dispenser itself is fixed in place — no pickup on RMB either.


@warning_ignore("unused_parameter")
func get_hint(player: Node) -> String:
	var p := player as Player
	if p == null:
		return "Water Dispenser"

	if p.held_item == HeldItem.SUPPLY_BOX:
		if p.held_item_data.get("is_trash", false):
			return ""
		var itype: String = p.held_item_data.get("ingredient_type", "")
		if itype == "water":
			if water_fillings >= max_fillings:
				return "Water Dispenser | full!"
			return tr("Water Dispenser | LMB: refill (%d/%d)") % [water_fillings, max_fillings]
		return "Water Dispenser | only water boxes refill"

	if p.held_item == HeldItem.CONTAINER:
		var ctype: String = p.held_item_data.get("container_type", "")
		if ctype == "pitcher":
			if _snapped_pitcher != null:
				return "Water Dispenser | already has a pitcher"
			var recipe: Dictionary = p.held_item_data.get("saved_recipe", { })
			var liquid: float = recipe.get("fruit_count", recipe.get("lemons", 0.0)) \
					+ recipe.get("water", 0.0)
			if liquid >= Balancing.PITCHER_MAX_LIQUID:
				return "Water Dispenser | pitcher is full"
			return "Water Dispenser | LMB: place pitcher"
		return "Water Dispenser | only pitchers can snap here"

	if _is_filling:
		return "Water Dispenser | filling pitcher..."

	if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher):
		var space := Balancing.PITCHER_MAX_LIQUID - _snapped_pitcher.get_liquid_volume()
		if space > 0.0:
			if water_fillings > 0:
				return "Water Dispenser | LMB: fill pitcher"
			return "Water Dispenser | RMB: take pitcher (empty)"
		return "Water Dispenser | LMB: take pitcher"

	return "Water Dispenser | fixed in place"


@warning_ignore("unused_parameter")
func is_available_for_brewing() -> bool:
	return water_fillings > 0 and not _is_filling and not is_instance_valid(_snapped_pitcher)


func snap_pitcher(pitcher: Pitcher, onboarding_stand: StandUnit = null) -> void:
	_snapped_pitcher = pitcher
	_pending_snap_pitcher_net_id = WorldSync.get_net_id(pitcher)
	WorldSync.sync_property(self, "_pending_snap_pitcher_net_id", _pending_snap_pitcher_net_id)
	var report_stand := (
		onboarding_stand if onboarding_stand != null else OnboardingManager.stand_for_node(self)
	)
	OnboardingManager.report(report_stand, "pitcher_placed", { "type": "water_dispenser" })
	if _snap_point != null:
		_snapped_pitcher.global_position = _snap_point.global_position


@warning_ignore("unused_parameter")
func can_snap_pitcher(pitcher: Pitcher) -> bool:
	if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher):
		return false
	if pitcher.cups_poured > 0 or pitcher.state == Pitcher.PitcherState.SERVING:
		return false
	var liquid := pitcher.get_liquid_volume()
	if liquid >= Balancing.PITCHER_MAX_LIQUID:
		return false
	return true


@warning_ignore("unused_parameter")
func can_snap_pitcher_from_recipe(recipe: Dictionary) -> bool:
	if _snapped_pitcher != null and is_instance_valid(_snapped_pitcher):
		return false
	if int(recipe.get("cups_poured", 0)) > 0:
		return false
	var liquid: float = recipe.get("fruit_count", recipe.get("lemons", 0.0)) + recipe.get(
		"water",
		0.0,
	)
	if liquid >= Balancing.PITCHER_MAX_LIQUID:
		return false
	return true


func get_snap_global_position() -> Vector3:
	if _snap_point == null:
		return global_position
	return _snap_point.global_position


## Client → host: request to snap a held pitcher to this dispenser. The
## host spawns the pitcher at the snap point, applies the recipe state,
## snaps it, and syncs to all clients. This is the authoritative path —
## clients never snap locally because WorldSync.request_spawn() returns
## null on clients.
@warning_ignore("unused_parameter")
func apply_pitcher_snap_request(recipe: Dictionary, stand_owner: String) -> bool:
	if not is_multiplayer_authority():
		return false
	if not can_snap_pitcher_from_recipe(recipe):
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
	# Snap the pitcher to the dispenser.
	snap_pitcher(pitcher, OnboardingManager.find_stand(stand_owner))
	return true


@warning_ignore("unused_parameter")
func start_fill(water_amount: float) -> void:
	if _snapped_pitcher == null or not is_instance_valid(_snapped_pitcher):
		return
	if _is_filling:
		return
	var pitcher_locked := (
		_snapped_pitcher.cups_poured > 0
		or _snapped_pitcher.state == Pitcher.PitcherState.SERVING
	)
	if water_fillings <= 0 or pitcher_locked:
		_snapped_pitcher.locked_by_dispenser = false
		WorldSync.sync_property(_snapped_pitcher, "locked_by_dispenser", false)
		return
	# Recompute the fill amount from the authoritative pitcher state.
	# A client's `space` arg is based on its own (possibly stale) liquid
	# view — trusting it can overfill the pitcher past PITCHER_MAX_LIQUID,
	# which clamps the fill visual at full and yields far too many cups.
	var requested := water_amount
	water_amount = Balancing.PITCHER_MAX_LIQUID - _snapped_pitcher.get_liquid_volume()
	if water_amount <= 0.0:
		_snapped_pitcher.locked_by_dispenser = false
		WorldSync.sync_property(_snapped_pitcher, "locked_by_dispenser", false)
		return
	GameLog.log(
		"[Dispenser] start_fill %s: liq=%.2f water=%.2f requested=%.2f actual=%.2f"
		% [
			str(_snapped_pitcher.name),
			_snapped_pitcher.get_liquid_volume(),
			_snapped_pitcher.water,
			requested,
			water_amount,
		]
	)
	_is_filling = true
	_fill_progress = 0.0
	_fill_amount = water_amount
	if _snapped_pitcher != null:
		_snapped_pitcher.locked_by_dispenser = true
		WorldSync.sync_property(_snapped_pitcher, "locked_by_dispenser", true)
	_play_fill_visual(water_amount)
	WorldSync.sync_call(self, "_play_fill_visual", [water_amount])


@warning_ignore("unused_parameter")
func _play_fill_visual(water_amount: float) -> void:
	if _snapped_pitcher == null and _pending_snap_pitcher_net_id != -1:
		_snapped_pitcher = WorldSync.find_node_by_net_id(_pending_snap_pitcher_net_id) as Pitcher
	if _snapped_pitcher == null or not is_instance_valid(_snapped_pitcher):
		return
	# Lock the pitcher on every peer so no one can yank it out mid-pour.
	_snapped_pitcher.locked_by_dispenser = true
	_is_filling = true
	AudioManager.play_sfx("water_pour_in_pitcher", global_position, fill_time_per_pitcher)
	# Animate tap to open
	if _tap_mesh:
		if _tap_tween and _tap_tween.is_valid():
			_tap_tween.kill()
		_tap_tween = create_tween()
		_tap_tween.tween_property(_tap_mesh, "rotation_degrees:y", TAP_Y_OPEN, 0.3)
	# Animate pitcher eraser from current to full
	var current_vol := _snapped_pitcher.get_liquid_volume()
	var target_vol := current_vol + water_amount
	_snapped_pitcher.start_press_eraser_animation(target_vol, fill_time_per_pitcher)
	_snapped_pitcher.tween_color_for_water_addition(water_amount, fill_time_per_pitcher)
	# Water visual will animate smoothly in _process from current level down by 1


func _finish_fill() -> void:
	# Route through host for authoritative state.
	if not WorldSync.is_host():
		WorldSync.request_container_action(self, "finish_fill", [])
		# Still update local visual state for the client. The pitcher stays
		# locked until the host's apply_finish_fill syncs the added water
		# and locked_by_dispenser=false — unlocking here let a client take
		# the pitcher before the host had filled it.
		_is_filling = false
		_fill_progress = 0.0
		_close_tap()
		return
	apply_finish_fill()


## Animate the tap handle back to closed (every peer — clients never ran
## the host's apply_finish_fill tween, leaving their handle stuck open).
func _close_tap() -> void:
	if _tap_mesh == null:
		return
	if _tap_tween and _tap_tween.is_valid():
		_tap_tween.kill()
	_tap_tween = create_tween()
	_tap_tween.tween_property(_tap_mesh, "rotation_degrees:y", TAP_Y_CLOSED, 0.3)


func _animate_water_drop(
	start_pos: Vector3,
	to_add: int,
	start_display: float = -1.0,
	expected_fillings: int = -1,
) -> void:
	# Cosmetic only — water_fillings is updated authoritatively by apply_refill().
	var drop_mesh := _make_water_drop_mesh()
	add_child(drop_mesh)
	var target_local := Vector3.ZERO
	if _water_mesh:
		target_local = to_local(_water_mesh.global_position)
	var tween := _animate_throw_arc(drop_mesh, start_pos, target_local)
	var self_ref: WeakRef = weakref(self)
	if tween:
		if start_display >= 0.0:
			_set_water_level(start_display)
		tween.finished.connect(
			func():
				if is_instance_valid(drop_mesh):
					drop_mesh.queue_free()
				var me := self_ref.get_ref() as WaterDispenser
				if me == null:
					return
				var display_count: int = (
					me.water_fillings if WorldSync.is_host()
					else (expected_fillings if expected_fillings >= 0 else me.water_fillings)
				)
				display_count = clampi(display_count, 0, me.max_fillings)
				var from_t: float = start_display if start_display >= 0.0 else me._water_display
				var end_t: float = clampf(float(display_count) / float(me.max_fillings), 0.0, 1.0)
				me._set_water_level(from_t)
				if me._water_mesh != null:
					var wt := me.create_tween()
					wt \
							.tween_method(me._apply_water_display, from_t, end_t, 0.35) \
							.set_ease(Tween.EASE_OUT) \
							.set_trans(Tween.TRANS_CUBIC)
				EventBus.supply_box_deposited.emit("water", float(to_add))
				EventBus.interaction_hint_changed.emit(
					tr("Dispenser: %d/%d") % [display_count, me.max_fillings],
				),
		)
	else:
		drop_mesh.queue_free()
		_update_water_visual()
		EventBus.supply_box_deposited.emit("water", float(to_add))


func _make_water_drop_mesh() -> Node3D:
	var m := MeshInstance3D.new()
	var sphere := SphereMesh.new()
	sphere.radius = 0.15
	sphere.height = 0.3
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.4, 0.7, 1.0)
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_color.a = 0.8
	sphere.material = mat
	m.mesh = sphere
	return m
