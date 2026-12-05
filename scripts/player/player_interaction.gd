class_name PlayerInteraction
extends Node
## Handles first-person raycast, interaction hints, and primary/secondary interact dispatch.

@onready var _player: Player = get_parent() as Player

## Currently highlighted interactable.
var hovered: Interactable = null
## Currently highlighted thrown trash body (RigidBody3D, in-flight or landed).
var _hovered_trash_body: RigidBody3D = null

var _last_hint: String = ""
var _last_press_holding_fruit: bool = false

# --- Rapid-fire bin deposit ---
var _primary_held: bool = false
var _rapid_fire_timer: float = 0.0
# Cup stacks have a small collider (matching the real cup's size), so a tiny
# bit of mouse drift while holding can make the raycast momentarily miss it
# — especially right after placing the very first cup, when re-aiming is the
# only way it used to "reconnect". Remember the last cup stack we deposited
# into and keep targeting it while held, as long as it's still valid.
var _rapid_fire_cup_target: CupStack = null

# --- Throw charge ---
var _throw_charging: bool = false
var _throw_charge: float = 0.0
const THROW_MAX_CHARGE: float = 1.0
const THROW_CHARGE_RATE: float = 1.5 # seconds to full charge
const THROW_MIN_FORCE: float = 3.0
const THROW_MAX_FORCE: float = 12.0
const THROW_UPWARD: float = 0.4 # upward bias for arc

# --- Per-frame lookup cache (avoids redundant tree walks) ---
var _frame_press: Press = null
var _frame_dispenser: WaterDispenser = null
var _frame_lookups_done: bool = false


func _ready() -> void:
	if _player == null:
		push_warning("PlayerInteraction: parent is not a Player")


## Clear the current hover state so the next poll_hint() re-applies
## highlights from scratch. Used after workstation moves where the
## hovered object's outline was removed but the reference is stale.
func clear_hover() -> void:
	if hovered and is_instance_valid(hovered):
		hovered.set_highlight(false)
	hovered = null


## Tells the interaction module whether the player is in money mode so it can
## clear highlights and hints.
func set_money_mode(active: bool) -> void:
	if active and hovered and is_instance_valid(hovered):
		hovered.set_highlight(false)
		hovered = null
	if active and _hovered_trash_body and is_instance_valid(_hovered_trash_body):
		_set_trash_body_highlight(_hovered_trash_body, false)
		_hovered_trash_body = null
	if active:
		_last_hint = ""
		EventBus.interaction_hint_changed.emit("")


## Called from Player._unhandled_input to track the primary mouse button.
func set_primary_held(held: bool) -> void:
	# A deposit tick can be owed-but-unfired when the button is released
	# (release landed between the timer elapsing and _process running).
	# Process it now so a held supply box isn't left one unit short.
	if not held and _primary_held and _rapid_fire_timer <= 0.0:
		update_rapid_fire(0.0)
	_primary_held = held
	if held:
		_rapid_fire_timer = _player.get_rapid_fire_interval()
		_rapid_fire_cup_target = null
		# Empty boxes use direct disposal/placement; loose trash can be thrown.
		if (
			_player.inventory.held_item == HeldItem.TRASH
			and _player.inventory.held_item_data.get("trash_type", "") != "empty_box"
			and _get_looked_at_trashcan() == null
		):
			_throw_charging = true
			_throw_charge = 0.0
	else:
		_rapid_fire_cup_target = null
		# Release throw if charging.
		if _throw_charging:
			_throw_charging = false
			_do_throw(_throw_charge)
			_throw_charge = 0.0
			EventBus.throw_charge_changed.emit(0.0, false)


## Reset the per-frame press/dispenser cache at the start of each physics tick.
func update_frame_lookups() -> void:
	_frame_lookups_done = false


## Check if the player's raycast is hitting a thrown-trash body.
## Returns the RigidBody3D if so, null otherwise. Works mid-air.
func _get_looked_at_thrown_trash() -> RigidBody3D:
	if not _player.ray.is_colliding():
		return null
	var node: Node = _player.ray.get_collider()
	while node != null:
		if node is RigidBody3D and node.has_meta("is_thrown_trash"):
			return node as RigidBody3D
		node = node.get_parent()
	return null


func _get_looked_at_trashcan() -> Trashcan:
	if not _player.ray.is_colliding():
		return null
	var node := _player.ray.get_collider() as Node
	while node != null:
		if node is Trashcan:
			return node as Trashcan
		node = node.get_parent()
	return null


## Format a cup's recipe for the held-item hint ("3 Lemon · 2 sugar · 5 ice").
func _recipe_hint_string(recipe: Dictionary) -> String:
	var parts: Array[String] = []
	var fc := int(recipe.get("fruit_count", 0.0))
	var ft := str(recipe.get("fruit_type", ""))
	var sg := int(recipe.get("sugar", 0.0))
	var ic := int(recipe.get("ice", 0.0))
	if fc > 0 and ft != "":
		parts.append("%s %s" % [str(fc), tr(ft.capitalize())])
	if sg > 0:
		parts.append("%s %s" % [str(sg), tr("sugar")])
	if ic > 0:
		parts.append("%s %s" % [str(ic), tr("ice")])
	if parts.is_empty():
		return tr("Just water") if float(recipe.get("water", 0.0)) > 0.0 else tr("unknown recipe")
	return " · ".join(parts)


