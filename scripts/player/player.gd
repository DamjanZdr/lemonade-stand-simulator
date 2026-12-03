class_name Player
extends CharacterBody3D

@export var move_speed: float = 3.0

## Temporary +20% move-speed bonus from the supporter-DLC duck. Each
## peer applies it to its own player for 5 minutes; re-serving a duck
## refreshes the timer rather than stacking.
var duck_speed_boost: float = 1.0
var _duck_boost_timer: SceneTreeTimer = null


func apply_duck_speed_boost(duration: float = 300.0) -> void:
	duck_speed_boost = 1.2
	var t := get_tree().create_timer(duration)
	_duck_boost_timer = t
	# The 300s timer outlives a player freed by leaving/menu return; resolve
	# self through a weakref so the callback never touches a freed node.
	var self_ref: WeakRef = weakref(self)
	t.timeout.connect(func() -> void:
		var me := self_ref.get_ref() as Player
		if me != null and me._duck_boost_timer == t:
			me.duck_speed_boost = 1.0
	)

const HINT_GROUND := "Aim at ground to place"
const HINT_STAND := "Aim at stand or table to place"

## Which stand this player is assigned to (set by whatever assigns players
## to stands ΓÇö the lobby, in real multiplayer). Null in solo/offline play,
## where there's no "your stand vs their stand" concept since only one
## person is playing ΓÇö see StandUnit.can_be_served_by() for how this is
## used to restrict serving another stand's customers in real multiplayer
## without blocking solo testing of every stand.
var assigned_stand: StandUnit = null
var assigned_stand_name: String = ""

## When true, the local player's camera won't make_current() immediately
## on spawn — the lobby-to-game camera tween handles the switch instead.
## Set by main.gd before spawning the player during game start.
static var defer_camera_claim: bool = false

var held_item: int = HeldItem.NONE
var held_item_data: Dictionary = { }
var held_mesh: Node3D = null

@export var gravity: float = 9.8
@export var sprint_multiplier: float = 5.0
@export var jump_velocity: float = 5.0
@export var rapid_fire_interval: float = 0.35

## When > 0, the player is stunned (hit by trash) and can't move.
## Decremented by the controller each physics frame. Set by the host
## via stun() and synced to clients via RPC.
var stun_timer: float = 0.0
const STUN_DOWN_DURATION: float = 2.0
var stun_fall_played: bool = false
var stun_recovering: bool = false
var stun_recover_timer: float = 0.0

## Crouch state (0 = standing, 1 = crouching). Toggled by CTRL/C.
var is_crouching: bool = false

# Last node hit by a raycast during an interact call; used by interactable
# scripts to know which collider the player actually clicked.
var last_interact_hit: Node = null

@onready var head: Node3D = $Head
@onready var hand_slot: Node3D = $Head/Camera3D/HandSlot
@onready var ray: RayCast3D = $Head/RayCast3D
@onready var camera: Camera3D = $Head/Camera3D
@onready var visuals: PlayerVisuals = $Visuals
@onready var inventory: PlayerInventory = $PlayerInventory
@onready var interaction = $PlayerInteraction
@onready var placement: PlayerPlacement = $PlayerPlacement
@onready var controller: PlayerController = $PlayerController

var _money_mode: bool = false


func is_money_mode() -> bool:
	return _money_mode


func set_money_mode(active: bool) -> void:
	_money_mode = active
	if interaction != null:
		interaction.set_money_mode(active)
	if active:
		EventBus.interaction_hint_changed.emit("")


## Dev-only (P key): pops the camera money tray out, or retracts it if
## already out. Skips the sale flow — no revenue, no register UI.
func toggle_money_tray_test() -> void:
	var tray := get_node_or_null("Head/Camera3D/Money") as MoneyController
	if tray == null:
		return
	if tray.is_active():
		tray.deactivate()
	else:
		tray.activate(20.0, 7.35)

# ---------------------------------------------------------------------------
#  Controller delegation wrappers
#  Object scripts (blackboard.gd, price_board.gd) call these on the Player
#  node directly. They forward to the PlayerController child that now owns
#  the real implementation.
# ---------------------------------------------------------------------------


