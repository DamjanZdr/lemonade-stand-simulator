extends Node
## Manages pedestrian spawning.
## Automatically discovers every PedestrianPath node in the scene (they self-register
## via the "pedestrian_paths" group on _ready). No manual wiring needed here —
## just drop PedestrianPath scripts on Marker3Ds anywhere in the world.

const PEDESTRIAN_SCENE: PackedScene = preload("res://scenes/customer/pedestrian.tscn")

@export var max_pedestrians: int = 10
@export var spawn_interval: float = 3.0

## Each entry: {"spawner": CustomerSpawner-like Node, "stand": StandUnit or null}.
## When a pedestrian wants to join a queue, one entry is chosen via a
## popularity-weighted random pick (higher popularity = more likely to be
## chosen), so pedestrians naturally distribute across multiple stands
## roughly proportional to how popular each one currently is. If "stand" is
## null (e.g. registered via the legacy setup() call), it's treated as a
## flat weight of 1.0.
var _stand_entries: Array[Dictionary] = []
## Tracks which spawner a given pedestrian was routed to, from the moment
## they're chosen to join until they either finish converting or get
## rejected — needed since _finalize_conversion/_resume happen later and
## can no longer just assume "the" single spawner once there's more than one.
var _ped_spawner_map: Dictionary = { }
## Per-stand conversion feedback tabs (target minus actual conversions).
## Keyed by StandUnit instance; see _on_wants_to_join.
var _convert_owed: Dictionary = { }
## Rubber-band strength: 0 = pure independent dice, higher pulls the
## day-end rate harder toward the popularity target. 0.5 = gentle but firm.
const CONVERT_FEEDBACK_STRENGTH: float = 0.5

var _managed: bool = false
## Set by the NpcNamer debug tool to pause ALL spawning. Unlike _managed
## (which only disables the spawner's own timer in favour of PeopleManager
## scheduling), _paused blocks every spawn path including direct
## spawn_on_path() calls from PeopleManager.
var _paused: bool = false
var _pedestrians: Array = []
var _spawn_timer: Timer
var _sync_timer: float = 0.0
const NPC_SYNC_INTERVAL: float = 0.1 # 10Hz position sync for NPCs


func _ready() -> void:
	_spawn_timer = Timer.new()
	_spawn_timer.wait_time = spawn_interval
	_spawn_timer.one_shot = false
	_spawn_timer.timeout.connect(_try_spawn)
	add_child(_spawn_timer)
	add_to_group("pedestrian_spawner")
	EventBus.day_phase_changed.connect(_on_day_phase_changed)
	_update_spawner()


func _process(delta: float) -> void:
	# Host: periodically sync all pedestrian positions to clients.
	# Clients interpolate toward these positions smoothly (server-authoritative,
	# like Schedule 1 / FishNet). Uses a single batched unreliable RPC for
	# all pedestrians to minimize network overhead.
	if not WorldSync.is_host():
		return
	_sync_timer += delta
	if _sync_timer < NPC_SYNC_INTERVAL:
		return
	_sync_timer = 0.0
	_pedestrians = _pedestrians.filter(
		func(p):
			return is_instance_valid(p),
	)
	if _pedestrians.is_empty():
		return
	var names := PackedStringArray()
	var net_ids := PackedInt32Array()
	var positions := PackedVector3Array()
	var rotations := PackedVector3Array()
	for ped in _pedestrians:
		var p := ped as Pedestrian
		if p == null:
			continue
		names.append(p.name)
		net_ids.append(WorldSync.get_net_id(p))
		positions.append(p.global_position)
		rotations.append(p.global_rotation)
	if names.size() > 0:
		WorldSync.sync_transforms_batch(names, positions, rotations, net_ids)


func _on_day_phase_changed(phase: int, _day: int) -> void:
	if phase != DayManager.Phase.DAY:
		_spawn_timer.stop()
		_clear_all_pedestrians()
		_convert_owed.clear()
		return
	if not _managed and not _paused:
		_spawn_timer.start()


