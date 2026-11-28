extends SceneTree
func _walk(n: Node, depth: int) -> void:
	print("  ".repeat(depth), n.get_class(), " name=", n.name)
	for c in n.get_children():
		_walk(c, depth + 1)
func _initialize() -> void:
	call_deferred("_run")
func _run() -> void:
	var sc: PackedScene = load("res://scenes/npc/duck.glb")
	var inst = sc.instantiate()
	_walk(inst, 0)
	var aps := inst.find_children("*", "AnimationPlayer", true, false)
	for ap in aps:
		print("ANIMS in ", ap.name, ": ", ap.get_animation_list())
	quit()
