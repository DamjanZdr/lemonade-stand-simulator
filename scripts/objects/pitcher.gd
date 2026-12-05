class_name Pitcher
extends Interactable
## Three-state pitcher: PREPPING → COMPLETE → SERVING → PREPPING
##
## PREPPING: sits on prep table; player scoops ingredients in from bins.
## COMPLETE: has lemon+water ready; can still add sugar/ice until first cup poured.
## SERVING:  placed anywhere; player with empty cup clicks to fill a cup.

enum PitcherState {
	PREPPING,
	COMPLETE,
	SERVING,
}

var state: PitcherState = PitcherState.PREPPING
var fruit_type: String = "" ## e.g., "lemon"; empty when no fruit added yet.
var fruit_count: float = 0.0 ## How many fruits worth of juice in the pitcher.
var water: float = 0.0
var sugar: float = 0.0
var ice: float = 0.0

## True for first-person hand copies — set by PlayerPlacement BEFORE the
## node enters the tree. Held copies must not register as world pitchers:
## _ready() would re-add them to the "pitcher"/"container" groups where
## water-tap scans, debug empties, save sweeps, and WorldSync name
## fallbacks can find them and stomp or despawn the wrong node.
var is_held_copy := false
var cups_poured: int = 0 # Once > 0, can no longer add sugar/ice
## Recipe frozen at the first pour — every cup from this batch carries it.
## Without this, later cups get the proportionally-drained totals, which the
## evaluator reads as a different (weaker) recipe than the one the player made.
var serving_recipe: Dictionary = { }

# Set by world at startup so pitcher knows where to return after being thrown out.
var prep_position: Vector3 = Vector3.ZERO
var _prep_scale: Vector3 = Vector3.ONE

@onready var _body_mesh: Node3D = $pitcher
@onready var physics: StaticBody3D = $Physics
@onready var _lemonade_node: Node3D = $lemonade
@onready var _glass_mesh: MeshInstance3D = $pitcher/Cylinder_001
@onready var _lemonade_mesh: MeshInstance3D = $LemonadeFill/LemonadeMesh

var _eraser_tween: Tween = null
var _press_eraser_tween: Tween = null
var _suppress_eraser_updates: bool = false
var _last_liquid_color: Color = Color(0.0, 0.0, 0.0, -1.0)
var _liquid_mat: ShaderMaterial = null
var _lemonade_cap: MeshInstance3D = null
var _liquid_profile: PackedVector2Array
var _liquid_bottom: float = 0.0
var _liquid_top: float = 1.0
var _fill_display: float = 0.0
var _last_fill_target: float = -1000.0

var _fill_request_pending: bool = false
var _fill_request_msec: int = 0
var _fill_request_token: int = 0

## DIAG: last-seen volume on held copies — any drain that isn't a local
## pour/empty gets logged so the next test log identifies the writer.
var _held_watch_vol: float = -1.0


func _process(_delta: float) -> void:
	if not is_held_copy:
		return
	var v := get_liquid_volume()
	if _held_watch_vol >= 0.0 and v < _held_watch_vol - 0.001:
		GameLog.log(
			"[DIAG] held pitcher drained %.2f->%.2f state=%s cups=%d"
			% [_held_watch_vol, v, str(state), cups_poured]
		)
	_held_watch_vol = v


## Set by WaterDispenser while this pitcher is snapped and being filled,
## so the player can't pick it up mid-pour on any peer.
var locked_by_dispenser: bool = false

## Liquid display: the mesh is a shaped profile (belly/neck/rim), so the
## fill is a flat clip via the liquid_clip shader + a cap disc at the clip
## height — the CSG-eraser look without CSG rebuilds. scale.y would squash
## the profile and bulge through the glass.
const MAX_FILL_VOLUME: float = 10.0

@export_group("Liquid Colors")
@export var water_color: Color = Color(1.0, 1.0, 1.0, 1.0)
@export var lemon_color: Color = Color(1.0, 0.9, 0.3, 1.0)
@export var raspberry_color: Color = Color(0.85, 0.15, 0.35, 1.0)
@export var strawberry_color: Color = Color(1.0, 0.2, 0.4, 1.0)
@export var blueberry_color: Color = Color(0.3, 0.1, 0.6, 1.0)
@export var peach_color: Color = Color(1.0, 0.7, 0.5, 1.0)
@export var watermelon_color: Color = Color(0.9, 0.1, 0.2, 1.0)

# _liquid_material is NOT cached to avoid hot-reload / CSG rebuild resets