func _clear_all_pedestrians() -> void:
	if not WorldSync.is_host():
		# Clients can't despawn via WorldSync — free the replicated copies
		# locally so they don't linger into the menu/next game.
		for ped in get_tree().get_nodes_in_group("pedestrians"):
			if ped != null and is_instance_valid(ped):
				ped.queue_free()
		_pedestrians.clear()
		_ped_spawner_map.clear()
		return
	for ped in get_tree().get_nodes_in_group("pedestrians"):
		if ped != null and is_instance_valid(ped):
			WorldSync.despawn_networked(ped)
	_pedestrians.clear()
	_ped_spawner_map.clear()


## Legacy single-stand setup. Equivalent to register_stand(spawner, null),
## i.e. a flat weight of 1.0 (fine as long as it's the only stand).
func setup(customer_spawner: Node) -> void:
	register_stand(customer_spawner, null)


## Registers a stand's customer spawner so pedestrians can be routed to it.
## Call once per stand (main.gd/world setup does this for each StandUnit).
## _setup_world_systems() re-runs every game on the persistent scene, so
## dedup here — a duplicate entry would double-count the stand's routing
## weight for the rest of the session.
func register_stand(customer_spawner: Node, stand: StandUnit) -> void:
	for e in _stand_entries:
		if e.get("spawner") == customer_spawner and e.get("stand") == stand:
			return
	_stand_entries.append({ "spawner": customer_spawner, "stand": stand })


## Clears per-session NPC state when leaving a game. Called from
## _cleanup_game_session() — the nodes themselves are freed by the caller
## (clients can't despawn via WorldSync once the host has left).
func reset_session() -> void:
	_pedestrians.clear()
	_ped_spawner_map.clear()
	_stand_entries.clear()
	_spawn_timer.stop()


## Popularity-weighted random pick among registered stands. Returns an empty
## Dictionary if no stands are registered yet.
func _pick_stand_entry() -> Dictionary:
	if _stand_entries.is_empty():
		return { }
	if _stand_entries.size() == 1:
		return _stand_entries[0]
	var weights: Array[float] = []
	var total := 0.0
	for entry in _stand_entries:
		var stand: StandUnit = entry.get("stand")
		# Floor the weight so a brand-new/unpopular stand can still get a
		# trickle of customers rather than a hard 0% chance.
		var w: float = maxf(stand.popularity, 0.01) if stand else 1.0
		weights.append(w)
		total += w
	var roll := randf() * total
	for i in range(_stand_entries.size()):
		roll -= weights[i]
		if roll <= 0.0:
			return _stand_entries[i]
	return _stand_entries[-1]


func set_managed(enabled: bool) -> void:
	_managed = enabled


func set_paused(enabled: bool) -> void:
	_paused = enabled


func is_managed() -> bool:
	return _managed


func stop_spawn_timer() -> void:
	if _spawn_timer != null:
		_spawn_timer.stop()


func start_spawn_timer() -> void:
	if _spawn_timer != null and not _managed:
		_spawn_timer.start()


func spawn_on_path(path: PedestrianPath) -> void:
	if _paused:
		return
	# NPCs only exist during an active workday — never spawn while in the
	# menu or lobby, regardless of which caller asked (a stale schedule or
	# timer must not leak spawns outside DAY).
	if DayManager.current_phase != DayManager.Phase.DAY:
		return
	_pedestrians = _pedestrians.filter(
		func(p):
			return is_instance_valid(p),
	)
	if path == null or path.waypoints.is_empty():
		push_warning("PedestrianSpawner: cannot spawn on null or empty path.")
		return
	_spawn_pedestrian(path)