func poll_hint() -> void:
	# No world hover while a blocking overlay is up (mail report, menus,
	# day-end "Day X" card): the outline overlay renders above every UI
	# layer, so highlights would bleed through the panel/black screen.
	if EventBus.day_transition_active or Input.mouse_mode != Input.MOUSE_MODE_CAPTURED:
		if hovered and is_instance_valid(hovered):
			hovered.set_highlight(false)
		hovered = null
		if _hovered_trash_body and is_instance_valid(_hovered_trash_body):
			_set_trash_body_highlight(_hovered_trash_body, false)
		_hovered_trash_body = null
		if _last_hint != "":
			_last_hint = ""
			EventBus.interaction_hint_changed.emit("")
		return
	var interactable := get_looked_at_interactable()
	# Check for thrown trash body (works mid-air or after landing).
	var thrown := _get_looked_at_thrown_trash() if interactable == null else null
	# Update interactable highlight.
	if interactable != hovered:
		if hovered and is_instance_valid(hovered):
			hovered.set_highlight(false)
		hovered = interactable
		if hovered:
			hovered.set_highlight(true)
	# The floating prompt above heads is otherwise only evaluated when the
	# hover target changes. A customer reaching their queue slot or a
	# pedestrian finishing conversion while already hovered would never
	# show theirs. show_interact_prompt is internally guarded against
	# re-entry, so re-evaluating every frame is cheap and safe. Only ever
	# re-shows — never hides — so active dialogue bubbles are untouched.
	if hovered and is_instance_valid(hovered):
		if hovered is PedestrianInteractable:
			var ped := (hovered as PedestrianInteractable).get_parent() as Pedestrian
			if ped != null and ped.can_interact():
				ped.show_interact_prompt(WorldSync.get_local_player())
		elif hovered is CustomerInteractable:
			var cust := (hovered as CustomerInteractable).get_parent() as Customer
			if (
				cust != null and not cust.is_stunned()
				and (
					cust.state == Customer.CustomerState.WAITING
					or cust.state == Customer.CustomerState.AWAITING_PAYMENT
				)
			):
				cust.show_interact_prompt(WorldSync.get_local_player())
	# Update thrown trash highlight.
	if thrown != _hovered_trash_body:
		if _hovered_trash_body and is_instance_valid(_hovered_trash_body):
			_set_trash_body_highlight(_hovered_trash_body, false)
		_hovered_trash_body = thrown
		if _hovered_trash_body:
			_set_trash_body_highlight(_hovered_trash_body, true)
	elif hovered and is_instance_valid(hovered) and hovered is Press:
		# Re-apply highlight only when held-item state changes (not every frame)
		var holding_fruit_now: bool = _player.inventory.held_item == HeldItem.SUPPLY_BOX \
				and _player.inventory.held_item_data.get("source") == "bin_scoop"
		if holding_fruit_now != _last_press_holding_fruit:
			_last_press_holding_fruit = holding_fruit_now
			hovered.set_highlight(true)
	var hint := ""
	# Pedestrians show their own hint (offer / serve) regardless of held item.
	if interactable is PedestrianInteractable:
		hint = interactable.get_hint(_player)
		if hint != _last_hint:
			_last_hint = hint
			EventBus.interaction_hint_changed.emit(hint)
		return
	if _player.inventory.held_item_data.get("is_trash", false):
		if _get_looked_at_trashcan() != null:
			hint = _get_looked_at_trashcan().get_hint(_player)
		elif _player.inventory.held_item_data.get("trash_type", "") == "empty_box":
			hint = "Empty box | LMB: place | aim at trashcan to recycle"
		else:
			hint = "Trash | LMB: hold to throw | find a trashcan"
		if hint != _last_hint:
			_last_hint = hint
			EventBus.interaction_hint_changed.emit(hint)
		return
	if _player.inventory.held_item == HeldItem.CONTAINER:
		var container_type: String = _player.inventory.held_item_data.get("container_type", "")
		# Check if looking at trashcan for recycling
		if interactable != null and interactable.is_in_group("trashcan"):
			hint = interactable.get_hint(_player)
			if hint != _last_hint:
				_last_hint = hint
				EventBus.interaction_hint_changed.emit(hint)
			return
		# Check if looking at water tap with pitcher
		if interactable is WaterTap:
			if container_type == "pitcher":
				var _recipe: Dictionary = _player.inventory.held_item_data.get("saved_recipe", { })
				if _recipe.get("water", 0.0) > 0.0:
					hint = "Pitcher | already has water"
				else:
					hint = "Pitcher | LMB: fill with water"
			else:
				hint = tr("%s | LMB: place") % _player.inventory.get_held_item_name()
		else:
			hint = tr("%s | LMB: place") % _player.inventory.get_held_item_name()
		if container_type == "pitcher":
			var press := _find_looked_at_press()
			if press != null:
				var snap_recipe: Dictionary = _player.inventory.held_item_data.get(
					"saved_recipe",
					{ },
				)
				hint = press.get_pitcher_snap_hint(snap_recipe)
				if hint != _last_hint:
					_last_hint = hint
					EventBus.interaction_hint_changed.emit(hint)
				return
			var dispenser := _find_looked_at_dispenser()
			if dispenser != null:
				hint = dispenser.get_hint(_player)
				if hint != _last_hint:
					_last_hint = hint
					EventBus.interaction_hint_changed.emit(hint)
				return
		if _player.placement._ghost_valid:
			hint = tr("%s | LMB: place") % _player.inventory.get_held_item_name()
		else:
			if container_type == "workstation":
				hint = _player.HINT_GROUND
			else:
				hint = tr("%s | %s") % [
					_player.inventory.get_held_item_name(),
					tr(_player.HINT_STAND),
				]
		if container_type == "pitcher" and _player.held_pitcher_has_contents():
			hint += "  |  RMB: empty"
	elif _player.inventory.held_item == HeldItem.SUPPLY_BOX \
			and _player.inventory.held_item_data.get("source") == "bin_scoop":
		# Bin scoops can only be deposited into bins/presses/pitchers
		if interactable != null:
			hint = interactable.get_hint(_player)
		else:
			hint = tr("%s | aim at bin, press, or trash to deposit") % _player \
					.inventory \
					.get_held_item_name()
	elif _player.inventory.held_item == HeldItem.SUPPLY_BOX \
			and _player.inventory.held_item_data.get("ingredient_type") == "cups":
		var _held_name := _player.inventory.get_held_item_name()
		hint = tr("%s | LMB: place 1 cup") % _held_name
		if _player.is_aiming_at_grid():
			hint = tr("%s | LMB: place box on grid") % _held_name
		if interactable is SupplyBox:
			hint = tr("%s | LMB: stack box") % _held_name
		if interactable is CupStack:
			hint = tr("%s | LMB: add 1 cup") % _held_name
	elif _player.inventory.held_item == HeldItem.SUPPLY_BOX:
		var _hn := _player.inventory.get_held_item_name()
		hint = tr("%s | LMB: place box") % _hn
		if _player.is_aiming_at_grid():
			hint = tr("%s | LMB: place on grid") % _hn
		if interactable is SupplyBox:
			hint = tr("%s | LMB: stack on box") % _hn
	elif _player.inventory.held_item == HeldItem.CUP_EMPTY:
		hint = "Empty Cup | LMB: place cup"
		if interactable is CupStack:
			hint = "Empty Cup | LMB: add to stack"
		if interactable is CupTray:
			hint = "Empty Cup | LMB: place on tray"
		var cup_can := _get_looked_at_trashcan()
		if cup_can != null:
			hint = cup_can.get_hint(_player)
	elif _player.inventory.held_item == HeldItem.CUP_FILLED:
		var held_recipe: Dictionary = _player.inventory.held_item_data.get("recipe", { })
		hint = tr("[%s]\nFilled Cup | LMB: place filled cup") % _recipe_hint_string(held_recipe)
		if _player.ray.is_colliding():
			var hit_node: Node = _player.ray.get_collider() as Node
			var has_customer := _player.find_customer_in_ancestors(hit_node) != null
			var has_ped := _player.find_pedestrian_in_ancestors(hit_node) != null
			var has_duck := _find_duck_in_ancestors(hit_node) != null
			if has_customer or has_ped or has_duck:
				hint = "Filled Cup | LMB: serve lemonade"
		if interactable is CupTray:
			hint = tr("[%s]\nFilled Cup | LMB: place on tray") % _recipe_hint_string(held_recipe)
		var filled_can := _get_looked_at_trashcan()
		if filled_can != null:
			hint = filled_can.get_hint(_player)
	else:
		hint = interactable.get_hint(_player) if interactable else ""
		# Thrown trash (mid-air or landed) — pickupable with empty hands.
		if not interactable and _player.inventory.held_item == HeldItem.NONE and thrown:
			hint = "Trash | LMB: pick up"
		# Append pickup hint when looking at a pickupable object with empty hands
		if interactable and _player.inventory.held_item == HeldItem.NONE:
			var pickupable := interactable.find_child("Pickupable", false, false)
			if (
				pickupable != null and pickupable.can_pick_up(_player)
				and not hint.contains(tr("pick up"))
			):
				hint = hint + "  |  RMB: pick up" if hint != "" else "RMB: pick up"
	if hint != _last_hint:
		_last_hint = hint
		EventBus.interaction_hint_changed.emit(hint)


