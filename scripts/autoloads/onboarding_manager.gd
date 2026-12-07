extends Node
## Host-authoritative, stand-scoped onboarding and permanent recipe discovery.

signal stand_progress_changed(stand: StandUnit, progress: Dictionary)
signal discovery_announced(stand: StandUnit, title: String, detail: String)

const VERSION := 2
const TRACK_DEMO := "DEMO"
## Max recorded events per stand — replayed against newly-arrived tasks so
## purchases/placements done early still count (see _retro_satisfy_current_task).
const EVENT_HISTORY_CAP := 256
const FRUIT_COMPLAINTS := ["too_strong", "not_enough_fruit", "too_sweet", "not_sweet_enough"]
const ICE_COMPLAINTS := ["too_cold", "not_cold_enough"]
const LEMON_MASTERY_TEXT := "Delight 5 customers in a row"
const CLIENT_REPORTED_EVENTS := [
	"claim_upgrade",
	"collection_viewed",
	"debug_fill_branch",
	"debug_action",
	"equipment_placed",
	"intro_dismissed",
	"stand_opened",
	"supply_deposited",
	"pitcher_placed",
	"fruit_loaded",
	"fruit_pressed",
	"pitcher_ingredient",
	"pitcher_water_filled",
	"pitcher_prepared",
	"cup_filled",
	"cup_placed_stand",
]
const TASKS: Array[Dictionary] = [
	# Placeholder slot for the intro beat — auto-advances until a real intro
	# UI exists; it should emit "intro_dismissed" and the satisfied rule for
	# this id in _advance_satisfied_tasks gets removed.
	{
		"id": "intro",
		"text": "{Welcome to the neighborhood}!",
		"event": "intro_dismissed",
		"parts": { "Welcome to the neighborhood": "intro" },
	},
	{
		"id": "workstation",
		"text": (
			"Every stand needs a work table. Order {a table} from your "
			+ "computer, then {place it down outside}."
		),
		"event": "multi",
		"parts": {
			"a table": { "event": "equipment_ordered", "type": "workstation" },
			"place it down outside": {
				"event": "equipment_placed",
				"type": "workstation",
			},
		},
		"retroactive": true,
	},
	{
		"id": "equipment",
		"text": (
			"Order {a fruit crate}, {a sugar bowl}, and {an ice bucket}, "
			+ "then place all three on the table."
		),
		"event": "multi",
		"parts": {
			"a fruit crate": { "event": "equipment_ordered", "type": "fruit_bin" },
			"a sugar bowl": { "event": "equipment_ordered", "type": "sugar_bin" },
			"an ice bucket": { "event": "equipment_ordered", "type": "ice_bin" },
			"crate": {
				"event": "equipment_placed",
				"type": "fruit_bin",
				"on_workstation": true,
			},
			"bowl": {
				"event": "equipment_placed",
				"type": "sugar_bin",
				"on_workstation": true,
			},
			"bucket": {
				"event": "equipment_placed",
				"type": "ice_bin",
				"on_workstation": true,
			},
		},
		"retroactive": true,
	},
	{
		"id": "ingredients",
		"text": (
			"Time for ingredients. Order {a box of lemons}, {a box of sugar}, "
			+ "and {a box of ice}, then fill your containers with {10 lemons}, "
			+ "{10 sugar}, and {10 ice}."
		),
		"event": "multi",
		"parts": {
			"a box of lemons": { "event": "supply_ordered", "type": "lemon" },
			"a box of sugar": { "event": "supply_ordered", "type": "sugar" },
			"a box of ice": { "event": "supply_ordered", "type": "ice" },
			"10 lemons": { "event": "supply_deposited", "type": "lemon", "amount": 10.0 },
			"10 sugar": { "event": "supply_deposited", "type": "sugar", "amount": 10.0 },
			"10 ice": { "event": "supply_deposited", "type": "ice", "amount": 10.0 },
		},
		"retroactive": true,
	},
	{
		"id": "claim_upgrade",
		"text": (
			"That work earned you experience. {claim your first upgrade} "
			+ "on the Upgrades page of your computer."
		),
		"event": "multi",
		"parts": {
			"claim your first upgrade": { "event": "claim_upgrade" },
		},
		"retroactive": true,
	},
	{
		"id": "buy_maker",
		"text": (
			"You have the goods but no way to juice them. Order {a press} "
			+ "and {a pitcher}, then put {the press} and {the pitcher} on the table."
		),
		"event": "multi",
		"parts": {
			"a press": { "event": "equipment_ordered", "type": "press" },
			"a pitcher": { "event": "equipment_ordered", "type": "pitcher" },
			"the press": {
				"event": "equipment_placed",
				"type": "press",
				"on_workstation": true,
			},
			"the pitcher": {
				"event": "equipment_placed",
				"type": "pitcher",
				"on_workstation": true,
			},
		},
		"retroactive": true,
	},
	{
		"id": "press",
		"text": (
			"Let's make lemonade. Put {the pitcher under the press}, load in "
			+ "{at least one lemon}, and {squeeze it dry}."
		),
		"event": "multi",
		"parts": {
			"the pitcher under the press": { "event": "pitcher_placed", "type": "press" },
			"at least one lemon": { "event": "fruit_loaded", "type": "lemon" },
			"squeeze it dry": { "event": "fruit_pressed", "type": "lemon" },
		},
		"retroactive": true,
	},
	{
		"id": "sugar",
		"text": (
			"Take the pitcher out and set {it back on the table}. Add "
			+ "{a sugar cube}. Every fruit needs a different amount of sugar. "
			+ "Customers will tell you if it needs more or less."
		),
		"event": "multi",
		"parts": {
			"it back on the table": {
				"event": "equipment_placed",
				"type": "pitcher",
				"on_workstation": true,
			},
			"a sugar cube": { "event": "pitcher_ingredient", "type": "sugar" },
		},
		"retroactive": true,
	},
	{
		"id": "record_recipe",
		"text": (
			"Your recipe board tracks what goes in each batch. Record the "
			+ "{lemons} and {sugar} you used."
		),
		"event": "recipe_changed",
		"parts": { "lemons": "fruit_count", "sugar": "sugar" },
	},
	{
		"id": "ice",
		"text": (
			"Add {at least one ice cube}. About 1 cube for every full "
			+ "10C or 18F outside keeps it right."
		),
		"event": "multi",
		"parts": {
			"at least one ice cube": { "event": "pitcher_ingredient", "type": "ice" },
		},
		"retroactive": true,
	},
	{
		"id": "water",
		"text": (
			"Top it off at the water dispenser. A full pitcher pours "
			+ "{10 cups}."
		),
		"event": "multi",
		"parts": {
			"10 cups": { "event": "pitcher_water_filled" },
		},
		"retroactive": true,
	},
	{
		"id": "cups",
		"text": (
			"{Order a pack of cups}, then {place at least one empty cup on "
			+ "your stand}. Bring {the pitcher to the stand} too."
		),
		"event": "multi",
		"parts": {
			"Order a pack of cups": { "event": "supply_ordered", "type": "cups" },
			"place at least one empty cup on your stand": {
				"event": "equipment_placed", "type": "cup_stack",
			},
			"the pitcher to the stand": {
				"event": "equipment_placed",
				"type": "pitcher",
				"finished_pitcher": true,
			},
		},
		"retroactive": true,
	},
	{
		"id": "fill_cup",
		"text": "Grab an empty cup, {fill it from the pitcher} and {place it on the stand}.",
		"event": "multi",
		"parts": {
			"fill it from the pitcher": { "event": "cup_filled", "type": "cup" },
			"place it on the stand": { "event": "cup_placed_stand", "type": "filled_cup" },
		},
		"retroactive": true,
	},
	{
		"id": "set_price",
		"text": (
			"On the price board next to your stand, {set the lemonade price "
			+ "to $1.00}: click it, type 1, then press Enter."
		),
		"event": "price_changed",
		"parts": { "set the lemonade price to $1.00": "lemon" },
		"value": 1.0,
	},
	{
		"id": "open_sign",
		"text": (
			"Almost ready! {Flip the sign to OPEN}. Customers only stop "
			+ "when the stand says it's open."
		),
		"event": "multi",
		"parts": {
			"Flip the sign to OPEN": { "event": "stand_opened", "type": "open" },
		},
	},
	{
		"id": "first_serve",
		"text": (
			"Wait for a customer to arrive, then {ask a customer} what "
			+ "they'd like and {serve their order}."
		),
		"event": "multi",
		"parts": {
			"ask a customer": { "event": "customer_asked", "type": "asked" },
			"serve their order": { "event": "customer_served" },
		},
	},
	{
		"id": "payment",
		"text": (
			"A bill! {Click the customer to collect the payment}. Take what "
			+ "they hand you - and give back change if they overpaid."
		),
		"event": "multi",
		"parts": {
			"Click the customer to collect the payment": { "event": "payment_collected" },
		},
	},
	{
		"id": "meet_neighbors",
		"text": (
			"That's your first customer served! {Check the Customers page} on "
			+ "your computer. Every customer has their own favorites, and "
			+ "perfect serves turn them into loyal tippers."
		),
		"event": "multi",
		"parts": {
			"Check the Customers page": {
				"event": "collection_viewed",
				"type": "collection",
			},
		},
	},
	{
		"id": "serve_again",
		"text": "{Serve another lemon cup} and {collect the payment}.",
		"event": "multi",
		"parts": {
			"Serve another lemon cup": { "event": "customer_served" },
			"collect the payment": { "event": "payment_collected" },
		},
	},
	{
		"id": "mastery",
		"text": (
			"{"
			+ LEMON_MASTERY_TEXT
			+ "} to find the perfect lemon recipe."
		),
		"event": "recipe_discovered",
		"parts": { LEMON_MASTERY_TEXT: "lemon" },
	},
	{
		"id": "set_perfect_recipe",
		"text": "{Set your perfected lemon recipe on the recipe board}.",
		"event": "perfect_recipe_set",
		"parts": { "Set your perfected lemon recipe on the recipe board": "lemon" },
	},
	{
		"id": "keep_running",
		"text": (
			"The stand is yours. Serve happy customers, earn money, and "
			+ "grow your popularity to bring even more neighbors by!"
		),
		"event": "demo_completed",
		"parts": { "Keep the stand running": "ongoing" },
	},
]


