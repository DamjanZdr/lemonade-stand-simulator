@tool
class_name IngredientBin
extends Interactable
## Shallow crate that shows individual ingredient items in a 2×5 grid.
## Click (empty hands) → take 1. Click (holding same scoop) → return it.

## Data-driven ingredient config. If set, ingredient_type is derived from this resource.
@export var ingredient_data: IngredientData = null

## Legacy string identifier (kept for backward compat with existing scenes).
## Auto-synced from ingredient_data.id in _ready() if ingredient_data is set.
@export var ingredient_type: String = "lemon"
@export var starting_amount: float = 10.0
@export var max_capacity: float = 10.0
@export var drop_height: float = 0.35

var current_amount: float = 0.0
var _label_format: String = "%.0f / %.0f"

@onready var container_mesh: MeshInstance3D = $Container
@onready var amount_label: Label3D = $AmountLabel
@onready var item_grid: Node3D = $ItemGrid

# Populated from the children of ItemGrid that you place manually in the editor.
var _item_nodes: Array[Node3D] = []
var _item_origins: Array[Vector3] = []

# --- New ice bucket system ---
var _ice_bucket: Node3D = null
var _ice_cubes: Array[MeshInstance3D] = []
var _ice_origins: Array[Vector3] = []
var _cubes_per_scoop: int = 0
# Stashed counts from the last apply_add_amount for sync_state_to_peers.
var _last_old_count: int = 0
var _last_new_count: int = 0


func _ready() -> void:
	add_to_group("bin")
	add_to_group("container")
	# If an IngredientData resource is assigned, derive the string type from it.
	if ingredient_data != null:
		ingredient_type = ingredient_data.id
	elif ingredient_type == "lemon":
		# Auto-load the default lemon resource for new/modular setups.
		var res := load("res://resources/data/lemon.tres") as IngredientData
		if res != null:
			ingredient_data = res
	# Set up pickupable based on resolved ingredient type.
	var ctype := "fruit_bin" if ingredient_type == "lemon" else ingredient_type + "_bin"
	Pickupable.setup_for_container(self, ctype)

	# Collect all children of ItemGrid placed manually in the scene.
	_item_nodes.clear()
	for child in item_grid.get_children():
		_item_nodes.append(child as Node3D)

	_item_origins.clear()
	for node in _item_nodes:
		_item_origins.append(node.position)

	if Engine.is_editor_hint():
		# Show all items so you can see them while sizing things in the editor.
		for node in _item_nodes:
			node.visible = true
		return

	# Capture whatever text is set on the label in the editor as the format template.
	_label_format = amount_label.text
	current_amount = starting_amount
	update_display()
	EventBus.debug_refill_all_bins.connect(_on_debug_refill)
	if ingredient_type == "ice":
		setup_ice_bucket.call_deferred()


func setup_ice_bucket() -> void:
	_ice_bucket = find_child("ice bucket with ice", false, false)
	if _ice_bucket == null:
		return
	item_grid.visible = false
	_item_nodes.clear()
	_item_origins.clear()
	var temp_cubes: Array[MeshInstance3D] = []
	for child in _ice_bucket.get_children():
		if child is MeshInstance3D and child.name != "Bucket_001":
			temp_cubes.append(child)
	# Sort by global Y ascending (lowest first)
	temp_cubes.sort_custom(
		func(a: MeshInstance3D, b: MeshInstance3D) -> bool:
			return a.global_position.y < b.global_position.y,
	)
	for cube in temp_cubes:
		_ice_cubes.append(cube)
		_ice_origins.append(cube.position)
	if _ice_cubes.size() > 0:
		_cubes_per_scoop = maxi(1, roundi(float(_ice_cubes.size()) / max_capacity))
	_sync_ice_display()


func _sync_ice_display(animate_add: bool = false, from_pos: Vector3 = Vector3.ZERO) -> void:
	if _ice_cubes.is_empty():
		return
	var target_visible: int = clampi(
		roundi((current_amount / max_capacity) * float(_ice_cubes.size())),
		0,
		_ice_cubes.size(),
	)
	var prev_visible := 0
	for cube in _ice_cubes:
		if cube.visible:
			prev_visible += 1
	var landing_tween: Tween = null
	var new_idx := 0
	for i in range(_ice_cubes.size()):
		var was_visible := i < prev_visible
		var should_visible := i < target_visible
		_ice_cubes[i].visible = should_visible
		if should_visible and not was_visible and animate_add and _ice_origins.size() > i:
			# Stagger each new cube's flight so they stream in one by one
			# instead of clumping through the same arc together.
			var delay := new_idx * 0.03
			var first := new_idx == 0
			new_idx += 1
			if from_pos != Vector3.ZERO:
				_ice_cubes[i].visible = false
				var arc := _animate_throw_arc(
					_ice_cubes[i],
					from_pos,
					_ice_origins[i],
					0.28,
					delay,
					first,
				)
				# Landing sfx fires when the FIRST cube arrives.
				if landing_tween == null and arc != null:
					landing_tween = arc
				continue
			_ice_cubes[i].position.y = _ice_origins[i].y + drop_height
			var tween := create_tween()
			tween.tween_interval(delay)
			tween.tween_property(_ice_cubes[i], "position:y", _ice_origins[i].y, 0.25) \
					.set_ease(Tween.EASE_IN).set_trans(Tween.TRANS_QUAD)
			if landing_tween == null:
				landing_tween = tween
	if landing_tween != null:
		landing_tween.finished.connect(
			func() -> void:
				AudioManager.play_sfx("ice_cubes", global_position),
		)