func _spawn_pedestrian(path: PedestrianPath) -> void:
	if not WorldSync.is_host():
		return
	if DayManager.current_phase != DayManager.Phase.DAY:
		return
	# Generate a deterministic appearance seed so all peers see the same
	# hair/clothing/gender for this NPC.
	var seed := randi()
	# Named NPCs come from the roster; a name can only be alive once
	# (across pedestrians AND customers) so nobody double-books.
	var npc_id := NpcRoster.pick_id(_alive_npc_ids())
	# Server-authoritative: spawn on host + replicate to clients via WorldSync.
	# Pass the appearance seed + roster id in spawn state so clients
	# render the identical NPC.
	var state := { "appearance_seed": seed, "npc_id": npc_id }
	# NPCs have collision_mask=0 (no floor detection), so they stay at whatever
	# Y they spawn at. The route markers have Y values ranging from ~-0.1 to
	# ~+0.07, which causes visible sinking/floating. Force Y=0 (the ground
	# reference used by queue markers, the player, and most waypoints).
	var spawn_pos := path.waypoints[0].global_position
	spawn_pos.y = 0.0
	var spawned := WorldSync.spawn_networked(
		"res://scenes/customer/pedestrian.tscn",
		get_parent(),
		spawn_pos,
		Vector3.ZERO,
		state,
	) as Pedestrian
	if spawned == null:
		return
	spawned.collision_layer = 16
	spawned.collision_mask = 0
	spawned.setup(path.waypoints, 1)
	spawned.wants_to_join.connect(_on_wants_to_join)
	spawned.add_to_group("trash_spawn_candidates")
	_pedestrians.append(spawned)
	EventBus.pedestrian_spawned.emit(spawned)


func _try_spawn() -> void:
	if _managed or _paused:
		return
	if DayManager.current_phase != DayManager.Phase.DAY:
		_spawn_timer.stop()
		return
	_update_spawner()
	_pedestrians = _pedestrians.filter(
		func(p):
			return is_instance_valid(p),
	)
	if _pedestrians.size() >= max_pedestrians:
		return

	# Gather all paths that are usable in the current game mode.
	var usable: Array = get_tree().get_nodes_in_group("pedestrian_paths").filter(
		func(p):
			return (p as PedestrianPath).is_usable(),
	)

	if usable.is_empty():
		return

	# Weighted random pick.
	var total: float = 0.0
	for p in usable:
		total += (p as PedestrianPath).spawn_weight
	var roll := randf() * total
	var chosen: PedestrianPath = usable[-1]
	for p in usable:
		roll -= (p as PedestrianPath).spawn_weight
		if roll <= 0.0:
			chosen = p
			break

	_spawn_pedestrian(chosen)


## NPC ids currently on screen — pedestrians alive now plus customers
## (a converted pedestrian keeps its identity through the swap).
func _alive_npc_ids() -> Dictionary:
	var alive: Dictionary = { }
	for ped in _pedestrians:
		if is_instance_valid(ped) and ped.npc_id >= 0:
			alive[ped.npc_id] = true
	for c in get_tree().get_nodes_in_group("customers"):
		if is_instance_valid(c) and c.get("npc_id") != null and int(c.get("npc_id")) >= 0:
			alive[int(c.get("npc_id"))] = true
	return alive