func primary_interact() -> void:
	GameLog.mark("interact")
	# Check if looking at an interactable first (even when holding items)
	var interactable := get_looked_at_interactable()
	if _player.held_item_data.get("snap_pending", false) \
			or _player.held_item_data.get("pickup_pending", false) \
			or _player.held_item_data.get("serve_pending", false):
		GameLog.log(
			"[PLACE-DIAG] interaction blocked snap=%s pickup=%s serve=%s"
			% [
				_player.held_item_data.get("snap_pending", false),
				_player.held_item_data.get("pickup_pending", false),
				_player.held_item_data.get("serve_pending", false),
			]
		)
		return

	# Duck-typed: naming the Lemonader class here would form a script
	# dependency cycle (Lemonader -> Pitcher -> Player -> this script).
	if interactable != null and interactable.has_method("request_action"):
		interactable.interact(_player)
		return

	# Walking pedestrians take priority: first click starts the offer no matter
	# what the player is holding. Subsequent clicks serve lemonade.
	if interactable is PedestrianInteractable:
		interactable.interact(_player)
		return

	# Customer interaction: asking for an order should work regardless of
	# what the player is holding (empty hands, fruit bin, etc.), as long as
	# they're not holding a filled cup (which serves instead). This must be
	# checked before container/supply-box placement so that clicking a
	# customer while holding a fruit bin asks for the order instead of
	# trying to place the bin.
	if interactable is CustomerInteractable \
			and _player.inventory.held_item != HeldItem.CUP_FILLED:
		interactable.interact(_player)
		return

	# Unified pickup path: if the interactable has a Pickupable component and
	# we can pick it up, let it handle pickup/held-item setup.
	# Skip this for bins (FruitBin, IngredientBin) — their interact() method
	# handles LMB (take fruit / pick up if empty) with richer logic than the
	# generic Pickupable path, which would always pick up the container.
	if _player.inventory.held_item == HeldItem.NONE and interactable != null:
		var is_bin := interactable.is_in_group("bin")
		if not is_bin:
			# A workstation with items on it is "full" — like a full container,
			# it can only be picked up with RMB. LMB should hit the items
			# on the table, not yank the whole table out from under them.
			# Items sit as world siblings (not children) until pickup, so
			# the check has to be positional.
			var workstation_full := (
				interactable is Workstation and (interactable as Workstation).has_items_on()
			)
			# Same rule for a loaded cup tray — LMB should hit the cups.
			var tray_full := interactable is CupTray and (interactable as CupTray).has_cups()
			if not workstation_full and not tray_full:
				var pickupable := interactable.find_child("Pickupable", false, false)
				if pickupable != null and pickupable.can_pick_up(_player):
					pickupable.pick_up(_player)
					return

	# Pick up thrown trash (RigidBody3D, mid-air or landed) with empty hands.
	# Uses WorldSync so the pickup is networked — any player can catch it.
	if _player.inventory.held_item == HeldItem.NONE:
		var thrown_body := _get_looked_at_thrown_trash()
		if thrown_body:
			# Clear highlight.
			if _hovered_trash_body == thrown_body:
				_set_trash_body_highlight(thrown_body, false)
				_hovered_trash_body = null
			# Request pickup via WorldSync (host picks up directly, clients
			# send RPC to host). The host gives the trash to the player
			# and despawns the body for all peers.
			WorldSync.request_thrown_trash_pickup(thrown_body, _player.get_path())
			return

	# Trash items can be disposed of at a trashcan, thrown, or placed
	# (empty boxes can be dropped on the ground).
	if _player.inventory.held_item_data.get("is_trash", false):
		if _throw_charging:
			return
		var trashcan := _get_looked_at_trashcan()
		if trashcan != null:
			trashcan.interact(_player)
			_player.placement._destroy_ghost()
			return
		# Empty boxes can be placed on the ground or stacked on other
		# boxes (ghost is shown by update_ghost). If looking at a supply
		# box, stack on top of it; otherwise drop on the ground.
		if _player.held_item_data.get("trash_type", "") == "empty_box":
			# Check if looking at a supply box to stack on.
			if _player.ray.is_colliding():
				var node: Node = _player.ray.get_collider()
				while node != null:
					if node is SupplyBox:
						_player.placement._place_held_trash_box_on_stack(node as SupplyBox)
						return
					if node is DeliveryGrid:
						_player.placement._place_held_trash_box_on_grid(
							node as DeliveryGrid,
							_player.ray.get_collision_point(),
						)
						return
					node = node.get_parent()
			# Only drop if the ghost is valid (green). If the ghost is red
			# (invalid placement area like the street), refuse the drop
			# instead of placing the box in front of the player.
			if _player.placement._ghost_valid:
				_player.placement._drop_trash()
			else:
				EventBus.interaction_hint_changed.emit("Cannot place here - stand area only!")
			return
		# Other trash types — throw charge system handles release.
		# set_primary_held started charging and set_primary_held(false)
		# will throw on release.
		return

	# Containers and unopened delivery boxes can be recycled at a trashcan.
	if _player.inventory.held_item in [HeldItem.CONTAINER, HeldItem.SUPPLY_BOX]:
		var trashcan := _get_looked_at_trashcan()
		if trashcan != null:
			trashcan.interact(_player)
			_player.placement._destroy_ghost()
			return

	# Handle water tap interaction when holding pitcher - fill directly
	var container_type: String = ""
	if interactable is WaterTap and _player.inventory.held_item == HeldItem.CONTAINER:
		container_type = _player.inventory.held_item_data.get("container_type", "")
		if container_type == "pitcher":
			var recipe: Dictionary = _player.inventory.held_item_data.get("saved_recipe", { })
			# Once cups have been poured the recipe is locked — no water
			# top-ups until the pitcher is emptied.
			var cups_poured: int = int(
				_player
				.inventory
				.held_item_data
				.get("saved_cups_poured", recipe.get("cups_poured", 0))
			)
			var current_water: float = recipe.get("water", 0.0)
			if cups_poured > 0:
				EventBus.interaction_hint_changed.emit(
					"Recipe locked — cups already poured from this pitcher"
				)
			else:
				var current_fruit: float = recipe.get("fruit_count", recipe.get("lemons", 0.0))
				var liquid_volume: float = current_fruit + current_water
				var fill: float = Balancing.PITCHER_MAX_LIQUID - liquid_volume
				if fill > 0.0:
					recipe["water"] = current_water + fill
					_player.inventory.held_item_data["saved_recipe"] = recipe
					_player.inventory.held_item_data["has_liquid"] = true
					EventBus.pitcher_ingredient_added.emit("water", fill)
					# Animate eraser on the held mesh instead of recreating it
					var hand_mesh := _player.inventory.get_hand_mesh()
					if hand_mesh is Pitcher:
						(hand_mesh as Pitcher).fill_water_slow(fill, 4.0)
					EventBus.interaction_hint_changed.emit("Pitcher filled with water!")
				else:
					EventBus.interaction_hint_changed.emit("Pitcher is already full!")
			return

	if _player.inventory.held_item == HeldItem.CONTAINER:
		container_type = _player.inventory.held_item_data.get("container_type", "")
		if container_type == "pitcher":
			var press := _find_looked_at_press()
			if press != null:
				var snap_recipe: Dictionary = _player.inventory.held_item_data.get(
					"saved_recipe",
					{ },
				)
				if press.can_snap_pitcher(snap_recipe):
					# Host-authoritative snap: on the host, place the pitcher
					# locally and snap it. On a client, send an RPC to the
					# host which spawns the pitcher, snaps it, and syncs to
					# all clients. This avoids the client getting null from
					# WorldSync.request_spawn() and never snapping.
					if WorldSync.is_host():
						# The ghost may have been destroyed mid-hold
						# (e.g. aiming at a trashcan) — recreate it at
						# the snap point before placing.
						var snap_pos := press.get_snap_global_position()
						if _player.placement.ensure_snap_ghost(snap_pos):
							var placed := _player.placement._try_place_container()
							if placed is Pitcher:
								press.snap_pitcher(placed as Pitcher)
								press.sync_snapped_pitcher()
					else:
						var stand_owner := ""
						if (
							_player.assigned_stand != null
							and is_instance_valid(_player.assigned_stand)
						):
							stand_owner = _player.assigned_stand.name
						if not _player.held_item_data.get("snap_pending", false):
							_player.held_item_data["snap_pending"] = true
							WorldSync.request_pitcher_snap(press, snap_recipe, stand_owner)
					return
				GameLog.log(
					"[PLACE-DIAG] press snap rejected target=%s recipe=%s"
					% [press.get_path(), snap_recipe]
				)
				EventBus.interaction_hint_changed.emit(press.get_pitcher_snap_hint(snap_recipe))
				return
			var dispenser := _find_looked_at_dispenser()
			if dispenser != null:
				var _recipe: Dictionary = _player.inventory.held_item_data.get("saved_recipe", { })
				if dispenser.can_snap_pitcher_from_recipe(_recipe):
					# Host-authoritative snap: on the host, place the pitcher
					# locally and snap it. On a client, send an RPC to the
					# host which spawns the pitcher, snaps it, and syncs to
					# all clients.
					if WorldSync.is_host():
						# Same null-ghost guard as the press path above.
						var snap_pos := dispenser.get_snap_global_position()
						if _player.placement.ensure_snap_ghost(snap_pos):
							var placed := _player.placement._try_place_container()
							if placed is Pitcher:
								dispenser.snap_pitcher(placed as Pitcher)
					else:
						var stand_owner := ""
						if (
							_player.assigned_stand != null
							and is_instance_valid(_player.assigned_stand)
						):
							stand_owner = _player.assigned_stand.name
						if not _player.held_item_data.get("snap_pending", false):
							_player.held_item_data["snap_pending"] = true
							WorldSync.request_pitcher_snap(dispenser, _recipe, stand_owner)
					return
				GameLog.log(
					"[PLACE-DIAG] dispenser snap rejected target=%s recipe=%s"
					% [dispenser.get_path(), _recipe]
				)
				# Can't snap to dispenser — fall through to normal placement
		var from_box: bool = _player.inventory.held_item_data.get("from_delivery_box", false)
		if from_box and _player.ray.is_colliding():
			var node: Node = _player.ray.get_collider()
			while node != null:
				if node is SupplyBox:
					_player.placement._ghost_valid = true
					var box_pos := (node as SupplyBox).global_position
					var g := _player.placement._ghost
					var offset: float = g.get_meta("bottom_offset", 0.0) if g else 0.0
					_player.placement._ghost.global_position = box_pos + Vector3(
						0,
						0.262 - offset,
						0,
					)
					_player.placement._try_place_container()
					return
				node = node.get_parent()
			# Ground placement for equipment boxes
			if not _player.is_placement_surface(_player.ray.get_collider()):
				_player.placement._ghost_valid = false
				return
		_player.placement._try_place_container()
		return

	# Handle single empty cup placement or pitcher interaction
	if _player.inventory.held_item == HeldItem.CUP_EMPTY:
		# Trashcan disposes the cup for a small refund.
		var cup_trashcan := _get_looked_at_trashcan()
		if cup_trashcan != null:
			cup_trashcan.interact(_player)
			return
		# First check if looking at a pitcher to fill cup
		if interactable is Pitcher:
			_player.last_interact_hit = _player.ray.get_collider()
			(interactable as Pitcher).interact(_player)
			_player.last_interact_hit = null
			return
		# Then check for cup stack
		if interactable is CupStack:
			_player.last_interact_hit = _player.ray.get_collider()
			(interactable as CupStack).interact(_player)
			_player.last_interact_hit = null
			return
		# Then check for water tap
		if interactable is WaterTap:
			_player.last_interact_hit = _player.ray.get_collider()
			(interactable as WaterTap).interact(_player)
			_player.last_interact_hit = null
			return
		# Snap into a free tray slot
		if interactable is CupTray:
			_player.placement._place_cup_on_tray(interactable)
			return
		# Place on surface to start new stack
		if _player.ray.is_colliding() and _player.placement.is_stand_or_workstation_surface(
				_player.ray.get_collider(),
			):
			_player.placement._place_single_cup(false)
			return
		return

	# Handle filled cup - serve to customer or place on surface
	if _player.inventory.held_item == HeldItem.CUP_FILLED:
		# Trashcan dumps the cup for the same refund as a clean cup.
		var filled_trashcan := _get_looked_at_trashcan()
		if filled_trashcan != null:
			filled_trashcan.interact(_player)
			return
		# Snap into a free tray slot
		if interactable is CupTray:
			_player.placement._place_cup_on_tray(interactable)
			return
		# First check if looking at a customer or pedestrian to serve.
		if _player.ray.is_colliding():
			var hit_node: Node = _player.ray.get_collider() as Node
			var customer: Customer = _player.find_customer_in_ancestors(hit_node)
			if customer != null:
				var peer_id := int(_player.name)
				var recipe_data: Dictionary = _player.inventory.held_item_data.get("recipe", { })
				customer.request_serve(peer_id, recipe_data)
				return
			var ped: Pedestrian = _player.find_pedestrian_in_ancestors(hit_node)
			if ped != null:
				var peer_id := int(_player.name)
				var recipe_data: Dictionary = _player.inventory.held_item_data.get("recipe", { })
				ped.request_serve(peer_id, recipe_data)
				return
			# DLC duck: serves like a customer (lemon cups only — the duck
			# ignores anything else itself, so no filtering needed here).
			var duck := _find_duck_in_ancestors(hit_node)
			if duck != null:
				(duck as Interactable).interact(_player)
				return
		# Then place on surface (only on workstation/stand, not ground)
		if _player.ray.is_colliding():
			var collider := _player.ray.get_collider()
			if _player.placement.is_stand_or_workstation_surface(collider):
				_player.placement._place_filled_cup()
				return
		return

	# Special handling for cup box - place stack on surface or deposit to existing
	if _player.inventory.held_item == HeldItem.SUPPLY_BOX \
			and _player.inventory.held_item_data.get("source") == "delivery" \
			and _player.inventory.held_item_data.get("ingredient_type") == "cups":
		if _player.ray.is_colliding():
			var node: Node = _player.ray.get_collider()
			while node != null:
				if node is SupplyBox:
					# Stack the cup box on top of the hovered stack
					_player.placement._place_held_supply_box_on_stack(node as SupplyBox)
					return
				if node is DeliveryGrid:
					# Place on the delivery grid
					_player.placement._place_held_supply_box_on_grid(
						node as DeliveryGrid,
						_player.ray.get_collision_point(),
					)
					return
				node = node.get_parent()
		if interactable is CupStack:
			# Deposit to existing stack
			_rapid_fire_cup_target = interactable as CupStack
			_player.last_interact_hit = _player.ray.get_collider()
			interactable.interact(_player)
			_player.last_interact_hit = null
			return
		if _player.ray.is_colliding():
			var collider := _player.ray.get_collider()
			# Ground/palette takes priority — the ghost shows the unopened
			# box there, so the click must place the box, not unpack a
			# single-cup stack onto the floor.
			if _player.placement._is_box_floor_hit(collider):
				if _player.placement.is_box_placeable_surface(collider):
					_player.placement._place_held_supply_box_on(
						_player.ray.get_collision_point()
						+ Vector3(0, SupplyBox.DEFAULT_BOTTOM_OFFSET, 0),
						Vector3(0, _player.placement._ghost_yaw_offset, 0),
					)
				return
			if _player.placement.is_stand_or_workstation_surface(collider):
				_player.placement._place_cup_stack_from_box()
				return
			if _player.placement.is_box_placeable_surface(collider):
				_player.placement._place_held_supply_box_on(
					_player.ray.get_collision_point()
					+ Vector3(0, SupplyBox.DEFAULT_BOTTOM_OFFSET, 0),
				)
				return
		EventBus.interaction_hint_changed.emit("Cups can only be placed on a stand surface")
		return

	# Handle non-cup supply box placement (stack on boxes or place on ground)
	if (
		_player.inventory.held_item == HeldItem.SUPPLY_BOX
		and _player.inventory.held_item_data.get("source") == "delivery"
	) \
			and _player.inventory.held_item_data.get("ingredient_type") != "cups":
		var is_equipment: bool = _player.inventory.held_item_data.get("is_equipment", false)
		if _player.ray.is_colliding():
			var node: Node = _player.ray.get_collider()
			while node != null:
				if node is SupplyBox:
					_player.placement._place_held_supply_box_on_stack(node as SupplyBox)
					return
				if node is DeliveryGrid:
					_player.placement._place_held_supply_box_on_grid(
						node as DeliveryGrid,
						_player.ray.get_collision_point(),
					)
					return
				node = node.get_parent()
			# Check if looking at a matching ingredient bin or water dispenser
			if not is_equipment:
				if interactable != null and interactable.has_method("request_action"):
					_player.last_interact_hit = _player.ray.get_collider()
					interactable.interact(_player)
					_player.last_interact_hit = null
					return
				if interactable is IngredientBin:
					var bin := interactable as IngredientBin
					if bin.ingredient_type == _player.inventory.held_item_data.get(
						"ingredient_type",
						"",
					):
						_player.last_interact_hit = _player.ray.get_collider()
						bin.interact(_player)
						_player.last_interact_hit = null
						return
				if interactable is FruitBin:
					var fbin := interactable as FruitBin
					var itype: String = _player.inventory.held_item_data.get("ingredient_type", "")
					if fbin.fruit_grids.has(itype):
						_player.last_interact_hit = _player.ray.get_collider()
						fbin.interact(_player)
						_player.last_interact_hit = null
						return
				if interactable is WaterDispenser:
					if _player.inventory.held_item_data.get("ingredient_type", "") == "water":
						_player.last_interact_hit = _player.ray.get_collider()
						interactable.interact(_player)
						_player.last_interact_hit = null
						return
			var collider := _player.ray.get_collider()
			var equipment_type: String = _player.inventory.held_item_data.get("equipment_type", "")
			var valid_equipment_surface := (
				equipment_type == "workstation"
				and _player.placement.is_table_floor_surface(collider)
				or equipment_type == "cup_tray"
				and _player.placement.is_stand_or_workstation_surface(collider)
				and not _player.placement.is_ground_surface(collider)
				or (
					equipment_type != "workstation" and equipment_type != "cup_tray"
					and _player.placement.is_workstation_surface(collider)
				)
			)
			if is_equipment and valid_equipment_surface:
				_player.placement._place_equipment_from_box()
				return
			if (
				is_equipment and _player.placement._is_box_floor_hit(collider)
				and _player.placement.is_box_placeable_surface(collider)
			):
				_player.placement._place_held_supply_box_on(
					_player.ray.get_collision_point()
					+ Vector3(0, SupplyBox.DEFAULT_BOTTOM_OFFSET, 0),
					Vector3(0, _player.placement._ghost_yaw_offset, 0),
				)
				return
			if (
				not is_equipment and _player.placement._is_box_floor_hit(collider)
				and _player.placement.is_box_placeable_surface(collider)
			):
				_player.placement._place_held_supply_box_on(
					_player.ray.get_collision_point()
					+ Vector3(0, SupplyBox.DEFAULT_BOTTOM_OFFSET, 0),
					Vector3(0, _player.placement._ghost_yaw_offset, 0),
				)
				return
		EventBus.interaction_hint_changed.emit("Can only place on a stand area")
		return

	# Handle fallback interactables (not caught by specific cases above)
	var fallback_interactable := get_looked_at_interactable()
	if fallback_interactable:
		_player.last_interact_hit = _player.ray.get_collider()
		fallback_interactable.interact(_player)
		_player.last_interact_hit = null
	elif (
		_player.inventory.held_item == HeldItem.SUPPLY_BOX
		and _player.inventory.held_item_data.get("source") == "delivery"
	):
		_player.placement._drop_held_box()


