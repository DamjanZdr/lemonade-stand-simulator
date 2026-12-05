class_name PlayerInventory
extends Node
## Manages the player's held item state and the first-person hand mesh.

const SUPPLY_BOX_SCENE: PackedScene = preload("res://scenes/objects/supply_box.tscn")
const TRANSFER_DURATION: float = 0.16

## The currently held item type (from HeldItem autoload).
var held_item: int = HeldItem.NONE

## Per-item data for the held item.
var held_item_data: Dictionary = { }

## The Node3D attached to the camera hand slot.
var _held_mesh: Node3D = null
var _pickup_effect_preplayed: bool = false
var _last_synced_type: int = -1
var _last_synced_data: Dictionary = { }

@onready var _player: Player = get_parent() as Player


func _ready() -> void:
	if _player == null:
		push_warning("PlayerInventory: parent is not a Player")


## Returns a user-readable name for the held item, used by the HUD.
## Returns the currently attached hand mesh, or null if empty-handed.
func get_hand_mesh() -> Node3D:
	return _held_mesh


func get_held_item_name() -> String:
	match held_item:
		HeldItem.CUP_EMPTY:
			return tr("Empty Cup")
		HeldItem.CUP_FILLED:
			return tr("Filled Cup")
		HeldItem.SUPPLY_BOX:
			var itype: String = held_item_data.get("ingredient_type", "")
			if held_item_data.get("source") == "bin_scoop":
				if itype in ["sugar", "ice"]:
					return tr("%s Cube") % tr(itype.capitalize())
				return tr(itype.capitalize())
			if itype == "cups":
				return tr("Cup Box")
			if held_item_data.get("is_equipment", false):
				var etype: String = held_item_data.get("equipment_type", "equipment")
				return tr("%s Box") % HeldItem.container_name(etype)
			return tr("%s Box") % tr(itype.capitalize())
		HeldItem.CONTAINER:
			return HeldItem.container_name(held_item_data.get("container_type", ""))
		HeldItem.TRASH:
			return tr("Trash")
	return ""


## Attach a held item to the camera hand slot.
func set_held(item_type: int, data: Dictionary, mesh: Node3D = null) -> void:
	var picking_up := held_item == HeldItem.NONE and item_type != HeldItem.NONE
	var previous_mesh := _held_mesh
	if picking_up and _player != null and _player.is_multiplayer_authority():
		if not _pickup_effect_preplayed:
			_play_source_shrink(data)
	_pickup_effect_preplayed = false
	if previous_mesh and is_instance_valid(previous_mesh):
		_animate_mesh_out(previous_mesh)
	_held_mesh = null
	held_item = item_type
	held_item_data = data
	if _player != null:
		# Clear any stale meshes that may have been left behind by desyncs.
		for child in _player.hand_slot.get_children():
			child.queue_free()
		# Hand meshes are first-person only — other players never see what
		# someone is holding, so a remote player node must never attach one
		# (a host-side set_held on a remote node otherwise leaks a floating
		# mesh near that player's head until something clears it).
		if mesh and _player.is_multiplayer_authority():
			_held_mesh = mesh
			_player.hand_slot.add_child(mesh)
			_player.remove_placement_groups(mesh)
			# Hand meshes must never block the player's own raycast.
			for child in mesh.find_children("*", "CollisionShape3D", true, false):
				(child as CollisionShape3D).disabled = true
			for child in mesh.find_children("*", "StaticBody3D", true, false):
				(child as StaticBody3D).collision_layer = 0
				(child as StaticBody3D).collision_mask = 0
			_apply_hand_offset(item_type, data)
			_animate_mesh_in(mesh)
		elif mesh != null:
			mesh.queue_free()
	if _player != null:
		_player.held_item = held_item
		_player.held_item_data = held_item_data
		_player.held_mesh = _held_mesh
	if _player == null or _player.is_multiplayer_authority():
		EventBus.held_item_changed.emit(int(item_type), data)
	_sync_held_to_host(item_type, data)


func _animate_mesh_in(mesh: Node3D) -> void:
	var target_scale := mesh.scale
	mesh.scale = target_scale * 0.001
	var tween := mesh.create_tween()
	tween.tween_property(mesh, "scale", target_scale * 1.12, TRANSFER_DURATION) \
			.set_ease(Tween.EASE_OUT).set_trans(Tween.TRANS_BACK)
	tween.tween_property(mesh, "scale", target_scale, 0.08) \
			.set_ease(Tween.EASE_OUT).set_trans(Tween.TRANS_QUAD)


