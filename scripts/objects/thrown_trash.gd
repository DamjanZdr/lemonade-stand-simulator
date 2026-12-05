class_name ThrownTrash
extends RigidBody3D
## Networked physics body for thrown/dropped trash.
## Host runs physics and syncs transform to clients.
## Clients interpolate to received positions (no physics).
## Any player can pick it up mid-air or after landing.

## Trash type (apple, banana, can, cigarettes, cup, empty_box).
var trash_type: String = "empty_box"
## Refund value when disposed of in a trashcan.
var trash_value: float = 0.0
var stand_name: String = ""
## Initial velocity to apply on the host after spawn.
var _initial_velocity: Vector3 = Vector3.ZERO
## Whether this is an NPC drop (vs player throw). Determines spawn behavior.
var is_npc_drop: bool = false

## The node that threw/dropped this trash. Ignored by collision detection
## so the thrower/dropper doesn't stun themselves.
var source_node: Node = null
var source_peer_id: int = 0

## Grace period after spawn during which collisions are ignored (seconds).
## Prevents the trash from stunning the thrower/dropper on spawn overlap.
const _SPAWN_GRACE: float = 0.3
var _spawn_time: float = 0.0

## Whether this trash has already hit someone (stun only applies once).
var _hit_someone: bool = false
var _overlap_timer: float = 0.0
var _npc_overlap_shape: SphereShape3D = null
const _OVERLAP_INTERVAL: float = 0.1

const VARIANT_SCENES: Dictionary = {
	"apple": "res://scenes/objects/trash_apple.tscn",
	"banana": "res://scenes/objects/trash_banana.tscn",
	"can": "res://scenes/objects/trash_can.tscn",
	"cigarettes": "res://scenes/objects/trash_cigarettes.tscn",
	"cup": "res://scenes/objects/trash_cup.tscn",
}

## No-bounce physics material.
static var _no_bounce_mat: PhysicsMaterial = null

## Client-side interpolation target.
var _net_target_pos: Vector3 = Vector3.ZERO
var _has_net_target: bool = false
const _NET_LERP_SPEED: float = 15.0

var _landed: bool = false
var _sync_timer: float = 0.0
const _TRANSFORM_SYNC_INTERVAL: float = 0.1
const _TRANSFORM_SYNC_POS_THRESHOLD: float = 0.05
const _TRANSFORM_SYNC_ROT_THRESHOLD: float = 0.05
var _last_synced_pos: Vector3 = Vector3.ZERO
var _last_synced_rot: Vector3 = Vector3.ZERO


func _ready() -> void:
	# Tag with metadata so any player can raycast-detect it for pickup.
	set_meta("is_thrown_trash", true)
	set_meta("trash_type", trash_type)
	set_meta("trash_value", trash_value)
	add_to_group("thrown_trash")

	# Build the visual + collision from the variant scene.
	_build_visuals()
	# Prime last-synced values so the first comparison is against the spawn
	# transform, not the world origin.
	_last_synced_pos = global_position
	_last_synced_rot = global_rotation

	# Lock all rotation.
	axis_lock_angular_x = true
	axis_lock_angular_y = true
	axis_lock_angular_z = true
	# Collide with ground, street, props, and players; NPC hits use the throttled shape query.
	collision_mask = 3
	# No bounce.
	physics_material_override = _get_no_bounce_material()

	if WorldSync.is_host():
		_spawn_time = 0.0
		_overlap_timer = randf() * _OVERLAP_INTERVAL
		# Host: run physics. Apply initial velocity after spawn.
		freeze = false
		if _initial_velocity != Vector3.ZERO:
			linear_velocity = _initial_velocity
		# Enable contact monitoring so we can detect hits on players/NPCs.
		contact_monitor = true
		max_contacts_reported = 4
		_npc_overlap_shape = SphereShape3D.new()
		_npc_overlap_shape.radius = 0.35
		body_entered.connect(_on_body_entered)
		# When the body sleeps (lands), finalize.
		sleeping_state_changed.connect(_on_sleeping)
		# Fallback: finalize after 5 seconds.
		get_tree().create_timer(5.0).timeout.connect(_on_fallback)
	else:
		# Client: no physics, just interpolate to host positions.
		freeze = true
		# Clients don't need physics collision (a frozen body would block
		# movement), but the player's pickup ray still has to hit something:
		# move the shapes onto a non-blocking Area3D.
		_move_collision_to_pickup_area()