func secondary_interact() -> void:
	if _player.held_item_data.get("snap_pending", false) \
			or _player.held_item_data.get("pickup_pending", false) \
			or _player.held_item_data.get("serve_pending", false):
		return
	# Holding a pitcher: RMB always empties it, regardless of what's being
	# looked at.
	if (
		_player.inventory.held_item == HeldItem.CONTAINER
		and _player.inventory.held_item_data.get("container_type", "") == "pitcher"
	):
		_player.empty_held_pitcher()
		return

	var interactable := get_looked_at_interactable()
	if interactable:
		# If hands empty and looking at container, pick it up via Pickupable
		if _player.inventory.held_item == HeldItem.NONE:
			# Press with snapped pitcher: pick up the pitcher, not the press
			if interactable is Press and (interactable as Press).has_snapped_pitcher():
				(interactable as Press).interact_secondary(_player)
				return
			var pickupable := interactable.find_child("Pickupable", false, false) as Pickupable
			if pickupable != null and pickupable.can_pick_up(_player):
				pickupable.pick_up(_player)
				return
		# Otherwise let the interactable handle secondary interact
		interactable.interact_secondary(_player)
		return

	# Empty trash boxes can still be dropped on the ground.
	if _player.inventory.held_item == HeldItem.TRASH \
			and _player.inventory.held_item_data.get("trash_type", "") == "empty_box":
		_player.placement._drop_trash()


