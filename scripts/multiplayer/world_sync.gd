extends Node
## Helper for host-authoritative world object spawning. The host is the
## single source of truth for all world objects — only it spawns them,
## and it broadcasts spawn/despawn events to clients via RPCs.
##
## This uses a generic RPC approach instead of MultiplayerSpawner because
## world objects are parented to various nodes (truck grids, world root,
## stands, etc.) and MultiplayerSpawner only supports one spawn_path.
##
## Usage from any script (host only spawns; clients receive via RPC):
##   var obj = WorldSync.spawn_networked(scene, parent, pos, rot, state)
##   WorldSync.despawn_networked(obj)
##
## On the host: instantiates locally + sends RPC to clients.
## On clients: receives RPC and instantiates locally.

signal object_spawned(node: Node)
signal object_despawned(node_path: String)
## Emitted on a client after _apply_world_snapshot finishes instantiating
## everything — lets the late-join transition hold its loading screen
## until the world is actually ready.
signal world_snapshot_applied

## scene_path -> PackedScene cache
var _scene_cache: Dictionary = { }

## Counter for generating unique object names across all spawned objects.
var _spawn_counter: int = 0

## Cache of object name -> Node for fast lookup in RPCs. Avoids doing
## a full scene tree search every frame for transform syncs.
var _node_cache: Dictionary = { }

## Stable network ID system. Every object spawned through WorldSync gets a
## unique integer ID that survives reparenting, unlike name/path lookups.
const NET_ID_META := "_net_id"
var _net_id_counter: int = 0
var _snapshot_applying: bool = false
var _snapshot_generation: int = 0
var _net_id_to_node: Dictionary = { }
var _node_to_net_id: Dictionary = { }

## Host-side registry of all placed world objects. Used instead of scanning
## the "container"/"supply_box" groups, which can miss objects or include
## stale/duplicate entries on client join.
var _placed_objects: Dictionary = { }

## Net IDs that have just been despawned and should be ignored by snapshots
## and client spawn RPCs for a short window. Prevents in-flight world
## snapshots from resurrecting a freshly-picked-up object as a duplicate.
const PENDING_DESPAWN_MS := 2000
var _pending_despawns: Dictionary[int, int] = { }


func setup(_world_objects: Node, _spawner: MultiplayerSpawner) -> void:
	call_deferred("_warm_machine_pipelines")
	# Currently unused (we use RPC-based spawning instead of MultiplayerSpawner),
	# but kept for future use if we switch to spawner-based replication.
	return


func is_host() -> bool:
	if multiplayer == null:
		# No multiplayer peer set up yet (or tree is being torn down). Treat
		# as local-host mode so single-player and initialization paths work.
		return true
	if multiplayer.multiplayer_peer == null:
		# No peer assigned — treat as local-host.
		return true
	return multiplayer.is_server()


## Broadcast an RPC to all peers, or skip the send when no multiplayer
## peer is active. is_host() is deliberately true with no peer
## (local-host mode), so a bare .rpc() in that state errors with
## ERR_UNCONFIGURED — and the world keeps ticking in the menu/lobby
## where no peer exists. Local work still runs; only the send is skipped.
func _broadcast(method: StringName, args: Array = []) -> void:
	if multiplayer.multiplayer_peer == null:
		return
	callv("rpc", [method] + args)


## Send a client→host request (rpc_id(1)) only when a peer is active —
## same ERR_UNCONFIGURED guard as _broadcast.
func _request_host(method: StringName, args: Array = []) -> void:
	if multiplayer.multiplayer_peer == null:
		return
	callv("rpc_id", [1, method] + args)


## Find the local player (the one this peer has authority over).
## Returns null if no local player exists yet. In single-player, returns
## the first player found.
## Cached local player — find_children walks the entire world scene, and
## this is called from per-frame interact prompts (customers, trashcans,
## bins). On low-end machines that DFS alone was a visible hitch on every
## interaction. The weakref invalidates itself when the player frees;
## is_inside_tree() guards against scene-switch stragglers.
static var _cached_local_player: WeakRef = null


static func get_local_player() -> Node:
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or tree.current_scene == null:
		return null
	var has_peer := tree.get_multiplayer().has_multiplayer_peer()
	if _cached_local_player != null:
		var c: Node = _cached_local_player.get_ref()
		if (
			c != null and is_instance_valid(c) and c.is_inside_tree()
			and tree.current_scene.is_ancestor_of(c)
			and (not has_peer or c.is_multiplayer_authority())
		):
			return c
		_cached_local_player = null
	var found: Node = null
	for p in tree.current_scene.find_children("*", "Player", true, false):
		if not has_peer or p.is_multiplayer_authority():
			found = p
			break
	if found == null and not has_peer:
		# Fallback: first player (single-player or not yet claimed authority).
		var players := tree.get_nodes_in_group("player")
		if not players.is_empty():
			found = players[0]
	if found != null:
		_cached_local_player = weakref(found)
	return found


## Returns the StandUnit node name the local player is assigned to,
## or "" if no stand is assigned. Used by delivery signals to route
## orders to the correct stand's DeliverySystem.
static func get_local_stand_name() -> String:
	var p := get_local_player()
	if p == null:
		return ""
	var stand: Node = p.get("assigned_stand")
	if stand != null and is_instance_valid(stand):
		return stand.name
	return ""


## Returns the StandUnit node the local player is assigned to, or null.
static func get_local_stand() -> Node:
	var p := get_local_player()
	if p == null:
		return null
	var stand: Node = p.get("assigned_stand")
	if stand != null and is_instance_valid(stand):
		return stand
	return null


## Spend money from the local player's assigned stand.
## Falls back to GameState for single-player / legacy primary stand.
## Returns true if the money was spent successfully.
static func spend_local_money(amount: float, category: String = "") -> bool:
	var stand := get_local_stand()
	if stand != null and stand.has_method("spend_money"):
		return stand.spend_money(amount, category)
	return GameState.spend_money(amount)


## Assign a stable network ID to a node. Returns the ID. If the node is
## freed, the ID is automatically unregistered.
## Frees every spawned/restored object — new-game reset calls this so a
## previous save's items can't leak into the fresh world. The reliable
## discriminator is `owner`: authored scene children have owner != null
## (wherever they live — World subtrees or directly under Main), while
## anything added via add_child() at runtime has owner == null. net_id
## alone can't distinguish — authored objects get net_ids assigned by
## the snapshot registry too.
func despawn_all_spawned() -> void:
	var freed := 0
	for obj in _node_to_net_id.keys():
		if is_instance_valid(obj) and obj.owner == null:
			obj.queue_free()
			freed += 1
	_node_to_net_id.clear()
	var freed_meta := 0
	for group in ["container", "supply_box"]:
		for node in get_tree().get_nodes_in_group(group):
			if is_instance_valid(node) and node.owner == null \
					and not node.is_in_group("fixed_object"):
				node.queue_free()
				freed_meta += 1
	GameLog.log(
		"[SAVE-DIAG] despawn_all_spawned: registry=%d, dynamic=%d"
		% [freed, freed_meta]
	)


func _assign_net_id(obj: Node) -> int:
	var id := _net_id_counter
	_net_id_counter += 1
	obj.set_meta(NET_ID_META, id)
	_net_id_to_node[id] = weakref(obj)
	_node_to_net_id[obj] = id
	_placed_objects[id] = obj
	obj.tree_exited.connect(_on_net_object_tree_exited.bind(id))
	if obj.is_in_group("container"):
		GameLog.log(
			"[SAVE-DIAG] net_id %d -> container '%s' (%s) parent=%s"
			% [id, obj.name, obj.get_class(),
				obj.get_parent().get_path() if obj.get_parent() else "none"]
		)
	return id


func get_net_id(obj: Node) -> int:
	if obj == null or not is_instance_valid(obj):
		return -1
	if obj.has_meta(NET_ID_META):
		return obj.get_meta(NET_ID_META) as int
	return -1


func _get_net_id(obj: Node) -> int:
	return get_net_id(obj)


## Mirror a host-assigned net_id onto a locally resolved node. Used when
## a client finds a node by name/path but doesn't have the host's id
## mapping yet — registering it here makes later id lookups hit directly.
func _heal_net_id_mapping(obj: Node, net_id: int) -> void:
	if net_id < 0 or obj == null or not is_instance_valid(obj):
		return
	if get_net_id(obj) >= 0:
		return
	var existing := _find_node_by_net_id(net_id)
	if existing != null and existing != obj:
		return # id already maps to another live node — don't clobber it
	obj.set_meta(NET_ID_META, net_id)
	_net_id_to_node[net_id] = weakref(obj)
	_node_to_net_id[obj] = net_id
	if not obj.tree_exited.is_connected(_on_net_object_tree_exited.bind(net_id)):
		obj.tree_exited.connect(_on_net_object_tree_exited.bind(net_id))


## Serialized parent path for an object ("" when parentless).
func _parent_path_of(obj: Node) -> String:
	if obj == null or not is_instance_valid(obj) or obj.get_parent() == null:
		return ""
	return _node_path_to_string(obj.get_parent().get_path())


func _find_node_by_net_id(net_id: int) -> Node:
	if net_id < 0:
		return null
	var stored: Variant = _net_id_to_node.get(net_id)
	var node: Node = stored.get_ref() if stored is WeakRef else null
	if node != null and is_instance_valid(node):
		return node
	# WeakRef.get_ref() safely returns null after the object is freed, avoiding
	# assignment of an invalid Object reference during a delayed despawn RPC.
	_net_id_to_node.erase(net_id)
	return null


## Public wrapper for finding a networked object by its net_id.
func find_node_by_net_id(net_id: int) -> Node:
	return _find_node_by_net_id(net_id)


func _on_net_object_tree_exited(net_id: int) -> void:
	var stored: Variant = _net_id_to_node.get(net_id)
	var node: Node = stored.get_ref() if stored is WeakRef else null
	if node == null or not is_instance_valid(node):
		_net_id_to_node.erase(net_id)
		_placed_objects.erase(net_id)
		return
	# tree_exited also fires on remove_child() during reparenting (delivery
	# truck arcs, workstation item attachments, client-side pickup
	# prediction). Only unregister when the node is actually being deleted —
	# otherwise the surviving node loses its stable id and later despawn /
	# state RPCs can no longer find it, leaving stale duplicates on peers.
	if not node.is_queued_for_deletion():
		return
	_node_to_net_id.erase(node)
	_net_id_to_node.erase(net_id)
	_placed_objects.erase(net_id)


## Public helper to remove a stale name from the node cache.
## Used when a peer disconnects and its player node is freed.
func erase_node_cache(obj_name: String) -> void:
	_node_cache.erase(obj_name)


## Send a full snapshot of all placed containers and supply boxes to
## clients. Called after the host respawns saved/default containers.
## This ensures clients see objects that were placed before they joined
## or that were loaded from a save.
func sync_world_state_to_clients() -> void:
	if not is_host():
		return
	var snapshot := _collect_world_snapshot()
	if snapshot.is_empty():
		return
	_broadcast(&"_apply_world_snapshot", [snapshot])


## Same as sync_world_state_to_clients but only sent to a specific peer.
## Used when a client joins mid-game (late join).
## Always sends — even an empty snapshot — so the joiner knows the world
## state push completed and can leave its loading screen.
func sync_world_state_to_peer(peer_id: int) -> void:
	if not is_host():
		return
	var snapshot := _collect_world_snapshot()
	_apply_world_snapshot.rpc_id(peer_id, snapshot)


## Collects all containers and supply boxes in the world into a
## serializable dictionary. Each entry has: scene_path, name, net_id,
## position, rotation, scale, and state (contents/amounts).
func _collect_world_snapshot() -> Dictionary:
	var containers: Array = []
	var supply_boxes: Array = []
	var trash_items: Array = []
	var npcs: Array = []
	if get_tree() == null or get_tree().current_scene == null:
		return { }
	_ensure_default_objects_registered()
	_cleanup_expired_despawns()
	var to_remove: Array[int] = []
	for net_id in _placed_objects.keys():
		if _is_despawn_pending(int(net_id)):
			continue
		var node: Node = _placed_objects[net_id]
		if not is_instance_valid(node) or node.is_queued_for_deletion():
			to_remove.append(net_id)
			continue
		if node.is_in_group("ghost"):
			continue
		if node.is_in_group("container"):
			var entry := serialize_container(node)
			if not entry.is_empty():
				containers.append(entry)
		elif node.is_in_group("supply_box"):
			var entry := _serialize_supply_box(node)
			if not entry.is_empty():
				supply_boxes.append(entry)
		elif node.is_in_group("trash_item"):
			var entry := _serialize_trash_item(node)
			if not entry.is_empty():
				trash_items.append(entry)
		elif node.is_in_group("customers") or node.is_in_group("pedestrians"):
			var entry := _serialize_npc(node)
			if not entry.is_empty():
				npcs.append(entry)
	for id in to_remove:
		_placed_objects.erase(id)
	return {
		"containers": containers,
		"supply_boxes": supply_boxes,
		"trash_items": trash_items,
		"npcs": npcs,
	}


## NPCs spawn through one-shot broadcast RPCs, so without this a late
## joiner never sees NPCs that already exist — only ones spawned after
## they joined. Serialized like spawn state so the client can replay the
## same spawn path, with extra fields (state, stand, order) for live
## progress the original spawn didn't carry.
func _serialize_npc(node: Node) -> Dictionary:
	var parent := node.get_parent()
	if parent == null:
		return { }
	var net_id := _get_net_id(node)
	if net_id < 0:
		net_id = _assign_net_id(node)
	var entry := {
		"name": node.name,
		"net_id": net_id,
		"parent": _node_path_to_string(parent.get_path()),
		"position": node.global_position,
		"rotation": node.global_rotation,
		"scale": node.scale,
	}
	if node is Customer:
		var c := node as Customer
		entry["scene_path"] = "res://scenes/customer/customer.tscn"
		entry["state"] = {
			"appearance_seed": c.appearance_seed,
			"npc_id": c.npc_id,
			"queue_slot": c.queue_slot,
			"queue_position": c.queue_position,
		}
		entry["stand_name"] = c.stand.name if c.stand != null else ""
		entry["cust_state"] = int(c.state)
		entry["order"] = c.order.duplicate(true)
		entry["order_taken"] = c.is_order_taken()
	elif node is Pedestrian:
		var p := node as Pedestrian
		entry["scene_path"] = "res://scenes/customer/pedestrian.tscn"
		entry["state"] = {
			"appearance_seed": p.appearance_seed,
			"npc_id": p.npc_id,
		}
		entry["ped_state"] = p.get_ped_state()
	return entry