## One-time mid-game lessons — announced via discovery_announced the
## first time each condition holds, then persisted in
## progress["lessons_done"] so they never repeat. Two condition shapes:
##   {branch, tier} — fires when that exact tier becomes claimable on the
##     Upgrades page (checked on every reported event); claiming the tier
##     before the lesson fires just marks it done silently.
##   {event[, type_in]} — fires when the named report arrives (optionally
##     restricted to data.type values).
const LESSONS: Array[Dictionary] = [
	{
		"id": "lesson_fruit_1",
		"branch": "fruit", "tier": 0,
		"done_event": "claim_upgrade", "done_branch": "fruit",
		"title": "New Fruit Ready",
		"text": "Your Fruit bar is full. Claim Raspberry on the Upgrades page!",
	},
	{
		"id": "lesson_machine_1",
		"branch": "technology", "tier": 0,
		"done_event": "claim_upgrade", "done_branch": "technology",
		"title": "Squeeze-It Available",
		"text": (
			"Your Technology bar is full. The Squeeze-It is unlocked "
			+ "in the shop. Stock its hoppers and it mixes your board recipe."
		),
	},
]
var _pending_saved: Dictionary = { }


func _ready() -> void:
	EventBus.day_phase_changed.connect(_on_day_phase_changed)
	EventBus.day_time_over.connect(_on_day_time_over)
	EventBus.equipment_order_placed.connect(
		func(t: String, sn: String):
			report(find_stand(sn), "equipment_ordered", { "type": t }),
	)
	EventBus.supply_order_placed.connect(
		func(t: String, _q: float, _c: float, sn: String):
			report(find_stand(sn), "supply_ordered", { "type": t }),
	)
	EventBus.trash_disposed.connect(
		func(t: String, _refund: float, sn: String):
			report(find_stand(sn), "trash_disposed", { "type": t }),
	)
	EventBus.container_placed.connect(
		func(t: String, n: Node):
			var data := { "type": t }
			if n is Pitcher:
				data["pitcher_state"] = int((n as Pitcher).state)
				data["snapshot"] = (n as Pitcher).get_recipe_snapshot()
			var stand := stand_for_node(n)
			if stand == null:
				stand = WorldSync.get_local_stand() as StandUnit
			report(stand, "equipment_placed", data)
			if t == "filled_cup":
				report(stand, "cup_placed_stand", { "type": "filled_cup" }),
	)
	get_tree().node_added.connect(_on_node_added)
	call_deferred("_initialize_stands")