## Drop a held LMB without acting on it (no deposit tick, no throw).
func cancel_primary_hold() -> void:
	_primary_held = false
	_rapid_fire_cup_target = null
	if _throw_charging:
		_throw_charging = false
		_throw_charge = 0.0
		EventBus.throw_charge_changed.emit(0.0, false)


func update_rapid_fire(delta: float) -> void:
	# The LMB release can be swallowed (ESC menu / priceboard focus / a GUI
	# grabbing it while the cursor is free). Input still tracks the real
	# button, so a release we never saw must not leave rapid-fire depositing
	# or the throw charging forever.
	if (_primary_held or _throw_charging) and not Input.is_action_pressed("primary_interact"):
		cancel_primary_hold()
		return
	if _player.held_item_data.get("pickup_pending", false):
		return
	# Update throw charge if charging.
	if _throw_charging:
		_throw_charge = minf(_throw_charge + delta / THROW_CHARGE_RATE, THROW_MAX_CHARGE)
		EventBus.throw_charge_changed.emit(_throw_charge, true)
		return
	if not _primary_held:
		return
	if _player.inventory.held_item != HeldItem.SUPPLY_BOX:
		return
	if _player.inventory.held_item_data.get("is_trash", false):
		return
	if _player.inventory.held_item_data.get("source") != "delivery":
		return

	_rapid_fire_timer -= delta
	if _rapid_fire_timer > 0.0:
		return

	var interactable := get_looked_at_interactable()

	# Handle cup stack deposits
	var cup_stack := interactable as CupStack
	if cup_stack != null:
		_rapid_fire_cup_target = cup_stack
	elif _player.inventory.held_item_data.get("ingredient_type", "") == "cups" \
			and is_instance_valid(_rapid_fire_cup_target):
		# Raycast momentarily missed the (small) cup stack collider; keep
		# depositing into the last one we hit rather than stalling out.
		cup_stack = _rapid_fire_cup_target
	if cup_stack != null:
		if _player.inventory.held_item_data.get("ingredient_type", "") != "cups":
			return
		if cup_stack.current_count >= cup_stack.max_capacity:
			return
		var amount: float = _player.inventory.held_item_data.get("amount", 0.0)
		if amount <= 0.0:
			return
		_rapid_fire_timer = maxf(_rapid_fire_timer + _player.get_rapid_fire_interval(), 0.0)
		_player.last_interact_hit = _player.ray.get_collider()
		cup_stack.interact(_player)
		_player.last_interact_hit = null
		return

	# Handle water dispenser refill
	var dispenser := interactable as WaterDispenser
	if dispenser != null:
		if _player.inventory.held_item_data.get("ingredient_type", "") != "water":
			return
		if dispenser.water_fillings >= dispenser.max_fillings:
			return
		var amount: float = _player.inventory.held_item_data.get("amount", 0.0)
		if amount <= 0.0:
			return
		_rapid_fire_timer = maxf(_rapid_fire_timer + _player.get_rapid_fire_interval(), 0.0)
		_player.last_interact_hit = _player.ray.get_collider()
		dispenser.interact(_player)
		_player.last_interact_hit = null
		return

	# Handle ingredient bin deposits
	var bin := interactable as IngredientBin
	if bin != null:
		if bin.ingredient_type == _player.inventory.held_item_data.get("ingredient_type", ""):
			if bin.current_amount < bin.max_capacity:
				var amount: float = _player.inventory.held_item_data.get("amount", 0.0)
				if amount > 0.0:
					_rapid_fire_timer = maxf(
						_rapid_fire_timer + _player.get_rapid_fire_interval(),
						0.0,
					)
					_player.last_interact_hit = _player.ray.get_collider()
					bin.interact(_player)
					_player.last_interact_hit = null
		return
	var fbin := interactable as FruitBin
	if fbin != null:
		var itype: String = _player.inventory.held_item_data.get("ingredient_type", "")
		if fbin.fruit_grids.has(itype):
			var amt: float = _player.inventory.held_item_data.get("amount", 0.0)
			if amt > 0.0 and fbin.fruit_amounts.get(itype, 0.0) < fbin.get_capacity(itype):
				_rapid_fire_timer = maxf(_rapid_fire_timer + _player.get_rapid_fire_interval(), 0.0)
				_player.last_interact_hit = _player.ray.get_collider()
				fbin.interact(_player)
				_player.last_interact_hit = null
		return
	# Duck-typed appliance check (see primary_interact for why no class name).
	if interactable != null and interactable.has_method("request_action"):
		var itype: String = _player.inventory.held_item_data.get("ingredient_type", "")
		if itype in GameState.FRUIT_TYPES or itype in ["sugar", "ice"]:
			var amt: float = _player.inventory.held_item_data.get("amount", 0.0)
			if amt > 0.0:
				_rapid_fire_timer = maxf(_rapid_fire_timer + _player.get_rapid_fire_interval(), 0.0)
				_player.last_interact_hit = _player.ray.get_collider()
				interactable.interact(_player)
				_player.last_interact_hit = null
		return