func update_display() -> void:
	if ingredient_type == "ice" and _ice_bucket != null:
		amount_label.visible = false
		_sync_ice_display()
		return
	var visible_count: int = mini(roundi(current_amount), _item_nodes.size())
	for i in range(_item_nodes.size()):
		_item_nodes[i].visible = i < visible_count
	if ingredient_type == "sugar":
		amount_label.visible = false
	else:
		amount_label.text = _label_format % [current_amount, max_capacity]


func add_amount(qty: float, from_pos: Vector3 = Vector3.ZERO) -> void:
	# Client-side: send a request to the host. Do NOT mutate locally.
	if not WorldSync.is_host():
		WorldSync.request_container_action(self, "add", [qty, from_pos])
		return
	apply_add_amount(qty, from_pos)
	sync_state_to_peers(from_pos)


func apply_add_amount(qty: float, from_pos: Vector3 = Vector3.ZERO) -> void:
	if ingredient_type == "ice" and _ice_bucket != null:
		_last_old_count = clampi(
			roundi((current_amount / max_capacity) * float(_ice_cubes.size())),
			0,
			_ice_cubes.size(),
		)
		current_amount = minf(current_amount + qty, max_capacity)
		_last_new_count = clampi(
			roundi((current_amount / max_capacity) * float(_ice_cubes.size())),
			0,
			_ice_cubes.size(),
		)
		_sync_ice_display(true, from_pos)
		EventBus.bin_amount_changed.emit(ingredient_type, current_amount)
		return
	var old_count := mini(roundi(current_amount), _item_nodes.size())
	current_amount = minf(current_amount + qty, max_capacity)
	update_display()
	var new_count := mini(roundi(current_amount), _item_nodes.size())
	for i in range(old_count, new_count):
		_drop_item(i, from_pos)
	EventBus.bin_amount_changed.emit(ingredient_type, current_amount)
	# Stash counts for sync_state_to_peers.
	_last_old_count = old_count
	_last_new_count = new_count


@rpc("any_peer", "call_local", "reliable")
func _rpc_request_add_amount(qty: float, from_pos: Vector3) -> void:
	if not is_multiplayer_authority():
		return
	apply_add_amount(qty, from_pos)
	sync_state_to_peers(from_pos)


func sync_state_to_peers(from_pos: Vector3 = Vector3.ZERO) -> void:
	WorldSync.sync_property(self, "current_amount", current_amount)
	if from_pos != Vector3.ZERO:
		WorldSync.sync_call(self, "_play_fly_in", [from_pos, _last_old_count, _last_new_count])
	else:
		WorldSync.sync_call(self, "update_display")


## Settles a delivery-box deposit after the host confirms it (clients) or
## immediately (host path). The held box is decremented by the APPLIED
## amount so clamped/dropped requests can't silently eat units.
func on_deposit_confirmed(applied: float, player: Node = null) -> void:
	if player == null:
		player = WorldSync.get_local_player()
	if player == null or player.inventory == null:
		return
	if player.held_item != HELD_SUPPLY_BOX:
		return
	if applied > 0.0:
		EventBus.supply_box_deposited.emit(ingredient_type, applied)
		OnboardingManager.report(
			OnboardingManager.stand_for_node(self),
			"supply_deposited",
			{ "type": ingredient_type, "amount": applied },
		)
	var remaining := maxf(0.0, float(player.held_item_data.get("amount", 0.0)) - applied)
	if remaining > 0.0:
		player.inventory.update_held_amount(remaining)
	else:
		# Emptied delivery box becomes trash that can be sold at the trashcan.
		player.inventory.make_held_trash(Balancing.TRASH_REFUND_EMPTY_BOX, "empty_box")


