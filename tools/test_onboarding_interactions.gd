extends SceneTree

var failures := 0
var progress_notifications := 0


func _initialize() -> void:
	call_deferred("_run")


func check(condition: bool, label: String) -> void:
	if not condition:
		failures += 1
		print("FAIL: ", label)


func _run() -> void:
	root.get_node("AchievementManager").set_script(load("res://tools/achievement_test_harness.gd"))
	root.get_node("SaveManager").auto_save_enabled = false
	var world := Node3D.new()
	root.add_child(world)
	current_scene = world
	var stand: Node = load("res://tools/stand_access_test_harness.gd").new()
	stand.name = "OnboardingStand"
	world.add_child(stand)
	stand.add_to_group("stand")
	var onboarding := root.get_node("OnboardingManager")
	onboarding.initialize_stand(stand)
	await process_frame
	var hub: Node = load("res://scenes/ui/morning_hub.tscn").instantiate()
	world.add_child(hub)
	hub.show_morning_hub()
	hub.hide_morning_hub()
	await process_frame
	var stats: Node = hub.get("_stats_vbox")
	var original_stats: int = stats.get_child(0).get_instance_id()
	stand.onboarding_progress = onboarding.default_progress()
	stand.onboarding_progress.current_task_id = "ingredients"
	for ingredient in ["lemon", "sugar", "ice"]:
		onboarding.report(stand, "supply_ordered", { "type": ingredient })
	onboarding.stand_progress_changed.connect(
		func(_stand: Node, _progress: Dictionary): progress_notifications += 1
	)
	for ingredient in ["lemon", "sugar", "ice"]:
		for amount in range(10):
			root.get_node("EventBus").bin_amount_changed.emit(ingredient, float(amount + 1))
			onboarding.report(stand, "supply_deposited", { "type": ingredient, "amount": 1.0 })
			if amount < 9:
				var part: String = "10 lemons" if ingredient == "lemon" else "10 " + ingredient
				check(
					not stand.onboarding_progress.completed_parts.get(part, false),
					ingredient + " does not finish before ten deposits",
				)
			await process_frame
	print("30 DEPOSITS: notifications=", progress_notifications)
	check(stats.get_child(0).get_instance_id() == original_stats,
		"deposits do not rebuild hidden computer stock controls")
	check(stand.onboarding_progress.current_task_id == "claim_upgrade",
		"all thirty deposits complete ingredients")
	check(progress_notifications <= 60, "at most counter and task notifications per deposit")
	hub.show_morning_hub()
	check(stats.get_child(0).get_instance_id() != original_stats,
		"opening computer refreshes stock after hidden changes")
	hub.call("_show_tab", "shop")
	await process_frame
	var scroll: Node = hub.get("_shop_scroll")
	var shop_id: int = scroll.get_child(0).get_instance_id()
	onboarding.report(stand, "equipment_ordered", { "type": "pitcher" })
	await process_frame
	await process_frame
	check(scroll.get_child(0).get_instance_id() == shop_id,
		"purchase progress preserves existing shop cards")
	stand.onboarding_progress["progress"] = { "perfect_serves": { "lemon": 8 } }
	onboarding.report(stand, "claim_upgrade", { "branch": "fruit" })
	await process_frame
	await process_frame
	check(scroll.get_child(0).get_instance_id() != shop_id,
		"fruit claim refreshes visible shop locks")
	hub.hide_morning_hub()

	stand.onboarding_progress = onboarding.default_progress()
	stand.onboarding_progress.current_task_id = "equipment"
	for item in ["fruit_bin", "sugar_bin", "ice_bin"]:
		onboarding.report(stand, "equipment_ordered", { "type": item })
	check(stand.onboarding_progress.completed_parts.size() == 3,
		"three purchases cross off the three container names")
	check(stand.onboarding_progress.current_task_id == "equipment",
		"purchases alone do not finish equipment")
	for item in ["fruit_bin", "sugar_bin"]:
		onboarding.report(stand, "equipment_placed", { "type": item, "on_workstation": true })
	check(stand.onboarding_progress.current_task_id == "equipment",
		"two placements do not finish equipment")
	onboarding.report(stand, "equipment_placed", { "type": "ice_bin", "on_workstation": false })
	check(stand.onboarding_progress.current_task_id == "equipment",
		"off-workstation placement does not finish equipment")
	onboarding.report(stand, "equipment_placed", { "type": "ice_bin", "on_workstation": true })
	check(stand.onboarding_progress.current_task_id == "ingredients",
		"all three placements finish equipment")

	stand.onboarding_progress = onboarding.default_progress()
	stand.onboarding_progress.current_task_id = "workstation"
	for item in ["fruit_bin", "sugar_bin", "ice_bin"]:
		onboarding.report(stand, "equipment_ordered", { "type": item })
	onboarding.report(stand, "equipment_ordered", { "type": "workstation" })
	onboarding.report(stand, "equipment_placed", { "type": "workstation" })
	check(stand.onboarding_progress.current_task_id == "equipment"
		and stand.onboarding_progress.completed_parts.size() == 3,
		"entering equipment task replays earlier purchases")
	for migration in [
		["sugar", "a scoop of sugar", "a sugar cube"],
		["cups", "place it on your stand", "place at least one empty cup on your stand"],
		["fill_cup", "Fill a cup from the pitcher", "fill it from the pitcher"],
	]:
		var saved: Dictionary = onboarding.default_progress()
		saved.current_task_id = migration[0]
		saved.completed_parts[migration[1]] = true
		var restored: Dictionary = onboarding.call("_normalize", saved)
		check(restored.completed_parts.get(migration[2], false)
			and not restored.completed_parts.has(migration[1]),
			migration[0] + " preserves partial progress from old task text")

	var players := Node3D.new()
	players.name = "Players"
	world.add_child(players)
	var player: Node = load("res://scenes/player/player.tscn").instantiate()
	player.set_script(load("res://tools/local_player_test_actor.gd"))
	player.name = "1"
	player.process_mode = Node.PROCESS_MODE_DISABLED
	players.add_child(player)
	player.assigned_stand = stand
	player.assigned_stand_name = stand.name
	player.position = Vector3(2.0, 0.5, 0.0)
	player.inventory.set_held(root.get_node("HeldItem").CUP_FILLED, {
		"recipe": { "fruit_type": "lemon", "fruit_count": 1.0, "sugar": 1.0, "ice": 1.0 },
	})
	stand.onboarding_progress = onboarding.default_progress()
	stand.onboarding_progress.current_task_id = "first_serve"
	var customer: Node = load("res://scenes/customer/customer.tscn").instantiate()
	customer.stand = stand
	customer.order = { "lemon": 1 }
	customer.process_mode = Node.PROCESS_MODE_DISABLED
	world.add_child(customer)
	customer.state = customer.CustomerState.WAITING
	customer.request_serve(1, player.held_item_data.recipe)
	check(customer.get("_order_taken"), "held-cup click asks for order")
	check(customer.get("_engaged_player") == player, "held-cup click engages this player")
	check(customer.get("_is_rotating_to_face"), "held-cup click starts facing the player")
	var facing: Basis = customer.get("_facing_target")
	check(
		(-facing.z).dot(Vector3.RIGHT) > 0.99,
		"held-cup facing points toward player horizontally",
	)
	check(stand.onboarding_progress.completed_parts.get("ask a customer", false),
		"held-cup click completes tutorial asking part")
	check(player.held_item == root.get_node("HeldItem").CUP_FILLED,
		"asking with a cup does not consume it")
	for ingredient in ["ice", "sugar"]:
		player.inventory.set_held(root.get_node("HeldItem").SUPPLY_BOX, {
			"source": "bin_scoop", "ingredient_type": ingredient, "amount": 1.0,
		})
		check(player.inventory.get_held_item_name() == ingredient.capitalize() + " Cube",
			ingredient + " held label identifies a cube")

	var bin: Node = load("res://scenes/objects/ice_bin.tscn").instantiate()
	var mesh: Node = bin.call("_make_hand_mesh")
	check(mesh.scene_file_path == "res://assets/models/props/ice cube.glb",
		"held ice is the single cube model")
	mesh.free()
	bin.free()
	print("ONBOARDING INTERACTIONS: ", "PASS" if failures == 0 else "FAIL (%d)" % failures)
	var music: AudioStreamPlayer = root.get_node("AudioManager").get("_music_player")
	music.stop()
	music.stream = null
	await create_timer(0.2).timeout
	quit(0 if failures == 0 else 1)