## Replays a snapshot NPC entry through the normal client spawn path,
## then applies the live-state extras the original spawn didn't carry
## (stand link, customer state, remaining order).
func _spawn_npc_from_snapshot(entry: Dictionary) -> void:
	var net_id := int(entry.get("net_id", -1))
	if find_node_by_net_id(net_id) != null:
		return
	var pos: Vector3 = entry.get("position", Vector3.ZERO)
	var rot: Vector3 = entry.get("rotation", Vector3.ZERO)
	var scale: Vector3 = entry.get("scale", Vector3.ONE)
	_spawn_on_clients(
		entry.get("scene_path", ""),
		entry.get("parent", ""),
		entry.get("name", ""),
		net_id,
		pos,
		rot,
		scale,
		entry.get("state", { }),
	)
	var npc := find_node_by_net_id(net_id)
	if npc == null:
		return
	if npc is Customer:
		var cust := npc as Customer
		var scene := get_tree().current_scene
		var sname: String = entry.get("stand_name", "")
		if sname != "" and scene != null:
			cust.stand = OnboardingManager.find_stand(sname)
			if cust.stand != null:
				for sp in scene.find_children("CustomerSpawner*", "", true, false):
					if sp.get("stand") == cust.stand:
						cust.queue_face_dir = sp.get("_queue_face_dir")
						cust.counter_face_dir = sp.get("_counter_face_dir")
						break
		cust.order = entry.get("order", { }).duplicate(true)
		var cust_state := int(entry.get("cust_state", 1))
		var anim := "Idle"
		match cust_state:
			Customer.CustomerState.WALKING, Customer.CustomerState.LEAVING:
				anim = "Walk"
			Customer.CustomerState.RECEIVING, Customer.CustomerState.REACTING:
				anim = "Talk"
		cust.apply_client_state(cust_state, anim, entry.get("order_taken", false))
	elif npc is Pedestrian:
		var ped := npc as Pedestrian
		var ped_state := int(entry.get("ped_state", 0))
		var ped_anim := "Walk" if ped_state == int(Pedestrian.PedestrianState.WALKING) else "Idle"
		ped.apply_client_state(ped_state, ped_anim)


## Ensure default-scene objects (not spawned through WorldSync) are in the
## host registry so they are included in snapshots and can be looked up by
## net_id. Called once per snapshot. Only the host may assign net IDs;
## clients receive IDs from host snapshots/spawns so IDs stay consistent.
func _ensure_default_objects_registered() -> void:
	if not is_host():
		return
	for group in ["container", "supply_box"]:
		for node in get_tree().get_nodes_in_group(group):
			if not is_instance_valid(node) or node.is_queued_for_deletion():
				continue
			var net_id := get_net_id(node)
			if net_id < 0:
				net_id = _assign_net_id(node)
			_placed_objects[net_id] = node


func _mark_despawn_pending(net_id: int) -> void:
	if net_id < 0:
		return
	_pending_despawns[net_id] = Time.get_ticks_msec() + PENDING_DESPAWN_MS


func _is_despawn_pending(net_id: int) -> bool:
	if net_id < 0:
		return false
	var expire: int = _pending_despawns.get(net_id, 0)
	if expire == 0:
		return false
	if Time.get_ticks_msec() >= expire:
		_pending_despawns.erase(net_id)
		return false
	return true


func _cleanup_expired_despawns() -> void:
	var now := Time.get_ticks_msec()
	var expired: Array[int] = []
	for net_id in _pending_despawns.keys():
		if now >= _pending_despawns[net_id]:
			expired.append(net_id)
	for net_id in expired:
		_pending_despawns.erase(net_id)


func serialize_container(node: Node) -> Dictionary:
	if node.is_in_group("ghost") or SaveManager.is_child_of_player(node, null):
		return { }
	var ctype := SaveManager.get_container_type(node)
	if ctype == "" or not SaveManager.is_known_container_type(ctype):
		return { }
	var scene_path: String = ""
	match ctype:
		"fruit_bin":
			scene_path = "res://scenes/objects/fruit_bin.tscn"
		"sugar_bin":
			scene_path = "res://scenes/objects/sugar_bin.tscn"
		"ice_bin":
			scene_path = "res://scenes/objects/ice_bin.tscn"
		"cup_stack":
			scene_path = "res://scenes/objects/cup_stack.tscn"
		"pitcher":
			scene_path = "res://scenes/objects/pitcher.tscn"
		"press":
			scene_path = "res://scenes/objects/press.tscn"
		"water_dispenser":
			scene_path = "res://scenes/objects/water_dispenser.tscn"
		"workstation":
			scene_path = "res://scenes/stand/workstation.tscn"
		"cup":
			scene_path = "res://scenes/objects/cup.tscn"
		"cup_tray":
			scene_path = "res://scenes/objects/cup_tray.tscn"
		"lemonader":
			scene_path = "res://scenes/objects/lemonader.tscn"
		"fruitomatic":
			scene_path = "res://scenes/objects/fruitomatic.tscn"
		_:
			return { }
	var net_id := _get_net_id(node)
	if net_id < 0:
		net_id = _assign_net_id(node)
	var entry := {
		"scene_path": scene_path,
		"name": node.name,
		"net_id": net_id,
		"ctype": ctype,
		"authored_path": (
			str(get_tree().current_scene.get_path_to(node)) if node.owner != null else ""
		),
		"position": [node.global_position.x, node.global_position.y, node.global_position.z],
		"rotation": [node.global_rotation.x, node.global_rotation.y, node.global_rotation.z],
		"scale": [node.scale.x, node.scale.y, node.scale.z],
		"stand_owner": node.get("stand_owner") if "stand_owner" in node else "",
		"hidden": not node.visible,
	}
	var parent := node.get_parent()
	if parent is Node3D and parent.is_in_group("container") and not parent.visible:
		var parent_id := get_net_id(parent)
		if parent_id < 0:
			parent_id = _assign_net_id(parent)
		entry["carried_parent_id"] = parent_id
	# Capture container-specific state
	if node is FruitBin:
		var fb := node as FruitBin
		var amounts: Array = []
		for key in fb.fruit_amounts:
			amounts.append([key, fb.fruit_amounts[key]])
		entry["fruit_amounts"] = amounts
	elif node is IngredientBin:
		var ib := node as IngredientBin
		entry["current_amount"] = ib.current_amount
		entry["ingredient_type"] = ib.ingredient_type
	elif node is Pitcher:
		var p := node as Pitcher
		entry["fruit_type"] = p.fruit_type
		entry["fruit_count"] = p.fruit_count
		entry["water"] = p.water
		entry["sugar"] = p.sugar
		entry["ice"] = p.ice
		entry["cups_poured"] = p.cups_poured
		entry["pitcher_state"] = int(p.state)
		entry["serving_recipe"] = p.serving_recipe.duplicate(true)
	elif node is Cup:
		var c := node as Cup
		entry["cup_state"] = int(c.state)
		entry["cup_recipe"] = c.recipe.duplicate(true)
		entry["fill_color"] = c.fill_color
	elif node is CupStack:
		entry["current_count"] = (node as CupStack).current_count
	elif node is Lemonader:
		entry["machine_state"] = node.machine_state.duplicate(true)
	elif node is WaterDispenser:
		var wd := node as WaterDispenser
		entry["water_fillings"] = wd.water_fillings
		entry["snapped_pitcher_net_id"] = (
			_get_net_id(wd._snapped_pitcher)
			if wd._snapped_pitcher != null and is_instance_valid(wd._snapped_pitcher)
			else wd._pending_snap_pitcher_net_id
		)
	elif node is Press:
		var pr := node as Press
		entry["fruit_type"] = pr.fruit_type
		entry["fruit_count"] = pr.fruit_count
		entry["snapped_pitcher_net_id"] = (
			_get_net_id(pr._snapped_pitcher)
			if pr._snapped_pitcher != null and is_instance_valid(pr._snapped_pitcher)
			else pr._pending_snap_pitcher_net_id
		)
	return entry


func _serialize_supply_box(node: Node) -> Dictionary:
	var box := node as SupplyBox
	if box == null:
		return { }
	var net_id := _get_net_id(node)
	if net_id < 0:
		net_id = _assign_net_id(node)
	return {
		"scene_path": "res://scenes/objects/supply_box.tscn",
		"name": box.name,
		"net_id": net_id,
		"position": [box.global_position.x, box.global_position.y, box.global_position.z],
		"rotation": [box.global_rotation.x, box.global_rotation.y, box.global_rotation.z],
		"scale": [box.scale.x, box.scale.y, box.scale.z],
		"ingredient_type": box.ingredient_type,
		"quantity": box.quantity,
		"is_equipment": box.is_equipment,
		"equipment_type": box.equipment_type,
		"is_trash_box": box.is_trash_box,
		"trash_value": box.trash_value,
		"trash_type": box.trash_type,
		"stand_owner": box.stand_owner,
		"delivery_cell_idx": box.get_meta("delivery_cell_idx", -1) as int,
		"delivery_grid_path": str(box.get_meta("delivery_grid_path", "")),
	}


func _serialize_trash_item(node: Node) -> Dictionary:
	var item := node as TrashItem
	if item == null:
		return { }
	var scene_path: String = TrashItem.VARIANT_SCENES.get(item.trash_type, "")
	if scene_path == "":
		return { }
	var net_id := _get_net_id(node)
	if net_id < 0:
		net_id = _assign_net_id(node)
	return {
		"scene_path": scene_path,
		"name": item.name,
		"net_id": net_id,
		"position": [item.global_position.x, item.global_position.y, item.global_position.z],
		"rotation": [item.global_rotation.x, item.global_rotation.y, item.global_rotation.z],
		"trash_type": item.trash_type,
		"trash_variant": item.trash_variant,
		"trash_value": item.trash_value,
	}


## Clients receive the full world snapshot and instantiate all
## containers and supply boxes to match the host's world.
## Instantiation is chunked across frames — a mid-game world can hold
## hundreds of objects and spawning them all in one call freezes the
## client for seconds (the "0.1 fps on join" hitch).
@rpc("authority", "call_local", "reliable")
func _apply_world_snapshot(snapshot: Dictionary) -> void:
	if is_host():
		return
	var root := get_tree().current_scene
	if root == null:
		world_snapshot_applied.emit()
		return
	_snapshot_generation += 1
	var gen := _snapshot_generation
	_snapshot_applying = true
	_dump_world_objects("pre-clear")
	_clear_client_world_objects()
	_dump_world_objects("post-clear")
	# Spawn containers + supply boxes, yielding periodically so the frame
	# stays responsive (the late-join Day X screen can keep animating).
	var spawned_since_yield := 0
	for entry in snapshot.get("containers", []):
		_spawn_container_from_snapshot(entry, root)
		spawned_since_yield += 1
		if spawned_since_yield >= 12:
			spawned_since_yield = 0
			await get_tree().process_frame
			if gen != _snapshot_generation or not is_inside_tree() or get_tree().current_scene != root:
				return
	for entry in snapshot.get("supply_boxes", []):
		_spawn_supply_box_from_snapshot(entry, root)
		spawned_since_yield += 1
		if spawned_since_yield >= 12:
			spawned_since_yield = 0
			await get_tree().process_frame
			if gen != _snapshot_generation or not is_inside_tree() or get_tree().current_scene != root:
				return
	for entry in snapshot.get("trash_items", []):
		_spawn_trash_item_from_snapshot(entry, root)
	# NPCs last — they reference stands/spawners that must already exist.
	for entry in snapshot.get("npcs", []):
		_spawn_npc_from_snapshot(entry)
	GameLog.log(
		"[WorldSync] Applied world snapshot: %d containers, %d supply boxes, %d trash items"
		% [
			snapshot.get("containers", []).size(),
			snapshot.get("supply_boxes", []).size(),
			snapshot.get("trash_items", []).size(),
		]
	)
	for entry in snapshot.get("containers", []):
		var child := find_node_by_net_id(int(entry.get("net_id", -1)))
		var parent := find_node_by_net_id(int(entry.get("carried_parent_id", -1)))
		if child != null and parent != null and child.get_parent() != parent:
			child.reparent(parent, true)
	for entry in snapshot.get("containers", []):
		var node := find_node_by_net_id(int(entry.get("net_id", -1)))
		if node != null and entry.get("hidden", false):
			node.visible = false
			for shape in node.find_children("*", "CollisionShape3D", true, false):
				shape.disabled = true
		var snapped_id: int = int(entry.get("snapped_pitcher_net_id", -1))
		if node != null and snapped_id >= 0:
			var pitcher := find_node_by_net_id(snapped_id) as Pitcher
			if pitcher != null and (node is Press or node is WaterDispenser):
				node.snap_pitcher(pitcher)
	_dump_world_objects("post-apply")
	_snapshot_applying = false
	world_snapshot_applied.emit()


## Diagnostic: dump every container/dispenser node — name, authored vs
## dynamic, parent path, visibility, position. Used to find which path
## removes the client's authored dispenser.
func _dump_world_objects(tag: String) -> void:
	GameLog.log("[SYNC-DIAG] --- %s ---" % tag)
	for group_name in ["container", "water_dispenser", "supply_box"]:
		for node in get_tree().get_nodes_in_group(group_name):
			if not is_instance_valid(node):
				continue
			GameLog.log(
				"[SYNC-DIAG] %s '%s' owner=%s parent=%s visible=%s pos=%s"
				% [
					group_name,
					node.name,
					"authored" if node.owner != null else "DYNAMIC",
					node.get_parent().get_path() if node.get_parent() else "none",
					node.visible if "visible" in node else "?",
					node.global_position if "global_position" in node else "?",
				]
			)


func _clear_client_world_objects() -> void:
	var removed: Dictionary = { }
	# Trash items are never default-scene objects — the snapshot is the
	# authoritative list, so every local one can be rebuilt or dropped.
	for node in get_tree().get_nodes_in_group("trash_item"):
		if not is_instance_valid(node) or node.is_queued_for_deletion():
			continue
		_node_cache.erase(node.name)
		node.queue_free()
		var parent := node.get_parent()
		if parent != null:
			parent.remove_child(node)
	for group_name in ["container", "supply_box"]:
		for node in get_tree().get_nodes_in_group(group_name):
			if not is_instance_valid(node) or node.is_queued_for_deletion():
				continue
			if node.is_in_group("ghost") or removed.has(node.get_instance_id()):
				continue
			# Authored scene objects (owner != null) and fixed appliances
			# are never swept — the snapshot doesn't always contain them,
			# so freeing them would leave the client with no dispenser at all.
			if node.owner != null or node.is_in_group("fixed_object"):
				continue
			var ctype := SaveManager.get_container_type(node)
			if group_name == "container" and not SaveManager.is_known_container_type(ctype):
				continue
			removed[node.get_instance_id()] = true
			_node_cache.erase(node.name)
			# queue_free() first so tree_exited sees is_queued_for_deletion()
			# and the net_id registration is dropped alongside the node.
			node.queue_free()
			var parent := node.get_parent()
			if parent != null:
				parent.remove_child(node)
	# NPCs are always dynamic — the snapshot's npc list is authoritative,
	# so every local one is rebuilt (or dropped if the host already lost it).
	for group_name in ["customers", "pedestrians"]:
		for node in get_tree().get_nodes_in_group(group_name):
			if not is_instance_valid(node) or node.is_queued_for_deletion():
				continue
			_node_cache.erase(node.name)
			node.queue_free()
			var parent := node.get_parent()
			if parent != null:
				parent.remove_child(node)


