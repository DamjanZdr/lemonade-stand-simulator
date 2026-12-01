extends SceneTree

## Regression: the delivery truck resolves its route markers during the
## main scene's ready cascade via get_tree().current_scene — so the boot
## must assign current_scene BEFORE adding the scene (the loading screen
## overlay does exactly that). This test mimics the fixed boot order and
## drives the full order -> checkout -> drive chain.

var failures := 0


func _initialize() -> void:
	call_deferred("_run")


func check(condition: bool, label: String) -> void:
	if condition:
		print("PASS: ", label)
	else:
		failures += 1
		print("FAIL: ", label)


func _run() -> void:
	root.get_node("AchievementManager").set_script(load("res://tools/achievement_test_harness.gd"))
	var packed := load("res://scenes/main.tscn") as PackedScene
	var inst := packed.instantiate()
	# Same order as loading_screen._spawn_main: add first, assign after —
	# the property refuses nodes not yet in the tree.
	root.add_child(inst)
	current_scene = inst
	for i in range(5):
		await process_frame
	inst.call("_setup_world_systems")
	# The save restore sweep (despawn_all_spawned) runs deferred over the
	# frames after setup and kills anything spawned in that window — in a
	# real game orders arrive minutes later, so the test waits it out.
	for i in range(40):
		await process_frame
	var truck := inst.find_child("DeliveryTruck", true, false)
	check(truck != null, "truck exists in world")
	if truck == null:
		print("failures: ", failures)
		quit()
		return
	# Boot-time resolution can't work (current_scene isn't the world during
	# the cascade) — the lazy retry in start_delivery must heal it instead.
	var deliv := inst.get_node_or_null("DeliverySystem")
	print("[DBG] delivery system: ", deliv, " stand=", deliv.get("_stand_name") if deliv else "?", " grid=", deliv.get("_grid") if deliv else "?")
	print("[DBG] setup done flag: ", inst.get("_world_setup_done"))
	var bus := root.get_node("EventBus")
	bus.equipment_order_placed.emit("pitcher", "StandUnit")
	for i in range(4):
		await process_frame
	var batched: Array = deliv.get("_batched_boxes")
	var alive := false
	for b in batched:
		if is_instance_valid(b) and b.is_inside_tree():
			alive = true
	check(alive, "order spawns a box on the truck")
	bus.checkout_completed.emit("StandUnit")
	for i in range(30):
		await process_frame
	check(truck.get("_state") != "idle", "truck leaves idle after checkout")
	check(truck.visible, "truck visible while driving")
	print("failures: ", failures)
	quit()