func get_looked_at_interactable() -> Interactable:
	if not _player.ray.is_colliding():
		return null
	var node: Node = _player.ray.get_collider()
	if node == null:
		return null
	# Walk up the parent chain to find the first Interactable.
	var chain := node
	var result: Interactable = null
	while chain != null:
		if chain is Interactable:
			result = chain as Interactable
			break
		chain = chain.get_parent()
	# If the ray hit a Workstation (table), the ray might have passed
	# through a container sitting on top (e.g. a fruit bin) before
	# hitting the table surface. RayCast3D only returns the closest
	# collision, so if the table's collision is closer than the bin's
	# (e.g. the bin's collision shape is offset), we get the table
	# instead of the bin. Do a full ray intersection to find all
	# Interactables along the ray and prefer non-workstation ones.
	if result is Workstation:
		var alt := _find_closer_interactable_along_ray(result)
		if alt != null:
			result = alt
	# Filter by stand ownership: only allow interaction with objects
	# the player owns, UNLESS it's a SupplyBox (cross-stand pickup allowed).
	if result != null and not _can_interact(result):
		return null
	return result


## Check if the local player can interact with this object.
## SupplyBox is always allowed (cross-stand pickup). Other objects
## require can_player_use() to return true.
func _can_interact(interactable: Interactable) -> bool:
	if interactable.is_in_group("supply_box"):
		return true
	return interactable.can_player_use(_player)