func _animate_mesh_out(mesh: Node3D) -> void:
	var tween := mesh.create_tween()
	tween.tween_property(mesh, "scale", mesh.scale * 1.08, 0.05) \
			.set_ease(Tween.EASE_OUT).set_trans(Tween.TRANS_QUAD)
	tween.tween_property(mesh, "scale", mesh.scale * 0.001, TRANSFER_DURATION) \
			.set_ease(Tween.EASE_IN).set_trans(Tween.TRANS_BACK)
	tween.finished.connect(mesh.queue_free)


func _get_transfer_world_position() -> Vector3:
	if _player.ray != null and _player.ray.is_colliding():
		return _player.ray.get_collision_point()
	return _player.global_position + Vector3.UP


func play_pickup_source(source: Node, single_mesh: bool = false) -> void:
	if _player == null or not _player.is_multiplayer_authority():
		return
	_play_source_shrink({ }, source, single_mesh)
	_pickup_effect_preplayed = true


## Skip the source-shrink afterimage for the next set_held(). Used when
## the caller provides its own take feedback — e.g. the Squeeze-It
## shrinks the real slot preview instead of spawning mesh copies.
func suppress_next_pickup_effect() -> void:
	_pickup_effect_preplayed = true


func _play_source_shrink(
	data: Dictionary,
	explicit_source: Node = null,
	single_mesh: bool = false,
) -> void:
	var hit := explicit_source
	if hit == null or not is_instance_valid(hit):
		hit = _player.last_interact_hit as Node
	if hit == null or not is_instance_valid(hit):
		hit = _player.ray.get_collider() as Node
	if hit == null or not is_instance_valid(hit):
		return
	var source := hit
	if not single_mesh:
		while source.get_parent() != null and not source is Interactable:
			source = source.get_parent()
	if not source is Node3D:
		return
	var source_3d := source as Node3D
	var meshes: Array[MeshInstance3D] = []
	if source_3d is MeshInstance3D:
		meshes.append(source_3d as MeshInstance3D)
	for child in source_3d.find_children("*", "MeshInstance3D", true, false):
		var mesh := child as MeshInstance3D
		# is_visible_in_tree(): a visible mesh under a hidden parent (bin fruit
		# grids, cup slots, machine previews) must not flash in the afterimage.
		if not (mesh.is_visible_in_tree() and mesh.mesh != null and mesh.name != "_Outline"):
			continue
		# Skip meshes baked inside CSG nodes — copying them shows an
		# unmaterialized primitive (white box) in the afterimage.
		var node := mesh.get_parent()
		var in_csg := false
		while node != null:
			if node is CSGShape3D:
				in_csg = true
				break
			node = node.get_parent()
		if not in_csg:
			meshes.append(mesh)
	if meshes.is_empty():
		return
	if data.get("source", "") == "bin_scoop" and not single_mesh:
		var hit_pos := _get_transfer_world_position()
		meshes.sort_custom(
			func(a: MeshInstance3D, b: MeshInstance3D) -> bool:
				return a.global_position.distance_squared_to(hit_pos) \
						< b.global_position.distance_squared_to(hit_pos),
		)
		meshes = [meshes[0]]
	var scene := get_tree().current_scene
	if scene == null:
		return
	var afterimage := Node3D.new()
	scene.add_child(afterimage)
	afterimage.global_position = _get_transfer_world_position()
	afterimage.reset_physics_interpolation()
	var hidden_meshes: Array[MeshInstance3D] = []
	for source_mesh in meshes:
		var copy := MeshInstance3D.new()
		copy.mesh = source_mesh.mesh
		copy.material_override = source_mesh.material_override
		copy.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		afterimage.add_child(copy)
		copy.global_transform = source_mesh.global_transform
		# New mesh nodes spawn mid-frame — reset interpolation so they don't
		# render one frame at a stale identity transform (a scale-1.0 copy of
		# the pale glass reads as a white box flash on appliance takes).
		copy.reset_physics_interpolation()
		if data.get("source", "") != "bin_scoop" and not single_mesh:
			source_mesh.visible = false
			hidden_meshes.append(source_mesh)
	# CSG fills (the pitcher's lemonade) produce no MeshInstance3D children
	# to copy, so without this the afterimage is just the pale empty glass —
	# a whitish blob at the slot. Copy the combiner's already-baked mesh
	# instead: it carries the liquid color and needs no rebake.
	for csg_node in source_3d.find_children("*", "CSGShape3D", true, false):
		var csg := csg_node as CSGShape3D
		if not csg.is_root_shape() or not csg.is_visible_in_tree():
			continue
		var baked := csg.get_meshes()
		if baked.size() < 2 or not baked[1] is ArrayMesh:
			continue
		var baked_mesh := baked[1] as ArrayMesh
		if baked_mesh.get_surface_count() == 0:
			continue
		var fill_copy := MeshInstance3D.new()
		fill_copy.mesh = baked_mesh
		fill_copy.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		afterimage.add_child(fill_copy)
		fill_copy.global_transform = csg.global_transform
		fill_copy.reset_physics_interpolation()
	# Remember the meshes this effect hid so the placement code can restore
	# them — for reused nodes (workstation) setting the root's visible flag
	# is not enough because each child keeps its own hidden state.
	if not hidden_meshes.is_empty():
		source_3d.set_meta(&"_pickup_hidden_meshes", hidden_meshes)
	var tween := afterimage.create_tween()
	tween.tween_property(afterimage, "scale", Vector3.ONE * 1.12, 0.04) \
			.set_ease(Tween.EASE_OUT).set_trans(Tween.TRANS_QUAD)
	tween.tween_property(afterimage, "scale", Vector3.ZERO, 0.12) \
			.set_ease(Tween.EASE_IN).set_trans(Tween.TRANS_BACK)
	tween.finished.connect(afterimage.queue_free)