func find_stand(stand_name: String) -> StandUnit:
	for node in get_tree().get_nodes_in_group("stand"):
		var stand := node as StandUnit
		if (
			stand.name == stand_name
			or (stand.is_legacy_primary and GameState.stand_name == stand_name)
		):
			return stand
	return null


func stand_for_node(node: Node) -> StandUnit:
	if node == null:
		return null
	var owner_name: String = node.get("stand_owner") if "stand_owner" in node else ""
	if owner_name != "":
		return find_stand(owner_name)
	var current := node
	while current != null:
		if current is StandUnit:
			return current
		current = current.get_parent()
	return null


## True when a placed container of the given type belongs to this stand.
## Used by the satisfied checks so pre-existing equipment auto-passes
## purchase steps instead of forcing a rebuy.
func _stand_has_container(stand: StandUnit, ctype: String) -> bool:
	for node in get_tree().get_nodes_in_group("container"):
		if (
			not is_instance_valid(node)
			or node.is_queued_for_deletion()
			or node.is_in_group("ghost")
		):
			continue
		var owner_name: String = node.get("stand_owner") if "stand_owner" in node else ""
		if owner_name != stand.name:
			continue
		if SaveManager.get_container_type(node) == ctype:
			return true
	return false


func _stand_press_has_pitcher(stand: StandUnit) -> bool:
	for node in get_tree().get_nodes_in_group("container"):
		if (
			not is_instance_valid(node)
			or node.is_queued_for_deletion()
			or node.is_in_group("ghost")
			or not (node is Press)
		):
			continue
		var owner_name: String = node.get("stand_owner") if "stand_owner" in node else ""
		if owner_name != stand.name:
			continue
		if (node as Press).has_snapped_pitcher():
			return true
	return false


## True when this stand's bins already hold the tutorial stock: at least
## 10 lemons in the crate and 10 each of sugar and ice in their bowls.
func _stand_ingredients_stocked(stand: StandUnit) -> bool:
	var lemons := false
	var sugar := false
	var ice := false
	for node in get_tree().get_nodes_in_group("container"):
		if (
			not is_instance_valid(node)
			or node.is_queued_for_deletion()
			or node.is_in_group("ghost")
		):
			continue
		var owner_name: String = node.get("stand_owner") if "stand_owner" in node else ""
		if owner_name != stand.name:
			continue
		if node is FruitBin and float(node.fruit_amounts.get("lemon", 0.0)) >= 10.0:
			lemons = true
		elif node is IngredientBin:
			if node.ingredient_type == "sugar" and node.current_amount >= 10.0:
				sugar = true
			elif node.ingredient_type == "ice" and node.current_amount >= 10.0:
				ice = true
	return lemons and sugar and ice


func _initialize_stands() -> void:
	for node in get_tree().get_nodes_in_group("stand"):
		initialize_stand(node as StandUnit)


func _on_node_added(node: Node) -> void:
	if node is StandUnit:
		call_deferred("initialize_stand", node)


func default_progress() -> Dictionary:
	return {
		"version": VERSION,
		"track_id": TRACK_DEMO,
		"current_task_id": TASKS[0].id,
		"completed_task_ids": [],
		"completed_parts": { },
		"event_history": [],
		"suspended_task_state": { },
		"active_recipe_candidates": { },
		"active_ice_candidate": { },
		"discovered_recipes": { },
		"discovered_ice_ratio": null,
		"selected_demo_fruit": "",
		"ice_degrees_per_scoop": 4.0,
		"latest_pitchers": { },
		"lessons_done": { },
		"pending_lessons": [],
		"completed": false,
		"started": true,
		"skipped": false,
		"day_end_active": false,
		"first_cup_filled": false,
		"grace_conversions": 0,
		"revision": 0,
	}


func initialize_stand(stand: StandUnit) -> void:
	if stand == null:
		return
	var key := stand.name
	if _pending_saved.has(key) and WorldSync.is_host():
		stand.onboarding_progress = _normalize(_pending_saved[key])
		_pending_saved.erase(key)
	elif stand.onboarding_progress.is_empty():
		if not WorldSync.is_host():
			return
		stand.onboarding_progress = default_progress()
	stand.ice_degrees_per_scoop = float(
		stand.onboarding_progress.get("ice_degrees_per_scoop", stand.ice_degrees_per_scoop)
	)
	if stand.is_legacy_primary:
		GameState.ice_degrees_per_scoop = stand.ice_degrees_per_scoop
	_advance_satisfied_tasks(stand)
	_retro_satisfy_current_task(stand)
	stand_progress_changed.emit(stand, stand.onboarding_progress.duplicate(true))


func report(stand: StandUnit, event_name: String, data: Dictionary = { }) -> void:
	if stand == null or data.get("debug", false):
		return
	if not WorldSync.is_host():
		_request_report.rpc_id(1, stand.name, event_name, data)
		return
	_apply_report(stand, event_name, data)


@rpc("any_peer", "reliable")
func _request_report(stand_name: String, event_name: String, data: Dictionary) -> void:
	if not WorldSync.is_host():
		return
	if not event_name in CLIENT_REPORTED_EVENTS:
		return
	var stand := find_stand(stand_name)
	var sender := multiplayer.get_remote_sender_id()
	var players := get_tree().current_scene.get_node_or_null("Players")
	var player: Player = (
		players.get_node_or_null(str(sender)) as Player if players != null else null
	)
	if stand == null or player == null or player.assigned_stand != stand:
		return
	_apply_report(stand, event_name, data)


