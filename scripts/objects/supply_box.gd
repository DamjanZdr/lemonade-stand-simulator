class_name SupplyBox
extends Interactable
## Runtime-spawned by DeliverySystem. Player picks it up and deposits into the matching bin,
## or — for equipment — places it like a container.

@export var ingredient_type: String = "lemon"
@export var quantity: float = 10.0
@export var is_equipment: bool = false
@export var equipment_type: String = ""
@export var is_trash_box: bool = false
@export var trash_value: float = 0.0
@export var trash_type: String = "empty_box"

var is_hand_mesh: bool = false

@onready var physics: StaticBody3D = get_node_or_null("Physics") as StaticBody3D
@onready var label: Label3D = get_node_or_null("Label") as Label3D
@onready var collision_shape: CollisionShape3D = (
	get_node_or_null("Physics/CollisionShape3D") as CollisionShape3D
)

# Cached icon/label nodes per face for _process
var _face_icons: Array[Sprite3D] = []
var _face_labels: Array[Label3D] = []
const _FACE_NAMES := ["Front", "Back", "Left", "Right", "Top"]
const _FACE_NORMALS: Array[Vector3] = [
	Vector3(0, 0, -1),
	Vector3(0, 0, 1),
	Vector3(-1, 0, 0),
	Vector3(1, 0, 0),
	Vector3(0, 1, 0),
]
const _ICON_UPDATE_INTERVAL: float = 0.25
const _ICON_MAX_DISTANCE_SQUARED: float = 2500.0
var _icon_update_timer: float = 0.0
var _cam: Camera3D = null
var _has_icon: bool = false
var _show_qty: bool = false

# Per-instance metrics (updated by update_metrics()). Defaults match
# the actual computed values from the box mesh AABB (box child at scale
# 0.3, mesh AABB -1.26..0.823 in Y → -0.378..0.247 in root space).
var stack_height: float = 0.487
var bottom_offset: float = 0.24
var stack_radius: float = 0.15
var box_aabb: AABB = AABB(Vector3(-0.378, -0.24, -0.3), Vector3(0.756, 0.487, 0.6))

# Static defaults for ground placement when no specific box instance is
# available (e.g. placing a held box on the floor).
const DEFAULT_BOTTOM_OFFSET: float = 0.24
const DEFAULT_STACK_HEIGHT: float = 0.487

# --- Icon system ---
const INGREDIENT_ICONS: Dictionary = {
	"lemon": "res://assets/textures/ui/products/lemon.png",
	"raspberry": "res://assets/textures/ui/products/raspberry.png",
	"strawberry": "res://assets/textures/ui/products/strawberry.png",
	"blueberry": "res://assets/textures/ui/products/blueberry.png",
	"peach": "res://assets/textures/ui/products/peach.png",
	"watermelon": "res://assets/textures/ui/products/watermelon.png",
	"sugar": "res://assets/textures/ui/products/sugar.png",
	"ice": "res://assets/textures/ui/products/ice.png",
	"cups": "res://assets/textures/ui/products/cup.png",
	"water": "res://assets/textures/ui/products/water jug.png",
	"fruit_bin": "res://assets/textures/ui/products/crate.png",
	"sugar_bin": "res://assets/textures/ui/products/sugar bin.png",
	"ice_bin": "res://assets/textures/ui/products/ice bucket.png",
	"pitcher": "res://assets/textures/ui/products/pitcher.png",
	"press": "res://assets/textures/ui/products/press.png",
	"workstation": "res://assets/textures/ui/products/table.png",
	"cup_tray": "res://assets/textures/ui/products/cup.png",
	"lemonader": "res://assets/textures/ui/products/squeeze-e-z.png",
	"fruitomatic": "res://assets/textures/ui/products/fruit-o-matic.png",
	"trash": "res://assets/textures/ui/products/trashcan.png",
}
const ICON_SIZE := 128
static var texture_cache: Dictionary = { }


static func pre_render_all() -> void:
	for itype in INGREDIENT_ICONS.keys():
		if not texture_cache.has(itype):
			var path: String = INGREDIENT_ICONS[itype]
			if ResourceLoader.exists(path):
				texture_cache[itype] = load(path) as Texture2D