func _ready() -> void:
	if not is_held_copy:
		add_to_group("pitcher")
		add_to_group("container")
		var pickupable := Pickupable.setup_for_container(self, "pitcher")
		# Wrap the default container pickup check so a pitcher that is locked
		# to a water dispenser cannot be pulled out mid-fill by clicking the
		# pitcher itself (which would bypass the dispenser's own lock check).
		var base_can_pickup := pickupable.can_pickup_callback
		pickupable.can_pickup_callback = func(player: Node) -> bool:
			if locked_by_dispenser:
				EventBus.interaction_hint_changed.emit("Wait for the pitcher to finish filling")
				return false
			if is_locked_by_press():
				EventBus.interaction_hint_changed.emit("Wait for the press to finish")
				return false
			return base_can_pickup.call(player) as bool
		EventBus.debug_empty_pitcher.connect(_on_debug_empty_pitcher)
	prep_position = global_position
	_prep_scale = scale
	# Hide the original GLB lemonade cylinders (the CSG fill is used instead).
	for n in ["Cylinder_002", "Cylinder_003"]:
		var orig := _lemonade_node.get_node_or_null(n) as MeshInstance3D
		if orig:
			orig.visible = false
	_fix_glass_transparency()
	_init_liquid_display()
	_update_eraser_position()
	update_label()
	update_liquid_color()


# Glass uses TRANSPARENCY_ALPHA_DEPTH_PRE_PASS which writes depth before the opaque
# lemonade renders, making it invisible. Switch to plain ALPHA so depth pre-pass is skipped.
func _fix_glass_transparency() -> void:
	if _glass_mesh == null or _glass_mesh.mesh == null:
		return
	var mat := _glass_mesh.mesh.surface_get_material(0)
	if mat is StandardMaterial3D:
		var dup := mat.duplicate() as StandardMaterial3D
		dup.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		_glass_mesh.material_override = dup

# --- Queries ---


func get_liquid_volume() -> float:
	return fruit_count + water


func is_fully_empty() -> bool:
	return fruit_count == 0.0 and water == 0.0 and sugar == 0.0 and ice == 0.0

# --- Mutation ---


## A fully-drained pitcher is fresh again — stale SERVING/cups_poured
## left by drain paths that skip _clear_and_return (e.g. direct
## pour_portion() calls) must not keep the recipe lock forever.
func _normalize_if_empty() -> void:
	if is_fully_empty() and (cups_poured > 0 or state == PitcherState.SERVING):
		cups_poured = 0
		serving_recipe = { }
		state = PitcherState.PREPPING


func add_ingredient(ingredient_type: String, amount: float) -> bool:
	_normalize_if_empty()
	# Can only add ingredients in PREPPING or COMPLETE state
	if state != PitcherState.PREPPING and state != PitcherState.COMPLETE:
		return false

	# Once the first cup is poured the recipe is locked — nothing may be
	# added (fruit, water, sugar, or ice) until the pitcher is emptied.
	if cups_poured > 0:
		return false

	# Determine if this ingredient is a fruit by looking for its IngredientData.
	var is_fruit := _is_ingredient_fruit(ingredient_type)

	match ingredient_type:
		_ when is_fruit:
			# Can only add fruit in PREPPING state (not COMPLETE)
			if state == PitcherState.COMPLETE:
				return false
			if get_liquid_volume() + amount > Balancing.PITCHER_MAX_LIQUID:
				return false
			# Reject mixed fruits in the same pitcher.
			if fruit_type != "" and fruit_type != ingredient_type:
				EventBus.interaction_hint_changed.emit(
					tr("Cannot mix %s with %s!")
					% [tr(ingredient_type.capitalize()), tr(fruit_type.capitalize())],
				)
				return false
			if fruit_type == "":
				fruit_type = ingredient_type
			fruit_count += amount
			update_liquid_color()
			# Check if we should transition to COMPLETE (has both fruit and water)
			if fruit_count > 0.0 and water > 0.0:
				state = PitcherState.COMPLETE
				EventBus.pitcher_state_changed.emit(int(state))
		"water":
			# Can only add water in PREPPING state (not COMPLETE)
			if state == PitcherState.COMPLETE:
				return false
			if get_liquid_volume() + amount > Balancing.PITCHER_MAX_LIQUID:
				return false
			water += amount
			update_liquid_color()
			# Check if we should transition to COMPLETE
			if fruit_count > 0.0 and water > 0.0:
				state = PitcherState.COMPLETE
				EventBus.pitcher_state_changed.emit(int(state))
		"sugar", "ice":
			if is_fully_empty():
				return false
			if ingredient_type == "sugar":
				sugar += amount
			else:
				ice += amount
		_:
			return false
	update_label()
	EventBus.pitcher_ingredient_added.emit(ingredient_type, amount)
	OnboardingManager.report(
		OnboardingManager.stand_for_node(self),
		"pitcher_ingredient",
		{ "type": ingredient_type, "amount": amount },
	)
	_sync_state_to_peers()
	return true


func get_recipe_snapshot() -> Dictionary:
	var color := _get_current_liquid_color()
	return {
		"fruit_type": fruit_type,
		"fruit_count": fruit_count,
		"water": water,
		"sugar": sugar,
		"ice": ice,
		"color": color,
		"_initial_volume": get_liquid_volume(),
	}


## Sync this pitcher's state to all peers via WorldSync. Only the host
## sends; clients receive and update their local copy + refresh display.
func _sync_state_to_peers() -> void:
	WorldSync.sync_properties(
		self,
		{
			"fruit_type": fruit_type,
			"fruit_count": fruit_count,
			"water": water,
			"sugar": sugar,
			"ice": ice,
			"cups_poured": cups_poured,
			"state": state,
			"serving_recipe": serving_recipe,
		},
	)
	WorldSync.sync_call(self, "update_label")