func _apply_report(stand: StandUnit, event_name: String, data: Dictionary) -> void:
	var _t0 := Time.get_ticks_usec()
	GameLog.mark("report:" + event_name)
	if stand.onboarding_progress.is_empty() or _pending_saved.has(stand.name):
		initialize_stand(stand)
	# Record every gameplay event so work done before its task arrives can
	# still count (see _retro_satisfy_current_task). customer_feedback is
	# excluded — it's mastery input, not task input, and carries a bulky
	# recipe snapshot.
	if event_name != "customer_feedback":
		_record_event(stand, event_name, data)
	if event_name == "fruit_pressed":
		stand.record_fruit_pressed(str(data.get("type", "")))
	if event_name == "pitcher_made" and str(data.get("machine", "")) != "":
		stand.record_machine_pitcher(str(data["machine"]))
		# Machines squeeze fruit too — count the batch's fruit toward the
		# "squeezed every fruit" set alongside manual presses.
		var batch_fruit := str((data.get("snapshot", { }) as Dictionary).get("fruit_type", ""))
		if batch_fruit != "":
			stand.record_fruit_pressed(batch_fruit)
	if event_name == "perfect_recipe_set":
		stand.record_perfect_recipe_set(data.get("fruit_type", ""))
	if (
		event_name in ["pitcher_prepared", "cup_filled"]
		or (event_name == "equipment_placed" and data.get("type", "") == "pitcher")
	):
		var snap: Dictionary = data.get("snapshot", { }).duplicate(true)
		var fruit: String = snap.get("fruit_type", "")
		if fruit != "":
			# cup_filled snapshots are taken before pour_portion() reduces the
			# remaining amounts, so the FIRST cup has the original recipe values.
			# Subsequent cups have proportionally-reduced values that don't
			# represent "the recipe used" — don't let them overwrite the
			# authoritative snapshot from pitcher_prepared/equipment_placed
			# or the first cup.
			var is_first_cup: bool = (
				event_name == "cup_filled" and int(data.get("cups_poured", 1)) <= 1
			)
			# equipment_placed snapshots reflect the pitcher's CURRENT state
			# when picked up. If cups have been poured (cups_poured > 0),
			# the values are already reduced and would overwrite the original
			# recipe — skip storing in that case.
			var is_fresh_pitcher_placement: bool = (
				event_name == "equipment_placed" and int(snap.get("cups_poured", 0)) == 0
			)
			var should_store: bool = (
				event_name == "pitcher_prepared" or is_first_cup or is_fresh_pitcher_placement
			)
			if should_store:
				stand.onboarding_progress.latest_pitchers[fruit] = snap
			if (
				event_name == "pitcher_prepared"
				and fruit == (stand.onboarding_progress.selected_demo_fruit)
			):
				var d := { "fruit_type": fruit }
				_record_event(stand, "second_fruit_prepared", d)
				_match_task(stand, "second_fruit_prepared", d)
	if (
		event_name == "supply_ordered"
		and data.get("type", "") == stand.onboarding_progress.selected_demo_fruit
	):
		var d2 := { "fruit_type": data.type }
		_record_event(stand, "second_fruit_ordered", d2)
		_match_task(stand, "second_fruit_ordered", d2)
	if event_name == "customer_feedback":
		_evaluate_mastery(stand, data)
	# Dev-panel actions arrive here already host-validated against the
	# sender's assigned stand (_request_report) — apply on that stand only.
	if event_name == "debug_action" and (OS.is_debug_build() or GameState.DEV_TOOLS):
		stand.apply_debug_action(str(data.get("action", "")), data.get("params", { }))
	UpgradeManager.record_event(stand, event_name, data)
	var previous_task: String = stand.onboarding_progress.current_task_id
	_match_task(stand, event_name, data)
	# The live event was already matched. Replay history only upon entering
	# a new task, rather than re-counting the same deposits after every click.
	if stand.onboarding_progress.current_task_id != previous_task:
		_retro_satisfy_current_task(stand)
	_evaluate_lessons(stand, event_name, data)
	_check_pending_lessons(stand, event_name, data)
	GameLog.time_log("_apply_report:" + event_name, _t0)


func _match_task(stand: StandUnit, event_name: String, data: Dictionary) -> void:
	var p := stand.onboarding_progress
	if p.completed or p.skipped or p.day_end_active:
		return
	var idx := _task_index(p.current_task_id)
	if idx < 0:
		idx = mini(p.completed_task_ids.size(), TASKS.size() - 1)
		p.current_task_id = TASKS[idx].id
	var task := TASKS[idx]
	var completed_parts: Dictionary = p.completed_parts
	var changed := false
	for part in task.parts:
		if completed_parts.get(part, false):
			continue
		if _part_matches(task, part, event_name, data, p):
			# Parts can demand N matching events (count — e.g. place 3
			# filled cups) or a summed amount (e.g. deposit 10 lemons
			# across several boxes). Progress accumulates in
			# p.part_counts / p.part_amounts until the goal is met.
			var spec = task.parts[part]
			var required: int = int(task.get("required_count", 1))
			var required_amount := 0.0
			if spec is Dictionary:
				required = int(spec.get("count", required))
				required_amount = float(spec.get("amount", 0.0))
			if required_amount > 0.0:
				var amounts: Dictionary = p.get("part_amounts", { })
				var total := float(amounts.get(part, 0.0)) \
						+ float(data.get("amount", 1.0))
				amounts[part] = total
				p["part_amounts"] = amounts
				if total < required_amount:
					changed = true
					continue
			elif required > 1:
				var counts: Dictionary = p.get("part_counts", { })
				var n := int(counts.get(part, 0)) + 1
				counts[part] = n
				p["part_counts"] = counts
				if n < required:
					changed = true
					continue
			completed_parts[part] = true
			changed = true
	if (
		task.id == "press"
		and not completed_parts.get("the pitcher under the press", false)
		and (
			completed_parts.get("at least one lemon", false)
			or completed_parts.get("squeeze it dry", false)
			or _stand_press_has_pitcher(stand)
		)
	):
		completed_parts["the pitcher under the press"] = true
		changed = true
	if not changed:
		# Nothing matched this report, but a state-based satisfied check
		# (existing equipment, set price) may still pass the task.
		var before: String = p.current_task_id
		_advance_satisfied_tasks(stand)
		if p.current_task_id != before or p.completed:
			_touch(stand)
		return
	p.completed_parts = completed_parts
	if completed_parts.size() >= task.parts.size():
		Analytics.tutorial_completed(stand, task.id)
		p.completed_task_ids.append(task.id)
		p.completed_parts = { }
		p["part_counts"] = { }
		p["part_amounts"] = { }
		if idx + 1 >= TASKS.size():
			p.completed = true
			p.current_task_id = ""
		else:
			p.current_task_id = TASKS[idx + 1].id
	_advance_satisfied_tasks(stand)
	_touch(stand)