func _physics_process(delta: float) -> void:
	if WorldSync.is_host():
		if _landed or not is_instance_valid(self):
			return
		_spawn_time += delta
		# Manual NPC hit detection — body_entered is unreliable for fast
		# objects (tunneling). Check overlap at a fixed interval after the grace period.
		if _spawn_time >= _SPAWN_GRACE and not _hit_someone:
			_overlap_timer += delta
			if _overlap_timer >= _OVERLAP_INTERVAL:
				_overlap_timer = 0.0
				_check_npc_overlap()
		# Sync transform to clients periodically, but only when the object
		# has moved/rotated enough to matter. This reduces per-trash network
		# load, which scales badly with player count on joiners.
		_sync_timer += delta
		if _sync_timer >= _TRANSFORM_SYNC_INTERVAL:
			_sync_timer = 0.0
			var pos_delta := global_position.distance_to(_last_synced_pos)
			var rot_delta := global_rotation.distance_to(_last_synced_rot)
			if (
				pos_delta >= _TRANSFORM_SYNC_POS_THRESHOLD
				or rot_delta >= _TRANSFORM_SYNC_ROT_THRESHOLD
			):
				_last_synced_pos = global_position
				_last_synced_rot = global_rotation
				WorldSync.sync_transform(self, global_position, global_rotation)
	else:
		# Client: interpolate toward received position.
		if _has_net_target:
			var t := clampf(_NET_LERP_SPEED * delta, 0.0, 1.0)
			global_position = global_position.lerp(_net_target_pos, t)


## Called by WorldSync transform sync on clients.
func net_set_target(pos: Vector3, rot: Vector3) -> void:
	_net_target_pos = pos
	_has_net_target = true
	global_rotation = rot


## Build visual model + collision shapes from the variant scene.
func _build_visuals() -> void:
	if trash_type == "empty_box":
		var col := CollisionShape3D.new()
		var shape := BoxShape3D.new()
		shape.size = Vector3(0.7529297, 0.4765625, 0.5957031)
		col.shape = shape
		add_child(col)
		var box_scene := load("res://scenes/objects/supply_box.tscn") as PackedScene
		if box_scene != null:
			var box_instance := box_scene.instantiate()
			var box_visual := box_instance.get_node_or_null("box") as Node3D
			if box_visual != null:
				add_child(box_visual.duplicate())
			box_instance.free()
		return
	var scene_path: String = VARIANT_SCENES.get(trash_type, "")
	if scene_path == "":
		return
	var scene := load(scene_path) as PackedScene
	if scene == null:
		return
	var instance := scene.instantiate()
	for child in instance.get_children():
		if child is CollisionShape3D:
			var dup := (child as CollisionShape3D).duplicate() as CollisionShape3D
			add_child(dup)
		elif child is Node3D:
			var dup := (child as Node3D).duplicate() as Node3D
			dup.visible = true
			add_child(dup)
	instance.queue_free()


## Clients: re-home the body's collision shapes onto an Area3D. The body
## stops colliding (no shapes), while the player's interaction ray — which
## collides with areas on layer 1 — can still raycast-catch the trash.
func _move_collision_to_pickup_area() -> void:
	var area := Area3D.new()
	area.name = "PickupArea"
	area.collision_layer = 1
	area.collision_mask = 0
	area.monitoring = false
	add_child(area)
	for child in get_children():
		if child is CollisionShape3D:
			remove_child(child)
			area.add_child(child)


## Hand mesh for a caught piece of trash of [param type] (empty boxes build
## their own in PlayerInventory.make_held_trash, so they return null).
static func make_hand_visual(type: String) -> Node3D:
	var scene_path: String = VARIANT_SCENES.get(type, "")
	if scene_path == "":
		return null
	var scene := load(scene_path) as PackedScene
	if scene == null:
		return null
	var instance := scene.instantiate()
	var visual: Node3D = null
	for child in instance.get_children():
		if child is Node3D and not child is CollisionShape3D:
			visual = (child as Node3D).duplicate() as Node3D
			visual.visible = true
			break
	instance.free()
	return visual


static func _get_no_bounce_material() -> PhysicsMaterial:
	if _no_bounce_mat == null:
		_no_bounce_mat = PhysicsMaterial.new()
		_no_bounce_mat.bounce = 0.0
		_no_bounce_mat.friction = 1.0
	return _no_bounce_mat


## Assign the thrower and prevent its body from deflecting the trash.
func set_source(node: Node) -> void:
	source_node = node
	if node is CollisionObject3D:
		add_collision_exception_with(node as CollisionObject3D)