func _spawn_container_from_snapshot(entry: Dictionary, root: Node) -> void:
	var scene_path: String = entry.get("scene_path", "")
	if scene_path == "":
		return
	var scene := _get_scene(scene_path)
	if scene == null:
		return
	var obj_name: String = entry.get("name", "")
	# If an object with this name already exists under the expected root,
	# update its transform/contents instead of spawning a duplicate —
	# UNLESS it's queued for deletion: _clear_client_world_objects frees
	# deferred, so a dying authored node would be "updated" then still
	# deleted, leaving the client with no copy at all.
	# Recursive: authored containers nest under stand/house subtrees, not
	# directly under root — a shallow lookup would miss them and spawn a
	# duplicate on top of the authored copy.
	var authored_path: String = entry.get("authored_path", "")
	var existing: Node = (
		root.get_node_or_null(NodePath(authored_path)) if authored_path != "" else null
	)
	if existing == null:
		for candidate in root.find_children(obj_name, "", true, false):
			if candidate.is_queued_for_deletion() or candidate.is_in_group("ghost"):
				continue
			if candidate.scene_file_path != scene_path:
				continue
			if (
				"stand_owner" in candidate
				and str(candidate.stand_owner) != str(entry.get("stand_owner", ""))
			):
				continue
			var candidate_id := get_net_id(candidate)
			if candidate_id >= 0 and candidate_id != int(entry.get("net_id", -1)):
				continue
			existing = candidate
			break
	if existing != null and not existing.is_queued_for_deletion():
		_update_container_from_snapshot(existing, entry)
		return
	var instance := scene.instantiate()
	if instance is Lemonader:
		instance.machine_state = entry.get("machine_state", instance.machine_state).duplicate(true)
	# Set state BEFORE add_child so _ready() sees correct values
	var ctype: String = entry.get("ctype", "")
	if instance is CupStack:
		instance.starting_count = int(entry.get("current_count", instance.starting_count))
	if instance is WaterDispenser:
		instance.water_fillings = int(entry.get("water_fillings", instance.water_fillings))
		instance.call_deferred("_update_water_visual")
	if instance is Press:
		instance.fruit_type = entry.get("fruit_type", "")
		instance.fruit_count = float(entry.get("fruit_count", 0.0))
	if instance is IngredientBin:
		instance.ingredient_type = entry.get("ingredient_type", "")
	if "stand_owner" in instance:
		instance.stand_owner = entry.get("stand_owner", "")
	# Apply scale before adding to tree
	var scl: Array = entry.get("scale", [1.0, 1.0, 1.0])
	if scl.size() >= 3:
		instance.scale = Vector3(scl[0], scl[1], scl[2])
	instance.name = obj_name
	var net_id: int = entry.get("net_id", -1)
	if net_id >= 0:
		instance.set_meta(NET_ID_META, net_id)
		_net_id_to_node[net_id] = weakref(instance)
		_node_to_net_id[instance] = net_id
		instance.tree_exited.connect(_on_net_object_tree_exited.bind(net_id))
	root.add_child(instance)
	var pos: Array = entry.get("position", [0, 0, 0])
	var rot: Array = entry.get("rotation", [0, 0, 0])
	instance.global_position = Vector3(pos[0], pos[1], pos[2])
	instance.global_rotation = Vector3(
		rot[0] if rot.size() > 0 else 0.0,
		rot[1] if rot.size() > 1 else 0.0,
		rot[2] if rot.size() > 2 else 0.0,
	)
	instance.add_to_group("container")
	# Restore contents AFTER _ready() has run
	if instance is FruitBin:
		var fb := instance as FruitBin
		var amounts: Array = entry.get("fruit_amounts", [])
		fb.fruit_amounts.clear()
		for pair in amounts:
			if pair is Array and pair.size() >= 2:
				fb.fruit_amounts[pair[0]] = pair[1]
		fb.update_display()
	elif instance is IngredientBin:
		var ib := instance as IngredientBin
		ib.current_amount = float(entry.get("current_amount", 0.0))
		ib.update_display()
	elif instance is Pitcher:
		var p := instance as Pitcher
		p.fruit_type = entry.get("fruit_type", "")
		p.fruit_count = float(entry.get("fruit_count", 0.0))
		p.water = float(entry.get("water", 0.0))
		p.sugar = float(entry.get("sugar", 0.0))
		p.ice = float(entry.get("ice", 0.0))
		p.cups_poured = int(entry.get("cups_poured", 0))
		p.state = int(entry.get("pitcher_state", 0)) as Pitcher.PitcherState
		p.serving_recipe = entry.get("serving_recipe", { }).duplicate(true)
		p.add_to_group("pitcher")
		p.set_pitcher_visible(true)
		p.sync_fill_display()
		p.update_liquid_color()
		p.call_deferred("update_label")
	elif instance is Cup:
		(
			instance as Cup
		).restore_state(
			int(entry.get("cup_state", 0)),
			entry.get("cup_recipe", { }),
			entry.get("fill_color", (instance as Cup).fill_color),
		)
	# Cache for fast lookup
	_node_cache[instance.name] = instance


## Update an existing container (e.g. default scene object) from a snapshot
## entry instead of spawning a duplicate.
func _update_container_from_snapshot(existing: Node, entry: Dictionary) -> void:
	var net_id: int = entry.get("net_id", -1)
	if net_id >= 0:
		var previous_id := get_net_id(existing)
		if previous_id >= 0 and previous_id != net_id:
			_net_id_to_node.erase(previous_id)
			_placed_objects.erase(previous_id)
			var previous_callback := _on_net_object_tree_exited.bind(previous_id)
			if existing.tree_exited.is_connected(previous_callback):
				existing.tree_exited.disconnect(previous_callback)
		existing.set_meta(NET_ID_META, net_id)
		_net_id_to_node[net_id] = weakref(existing)
		_node_to_net_id[existing] = net_id
		var callback := _on_net_object_tree_exited.bind(net_id)
		if not existing.tree_exited.is_connected(callback):
			existing.tree_exited.connect(callback)
	var pos: Array = entry.get("position", [0, 0, 0])
	var rot: Array = entry.get("rotation", [0, 0, 0])
	var scl: Array = entry.get("scale", [1.0, 1.0, 1.0])
	if existing is Node3D:
		existing.global_position = Vector3(pos[0], pos[1], pos[2])
		existing.global_rotation = Vector3(
			rot[0] if rot.size() > 0 else 0.0,
			rot[1] if rot.size() > 1 else 0.0,
			rot[2] if rot.size() > 2 else 0.0,
		)
		if scl.size() >= 3:
			existing.scale = Vector3(scl[0], scl[1], scl[2])
	if "stand_owner" in existing:
		existing.stand_owner = entry.get("stand_owner", "")
	if existing is FruitBin:
		var fb := existing as FruitBin
		var amounts: Array = entry.get("fruit_amounts", [])
		fb.fruit_amounts.clear()
		for pair in amounts:
			if pair is Array and pair.size() >= 2:
				fb.fruit_amounts[pair[0]] = pair[1]
		fb.update_display()
	elif existing is IngredientBin:
		var ib := existing as IngredientBin
		ib.current_amount = float(entry.get("current_amount", 0.0))
		ib.update_display()
	elif existing is Pitcher:
		var p := existing as Pitcher
		p.fruit_type = entry.get("fruit_type", "")
		p.fruit_count = float(entry.get("fruit_count", 0.0))
		p.water = float(entry.get("water", 0.0))
		p.sugar = float(entry.get("sugar", 0.0))
		p.ice = float(entry.get("ice", 0.0))
		p.cups_poured = int(entry.get("cups_poured", 0))
		p.state = int(entry.get("pitcher_state", 0)) as Pitcher.PitcherState
		p.serving_recipe = entry.get("serving_recipe", { }).duplicate(true)
		p.add_to_group("pitcher")
		p.set_pitcher_visible(true)
		p.sync_fill_display()
		p.update_liquid_color()
		p.call_deferred("update_label")
	elif existing is Cup:
		(
			existing as Cup
		).restore_state(
			int(entry.get("cup_state", 0)),
			entry.get("cup_recipe", { }),
			entry.get("fill_color", (existing as Cup).fill_color),
		)
	elif existing is CupStack:
		existing.current_count = int(entry.get("current_count", existing.current_count))
		existing._update_display()
	elif existing is Lemonader:
		existing.machine_state = entry.get("machine_state", existing.machine_state).duplicate(true)
		existing.refresh_display()
	elif existing is WaterDispenser:
		existing.water_fillings = int(entry.get("water_fillings", existing.water_fillings))
		existing._pending_snap_pitcher_net_id = int(entry.get("snapped_pitcher_net_id", -1))
		existing.call_deferred("_update_water_visual")
	elif existing is Press:
		existing.fruit_type = entry.get("fruit_type", "")
		existing.fruit_count = float(entry.get("fruit_count", 0.0))
		existing._pending_snap_pitcher_net_id = int(entry.get("snapped_pitcher_net_id", -1))
	_node_cache[existing.name] = existing


func _spawn_supply_box_from_snapshot(entry: Dictionary, root: Node) -> void:
	var scene := _get_scene("res://scenes/objects/supply_box.tscn")
	if scene == null:
		return
	var box_name: String = entry.get("name", "")
	var existing := root.get_node_or_null(box_name) as SupplyBox
	if existing != null and not existing.is_queued_for_deletion():
		_update_supply_box_from_snapshot(existing, entry)
		return
	var box := scene.instantiate() as SupplyBox
	box.ingredient_type = entry.get("ingredient_type", "lemon")
	box.quantity = float(entry.get("quantity", 10.0))
	box.is_equipment = bool(entry.get("is_equipment", false))
	box.equipment_type = entry.get("equipment_type", "")
	box.is_trash_box = bool(entry.get("is_trash_box", false))
	box.trash_value = float(entry.get("trash_value", 0.0))
	box.trash_type = str(entry.get("trash_type", "empty_box"))
	box.stand_owner = entry.get("stand_owner", "")
	var scl: Array = entry.get("scale", [1.0, 1.0, 1.0])
	if scl.size() >= 3:
		box.scale = Vector3(scl[0], scl[1], scl[2])
	box.name = box_name
	var net_id: int = entry.get("net_id", -1)
	if net_id >= 0:
		box.set_meta(NET_ID_META, net_id)
		_net_id_to_node[net_id] = weakref(box)
		_node_to_net_id[box] = net_id
		box.tree_exited.connect(_on_net_object_tree_exited.bind(net_id))
	root.add_child(box)
	var pos: Array = entry.get("position", [0, 0, 0])
	var rot: Array = entry.get("rotation", [0, 0, 0])
	box.global_position = Vector3(pos[0], pos[1], pos[2])
	box.global_rotation = Vector3(
		rot[0] if rot.size() > 0 else 0.0,
		rot[1] if rot.size() > 1 else 0.0,
		rot[2] if rot.size() > 2 else 0.0,
	)
	box.add_to_group("supply_box")
	_node_cache[box.name] = box
	# Restore delivery grid slot metas so clients can release the slot
	# when picking up the box.
	var cell_idx: int = entry.get("delivery_cell_idx", -1)
	if cell_idx >= 0:
		box.set_meta("delivery_cell_idx", cell_idx)
		var grid_path_str: String = entry.get("delivery_grid_path", "")
		if grid_path_str != "":
			box.set_meta("delivery_grid_path", NodePath(grid_path_str))


func _spawn_trash_item_from_snapshot(entry: Dictionary, root: Node) -> void:
	var scene_path: String = entry.get("scene_path", "")
	if scene_path == "":
		return
	var scene := _get_scene(scene_path)
	if scene == null:
		return
	var item_name: String = entry.get("name", "")
	var existing := root.get_node_or_null(item_name)
	if existing != null:
		var pos0: Array = entry.get("position", [0, 0, 0])
		existing.global_position = Vector3(pos0[0], pos0[1], pos0[2])
		return
	var item := scene.instantiate() as TrashItem
	if item == null:
		return
	item.trash_type = entry.get("trash_type", "trash")
	item.trash_variant = entry.get("trash_variant", "")
	item.trash_value = float(entry.get("trash_value", 0.10))
	item.name = item_name
	var net_id: int = entry.get("net_id", -1)
	if net_id >= 0:
		item.set_meta(NET_ID_META, net_id)
		_net_id_to_node[net_id] = weakref(item)
		_node_to_net_id[item] = net_id
		item.tree_exited.connect(_on_net_object_tree_exited.bind(net_id))
	root.add_child(item)
	var pos: Array = entry.get("position", [0, 0, 0])
	var rot: Array = entry.get("rotation", [0, 0, 0])
	item.global_position = Vector3(pos[0], pos[1], pos[2])
	item.global_rotation = Vector3(
		rot[0] if rot.size() > 0 else 0.0,
		rot[1] if rot.size() > 1 else 0.0,
		rot[2] if rot.size() > 2 else 0.0,
	)
	_node_cache[item.name] = item


## Update an existing supply box from a snapshot entry instead of spawning
## a duplicate.
func _update_supply_box_from_snapshot(existing: SupplyBox, entry: Dictionary) -> void:
	var net_id: int = entry.get("net_id", -1)
	if net_id >= 0 and _get_net_id(existing) < 0:
		existing.set_meta(NET_ID_META, net_id)
		_net_id_to_node[net_id] = weakref(existing)
		_node_to_net_id[existing] = net_id
		existing.tree_exited.connect(_on_net_object_tree_exited.bind(net_id))
	existing.ingredient_type = entry.get("ingredient_type", "lemon")
	existing.quantity = float(entry.get("quantity", 10.0))
	existing.is_equipment = bool(entry.get("is_equipment", false))
	existing.equipment_type = entry.get("equipment_type", "")
	existing.is_trash_box = bool(entry.get("is_trash_box", false))
	existing.trash_value = float(entry.get("trash_value", 0.0))
	existing.trash_type = str(entry.get("trash_type", "empty_box"))
	existing.stand_owner = entry.get("stand_owner", existing.stand_owner)
	var pos: Array = entry.get("position", [0, 0, 0])
	var rot: Array = entry.get("rotation", [0, 0, 0])
	var scl: Array = entry.get("scale", [1.0, 1.0, 1.0])
	existing.global_position = Vector3(pos[0], pos[1], pos[2])
	existing.global_rotation = Vector3(
		rot[0] if rot.size() > 0 else 0.0,
		rot[1] if rot.size() > 1 else 0.0,
		rot[2] if rot.size() > 2 else 0.0,
	)
	if scl.size() >= 3:
		existing.scale = Vector3(scl[0], scl[1], scl[2])
	existing.update_metrics()
	_node_cache[existing.name] = existing
	# Restore delivery grid slot metas for existing boxes too.
	var cell_idx: int = entry.get("delivery_cell_idx", -1)
	if cell_idx >= 0:
		existing.set_meta("delivery_cell_idx", cell_idx)
		var grid_path_str: String = entry.get("delivery_grid_path", "")
		if grid_path_str != "":
			existing.set_meta("delivery_grid_path", NodePath(grid_path_str))


## The node where world objects should be added. All spawned world objects
## go here so they're easy to find and manage.
func get_world_objects() -> Node:
	var root := get_tree().current_scene
	if root == null:
		return null
	return root.get_node_or_null("WorldObjects")


## Meta keys marking a client-side predicted spawn — a purely visual,
## non-interactive stand-in shown until the host's authoritative spawn
## arrives (or an expiry timer removes it if the request was rejected).
const PREDICTED_META := &"_predicted_spawn"
const PREDICTED_SCENE_META := &"_predicted_scene"
const PREDICTED_EXPIRE_SEC := 5.0
var _predict_counter := 0


## Request a spawn from any peer. On the host, spawns directly and returns
## the node. On a client, sends an RPC to the host to spawn. With predict
## (default), the client immediately returns a local non-interactive
## stand-in so placements feel instant; the real object replaces it when
## the authoritative spawn arrives via _spawn_on_clients.
## All player-placed objects should use this instead of instantiating locally.
func request_spawn(
	scene_path: String,
	pos: Vector3,
	rot: Vector3,
	state: Dictionary = { },
	predict: bool = true,
) -> Node:
	GameLog.mark("spawn:" + scene_path.get_file())
	if is_host():
		return spawn_networked(scene_path, get_world_objects(), pos, rot, state)
	_request_host(&"_rpc_request_spawn", [scene_path, pos, rot, state])
	if predict:
		return _spawn_predicted(scene_path, pos, rot, state)
	return null