func _record_event(stand: StandUnit, event_name: String, data: Dictionary) -> void:
	var p := stand.onboarding_progress
	var history: Array = p.get("event_history", [])
	history.append({ "event": event_name, "data": data.duplicate(true) })
	if history.size() > EVENT_HISTORY_CAP:
		history.pop_front()
	p["event_history"] = history


## After a task completes, actions the player already took may satisfy the
## NEXT task's parts (e.g. they ordered equipment before being asked).
## Replay recorded events through the same _part_matches rules so nothing
## done early has to be repeated.
func _retro_satisfy_current_task(stand: StandUnit) -> void:
	var p := stand.onboarding_progress
	var history: Array = p.get("event_history", [])
	var changed_any := false
	while not (p.completed or p.skipped or p.day_end_active):
		if history.is_empty():
			break
		var idx := _task_index(p.current_task_id)
		if idx < 0:
			break
		var task := TASKS[idx]
		# Only purchase/order tasks auto-complete from history. Tasks like
		# asking/serving a customer must be performed while active so the
		# tutorial moment is not skipped.
		if not task.get("retroactive", false):
			break
		var required: int = int(task.get("required_count", 1))
		var completed_parts: Dictionary = p.completed_parts
		var changed := false
		# Prefilter: most of the 256-event history can't match any part of
		# this task (a deposit task replays every serve/press/ping too).
		# Counting tasks re-scan this on every report — keep it cheap.
		var wanted := { }
		for part in task.parts:
			var pspec = task.parts[part]
			if pspec is Dictionary:
				wanted[str(pspec.get("event", task.event))] = true
			else:
				wanted[task.event] = true
		var relevant: Array = []
		for entry in history:
			var ename := str(entry.get("event", ""))
			if (
				wanted.has(ename)
				or (task.event == "second_fruit" and ename.begins_with("second_fruit_"))
			):
				relevant.append(entry)
		for part in task.parts:
			if completed_parts.get(part, false):
				continue
			var spec = task.parts[part]
			var part_required := required
			var needed_amount := 0.0
			if spec is Dictionary:
				part_required = int(spec.get("count", required))
				needed_amount = float(spec.get("amount", 0.0))
			var matches := 0
			var amount_sum := 0.0
			for entry in relevant:
				if _part_matches(
					task, part, entry.get("event", ""), entry.get("data", { }), p
				):
					matches += 1
					amount_sum += float(entry.get("data", { }).get("amount", 1.0))
			if matches <= 0:
				continue
			if needed_amount > 0.0:
				var amounts: Dictionary = p.get("part_amounts", { })
				var total := maxf(float(amounts.get(part, 0.0)), amount_sum)
				amounts[part] = total
				p["part_amounts"] = amounts
				if total < needed_amount:
					changed = true
					continue
			elif part_required > 1:
				var counts: Dictionary = p.get("part_counts", { })
				var n := mini(maxi(int(counts.get(part, 0)), matches), part_required)
				counts[part] = n
				p["part_counts"] = counts
				if n < part_required:
					changed = true
					continue
			completed_parts[part] = true
			changed = true
		if not changed:
			break
		changed_any = true
		p.completed_parts = completed_parts
		if completed_parts.size() < task.parts.size():
			break
		Analytics.tutorial_completed(stand, task.id, true)
		p.completed_task_ids.append(task.id)
		p.completed_parts = { }
		p["part_counts"] = { }
		p["part_amounts"] = { }
		if idx + 1 >= TASKS.size():
			p.completed = true
			p.current_task_id = ""
		else:
			p.current_task_id = TASKS[idx + 1].id
		_advance_satisfied_tasks(stand)
	if changed_any:
		_touch(stand)


func _advance_satisfied_tasks(stand: StandUnit) -> void:
	var p := stand.onboarding_progress
	while not p.completed:
		var id: String = p.current_task_id
		var satisfied := false
		match id:
			"intro":
				# Placeholder — auto-advance until a real intro UI emits
				# "intro_dismissed" (see the TASKS[0] comment).
				satisfied = true
			"workstation":
				# An existing table makes both parts moot — covers orders
				# that never reached the event stream (debug spawns,
				# legacy saves, a missed emit) instead of stalling here.
				satisfied = _stand_has_container(stand, "workstation")
			"equipment":
				satisfied = (
					_stand_has_container(stand, "fruit_bin")
					and _stand_has_container(stand, "sugar_bin")
					and _stand_has_container(stand, "ice_bin")
				)
			"buy_maker":
				satisfied = (
					_stand_has_container(stand, "press")
					and _stand_has_container(stand, "pitcher")
				)
			"press":
				if (
					not p.completed_parts.get("the pitcher under the press", false)
					and _stand_press_has_pitcher(stand)
				):
					p.completed_parts["the pitcher under the press"] = true
			"ingredients":
				satisfied = _stand_ingredients_stocked(stand)
			"set_price":
				# If the player already set the target price before the
				# task arrived, count it — don't make them toggle it off
				# and on again.
				satisfied = is_equal_approx(
					stand.get_price("lemon"),
					float(TASKS[_task_index(id)].get("value", 1.0)),
				)
			"record_recipe":
				# A recipe already written on the board counts.
				satisfied = not stand.get_recipe("lemon").is_empty()
			"open_sign":
				satisfied = stand.is_open
			"mastery":
				satisfied = p.discovered_recipes.has("lemon")
			"set_perfect_recipe":
				var found: Dictionary = p.discovered_recipes.get("lemon", { })
				satisfied = not found.is_empty() and stand.get_recipe("lemon") == found
				if satisfied:
					# The task auto-completed because the board was already
					# perfect, but the achievement still needs the record.
					stand.record_perfect_recipe_set("lemon")
		if not satisfied:
			return
		var idx := _task_index(id)
		if not p.completed_task_ids.has(id):
			Analytics.tutorial_completed(stand, id, true)
			p.completed_task_ids.append(id)
		p.completed_parts = { }
		p["part_counts"] = { }
		p["part_amounts"] = { }
		if idx + 1 >= TASKS.size():
			p.completed = true
			p.current_task_id = ""
		else:
			p.current_task_id = TASKS[idx + 1].id