## Host: handle physical collisions with ground-layer bodies and players.
func _on_body_entered(body: Node) -> void:
	var trashcan := _get_trashcan(body)
	if trashcan != null:
		_dispose_in_trashcan.call_deferred(trashcan)
		return
	_try_stun(body)


func _get_trashcan(body: Node) -> Trashcan:
	var node := body
	while node != null:
		if node is Trashcan:
			return node as Trashcan
		node = node.get_parent()
	return null


func _dispose_in_trashcan(trashcan: Trashcan) -> void:
	if _landed or not is_instance_valid(trashcan) or not is_instance_valid(self):
		return
	_landed = true
	freeze = true
	trashcan.apply_trash_disposal(trash_type, trash_value, stand_name)
	AudioManager.play_sfx("trash", trashcan.global_position)
	WorldSync.despawn_networked(self)


## Host: manual overlap check each physics frame. More reliable than
## body_entered for fast-moving objects that can tunnel through NPCs.
func _check_npc_overlap() -> void:
	var space := get_world_3d().direct_space_state
	var params := PhysicsShapeQueryParameters3D.new()
	params.shape = _npc_overlap_shape
	params.transform = global_transform
	params.collision_mask = 18
	params.collide_with_bodies = true
	params.collide_with_areas = false
	var results := space.intersect_shape(params, 32)
	for result in results:
		var collider = result.collider
		if _try_stun(collider):
			return


## Try to stun a body. Returns true if a stun was applied.
## Walks up the tree to find Player/Pedestrian/Customer, skipping source.
func _try_stun(body: Node) -> bool:
	if _landed or _hit_someone or not is_instance_valid(self):
		return false
	# Ignore collisions during spawn grace period (prevents self-stun).
	if _spawn_time < _SPAWN_GRACE:
		return false
	var node: Node = body
	while node != null:
		# Skip the source node (thrower/dropper).
		if source_node != null and is_instance_valid(source_node) and node == source_node:
			return false
		if node is Player:
			var p := node as Player
			if source_peer_id > 0 and p.get_multiplayer_authority() == source_peer_id:
				return false
			_hit_someone = true
			p.stun(2.0)
			GameLog.log("[ThrownTrash] Stunned player %s for 2s" % p.name)
			Balancing.adjust_popularity_for_stand(stand_name, -Balancing.POPULARITY_HIT_PENALTY)
			return true
		if node is Pedestrian:
			var ped := node as Pedestrian
			_hit_someone = true
			ped.stun(2.0)
			GameLog.log("[ThrownTrash] Stunned pedestrian for 2s")
			Balancing.adjust_popularity_for_stand(stand_name, -Balancing.POPULARITY_HIT_PENALTY)
			return true
		if node is Customer:
			var cust := node as Customer
			_hit_someone = true
			cust.stun(2.0)
			GameLog.log("[ThrownTrash] Stunned customer for 2s")
			Balancing.adjust_popularity_for_stand(stand_name, -Balancing.POPULARITY_HIT_PENALTY)
			return true
		node = node.get_parent()
	return false


func _on_sleeping() -> void:
	if _landed or not is_instance_valid(self) or not sleeping:
		return
	_finalize()


func _on_fallback() -> void:
	if _landed or not is_instance_valid(self):
		return
	_finalize()


## Host: freeze, spawn the real TrashItem via WorldSync, then despawn self.
func _finalize() -> void:
	if _landed or not is_instance_valid(self):
		return
	_landed = true
	freeze = true
	var land_pos := global_position
	# If the trash fell through the world (Y way below ground), skip
	# spawning the TrashItem — it would appear underground and be
	# unreachable. Just despawn the ThrownTrash body.
	if land_pos.y < -1.0:
		WorldSync.despawn_networked(self)
		return
	# Snap the trash to the ground surface. The RigidBody3D's origin rests
	# at the collision shape's center, but the visual model extends below
	# that origin (e.g., apple collision at Y=-0.125, banana at Y=-0.121).
	# Without snapping, the trash appears to float above the ground by
	# roughly half the collision shape's height. Raycast down to find the
	# actual ground and place the TrashItem at ground level.
	land_pos = _snap_to_ground(land_pos)
	# Spawn the real trash item at this position via WorldSync.
	if trash_type == "empty_box":
		var state: Dictionary = {
			"is_trash_box": true,
			"ingredient_type": "trash",
			"quantity": 0.0,
			"trash_value": trash_value,
			"trash_type": trash_type,
		}
		var box := WorldSync.request_spawn(
			"res://scenes/objects/supply_box.tscn",
			land_pos,
			Vector3.ZERO,
			state,
		) as SupplyBox
		if box:
			box.update_metrics()
			box.global_position.y = land_pos.y + box.bottom_offset
			WorldSync.sync_move_object(box, box.global_position, box.global_rotation)
	else:
		var scene_path: String = VARIANT_SCENES.get(trash_type, "")
		if scene_path != "":
			var state2: Dictionary = {
				"trash_variant": trash_type,
				"trash_type": trash_type,
				"trash_value": trash_value,
			}
			var item := WorldSync.request_spawn(scene_path, land_pos, Vector3.ZERO, state2) as Node3D
			if item != null:
				_align_collision_bottom_to_ground(item, land_pos.y)
	# Despawn self via WorldSync so clients remove it too.
	WorldSync.despawn_networked(self)