## Client-side optimistic stand-in for a requested spawn. Visual only:
## all collision/interaction is disabled, it is tagged "ghost" (skipped by
## snapshots), and it frees itself after PREDICTED_EXPIRE_SEC if the
## authoritative spawn never arrives (request rejected or dropped).
func _spawn_predicted(scene_path: String, pos: Vector3, rot: Vector3, state: Dictionary) -> Node:
	var scene := _get_scene(scene_path)
	if scene == null:
		return null
	var obj := scene.instantiate()
	var clean_state := state.duplicate()
	clean_state.erase("_net_groups")
	clean_state.erase("_net_scale")
	clean_state.erase("_net_fruit_amounts")
	clean_state.erase("_net_pitcher_recipe")
	clean_state.erase("_net_delivery_cell_idx")
	clean_state.erase("_net_delivery_grid_path")
	clean_state.erase("_net_place_fx")
	for key in clean_state:
		obj.set(key, clean_state[key])
	obj.name = "predicted_%d" % _predict_counter
	_predict_counter += 1
	obj.set_meta(PREDICTED_META, true)
	obj.set_meta(PREDICTED_SCENE_META, scene_path)
	obj.add_to_group("ghost")
	_disable_predicted_collisions(obj)
	var parent := get_world_objects()
	if parent == null:
		parent = get_tree().current_scene
	parent.add_child(obj)
	# Re-disable after _ready() in case the object builds runtime colliders
	# (e.g. CupStack._build_slot_colliders()).
	_disable_predicted_collisions(obj)
	obj.global_position = pos
	obj.global_rotation = rot
	obj.reset_physics_interpolation()
	var net_scale: Vector3 = state.get("_net_scale", Vector3.ZERO)
	if net_scale != Vector3.ZERO:
		obj.scale = net_scale
	var wr: WeakRef = weakref(obj)
	get_tree().create_timer(PREDICTED_EXPIRE_SEC).timeout.connect(
		func():
			var n: Node = wr.get_ref()
			if n != null and is_instance_valid(n):
				n.queue_free(),
	)
	return obj


func _disable_predicted_collisions(node: Node) -> void:
	if node is CollisionObject3D:
		node.collision_layer = 0
		node.collision_mask = 0
		if node is Area3D:
			node.monitoring = false
			node.monitorable = false
	for child in node.get_children():
		_disable_predicted_collisions(child)


## Remove the closest predicted stand-in matching a freshly arrived
## authoritative spawn, so the real object doesn't duplicate it.
func _consume_predicted(scene_path: String, pos: Vector3) -> void:
	var world := get_world_objects()
	if world == null:
		return
	var best: Node3D = null
	var best_dist := 0.75
	for child in world.get_children():
		if not child is Node3D:
			continue
		if not child.has_meta(PREDICTED_META):
			continue
		if child.get_meta(PREDICTED_SCENE_META) != scene_path:
			continue
		var d := (child as Node3D).global_position.distance_to(pos)
		if d < best_dist:
			best_dist = d
			best = child
	if best != null:
		best.queue_free()


func can_peer_use_object(obj: Node, peer_id: int) -> bool:
	if obj == null or not is_instance_valid(obj) or obj.is_queued_for_deletion():
		return false
	var root := get_tree().current_scene
	var player := root.get_node_or_null("Players/" + str(peer_id)) as Player if root else null
	if player == null or (
		player.assigned_stand == null and player.assigned_stand_name == ""
	):
		return false
	if obj is SupplyBox:
		return true
	var target := obj
	while target != null:
		if target is Interactable:
			return target.can_player_use(player)
		if target is StandUnit:
			if player.assigned_stand != null and is_instance_valid(player.assigned_stand):
				return player.assigned_stand == target
			return player.assigned_stand_name == target.name
		target = target.get_parent()
	return false


@rpc("any_peer", "reliable")
func _rpc_request_spawn(scene_path: String, pos: Vector3, rot: Vector3, state: Dictionary) -> void:
	if not is_host():
		return
	var authoritative_state := state.duplicate(true)
	var sender := multiplayer.get_remote_sender_id()
	var root := get_tree().current_scene
	var player := root.get_node_or_null("Players/" + str(sender)) as Player if root else null
	if player == null:
		return
	var stand_name := player.assigned_stand_name
	if player.assigned_stand != null and is_instance_valid(player.assigned_stand):
		stand_name = player.assigned_stand.name
	if stand_name == "":
		return
	authoritative_state["stand_owner"] = stand_name
	spawn_networked(scene_path, get_world_objects(), pos, rot, authoritative_state)


## Client→host request to fill a cup from a pitcher. Routed through this
## autoload (stable path on every peer) because a pitcher-node RPC resolves
## by node path, which can differ between peers — e.g. a snapshot-restored
## pitcher sits at the scene root on the client while the host's copy is
## snapped under a press/dispenser — so the request would silently drop.
func request_pitcher_fill_cup(peer_id: int, pitcher_net_id: int) -> void:
	_request_host(&"_rpc_request_pitcher_fill_cup", [peer_id, pitcher_net_id])


@rpc("any_peer", "reliable")
func _rpc_request_pitcher_fill_cup(peer_id: int, pitcher_net_id: int) -> void:
	if not is_host():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != peer_id:
		return
	var root := get_tree().current_scene
	var player := (root.get_node_or_null("Players/" + str(peer_id)) as Player if root else null)
	var pitcher := find_node_by_net_id(pitcher_net_id) as Pitcher
	if player == null or pitcher == null:
		GameLog.log(
			"[WorldSync] pitcher fill dropped: player=%s pitcher=%s net_id=%d peer=%d"
			% [str(player), str(pitcher), pitcher_net_id, peer_id]
		)
		deliver_pitcher_fill_result(peer_id, pitcher_net_id, { })
		return
	if not can_peer_use_object(pitcher, sender):
		deliver_pitcher_fill_result(peer_id, pitcher_net_id, { })
		return
	pitcher.fill_cup_for_player(player)


## Host→owning-client fill result. Carries the pitcher net_id so the
## client's copy clears its _fill_request_pending flag.
func deliver_pitcher_fill_result(peer_id: int, pitcher_net_id: int, recipe: Dictionary) -> void:
	if multiplayer.multiplayer_peer == null:
		return
	_rpc_pitcher_fill_result.rpc_id(peer_id, pitcher_net_id, recipe)


## Client → host machine action (Lemonader / FruitOMatic) routed by net_id
## through WorldSync so parent-path differences (e.g. snapshot-restored
## machines under Main vs WorldObjects or Workstation) never drop RPCs.
func request_machine_action(machine: Node, action: String, origin: Vector3) -> void:
	var net_id := get_net_id(machine)
	if net_id < 0:
		var local := get_local_player() as Player
		if local != null:
			local.held_item_data.erase("pickup_pending")
			local.held_item_data.erase("pickup_pending_token")
		return
	_request_host(&"_rpc_request_machine_action", [net_id, action, origin])


@rpc("any_peer", "reliable")
func _rpc_request_machine_action(net_id: int, action: String, origin: Vector3) -> void:
	if not is_host():
		return
	var sender := multiplayer.get_remote_sender_id()
	var machine := find_node_by_net_id(net_id)
	if machine == null or not machine.has_method("execute_action"):
		deliver_machine_action_result(sender, net_id, action, false, 0.0, { }, "")
		return
	for node in get_tree().get_nodes_in_group("player"):
		if node is Player and node.get_multiplayer_authority() == sender:
			machine.execute_action(node, action, origin)
			return
	deliver_machine_action_result(sender, net_id, action, false, 0.0, { }, "")


func deliver_machine_action_result(
	peer_id: int,
	machine_net_id: int,
	action: String,
	success: bool,
	applied: float,
	output: Dictionary,
	message: String,
) -> void:
	if multiplayer.multiplayer_peer == null:
		return
	_rpc_machine_action_result.rpc_id(
		peer_id,
		machine_net_id,
		action,
		success,
		applied,
		output,
		message,
	)


@rpc("authority", "reliable")
func _rpc_machine_action_result(
	machine_net_id: int,
	action: String,
	success: bool,
	applied: float,
	output: Dictionary,
	message: String,
) -> void:
	var machine := find_node_by_net_id(machine_net_id)
	if machine != null and machine.has_method("apply_action_result"):
		machine.apply_action_result(action, success, applied, output, message)
		return
	var player := get_local_player() as Player
	if player != null:
		player.held_item_data.erase("pickup_pending")
		player.held_item_data.erase("pickup_pending_token")
	if message != "":
		EventBus.interaction_hint_changed.emit(message)


@rpc("authority", "reliable")
func _rpc_pitcher_fill_result(pitcher_net_id: int, recipe: Dictionary) -> void:
	var pitcher := find_node_by_net_id(pitcher_net_id) as Pitcher
	if pitcher != null:
		pitcher.apply_fill_cup_result(recipe)
		return
	# Pitcher gone (despawned mid-request) — still deliver the cup so the
	# player isn't left empty-handed after the host already poured it, or
	# roll back the client's predicted cup if the fill was rejected.
	if recipe.is_empty():
		var local_fail := get_local_player() as Player
		if (
			local_fail != null and local_fail.inventory != null
			and local_fail.held_item == HeldItem.CUP_FILLED
			and local_fail.held_item_data.get("fill_predicted", false)
		):
			local_fail.inventory.set_held(HeldItem.CUP_EMPTY, { }, Cup.make_hand_mesh(false))
		return
	var local := get_local_player() as Player
	if local == null or local.inventory == null:
		return
	var cup_color: Color = recipe.get("color", Color(0.0, 0.0, 0.0, -1.0))
	local.inventory.set_held(
		HeldItem.CUP_FILLED,
		{ "recipe": recipe },
		Cup.make_hand_mesh(true, cup_color),
	)


## Mirror the local player's held-item state to the host so the remote
## player node's hand slot shows/clears the same item. Without this the
## host's copy of a remote player kept showing e.g. the filled cup mesh
## forever after the owner dropped it (a host-side sale was the only path
## that ever cleared it).
func request_held_item_sync(item_type: int, data: Dictionary) -> void:
	_request_host(&"_rpc_held_item_sync", [item_type, _rpc_safe_dict(data)])


## Strip values Godot can't encode over RPC (node refs, callables, RIDs)
## so held-item mirroring never errors on ad-hoc data like source_node.
## Public wrapper for callers outside this class that need the same
## RPC-safe serialization (e.g. player inventory held-item mirroring).
func rpc_safe_dict(data: Dictionary) -> Dictionary:
	return _rpc_safe_dict(data)


## True while a world snapshot is being applied to the scene. Callers
## waiting on spawn/net-id recovery (e.g. held-inventory restore) can
## poll this instead of reaching into the private flag.
func is_snapshot_applying() -> bool:
	return _snapshot_applying


func _rpc_safe_dict(data: Dictionary) -> Dictionary:
	var out := { }
	for key in data:
		var v: Variant = data[key]
		if v is Object or v is Callable or v is Signal or v is RID:
			continue
		if v is Dictionary:
			out[key] = _rpc_safe_dict(v)
		elif v is Array:
			var arr: Array = []
			var clean := true
			for item in v:
				if item is Object or item is Callable or item is Signal or item is RID:
					clean = false
					break
				arr.append(item)
			if clean:
				out[key] = arr
		else:
			out[key] = v
	return out


@rpc("any_peer", "reliable")
func _rpc_held_item_sync(item_type: int, data: Dictionary) -> void:
	if not is_host():
		return
	var sender := multiplayer.get_remote_sender_id()
	var root := get_tree().current_scene
	var player := (root.get_node_or_null("Players/" + str(sender)) as Player if root else null)
	if player == null or player.inventory == null:
		return
	# No mesh — held items are first-person only and never rendered on
	# remote player nodes (set_held refuses to attach on non-authority
	# peers anyway). The state sync matters so host-side logic (e.g.
	# customer serve checks) sees the correct held_item/data.
	player.inventory.set_held(item_type, data)


func request_pitcher_snap(target: Node, recipe: Dictionary, stand_owner: String) -> void:
	if target == null or not is_instance_valid(target):
		return
	var net_id := get_net_id(target)
	var target_type := "press" if target is Press else "water_dispenser"
	if is_host():
		var accepted := _apply_pitcher_snap(net_id, target_type, recipe, stand_owner)
		_apply_pitcher_snap_result(accepted, target_type)
	else:
		_request_host(&"_rpc_request_pitcher_snap", [net_id, target_type, recipe, stand_owner])


@rpc("any_peer", "reliable")
func _rpc_request_pitcher_snap(
	net_id: int,
	target_type: String,
	recipe: Dictionary,
	stand_owner: String,
) -> void:
	if not is_host():
		return
	var requester := multiplayer.get_remote_sender_id()
	var root := get_tree().current_scene
	var player := root.get_node_or_null("Players/" + str(requester)) as Player if root else null
	if player != null:
		if player.assigned_stand != null and is_instance_valid(player.assigned_stand):
			stand_owner = player.assigned_stand.name
		elif player.assigned_stand_name != "":
			stand_owner = player.assigned_stand_name
	var accepted := (
		can_peer_use_object(_find_node_by_net_id(net_id), requester)
		and _apply_pitcher_snap(net_id, target_type, recipe, stand_owner)
	)
	_apply_pitcher_snap_result.rpc_id(requester, accepted, target_type)


func _apply_pitcher_snap(
	net_id: int,
	target_type: String,
	recipe: Dictionary,
	stand_owner: String,
) -> bool:
	var target := _find_node_by_net_id(net_id)
	if target == null:
		GameLog.log("[SYNC-DIAG] pitcher snap rejected: no node for net_id=%d" % net_id)
		return false
	if target is Interactable and target.stand_owner != "" and target.stand_owner != stand_owner:
		GameLog.log(
			"[SYNC-DIAG] pitcher snap rejected: owner '%s' != requester '%s'"
			% [target.stand_owner, stand_owner]
		)
		return false
	if target_type == "press" and target is Press:
		return target.apply_pitcher_snap_request(recipe, stand_owner)
	if target_type == "water_dispenser" and target is WaterDispenser:
		return target.apply_pitcher_snap_request(recipe, stand_owner)
	GameLog.log(
		"[SYNC-DIAG] pitcher snap rejected: type '%s' doesn't match node '%s'"
		% [target_type, target.name]
	)
	return false


@rpc("authority", "call_local", "reliable")
func _apply_pitcher_snap_result(accepted: bool, target_type: String) -> void:
	var player := get_local_player()
	if player == null or player.held_item != HeldItem.CONTAINER:
		return
	if player.held_item_data.get("container_type", "") != "pitcher":
		return
	if not player.held_item_data.get("snap_pending", false):
		return
	player.held_item_data.erase("snap_pending")
	if accepted:
		player.placement._destroy_ghost()
		player.inventory.clear_held()
	else:
		var label := tr("Press") if target_type == "press" else tr("Water dispenser")
		EventBus.interaction_hint_changed.emit(tr("%s could not accept pitcher") % label)


func request_container_action(obj: Node, action: String, args: Array) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	var net_id := get_net_id(obj)
	if is_host():
		_apply_container_action(net_id, action, args)
	else:
		GameLog.log(
			"[Deposit] client request: %s %s net_id=%d args=%s"
			% [obj.name, action, net_id, str(args)]
		)
		_request_host(&"_rpc_request_container_action", [net_id, action, args])


