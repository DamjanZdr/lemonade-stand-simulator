class_name Cup
extends Interactable
## A single paper cup. Starts EMPTY; becomes FILLED when the pitcher pours into it.
## Player picks it up and hands it to the customer at the counter.

const CUP_GLB: PackedScene = preload("res://assets/models/props/cup.glb")

enum CupState {
	EMPTY,
	FILLED,
}

var state: CupState = CupState.EMPTY
var recipe: Dictionary = { }
var fill_color: Color = Color(1.0, 0.9, 0.3, 1.0)

@onready var model: Node3D = $Model
@onready var physics: StaticBody3D = $Physics

var _cup_fill_mesh: Node = null


func _ready() -> void:
	_cup_fill_mesh = model.find_child("Fill", true, false)
	_refresh_fill_visibility()
	# fill_color may already have been set via spawn state before _ready —
	# without this the Fill mesh keeps the GLB's default yellow material.
	apply_fill_color()
	_setup_pickupable()


func _setup_pickupable() -> void:
	var pickupable := Pickupable.new()
	pickupable.name = "Pickupable"
	pickupable.held_item_type = HeldItem.CUP_FILLED if state == CupState.FILLED else HeldItem.CUP_EMPTY
	pickupable.can_pickup_callback = func(player: Node) -> bool:
		var p := player as Player
		return p != null and p.held_item == HeldItem.NONE
	pickupable.get_hand_mesh_callback = func() -> Node3D:
		return _make_hand_mesh(state == CupState.FILLED)
	pickupable.pick_up_callback = func(player: Node) -> Dictionary:
		var p := player as Player
		if p == null or p.held_item != HeldItem.NONE:
			return { }
		# Play the afterimage while the model is still visible: the shrink
		# skips meshes that are hidden in the tree.
		p.inventory.play_pickup_source(self)
		physics.collision_layer = 0
		model.visible = false
		match state:
			CupState.EMPTY:
				p.inventory.set_held(HeldItem.CUP_EMPTY, { }, _make_hand_mesh(false))
			CupState.FILLED:
				p.inventory.set_held(
					HeldItem.CUP_FILLED,
					{ "recipe": recipe },
					_make_hand_mesh(true),
				)
				AudioManager.play_sfx("fill_up_cup", global_position)
		_despawn_networked()
		return { }
	add_child(pickupable)


## Restore full state from a snapshot/save — used by WorldSync and
## SaveManager so they don't reach into private refresh helpers.
func restore_state(cup_state: int, cup_recipe: Dictionary, color: Color) -> void:
	state = cup_state as CupState
	recipe = cup_recipe.duplicate(true)
	fill_color = color
	_refresh_fill_visibility()
	apply_fill_color()


func fill(recipe_snapshot: Dictionary) -> void:
	state = CupState.FILLED
	recipe = recipe_snapshot
	fill_color = recipe_snapshot.get("color", fill_color)
	_refresh_fill_visibility()
	apply_fill_color()


func interact(player: Node) -> void:
	var pickupable := get_node_or_null("Pickupable") as Pickupable
	if pickupable != null:
		pickupable.pick_up(player)
		return
	# Fallback old path if the component is missing.
	_pick_up_player(player)


func _pick_up_player(player: Node) -> void:
	var p := player as Player
	if p == null or p.held_item != HeldItem.NONE:
		return
	p.inventory.play_pickup_source(self)
	match state:
		CupState.EMPTY:
			physics.collision_layer = 0
			model.visible = false
			p.inventory.set_held(HeldItem.CUP_EMPTY, { }, _make_hand_mesh(false))
		CupState.FILLED:
			physics.collision_layer = 0
			model.visible = false
			p.inventory.set_held(HeldItem.CUP_FILLED, { "recipe": recipe }, _make_hand_mesh(true))
			AudioManager.play_sfx("fill_up_cup", global_position)
	_despawn_networked()