## Client-side: play the fly-in animation for newly visible items.
## Called via sync_call from the host after current_amount changes.
func _play_fly_in(from_pos: Vector3, old_count: int, new_count: int) -> void:
	if WorldSync.is_host():
		return
	if ingredient_type == "ice" and _ice_bucket != null:
		var ice_end := mini(new_count, _ice_cubes.size())
		var landing_tween: Tween = null
		var arc_idx := 0
		for i in range(maxi(0, old_count), ice_end):
			if is_instance_valid(_ice_cubes[i]) and _ice_origins.size() > i:
				_ice_cubes[i].visible = false
				var arc := _animate_throw_arc(
					_ice_cubes[i],
					from_pos,
					_ice_origins[i],
					0.35,
					arc_idx * 0.09,
					arc_idx == 0,
				)
				arc_idx += 1
				if landing_tween == null and arc != null:
					landing_tween = arc
		if landing_tween != null:
			landing_tween.finished.connect(
				func() -> void:
					AudioManager.play_sfx("ice_cubes", global_position),
			)
		return
	# Always update display first so item nodes are visible.
	update_display()
	var start_idx := maxi(0, old_count)
	var end_idx := mini(new_count, _item_nodes.size())
	for i in range(start_idx, end_idx):
		if i < _item_nodes.size() and is_instance_valid(_item_nodes[i]):
			_drop_item(i, from_pos)


func _drop_item(index: int, from_pos: Vector3 = Vector3.ZERO) -> void:
	var node := _item_nodes[index]
	var origin := _item_origins[index]
	if from_pos != Vector3.ZERO:
		var arc_tween := _animate_throw_arc(node, from_pos, origin)
		if arc_tween != null:
			arc_tween.finished.connect(_play_landing_sfx)
		return
	node.position.y = origin.y + drop_height
	var tween := create_tween()
	tween.tween_property(node, "position:y", origin.y, 0.25) \
			.set_ease(Tween.EASE_IN).set_trans(Tween.TRANS_QUAD)
	tween.finished.connect(_play_landing_sfx)


## Landing sound when an ingredient drops into this bin. Sugar reuses the
## lemon crate sound pitched up and quieter; ice uses its own cubes sfx.
func _play_landing_sfx() -> void:
	if ingredient_type == "sugar":
		AudioManager.play_sfx("fruit_in_crate", global_position, -1.0, 0.05, 1.3, -4.0)


func take_amount(qty: float) -> float:
	# Client-side: send a request to the host. Do NOT mutate locally.
	if not WorldSync.is_host():
		WorldSync.request_container_action(self, "take", [qty])
		# Return optimistic value so the client can proceed immediately
		return minf(qty, current_amount)
	var taken := apply_take_amount(qty)
	sync_state_to_peers()
	return taken


func apply_take_amount(qty: float) -> float:
	var taken := minf(qty, current_amount)
	current_amount -= taken
	if ingredient_type == "ice" and _ice_bucket != null:
		_sync_ice_display()
	else:
		update_display()
	EventBus.bin_amount_changed.emit(ingredient_type, current_amount)
	return taken


@rpc("any_peer", "call_local", "reliable")
func _rpc_request_take_amount(qty: float) -> void:
	if not is_multiplayer_authority():
		return
	apply_take_amount(qty)
	sync_state_to_peers()


# Local constants matching Player.HeldItem enum (breaks circular dependency)
const HELD_NONE := 0
const HELD_CUP_EMPTY := 1
const HELD_CUP_FILLED := 2
const HELD_SUPPLY_BOX := 3
const HELD_CONTAINER := 4