## Raycast straight down from the given position to find the ground surface.
## Returns a position with Y snapped to the ground (or the original position
## if no ground is found within 2 meters). This prevents trash from floating
## above the ground due to collision shape offsets in the trash variant scenes.
func _align_collision_bottom_to_ground(item: Node3D, ground_y: float) -> void:
	var lowest_y := INF
	for node in item.find_children("*", "CollisionShape3D", true, false):
		var collision := node as CollisionShape3D
		if collision == null or collision.shape == null or collision.disabled:
			continue
		var extents := Vector3.ZERO
		if collision.shape is BoxShape3D:
			extents = (collision.shape as BoxShape3D).size * 0.5
		elif collision.shape is SphereShape3D:
			extents = Vector3.ONE * (collision.shape as SphereShape3D).radius
		elif collision.shape is CylinderShape3D:
			var cylinder := collision.shape as CylinderShape3D
			extents = Vector3(cylinder.radius, cylinder.height * 0.5, cylinder.radius)
		elif collision.shape is CapsuleShape3D:
			var capsule := collision.shape as CapsuleShape3D
			extents = Vector3(capsule.radius, capsule.height * 0.5, capsule.radius)
		else:
			continue
		for x in [-extents.x, extents.x]:
			for y in [-extents.y, extents.y]:
				for z in [-extents.z, extents.z]:
					var point := collision.global_transform * Vector3(x, y, z)
					lowest_y = minf(lowest_y, point.y)
	if lowest_y < INF:
		item.global_position.y += ground_y - lowest_y
		WorldSync.sync_move_object(item, item.global_position, item.global_rotation)


func _snap_to_ground(pos: Vector3) -> Vector3:
	var space := get_world_3d().direct_space_state
	var from := pos + Vector3(0, 0.5, 0)
	var to := pos - Vector3(0, 2.0, 0)
	var params := PhysicsRayQueryParameters3D.create(from, to, 0xFFFFFFFF)
	params.exclude = [get_rid()]
	var result := space.intersect_ray(params)
	if result.is_empty():
		return pos
	var hit_pos: Vector3 = result.position
	# Place the trash slightly above the hit point so it rests on the surface.
	return Vector3(pos.x, hit_pos.y, pos.z)


## Called by the host when a player picks up this trash mid-air.
## Gives the trash to the player and despawns the body.
func pickup_by(player: Node) -> void:
	if not WorldSync.is_host():
		return
	if _landed or not is_instance_valid(self):
		return
	var p := player as Player
	if p == null:
		return
	# Set _landed first to prevent _finalize from racing with us.
	_landed = true
	if not p.is_multiplayer_authority():
		# Remote catcher: the hand lives on their peer. Mutating the host's
		# proxy of them would never reach the client (and leak a hand mesh).
		WorldSync.grant_caught_trash(p.get_multiplayer_authority(), trash_value, trash_type)
	else:
		# Get the visual for the hand mesh.
		var visual: Node3D = null
		for child in get_children():
			if child is Node3D and not child is CollisionShape3D:
				visual = (child as Node3D).duplicate()
				break
		# Give trash to the player. The node is named "PlayerInventory" (not
		# "Inventory") — use the exposed property like TrashItem does; the
		# wrong lookup used to despawn the trash without ever granting it.
		p.inventory.make_held_trash(trash_value, trash_type, visual)
	# Despawn via WorldSync so all clients remove it.
	WorldSync.despawn_networked(self)
