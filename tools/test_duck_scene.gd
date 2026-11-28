extends SceneTree

func _initialize() -> void:
	call_deferred("_run")

func _make_player(id: int, stand_name: String) -> Node:
	var p = load("res://tools/duck_test_player.gd").new()
	p.name = str(id)
	p.assigned_stand_name = stand_name
	root.get_node("Players").add_child(p)
	return p

func _run() -> void:
	var players := Node.new()
	players.name = "Players"
	root.add_child(players)
	_make_player(1, "StandUnit")
	_make_player(2, "StandUnit2")

	var sc: PackedScene = load("res://scenes/npc/duck.tscn")
	assert(sc != null, "duck.tscn loads")

	# Lemon serve from own stand: accepted.
	var d = sc.instantiate()
	root.add_child(d)
	d.stand_owner = "StandUnit"
	d._host_serve(1, { "fruit_type": "lemon" })
	assert(d._served, "lemon serve accepted")

	# Wrong fruit: ignored.
	var d2 = sc.instantiate()
	root.add_child(d2)
	d2.stand_owner = "StandUnit"
	d2._host_serve(1, { "fruit_type": "strawberry" })
	assert(not d2._served, "strawberry rejected")

	# Rival stand player: rejected.
	var d3 = sc.instantiate()
	root.add_child(d3)
	d3.stand_owner = "StandUnit"
	d3._host_serve(2, { "fruit_type": "lemon" })
	assert(not d3._served, "rival stand rejected")

	# Unknown peer: rejected.
	var d4 = sc.instantiate()
	root.add_child(d4)
	d4.stand_owner = "StandUnit"
	d4._host_serve(7, { "fruit_type": "lemon" })
	assert(not d4._served, "unknown peer rejected")

	print("DUCK SCENE: PASS")
	quit()