func _on_wants_to_join(ped: Pedestrian) -> void:
	# Each stand rolls its own popularity at this shared conversion point.
	# If one stand succeeds, it wins the customer; if several succeed, the
	# winners are weighted by their popularity (40 vs 40 → 50/50, etc.).
	# If nobody succeeds, the pedestrian keeps walking.
	var candidates: Array[Dictionary] = []
	for entry in _stand_entries:
		var stand: StandUnit = entry.get("stand") as StandUnit
		if stand == null or not is_instance_valid(stand):
			continue
		# Closed sign: the stand's flip sign says CLOSED — peds always
		# walk past, and grace tokens are not burned.
		if not stand.is_open:
			continue
		# Onboarding grace: a stand nobody has filled a cup for yet never
		# converts — peds walk past until the player is actually ready.
		if stand.conversion_gated():
			continue
		if stand.has_grace_conversion():
			candidates.append(entry)
			continue
		# Feedback-controlled randomness: the stand keeps a running tab of
		# "owed" conversions (target minus actual). Every attempt owes it
		# `chance` of a customer; the roll is real dice but rubber-banded —
		# ahead of schedule lowers the odds, a drought raises them — so the
		# day-end conversion rate self-corrects to the popularity target.
		var chance := _convert_chance_for(stand)
		var owed := float(_convert_owed.get(stand, 0.0)) + chance
		var roll_chance := clampf(chance + CONVERT_FEEDBACK_STRENGTH * owed, 0.0, 1.0)
		if randf() <= roll_chance:
			candidates.append(entry)
			# The -1 for the actual conversion lands on the winning stand
			# after the contest below; losing candidates just keep their tab.
			pass
		_convert_owed[stand] = owed

	var entry: Dictionary = { }
	if candidates.is_empty():
		_resume(ped)
		return
	elif candidates.size() == 1:
		entry = candidates[0]
	else:
		# Weighted popularity contest among the successful stands.
		var total := 0.0
		for c in candidates:
			total += maxf((c.get("stand") as StandUnit).popularity, 0.001)
		var roll := randf() * total
		for c in candidates:
			roll -= maxf((c.get("stand") as StandUnit).popularity, 0.001)
			if roll <= 0.0:
				entry = c
				break
		if entry.is_empty():
			entry = candidates[-1]

	var spawner: Node = entry.get("spawner")
	if spawner == null:
		_resume(ped)
		return

	var slot: int = spawner.claim_free_slot(ped)
	if slot == -1:
		_resume(ped)
		return

	# Only burn the grace token once the pedestrian actually commits.
	var winning_stand: StandUnit = entry.get("stand") as StandUnit
	if winning_stand != null:
		var used_grace := winning_stand.has_grace_conversion()
		winning_stand.consume_grace_conversion()
		# Grace conversions skip the rubber-band credit loop above, so they
		# must not debit _convert_owed either — otherwise 3 grace conversions
		# start the stand at -3.0 owed, starving conversions for ~15 pedestrians.
		if not used_grace:
			# Pay off the conversion tab: the rubber band only relaxes once a
			# customer is actually committed, not per won roll.
			_convert_owed[winning_stand] = float(_convert_owed.get(winning_stand, 0.0)) - 1.0

	# Remember which spawner this pedestrian committed to, so
	# _finalize_conversion/_resume use the same one later.
	_ped_spawner_map[ped] = spawner

	# Slot is reserved. Have the pedestrian walk to it — same NPC walks visibly
	# to the queue. When it arrives, spawn the customer already in-place (WAITING).
	var slot_pos: Vector3 = spawner.get_slot_position(slot)
	ped.walk_to_queue(
		slot_pos,
		func():
			_finalize_conversion(ped),
	)


func _convert_chance_for(stand: StandUnit) -> float:
	var chance := Balancing.pedestrian_convert_chance(stand.popularity)
	if _ensure_people_manager():
		chance = _people_manager.call("get_pedestrian_convert_chance", stand.popularity)
	return chance


var _people_manager: Node = null


func _ensure_people_manager() -> bool:
	if _people_manager != null and is_instance_valid(_people_manager):
		return true
	if get_tree() == null or get_tree().current_scene == null:
		return false
	_people_manager = get_tree().current_scene.find_child("PeopleManager", true, false)
	return _people_manager != null


func _finalize_conversion(ped: Pedestrian) -> void:
	var spawner: Node = _ped_spawner_map.get(ped)
	if spawner == null:
		_resume(ped)
		return
	var slot: int = spawner.get_slot_for_pedestrian(ped)
	if slot == -1:
		_resume(ped)
		return
	spawner.spawn_converted(slot, ped)
	_ped_spawner_map.erase(ped)
	_pedestrians.erase(ped)
	# Despawn via WorldSync so clients remove the pedestrian too
	# (queue_free() only frees on the host)
	WorldSync.despawn_networked(ped)


## Resumes a pedestrian rejected by a full queue — advance past the convertable waypoint.
func _resume(ped: Pedestrian) -> void:
	_ped_spawner_map.erase(ped)
	ped.resume_route()


func _update_spawner() -> void:
	max_pedestrians = 10
	_spawn_timer.wait_time = maxf(0.5, spawn_interval)
