extends Node
## Spawns the supporter-DLC duck once per in-game day at noon for every
## stand that has at least one DLC-owning player assigned to it.
##
## Host-only: DayManager emits EventBus.duck_noon on the host when the
## clock crosses noon. Both players owning the DLC still means one duck
## — the once-per-day flag lives on the stand (get/set_duck_last_day),
## which also keeps it in the save file. Unserved ducks despawn when
## the day ends.

const DUCK_SCENE_PATH := "res://scenes/npc/duck.tscn"

var _ducks: Array = [ ]


func _ready() -> void:
	add_to_group("duck_spawner")
	EventBus.duck_noon.connect(_on_duck_noon)
	EventBus.day_phase_changed.connect(_on_day_phase_changed)


func _on_duck_noon() -> void:
	if not multiplayer.is_server():
		return
	for stand in get_tree().get_nodes_in_group("stand"):
		if not (stand is StandUnit):
			continue
		if stand.get_duck_last_day() == DayManager.day_number:
			continue
		if not WorldSync.stand_has_dlc(stand):
			continue
		stand.set_duck_last_day(DayManager.day_number)
		_spawn_duck(stand)


func _spawn_duck(stand: StandUnit) -> void:
	_spawn_duck_at_markers(stand)


## Dev-tools spawn: run the exact marker path the noon spawn uses —
## DuckSpawn → DuckWalkPoint1/2 → DuckTarget — outside the daily
## schedule (doesn't set the day flag, doesn't check DLC). Host-only.
func debug_spawn_for_stand(stand: StandUnit) -> void:
	if not multiplayer.is_server() or stand == null:
		return
	_spawn_duck_at_markers(stand)


## Shared spawn: resolves the stand's duck markers into start + path
## and spawns through WorldSync. Returns the duck or null.
func _spawn_duck_at_markers(stand: StandUnit) -> Node:
	# Where the duck ends up once it has waddled in.
	var marker := stand.get_node_or_null("DuckTarget") as Node3D
	var dest: Vector3 = (
		marker.global_position
		if marker != null
		else stand.global_position + Vector3(2.0, 0.0, 2.0)
	)
	# Where it appears and starts walking from. "DuckSpawn" marker
	# wins if placed; otherwise a fixed offset away from the stand.
	var from_marker := stand.get_node_or_null("DuckSpawn") as Node3D
	var start: Vector3 = (
		from_marker.global_position
		if from_marker != null
		else dest + Vector3(4.0, 0.0, 4.0)
	)
	# Waypoints between the walk-from marker and the final destination —
	# optional, walked in order.
	var path: Array = []
	for point_name in [&"DuckWalkPoint1", &"DuckWalkPoint2"]:
		var point := stand.get_node_or_null(String(point_name)) as Node3D
		if point != null:
			path.append(point.global_position)
	path.append(dest)
	var parent := stand.get_parent()
	if parent == null:
		return null
	var obj = WorldSync.spawn_networked(
		DUCK_SCENE_PATH,
		parent,
		start,
		Vector3.ZERO,
		{ "stand_owner": stand.name, "walk_path": path }
	)
	if obj != null:
		_ducks.append(obj)
	return obj


func _on_day_phase_changed(phase: int, _day: int) -> void:
	if not multiplayer.is_server():
		return
	if phase != DayManager.Phase.DAY:
		_despawn_all()


func _despawn_all() -> void:
	for d in _ducks:
		if is_instance_valid(d):
			WorldSync.despawn_networked(d)
	_ducks.clear()
	# Ducks this peer only received as a client aren't in _ducks. After it
	# leaves a session (no peer → acts as server here) the old host's
	# despawn never arrives, so they'd leak into the next game.
	for d in get_tree().get_nodes_in_group("duck"):
		if is_instance_valid(d) and not d.is_queued_for_deletion():
			WorldSync.despawn_networked(d)