func enter_priceboard_focus(
	focus_transform: Transform3D,
	focus_fov: float = -1.0,
	hide_hud: bool = true,
) -> void:
	controller.enter_priceboard_focus(focus_transform, focus_fov, hide_hud)


func is_in_priceboard_mode() -> bool:
	return controller.is_in_priceboard_mode() if controller != null else false


func exit_priceboard_focus() -> void:
	controller.exit_priceboard_focus()


## Stun the player for duration seconds (host-authoritative).
## Called when hit by thrown trash. The host can stun any player,
## including joiners. Synced to all clients via RPC.
func stun(duration: float) -> void:
	# Only the host should trigger stuns (trash physics run on host).
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		return
	stun_timer = maxf(stun_timer, duration)
	stun_fall_played = false
	stun_recovering = false
	stun_recover_timer = 0.0
	# Knocked-down carriers drop carried boxes on nearby clear ground so
	# stolen goods can be recovered before the thief reaches their stand.
	if placement != null:
		placement.drop_held_box_on_stun()
	# Sync to all clients (including the owning peer). The RPC is
	# authority-to-all, but we use rpc_id to reach the owning peer
	# even though the host doesn't have authority over that node.
	var owner_id := get_multiplayer_authority()
	if not multiplayer.has_multiplayer_peer():
		return
	if owner_id != 1:
		_sync_stun.rpc_id(owner_id, stun_timer)
	_sync_stun.rpc(stun_timer)


## Check if the player is currently stunned.
func is_stunned() -> bool:
	return stun_timer > 0.0


## Sync stun timer to clients (for animation/visuals).
## Called by the host on any player, including joiners.
@rpc("any_peer", "call_local", "reliable")
func _sync_stun(timer: float) -> void:
	# Only apply if we are the authority of this player, or if the
	# sender is the host (peer 1).
	var sender := multiplayer.get_remote_sender_id()
	if sender != 1 and not is_multiplayer_authority():
		return
	stun_timer = timer
	stun_fall_played = false
	stun_recovering = false
	stun_recover_timer = 0.0


## Clear the held item after a stun drop spawned it back into the world.
## Called host-side; routes to the owning client (or runs locally for the
## host's own player and solo play). The client's clear_held() mirrors the
## empty hand back to the host via request_held_item_sync.
func clear_held_stun() -> void:
	if multiplayer.has_multiplayer_peer() and get_multiplayer_authority() != 1:
		_rpc_clear_held_stun.rpc_id(get_multiplayer_authority())
	else:
		_rpc_clear_held_stun()


@rpc("any_peer", "call_local", "reliable")
func _rpc_clear_held_stun() -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 1 and not is_multiplayer_authority():
		return
	if placement != null:
		placement.clear_placement_ghost()
	if inventory != null:
		inventory.clear_held()


## Play an emote locally and on every peer. Only the owning peer may
## trigger it — remote peers just play the visual + lock locomotion.
func play_emote(anim_name: String) -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_play_emote.rpc(anim_name)
	else:
		_apply_emote(anim_name)


@rpc("any_peer", "call_local", "reliable")
func _rpc_play_emote(anim_name: String) -> void:
	var sender := multiplayer.get_remote_sender_id()
	# 0 = the call_local dispatch on the sender's own machine; a real RPC
	# must come from this player's owning peer.
	if sender != 0 and sender != get_multiplayer_authority():
		return
	_apply_emote(anim_name)


func _apply_emote(anim_name: String) -> void:
	if visuals == null:
		return
	var length := visuals.get_anim_length(anim_name)
	if length <= 0.0:
		return
	visuals.play_emote(anim_name)
	if controller != null:
		# Lock ends slightly before the clip does, so the 0.25s locomotion
		# blend overlaps the emote's tail instead of holding a frozen frame.
		controller.set_emote_lock(
			maxf(length - 0.1, 0.2), visuals.emote_has_locomotion_legs(anim_name)
		)