@rpc("any_peer", "reliable")
func _rpc_request_container_action(net_id: int, action: String, args: Array) -> void:
	if not is_host():
		return
	if not can_peer_use_object(_find_node_by_net_id(net_id), multiplayer.get_remote_sender_id()):
		if action in ["add", "refill"]:
			_confirm_deposit(net_id, 0.0, _deposit_request_amount(args))
		return
	_apply_container_action(net_id, action, args)


## Units a deposit request asked for. FruitBin "add" args are
## [fruit_type, qty, pos]; IngredientBin/CupStack "add" are [qty, pos];
## WaterDispenser "refill" is [qty].
static func _deposit_request_amount(args: Array) -> float:
	if args.is_empty():
		return 0.0
	if args[0] is String:
		return float(args[1]) if args.size() > 1 else 0.0
	return float(args[0])


func _apply_container_action(net_id: int, action: String, args: Array) -> void:
	var obj := _find_node_by_net_id(net_id)
	if obj == null:
		GameLog.log(
			"[Deposit] host DROPPED %s net_id=%d args=%s sender=%d"
			% [action, net_id, str(args), multiplayer.get_remote_sender_id()]
		)
		# Release the client's deposit reservation so its box isn't locked.
		if action in ["add", "refill"]:
			_confirm_deposit(net_id, 0.0, _deposit_request_amount(args))
		return
	elif obj is IngredientBin or obj is FruitBin:
		GameLog.log(
			"[Deposit] host apply: %s %s net_id=%d args=%s -> cur=%s"
			% [
				obj.name,
				action,
				net_id,
				str(args),
				(
					str(obj.current_amount)
					if obj is IngredientBin
					else str((obj as FruitBin).fruit_amounts)
				),
			]
		)
	if obj is IngredientBin:
		if action == "add" and args.size() >= 2:
			var before: float = obj.current_amount
			obj.apply_add_amount(float(args[0]), args[1] as Vector3)
			obj.sync_state_to_peers(args[1] as Vector3)
			_confirm_deposit(net_id, obj.current_amount - before, float(args[0]))
		elif action == "take" and not args.is_empty():
			obj.apply_take_amount(float(args[0]))
			obj.sync_state_to_peers()
	elif obj is FruitBin:
		if action == "add" and args.size() >= 3:
			var ft := str(args[0])
			var before := float(obj.fruit_amounts.get(ft, 0.0))
			obj.add_amount(ft, float(args[1]), args[2] as Vector3)
			_confirm_deposit(
				net_id, float(obj.fruit_amounts.get(ft, 0.0)) - before, float(args[1])
			)
		elif action == "take" and args.size() >= 2:
			obj.take_amount(str(args[0]), float(args[1]))
	elif obj is CupStack:
		if action == "add" and args.size() >= 1:
			var pos: Vector3 = args[1] if args.size() > 1 else Vector3.ZERO
			var before: int = obj.current_count
			obj.apply_add_cups(int(args[0]), pos)
			sync_property(obj, "current_count", obj.current_count)
			if pos != Vector3.ZERO:
				sync_call(obj, "_play_fly_in", [pos, before])
			else:
				sync_call(obj, "_update_display")
			_confirm_deposit(net_id, obj.current_count - before, float(args[0]))
	elif obj is WaterDispenser:
		if action == "refill" and not args.is_empty():
			var before: int = obj.water_fillings
			obj.apply_refill(int(args[0]))
			_confirm_deposit(net_id, float(obj.water_fillings - before), float(args[0]))
		elif action == "start_fill" and not args.is_empty():
			obj.start_fill(float(args[0]))
		elif action == "finish_fill":
			obj.apply_finish_fill()
		elif action == "take_pitcher":
			obj.clear_snap()
	elif obj is Press:
		if action == "press_load" and args.size() >= 2:
			obj.host_apply_load(str(args[0]), float(args[1]))
		elif action == "press_start":
			obj.host_request_press_start(multiplayer.get_remote_sender_id())


## After applying a client's deposit request, tell the requester how much
## actually landed. The client drains its held box by the CONFIRMED amount
## only — clamped or dropped requests no longer silently eat units.
func _confirm_deposit(net_id: int, applied: float, requested: float) -> void:
	var sender := multiplayer.get_remote_sender_id()
	# 0 means this ran as a direct host call, not inside an RPC context.
	if sender == 0 or sender == multiplayer.get_unique_id():
		return
	_rpc_deposit_confirmed.rpc_id(sender, net_id, applied, requested)


## Client-side: units of the held delivery box not already promised to an
## in-flight deposit request. Rapid clicks during RTT otherwise re-send the
## same final unit(s) because the box isn't drained until the host confirms.
static func get_depositable_amount(player: Node) -> float:
	if player == null:
		return 0.0
	var data: Dictionary = player.held_item_data
	return maxf(
		0.0, float(data.get("amount", 0.0)) - float(data.get("deposit_pending", 0.0))
	)


## Client-side: reserve units of the held box for a deposit request.
func reserve_deposit(player: Node, amount: float) -> void:
	if is_host() or player == null:
		return
	var data: Dictionary = player.held_item_data
	data["deposit_pending"] = float(data.get("deposit_pending", 0.0)) + amount


## Client-side: release a reservation when its confirmation arrives. Returns
## false when the held item has no matching reservation (box swapped, or the
## confirmation belongs to a scoop/cup return), so it must not drain the box.
func _consume_deposit_reservation(player: Node, requested: float) -> bool:
	if player == null or player.inventory == null:
		return false
	if player.held_item != HeldItem.SUPPLY_BOX:
		return false
	var data: Dictionary = player.held_item_data
	if data.get("source", "") != "delivery":
		return false
	var pending := float(data.get("deposit_pending", 0.0))
	if pending + 0.0001 < requested:
		return false
	data["deposit_pending"] = maxf(0.0, pending - requested)
	return true


@rpc("authority", "reliable")
func _rpc_deposit_confirmed(net_id: int, applied: float, requested: float) -> void:
	if not _consume_deposit_reservation(get_local_player(), requested):
		return
	var obj := find_node_by_net_id(net_id)
	if obj != null and obj.has_method("on_deposit_confirmed"):
		obj.on_deposit_confirmed(applied)
		return
	# Bin unresolved on this client — still settle the held box so the
	# units the host accepted don't reappear as a phantom remainder.
	var p := get_local_player()
	if p == null or p.inventory == null:
		return
	if p.held_item != HeldItem.SUPPLY_BOX:
		return
	var remaining := maxf(0.0, float(p.held_item_data.get("amount", 0.0)) - applied)
	if remaining > 0.0:
		p.inventory.update_held_amount(remaining)
	else:
		p.inventory.make_held_trash(Balancing.TRASH_REFUND_EMPTY_BOX, "empty_box")


## Request a despawn from any peer. On the host, despawns directly.
## On a client, sends an RPC to the host.
func request_despawn(obj: Node, confirm_pickup: bool = false) -> void:
	if obj == null or not is_instance_valid(obj):
		GameLog.log("[WorldSync] request_despawn: obj is null/invalid")
		return
	# Default-scene objects get their net ID from the host (via snapshots
	# or spawns). If we don't have one yet, fall back to parent+name and
	# let the host locate it by path.
	var net_id := _get_net_id(obj)
	GameLog.log(
		"[WorldSync] request_despawn name=%s net_id=%d is_host=%s" % [obj.name, net_id, is_host()]
	)
	if is_host():
		despawn_networked(obj)
		return
	var parent_path := _node_path_to_string(obj.get_parent().get_path())
	GameLog.log(
		"[WorldSync] Client sending despawn RPC to host: parent=%s name=%s net_id=%d"
		% [parent_path, obj.name, net_id]
	)
	if net_id >= 0:
		_mark_despawn_pending(net_id)
	_request_host(&"_rpc_request_despawn", [parent_path, obj.name, net_id, confirm_pickup])


@rpc("any_peer", "reliable")
func _rpc_request_despawn(
	parent_path_str: String,
	obj_name: String,
	net_id: int,
	confirm_pickup: bool,
) -> void:
	if not is_host():
		return
	var requester := multiplayer.get_remote_sender_id()
	GameLog.log(
		"[WorldSync] Host received despawn request: parent=%s name=%s net_id=%d"
		% [parent_path_str, obj_name, net_id]
	)
	# Prefer net_id lookup, fall back to name/path for pre-existing scene objects.
	var obj := _find_node_by_net_id(net_id)
	if obj == null:
		var parent := _string_to_node(parent_path_str)
		if parent != null:
			obj = parent.get_node_or_null(obj_name)
	if obj == null:
		# Last-ditch global search by name in case the client's parent path
		# doesn't match the host's tree layout.
		obj = _find_node_by_name_only(obj_name)
	var accepted := can_peer_use_object(obj, requester)
	if accepted and obj.is_in_group("fixed_object"):
		accepted = false
	# A pitcher mid-fill or mid-press is locked on the host too; a client with
	# stale state must not be able to yank it out.
	if accepted and obj is Pitcher and (obj as Pitcher).is_locked_by_press():
		accepted = false
	if accepted and obj is Press and (obj as Press).is_busy():
		accepted = false
	if accepted:
		despawn_networked(obj)
	elif obj == null:
		GameLog.log("[WorldSync] Host despawn: object not found: " + obj_name)
	if confirm_pickup:
		await get_tree().create_timer(0.3).timeout
		if not multiplayer.get_peers().has(requester):
			return
		_confirm_pickup_despawn.rpc_id(requester, accepted, net_id)
		if not accepted:
			sync_world_state_to_peer(requester)


@rpc("authority", "reliable")
func _confirm_pickup_despawn(accepted: bool = true, net_id: int = -1) -> void:
	if not accepted:
		_pending_despawns.erase(net_id)
	var player := get_local_player()
	if player != null:
		if not accepted and player.held_item_data.get("pickup_pending", false):
			player.inventory.clear_held()
		player.held_item_data.erase("pickup_pending")


## Request a thrown-trash pickup from any peer. On the host, picks up
## directly. On a client, sends an RPC to the host.
func request_thrown_trash_pickup(obj: Node, player_path: String) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	var net_id := _get_net_id(obj)
	if is_host():
		_do_thrown_trash_pickup(net_id, player_path)
		return
	_request_host(&"_rpc_request_thrown_trash_pickup", [net_id, player_path])


@rpc("any_peer", "reliable")
func _rpc_request_thrown_trash_pickup(net_id: int, player_path: String) -> void:
	if not is_host():
		return
	var player := _string_to_node(player_path) as Player
	if player == null or player.get_multiplayer_authority() != multiplayer.get_remote_sender_id():
		return
	_do_thrown_trash_pickup(net_id, player_path)


## Host → catching client: put the caught thrown trash in their hand.
func grant_caught_trash(peer_id: int, value: float, type: String) -> void:
	if not is_host() or peer_id == multiplayer.get_unique_id():
		return
	_rpc_grant_caught_trash.rpc_id(peer_id, value, type)


@rpc("authority", "reliable")
func _rpc_grant_caught_trash(value: float, type: String) -> void:
	var p := get_local_player() as Player
	if p == null or p.inventory == null or p.held_item != HeldItem.NONE:
		return
	p.inventory.make_held_trash(value, type, ThrownTrash.make_hand_visual(type))


func _do_thrown_trash_pickup(net_id: int, player_path: String) -> void:
	var obj := _find_node_by_net_id(net_id)
	if obj == null or not is_instance_valid(obj):
		return
	if not obj is ThrownTrash:
		return
	var player := _string_to_node(player_path)
	if player == null or not is_instance_valid(player):
		return
	(obj as ThrownTrash).pickup_by(player)


## Spawn a world object on the host and replicate to all clients.
## 'state' is a Dictionary of property_name -> value pairs to set on the
## object before adding it to the tree (so its _ready sees them).
## Returns the spawned node on the host, null on clients.
func spawn_networked(
	scene_path: String,
	parent: Node,
	global_pos: Vector3,
	global_rot: Vector3,
	state: Dictionary = { },
) -> Node:
	if not is_host():
		return null
	var _t0 := Time.get_ticks_usec()
	var scene := _get_scene(scene_path)
	if scene == null:
		GameLog.log("[WorldSync] Failed to load scene: " + scene_path)
		return null
	var obj := scene.instantiate()
	# Set state BEFORE adding to tree so _ready() sees configured values.
	# Special keys starting with "_net_" are not properties — they're
	# post-spawn actions handled below.
	var net_groups: Array = state.get("_net_groups", [])
	var net_scale: Vector3 = state.get("_net_scale", Vector3.ZERO)
	var net_fruit_amounts: Dictionary = state.get("_net_fruit_amounts", { })
	var net_pitcher_recipe: Dictionary = state.get("_net_pitcher_recipe", { })
	var net_delivery_cell_idx: int = state.get("_net_delivery_cell_idx", -1)
	var net_delivery_grid_path: String = state.get("_net_delivery_grid_path", "")
	var clean_state := state.duplicate()
	clean_state.erase("_net_groups")
	clean_state.erase("_net_scale")
	clean_state.erase("_net_fruit_amounts")
	clean_state.erase("_net_pitcher_recipe")
	clean_state.erase("_net_delivery_cell_idx")
	clean_state.erase("_net_delivery_grid_path")
	clean_state.erase("_net_place_fx")
	for key in clean_state:
		obj.set(key, clean_state[key])
	# Give the object a unique name and stable network ID so despawn and
	# reparenting can find it reliably even when its path changes.
	var base_name := obj.name
	obj.name = base_name + "_" + str(_spawn_counter)
	_spawn_counter += 1
	var net_id := _assign_net_id(obj)
	parent.add_child(obj)
	obj.global_position = global_pos
	obj.global_rotation = global_rot
	obj.reset_physics_interpolation()
	# Apply scale from state if provided, otherwise use the object's current scale
	if net_scale != Vector3.ZERO:
		obj.scale = net_scale
	# Apply post-ready state (fruit amounts, pitcher recipe) AFTER
	# _ready() has run so the object's internal structures are set up.
	if not net_fruit_amounts.is_empty() and obj is FruitBin:
		(obj as FruitBin).fruit_amounts = net_fruit_amounts.duplicate()
		(obj as FruitBin).update_display()
	if not net_pitcher_recipe.is_empty() and obj is Pitcher:
		var p := obj as Pitcher
		p.fruit_type = net_pitcher_recipe.get("fruit_type", "")
		p.fruit_count = net_pitcher_recipe.get("fruit_count", 0.0)
		p.water = net_pitcher_recipe.get("water", 0.0)
		p.sugar = net_pitcher_recipe.get("sugar", 0.0)
		p.ice = net_pitcher_recipe.get("ice", 0.0)
		p.cups_poured = net_pitcher_recipe.get("cups_poured", 0)
		p.serving_recipe = net_pitcher_recipe.get("serving_recipe", { }).duplicate(true)
		p.state = int(net_pitcher_recipe.get("state", int(Pitcher.PitcherState.PREPPING)))
		p.set_pitcher_visible(true)
		p.sync_fill_display()
		p.call_deferred("update_label")
		get_tree().create_timer(0.5).timeout.connect(
			_log_spawned_pitcher.bind(weakref(p)), Object.CONNECT_ONE_SHOT,
		)
	# Restore delivery grid slot metas so clients can release the slot
	# when picking up the box.
	if net_delivery_cell_idx >= 0:
		obj.set_meta("delivery_cell_idx", net_delivery_cell_idx)
		if net_delivery_grid_path != "":
			obj.set_meta("delivery_grid_path", NodePath(net_delivery_grid_path))
	# Apply groups on the host too — client-requested spawns never run the
	# caller's add_to_group() (request_spawn returns null on clients), so
	# without this the host's copy is ungrouped and missing from snapshots.
	for g in net_groups:
		obj.add_to_group(g)
	# Capture the object's scale after adding to the parent (parent's
	# transform may affect it). We'll send this to clients so they
	# match the host's scale.
	var obj_scale: Vector3 = obj.scale
	# Broadcast to clients
	var parent_path := _node_path_to_string(parent.get_path())
	_broadcast(
		&"_spawn_on_clients",
		[scene_path, parent_path, obj.name, net_id, global_pos, global_rot, obj_scale, state],
	)
	GameLog.time_log("spawn_networked:" + scene_path.get_file(), _t0)
	return obj