func pour_portion() -> Dictionary:
	var liquid := get_liquid_volume()
	if liquid <= 0.0:
		return { }
	var snap := get_recipe_snapshot()
	# Freeze the recipe on the first pour; every later cup serves the same
	# recipe while the pitcher's remaining volume drains toward empty.
	if serving_recipe.is_empty():
		serving_recipe = snap.duplicate(true)
	else:
		snap = serving_recipe.duplicate(true)
	Analytics.record_pour(OnboardingManager.stand_for_node(self), serving_recipe, cups_poured > 0)
	snap = serving_recipe.duplicate(true)
	# Each cup removes a fixed portion of the FIRST pour's volume, so a
	# full pitcher (PITCHER_MAX_LIQUID) always yields exactly
	# PITCHER_MAX_LIQUID / PORTION_SIZE cups. Using the remaining volume
	# here was incorrect: it made the pitcher drain exponentially and
	# never visibly empty within its real capacity.
	var initial_volume: float = float(serving_recipe.get("_initial_volume", liquid))
	var portion_ratio := minf(Balancing.PORTION_SIZE / initial_volume, 1.0)
	fruit_count -= float(serving_recipe.get("fruit_count", fruit_count)) * portion_ratio
	water -= float(serving_recipe.get("water", water)) * portion_ratio
	sugar -= float(serving_recipe.get("sugar", sugar)) * portion_ratio
	ice -= float(serving_recipe.get("ice", ice)) * portion_ratio
	cups_poured += 1 # Track that a cup was poured
	GameLog.log(
		(
			"[Pitcher] pour %s: liq %.2f->%.2f cups=%d init_vol=%.2f "
			+ "fruit=%.2f water=%.2f sugar=%.2f ice=%.2f host=%s"
		)
		% [
			str(name),
			liquid,
			get_liquid_volume(),
			cups_poured,
			initial_volume,
			fruit_count,
			water,
			sugar,
			ice,
			str(WorldSync.is_host()),
		]
	)
	# Pouring a cup means the pitcher is now actively serving, wherever it is.
	# Without this, a pitcher poured from while still in the COMPLETE state
	# (i.e. placed but never explicitly marked SERVING) would be treated as
	# "not serving" once drained, causing _clear_and_return() to incorrectly
	# snap it back to its original prep-table position.
	if state != PitcherState.SERVING:
		state = PitcherState.SERVING
		EventBus.pitcher_state_changed.emit(int(state))
	# Flush floating-point dust
	if get_liquid_volume() < 0.05:
		fruit_type = ""
		fruit_count = 0.0
		water = 0.0
		sugar = 0.0
		ice = 0.0
	update_label()
	update_liquid_color()
	AudioManager.play_sfx("fill_up_cup", global_position)
	_sync_state_to_peers()
	WorldSync.sync_call(self, "play_fill_effects")
	return snap


func _clear_and_return() -> void:
	# Save current state before clearing
	var was_serving := (state == PitcherState.SERVING)
	GameLog.log(
		"[Pitcher] cleared %s after %d cups (liq %.2f)"
		% [str(name), cups_poured, get_liquid_volume()]
	)
	fruit_type = ""
	fruit_count = 0.0
	water = 0.0
	sugar = 0.0
	ice = 0.0
	cups_poured = 0
	serving_recipe = { }
	state = PitcherState.PREPPING
	# Only move back to prep position if not in SERVING state (i.e., at prep table)
	if not was_serving:
		global_position = prep_position
	set_pitcher_visible(true)
	update_label()
	EventBus.pitcher_cleared.emit()
	EventBus.pitcher_state_changed.emit(int(state))
	_sync_state_to_peers()


func set_pitcher_visible(v: bool) -> void:
	if not is_inside_tree():
		return
	_body_mesh.visible = v
	_lemonade_node.visible = v
	physics.collision_layer = 1 if v else 0


## If this instance is embedded inside a fixed appliance as a slot preview
## (e.g. the Squeeze-It pitcher slot), interactions route to that appliance
## instead of treating the preview as a real world container.
## Kept untyped: naming the Lemonader class here would create a script
## dependency cycle (Lemonader already references Pitcher).
func _appliance_host() -> Node:
	if not has_meta("lemonader_host"):
		return null
	var host: Variant = get_meta("lemonader_host")
	if host is Node and is_instance_valid(host):
		return host
	return null


## True while a Press is actively squeezing into this pitcher. Press._pressing
## is mirrored to every peer, so all peers agree on the lock.
func is_locked_by_press() -> bool:
	if not is_inside_tree():
		return false
	for node in get_tree().get_nodes_in_group("press"):
		var press := node as Press
		if press != null and press.is_pressing_into(self):
			return true
	return false


## True while a dispenser fill or a press run owns this pitcher.
func is_locked() -> bool:
	return locked_by_dispenser or is_locked_by_press()


func can_player_use(player: Node) -> bool:
	var host := _appliance_host()
	if host != null:
		return host.can_player_use(player)
	return super.can_player_use(player)

# --- Interaction ---