## Do a manual ray intersection to find Interactables along the ray
## that are closer than (or at) the Workstation. Prefers non-Workstation
## Interactables (e.g. fruit bins on top of the table).
func _find_closer_interactable_along_ray(workstation: Workstation) -> Interactable:
	var from := _player.ray.global_position
	var to := _player.ray.to_global(_player.ray.target_position)
	var space := _player.get_world_3d().direct_space_state
	var excluded: Array[RID] = [_player.get_rid()]
	for _attempt in range(5):
		var query := PhysicsRayQueryParameters3D.create(from, to, _player.ray.collision_mask)
		query.exclude = excluded
		var hit := space.intersect_ray(query)
		if hit.is_empty():
			break
		var collider := hit.get("collider") as CollisionObject3D
		if collider == null:
			break
		excluded.append(collider.get_rid())
		var node: Node = collider
		while node != null:
			if node is Interactable:
				var candidate := node as Interactable
				if candidate != workstation and _can_interact(candidate):
					return candidate
				break
			node = node.get_parent()
	return null


## Public wrapper for placement code that needs the currently looked-at press.
func find_looked_at_press() -> Press:
	return _find_looked_at_press()


## Public wrapper for placement code that needs the currently looked-at dispenser.
func find_looked_at_dispenser() -> WaterDispenser:
	return _find_looked_at_dispenser()