func _log_spawned_pitcher(pitcher_ref: WeakRef) -> void:
	var pitcher := pitcher_ref.get_ref() as Pitcher
	if pitcher == null:
		return
	var mesh := pitcher.get_node_or_null("LemonadeFill/LemonadeMesh")
	var material := mesh.material_override as ShaderMaterial if mesh is MeshInstance3D else null
	GameLog.log(
		"[DIAG] spawned pitcher %s: vol=%.2f fill_y=%s"
		% [
			pitcher.name,
			pitcher.get_liquid_volume(),
			material.get_shader_parameter("fill_y") if material != null else null,
		]
	)


## Scale-pop juice for player-placed objects: grow from ~zero, slight
## overshoot, settle at the final scale. Objects opt in via the
## "_net_place_fx" spawn-state flag so host and remote clients both see it.
static func play_place_pop(node: Node3D) -> void:
	if node == null or not is_instance_valid(node):
		return
	var target := node.scale
	node.scale = target * 0.01
	# Bind to the SceneTree, not the node — a reparent/remove+re-add would
	# kill a node-bound tween and leave the object stuck at ~0 scale.
	var t := node.get_tree().create_tween()
	t.tween_property(node, "scale", target * 1.12, 0.14) \
			.set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	t.tween_property(node, "scale", target, 0.09) \
			.set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	# Guarantee restoration even if the tween is killed mid-run.
	var node_ref: WeakRef = weakref(node)
	node.get_tree().create_timer(0.4).timeout.connect(
		func() -> void:
			var placed_node := node_ref.get_ref() as Node3D
			if placed_node != null:
				placed_node.scale = target,
		Object.CONNECT_ONE_SHOT,
	)


## Despawn a world object on the host and tell all clients to despawn it too.
## If the object is a SupplyBox, also makes boxes above fall on the host
## and tells clients to do the same.
func despawn_networked(obj: Node) -> void:
	var _t0 := Time.get_ticks_usec()
	if not is_host():
		return
	if obj == null or not is_instance_valid(obj):
		return
	# Make sure default scene objects have a net_id before we broadcast the
	# despawn, so every peer can locate and remove the same object.
	var net_id := _get_net_id(obj)
	if net_id < 0:
		_ensure_default_objects_registered()
		net_id = _get_net_id(obj)
	_mark_despawn_pending(net_id)
	var parent_path := _node_path_to_string(obj.get_parent().get_path())
	var obj_name := obj.name
	# If this is a supply box, release any delivery-grid slot it occupies
	# (host-authoritative) and make boxes above fall on the host AND clients.
	if obj is SupplyBox:
		SupplyBox.release_delivery_slot(obj as SupplyBox)
		SupplyBox.make_boxes_above_pos_fall(obj.global_position)
		_broadcast(&"_sync_boxes_fall", [obj.global_position])
	obj.queue_free()
	_broadcast(&"_despawn_on_clients", [parent_path, obj_name, net_id])
	GameLog.time_log("despawn_networked", _t0)


@rpc("authority", "call_local", "reliable")
func _sync_boxes_fall(box_pos: Vector3) -> void:
	if is_host():
		return
	SupplyBox.make_boxes_above_pos_fall(box_pos)


## Tell all clients to reparent an object to a new parent. Used when
## the host moves an object (e.g. a supply box from the truck grid to
## the world) and clients need to match the hierarchy.
@rpc("authority", "call_local", "reliable")
func reparent_on_clients(
	new_parent_path_str: String,
	obj_name: String,
	net_id: int,
	parent_net_id: int = -1,
) -> void:
	if is_host():
		return
	var obj := _find_node("", obj_name, net_id)
	if obj == null:
		GameLog.log("[WorldSync] Client reparent: object not found: " + obj_name)
		return
	var new_parent: Node = null
	if parent_net_id >= 0:
		new_parent = _find_node_by_net_id(parent_net_id)
	if new_parent == null:
		new_parent = _string_to_node(new_parent_path_str)
	if new_parent == null:
		GameLog.log("[WorldSync] Client reparent: parent not found: " + new_parent_path_str)
		return
	_heal_net_id_mapping(new_parent, parent_net_id)
	var old_pos: Vector3 = obj.global_position
	var old_rot: Vector3 = obj.global_rotation
	obj.get_parent().remove_child(obj)
	new_parent.add_child(obj)
	obj.global_position = old_pos
	obj.global_rotation = old_rot
	# Update cache
	_node_cache[obj_name] = obj
	GameLog.log("[WorldSync] Client reparented %s to %s" % [obj_name, new_parent_path_str])


## Sync item attachments for a workstation across all peers. When a
## player picks up a table, the items on top must be reparented to that
## table on every client so they follow the table when it moves.
## 'item_data' is an Array[Dictionary] of { name, net_id } for attached items.
## 'parent' is the workstation node — multiple stands can hold same-named
## workstations, so its net_id and parent path are sent along for an
## unambiguous lookup on every peer.
func sync_workstation_items(parent: Node, item_data: Array[Dictionary]) -> void:
	var parent_name := parent.name
	var parent_net_id := get_net_id(parent)
	var parent_path := _parent_path_of(parent)
	if not is_host():
		_request_host(
			&"_rpc_request_workstation_items",
			[parent_name, parent_net_id, parent_path, item_data],
		)
		return
	_reparent_workstation_items_on_host(parent_name, parent_net_id, parent_path, item_data)


@rpc("any_peer", "reliable")
func _rpc_request_workstation_items(
	parent_name: String,
	parent_net_id: int,
	parent_path_str: String,
	item_data: Array[Dictionary],
) -> void:
	if not is_host():
		return
	var requester := multiplayer.get_remote_sender_id()
	if not can_peer_use_object(_find_node(parent_path_str, parent_name, parent_net_id), requester):
		return
	var allowed_items: Array[Dictionary] = []
	for entry in item_data:
		var item := _find_node("", str(entry.get("name", "")), int(entry.get("net_id", -1)))
		if can_peer_use_object(item, requester):
			allowed_items.append(entry)
	_reparent_workstation_items_on_host(parent_name, parent_net_id, parent_path_str, allowed_items)


func _reparent_workstation_items_on_host(
	parent_name: String,
	parent_net_id: int,
	parent_path_str: String,
	item_data: Array[Dictionary],
) -> void:
	var parent := _find_node(parent_path_str, parent_name, parent_net_id)
	if parent == null or not is_instance_valid(parent):
		GameLog.log(
			"[WorldSync] Workstation items: parent not found: %s (net_id=%d)"
			% [parent_name, parent_net_id]
		)
		return
	var parent_path := _node_path_to_string(parent.get_path())
	var resolved_parent_net_id := _get_net_id(parent)
	if resolved_parent_net_id < 0:
		# Scene-authored or save-restored workstation may not be
		# registered yet — give it an id now so clients and any
		# later sync resolve this exact instance, not a same-named one.
		resolved_parent_net_id = _assign_net_id(parent)
	for entry in item_data:
		var item_name: String = entry.get("name", "")
		var net_id: int = entry.get("net_id", -1)
		var item := _find_node("", item_name, net_id)
		if item == null or not is_instance_valid(item):
			GameLog.log("[WorldSync] Workstation items: item not found: " + item_name)
			continue
		if item.get_parent() == parent:
			# Already parented on the host, but still broadcast to clients
			# in case they haven't reparented yet (e.g. late joiner or
			# previous reparent RPC was lost).
			_broadcast(
				&"reparent_on_clients",
				[parent_path, item_name, net_id, resolved_parent_net_id],
			)
			continue
		var old_pos: Vector3 = item.global_position
		var old_rot: Vector3 = item.global_rotation
		item.get_parent().remove_child(item)
		parent.add_child(item)
		item.global_position = old_pos
		item.global_rotation = old_rot
		# Tell all clients to do the same reparent
		_broadcast(&"reparent_on_clients", [parent_path, item_name, net_id, resolved_parent_net_id])


## Attach any loose container items resting on a workstation's surface
## to the workstation, so a subsequent move carries them. Runs on every
## peer that applies the move — mirrors the client-side pickup attach in
## PlayerPlacement and acts as the safety net when the pickup-time
## reparent RPC was missed (e.g. the mover is a client and the host's
## attach request never resolved the items).
func _attach_surface_items(obj: Node) -> void:
	if not obj is Workstation:
		return
	var ws := obj as Workstation
	var root := get_tree().current_scene
	var attached_trays: Array[CupTray] = []
	var attached_presses: Array[Press] = []
	for item in get_tree().get_nodes_in_group("container"):
		if item == obj or obj.is_ancestor_of(item):
			if item is CupTray:
				attached_trays.append(item as CupTray)
			elif item is Press:
				attached_presses.append(item as Press)
			continue
		if not item is Node3D:
			continue
		# A workstation is itself a container-group member — never swallow
		# a neighbouring table as a "surface item" or it would hide/show
		# and move with this table.
		if item is Workstation:
			continue
		var par := (item as Node).get_parent()
		if par == null or (par != root and par.name != "WorldObjects"):
			continue
		if not ws.supports_item(item as Node3D):
			continue
		(item as Node3D).reparent(obj, true)
		if item is CupTray:
			attached_trays.append(item as CupTray)
		elif item is Press:
			attached_presses.append(item as Press)
	for press in attached_presses:
		var pitcher := press._snapped_pitcher
		if pitcher != null and is_instance_valid(pitcher) and not obj.is_ancestor_of(pitcher):
			var p_par := pitcher.get_parent()
			if p_par == root or (p_par != null and p_par.name == "WorldObjects"):
				pitcher.reparent(obj, true)
	if not attached_trays.is_empty():
		for item in get_tree().get_nodes_in_group("container"):
			if not item is Cup or not is_instance_valid(item) or obj.is_ancestor_of(item):
				continue
			var c_par := (item as Node).get_parent()
			if c_par != root and (c_par == null or c_par.name != "WorldObjects"):
				continue
			for tray in attached_trays:
				if tray.supports_cup(item as Node3D):
					(item as Node3D).reparent(obj, true)
					break


## Move an existing object to a new position/rotation on the host and
## sync to all clients. Used when a workstation (table) is picked up
## and placed somewhere else — the same node is reused (not destroyed
## and re-spawned) so items on top follow it.
func sync_move_object(obj: Node, new_pos: Vector3, new_rot: Vector3) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	var net_id := _get_net_id(obj)
	var obj_name := obj.name
	if not is_host():
		_request_host(&"_rpc_request_move", [obj_name, net_id, new_pos, new_rot])
		return
	_attach_surface_items(obj)
	obj.global_position = new_pos
	obj.global_rotation = new_rot
	_broadcast(&"_move_on_clients", [obj_name, net_id, new_pos, new_rot])


@rpc("any_peer", "reliable")
func _rpc_request_move(obj_name: String, net_id: int, new_pos: Vector3, new_rot: Vector3) -> void:
	if not is_host():
		return
	var obj := _find_node("", obj_name, net_id)
	if obj == null or not is_instance_valid(obj):
		GameLog.log("[WorldSync] Host _rpc_request_move: object not found: " + obj_name)
		return
	if not can_peer_use_object(obj, multiplayer.get_remote_sender_id()):
		return
	_attach_surface_items(obj)
	obj.global_position = new_pos
	obj.global_rotation = new_rot
	_broadcast(&"_move_on_clients", [obj.name, net_id, new_pos, new_rot])


## Re-sync intentional disabled CollisionShape3D states (Lemonader empty slot
## preview colliders and CupStack empty slot colliders) after bulk enabling.
func restore_container_colliders(root_node: Node) -> void:
	if root_node == null or not is_instance_valid(root_node):
		return
	if root_node is Lemonader:
		(root_node as Lemonader).refresh_display()
	elif root_node is CupStack:
		(root_node as CupStack)._update_display()
	for child in root_node.get_children():
		restore_container_colliders(child)


## Detach a non-Workstation container (CupTray/Lemonader/FruitOMatic) back to
## WorldObjects when moved away from a previously carried Workstation.
func _detach_from_workstation_if_needed(obj: Node) -> void:
	if obj == null or not is_instance_valid(obj) or obj is Workstation:
		return
	if obj.get_parent() is Workstation:
		var world_objs := get_world_objects()
		if world_objs != null and obj.get_parent() != world_objs:
			obj.reparent(world_objs, true)


## Move AND show/hide an object in a single RPC. More reliable than
## calling sync_move_object + sync_show_object separately, since the
## position and visibility are set atomically on the client.
func sync_move_and_show(
	obj: Node,
	new_pos: Vector3,
	new_rot: Vector3,
	new_scale: Vector3,
	show: bool,
) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	var net_id := _get_net_id(obj)
	var obj_name := obj.name
	if not is_host():
		_request_host(
			&"_rpc_request_move_and_show",
			[obj_name, net_id, new_pos, new_rot, new_scale, show, _parent_path_of(obj)],
		)
		return
	if net_id < 0:
		net_id = _assign_net_id(obj)
	_detach_from_workstation_if_needed(obj)
	_attach_surface_items(obj)
	obj.global_position = new_pos
	obj.global_rotation = new_rot
	obj.scale = new_scale
	obj.visible = show
	for child in obj.find_children("*", "CollisionShape3D", true, false):
		var col := child as CollisionShape3D
		if col:
			col.disabled = not show
	if show:
		restore_container_colliders(obj)
	_broadcast(
		&"_move_and_show_on_clients",
		[obj_name, net_id, new_pos, new_rot, new_scale, show, _parent_path_of(obj)],
	)


@rpc("any_peer", "reliable")
func _rpc_request_move_and_show(
	obj_name: String,
	net_id: int,
	new_pos: Vector3,
	new_rot: Vector3,
	new_scale: Vector3,
	show: bool,
	parent_path_str: String = "",
) -> void:
	if not is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if obj == null or not is_instance_valid(obj):
		GameLog.log("[WorldSync] Host _rpc_request_move_and_show: object not found: " + obj_name)
		return
	if not can_peer_use_object(obj, multiplayer.get_remote_sender_id()):
		return
	net_id = _get_net_id(obj)
	if net_id < 0:
		# The requester may not know this object's id — assign one so the
		# broadcast resolves the exact instance on every client (same-named
		# nodes exist across stands).
		net_id = _assign_net_id(obj)
	_detach_from_workstation_if_needed(obj)
	_attach_surface_items(obj)
	obj.global_position = new_pos
	obj.global_rotation = new_rot
	obj.scale = new_scale
	obj.visible = show
	for child in obj.find_children("*", "CollisionShape3D", true, false):
		var col := child as CollisionShape3D
		if col:
			col.disabled = not show
	if show:
		restore_container_colliders(obj)
	_broadcast(
		&"_move_and_show_on_clients",
		[obj.name, net_id, new_pos, new_rot, new_scale, show, _parent_path_of(obj)],
	)


