extends Node
## Listens for supply orders. Batches them onto the truck's grid.
## On checkout_completed, the truck drives in and arcs boxes to the delivery grid.

const SUPPLY_BOX_SCENE: PackedScene = preload("res://scenes/objects/supply_box.tscn")

var _grid: DeliveryGrid = null
var _fallback_zone: Vector3 = Vector3(5.0, 0.5, 5.0)
var _truck: DeliveryTruck = null
var _truck_grid: DeliveryGrid = null
var _batched_boxes: Array[SupplyBox] = []
## Which truck (by node name, searched under the current scene) this
## DeliverySystem instance should use. Defaults to "DeliveryTruck" for
## backward compatibility with the single-stand setup; a second
## DeliverySystem instance (for a second stand) sets this to
## "DeliveryTruck2" via set_truck_name() before its first delivery.
var _truck_name: String = "DeliveryTruck"
## Which stand this delivery system serves. Set by main.gd during setup.
## Used to assign stand_owner on spawned supply boxes.
var _stand_name: String = ""


func _ready() -> void:
	EventBus.supply_order_placed.connect(_on_supply_order_placed)
	EventBus.equipment_order_placed.connect(_on_equipment_order_placed)
	EventBus.checkout_completed.connect(_on_checkout_completed)
	SupplyBox.pre_render_all()


func set_grid(grid: DeliveryGrid) -> void:
	_grid = grid


func set_delivery_zone(pos: Vector3) -> void:
	_fallback_zone = pos


## Sets which truck (by node name) this DeliverySystem instance targets.
## Call before the first order for a non-default (second, third, ...)
## stand's DeliverySystem instance.
func set_truck_name(truck_name: String) -> void:
	_truck_name = truck_name
	_truck = null # force re-lookup with the new name


## Set which stand this delivery system serves (by StandUnit node name).
## Spawned supply boxes will be assigned to this stand.
func set_stand_name(stand_name: String) -> void:
	_stand_name = stand_name


## Stops the truck and drops queued deliveries. Called when the session
## returns to the menu so the truck doesn't keep driving there.
func stop() -> void:
	_batched_boxes.clear()
	if _truck and is_instance_valid(_truck):
		_truck.stop_delivery()


## Push the truck's current transform/visibility to a late joiner. The
## truck is a static scene node excluded from the world snapshot, so
## this is the only state a joiner gets until the next drive tick.
func sync_state_to_peer(peer_id: int) -> void:
	_ensure_truck()
	if _truck and is_instance_valid(_truck):
		_truck.sync_state_to_peer(peer_id)


func _ensure_truck() -> void:
	if _truck != null and is_instance_valid(_truck):
		return
	# Find the truck placed in the world scene
	var world := get_tree().current_scene
	_truck = world.find_child(_truck_name, true, false) as DeliveryTruck
	if _truck == null:
		push_warning("DeliverySystem: no '%s' found in world" % _truck_name)
		return
	_truck_grid = _truck.get_node("DeliveryGrid") as DeliveryGrid
	# Wire the target grid so the truck knows where to deliver
	if _grid != null:
		_truck.set_target_grid(_grid)


func _spawn_box_on_truck(template: SupplyBox) -> void:
	# The caller's instance is only a parameter carrier: WorldSync spawns the
	# real box, so free the template (never in the tree) instead of leaking
	# an orphaned SupplyBox tree on every order.
	var state: Dictionary = {
		"ingredient_type": template.ingredient_type,
		"quantity": template.quantity,
		"is_equipment": template.is_equipment,
		"equipment_type": template.equipment_type,
	}
	template.free()
	var box: SupplyBox = null
	_ensure_truck()
	if _truck_grid == null:
		return

	# Assign stand ownership so the box belongs to the stand that ordered it.
	if _stand_name != "":
		state["stand_owner"] = _stand_name

	# Calculate position on truck grid
	var target := _truck_grid.global_position
	var cell_idx := -1
	var rot := Vector3.ZERO
	var slot := _truck_grid.reserve_next_slot()
	cell_idx = slot.get("index", -1)
	target = slot.get("position", _truck_grid.global_position)
	rot = slot.get("rotation", Vector3.ZERO)

	# Use WorldSync to spawn and replicate to clients
	var spawned := WorldSync.spawn_networked(
		"res://scenes/objects/supply_box.tscn",
		_truck_grid,
		target,
		rot,
		state,
	)
	if spawned:
		box = spawned as SupplyBox
		box.update_metrics()
		# Recalculate position with actual box metrics now that
		# update_metrics() has run. The slot was reserved with default
		# metrics, but the actual bottom_offset may differ (e.g. 0.24
		# vs default 0.16), causing the box to sink into the palette.
		if cell_idx >= 0:
			var marker := _truck_grid._cells[cell_idx]
			if marker != null:
				var sh: float = box.stack_height
				var bo: float = box.bottom_offset
				# _stacks was already incremented by reserve_next_slot,
				# so the current box level is _stacks - 1.
				var level: int = _truck_grid._stacks[cell_idx] - 1
				box.global_position = marker.global_position + \
						Vector3(0, level * sh + bo, 0)
			box.set_meta("truck_cell_idx", cell_idx)
		EventBus.supply_box_spawned.emit(box)
		_batched_boxes.append(box)


## True when an order/checkout for `stand_name` belongs to this system.
## A DeliverySystem with no stand configured (DeliverySystem2 in co-op,
## where stand 2 is unused) must ignore every order — otherwise it
## spawns a duplicate box on the default truck for each purchase.
func _handles_stand(stand_name: String) -> bool:
	return _stand_name != "" and (stand_name == "" or stand_name == _stand_name)


func _on_checkout_completed(stand_name: String) -> void:
	# Only process checkout for our own stand.
	if not _handles_stand(stand_name):
		return
	if _batched_boxes.is_empty():
		return
	if _truck == null or not is_instance_valid(_truck):
		_ensure_truck()

	# Queue boxes on the truck for transfer
	for box in _batched_boxes:
		_truck.queue_box(box, box.get_meta("truck_cell_idx", -1))
	_batched_boxes.clear()

	# Start the delivery sequence. If the truck is already busy (driving
	# in, transferring, or driving out), start_delivery() is a no-op —
	# the boxes are already queued and will be delivered with the current
	# run (if transferring) or auto-start a new run when the truck returns
	# to idle (if driving out).
	_truck.start_delivery()


func _on_supply_order_placed(
	ingredient_type: String,
	quantity: float,
	_cost: float,
	stand_name: String,
) -> void:
	if not WorldSync.is_host():
		return
	# Only process orders for our own stand.
	if not _handles_stand(stand_name):
		return
	var box: SupplyBox = SUPPLY_BOX_SCENE.instantiate()
	box.ingredient_type = ingredient_type
	box.quantity = quantity
	_spawn_box_on_truck(box)


func _on_equipment_order_placed(container_type: String, stand_name: String) -> void:
	if not WorldSync.is_host():
		return
	# Only process orders for our own stand.
	if not _handles_stand(stand_name):
		return
	var box: SupplyBox = SUPPLY_BOX_SCENE.instantiate()
	box.is_equipment = true
	box.equipment_type = container_type
	_spawn_box_on_truck(box)