func _ready() -> void:
	_icon_update_timer = randf() * _ICON_UPDATE_INTERVAL
	_cache_face_nodes()
	if is_hand_mesh:
		_apply_tint()
		if label:
			label.no_depth_test = false
			label.alpha_cut = 1
			label.outline_size = 0
		var top_icon_node := get_node_or_null("IconSprite_Top") as Sprite3D
		if top_icon_node:
			top_icon_node.no_depth_test = false
			top_icon_node.shaded = false
			top_icon_node.alpha_cut = 1
		if not is_equipment:
			_setup_icon()
		else:
			_setup_equipment_icon()
		set_process(false)
		return
	update_metrics()
	add_to_group("supply_box")
	_apply_tint()
	if is_equipment:
		_setup_equipment_icon()
	else:
		_setup_icon()
	_setup_pickupable()


func _setup_pickupable() -> void:
	var pickupable := Pickupable.new()
	pickupable.name = "Pickupable"
	pickupable.held_item_type = HeldItem.SUPPLY_BOX
	pickupable.can_pickup_callback = func(player: Node) -> bool:
		var p := player as Player
		return p != null and p.held_item == HeldItem.NONE
	pickupable.get_hand_mesh_callback = func() -> Node3D:
		return _make_hand_mesh()
	pickupable.pick_up_callback = func(player: Node) -> Dictionary:
		_pick_up_player(player)
		return { }
	add_child(pickupable)


func _pick_up_player(player: Node) -> void:
	var p := player as Player
	if p == null or p.held_item != HeldItem.NONE:
		return
	# Transfer box ownership to the picking player's stand.
	if p.assigned_stand != null and is_instance_valid(p.assigned_stand):
		stand_owner = p.assigned_stand.name
	elif p.assigned_stand_name != "":
		stand_owner = p.assigned_stand_name
	GameLog.log("[SupplyBox] pick_up name=%s is_host=%s" % [name, WorldSync.is_host()])
	# Release the delivery-grid slot immediately on this peer as a local
	# prediction on clients (the host releases and broadcasts authoritatively
	# in WorldSync.despawn_networked()), or authoritatively on the host.
	release_delivery_slot(self, WorldSync.is_host())

	# Determine what the player picks up BEFORE removing the local box.
	var hand_mesh: Node3D = _make_hand_mesh()
	if is_trash_box:
		p.inventory.make_held_trash(trash_value, trash_type, hand_mesh)
	elif is_equipment:
		var held_data := {
			"source": "delivery",
			"is_equipment": true,
			"equipment_type": equipment_type,
			"box_stand_owner": stand_owner,
		}
		p.inventory.set_held(HeldItem.SUPPLY_BOX, held_data, hand_mesh)
	else:
		var held_data := {
			"ingredient_type": ingredient_type,
			"amount": quantity,
			"source": "delivery",
			"box_stand_owner": stand_owner,
		}
		p.inventory.set_held(HeldItem.SUPPLY_BOX, held_data, hand_mesh)

	if not WorldSync.is_host():
		p.held_item_data["pickup_pending"] = true
	AudioManager.play_sfx("pick_up_box", global_position)
	# Request the despawn BEFORE removing locally so WorldSync can read
	# the original parent path and name.
	WorldSync.request_despawn(self, not WorldSync.is_host())
	# On clients, remove the local box immediately so it can't be interacted
	# with or duplicated while waiting for the host's despawn RPC. On the
	# host, let WorldSync.despawn_networked() broadcast the removal and free
	# the node authoritatively so the despawn RPC can still resolve the object.
	if not WorldSync.is_host():
		# queue_free() first so tree_exited sees is_queued_for_deletion() and
		# WorldSync drops the net_id registration alongside the node.
		queue_free()
		var parent := get_parent()
		if parent != null:
			parent.remove_child(self)


func _cache_face_nodes() -> void:
	_face_icons.clear()
	_face_labels.clear()
	for fname in _FACE_NAMES:
		var icon := get_node_or_null("Icons/IconSprite_" + fname) as Sprite3D
		if icon == null:
			icon = get_node_or_null("IconSprite_" + fname) as Sprite3D
		_face_icons.append(icon)
		var lbl := get_node_or_null("Icons/QtyLabel_" + fname) as Label3D
		if lbl == null:
			lbl = get_node_or_null("QtyLabel_" + fname) as Label3D
		_face_labels.append(lbl)