func _part_matches(
	task: Dictionary,
	part: String,
	event_name: String,
	data: Dictionary,
	p: Dictionary,
) -> bool:
	var expected = task.parts[part]
	if expected is Dictionary:
		return _spec_part_matches(expected, event_name, data)
	if task.event == "second_fruit":
		return (
			data.get("fruit_type", "") == p.selected_demo_fruit
			and event_name == "second_fruit_" + expected
		)
	if event_name != task.event:
		return false
	if task.get("requires_workstation", false) and not data.get("on_workstation", false):
		return false
	if task.id == "set_price":
		return (
			data.get("fruit_type") == "lemon"
			and is_equal_approx(data.get("value", 0.0), float(task.get("value", 1.0)))
		)
	if task.id == "record_recipe":
		# The task is to "record" the recipe on the board — i.e. enter
		# values for both fields (changed from "?" to a number). We don't
		# require the values to match the stored pitcher snapshot because
		# that snapshot can be overwritten by reduced pours (pour_portion
		# halves values after each cup). The onboarding goal is to teach
		# the player how to use the recipe board, not to test their memory.
		var recipe_in: Dictionary = data.get("recipe", { })
		var val: float = float(recipe_in.get(expected, 0.0))
		return data.get("fruit_type") == "lemon" and val > 0.0
	return data.get("type", data.get("fruit_type", data.get("part", ""))) == expected


## Dictionary parts ("multi" tasks) name their own event plus optional
## filters: type, on_workstation, finished_pitcher. Numeric goals are
## handled by the caller (count = N matching events, amount = summed
## data.amount until >= amount).
func _spec_part_matches(
	spec: Dictionary,
	event_name: String,
	data: Dictionary,
) -> bool:
	if event_name != str(spec.get("event", "")):
		return false
	if spec.has("type"):
		var dtype: String = data.get("type", data.get("fruit_type", data.get("part", "")))
		if dtype != str(spec["type"]):
			return false
	if spec.get("on_workstation", false) and not data.get("on_workstation", false):
		return false
	if spec.get("finished_pitcher", false):
		var snapshot: Dictionary = data.get("snapshot", { })
		if (
			snapshot.get("fruit_count", 0.0) <= 0.0
			or snapshot.get("water", 0.0) <= 0.0
		):
			return false
	return true


## Triggered lessons (see LESSONS): one-time discovery announcements
## for mid-game unlocks — fruit tiers, shop machines, and mechanics the
## linear chain can't predict (ice melt, first machine placement).
## Gated on the chain having passed the upgrades-teaching step so the
## announcements always land after the player knows the page exists.
func _evaluate_lessons(stand: StandUnit, event_name: String, data: Dictionary) -> void:
	var p := stand.onboarding_progress
	if p.is_empty() or p.get("skipped", false):
		return
	if not p.get("completed", false):
		var idx := _task_index(str(p.get("current_task_id", "")))
		if idx < 0 or idx <= _task_index("claim_upgrade"):
			return
	var done: Dictionary = p.get("lessons_done", { })
	var changed := false
	for lesson in LESSONS:
		var lid := str(lesson.get("id", ""))
		if done.get(lid, false):
			continue
		if lesson.has("branch"):
			var prog := UpgradeManager.get_branch_progress(
				str(lesson["branch"]), stand
			)
			var level := int(prog.get("level", 0))
			if level > int(lesson.get("tier", 0)):
				# Claimed before the lesson could fire — nothing to teach.
				done[lid] = true
				changed = true
				continue
			if (
				level != int(lesson.get("tier", 0))
				or not bool(prog.get("claimable", false))
			):
				continue
		elif str(lesson.get("event", "")) == event_name:
			var types: Array = lesson.get("type_in", [])
			if not types.is_empty() and not str(data.get("type", "")) in types:
				continue
		else:
			continue
		done[lid] = true
		changed = true
		var pending: Array = p.get("pending_lessons", [])
		if not pending.has(lid):
			pending.append(lid)
		p["pending_lessons"] = pending
	if changed:
		p["lessons_done"] = done
		_touch(stand)


## Pending lessons clear when their action happens — a fruit lesson when
## that branch gets claimed, a machine lesson on its first batch. Called
## on every report; the HUD shows pending[0] as the current task.
func _check_pending_lessons(
	stand: StandUnit, event_name: String, data: Dictionary
) -> void:
	var p := stand.onboarding_progress
	var pending: Array = p.get("pending_lessons", [])
	if pending.is_empty():
		return
	var changed := false
	for lid in pending.duplicate():
		var lesson := _lesson_by_id(str(lid))
		if lesson.is_empty() or str(lesson.get("done_event", "")) == "":
			pending.erase(lid)
			changed = true
			continue
		if event_name != str(lesson["done_event"]):
			continue
		if (
			lesson.has("done_branch")
			and str(data.get("branch", "")) != str(lesson["done_branch"])
		):
			continue
		if lesson.get("done_needs_machine", false) and str(data.get("machine", "")) == "":
			continue
		pending.erase(lid)
		changed = true
	if changed:
		p["pending_lessons"] = pending
		_touch(stand)


func _lesson_by_id(lid: String) -> Dictionary:
	for lesson in LESSONS:
		if str(lesson.get("id", "")) == lid:
			return lesson
	return { }