## Mirror this player's held state to the host so the remote-player copy's
## hand slot shows/clears the same item (e.g. the filled cup the host gave
## this player must disappear from its hand when the cup is dropped).
func _sync_held_to_host(item_type: int, data: Dictionary) -> void:
	if _player == null or not _player.is_multiplayer_authority():
		return
	if not multiplayer.has_multiplayer_peer() or multiplayer.is_server():
		return
	var snapshot := WorldSync.rpc_safe_dict(data)
	if _last_synced_type == item_type and _last_synced_data == snapshot:
		return
	_last_synced_type = item_type
	_last_synced_data = snapshot.duplicate(true)
	WorldSync.request_held_item_sync(item_type, snapshot)


func get_save_data() -> Dictionary:
	var data := held_item_data.duplicate(true)
	# Client-only in-flight deposit reservation; never persist or mirror it.
	data.erase("deposit_pending")
	if held_item == HeldItem.CONTAINER and data.get("container_type", "") == "pitcher":
		if _player != null and _player.placement != null and is_instance_valid(_held_mesh):
			data["saved_recipe"] = _player.placement._live_held_pitcher_recipe().duplicate(true)
	return data


@rpc("any_peer", "reliable")
func restore_saved_inventory(item_type: int, data: Dictionary) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 1 and (sender != 0 or not WorldSync.is_host()):
		return
	if _player == null or not _player.is_multiplayer_authority():
		return
	await get_tree().physics_frame
	var source: Node3D = null
	for attempt in range(300):
		if not is_instance_valid(_player):
			return
		source = WorldSync.find_node_by_net_id(int(data.get("recovery_source", -1))) as Node3D
		if not WorldSync.is_snapshot_applying() \
				and (not data.get("source_retained", false) or is_instance_valid(source)) \
				and _player.assigned_stand != null:
			break
		await get_tree().process_frame
	if data.get("source_retained", false) and not is_instance_valid(source):
		return
	# The 300-frame wait can time out with no stand assigned yet.
	if _player.assigned_stand == null or not is_instance_valid(_player.assigned_stand):
		return
	data["box_stand_owner"] = _player.assigned_stand.name
	data["stand_name"] = _player.assigned_stand.name
	match item_type:
		HeldItem.CONTAINER:
			var ctype: String = data.get("container_type", "")
			if ctype == "workstation" and _player.placement._workstation_scene == null:
				_player.placement._workstation_scene = load("res://scenes/stand/workstation.tscn")
			_player.placement.hold_container(
				ctype, float(data.get("saved_amount", 0.0)), int(data.get("saved_count", 0)),
				bool(data.get("has_liquid", false)), data.get("saved_recipe", { }),
				bool(data.get("from_delivery_box", false)), data,
			)
			if is_instance_valid(source):
				held_item_data["source_node"] = source
				held_item_data["source_parent"] = source.get_parent()
				held_item_data["source_original_transform"] = source.global_transform
				var attached: Array[Dictionary] = []
				for child in source.get_children():
					if child.is_in_group("container"):
						attached.append({"name": child.name, "net_id": WorldSync.get_net_id(child)})
				held_item_data["workstation_attached_items"] = attached
				for child in [source] + source.find_children("*", "Node3D", true, false):
					if "stand_owner" in child:
						child.stand_owner = _player.assigned_stand.name
				source.visible = false
				_player.placement._disable_physics(source)
		HeldItem.SUPPLY_BOX:
			var mesh := SUPPLY_BOX_SCENE.instantiate() as SupplyBox
			mesh.is_hand_mesh = true
			mesh.quantity = float(data.get("amount", 1.0))
			mesh.is_equipment = bool(data.get("is_equipment", false))
			mesh.equipment_type = str(data.get("equipment_type", ""))
			mesh.ingredient_type = str(data.get("ingredient_type", "lemon"))
			mesh.scale = Vector3.ONE * (0.05 / 0.3)
			set_held(item_type, data, mesh)
		HeldItem.CUP_EMPTY, HeldItem.CUP_FILLED:
			var recipe: Dictionary = data.get("recipe", { })
			set_held(item_type, data, Cup.make_hand_mesh(
				item_type == HeldItem.CUP_FILLED, recipe.get("color", Color.WHITE),
			))
		HeldItem.TRASH:
			make_held_trash(float(data.get("trash_value", 0.0)), str(data.get("trash_type", "")))