func _process(delta: float) -> void:
	_icon_update_timer += delta
	if _icon_update_timer < _ICON_UPDATE_INTERVAL:
		return
	_icon_update_timer = 0.0
	var current_cam := get_viewport().get_camera_3d()
	if current_cam != _cam:
		_cam = current_cam
	if _cam == null:
		return
	if _cam.global_position.distance_squared_to(global_position) > _ICON_MAX_DISTANCE_SQUARED:
		for icon in _face_icons:
			if icon != null:
				icon.visible = false
		for face_label in _face_labels:
			if face_label != null:
				face_label.visible = false
		return
	var to_cam := (_cam.global_position - global_position).normalized()
	for i in range(_FACE_NAMES.size()):
		var world_normal: Vector3 = (global_transform.basis * _FACE_NORMALS[i]).normalized()
		var facing: bool = world_normal.dot(to_cam) > 0.0
		var icon := _face_icons[i]
		if icon != null:
			icon.visible = _has_icon and facing
		var lbl := _face_labels[i]
		if lbl != null:
			lbl.visible = _show_qty and facing


static func _make_icon_texture(itype: String) -> Texture2D:
	if texture_cache.has(itype):
		return texture_cache[itype] as Texture2D
	var path: String = INGREDIENT_ICONS.get(itype, "")
	print(
		"[SupplyBox] _make_icon_texture for '",
		itype,
		"' path='",
		path,
		"' exists=",
		ResourceLoader.exists(path),
	)
	if path != "" and ResourceLoader.exists(path):
		var tex := load(path) as Texture2D
		print("[SupplyBox] loaded texture: ", tex)
		texture_cache[itype] = tex
		return tex
	print("[SupplyBox] FAILED to load icon for '", itype, "'")
	return null


func _setup_equipment_icon() -> void:
	_has_icon = INGREDIENT_ICONS.has(equipment_type)
	_show_qty = true
	var label_text := HeldItem.container_name(equipment_type)
	for i in range(_FACE_NAMES.size()):
		var fname: String = _FACE_NAMES[i]
		var icon_node := _face_icons[i]
		if icon_node != null:
			if fname == "Top" and not is_hand_mesh:
				icon_node.visible = false
			elif not _has_icon:
				icon_node.visible = false
			else:
				icon_node.no_depth_test = false
				icon_node.shaded = false
				icon_node.alpha_cut = 1
				if not texture_cache.has(equipment_type):
					texture_cache[equipment_type] = _make_icon_texture(equipment_type)
				if texture_cache.has(equipment_type):
					icon_node.texture = texture_cache[equipment_type] as Texture2D
		var label_node := _face_labels[i]
		if label_node != null:
			# Opt out of label_style.gd's always-in-front enforcement.
			# Without this, reparenting the box (e.g. delivery transfer
			# from truck grid to world) re-fires node_added and resets
			# no_depth_test to true, making labels show through boxes.
			label_node.set_meta("no_depth_override", true)
			label_node.no_depth_test = false
			label_node.alpha_cut = 1
			label_node.outline_size = 0
			label_node.render_priority = -1
			label_node.text = label_text


func _setup_icon() -> void:
	var qty_text := "×%.0f" % quantity if ingredient_type != "trash" else ""
	_has_icon = (
		INGREDIENT_ICONS.has(ingredient_type) and (quantity > 0.0 or ingredient_type == "trash")
	)
	_show_qty = ingredient_type != "trash"
	for i in range(_FACE_NAMES.size()):
		var fname: String = _FACE_NAMES[i]
		var icon_node := _face_icons[i]
		if icon_node != null:
			if fname == "Top" and not is_hand_mesh:
				icon_node.visible = false
			elif not _has_icon:
				icon_node.visible = false
			else:
				icon_node.no_depth_test = false
				icon_node.shaded = false
				icon_node.alpha_cut = 1
				if not texture_cache.has(ingredient_type):
					texture_cache[ingredient_type] = _make_icon_texture(ingredient_type)
				if texture_cache.has(ingredient_type):
					icon_node.texture = texture_cache[ingredient_type] as Texture2D
		var label_node := _face_labels[i]
		if label_node != null:
			# Opt out of label_style.gd's always-in-front enforcement.
			# Without this, reparenting the box (e.g. delivery transfer
			# from truck grid to world) re-fires node_added and resets
			# no_depth_test to true, making labels show through boxes.
			label_node.set_meta("no_depth_override", true)
			label_node.no_depth_test = false
			label_node.alpha_cut = 1
			label_node.outline_size = 0
			label_node.render_priority = -1
			label_node.text = qty_text