func interact(player: Node) -> void:
	_normalize_if_empty()
	var p := player as Player
	if p == null:
		return
	var host := _appliance_host()
	if host != null:
		# Clicking the slot pitcher takes it out with an empty hand; with
		# something held, behave like clicking the machine itself.
		if p.held_item == HeldItem.NONE:
			host.call("request_action", p, "take")
		else:
			host.interact(p)
		return
	# Only the stand that owns this pitcher can interact with it.
	if not can_player_use(player):
		return

	match state:
		PitcherState.PREPPING, PitcherState.COMPLETE:
			# Deposit scoop from hand (sugar/ice only in COMPLETE state)
			if p.held_item == HeldItem.SUPPLY_BOX \
					and p.held_item_data.get("source") == "bin_scoop":
				var itype: String = p.held_item_data.get("ingredient_type", "")
				var amount: float = p.held_item_data.get("amount", 0.0)
				if _is_ingredient_fruit(itype):
					EventBus.interaction_hint_changed.emit(
						tr("%s must be pressed first!") % tr(itype.capitalize())
					)
					return
				if _can_add_ingredient(itype, amount):
					var start_pos := _get_hand_pos(player)
					# Commit immediately — the drop animation is purely
					# visual. Deferring add_ingredient() to the end of the
					# tween re-validated against a possibly-changed state
					# and could silently eat the scoop.
					if add_ingredient(itype, amount):
						p.inventory.clear_held()
						_animate_drop(itype, start_pos)
				else:
					EventBus.interaction_hint_changed.emit(
						tr("Cannot add %s! (State: %s, Cups poured: %d)")
						% [tr(itype), str(state), cups_poured],
					)
				return
			# Fill cup if pitcher has liquid and player holds empty cup.
			# The pitcher must be topped up to max volume first — pouring
			# from a half-prepped pitcher serves a broken recipe.
			if p.held_item == HeldItem.CUP_EMPTY and get_liquid_volume() > 0.0:
				request_fill_cup(p)
				return
			# Pick up: always use container system now
			if p.held_item == HeldItem.NONE:
				if is_locked():
					EventBus.interaction_hint_changed.emit("Wait for the pitcher to finish filling")
					return
				p.pickup_container(self, "pitcher")
		PitcherState.SERVING:
			if p.held_item == HeldItem.CUP_EMPTY:
				request_fill_cup(p)
				return
			# Pick up: a pitcher that's still serving (not full, cups already
			# poured from it) should still be pick-up-able with an empty hand,
			# same as a fresh one in PREPPING/COMPLETE.
			if p.held_item == HeldItem.NONE:
				if is_locked():
					EventBus.interaction_hint_changed.emit("Wait for the pitcher to finish filling")
					return
				p.pickup_container(self, "pitcher")


## Find the player node that belongs to a given peer ID.
func _find_player_by_peer(peer_id: int) -> Player:
	var players := get_tree().current_scene.get_node_or_null("Players")
	if players == null:
		return null
	return players.get_node_or_null(str(peer_id)) as Player


## Public request to fill a cup from this pitcher. In single-player or on the
## host, the fill happens immediately; clients send an RPC to the host and
## wait for the authoritative result.
func request_fill_cup(player: Player) -> void:
	GameLog.mark("fill_cup")
	# A fill request that never got a result (dropped RPC, e.g. the node
	# path differed on the host) must not wedge the pitcher forever —
	# allow a retry after a short timeout.
	if _fill_request_pending:
		if Time.get_ticks_msec() - _fill_request_msec < 3000:
			return
		_fill_request_pending = false
	if not can_player_use(player):
		return
	if player.held_item != HeldItem.CUP_EMPTY:
		return
	var vol := get_liquid_volume()
	match state:
		PitcherState.PREPPING, PitcherState.COMPLETE:
			if vol <= 0.0:
				EventBus.interaction_hint_changed.emit("Fill the pitcher with fruit/water first!")
				return
			if vol < Balancing.PITCHER_MAX_LIQUID - 0.01:
				EventBus.interaction_hint_changed.emit(
					tr("Fill the pitcher with fruit/water first! (%.1f/%.0f)")
					% [vol, Balancing.PITCHER_MAX_LIQUID]
				)
				return
		PitcherState.SERVING:
			if vol <= 0.0:
				EventBus.interaction_hint_changed.emit("Pitcher is empty")
				return
		_:
			return
	if not multiplayer.has_multiplayer_peer() or multiplayer.is_server():
		fill_cup_for_player(player)
	else:
		_fill_request_pending = true
		_fill_request_msec = Time.get_ticks_msec()
		_fill_request_token += 1
		var req_token := _fill_request_token
		# Optimistic: show the filled cup in hand now — the host's result
		# either reconciles the recipe or restores the empty cup.
		var predicted: Dictionary = (
			serving_recipe.duplicate(true)
			if not serving_recipe.is_empty()
			else get_recipe_snapshot()
		)
		var pred_color: Color = predicted.get("color", Color(0.0, 0.0, 0.0, -1.0))
		player.inventory.set_held(
			HeldItem.CUP_FILLED,
			{ "recipe": predicted, "fill_predicted": true },
			_make_filled_cup_mesh(pred_color),
		)
		get_tree().create_timer(3.0).timeout.connect(_expire_fill_prediction.bind(req_token))
		var peer_id := player.get_multiplayer_authority()
		var net_id := WorldSync.get_net_id(self)
		WorldSync.request_pitcher_fill_cup(peer_id, net_id)