func _enter_tree() -> void:
	# Multiplayer authority: nodes spawned via main.gd's per-peer spawning
	# are named after the owning peer's ID, matching the pattern used by
	# the Phase 1 networking test scene. A statically-placed Player (e.g.
	# in an editor preview scene with a non-numeric name) keeps the
	# default authority (peer 1 / host), which is also correct for solo
	# play using the default OfflineMultiplayerPeer.
	if name.is_valid_int():
		set_multiplayer_authority(int(name))
	GameLog.log(
		"[Player] _enter_tree name=%s authority=%d my_id=%d is_auth=%s"
		% [
			name,
			get_multiplayer_authority(),
			multiplayer.get_unique_id(),
			is_multiplayer_authority(),
		]
	)
	_setup_position_replication()


## So other peers can see where a remote player physically is, even
## though only the authoritative peer drives that player's own movement
## input/physics locally.
func _setup_position_replication() -> void:
	var sync := MultiplayerSynchronizer.new()
	sync.name = "PositionSync"
	# Explicitly set the synchronizer's authority to match the player's.
	# Without this, the synchronizer may not know which peer is the
	# authority and won't replicate position/rotation to other peers.
	sync.set_multiplayer_authority(get_multiplayer_authority())
	# Set replication config BEFORE adding to tree ΓÇö otherwise the
	# synchronizer tries to start replication with no config and errors.
	var config := SceneReplicationConfig.new()
	config.add_property(NodePath("../:position"))
	config.add_property(NodePath("../:rotation"))
	sync.replication_config = config
	add_child(sync)
	GameLog.log(
		"[Player] PositionSync set up for %s authority=%d"
		% [name, sync.get_multiplayer_authority()]
	)


func _ready() -> void:
	add_to_group("player")
	GameLog.log(
		"[Player] _ready name=%s authority=%d my_id=%d is_auth=%s"
		% [
			name,
			get_multiplayer_authority(),
			multiplayer.get_unique_id(),
			is_multiplayer_authority(),
		]
	)
	_setup_visuals()
	if is_multiplayer_authority():
		configure_local_player()
		# Compile every spawnable's render pipelines up front — per-action
		# stall attribution (rblock/adraw) pointed at driver-side work.
		WorldSync.warmup_pipelines(self)
	else:
		# This is another peer's player, replicated here so we can see
		# them ΓÇö not ours to control. Skip capturing input/camera/audio,
		# which would otherwise fight with our own local player for them.
		# Log the initial position so we can see if the synchronizer
		# is updating it over time.
		GameLog.log("[Player] Remote player %s initial pos=%s" % [name, str(global_position)])
		# Set up a one-shot timer to check if position is being updated
		var timer := get_tree().create_timer(3.0)
		timer.timeout.connect(
			func():
				if is_instance_valid(self):
					GameLog.log(
						"[Player] Remote player %s pos after 3s=%s" % [name, str(global_position)]
					),
		)
	# Customization may arrive after the player node has already spawned
	# (especially on late-joining clients), so re-apply it whenever the
	# host broadcasts an updated roster.
	LobbyManager.roster_changed.connect(_on_roster_changed)


## Applies local-player-only setup: mouse capture, camera, audio, and physics.
## Called from _ready for the local player, and from main.gd when a late
## joiner's authority is claimed after the spawner replicates the node.
func configure_local_player() -> void:
	# The ESC menu can already be open (ESC during the Day X intro).
	if not EventBus.esc_menu_open:
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	# Layer 2 is used by the screen-space outline system for white fill nodes.
	# The main camera must not render them ΓÇö only the SubViewport OutlineCamera does.
	# get_node_or_null: script-built Players (headless fixtures) have no
	# camera rig; a hard $ lookup aborted the rest of this setup.
	var cam := get_node_or_null("Head/Camera3D") as Camera3D
	if cam != null:
		cam.cull_mask &= ~2
		cam.fov = SettingsManager.get_fov()
		# Don't claim the camera if the lobby-to-game tween is handling it.
		if not defer_camera_claim:
			cam.make_current()
			GameLog.log("[Player] Camera made current for local player %s" % name)
		var listener := cam.get_node_or_null("AudioListener3D") as AudioListener3D
		if listener:
			listener.make_current()

	# Smooth movement over small ledges and slopes (sidewalks, curbs, etc.)
	up_direction = Vector3.UP
	floor_max_angle = deg_to_rad(60.0)
	floor_snap_length = 0.3
	floor_constant_speed = true
	floor_stop_on_slope = false
	floor_block_on_wall = false

	# Precompute shared box metrics and load the workstation scene for placement.
	if placement != null:
		placement.configure_local_player()