## Converts this box into an empty trash box and refreshes its
## icon/labels. Used by the day-end ice melt — a melted ice crate
## becomes worthless cardboard.
func become_empty_trash_box() -> void:
	is_trash_box = true
	ingredient_type = "trash"
	quantity = 0.0
	trash_type = "empty_box"
	trash_value = Balancing.TRASH_REFUND_EMPTY_BOX
	_setup_icon()


func interact(player: Node) -> void:
	# Unified pickup path: delegate to the Pickupable component.
	var pickupable := get_node_or_null("Pickupable") as Pickupable
	if pickupable != null:
		pickupable.pick_up(player)
		return
	# Fallback old path if the component is missing.
	_pick_up_player(player)


## Static method: find all supply boxes above the given world position
## and animate them falling down by one stack height. Called locally
## on the host and via RPC on clients when a box is picked up.
static func make_boxes_above_pos_fall(box_pos: Vector3) -> void:
	var above: Array[SupplyBox] = []
	for node in Engine.get_main_loop().get_nodes_in_group("supply_box"):
		if not is_instance_valid(node):
			continue
		var box := node as SupplyBox
		if box == null:
			continue
		var dx := absf(box.global_position.x - box_pos.x)
		var dz := absf(box.global_position.z - box_pos.z)
		if dx < box.stack_radius and dz < box.stack_radius and _settled_y(box) > box_pos.y:
			above.append(box)
	if above.is_empty():
		return
	# Sort by Y ascending so we animate from bottom to top
	above.sort_custom(
		func(a: SupplyBox, b: SupplyBox) -> bool:
			return _settled_y(a) < _settled_y(b),
	)
	for box in above:
		# A box still falling from an earlier pickup must drop one more level
		# from where it was GOING, not from its mid-tween height — otherwise
		# two quick pickups leave the upper boxes floating.
		var target_y := _settled_y(box) - box.stack_height
		var running: Variant = box.get_meta("_fall_tween", null)
		if running is Tween and (running as Tween).is_valid():
			(running as Tween).kill()
		box.set_meta("fall_target_y", target_y)
		var tween := box.create_tween()
		box.set_meta("_fall_tween", tween)
		tween.tween_property(box, "global_position:y", target_y, 0.25) \
				.set_trans(Tween.TRANS_BOUNCE).set_ease(Tween.EASE_OUT)
		tween.finished.connect(
			func():
				box.remove_meta("fall_target_y")
				box.remove_meta("_fall_tween")
				AudioManager.play_sfx("box_drop", box.global_position),
		)


## Where a box will rest: its pending fall target while a fall tween runs.
static func _settled_y(box: SupplyBox) -> float:
	return float(box.get_meta("fall_target_y", box.global_position.y))


## Release the delivery-grid slot this box occupies, if any. Safe to call
## on any peer; the actual grid state is kept consistent by the host
## through WorldSync.despawn_networked().
static func release_delivery_slot(box: SupplyBox, sync: bool = true) -> void:
	if box == null or not is_instance_valid(box):
		return
	if box.get_meta("_delivery_slot_released", false):
		return
	if not box.has_meta("delivery_grid_path") or not box.has_meta("delivery_cell_idx"):
		return
	box.set_meta("_delivery_slot_released", true)
	var grid_path: NodePath = box.get_meta("delivery_grid_path")
	var grid := box.get_tree().current_scene.get_node_or_null(grid_path) as DeliveryGrid
	if grid != null:
		grid.release_slot_index(box.get_meta("delivery_cell_idx") as int, sync)