## Host-only fill. Validates nothing; caller must have already checked state.
func fill_cup_for_player(player: Player) -> void:
	var recipe := pour_portion()
	if recipe.is_empty():
		GameLog.log(
			"[Pitcher] pour blocked %s: empty recipe (liq=%.2f, state=%s)"
			% [str(name), get_liquid_volume(), str(state)]
		)
		if multiplayer.has_multiplayer_peer() and not player.is_multiplayer_authority():
			WorldSync.deliver_pitcher_fill_result(
				player.get_multiplayer_authority(),
				WorldSync.get_net_id(self),
				{ },
			)
		return
	var cup_color: Color = recipe.get("color", Color(0.0, 0.0, 0.0, -1.0))
	player.inventory.set_held(
		HeldItem.CUP_FILLED,
		{ "recipe": recipe },
		_make_filled_cup_mesh(cup_color),
	)
	EventBus.pitcher_cup_filled.emit(recipe)
	var pour_stand := OnboardingManager.stand_for_node(self)
	OnboardingManager.report(
		pour_stand,
		"cup_filled",
		{ "type": "cup", "snapshot": recipe.duplicate(true), "cups_poured": cups_poured },
	)
	if pour_stand != null:
		pour_stand.note_first_cup_filled()
	if is_fully_empty():
		_clear_and_return()
	# If the player is not on this machine, tell their owning peer they now
	# hold a filled cup. Routed through WorldSync (an autoload with a stable
	# path on every peer) — a node-path RPC on this pitcher can silently
	# drop when the pitcher's parent differs between peers, e.g. a client
	# snapshot-restored copy sitting at the scene root while the host's
	# pitcher is snapped under a press.
	if multiplayer.has_multiplayer_peer() and not player.is_multiplayer_authority():
		WorldSync.deliver_pitcher_fill_result(
			player.get_multiplayer_authority(),
			WorldSync.get_net_id(self),
			recipe,
		)


## The host never answered a fill request (dropped RPC or silent
## rejection) — undo the predicted cup so the player isn't stuck with a
## phantom filled cup the host doesn't know about.
func _expire_fill_prediction(token: int = -1) -> void:
	if not _fill_request_pending or (token != -1 and token != _fill_request_token):
		return
	_fill_request_pending = false
	var local := WorldSync.get_local_player() as Player
	if local == null:
		return
	if local.held_item == HeldItem.CUP_FILLED \
			and local.held_item_data.get("fill_predicted", false):
		local.inventory.set_held(HeldItem.CUP_EMPTY, { }, Cup.make_hand_mesh(false))


## Called on the owning client when the host's fill result arrives.
func apply_fill_cup_result(recipe: Dictionary) -> void:
	_fill_request_pending = false
	var local := WorldSync.get_local_player() as Player
	if local == null:
		local = _find_player_by_peer(multiplayer.get_unique_id())
	if local == null:
		return
	var was_predicted: bool = (
		local.held_item == HeldItem.CUP_FILLED and local.held_item_data.get("fill_predicted", false)
	)
	if recipe.is_empty():
		# Host rejected the fill — restore the empty cup the prediction
		# replaced.
		if was_predicted:
			local.inventory.set_held(HeldItem.CUP_EMPTY, { }, Cup.make_hand_mesh(false))
		return
	if was_predicted:
		# Confirmation: swap in the authoritative recipe without
		# re-animating the hand mesh.
		local.inventory.held_item_data = { "recipe": recipe }
		local.held_item_data = local.inventory.held_item_data
		EventBus.held_item_changed.emit(int(local.held_item), local.held_item_data)
		return
	var cup_color: Color = recipe.get("color", Color(0.0, 0.0, 0.0, -1.0))
	local.inventory.set_held(
		HeldItem.CUP_FILLED,
		{ "recipe": recipe },
		_make_filled_cup_mesh(cup_color),
	)


func try_add_ingredient(ingredient_type: String, amount: float) -> bool:
	## Public entry for press machine / automated addition.
	## Returns true if the ingredient was committed.
	if not _can_add_ingredient(ingredient_type, amount):
		return false
	if not add_ingredient(ingredient_type, amount):
		return false
	_animate_drop(ingredient_type)
	return true


