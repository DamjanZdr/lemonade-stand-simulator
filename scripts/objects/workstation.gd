class_name Workstation
extends Interactable
## A placeable/movable table surface that other equipment can sit on.


func _ready() -> void:
	add_to_group("container")
	Pickupable.setup_for_container(self, "workstation")


func get_hint(_player: Node) -> String:
	return "Table"


const SUPPORT_EDGE_MARGIN := 0.05
const SUPPORT_BELOW_MARGIN := 0.15
const SUPPORT_ABOVE_MARGIN := 0.85


func _get_tabletop_local_bounds() -> Dictionary:
	var prep := get_node_or_null("PrepTable") as Node3D
	var col := prep.get_node_or_null("Col") as CollisionShape3D if prep != null else null
	if prep != null and col != null and col.shape is BoxShape3D:
		var size: Vector3 = (col.shape as BoxShape3D).size
		var center: Vector3 = prep.position + col.position
		return {
			"center": center,
			"half_x": size.x * 0.5,
			"half_z": size.z * 0.5,
			"top_y": center.y + size.y * 0.5,
		}
	return {
		"center": Vector3(0.0, 0.79012, 0.002023),
		"half_x": 0.8,
		"half_z": 0.79895,
		"top_y": 0.8531,
	}


func supports_item(item: Node3D) -> bool:
	if item == null or item == self:
		return false
	if is_ancestor_of(item):
		return true
	var local := to_local(item.global_position)
	var bounds := _get_tabletop_local_bounds()
	var center: Vector3 = bounds["center"]
	var half_x: float = bounds["half_x"] + SUPPORT_EDGE_MARGIN
	var half_z: float = bounds["half_z"] + SUPPORT_EDGE_MARGIN
	var top_y: float = bounds["top_y"]
	return (
		local.y >= top_y - SUPPORT_BELOW_MARGIN
		and local.y <= top_y + SUPPORT_ABOVE_MARGIN
		and absf(local.x - center.x) <= half_x
		and absf(local.z - center.z) <= half_z
	)


func nearest_access_marker(from: Vector3) -> Marker3D:
	var best: Marker3D = null
	var best_distance := INF
	for marker_name in ["1", "2", "3", "4"]:
		var marker := get_node_or_null(marker_name) as Marker3D
		if marker == null:
			continue
		var distance := Vector2(
			marker.global_position.x - from.x,
			marker.global_position.z - from.z,
		).length_squared()
		if distance < best_distance:
			best = marker
			best_distance = distance
	return best


## True when a container is sitting on this table — either already
## reparented to it (after a pickup) or resting on its surface in the
## world. Items placed on a table live as world siblings, so children
## alone don't tell the story. Bounds mirror _attach_items_to_workstation.
func has_items_on() -> bool:
	for child in get_children():
		if child.is_in_group("container"):
			return true
	for item in get_tree().get_nodes_in_group("container"):
		if item == self or item is Workstation or not item is Node3D:
			continue
		var parent := (item as Node).get_parent()
		if parent == null:
			continue
		if parent != get_tree().current_scene and parent.name != "WorldObjects":
			continue
		if supports_item(item as Node3D):
			return true
	return false