## Public wrapper for placement code that needs the currently looked-at
## Squeeze-It. Duck-typed via can_attach_pitcher to avoid the
## Lemonader→Pitcher→Player script dependency cycle.
func find_looked_at_lemonader() -> Node:
	var interactable := get_looked_at_interactable()
	if interactable != null and interactable.has_method("can_attach_pitcher"):
		return interactable
	if _player.ray.is_colliding():
		var node := _player.ray.get_collider()
		for i in range(6):
			if node == null:
				break
			if node.has_method("can_attach_pitcher"):
				return node
			node = node.get_parent()
	return null


## The rapid-fire cup target is read/written by both interaction and placement.
func get_rapid_fire_cup_target() -> CupStack:
	return _rapid_fire_cup_target


func set_rapid_fire_cup_target(target: CupStack) -> void:
	_rapid_fire_cup_target = target


func _find_looked_at_press() -> Press:
	if _frame_lookups_done:
		return _frame_press
	_frame_lookups_done = true
	_frame_press = null
	_frame_dispenser = null
	# Standard interactable lookup
	var interactable := get_looked_at_interactable()
	if interactable is Press:
		_frame_press = interactable as Press
		return _frame_press
	if interactable is WaterDispenser:
		_frame_dispenser = interactable as WaterDispenser
	# Fallback: walk up from direct collider (deeper search)
	if _player.ray.is_colliding():
		var node := _player.ray.get_collider()
		for i in range(6):
			if node == null:
				break
			if node is Press and _frame_press == null:
				_frame_press = node as Press
			if node is WaterDispenser and _frame_dispenser == null:
				_frame_dispenser = node as WaterDispenser
			if _frame_press != null and _frame_dispenser != null:
				break
			node = node.get_parent()
	return _frame_press


func _find_looked_at_dispenser() -> WaterDispenser:
	if _frame_lookups_done:
		return _frame_dispenser
	_frame_lookups_done = true
	_frame_press = null
	_frame_dispenser = null
	var interactable := get_looked_at_interactable()
	if interactable is Press:
		_frame_press = interactable as Press
	if interactable is WaterDispenser:
		_frame_dispenser = interactable as WaterDispenser
	if _player.ray.is_colliding():
		var node := _player.ray.get_collider()
		for i in range(6):
			if node == null:
				break
			if node is Press and _frame_press == null:
				_frame_press = node as Press
			if node is WaterDispenser and _frame_dispenser == null:
				_frame_dispenser = node as WaterDispenser
			if _frame_press != null and _frame_dispenser != null:
				break
			node = node.get_parent()
	return _frame_dispenser

# ─── Throw Trash ───


## Throw the currently held trash item with force based on charge.
## Uses a networked ThrownTrash scene (RigidBody3D) for position physics.
## The host runs physics and syncs transform to clients. Any player can
## pick it up mid-air. When it lands, the real TrashItem is spawned via
## WorldSync so all peers see it.
func _do_throw(charge: float) -> void:
	if _player.inventory.held_item != HeldItem.TRASH:
		return
	# Throw force based on charge.
	var force := lerpf(THROW_MIN_FORCE, THROW_MAX_FORCE, charge)
	# Direction: where the player is aiming (includes pitch).
	var aim_dir := -_player.head.global_transform.basis.z.normalized()
	# Start position: at the player's head.
	var start_pos := _player.head.global_position + (-_player.head.global_transform.basis.z * 0.5)
	var trash_type: String = _player.held_item_data.get("trash_type", "empty_box")
	var trash_value: float = _player.held_item_data.get("trash_value", 0.0)
	var stand_name: String = _player.held_item_data.get("stand_name", "")
	if (
		stand_name == "" and _player.assigned_stand != null
		and is_instance_valid(_player.assigned_stand)
	):
		stand_name = _player.assigned_stand.name
	# Spawn the networked thrown trash body via WorldSync.
	var state: Dictionary = {
		"trash_type": trash_type,
		"trash_value": trash_value,
		"stand_name": stand_name,
		"source_peer_id": _player.get_multiplayer_authority(),
		"_initial_velocity": aim_dir * force,
	}
	# No prediction: ThrownTrash is a host-simulated RigidBody3D — a local
	# kinematic stand-in couldn't follow the real arc anyway.
	var body := WorldSync.request_spawn(
		"res://scenes/objects/thrown_trash.tscn",
		start_pos,
		Vector3.ZERO,
		state,
		false,
	) as ThrownTrash
	if body:
		body.set_source(_player)
	AudioManager.play_sfx("box_drop", start_pos)
	_player.placement._destroy_ghost()
	_player.inventory.clear_held()


## Toggle highlight on a thrown trash body (outline on all MeshInstance3D children).
func _set_trash_body_highlight(body: RigidBody3D, on: bool) -> void:
	for child in body.get_children():
		if child is Node3D and not child is CollisionShape3D:
			_apply_outline_recursive(child, on)


func _apply_outline_recursive(node: Node, on: bool) -> void:
	if node is MeshInstance3D and node.name != "_Outline":
		var mi := node as MeshInstance3D
		var existing := mi.get_node_or_null("_Outline") as MeshInstance3D
		if on and existing == null and mi.mesh != null:
			var ol := MeshInstance3D.new()
			ol.name = "_Outline"
			ol.mesh = mi.mesh
			ol.layers = 2
			ol.material_override = StandardMaterial3D.new()
			ol.material_override.albedo_color = Color.WHITE
			ol.material_override.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
			ol.material_override.transparency = BaseMaterial3D.TRANSPARENCY_DISABLED
			ol.add_to_group("outline_fill")
			ol.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			mi.add_child(ol)
			ol.transform = Transform3D.IDENTITY
			ol.reset_physics_interpolation()
		elif not on and existing != null:
			existing.queue_free()
	for child in node.get_children():
		if child.name == "_Outline":
			continue
		_apply_outline_recursive(child, on)


## Walks up the hit node's ancestors looking for the DLC duck (group
## "duck") — same pattern as placement.find_customer_in_ancestors, but
## group-based so this script doesn't depend on the duck's class name.
func _find_duck_in_ancestors(node: Node) -> Node:
	var current := node
	while current != null:
		if current.is_in_group("duck"):
			return current
		current = current.get_parent()
	return null