func get_contents_string() -> String:
	# Once the first cup is poured, the recipe freezes — the pitcher keeps
	# "the recipe it was made with" until emptied, while the live contents
	# (fruit_count/sugar/ice) drain toward empty. Display the frozen
	# serving_recipe so the tooltip doesn't count down per cup.
	var fc := fruit_count
	var sg := sugar
	var ic := ice
	var ft := fruit_type
	# A fully drained pitcher has no recipe — serving_recipe is only valid
	# while liquid remains (snapshot restore could otherwise show a stale
	# recipe on an empty pitcher until it's picked up). cups_poured must be
	# positive too: a stale serving_recipe left by an empty-path that
	# forgot to clear it must not shadow fresh contents.
	if cups_poured > 0 and not serving_recipe.is_empty() and not is_fully_empty():
		fc = float(serving_recipe.get("fruit_count", fc))
		sg = float(serving_recipe.get("sugar", sg))
		ic = float(serving_recipe.get("ice", ic))
		ft = str(serving_recipe.get("fruit_type", ft))
	var parts: Array[String] = []
	if fc > 0.0 and ft != "":
		parts.append("%d %s" % [roundi(fc), tr(ft)])
	if sg > 0.0:
		parts.append("%d %s" % [roundi(sg), tr("sugar")])
	if ic > 0.0:
		parts.append("%d %s" % [roundi(ic), tr("ice")])
	if parts.is_empty():
		if water > 0.0:
			return tr("Just water")
		return tr("empty")
	return " ".join(parts)


func interact_secondary(player: Node) -> void:
	var host := _appliance_host()
	if host != null:
		host.interact_secondary(player)


func get_hint(player: Node) -> String:
	var host := _appliance_host()
	if host != null:
		return host.get_hint(player)
	var p := player as Player
	if p == null:
		return ""
	if locked_by_dispenser:
		return "Pitcher | wait for fill to finish"
	var contents := ""
	if not is_fully_empty():
		contents = "[%s]\n" % get_contents_string()
	match state:
		PitcherState.PREPPING, PitcherState.COMPLETE:
			if p.held_item == HeldItem.SUPPLY_BOX \
					and p.held_item_data.get("source") == "bin_scoop":
				var itype: String = p.held_item_data.get("ingredient_type", "")
				if _is_ingredient_fruit(itype):
					return contents + tr("Pitcher | %s must be pressed first") % tr(itype.capitalize())
				return contents + tr("Pitcher | LMB: add %s") % tr(itype)
			if get_liquid_volume() <= 0.0:
				return "Pitcher | LMB: pick up"
			if p.held_item == HeldItem.CUP_EMPTY:
				if get_liquid_volume() < Balancing.PITCHER_MAX_LIQUID - 0.01:
					return contents + (
						tr("Pitcher | fill to %.0f first (%.1f)")
						% [Balancing.PITCHER_MAX_LIQUID, get_liquid_volume()]
					)
				return contents + (
					tr("Pitcher | LMB: fill cup  |  RMB: pick up (%.1f liq)") % get_liquid_volume()
				)
			return contents + "Pitcher | LMB/RMB: pick up"
		PitcherState.SERVING:
			if p.held_item == HeldItem.CUP_EMPTY:
				return contents + (
					tr("Pitcher | LMB: fill cup  |  RMB: pick up (%.1f liq)") % get_liquid_volume()
				)
			return contents + "Pitcher | LMB/RMB: pick up"
	return ""


func _make_hand_mesh() -> Node3D:
	var container := Node3D.new()
	# Scale to match the world display scale (pitcher is placed at 0.105 in world.tscn)
	container.scale = Vector3.ONE * 0.0672
	# Duplicate the existing glass visual; material_override already has transparency fixed.
	# Force visible=true since _set_visible(false) is called before this on pickup.
	var glass_dup := _body_mesh.duplicate() as Node3D
	glass_dup.visible = true
	container.add_child(glass_dup)
	# Add the matching lemonade fill (if any liquid is present)
	var vol := get_liquid_volume()
	if vol > 0.0:
		var fill_dup := $LemonadeFill.duplicate() as Node3D
		var lmesh := fill_dup.get_node_or_null("LemonadeMesh") as MeshInstance3D
		var lcap := fill_dup.get_node_or_null("LiquidCap") as MeshInstance3D
		LiquidFill.apply(
			lmesh, lcap, _liquid_mat, _liquid_profile, _liquid_bottom, _liquid_top,
			clampf(vol / MAX_FILL_VOLUME, 0.0, 1.0), _get_current_liquid_color()
		)
		container.add_child(fill_dup)
	return container


func _make_filled_cup_mesh(color: Color = Color(0.0, 0.0, 0.0, -1.0)) -> Node3D:
	# When a color is supplied (e.g. from a pour_portion() recipe snapshot taken
	# before the pitcher was drained), use it instead of the pitcher's current
	# liquid color, which is black once the pitcher has been emptied.
	var use_color := color if color.a >= 0.0 else _get_current_liquid_color()
	return Cup.make_hand_mesh(true, use_color)


func update_label() -> void:
	_update_eraser_position()


func _init_liquid_display() -> void:
	if _lemonade_mesh == null or _lemonade_mesh.mesh == null:
		return
	# Undo any leftover squash from the scale.y approach / synced scale writes.
	_lemonade_mesh.scale = Vector3.ONE
	var aabb := _lemonade_mesh.mesh.get_aabb()
	_liquid_bottom = aabb.position.y
	_liquid_top = aabb.end.y
	_liquid_profile = LiquidFill.build_profile(_lemonade_mesh.mesh)
	if _liquid_mat == null:
		_liquid_mat = LiquidFill.make_material()
	_lemonade_mesh.material_override = _liquid_mat
	if _lemonade_cap == null or not is_instance_valid(_lemonade_cap):
		_lemonade_cap = _lemonade_mesh.get_parent().get_node_or_null("LiquidCap") as MeshInstance3D
		if _lemonade_cap == null:
			_lemonade_cap = LiquidFill.make_cap(_liquid_mat)
			_lemonade_mesh.get_parent().add_child(_lemonade_cap)
		_lemonade_cap.material_override = _liquid_mat
	_fill_display = clampf(get_liquid_volume() / MAX_FILL_VOLUME, 0.0, 1.0)
	_apply_fill(_fill_display)


