extends SceneTree
func _initialize() -> void:
	call_deferred("_run")
func _run() -> void:
	var sc: PackedScene = load("res://scenes/npc/duck.glb")
	var inst = sc.instantiate()
	root.add_child(inst)
	await process_frame
	for m in inst.find_children("*", "MeshInstance3D", true, false):
		var aabb: AABB = m.get_aabb()
		print("MESH ", m.name, " aabb=", aabb, " pos=", m.position)
		# world-space bounds via transform chain
		var gaabb: AABB = m.get_global_transform() * aabb
		print("  global aabb=", gaabb, " bottom_y=", gaabb.position.y, " top_y=", gaabb.end.y)
	quit()