func interact_secondary(player: Node) -> void:
	interact(player)


func get_hint(player: Node) -> String:
	var p: Player = player as Player
	if p == null or p.held_item != HeldItem.NONE:
		return ""
	if is_trash_box:
		return "Trash Box | LMB: pick up"
	if is_equipment:
		return tr("Supply Box | LMB: pick up %s box") % HeldItem \
				.container_name(equipment_type) \
				.to_lower()
	if ingredient_type == "cups":
		return tr("Supply Box | LMB: pick up cup box (x%d cups)") % quantity
	return tr("Supply Box | LMB: pick up %s box (x%.0f)") % [tr(ingredient_type.capitalize()), quantity]


func _apply_tint() -> void:
	pass # GLB uses its own materials


func update_metrics() -> void:
	var box_node := find_child("box", true, false) as Node3D
	if box_node == null:
		push_warning("SupplyBox: no 'box' child found for metrics")
		return

	var aabb_local := AABB()
	var first := true
	for mi in _collect_mesh_instances(box_node):
		if not is_instance_valid(mi) or mi.mesh == null:
			continue
		var mesh_aabb: AABB = mi.mesh.get_aabb()
		var rel_xf := _get_relative_transform(mi, box_node)
		var min_c := Vector3(INF, INF, INF)
		var max_c := Vector3(-INF, -INF, -INF)
		for i in range(8):
			var corner := rel_xf * mesh_aabb.get_endpoint(i)
			min_c = min_c.min(corner)
			max_c = max_c.max(corner)
		var local_aabb := AABB(min_c, max_c - min_c)
		if first:
			aabb_local = local_aabb
			first = false
		else:
			aabb_local = aabb_local.merge(local_aabb)

	if first:
		return

	var min_c := Vector3(INF, INF, INF)
	var max_c := Vector3(-INF, -INF, -INF)
	for i in range(8):
		var corner := box_node.transform * aabb_local.get_endpoint(i)
		min_c = min_c.min(corner)
		max_c = max_c.max(corner)
	box_aabb = AABB(min_c, max_c - min_c)
	bottom_offset = -box_aabb.position.y
	stack_height = box_aabb.size.y
	stack_radius = maxf(0.15, max(box_aabb.size.x, box_aabb.size.z) * 0.25)

	var collision_shape_node := get_node_or_null("Physics/CollisionShape3D") as CollisionShape3D
	if collision_shape_node != null and collision_shape_node.shape is BoxShape3D:
		var box_shape: BoxShape3D = collision_shape_node.shape as BoxShape3D
		box_shape.size = box_aabb.size
		collision_shape_node.position.y = box_aabb.position.y + box_aabb.size.y * 0.5


static func _collect_mesh_instances(node: Node) -> Array[MeshInstance3D]:
	var result: Array[MeshInstance3D] = []
	if node is MeshInstance3D:
		result.append(node as MeshInstance3D)
	for child in node.get_children(true):
		if child is MeshInstance3D:
			result.append(child as MeshInstance3D)
		else:
			result.append_array(_collect_mesh_instances(child))
	return result


static func _get_relative_transform(node: Node3D, ancestor: Node3D) -> Transform3D:
	var xf := Transform3D.IDENTITY
	var current: Node3D = node
	while current != null and current != ancestor:
		xf = current.transform * xf
		current = current.get_parent() as Node3D
	return xf


func _tint_for_type(itype: String) -> Color:
	match itype:
		"lemon":
			return Color(1.0, 0.95, 0.1)
		"raspberry":
			return Color(0.9, 0.15, 0.35)
		"water":
			return Color(0.4, 0.7, 1.0)
		"sugar":
			return Color(0.98, 0.98, 0.98)
		"ice":
			return Color(0.7, 0.9, 1.0)
		"cups":
			return Color(0.95, 0.95, 0.95)
	return Color.WHITE


func _make_hand_mesh() -> Node3D:
	var hand_root := Node3D.new()
	for node_name in ["box", "Icons"]:
		var source := get_node_or_null(node_name)
		if source != null:
			hand_root.add_child(source.duplicate())
	hand_root.scale = Vector3.ONE * (0.05 / 0.3)
	return hand_root