func _evaluate_mastery(stand: StandUnit, data: Dictionary) -> void:
	if not data.get("eligible", false):
		return
	var snap: Dictionary = data.get("snapshot", { }).duplicate(true)
	var fruit: String = snap.get("fruit_type", "")
	if fruit == "" or data.get("requested_fruit", fruit) != fruit:
		return
	var p := stand.onboarding_progress
	var complaints: Array = data.get("complaints", []).duplicate()
	var candidate := {
		"fruit_count": snap.get("fruit_count", 0.0),
		"sugar": snap.get("sugar", 0.0),
	}
	var had_fruit_complaint: bool = complaints.any(
		func(c):
			return c in FRUIT_COMPLAINTS,
	)
	var is_perfect := _fruit_is_perfect(fruit, candidate)
	# Cumulative perfect serves drive the Fruit unlock bar — they count even
	# after the recipe is discovered; the bar is not tied to discovery state.
	if is_perfect and not had_fruit_complaint:
		stand.record_perfect_serve(fruit)
	if not p.discovered_recipes.has(fruit):
		var state: Dictionary = p.active_recipe_candidates.get(fruit, { })
		state = _advance_candidate(state, candidate, had_fruit_complaint, is_perfect)
		p.active_recipe_candidates[fruit] = state
		if state.streak >= 5 and state.perfect:
			p.discovered_recipes[fruit] = candidate
			p.active_recipe_candidates.erase(fruit)
			discovery_announced.emit(
				stand,
				"Perfect %s Recipe Found" % fruit.capitalize(),
				"%s %s · %s sugar"
				% [
					str(int(candidate.get("fruit_count", 0.0))),
					fruit.capitalize(),
					str(int(candidate.get("sugar", 0.0))),
				],
			)
			_match_task(stand, "recipe_discovered", { "fruit_type": fruit })
			if stand.get_recipe(fruit) == candidate:
				_match_task(stand, "perfect_recipe_set", { "fruit_type": fruit })
				# The achievement record must also fire here — when the board was
				# already correct at discovery time, the recipe never changes
				# again, so notify_recipe_changed never gets another chance.
				stand.record_perfect_recipe_set(fruit)
	if p.discovered_ice_ratio == null:
		var ratio := float(data.get("ice_ratio", stand.ice_degrees_per_scoop))
		var state: Dictionary = _advance_candidate(
			p.active_ice_candidate,
			{ "ratio": ratio },
			complaints.any(
				func(c):
					return c in ICE_COMPLAINTS,
			),
			is_equal_approx(ratio, Balancing.PERFECT_ICE_DEGREES_PER_SCOOP),
		)
		p.active_ice_candidate = state
		if state.streak >= 5 and state.perfect:
			p.discovered_ice_ratio = ratio
			p.active_ice_candidate = { }
			discovery_announced.emit(
				stand,
				"Perfect Ice Ratio Found",
				"1 cube every %s degrees" % str(int(ratio)),
			)
			_match_task(stand, "ice_discovered", { "type": "ice" })
			if is_equal_approx(stand.ice_degrees_per_scoop, ratio):
				_match_task(stand, "perfect_ice_set", { "type": "ice" })
	_touch(stand)


func _advance_candidate(
	old: Dictionary,
	value: Dictionary,
	complained: bool,
	perfect: bool,
) -> Dictionary:
	var same: bool = old.get("value", { }) == value
	var silent: int = int(old.get("silent", 0)) if same else 0
	return {
		"value": value,
		"streak": (0 if complained else (int(old.get("streak", 0)) + 1 if same else 1)),
		"silent": (0 if complained else silent + 1),
		"perfect": perfect,
	}


func _fruit_is_perfect(fruit: String, candidate: Dictionary) -> bool:
	var res := load("res://resources/data/%s.tres" % fruit) as IngredientData
	return (
		res != null and is_equal_approx(candidate.fruit_count, float(res.ideal_fruit_count))
		and is_equal_approx(candidate.sugar, res.get_ideal_sugar_for(candidate.fruit_count))
	)


func notify_recipe_changed(stand: StandUnit, fruit: String, recipe: Dictionary) -> void:
	report(stand, "recipe_changed", { "fruit_type": fruit, "recipe": recipe })
	var discovered: Dictionary = stand.onboarding_progress.get("discovered_recipes", { }).get(
		fruit,
		{ },
	)
	if not discovered.is_empty() and recipe == discovered:
		report(stand, "perfect_recipe_set", { "fruit_type": fruit })


func notify_ice_changed(stand: StandUnit, value: float) -> void:
	if stand != null and WorldSync.is_host():
		initialize_stand(stand)
		stand.onboarding_progress["ice_degrees_per_scoop"] = value
	report(stand, "ice_changed", { "type": "ice", "value": value })
	var discovered = stand.onboarding_progress.get("discovered_ice_ratio")
	if discovered != null and is_equal_approx(value, float(discovered)):
		report(stand, "perfect_ice_set", { "type": "ice" })


func enforce_guaranteed_feedback(
	stand: StandUnit,
	snapshot: Dictionary,
	result: EvaluationResult,
) -> void:
	if stand == null or not WorldSync.is_host():
		return
	initialize_stand(stand)
	var p := stand.onboarding_progress
	var fruit: String = snapshot.get("fruit_type", "")
	if fruit != "" and not p.discovered_recipes.has(fruit):
		var candidate := {
			"fruit_count": snapshot.get("fruit_count", 0.0),
			"sugar": snapshot.get("sugar", 0.0),
		}
		var state: Dictionary = p.active_recipe_candidates.get(fruit, { })
		if (
			state.get("value", { }) == candidate and not _fruit_is_perfect(fruit, candidate)
			and int(state.get("silent", 0)) >= 3
			and not result.complaints.any(
				func(c):
					return c in FRUIT_COMPLAINTS,
			)
		):
			var res := load("res://resources/data/%s.tres" % fruit) as IngredientData
			if (
				res != null
				and not is_equal_approx(candidate.fruit_count, float(res.ideal_fruit_count))
			):
				result.complaints.push_front(
					(
						"too_strong"
						if candidate.fruit_count > res.ideal_fruit_count
						else "not_enough_fruit"
					)
				)
			elif res != null:
				var ideal_sugar := res.get_ideal_sugar_for(candidate.fruit_count)
				result.complaints.push_front(
					"too_sweet" if candidate.sugar > ideal_sugar else "not_sweet_enough"
				)
	if p.discovered_ice_ratio == null:
		var ice_state: Dictionary = p.active_ice_candidate
		var ratio := stand.ice_degrees_per_scoop
		if (
			ice_state.get("value", { }) == { "ratio": ratio }
			and not is_equal_approx(ratio, Balancing.PERFECT_ICE_DEGREES_PER_SCOOP)
			and int(ice_state.get("silent", 0)) >= 3
			and not result.complaints.any(
				func(c):
					return c in ICE_COMPLAINTS,
			)
		):
			# Only force feedback when the served drink's ice was actually
			# off — the ratio setting is about the recipe board, not the
			# cup, so a physically-correct drink must never be complained
			# about.
			if result.ice_delta > 0.0:
				result.complaints.append("too_cold" if result.ice_high else "not_cold_enough")


func request_skip(stand: StandUnit) -> void:
	if stand == null:
		return
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		_request_skip.rpc_id(1, stand.name)
		return
	stand.onboarding_progress.skipped = true
	stand.onboarding_progress.current_task_id = ""
	_touch(stand)