## Reparent an object to a new parent on the host and sync to clients.
func sync_reparent_object(obj: Node, new_parent: Node) -> void:
	if not is_host() or obj == null or not is_instance_valid(obj):
		return
	if new_parent == null or not is_instance_valid(new_parent):
		return
	var old_pos: Vector3 = obj.global_position
	var old_rot: Vector3 = obj.global_rotation
	obj.get_parent().remove_child(obj)
	new_parent.add_child(obj)
	obj.global_position = old_pos
	obj.global_rotation = old_rot
	var new_parent_path := _node_path_to_string(new_parent.get_path())
	_broadcast(
		&"reparent_on_clients",
		[new_parent_path, obj.name, _get_net_id(obj), _get_net_id(new_parent)],
	)


@rpc("authority", "call_local", "reliable")
func _move_on_clients(obj_name: String, net_id: int, new_pos: Vector3, new_rot: Vector3) -> void:
	if is_host():
		return
	var obj := _find_node("", obj_name, net_id)
	if obj:
		_attach_surface_items(obj)
		obj.global_position = new_pos
		obj.global_rotation = new_rot


@rpc("authority", "call_local", "reliable")
func _move_and_show_on_clients(
	obj_name: String,
	net_id: int,
	new_pos: Vector3,
	new_rot: Vector3,
	new_scale: Vector3,
	show: bool,
	parent_path_str: String = "",
) -> void:
	if is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if obj:
		_heal_net_id_mapping(obj, net_id)
		_detach_from_workstation_if_needed(obj)
		_attach_surface_items(obj)
		obj.global_position = new_pos
		obj.global_rotation = new_rot
		obj.scale = new_scale
		obj.visible = show
		for child in obj.find_children("*", "CollisionShape3D", true, false):
			var col := child as CollisionShape3D
			if col:
				col.disabled = not show
		if show:
			restore_container_colliders(obj)
		GameLog.log(
			"[WorldSync] Client move_and_show applied: %s visible=%s pos=%s"
			% [obj.name, obj.visible, obj.global_position]
		)
	else:
		GameLog.log(
			"[WorldSync] Client move_and_show: object not found: %s net_id=%d parent=%s"
			% [obj_name, net_id, parent_path_str]
		)


## Hide an object on all clients (e.g. when a workstation is picked up
## and is now "in the player's hands"). The object stays in the tree
## on the host but is removed from the holder's scene tree, so we hide
## it on clients instead of despawning it.
func sync_hide_object(obj: Node) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	var net_id := _get_net_id(obj)
	var obj_name := obj.name
	if not is_host():
		_request_host(&"_rpc_request_set_visible", [obj_name, net_id, false, _parent_path_of(obj)])
		return
	if net_id < 0:
		net_id = _assign_net_id(obj)
	# Hide on the host too — the host should see the table disappear
	# when any player picks it up. Attach loose surface items first so
	# they hide/move with the table even if the pickup-time reparent RPC
	# was missed.
	if obj is Workstation:
		_attach_surface_items(obj)
	obj.visible = false
	for child in obj.find_children("*", "CollisionShape3D", true, false):
		var col := child as CollisionShape3D
		if col:
			col.disabled = true
	_broadcast(&"_set_visible_on_clients", [obj_name, net_id, false, _parent_path_of(obj)])


## Show an object on all clients (e.g. when a workstation is placed
## back down after being picked up).
func sync_show_object(obj: Node) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	var net_id := _get_net_id(obj)
	var obj_name := obj.name
	if not is_host():
		_request_host(&"_rpc_request_set_visible", [obj_name, net_id, true, _parent_path_of(obj)])
		return
	if net_id < 0:
		net_id = _assign_net_id(obj)
	obj.visible = true
	for child in obj.find_children("*", "CollisionShape3D", true, false):
		var col := child as CollisionShape3D
		if col:
			col.disabled = false
	_broadcast(&"_set_visible_on_clients", [obj_name, net_id, true, _parent_path_of(obj)])


@rpc("any_peer", "reliable")
func _rpc_request_set_visible(
	obj_name: String,
	net_id: int,
	show: bool,
	parent_path_str: String = "",
) -> void:
	if not is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if obj == null or not is_instance_valid(obj):
		GameLog.log(
			"[WorldSync] Host _rpc_request_set_visible: object not found: %s net_id=%d"
			% [obj_name, net_id]
		)
		return
	if not can_peer_use_object(obj, multiplayer.get_remote_sender_id()):
		return
	net_id = _get_net_id(obj)
	if net_id < 0:
		net_id = _assign_net_id(obj)
	# Apply on the host too — the host needs to hide/show the object
	# just like clients do, not just broadcast.
	if not show and obj is Workstation:
		_attach_surface_items(obj)
	obj.visible = show
	for child in obj.find_children("*", "CollisionShape3D", true, false):
		var col := child as CollisionShape3D
		if col:
			col.disabled = not show
	# Broadcast to all non-host clients. The parent path lets clients
	# scope the name lookup to the right stand when ids aren't mapped yet.
	var parent_path := ""
	if obj.get_parent():
		parent_path = _node_path_to_string(obj.get_parent().get_path())
	_broadcast(&"_set_visible_on_clients", [obj.name, net_id, show, parent_path])


@rpc("authority", "call_local", "reliable")
func _set_visible_on_clients(
	obj_name: String,
	net_id: int,
	visible: bool,
	parent_path_str: String = "",
) -> void:
	if is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if obj:
		_heal_net_id_mapping(obj, net_id)
		if not visible and obj is Workstation:
			_attach_surface_items(obj)
		obj.visible = visible
		if obj is Workstation:
			GameLog.log("[WorldSync] Client set_visible: %s -> %s" % [obj.name, visible])
		# Also disable collision so hidden objects don't block the player
		for child in obj.find_children("*", "CollisionShape3D", true, false):
			var col := child as CollisionShape3D
			if col:
				col.disabled = not visible


@rpc("authority", "call_local", "reliable")
func _spawn_on_clients(
	scene_path: String,
	parent_path_str: String,
	obj_name: String,
	net_id: int,
	global_pos: Vector3,
	global_rot: Vector3,
	obj_scale: Vector3,
	state: Dictionary,
) -> void:
	if is_host():
		return # Host already spawned it locally
	# Ignore spawns for objects that were just despawned locally. This closes
	# the race where a snapshot was collected before the host processed a
	# despawn request and then arrives at the client after the local copy
	# was already removed.
	if _is_despawn_pending(net_id):
		GameLog.log("[WorldSync] Client ignoring spawn for pending-despawn net_id=%d" % net_id)
		return
	var _t0 := Time.get_ticks_usec()
	GameLog.log(
		"[WorldSync] Client received spawn: %s name=%s net_id=%d parent=%s"
		% [scene_path, obj_name, net_id, parent_path_str]
	)
	var parent := _string_to_node(parent_path_str)
	if parent == null:
		GameLog.log("[WorldSync] Client: parent not found: " + parent_path_str)
		return
	var scene := _get_scene(scene_path)
	if scene == null:
		GameLog.log("[WorldSync] Client: scene not found: " + scene_path)
		return
	var obj := scene.instantiate()
	# Set state BEFORE adding to tree so _ready() sees configured values.
	# Special keys starting with "_net_" are not properties — they're
	# post-spawn actions handled below.
	var net_groups: Array = state.get("_net_groups", [])
	var net_scale: Vector3 = state.get("_net_scale", Vector3.ZERO)
	var net_fruit_amounts: Dictionary = state.get("_net_fruit_amounts", { })
	var net_pitcher_recipe: Dictionary = state.get("_net_pitcher_recipe", { })
	var net_delivery_cell_idx: int = state.get("_net_delivery_cell_idx", -1)
	var net_delivery_grid_path: String = state.get("_net_delivery_grid_path", "")
	var net_place_fx: bool = state.get("_net_place_fx", false)
	var clean_state := state.duplicate()
	clean_state.erase("_net_groups")
	clean_state.erase("_net_scale")
	clean_state.erase("_net_fruit_amounts")
	clean_state.erase("_net_pitcher_recipe")
	clean_state.erase("_net_delivery_cell_idx")
	clean_state.erase("_net_delivery_grid_path")
	clean_state.erase("_net_place_fx")
	for key in clean_state:
		obj.set(key, clean_state[key])
	obj.name = obj_name
	# Register the same net_id the host assigned, so future RPCs can find
	# this object regardless of its name or parent path.
	if net_id >= 0:
		obj.set_meta(NET_ID_META, net_id)
		_net_id_to_node[net_id] = weakref(obj)
		_node_to_net_id[obj] = net_id
		obj.tree_exited.connect(_on_net_object_tree_exited.bind(net_id))
	parent.add_child(obj)
	obj.global_position = global_pos
	obj.global_rotation = global_rot
	obj.reset_physics_interpolation()
	if net_scale != Vector3.ZERO:
		obj.scale = net_scale
	else:
		obj.scale = obj_scale
	# Apply post-ready state AFTER _ready() has run
	if not net_fruit_amounts.is_empty() and obj is FruitBin:
		(obj as FruitBin).fruit_amounts = net_fruit_amounts.duplicate()
		(obj as FruitBin).update_display()
	if not net_pitcher_recipe.is_empty() and obj is Pitcher:
		var p := obj as Pitcher
		p.fruit_type = net_pitcher_recipe.get("fruit_type", "")
		p.fruit_count = net_pitcher_recipe.get("fruit_count", 0.0)
		p.water = net_pitcher_recipe.get("water", 0.0)
		p.sugar = net_pitcher_recipe.get("sugar", 0.0)
		p.ice = net_pitcher_recipe.get("ice", 0.0)
		p.cups_poured = net_pitcher_recipe.get("cups_poured", 0)
		p.serving_recipe = net_pitcher_recipe.get("serving_recipe", { }).duplicate(true)
		p.state = int(net_pitcher_recipe.get("state", int(Pitcher.PitcherState.PREPPING)))
		p.set_pitcher_visible(true)
		p.sync_fill_display()
		p.call_deferred("update_label")
		get_tree().create_timer(0.5).timeout.connect(
			_log_spawned_pitcher.bind(weakref(p)), Object.CONNECT_ONE_SHOT,
		)
	# Restore delivery grid slot metas so clients can release the slot
	# when picking up the box.
	if net_delivery_cell_idx >= 0:
		obj.set_meta("delivery_cell_idx", net_delivery_cell_idx)
		if net_delivery_grid_path != "":
			obj.set_meta("delivery_grid_path", NodePath(net_delivery_grid_path))
	# Add to groups after spawning so clients match the host
	for g in net_groups:
		obj.add_to_group(g)
	_node_cache[obj_name] = obj
	if net_place_fx and obj is Node3D:
		play_place_pop(obj as Node3D)
	# Replace the optimistic stand-in (if this client's request created one)
	# so the authoritative object doesn't duplicate it.
	_consume_predicted(scene_path, global_pos)
	GameLog.time_log("_spawn_on_clients:" + scene_path.get_file(), _t0)
	GameLog.log("[WorldSync] Client spawned %s OK scale=%s" % [obj_name, str(obj_scale)])


@rpc("authority", "call_local", "reliable")
func _despawn_on_clients(parent_path_str: String, obj_name: String, net_id: int) -> void:
	if is_host():
		return
	GameLog.log(
		"[WorldSync] Client received despawn: parent=%s name=%s net_id=%d"
		% [parent_path_str, obj_name, net_id]
	)
	# Prefer stable net_id lookup, then fall back to name/path for objects
	# that pre-date the net_id system or default scene objects. The fallback
	# must also run when the net_id lookup fails — a stale registration (e.g.
	# from an object reparented before the tree_exited guard existed) would
	# otherwise leave a zombie copy on this client forever.
	var obj: Node = null
	if net_id >= 0:
		obj = _find_node_by_net_id(net_id)
	if obj == null:
		var parent := _string_to_node(parent_path_str)
		if parent:
			obj = parent.get_node_or_null(obj_name)
		if obj == null:
			obj = _find_node_by_name(get_tree().current_scene, obj_name)
	if obj:
		# Release any delivery-grid slot this box occupied locally so the
		# client's grid matches the host's without echoing -1 back to host.
		if obj is SupplyBox:
			SupplyBox.release_delivery_slot(obj as SupplyBox, false)
		obj.queue_free()
		_node_cache.erase(obj_name)
		GameLog.log("[WorldSync] Client despawned %s OK" % obj_name)
	else:
		# Object was likely already removed locally (e.g. picked up and
		# freed by the client before the host's despawn RPC arrived).
		_node_cache.erase(obj_name)
		GameLog.log("[WorldSync] Client despawn: object already removed: " + obj_name)


## Recursively search a node tree for a child with the given name.
func _find_node_by_name(root: Node, target_name: String) -> Node:
	if root == null:
		return null
	if root.name == target_name:
		return root
	for child in root.get_children():
		var found := _find_node_by_name(child, target_name)
		if found:
			return found
	return null


## Like _find_node_by_name but only matches a node whose parent's path
## equals parent_path_str — disambiguates same-named nodes across stands.
func _find_node_by_name_and_parent(
	root: Node,
	target_name: String,
	parent_path_str: String,
) -> Node:
	if root == null:
		return null
	if (root.name == target_name and str(root.get_parent().get_path()) == parent_path_str):
		return root
	for child in root.get_children():
		var found := _find_node_by_name_and_parent(child, target_name, parent_path_str)
		if found:
			return found
	return null


## Sync a transform (position + rotation) using unreliable RPCs for
## high-frequency updates (e.g. moving trucks). Only call this from
## the host's _process.
func sync_transform(obj: Node, pos: Vector3, rot: Vector3) -> void:
	if not is_host() or obj == null or not is_instance_valid(obj):
		return
	var net_id := _get_net_id(obj)
	var parent_path := _node_path_to_string(obj.get_parent().get_path())
	# 1 = unreliable channel
	_broadcast(&"_apply_transform", [parent_path, obj.name, net_id, pos, rot, 1])


## Batch sync: sends ALL NPC transforms in a single RPC instead of one
## RPC per NPC. Dramatically reduces network overhead when many NPCs
## are active. Each entry in the arrays corresponds to one NPC:
## names[i] / positions[i] / rotations[i].
func sync_transforms_batch(
	names: PackedStringArray,
	positions: PackedVector3Array,
	rotations: PackedVector3Array,
	net_ids: PackedInt32Array = PackedInt32Array(),
) -> void:
	if not is_host():
		return
	if not multiplayer.multiplayer_peer:
		return
	_apply_transforms_batch.rpc_id(0, names, positions, rotations, net_ids)


@rpc("authority", "call_local", "unreliable")
func _apply_transforms_batch(
	names: PackedStringArray,
	positions: PackedVector3Array,
	rotations: PackedVector3Array,
	net_ids: PackedInt32Array = PackedInt32Array(),
) -> void:
	if is_host():
		return
	var count := names.size()
	for i in count:
		# Prefer stable net_id — survives reparenting and name mismatches.
		# Fall back to the name for entries that pre-date net_id support.
		var obj: Node = null
		if i < net_ids.size() and net_ids[i] >= 0:
			obj = _find_node_by_net_id(net_ids[i])
		if obj == null:
			obj = _find_node_by_name_only(names[i])
		if obj and obj.has_method("net_set_target"):
			obj.net_set_target(positions[i], rotations[i])