## Despawn this cup on all peers via WorldSync (host authority). Falls back
## to queue_free() for cups that weren't spawned through WorldSync (e.g.
## scene-default cups or testing instances).
func _despawn_networked() -> void:
	if WorldSync.get_net_id(self) != -1:
		var is_client := not WorldSync.is_host()
		if is_client:
			# Contested pickup (a teammate grabbed it first): the host rejects
			# the despawn and _confirm_pickup_despawn clears the predicted
			# hand cup instead of leaving a duplicate.
			var p := WorldSync.get_local_player()
			if p != null:
				p.held_item_data["pickup_pending"] = true
		WorldSync.request_despawn(self, is_client)
		# Remove the local copy immediately so it can't be interacted
		# with or duplicated while waiting for the host's despawn RPC.
		# queue_free() first so tree_exited sees is_queued_for_deletion()
		# and WorldSync drops the net_id registration with the node.
		queue_free()
		var parent := get_parent()
		if parent != null:
			parent.remove_child(self)
	else:
		queue_free()


func get_hint(player: Node) -> String:
	var p := player as Player
	if p == null or p.held_item != HeldItem.NONE:
		return ""
	if state == CupState.FILLED:
		# Show the pitcher recipe this cup was poured from so cups from
		# different batches aren't mixed up. Recipe is shown above the
		# action line in brackets, matching the pitcher tooltip style.
		return tr("[%s]\nCup | LMB: pick up") % _recipe_string()
	return "Cup | LMB: pick up empty cup"


func _recipe_string() -> String:
	var parts: Array[String] = []
	var fc := int(recipe.get("fruit_count", 0.0))
	var ft := str(recipe.get("fruit_type", ""))
	var sg := int(recipe.get("sugar", 0.0))
	var ic := int(recipe.get("ice", 0.0))
	if fc > 0 and ft != "":
		parts.append("%s %s" % [str(fc), tr(ft.capitalize())])
	if sg > 0:
		parts.append("%s %s" % [str(sg), tr("sugar")])
	if ic > 0:
		parts.append("%s %s" % [str(ic), tr("ice")])
	if parts.is_empty():
		return tr("Just water") if float(recipe.get("water", 0.0)) > 0.0 else tr("unknown")
	return " · ".join(parts)


func _refresh_fill_visibility() -> void:
	if _cup_fill_mesh:
		_cup_fill_mesh.visible = (state == CupState.FILLED)


static func make_hand_mesh(filled: bool, color: Color = Color(1.0, 0.9, 0.3, 1.0)) -> Node3D:
	var inst := CUP_GLB.instantiate() as Node3D
	inst.scale = Vector3.ONE * 0.05
	var fill_node := inst.find_child("Fill", true, false)
	if fill_node:
		fill_node.visible = filled
		if filled:
			_apply_fill_color_to_node(fill_node, color)
	return inst


static func _apply_fill_color_to_node(node: Node, color: Color) -> void:
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		if mi.mesh != null:
			var base_mat := mi.mesh.surface_get_material(0)
			if base_mat != null:
				var mat := base_mat.duplicate() as StandardMaterial3D
				mat.albedo_color = color
				mi.material_override = mat
				return
	# If the node itself isn't a MeshInstance3D, search its children
	for child in node.get_children(true):
		if child is MeshInstance3D:
			var mi := child as MeshInstance3D
			if mi.mesh != null:
				var base_mat := mi.mesh.surface_get_material(0)
				if base_mat != null:
					var mat := base_mat.duplicate() as StandardMaterial3D
					mat.albedo_color = color
					mi.material_override = mat


func apply_fill_color() -> void:
	if _cup_fill_mesh == null:
		return
	_apply_fill_color_to_node(_cup_fill_mesh, fill_color)


func _make_hand_mesh(filled: bool) -> Node3D:
	return Cup.make_hand_mesh(filled, fill_color)