func interact(player: Node) -> void:
	# Duck-type: verify this is a player by checking for inventory component
	if not player.has_node("PlayerInventory"):
		return
	# Only the stand that owns this bin can interact with it.
	if not can_player_use(player):
		return
	var held_item: int = player.get("held_item")
	var data: Dictionary = player.get("held_item_data")

	if held_item == HELD_SUPPLY_BOX:
		# Return: player holds a scoop of this same ingredient → put it back
		if data.get("source") == "bin_scoop" \
				and data.get("ingredient_type", "") == ingredient_type:
			add_amount(data.get("amount", Balancing.GRAB_AMOUNT), _get_hand_pos(player))
			# Landing sfx plays when the arc tween finishes — don't double it here.
			player.inventory.clear_held()
			return
		# Deposit delivery box — 1 unit per click so the player sees the bin fill up.
		if data.get("source") == "delivery" \
				and data.get("ingredient_type", "") == ingredient_type:
			# A box can only be deposited into a bin on the same stand.
			var box_owner: String = data.get("box_stand_owner", "")
			if box_owner != "" and stand_owner != "" and box_owner != stand_owner:
				EventBus.interaction_hint_changed.emit(
					"Can only deposit into your own stand's bins!"
				)
				return
			var to_deposit: float = data.get("amount", 0.0)
			var space: float = max_capacity - current_amount
			if space <= 0.0:
				return # hint already says "Bin full"
			var deposited: float = minf(Balancing.GRAB_AMOUNT, minf(to_deposit, space))
			add_amount(deposited, _get_hand_pos(player))
			if WorldSync.is_host():
				# Host: the apply already happened inside add_amount.
				on_deposit_confirmed(deposited, player)
			# Client: the held box is settled when the host confirms the
			# applied amount via _rpc_deposit_confirmed.
		return

	# Take one unit OR pick up empty container
	if held_item == HELD_NONE:
		# If empty, left-click picks up the container itself
		if current_amount <= 0.0:
			player.pickup_container(self, _get_container_type())
			return
		# Otherwise take a scoop
		var pickup_mesh: Node3D = null
		if ingredient_type == "ice" and not _ice_cubes.is_empty():
			var visible_ice := mini(
				roundi((current_amount / max_capacity) * float(_ice_cubes.size())),
				_ice_cubes.size(),
			)
			if visible_ice > 0:
				pickup_mesh = _ice_cubes[visible_ice - 1]
		elif not _item_nodes.is_empty():
			var visible_item := mini(roundi(current_amount), _item_nodes.size())
			if visible_item > 0:
				pickup_mesh = _item_nodes[visible_item - 1]
		if pickup_mesh != null:
			player.inventory.play_pickup_source(pickup_mesh, true)
		take_amount(Balancing.GRAB_AMOUNT)
		if ingredient_type == "ice":
			AudioManager.play_sfx("ice_cubes", global_position)
		elif ingredient_type == "sugar":
			AudioManager.play_sfx("fruit_pickup_from_crate", global_position, -1.0, 0.05, 1.3)
		player.inventory.set_held(
			HELD_SUPPLY_BOX,
			{
				"ingredient_type": ingredient_type,
				"amount": Balancing.GRAB_AMOUNT,
				"source": "bin_scoop",
			},
			_make_hand_mesh(),
		)
		EventBus.ingredient_scoop_grabbed.emit(ingredient_type, Balancing.GRAB_AMOUNT)


func _get_container_type() -> String:
	match ingredient_type:
		"lemon":
			return "fruit_bin"
		"sugar":
			return "sugar_bin"
		"ice":
			return "ice_bin"
	return ""


func get_hint(player: Node) -> String:
	if not player.has_node("PlayerInventory"):
		return ""
	var held_item: int = player.get("held_item")
	var data: Dictionary = player.get("held_item_data")
	var container_name := tr("Bowl") if ingredient_type == "sugar" else tr("Bucket")

	if held_item == HELD_SUPPLY_BOX:
		if data.get("is_trash", false):
			return ""
		if data.get("source") == "bin_scoop" \
				and data.get("ingredient_type", "") == ingredient_type:
			return tr("%s | LMB: return %s") % [container_name, tr(ingredient_type.capitalize())]
		if data.get("source") == "delivery" \
				and data.get("ingredient_type", "") == ingredient_type:
			var space := max_capacity - current_amount
			if space <= 0.0:
				return tr("%s | full! (%.0f / %.0f)") % [container_name, current_amount, max_capacity]
			return tr("%s | LMB: deposit %s (x%.0f in box)") % [
				container_name,
				tr(ingredient_type.capitalize()),
				data.get("amount", 0.0),
			]
		return ""

	if held_item == HELD_NONE:
		if current_amount >= Balancing.GRAB_AMOUNT:
			return tr("%s | LMB: take %s (%.0f)  |  RMB: pick up") % [
				container_name,
				tr(ingredient_type.capitalize()),
				current_amount,
			]
		return tr("%s | LMB: pick up") % container_name
	return ""


func _make_hand_mesh() -> Node3D:
	match ingredient_type:
		"lemon":
			var s := load("res://assets/models/props/lemon.glb") as PackedScene
			if s:
				var inst := s.instantiate() as Node3D
				inst.scale = Vector3.ONE * 0.075
				return inst
		"sugar":
			var s := load("res://assets/models/props/sugar cube.glb") as PackedScene
			if s:
				var inst := s.instantiate() as Node3D
				inst.scale = Vector3.ONE * 0.028
				return inst
		"ice":
			var s := load("res://assets/models/props/ice cube.glb") as PackedScene
			if s:
				var inst := s.instantiate() as Node3D
				inst.scale = Vector3.ONE * 0.05
				return inst
	# Fallback sphere for unknown types
	var m := MeshInstance3D.new()
	var sphere := SphereMesh.new()
	sphere.radius = 0.038
	sphere.height = 0.076
	m.mesh = sphere
	return m


## Dev panel (host): refill through the synced mutator so clients see it.
func debug_refill() -> void:
	apply_add_amount(max_capacity - current_amount, Vector3.ZERO)
	sync_state_to_peers(Vector3.ZERO)


func _on_debug_refill() -> void:
	current_amount = max_capacity
	update_display()
	EventBus.bin_amount_changed.emit(ingredient_type, current_amount)