## Sync a property change on a world object from host to all clients.
## Use this for container contents (fruit amounts, water, sugar, ice,
## cup counts, etc.) so all peers see the same state.
## On a client, sends the change to the host first (host-authoritative),
## which then broadcasts to all other clients.
func sync_property(obj: Node, prop: String, value: Variant) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	var net_id := _get_net_id(obj)
	var obj_name := obj.name
	var parent_path := _node_path_to_string(obj.get_parent().get_path())
	if not is_host():
		_request_host(&"_rpc_request_property", [parent_path, obj_name, net_id, prop, value])
		return
	_broadcast(&"_apply_property", [parent_path, obj_name, net_id, prop, value])


@rpc("any_peer", "reliable")
func _rpc_request_property(
	parent_path_str: String,
	obj_name: String,
	net_id: int,
	prop: String,
	value: Variant,
) -> void:
	if not is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if not can_peer_use_object(obj, multiplayer.get_remote_sender_id()):
		return
	obj.set(prop, value)
	var parent_path := _node_path_to_string(obj.get_parent().get_path())
	_broadcast(&"_apply_property", [parent_path, obj_name, net_id, prop, value])


## Sync multiple property changes at once (more efficient than calling
## sync_property for each one individually).
func sync_properties(obj: Node, props: Dictionary) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	var net_id := _get_net_id(obj)
	var obj_name := obj.name
	var parent_path := _node_path_to_string(obj.get_parent().get_path())
	if not is_host():
		_request_host(&"_rpc_request_properties", [parent_path, obj_name, net_id, props])
		return
	_broadcast(&"_apply_properties", [parent_path, obj_name, net_id, props])


@rpc("any_peer", "reliable")
func _rpc_request_properties(
	parent_path_str: String,
	obj_name: String,
	net_id: int,
	props: Dictionary,
) -> void:
	if not is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if not can_peer_use_object(obj, multiplayer.get_remote_sender_id()):
		return
	for key in props:
		obj.set(key, props[key])
	if obj is Pitcher:
		GameLog.log(
			(
				"[WorldSync] client props applied to %s from peer %d: "
				+ "water=%.2f fruit=%.2f sugar=%.2f ice=%.2f liq=%.2f cups=%d"
			)
			% [
				str(obj.name),
				multiplayer.get_remote_sender_id(),
				float(obj.water),
				float(obj.fruit_count),
				float(obj.sugar),
				float(obj.ice),
				obj.get_liquid_volume(),
				int(obj.cups_poured),
			]
		)
	var parent_path := _node_path_to_string(obj.get_parent().get_path())
	_broadcast(&"_apply_properties", [parent_path, obj_name, net_id, props])


## Call a method on a world object on all clients (e.g. update_display).
func sync_call(obj: Node, method: String, args: Array = []) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	var net_id := _get_net_id(obj)
	var obj_name := obj.name
	var parent_path := _node_path_to_string(obj.get_parent().get_path())
	if not is_host():
		_request_host(&"_rpc_request_call", [parent_path, obj_name, net_id, method, args])
		return
	_broadcast(&"_call_method", [parent_path, obj_name, net_id, method, args])


@rpc("any_peer", "reliable")
func _rpc_request_call(
	parent_path_str: String,
	obj_name: String,
	net_id: int,
	method: String,
	args: Array,
) -> void:
	if not is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if not can_peer_use_object(obj, multiplayer.get_remote_sender_id()):
		return
	if obj.has_method(method):
		obj.callv(method, args)
	var parent_path := _node_path_to_string(obj.get_parent().get_path())
	_broadcast(&"_call_method", [parent_path, obj_name, net_id, method, args])


@rpc("authority", "call_local", "reliable")
func _apply_property(
	parent_path_str: String,
	obj_name: String,
	net_id: int,
	prop: String,
	value: Variant,
) -> void:
	if is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if obj:
		obj.set(prop, value)


@rpc("authority", "call_local", "unreliable")
func _apply_transform(
	parent_path_str: String,
	obj_name: String,
	net_id: int,
	pos: Vector3,
	rot: Vector3,
	_channel: int,
) -> void:
	if is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if obj:
		# If the object supports interpolation (e.g. NPCs), set the target
		# instead of snapping position directly
		if obj.has_method("net_set_target"):
			obj.net_set_target(pos, rot)
		else:
			obj.global_position = pos
			obj.global_rotation = rot


@rpc("authority", "call_local", "reliable")
func _apply_properties(
	parent_path_str: String,
	obj_name: String,
	net_id: int,
	props: Dictionary,
) -> void:
	if is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if obj:
		for key in props:
			obj.set(key, props[key])


@rpc("authority", "call_local", "reliable")
func _call_method(
	parent_path_str: String,
	obj_name: String,
	net_id: int,
	method: String,
	args: Array,
) -> void:
	if is_host():
		return
	var obj := _find_node(parent_path_str, obj_name, net_id)
	if obj and obj.has_method(method):
		obj.callv(method, args)


func _find_node(parent_path_str: String, obj_name: String, net_id: int = -1) -> Node:
	# Prefer stable net_id lookup (survives reparenting).
	if net_id >= 0:
		var by_id := _find_node_by_net_id(net_id)
		if by_id != null:
			return by_id
	var parent := _string_to_node(parent_path_str)
	if parent:
		var obj := parent.get_node_or_null(obj_name)
		if obj:
			return obj
	# Same-named nodes can exist under different parents in versus mode
	# (e.g. a spawned "Pitcher" on each stand). Prefer a name match whose
	# parent path matches the sender's.
	var scoped := _find_node_by_name_and_parent(get_tree().current_scene, obj_name, parent_path_str)
	if scoped:
		return scoped
	# Last resort: name-only match covers nodes reparented since the sender
	# computed the path (e.g. a supply box picked into a player's hand).
	# Do NOT cache by bare name here — a stale hit would silently return a
	# same-named node from the wrong stand.
	return _find_node_by_name(get_tree().current_scene, obj_name)


## Fast name-only lookup for batch syncs (avoids serializing parent
## paths for every NPC every tick). Uses the cache, falls back to
## tree search only on cache miss.
## Misses are negative-cached with a TTL: a late joiner never receives
## NPCs that spawned before they connected (RPCs don't replay), so every
## transform batch would otherwise re-walk the whole scene tree for each
## missing NPC — a continuous CPU storm starting at connect.
var _name_miss_cache: Dictionary = { } ## name -> Time.get_ticks_msec()
const NAME_MISS_TTL_MSEC := 2000


func _find_node_by_name_only(obj_name: String) -> Node:
	if _node_cache.has(obj_name):
		var cached: Node = _node_cache[obj_name]
		if is_instance_valid(cached):
			return cached
		_node_cache.erase(obj_name)
	var last_miss: int = _name_miss_cache.get(obj_name, 0)
	if last_miss > 0 and Time.get_ticks_msec() - last_miss < NAME_MISS_TTL_MSEC:
		return null
	var found := _find_node_by_name(get_tree().current_scene, obj_name)
	if found:
		_node_cache[obj_name] = found
		_name_miss_cache.erase(obj_name)
	else:
		_name_miss_cache[obj_name] = Time.get_ticks_msec()
	return found


## Every spawnable/NPC scene — rendered once at join so Forward+ compiles
## their pipelines during load instead of stalling the first interaction.
const WARMUP_SCENES := [
	"res://scenes/objects/fruit_bin.tscn",
	"res://scenes/objects/sugar_bin.tscn",
	"res://scenes/objects/ice_bin.tscn",
	"res://scenes/objects/cup_stack.tscn",
	"res://scenes/objects/pitcher.tscn",
	"res://scenes/objects/press.tscn",
	"res://scenes/objects/water_dispenser.tscn",
	"res://scenes/stand/workstation.tscn",
	"res://scenes/objects/cup.tscn",
	"res://scenes/objects/cup_tray.tscn",
	"res://scenes/objects/lemonader.tscn",
	"res://scenes/objects/fruitomatic.tscn",
	"res://scenes/objects/supply_box.tscn",
	"res://scenes/objects/thrown_trash.tscn",
	"res://scenes/objects/trash_apple.tscn",
	"res://scenes/objects/trash_banana.tscn",
	"res://scenes/objects/trash_can.tscn",
	"res://scenes/objects/trash_cigarettes.tscn",
	"res://scenes/objects/trash_cup.tscn",
	"res://scenes/customer/customer.tscn",
	"res://scenes/customer/pedestrian.tscn",
	"res://scenes/delivery_truck.tscn",
]


## Extract each scene's meshes (no _ready side effects — the scene itself
## never enters the tree) and flash them tiny in front of the camera for a
## couple frames so the driver compiles their pipelines up front.
func warmup_pipelines(player: Node) -> void:
	var cams := player.find_children("*", "Camera3D", true, false)
	if cams.is_empty():
		return
	var cam := cams[0] as Camera3D
	if cam == null:
		return
	var holder := Node3D.new()
	holder.name = "PipelineWarmup"
	cam.add_child(holder)
	holder.position = Vector3(0, 0, -0.6)
	holder.scale = Vector3.ONE * 0.02
	for path in WARMUP_SCENES:
		var packed := _get_scene(path)
		if packed == null:
			continue
		var inst := packed.instantiate()
		# Skinned meshes need their skeleton/armature context to compile the
		# skinned pipeline variant — move whole skeletons, not loose meshes.
		var moved_skel := false
		for skel in inst.find_children("*", "Skeleton3D", true, false):
			skel.get_parent().remove_child(skel)
			holder.add_child(skel)
			moved_skel = true
		for m in inst.find_children("*", "MeshInstance3D", true, false):
			if moved_skel and m is MeshInstance3D and m.skin != null:
				continue # already carried inside the skeleton
			(m as MeshInstance3D).get_parent().remove_child(m)
			holder.add_child(m)
		inst.free()
	# Ghost/placement material variant — semi-transparent green like the
	# real ghost, so the alpha-blend pipeline compiles up front.
	var ghost_mat := StandardMaterial3D.new()
	ghost_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	ghost_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	ghost_mat.albedo_color = Color(0.2, 0.9, 0.3, 0.45)
	var ghost_probe := MeshInstance3D.new()
	ghost_probe.mesh = BoxMesh.new()
	ghost_probe.material_override = ghost_mat
	holder.add_child(ghost_probe)
	# Outline layer: the highlight overlay renders layer-2 `_Outline` fill
	# meshes through its own SubViewport — compile that variant too.
	var outline_probe := MeshInstance3D.new()
	outline_probe.name = "_Outline"
	outline_probe.mesh = BoxMesh.new()
	outline_probe.layers = 2
	var outline_mat := StandardMaterial3D.new()
	outline_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	outline_mat.albedo_color = Color(1.0, 0.9, 0.2, 1.0)
	outline_mat.cull_mode = BaseMaterial3D.CULL_FRONT
	outline_probe.material_override = outline_mat
	holder.add_child(outline_probe)
	# Label3D text/emoji pipeline — order indicators and hints rasterize
	# new glyph runs mid-game.
	var label_probe := Label3D.new()
	label_probe.text = "🍋❓99 $123.45"
	label_probe.pixel_size = 0.002
	holder.add_child(label_probe)
	GameLog.log("[Warmup] pipelines rendering %d nodes" % holder.get_child_count())
	await get_tree().process_frame
	await get_tree().process_frame
	await get_tree().process_frame
	# The camera (and holder with it) can be freed during these frames, e.g.
	# a quick return to menu while the world is still loading.
	if is_instance_valid(holder):
		holder.free()


func _get_scene(path: String) -> PackedScene:
	if _scene_cache.has(path):
		return _scene_cache[path] as PackedScene
	var scene := load(path) as PackedScene
	if scene:
		_scene_cache[path] = scene
	return scene


func _node_path_to_string(path: NodePath) -> String:
	return str(path)


func _string_to_node(path_str: String) -> Node:
	var root := get_tree().current_scene
	if root == null:
		# Scene change in progress (current_scene is null between scenes).
		return get_node_or_null(NodePath(path_str))
	if path_str == "/root/Main" or path_str == "/root":
		return root
	# Try absolute path first
	var node := get_node_or_null(NodePath(path_str))
	if node:
		return node
	# Try relative to current scene
	return root.get_node_or_null(NodePath(path_str.replace("/root/Main/", "")))

## ------------------------------------------------------------------
## Supporter DLC duck — per-peer ownership flags and buff broadcast
## ------------------------------------------------------------------

## Host-side map of peer_id → owns the supporter DLC. Each peer reports
## its own Steam entitlement when its player enters the world; the host
## checks per-stand eligibility at noon (see DuckSpawner).
var _duck_dlc_peers: Dictionary = { }

## Called once when the local player is ready. Stores the flag locally
## and forwards it to the host when running as a client.
func report_duck_dlc(owned: bool) -> void:
	# Store locally first — solo play has no peer but still counts.
	_duck_dlc_peers[multiplayer.get_unique_id()] = owned
	if multiplayer.multiplayer_peer != null and not is_host():
		_dlc_report.rpc_id(1, owned)


@rpc("any_peer", "reliable")
func _dlc_report(owned: bool) -> void:
	if not is_host():
		return
	_duck_dlc_peers[multiplayer.get_remote_sender_id()] = owned


## True when at least one player currently assigned to `stand` reported
## DLC ownership. Both players owning it still means one duck per day —
## the once-per-day flag lives on the stand, not the player.
func stand_has_dlc(stand: Node) -> bool:
	var root := get_tree().current_scene
	if root == null:
		return false
	var players := root.get_node_or_null("Players")
	if players == null:
		return false
	for p in players.get_children():
		var on_stand := false
		var s = p.get("assigned_stand")
		if s != null and is_instance_valid(s) and s == stand:
			on_stand = true
		elif str(p.get("assigned_stand_name")) == stand.name:
			on_stand = true
		if on_stand and _duck_dlc_peers.get(int(str(p.name)), false):
			return true
	return false


## Called by the duck on the host after a valid serve — broadcasts the
## stand-wide +20% speed boost. Each peer applies it to its own player
## only; remote players' speed is simulated by their own client anyway.
func broadcast_duck_buff(stand_name: String) -> void:
	_apply_duck_buff_local(stand_name)
	_broadcast(&"_apply_duck_buff", [stand_name])


@rpc("authority", "call_local", "reliable")
func _apply_duck_buff(stand_name: String) -> void:
	if is_host():
		return
	_apply_duck_buff_local(stand_name)


func _apply_duck_buff_local(stand_name: String) -> void:
	var p = get_local_player()
	if p == null:
		return
	var on_stand := false
	var s = p.get("assigned_stand")
	if s != null and is_instance_valid(s) and s.name == stand_name:
		on_stand = true
	elif str(p.get("assigned_stand_name")) == stand_name:
		on_stand = true
	if on_stand and p.has_method("apply_duck_speed_boost"):
		p.apply_duck_speed_boost()


func _warm_machine_pipelines() -> void:
	var root: Node = get_tree().current_scene
	if root == null:
		return
	var spawned: Array = [ ]
	for path in [
		"res://scenes/objects/lemonader.tscn",
		"res://scenes/objects/fruitomatic.tscn",
	]:
		var sc: PackedScene = load(path)
		if sc != null:
			var inst := sc.instantiate()
			inst.position = Vector3(0, -500, 0)
			root.add_child(inst)
			spawned.append(inst)
	await get_tree().process_frame
	for inst in spawned:
		if is_instance_valid(inst):
			inst.queue_free()
