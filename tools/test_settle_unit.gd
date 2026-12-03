extends SceneTree

func _init() -> void:
	call_deferred("run")

func run() -> void:
	var world_root := Node3D.new()
	root.add_child(world_root)

	var table := StaticBody3D.new()
	table.add_to_group("placement_surface")
	var tshape := CollisionShape3D.new()
	var tbox := BoxShape3D.new()
	tbox.size = Vector3(2, 0.05, 1)
	tshape.shape = tbox
	table.add_child(tshape)
	world_root.add_child(table)
	table.global_position = Vector3(0, 1.0, 0)

	var pitcher_scene: PackedScene = load("res://scenes/objects/pitcher.tscn")
	var item: Node3D = pitcher_scene.instantiate()
	item.add_to_group("container")
	world_root.add_child(item)
	item.scale = Vector3.ONE * 0.1008
	# table top at 1.025; float the pitcher so its bottom is ~0.2 above
	item.global_position = Vector3(0, 1.2, 0)

	await physics_frame
	await physics_frame
	var before: float = item.global_position.y
	root.get_node("SaveManager")._settle_resting_containers(world_root)
	for i in range(6):
		await physics_frame
	var after: float = item.global_position.y
	print("SETTLE-TEST before=%.4f after=%.4f delta=%.4f" % [before, after, before - after])
	# pitcher must not sink below the table top either
	if before - after > 0.1 and after > 0.9:
		print("SETTLE-TEST PASS")
	else:
		print("SETTLE-TEST FAIL")
	quit(0)