@rpc("any_peer", "reliable")
func _request_skip(stand_name: String) -> void:
	if not WorldSync.is_host():
		return
	var stand := find_stand(stand_name)
	var sender := multiplayer.get_remote_sender_id()
	var players := get_tree().current_scene.get_node_or_null("Players")
	var player: Player = (
		players.get_node_or_null(str(sender)) as Player if players != null else null
	)
	if stand == null or player == null or player.assigned_stand != stand:
		return
	request_skip(stand)


func _on_day_time_over() -> void:
	_set_day_end_active(true)


func _on_day_phase_changed(phase: int, _day: int) -> void:
	if phase == DayManager.Phase.EVENING:
		_set_day_end_active(true)
	elif phase == DayManager.Phase.MORNING:
		_set_day_end_active(false)


func _set_day_end_active(active: bool) -> void:
	if not WorldSync.is_host():
		return
	for node in get_tree().get_nodes_in_group("stand"):
		var stand := node as StandUnit
		initialize_stand(stand)
		var p := stand.onboarding_progress
		if active and not p.day_end_active:
			p.suspended_task_state = {
				"task": p.current_task_id,
				"parts": p.completed_parts.duplicate(true),
			}
			p.day_end_active = true
			_touch(stand)
		elif not active and p.day_end_active:
			if not p.get("completed", false) and not p.get("skipped", false):
				p.current_task_id = p.suspended_task_state.get(
					"task", p.current_task_id
				)
				p.completed_parts = p.suspended_task_state.get("parts", { })
			p.suspended_task_state = { }
			p.day_end_active = false
			_advance_satisfied_tasks(stand)
			_retro_satisfy_current_task(stand)
			_touch(stand)


func serialize() -> Dictionary:
	var stands := { }
	for node in get_tree().get_nodes_in_group("stand"):
		var stand := node as StandUnit
		stands[stand.name] = stand.onboarding_progress.duplicate(true)
	return { "version": VERSION, "stands": stands }


func reset() -> void:
	_pending_saved.clear()
	# Autoload state outlives sessions: a stand armed in a previous game
	# would otherwise never re-arm its terminal beat.
	_terminal_arms.clear()
	for node in get_tree().get_nodes_in_group("stand"):
		var stand := node as StandUnit
		if stand != null:
			stand.onboarding_progress = default_progress()
			stand.ice_degrees_per_scoop = 4.0
			stand_progress_changed.emit(stand, stand.onboarding_progress.duplicate(true))


func deserialize(data: Dictionary) -> void:
	_terminal_arms.clear()
	_pending_saved = data.get("stands", { }).duplicate(true)
	call_deferred("_initialize_stands")


func get_task(progress: Dictionary) -> Dictionary:
	if progress.get("day_end_active", false):
		return {
			"id": "day_end",
			"text": (
				"{It's late, end the day}.\n"
				+ "Note: ice in any containers and boxes melts overnight."
			),
			"parts": { "It's late, end the day": "day" },
		}
	var pending: Array = progress.get("pending_lessons", [])
	if not pending.is_empty():
		var lesson := _lesson_by_id(str(pending[0]))
		if not lesson.is_empty():
			return {
				"id": str(lesson.get("id", "lesson")),
				"text": str(lesson.get("text", "")),
				"parts": { "lesson": "lesson" },
			}
	var idx := _task_index(progress.get("current_task_id", ""))
	return TASKS[idx] if idx >= 0 else { }


func _task_index(id: String) -> int:
	for i in TASKS.size():
		if TASKS[i].id == id:
			return i
	return -1


func _normalize(raw: Dictionary) -> Dictionary:
	var p := default_progress()
	for key in raw:
		p[key] = raw[key]
	# Preserve partial steps when their displayed part labels change.
	var renamed_parts := {
		"sugar": { "a scoop of sugar": "a sugar cube" },
		"cups": { "place it on your stand": "place at least one empty cup on your stand" },
		"fill_cup": { "Fill a cup from the pitcher": "fill it from the pitcher" },
	}
	for old_part in renamed_parts.get(p.current_task_id, { }):
		if p.completed_parts.has(old_part):
			p.completed_parts[renamed_parts[p.current_task_id][old_part]] = (
				p.completed_parts[old_part]
			)
			p.completed_parts.erase(old_part)
	if _task_index(p.current_task_id) < 0 and not p.completed:
		var idx := mini(p.completed_task_ids.size(), TASKS.size() - 1)
		p.current_task_id = TASKS[idx].id
	return p


func _touch(stand: StandUnit) -> void:
	stand.onboarding_progress.revision = int(stand.onboarding_progress.get("revision", 0)) + 1
	stand_progress_changed.emit(stand, stand.onboarding_progress.duplicate(true))
	stand.push_state()
	_maybe_arm_terminal(stand)
	_queue_save()


## The terminal "keep running" beat lingers for a few seconds after the
## demo-complete screen, then the tutorial officially retires — the task
## panel stays hidden until a triggered lesson has something new to say.
var _terminal_arms := { }

func _maybe_arm_terminal(stand: StandUnit) -> void:
	var p := stand.onboarding_progress
	if p.get("completed", false) or p.get("skipped", false):
		return
	if str(p.get("current_task_id", "")) != "keep_running":
		return
	if _terminal_arms.has(stand.name):
		return
	_terminal_arms[stand.name] = true
	var tree := get_tree()
	if tree == null:
		return
	tree.create_timer(20.0).timeout.connect(
		func():
			var q: Dictionary = stand.onboarding_progress
			if q.is_empty() or q.get("completed", false) or q.get("skipped", false):
				return
			if str(q.get("current_task_id", "")) != "keep_running":
				return
			q["completed"] = true
			q["current_task_id"] = ""
			if not (q["completed_task_ids"] as Array).has("keep_running"):
				Analytics.tutorial_completed(stand, "keep_running", true)
				q["completed_task_ids"].append("keep_running")
			_touch(stand)
	)


## Counting tasks (deposit 10 lemons, place 10 cups) can fire several
## reports a second — a full world save on every tick tanks the frame.
## Coalesce to one save per interval instead.
var _save_queued := false

func _queue_save() -> void:
	if _save_queued:
		return
	_save_queued = true
	var tree := get_tree()
	if tree == null:
		_save_queued = false
		return
	tree.create_timer(1.5).timeout.connect(
		func():
			_save_queued = false
			SaveManager.save_game()
	)