## Set up the PlayerVisuals: apply customization from the lobby roster,
## hide the model for the local player (first-person), and start the idle
## animation. If no customization has arrived yet, the empty dictionary
## applies the default appearance so it matches the lobby defaults.
func _setup_visuals() -> void:
	if visuals == null:
		return
	# Mark as player visual so eye look-at targets other players, not "Player"
	visuals.is_player_visual = true
	# Apply customization from the lobby roster (empty = default appearance).
	var peer_id := int(name)
	var entry: Dictionary = LobbyManager.roster.get(peer_id, { })
	var custom: Dictionary = entry.get("customization", { })
	visuals.apply_customization(custom)
	# Hide visuals for the local player (first-person camera)
	# Remote players see the full character model
	visuals.visible = not is_multiplayer_authority()
	# Start idle animation
	visuals.play_anim("Idle")
	controller.set_current_animation("Idle")


## Re-apply customization whenever the host broadcasts a roster update.
## The initial spawn may happen before the client's roster entry for this
## peer has arrived, so this fixes remote players appearing random.
func _on_roster_changed() -> void:
	if visuals == null:
		return
	var peer_id := int(name)
	var entry: Dictionary = LobbyManager.roster.get(peer_id, { })
	var custom: Dictionary = entry.get("customization", { })
	visuals.apply_customization(custom)

# ---------------------------------------------------------------------------
#  Placement delegation wrappers
#  PlayerInteraction, PlayerInventory, and object scripts (press, pitcher,
#  fruit_bin, etc.) call these on the Player node directly. They forward to
#  the PlayerPlacement child that now owns the real implementation.
# ---------------------------------------------------------------------------


## Rapid-fire interval adjusted by the nimbleness upgrade. Used by
## PlayerInteraction to throttle held-mouse deposits.
func get_rapid_fire_interval() -> float:
	# Nimbleness belongs to the acting player's own stand, so each
	# teammate's deposit speed tracks their own progression.
	var nimble_bonus: float = UpgradeManager.get_effect_total_for_stand(
		"nimbleness",
		assigned_stand.name if assigned_stand != null else "",
	)
	if nimble_bonus > 0.0:
		return rapid_fire_interval / (1.0 + nimble_bonus)
	return rapid_fire_interval


func pickup_container(interactable: Interactable, container_type: String) -> void:
	placement.pickup_container(interactable, container_type)


func remove_placement_groups(node: Node) -> void:
	placement.remove_placement_groups(node)


func held_pitcher_has_contents() -> bool:
	return placement.held_pitcher_has_contents()


func empty_held_pitcher() -> void:
	placement.empty_held_pitcher()


func is_aiming_at_grid() -> bool:
	return placement.is_aiming_at_grid()


func is_placement_surface(collider: Object) -> bool:
	return placement.is_placement_surface(collider)


func is_ground_surface(collider: Object) -> bool:
	return placement.is_ground_surface(collider)


func find_customer_in_ancestors(node: Node) -> Customer:
	return placement.find_customer_in_ancestors(node)


func find_pedestrian_in_ancestors(node: Node) -> Pedestrian:
	return placement.find_pedestrian_in_ancestors(node)


func _set_visual_visible(node: Node, on: bool) -> void:
	if node is GeometryInstance3D or node is CanvasItem:
		node.visible = on
	for child in node.get_children():
		_set_visual_visible(child, on)