func _apply_hand_offset(item_type: int, data: Dictionary) -> void:
	if _held_mesh == null:
		return
	var offset := Vector3.ZERO
	match item_type:
		HeldItem.SUPPLY_BOX:
			offset = Vector3(0.1, 0.1, 0.0)
		HeldItem.CONTAINER:
			var ctype: String = data.get("container_type", "")
			if ctype in ["fruit_bin", "sugar_bin", "ice_bin"]:
				offset = Vector3(0.05, 0.05, 0.0)
		HeldItem.TRASH:
			offset = Vector3(0.1, 0.1, 0.0)
	_held_mesh.position = offset


func update_held_amount(new_amount: float) -> void:
	held_item_data["amount"] = new_amount
	if _held_mesh:
		var mesh_inst := _held_mesh as SupplyBox
		if mesh_inst and mesh_inst.is_hand_mesh:
			mesh_inst.quantity = new_amount
		var qty_text := "×%.0f" % new_amount
		for fname in ["Front", "Back", "Left", "Right", "Top"]:
			var lbl := _held_mesh.get_node_or_null("Icons/QtyLabel_" + fname) as Label3D
			if lbl == null:
				lbl = _held_mesh.get_node_or_null("QtyLabel_" + fname) as Label3D
			if lbl:
				lbl.text = qty_text
	if _player == null or _player.is_multiplayer_authority():
		EventBus.held_item_changed.emit(int(held_item), held_item_data)
	if _player != null:
		_player.held_item_data = held_item_data
		_player.held_mesh = _held_mesh
	_sync_held_to_host(held_item, get_save_data())


func release_hand_mesh() -> Node3D:
	var mesh := _held_mesh
	_held_mesh = null
	if _player != null:
		_player.held_mesh = null
	return mesh


func clear_held() -> void:
	set_held(HeldItem.NONE, { })


func make_held_trash(
	refund: float,
	trash_type: String = "empty_box",
	hand_mesh: Node3D = null,
	stand_name: String = "",
) -> void:
	if stand_name == "" and _player != null:
		var stand: Node = _player.get("assigned_stand")
		if stand != null and is_instance_valid(stand):
			stand_name = stand.name
	var data := {
		"amount": 0.0,
		"is_trash": true,
		"trash_value": refund,
		"trash_type": trash_type,
		"stand_name": stand_name,
	}
	if hand_mesh == null:
		var box_inst: SupplyBox = SUPPLY_BOX_SCENE.instantiate() as SupplyBox
		box_inst.is_hand_mesh = true
		box_inst.quantity = 0.0
		box_inst.ingredient_type = "trash"
		box_inst.scale = Vector3.ONE * (0.05 / 0.3)
		var phys := box_inst.get_node_or_null("Physics") as StaticBody3D
		if phys:
			phys.collision_layer = 0
			phys.collision_mask = 0
		hand_mesh = box_inst
	set_held(HeldItem.TRASH, data, hand_mesh)


func _process(_delta: float) -> void:
	# Safety net: if the inventory thinks the hand is empty but a mesh is still
	# attached, something leaked (often from a desynced pickup). Clean it up so
	# other players don't see a phantom held item.
	# Only run for the player we actually control; remote players' meshes are
	# replicated by the multiplayer spawner, and the owning peer must clear them.
	if _player == null or not _player.is_multiplayer_authority():
		return
	if held_item != HeldItem.NONE and not WorldSync.is_host():
		_sync_held_to_host(held_item, get_save_data())
	if held_item != HeldItem.NONE or _held_mesh != null:
		return
	var slot := _player.hand_slot
	if slot == null:
		return
	for child in slot.get_children():
		child.queue_free()