func _set_fill_level(t: float) -> void:
	_apply_fill(t)


func _apply_fill(t: float) -> void:
	_fill_display = t
	LiquidFill.apply(
		_lemonade_mesh, _lemonade_cap, _liquid_mat, _liquid_profile,
		_liquid_bottom, _liquid_top, t, _last_liquid_color
	)


func _update_eraser_position(duration: float = 0.15) -> void:
	if _suppress_eraser_updates:
		return
	var vol := get_liquid_volume()
	var t := clampf(vol / MAX_FILL_VOLUME, 0.0, 1.0)
	if abs(t - _last_fill_target) < 0.02:
		return
	_last_fill_target = t
	if _eraser_tween and _eraser_tween.is_valid():
		_eraser_tween.kill()
	if _lemonade_mesh != null:
		_eraser_tween = create_tween()
		_eraser_tween.tween_method(_apply_fill, _fill_display, t, duration) \
				.set_trans(Tween.TRANS_LINEAR).set_ease(Tween.EASE_OUT)


func start_press_eraser_animation(target_vol: float, duration: float) -> void:
	_suppress_eraser_updates = true
	if _press_eraser_tween and _press_eraser_tween.is_valid():
		_press_eraser_tween.kill()
	var t := clampf(target_vol / MAX_FILL_VOLUME, 0.0, 1.0)
	if _lemonade_mesh != null:
		_press_eraser_tween = create_tween()
		_press_eraser_tween.tween_method(_apply_fill, _fill_display, t, duration) \
				.set_trans(Tween.TRANS_LINEAR).set_ease(Tween.EASE_OUT)


func end_press_eraser_animation() -> void:
	_suppress_eraser_updates = false
	if _press_eraser_tween and _press_eraser_tween.is_valid():
		_press_eraser_tween.kill()
	_update_eraser_position()


func fill_water_slow(amount: float, duration: float = 2.0) -> void:
	GameLog.log(
		"[Pitcher] fill_water_slow %s: water %.2f->%.2f liq->%.2f host=%s"
		% [str(name), water, water + amount, get_liquid_volume() + amount, str(WorldSync.is_host())]
	)
	water += amount
	_update_eraser_position(duration)
	update_label()
	# Color is categorical (fruit color if any fruit, else water color) —
	# no dilution lerp, so a single apply is enough.
	update_liquid_color()
	if fruit_count > 0.0 and water > 0.0 and state == PitcherState.PREPPING:
		state = PitcherState.COMPLETE
		EventBus.pitcher_state_changed.emit(int(state))


func tween_color_for_water_addition(water_amount: float, _duration: float) -> void:
	# Show the post-fill color immediately — color is categorical so
	# there's nothing to animate (and per-frame CSG rebuilds tanked FPS).
	var original_water := water
	water = original_water + water_amount
	var end_color := _get_current_liquid_color()
	water = original_water
	_apply_liquid_color(end_color)


func _can_add_ingredient(ingredient_type: String, amount: float) -> bool:
	_normalize_if_empty()
	# Can only add ingredients in PREPPING or COMPLETE state
	if state != PitcherState.PREPPING and state != PitcherState.COMPLETE:
		return false

	# Once the first cup is poured the recipe is locked — no additions
	# of any kind until the pitcher is emptied.
	if cups_poured > 0:
		return false

	var is_fruit := _is_ingredient_fruit(ingredient_type)
	match ingredient_type:
		_ when is_fruit:
			if state == PitcherState.COMPLETE:
				return false
			if fruit_type != "" and fruit_type != ingredient_type:
				return false
			return get_liquid_volume() + amount <= Balancing.PITCHER_MAX_LIQUID
		"water":
			if state == PitcherState.COMPLETE:
				return false
			return get_liquid_volume() + amount <= Balancing.PITCHER_MAX_LIQUID
		"sugar", "ice":
			# Sugar/ice dissolve INTO a drink — on a completely empty
			# pitcher they'd create a fruit-less body that can't snap to
			# the press and wedges the prep flow.
			return not is_fully_empty()
		_:
			return false


## Checks if an ingredient string corresponds to a known fruit IngredientData resource.
func _is_ingredient_fruit(ingredient_type: String) -> bool:
	if ingredient_type == "":
		return false
	# Check if a .tres file exists for this ingredient type.
	var path := "res://resources/data/" + ingredient_type + ".tres"
	if not ResourceLoader.exists(path):
		return false
	var res := load(path)
	return res is IngredientData


func _animate_drop(ingredient_type: String, from_pos: Vector3 = Vector3.ZERO) -> void:
	## Purely cosmetic — the ingredient is already committed before this
	## runs, so a mid-animation state change can't lose the scoop.
	var drop_mesh := _make_drop_mesh(ingredient_type)
	add_child(drop_mesh)
	if from_pos != Vector3.ZERO:
		var target_local := Vector3(0.0, 2.0, 0.0)
		var tween := _animate_throw_arc(drop_mesh, from_pos, target_local)
		if tween:
			tween.finished.connect(
				func():
					drop_mesh.queue_free(),
			)
			return
	# Fallback: simple vertical drop from above
	drop_mesh.position = Vector3(0.0, 5.0, 0.0)
	var target_y := 2.0
	var tween := create_tween()
	tween.tween_property(drop_mesh, "position:y", target_y, 0.3) \
			.set_ease(Tween.EASE_IN).set_trans(Tween.TRANS_QUAD)
	tween.tween_callback(
		func():
			drop_mesh.queue_free(),
	)


func _make_drop_mesh(ingredient_type: String) -> Node3D:
	match ingredient_type:
		"lemon":
			var s := load("res://assets/models/props/lemon.glb") as PackedScene
			if s:
				var inst := s.instantiate() as Node3D
				inst.scale = Vector3.ONE * 0.35
				return inst
		"sugar":
			var s := load("res://assets/models/props/sugar cube.glb") as PackedScene
			if s:
				var inst := s.instantiate() as Node3D
				inst.scale = Vector3.ONE * 0.12
				return inst
		"ice":
			var s := load("res://assets/models/props/ice cube.glb") as PackedScene
			if s:
				var inst := s.instantiate() as Node3D
				inst.scale = Vector3.ONE * 0.15
				return inst
	# Fallback
	var m := MeshInstance3D.new()
	var sphere := SphereMesh.new()
	sphere.radius = 0.18
	sphere.height = 0.36
	m.mesh = sphere
	return m


func sync_fill_display() -> void:
	## Set fill display directly to current volume without animating.
	## Call this after placing a pitcher so it doesn't replay 0→N.
	## Kill any in-flight eraser tween first — _ready()'s empty-volume
	## tween would otherwise finish after this snap and stomp it.
	# Skip while a press fill animation owns the display: a mid-press state
	# sync would snap the liquid to the final level, then the still-running
	# tween would drain it back and fill again (snap + double fill).
	if _suppress_eraser_updates:
		return
	if _eraser_tween and _eraser_tween.is_valid():
		_eraser_tween.kill()
	if _press_eraser_tween and _press_eraser_tween.is_valid():
		_press_eraser_tween.kill()
	var vol := get_liquid_volume()
	var t := clampf(vol / MAX_FILL_VOLUME, 0.0, 1.0)
	_set_fill_level(t)
	# Keep the tween bookkeeping honest — _update_eraser_position's
	# early-return compares targets against this, and a stale value
	# could skip a needed update after this direct write.
	_last_fill_target = t
	update_liquid_color()


## Called on every peer (including the host) when a cup is filled from this
## pitcher. Plays the fill sound and animates the lemonade level smoothly
## instead of snapping instantly.
## Called on every peer when a cup is filled from this pitcher. Plays the
## fill sound and animates the lemonade level smoothly on clients; the host
## already plays the sound locally in pour_portion().
func play_fill_effects() -> void:
	if not WorldSync.is_host():
		AudioManager.play_sfx("fill_up_cup", global_position)
	_update_eraser_position(0.25)
	update_liquid_color()


func update_liquid_color() -> void:
	var total := get_liquid_volume()
	var blended: Color
	if total <= 0.0:
		if fruit_type != "":
			blended = _get_fruit_color(fruit_type)
		else:
			blended = Color(1.0, 0.9, 0.3, 1.0)
	else:
		blended = _get_current_liquid_color()
	_apply_liquid_color(blended)


func _get_current_liquid_color() -> Color:
	var total := get_liquid_volume()
	if total <= 0.0:
		return Color(0, 0, 0, 1)
	# Pure fruit color when fruit is present; water color only when water alone
	if fruit_type != "" and fruit_count > 0.0:
		return _get_fruit_color(fruit_type)
	return water_color


func _get_fruit_color(ftype: String) -> Color:
	match ftype:
		"lemon":
			return lemon_color
		"raspberry":
			return raspberry_color
		"strawberry":
			return strawberry_color
		"blueberry":
			return blueberry_color
		"peach":
			return peach_color
		"watermelon":
			return watermelon_color
		_:
			return lemon_color


func _apply_liquid_color(color: Color) -> void:
	if color == _last_liquid_color:
		return
	_last_liquid_color = color
	if _lemonade_mesh == null or _lemonade_mesh.mesh == null:
		return
	# Base uniform on this pitcher's own material — no mesh duplication, no
	# rebuild; dup'd fill nodes share it (same liquid anyway).
	if _liquid_mat != null:
		_liquid_mat.set_shader_parameter("albedo", color)


func debug_empty() -> void:
	_on_debug_empty_pitcher()


func _on_debug_empty_pitcher() -> void:
	_clear_and_return()
