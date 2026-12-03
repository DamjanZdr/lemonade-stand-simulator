extends Node
## Save/load game progress to user://saves/<slot_name>.json.
## Supports multiple save slots so the host can start New Game (fresh)
## or Load Game (pick a previous save).

signal world_restore_completed

const SAVE_DIR: String = "user://saves/"
const LEGACY_SAVE_PATH: String = "user://save.json"
const MAX_SLOTS: int = 20

const CONTAINER_SCENES: Dictionary = {
	"fruit_bin": preload("res://scenes/objects/fruit_bin.tscn"),
	"sugar_bin": preload("res://scenes/objects/sugar_bin.tscn"),
	"ice_bin": preload("res://scenes/objects/ice_bin.tscn"),
	"pitcher": preload("res://scenes/objects/pitcher.tscn"),
	"press": preload("res://scenes/objects/press.tscn"),
	"water_dispenser": preload("res://scenes/objects/water_dispenser.tscn"),
	"cup_stack": preload("res://scenes/objects/cup_stack.tscn"),
	"cup": preload("res://scenes/objects/cup.tscn"),
	"cup_tray": preload("res://scenes/objects/cup_tray.tscn"),
	"lemonader": preload("res://scenes/objects/lemonader.tscn"),
	"fruitomatic": preload("res://scenes/objects/fruitomatic.tscn"),
}

# Workstation is loaded at runtime to avoid compile-time preload issues while the
# editor imports the new scene/script .uid files.
var _workstation_scene: PackedScene = null

const SUPPLY_BOX_SCENE: PackedScene = preload("res://scenes/objects/supply_box.tscn")

var _pending_container_respawn: Array = []
var _pending_supply_box_respawn: Array = []
var _default_container_positions: Array = []
var _world_restore_pending: bool = false
var _settle_pending: bool = false
var _settle_armed_frame: int = -1
var _world_restore_revision: int = 0
var _saved_inventories: Dictionary = { }
var _inventory_sources: Dictionary = { }

## When true, _build_save_dict uses pristine default containers instead
## of scanning the (potentially dirty) world. Set by start_new_game() so
## a brand-new save doesn't inherit the previous game's equipment.
var _save_use_defaults: bool = false

## The currently active save slot (set when hosting New Game or Load Game).
## Empty string means no save loaded (fresh start, no auto-saving).
var current_slot: String = ""

## When true, auto-save to current_slot on state changes. Only the host
## should auto-save.
var auto_save_enabled: bool = false

## Last saved customization for the local player. Used to restore
## appearance in the lobby UI after a save/load or scene transition.
var _last_local_customization: Dictionary = { }

## Periodic autosave — a guaranteed floor on top of the change-triggered
## saves, so a session with no meaningful change still checkpoints.
var _autosave_timer: Timer = null

## Debounces rapid event-triggered saves (every sale/price change/etc.)
## so a busy frame doesn't serialize JSON multiple times.
var _save_debounce_timer: Timer = null
var _save_pending: bool = false

## True while apply_save_to_game_state() is running. The apply emits
## money/popularity/recipe signals to refresh UI, and each of those is
## also an autosave trigger — this flag stops us writing the save back
## to disk in the middle of loading it.
var _applying_save: bool = false


func _ready() -> void:
	EventBus.game_saved.connect(_on_game_saved)
	EventBus.game_reset.connect(_on_game_reset)
	EventBus.container_placed.connect(
		func(_t, _n):
			save_game(),
	)
	EventBus.container_picked_up.connect(
		func(_t, _n):
			save_game(),
	)
	EventBus.supply_box_spawned.connect(
		func(_b):
			save_game(),
	)
	EventBus.bin_amount_changed.connect(
		func(_t, _a):
			save_game(),
	)
	EventBus.cup_stack_changed.connect(
		func(_c):
			save_game(),
	)
	EventBus.pitcher_state_changed.connect(
		func(_s):
			save_game(),
	)

	# Load the workstation scene at runtime to avoid compile-time preload issues
	# while the editor imports the new scene/script .uid files.
	_workstation_scene = load("res://scenes/stand/workstation.tscn") as PackedScene

	# Timed autosave — interval is a player setting (2-15 min, default 5).
	_autosave_timer = Timer.new()
	_autosave_timer.wait_time = SettingsManager.get_autosave_minutes() * 60.0
	_autosave_timer.autostart = true
	_autosave_timer.timeout.connect(_on_autosave_timer)
	add_child(_autosave_timer)

	# Event-triggered saves use a trailing debounce: every save request
	# restarts the timer, so the write fires once 5 s after the last
	# change — one write per burst of activity, during idle moments.
	_save_debounce_timer = Timer.new()
	_save_debounce_timer.wait_time = 5.0
	_save_debounce_timer.one_shot = true
	_save_debounce_timer.timeout.connect(_do_save)
	add_child(_save_debounce_timer)

	# Migrate legacy save to slot system if needed
	_migrate_legacy_save()


func _on_autosave_timer() -> void:
	# _do_save() gates on host + slot + auto_save_enabled, so this is a
	# no-op in menus and on clients.
	_do_save()


## Update the running autosave timer (called from the settings UI).
func set_autosave_interval(minutes: float) -> void:
	if _autosave_timer == null:
		return
	_autosave_timer.wait_time = (
		clampf(minutes, SettingsManager.AUTOSAVE_MIN_MINUTES, SettingsManager.AUTOSAVE_MAX_MINUTES)
		* 60.0
	)


func _get_container_scene(ctype: String) -> PackedScene:
	if ctype == "workstation":
		return _workstation_scene
	return CONTAINER_SCENES.get(ctype) as PackedScene


func is_known_container_type(ctype: String) -> bool:
	return ctype in CONTAINER_SCENES or ctype == "workstation"


func save_game(force: bool = false) -> void:
	# Only the host auto-saves. Clients receive state via RPCs and
	# should never write save files (they'd be incomplete/out of sync).
	# 'force' bypasses the host check (used when creating a new game
	# from the main menu before networking is set up).
	if not force and not WorldSync.is_host():
		return
	if _applying_save:
		return
	if not auto_save_enabled or current_slot == "":
		return
	if force:
		_do_save()
		return
	# Trailing debounce — restart the timer on every request so a burst of
	# changes collapses into a single write once activity settles.
	_save_pending = true
	_save_debounce_timer.start()


func _do_save() -> void:
	_save_pending = false
	if _applying_save or not auto_save_enabled or current_slot == "":
		return
	if not WorldSync.is_host():
		return
	var _t0 := Time.get_ticks_usec()
	if not DirAccess.dir_exists_absolute(SAVE_DIR):
		DirAccess.make_dir_recursive_absolute(SAVE_DIR)
	var data := _build_save_dict()
	data["slot_name"] = current_slot
	data["saved_at"] = Time.get_unix_time_from_system()
	var path := _slot_path(current_slot)
	var error := _write_save_atomic(path, data)
	if error != OK:
		push_error("Failed to save game to %s (error %d)" % [path, error])
	GameLog.time_log("_do_save", _t0)


func _write_save_atomic(path: String, data: Dictionary) -> Error:
	if data.is_empty():
		return ERR_INVALID_DATA
	var temporary := path + ".tmp"
	var file := FileAccess.open(temporary, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	file.store_string(JSON.stringify(data))
	file.flush()
	var error := file.get_error()
	file.close()
	if error != OK:
		return error
	if _read_save_file(temporary).is_empty():
		return ERR_FILE_CORRUPT
	if not _read_save_file(path).is_empty():
		error = DirAccess.copy_absolute(path, path + ".bak.tmp")
		if error != OK:
			return error
		error = _replace_save_file(path + ".bak.tmp", path + ".bak")
		if error != OK:
			return error
	return _replace_save_file(temporary, path)


func _replace_save_file(source: String, target: String) -> Error:
	return DirAccess.rename_absolute(source, target)


func _read_save_file(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return { }
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return { }
	var parser := JSON.new()
	var error := parser.parse(file.get_as_text())
	file.close()
	return parser.data if error == OK and parser.data is Dictionary else { }


func load_game() -> Dictionary:
	return load_slot(current_slot)


func load_slot(slot_name: String) -> Dictionary:
	if slot_name == "":
		return { }
	var path := _slot_path(slot_name)
	var data := _read_save_file(path)
	if not data.is_empty():
		return data
	return _read_save_file(path + ".bak")


func has_save() -> bool:
	return current_slot != "" and not load_slot(current_slot).is_empty()


func delete_save() -> void:
	if current_slot != "":
		delete_slot(current_slot)


func delete_slot(slot_name: String) -> void:
	var path := _slot_path(slot_name)
	for suffix in ["", ".bak", ".tmp", ".bak.tmp"]:
		if FileAccess.file_exists(path + suffix):
			DirAccess.remove_absolute(path + suffix)
	print("Save deleted: ", slot_name)


## Returns info about all save slots for the Load Game UI.
## Each entry: { "slot": String, "stand_name": String, "day": int,
##               "money": float, "saved_at": float (unix timestamp) }
## Only shows saves created by the local Steam user (so joiners don't
## see the host's stands in their saves list). If Steam ID is 0 (not
## initialized yet), shows all saves to avoid hiding everything.
func list_saves() -> Array:
	if not DirAccess.dir_exists_absolute(SAVE_DIR):
		return []
	var my_steam_id: int = NetworkManager.steam_id
	var saves: Array = []
	var seen_slots: Dictionary = { }
	var dir := DirAccess.open(SAVE_DIR)
	if dir == null:
		return []
	dir.list_dir_begin()
	var file_name := dir.get_next()
	while file_name != "":
		if not dir.current_is_dir() \
				and (file_name.ends_with(".json") or file_name.ends_with(".json.bak")):
			var slot_name := file_name.trim_suffix(".bak").get_basename()
			if seen_slots.has(slot_name):
				file_name = dir.get_next()
				continue
			seen_slots[slot_name] = true
			var data := load_slot(slot_name)
			if not data.is_empty():
				# Filter by creator Steam ID so joiners don't see the
				# host's saves. Only filter when we have a valid Steam ID
				# AND the save has a valid creator ID. This prevents
				# hiding all saves when Steam isn't initialized yet.
				# Compare as strings — Steam IDs are 64-bit integers
				# which lose precision when stored as JSON numbers.
				var creator_raw: Variant = data.get("creator_steam_id", "")
				var creator_str: String = str(creator_raw) if str(creator_raw) != "0" else ""
				var my_str: String = str(my_steam_id) if my_steam_id != 0 else ""
				if my_str != "" and creator_str != "" and creator_str != my_str:
					file_name = dir.get_next()
					continue
				saves.append(
					{
						"slot": slot_name,
						"stand_name": data.get("stand_name", slot_name),
						"game_mode": GameState.normalize_game_mode(
							data.get("game_mode", GameState.GameMode.COOP)
						)
						as GameState.GameMode,
						"day": data.get("day_number", 1),
						"money": data.get("money", 0.0),
						"saved_at": data.get("saved_at", 0.0),
					}
				)
		file_name = dir.get_next()
	dir.list_dir_end()
	# Sort by most recently saved first
	saves.sort_custom(
		func(a, b):
			return a.get("saved_at", 0.0) > b.get("saved_at", 0.0),
	)
	return saves


## Start a new game with a fresh save slot. The stand_name becomes both
## the save file name and the text on the stand sign in-game.
## game_mode determines the lobby layout (solo/coop/versus).
func start_new_game(stand_name: String = "", game_mode: int = GameState.GameMode.COOP) -> void:
	GameLog.log("[SAVE-DIAG] start_new_game '%s'" % stand_name)
	game_mode = GameState.normalize_game_mode(game_mode)
	if stand_name == "":
		stand_name = "Lemonade Stand"
	# Use the stand name as the slot (file) name.
	current_slot = stand_name
	_saved_inventories.clear()
	_inventory_sources.clear()
	auto_save_enabled = true
	# Store the stand name and mode so they're available when loaded.
	GameState.stand_name = stand_name
	GameState.game_mode = game_mode as GameState.GameMode
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			stand.set_stand_name(
				stand_name if stand.is_legacy_primary or game_mode != GameState.GameMode.VERSUS \
						else "Rival Stand"
			)
	# Reset GameState to defaults
	GameState.money = Balancing.STARTING_MONEY
	GameState.popularity = Balancing.STARTING_POPULARITY
	GameState.temperature = Balancing.TEMP_DEFAULT
	GameState.init_default_prices()
	GameState.init_default_recipes()
	_sync_live_stand_recipes(false)
	# Reset each live stand so authoritative stand state matches the fresh
	# GameState. Without this, StandUnit.money can still hold the previous
	# session's value and get pushed to joining clients.
	var scene := get_tree().current_scene
	if scene != null:
		for node in scene.get_tree().get_nodes_in_group("stand"):
			if node.has_method("reset_to_starting_state"):
				node.reset_to_starting_state()
	EventBus.game_reset.emit()
	GameState.feedback_tier = 0
	GameState.highest_money = GameState.money
	GameState.customers_served_happy = 0
	GameState.customers_lost = 0
	GameState.total_customers_served = 0
	GameState.total_cups_sold = 0
	GameState.total_money_earned = 0.0
	GameState.total_money_earned_from_sales = 0.0
	GameState.total_money_spent = 0.0
	GameState.highest_purchase = 0.0
	DayManager.reset_cycle()
	OnboardingManager.reset()
	UpgradeManager.reset()
	UpgradeManager.set_active_stand(stand_name)
	# Clear any pending respawn from a previous game. _do_respawn will
	# fall back to _default_container_positions when _pending is empty.
	_pending_container_respawn = []
	_pending_supply_box_respawn = []
	# Wipe leftovers from the previously applied save NOW — respawned
	# containers are parented to the scene root (Main), so they survive
	# the world reload into the new game unless freed here. Must be
	# immediate: deferring risks killing the fresh defaults _do_respawn
	# instantiates later. _do_respawn repeats the sweep anyway.
	# Host-only: on a client this sweep would delete every
	# snapshot-spawned object (owner==null) — dispensers included.
	if WorldSync.is_host():
		WorldSync.despawn_all_spawned()
	# Restore the authored starting layout — the previous save's respawn
	# may have freed scene objects (e.g. water dispensers) and the sweep
	# above removed its Main-parented replacements, so the world needs
	# its defaults instantiated again or equipment is missing.
	if has_default_container_snapshot():
		respawn_default_containers()
	# Fresh stand, fresh house — reset to authored colors.
	LobbyManager.stand_house_styles.clear()
	# Propagate the reset to live stands/UI — the direct assignments
	# above don't emit, so a previous session's money/popularity would
	# linger on the HUD. _applying_save suppresses the autosaves these
	# signals would trigger; save_game(true) below persists defaults.
	_applying_save = true
	EventBus.money_changed.emit(GameState.money)
	EventBus.popularity_changed.emit(GameState.popularity)
	EventBus.weather_changed.emit(GameState.temperature)
	EventBus.feedback_tier_changed.emit(GameState.feedback_tier)
	for ft in GameState.FRUIT_TYPES:
		EventBus.price_changed.emit(ft, GameState.get_price(ft))
		EventBus.recipe_changed.emit(ft, GameState.get_recipe(ft))
	_applying_save = false
	# Save pristine defaults (not the dirty world) into the new slot.
	_save_use_defaults = true
	save_game(true)
	_save_use_defaults = false


## Load an existing save slot and set it as the current slot.
func load_existing_game(slot_name: String) -> void:
	GameLog.log("[SAVE-DIAG] load_existing_game '%s'" % slot_name)
	current_slot = slot_name
	auto_save_enabled = true
	var data := load_slot(slot_name)
	if not data.is_empty():
		apply_save_to_game_state(data)


## Stop saving and clear the current slot (e.g. when leaving the game).
func clear_current_slot() -> void:
	current_slot = ""
	auto_save_enabled = false


func rename_current_stand(new_name: String) -> bool:
	var cleaned := new_name.strip_edges().substr(0, 32)
	if cleaned.is_empty():
		return false
	if current_slot.is_empty() or current_slot == cleaned:
		GameState.stand_name = cleaned
		return true
	var old_path := _slot_path(current_slot)
	var new_path := _slot_path(cleaned)
	# The slot is the primary file plus its .bak backup; a leftover backup
	# under the new name would also list as an existing slot.
	if FileAccess.file_exists(new_path) or FileAccess.file_exists(new_path + ".bak"):
		push_warning("SaveManager: cannot rename stand; save '%s' already exists." % cleaned)
		return false
	if FileAccess.file_exists(old_path):
		var err := DirAccess.rename_absolute(old_path, new_path)
		if err != OK:
			push_warning("SaveManager: failed to rename save file (%s)." % error_string(err))
			return false
	# Move the backup too: left behind, the old .json.bak showed up as a
	# second (backup-only) save slot under the old name.
	if FileAccess.file_exists(old_path + ".bak"):
		var bak_err := DirAccess.rename_absolute(old_path + ".bak", new_path + ".bak")
		if bak_err != OK:
			push_warning("SaveManager: failed to rename save backup (%s)." % error_string(bak_err))
	# Only now that the rename is committed does the stand take the name —
	# a rejected rename used to leave GameState.stand_name changed anyway.
	GameState.stand_name = cleaned
	current_slot = cleaned
	save_game(true)
	return true


func _slot_path(slot_name: String) -> String:
	return SAVE_DIR + slot_name + ".json"


## Old saves stored popularity on a 0-1 scale; current scale is 0-1000.
func _migrate_popularity(value: Variant) -> float:
	var v := float(value)
	if v <= 1.5:
		v *= Balancing.MAX_POPULARITY
	return clampf(v, 0.0, Balancing.MAX_POPULARITY)


func _migrate_legacy_save() -> void:
	# If the old single-save file exists and the new saves dir doesn't,
	# migrate it to a slot called "Legacy Save".
	if not FileAccess.file_exists(LEGACY_SAVE_PATH):
		return
	if not DirAccess.dir_exists_absolute(SAVE_DIR):
		DirAccess.make_dir_recursive_absolute(SAVE_DIR)
	var target := _slot_path("Legacy Save")
	if FileAccess.file_exists(target):
		return # Already migrated
	var file := FileAccess.open(LEGACY_SAVE_PATH, FileAccess.READ)
	if file == null:
		return
	var json := file.get_as_text()
	file.close()
	var out := FileAccess.open(target, FileAccess.WRITE)
	if out:
		out.store_string(json)
		out.close()
		print("[SaveManager] Migrated legacy save to slot 'Legacy Save'")


func apply_save_to_game_state(data: Dictionary) -> void:
	if data.is_empty():
		return
	_applying_save = true
	_saved_inventories = data.get("player_inventories", { }).duplicate(true)
	_inventory_sources.clear()
	GameLog.log(
		"[SaveManager] Applying '%s': stored money=$%.2f, live money=$%.2f"
		% [current_slot, float(data.get("money", -1.0)), GameState.money]
	)
	_pending_container_respawn = data.get("placed_containers", [])
	_pending_supply_box_respawn = data.get("supply_boxes", [])
	GameState.stand_name = data.get("stand_name", current_slot)
	var saved_stand_names: Dictionary = data.get("stand_names", { })
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			var fallback := GameState.stand_name if stand.is_legacy_primary else "Rival Stand"
			stand.set_stand_name(str(saved_stand_names.get(stand.name, fallback)))
	GameState.game_mode = GameState.normalize_game_mode(
		data.get("game_mode", GameState.GameMode.COOP)
	) as GameState.GameMode
	OnboardingManager.deserialize(data.get("onboarding", { "version": 1, "stands": { } }))
	GameState.money = data.get("money", Balancing.STARTING_MONEY)
	# Per-stand money (and legacy fallback): in versus each StandUnit has its
	# own economy, but older saves only stored the primary stand's money in
	# GameState.money. Restore the secondary stand's saved balance so it
	# doesn't reset to $150 every time the host reopens the game.
	var saved_stand_money: Dictionary = data.get("stand_money", { })
	var saved_stand_popularity: Dictionary = data.get("stand_popularity", { })
	var saved_last_day: Dictionary = data.get("stand_last_day_stats", { })
	var saved_stand_lifetime: Dictionary = data.get("stand_lifetime_stats", { })
	var saved_day_progress: Dictionary = data.get("stand_day_progress", { })
	DayManager.day_pedestrians = int(data.get("day_pedestrians", 0))
	var saved_stand_open: Dictionary = data.get("stand_open", { })
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			var fallback := GameState.money if stand.is_legacy_primary else Balancing.STARTING_MONEY
			stand.money = float(saved_stand_money.get(stand.name, fallback))
			if stand.is_legacy_primary:
				stand.total_money_earned_from_sales = float(
					data.get("total_money_earned_from_sales", 0.0)
				)
				stand.highest_purchase = float(data.get("highest_purchase", 0.0))
			stand.highest_money = maxf(stand.money, data.get("highest_money", stand.money) as float)
			var saved_stats: Variant = saved_last_day.get(stand.name, { })
			if saved_stats is Dictionary:
				stand.last_day_stats = saved_stats
			var saved_lifetime: Variant = saved_stand_lifetime.get(stand.name, { })
			if saved_lifetime is Dictionary:
				stand.lifetime_stats = saved_lifetime
			var saved_progress: Variant = saved_day_progress.get(stand.name, { })
			if saved_progress is Dictionary:
				stand.apply_day_progress(saved_progress)
			# Open sign state — legacy saves predate the sign, so they
			# Default closed when no state was saved — new games flow
			# through this same path, and the open_sign tutorial step is
			# meant to teach the flip. The step's satisfied-check still
			# auto-passes if the player opened the stand early.
			var was_open: bool = stand.is_open
			stand.is_open = bool(saved_stand_open.get(stand.name, false))
			if stand.is_open != was_open:
				stand.open_state_changed.emit(stand.is_open)
			stand.popularity = _migrate_popularity(
				saved_stand_popularity.get(
					stand.name,
					data.get("popularity", Balancing.STARTING_POPULARITY),
				)
			)
	GameState.popularity = _migrate_popularity(
		data.get("popularity", Balancing.STARTING_POPULARITY)
	)
	GameState.temperature = Balancing.snap_temperature(
		data.get("temperature", Balancing.TEMP_DEFAULT)
	)
	var saved_prices = data.get("prices", { })
	if saved_prices is Dictionary and not saved_prices.is_empty():
		for ft in GameState.FRUIT_TYPES:
			GameState.prices[ft] = saved_prices.get(ft, 1.5)
	else:
		var legacy_price: float = data.get("current_price", 1.5)
		for ft in GameState.FRUIT_TYPES:
			GameState.prices[ft] = legacy_price
	var saved_recipes = data.get("recipes", { })
	if saved_recipes is Dictionary and not saved_recipes.is_empty():
		GameState.recipes = saved_recipes.duplicate(true)
		# Migrate older saves created before a new fruit was added.
		for ft in GameState.FRUIT_TYPES:
			if not GameState.recipes.has(ft):
				GameState.recipes[ft] = { }
	else:
		GameState.recipes.clear()
		GameState.init_default_recipes()
	_sync_live_stand_recipes(true)
	# Per-stand recipes/prices: the flat "recipes"/"prices" keys only ever
	# held the primary stand's view, so a versus second stand loaded with
	# defaults every session. Restore each stand's own saved values where
	# present — absent keys (legacy saves) keep the defaults/primary
	# assignment _sync_live_stand_recipes already applied.
	var saved_stand_recipes: Dictionary = data.get("stand_recipes", { })
	var saved_stand_prices: Dictionary = data.get("stand_prices", { })
	for stand in get_tree().get_nodes_in_group("stand"):
		if not stand is StandUnit:
			continue
		var sr: Variant = saved_stand_recipes.get(stand.name, null)
		if sr is Dictionary and not sr.is_empty():
			stand.recipes = (sr as Dictionary).duplicate(true)
			for ft in stand.recipes:
				stand.recipe_changed.emit(ft, stand.recipes[ft])
		var sp: Variant = saved_stand_prices.get(stand.name, null)
		if sp is Dictionary and not sp.is_empty():
			stand.prices = (sp as Dictionary).duplicate(true)
			for ft in stand.prices:
				stand.price_changed.emit(ft, stand.prices[ft])
	GameState.ice_degrees_per_scoop = data.get("ice_degrees_per_scoop", 4.0)
	GameState.feedback_tier = data.get("feedback_tier", 0)
	GameState.customers_served_happy = data.get("customers_served_happy", 0)
	GameState.customers_lost = data.get("customers_lost", 0)
	GameState.total_customers_served = data.get("total_customers_served", 0)
	GameState.total_cups_sold = data.get("total_cups_sold", 0)
	GameState.total_money_earned = data.get("total_money_earned", 0.0)
	GameState.total_money_earned_from_sales = data.get("total_money_earned_from_sales", 0.0)
	GameState.total_money_spent = data.get("total_money_spent", 0.0)
	GameState.highest_purchase = data.get("highest_purchase", 0.0)
	GameState.highest_money = data.get("highest_money", GameState.money)
	# Stash the saved day-cycle state — main.gd consumes it via
	# DayManager.resume_from_save() once the world is up, so a load
	# resumes at the saved time-of-day instead of restarting at 9 AM.
	# Legacy saves only stored the flat day_number; they keep the old
	# fresh-day behaviour.
	var day_state: Variant = data.get("day_state", null)
	if day_state is Dictionary and not day_state.is_empty():
		DayManager.store_pending_resume(day_state)
	else:
		DayManager.clear_pending_resume()
		DayManager.day_number = int(data.get("day_number", 1))

	UpgradeManager.reset()
	var stand_name_for_research: String = data.get("stand_name", GameState.stand_name)
	var purchased_nodes_data = data.get("purchased_nodes", [])
	if purchased_nodes_data is Array and not purchased_nodes_data.is_empty():
		if stand_name_for_research != "":
			UpgradeManager.set_purchased_for_stand(stand_name_for_research, purchased_nodes_data)
			UpgradeManager.set_active_stand(stand_name_for_research)
		else:
			UpgradeManager.load_purchased_nodes(purchased_nodes_data)
	else:
		# Legacy level-based format
		var upgrade_data = data.get("upgrade_levels", { })
		if upgrade_data is Dictionary and not upgrade_data.is_empty():
			# Convert old levels to node purchases
			for id in upgrade_data:
				var lvl: int = int(upgrade_data[id])
				for i in range(lvl):
					UpgradeManager.purchase(str(id))
		else:
			var owned_upgrades: Array = data.get("owned_upgrades", [])
			UpgradeManager.load_legacy_upgrades(owned_upgrades)
	UpgradeManager.apply_all_effects()

	# Fruit unlocks are derived from each stand's claimed onboarding tiers,
	# restored via OnboardingManager.deserialize() — nothing to apply here.

	# Restore customization data into the lobby roster so players
	# keep their appearance across save/load cycles.
	var saved_customization = data.get("customization", { })
	if saved_customization is Dictionary and not saved_customization.is_empty():
		_apply_saved_customization(saved_customization)

	var saved_house_styles: Variant = data.get("house_styles", { })
	if saved_house_styles is Dictionary:
		_apply_house_styles(saved_house_styles, saved_customization)

	EventBus.money_changed.emit(GameState.money)
	EventBus.popularity_changed.emit(GameState.popularity)
	EventBus.weather_changed.emit(GameState.temperature)
	for ft in GameState.FRUIT_TYPES:
		EventBus.price_changed.emit(ft, GameState.get_price(ft))
		EventBus.recipe_changed.emit(ft, GameState.get_recipe(ft))
	EventBus.feedback_tier_changed.emit(GameState.feedback_tier)
	_applying_save = false
	GameLog.log("[SaveManager] Apply done: GameState.money=$%.2f" % GameState.money)
	# Always schedule the world-object restore here. Previously it only ran
	# when the world-mode swap happened to call respawn_placed_containers —
	# switching between two same-mode saves left the previous save's placed
	# objects live in the world (and in the next snapshot/save).
	_queue_world_restore()


func _sync_live_stand_recipes(announce: bool) -> void:
	if get_tree() == null:
		return
	for node in get_tree().get_nodes_in_group("stand"):
		var stand := node as StandUnit
		if stand == null:
			continue
		stand.init_default_recipes()
		if stand.is_legacy_primary:
			stand.recipes = GameState.recipes.duplicate(true)
			if announce:
				for fruit_type in GameState.FRUIT_TYPES:
					EventBus.recipe_changed.emit(fruit_type, stand.recipes[fruit_type])


func _collect_stand_names() -> Dictionary:
	var names := { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			names[stand.name] = stand.stand_display_name
	return names


func _collect_stand_money() -> Dictionary:
	var amounts := { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			amounts[stand.name] = stand.money
	return amounts


func _collect_stand_popularity() -> Dictionary:
	var pops := { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			pops[stand.name] = stand.popularity
	return pops


func _collect_stand_recipes() -> Dictionary:
	var out := { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			out[stand.name] = stand.recipes.duplicate(true)
	return out


func _collect_stand_prices() -> Dictionary:
	var out := { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			out[stand.name] = stand.prices.duplicate(true)
	return out


## Per-stand fruit unlock lists — informational: the authoritative restore
## path is the claimed-tier progress inside the "onboarding" save blob.
func _collect_unlocked_fruits() -> Dictionary:
	var out := { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			out[stand.name] = UpgradeManager.get_unlocked_fruits_for_stand(stand)
	return out


func _collect_stand_last_day_stats() -> Dictionary:
	var stats := { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit and not stand.last_day_stats.is_empty():
			stats[stand.name] = stand.last_day_stats.duplicate(true)
	return stats


func _collect_stand_day_progress() -> Dictionary:
	var stats: Dictionary = { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			stats[stand.name] = stand.collect_day_progress()
	return stats


func _collect_stand_lifetime_stats() -> Dictionary:
	var stats := { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit and not stand.lifetime_stats.is_empty():
			stats[stand.name] = stand.lifetime_stats.duplicate(true)
	return stats


func _collect_stand_open() -> Dictionary:
	var out := { }
	for stand in get_tree().get_nodes_in_group("stand"):
		if stand is StandUnit:
			out[stand.name] = stand.is_open
	return out


func _container_stand_owner(node: Node) -> String:
	if "stand_owner" in node and not str(node.get("stand_owner")).is_empty():
		return str(node.get("stand_owner"))
	var ancestor := node.get_parent()
	while ancestor != null:
		if ancestor is StandUnit:
			return ancestor.name
		ancestor = ancestor.get_parent()
	return ""


func _default_container_entry(ctype: String, stand_owner: String) -> Dictionary:
	for entry in _default_container_positions:
		if str(entry.get("type", "")) != ctype:
			continue
		if str(entry.get("stand_owner", "")) != stand_owner:
			continue
		return entry
	return { }


## Find an authored (owner != null) scene container matching the type —
## and stand owner when given — that hasn't been claimed this respawn.
## Authored objects are never freed by the respawn sweep, so entries reuse
## them instead of instantiating duplicates under the scene root.
func _claim_authored_container(
	ctype: String, stand_owner: String, claimed: Array
) -> Node:
	if get_tree() == null:
		return null
	for node in get_tree().get_nodes_in_group("container"):
		if not is_instance_valid(node) or node.is_queued_for_deletion():
			continue
		if node.owner == null or node in claimed:
			continue
		if get_container_type(node) != ctype:
			continue
		if stand_owner != "" and _container_stand_owner(node) != stand_owner:
			continue
		# Record the claim: without it every saved entry of this type reused
		# the same authored node (repositioning it repeatedly) and none of
		# the other entries were spawned.
		claimed.append(node)
		return node
	return null


func _stand_owner_is_active(owner: String) -> bool:
	return GameState.game_mode == GameState.GameMode.VERSUS or owner != "StandUnit2"


func _active_container_entries(entries: Array) -> Array:
	return entries.filter(
		func(entry: Dictionary):
			return _stand_owner_is_active(str(entry.get("stand_owner", ""))),
	)


func _player_inventory_key(player: Player) -> String:
	if player.has_meta("_save_inventory_key"):
		return str(player.get_meta("_save_inventory_key"))
	var peer_id := player.get_multiplayer_authority()
	var steam_id: int = 0
	if peer_id == multiplayer.get_unique_id():
		steam_id = NetworkManager.steam_id
	elif multiplayer.has_multiplayer_peer():
		var peer := multiplayer.multiplayer_peer
		if peer.has_method("get_steam_id_for_peer_id"):
			steam_id = int(peer.call("get_steam_id_for_peer_id", peer_id))
	var key := "steam:%d" % steam_id if steam_id != 0 else ""
	if key == "" and peer_id == multiplayer.get_unique_id():
		key = "local"
	if key != "":
		player.set_meta("_save_inventory_key", key)
	return key


func register_player_inventory(player: Player) -> void:
	if WorldSync.is_host():
		_player_inventory_key(player)


func _inventory_value(value: Variant, encode: bool) -> Variant:
	if encode and value is Color:
		return { "_saved_color": _color_to_array(value) }
	if value is Dictionary:
		if not encode and value.size() == 1 and value.has("_saved_color"):
			return _array_to_color(value["_saved_color"], Color.WHITE)
		var result := { }
		for key in value:
			result[key] = _inventory_value(value[key], encode)
			if not encode and key in ["color", "fill_color"]:
				var color: Variant = _color_from_save(result[key])
				if color is Color:
					result[key] = color
		return result
	if value is Array:
		var result: Array = []
		for item in value:
			result.append(_inventory_value(item, encode))
		return result
	return value


func capture_player_inventory(player: Player) -> void:
	if not WorldSync.is_host() or player.inventory == null:
		return
	var key := _player_inventory_key(player)
	if key == "":
		return
	if player.held_item == HeldItem.NONE:
		_saved_inventories.erase(key)
		return
	var data := player.inventory.get_save_data()
	var source: Variant = data.get("source_node")
	if not is_instance_valid(source) and data.get("source_retained", false):
		source = WorldSync.find_node_by_net_id(int(data.get("recovery_source", -1)))
	if is_instance_valid(source) and not source.visible:
		if not source is Interactable or not source.can_player_use(player):
			return
		source.set_meta("_saved_inventory_owner", key)
		_inventory_sources[key] = source
		if source is Lemonader:
			data["saved_recipe"] = source.machine_state.duplicate(true)
	var stored := { }
	for field in [
		"container_type", "saved_amount", "saved_count", "has_liquid", "saved_recipe",
		"from_delivery_box", "deployed", "ingredient_type", "amount", "source",
		"is_equipment", "equipment_type", "recipe", "trash_value", "trash_type", "is_trash",
	]:
		if data.has(field):
			stored[field] = data[field]
	_saved_inventories[key] = {
		"item_type": player.held_item,
		"data": _inventory_value(stored, true),
	}


func restore_player_inventory(player: Player) -> void:
	if not WorldSync.is_host() or player.inventory == null or player.assigned_stand == null:
		return
	var key := _player_inventory_key(player)
	if key == "" or not _saved_inventories.has(key) \
			or player.has_meta("_saved_inventory_restored"):
		return
	var record: Dictionary = _saved_inventories[key]
	var data: Dictionary = _inventory_value(record.get("data", { }), false)
	var source: Variant = _inventory_sources.get(key)
	if is_instance_valid(source):
		if source is Lemonader:
			data["saved_recipe"] = source.machine_state.duplicate(true)
		data["recovery_source"] = WorldSync.serialize_container(source).get("net_id", -1)
		data["source_retained"] = true
		for item in [source] + source.find_children("*", "Node3D", true, false):
			if "stand_owner" in item:
				item.stand_owner = player.assigned_stand.name
				WorldSync.sync_property(item, "stand_owner", item.stand_owner)
	data["box_stand_owner"] = player.assigned_stand.name
	data["stand_name"] = player.assigned_stand.name
	player.set_meta("_saved_inventory_restored", true)
	player.inventory.set_held(int(record.get("item_type", 0)), data)
	if player.is_multiplayer_authority():
		player.inventory.restore_saved_inventory(int(record.get("item_type", 0)), data)
	else:
		player.inventory.restore_saved_inventory.rpc_id(
			player.get_multiplayer_authority(), int(record.get("item_type", 0)), data,
		)


func _build_save_dict() -> Dictionary:
	# For a brand-new game, save the pristine default containers
	# instead of scanning the (potentially dirty) world. The world
	# scene is persistent across games, so without this a new save
	# would inherit the previous game's placed equipment.
	var placed_containers: Array
	var supply_boxes: Array
	if _save_use_defaults:
		placed_containers = _active_container_entries(_default_container_positions.duplicate(true))
		supply_boxes = []
	else:
		for player in get_tree().get_nodes_in_group("player"):
			if player is Player:
				capture_player_inventory(player)
		placed_containers = _scan_placed_containers()
		supply_boxes = _scan_supply_boxes()
	return {
		"player_inventories": { } if _save_use_defaults else _saved_inventories.duplicate(true),
		"stand_name": GameState.stand_name,
		"stand_names": _collect_stand_names(),
		"stand_money": _collect_stand_money(),
		"stand_popularity": _collect_stand_popularity(),
		"stand_last_day_stats": _collect_stand_last_day_stats(),
		"stand_lifetime_stats": _collect_stand_lifetime_stats(),
		"stand_day_progress": _collect_stand_day_progress(),
		"day_pedestrians": DayManager.day_pedestrians,
		"stand_open": _collect_stand_open(),
		"stand_recipes": _collect_stand_recipes(),
		"stand_prices": _collect_stand_prices(),
		"game_mode": GameState.game_mode,
		"creator_steam_id": str(NetworkManager.steam_id),
		"money": GameState.money,
		"popularity": GameState.popularity,
		"temperature": GameState.temperature,
		"prices": GameState.prices.duplicate(),
		"recipes": GameState.recipes.duplicate(true),
		"ice_degrees_per_scoop": GameState.ice_degrees_per_scoop,
		"feedback_tier": GameState.feedback_tier,
		"customers_served_happy": GameState.customers_served_happy,
		"customers_lost": GameState.customers_lost,
		"total_customers_served": GameState.total_customers_served,
		"total_cups_sold": GameState.total_cups_sold,
		"total_money_earned": GameState.total_money_earned,
		"total_money_earned_from_sales": GameState.total_money_earned_from_sales,
		"total_money_spent": GameState.total_money_spent,
		"highest_purchase": GameState.highest_purchase,
		"highest_money": GameState.highest_money,
		"day_number": DayManager.day_number,
		"day_state": DayManager.get_save_state(),
		"purchased_nodes": UpgradeManager.get_save_data_for_stand(GameState.stand_name),
		"unlocked_fruits": _collect_unlocked_fruits(),
		"placed_containers": placed_containers,
		"supply_boxes": supply_boxes,
		"customization": _collect_customization(),
		"house_styles": _collect_house_styles(),
		"onboarding": OnboardingManager.serialize(),
		"version": 2,
	}


## Collect customization data from the lobby roster for all peers.
## Colors are encoded as "#rrggbbaa" strings so they survive JSON serialization.
func _collect_customization() -> Dictionary:
	var result := { }
	for peer_id in LobbyManager.roster:
		var entry: Dictionary = LobbyManager.roster[peer_id]
		var custom: Dictionary = entry.get("customization", { })
		if not custom.is_empty():
			result[str(peer_id)] = _encode_customization(custom)
	return result


## Apply saved customization back into the lobby roster.
## Keys are string peer IDs (JSON doesn't support int keys).
func _apply_saved_customization(saved: Dictionary) -> void:
	var decoded_by_key := { }
	for peer_key in saved:
		var raw: Variant = saved[peer_key]
		if not raw is Dictionary:
			continue
		var custom: Dictionary = _decode_customization(raw as Dictionary)
		if custom.is_empty():
			continue
		decoded_by_key[str(peer_key)] = custom
		var peer_id := int(peer_key)
		# Ensure the roster has an entry for this peer.
		if not LobbyManager.roster.has(peer_id):
			LobbyManager.roster[peer_id] = {
				"name": "Player %d" % peer_id,
				"stand_index": -1,
				"ready": false,
				"customization": custom.duplicate(true),
			}
		else:
			LobbyManager.roster[peer_id]["customization"] = custom.duplicate(true)
	# Store the last-known customization for the local peer so the
	# lobby UI can restore it even after LobbyManager.reset().
	var local_id := multiplayer.get_unique_id() if multiplayer.has_multiplayer_peer() else 1
	if decoded_by_key.has(str(local_id)):
		_last_local_customization = (decoded_by_key[str(local_id)] as Dictionary).duplicate(true)


const _CUSTOMIZATION_COLOR_KEYS: Array[String] = [
	"hair_color",
	"eyebrow_color",
	"skin_color",
	"wall_color",
	"roof_color",
]


func _encode_customization(custom: Dictionary) -> Dictionary:
	var out := custom.duplicate(true)
	for key in _CUSTOMIZATION_COLOR_KEYS:
		if out.get(key) is Color:
			out[key] = "#" + (out[key] as Color).to_html(true)
	var clothing: Variant = out.get("clothing_colors", null)
	if clothing is Dictionary:
		var encoded_clothing := { }
		for part in clothing:
			var val: Variant = clothing[part]
			encoded_clothing[part] = "#" + (val as Color).to_html(true) if val is Color else val
		out["clothing_colors"] = encoded_clothing
	return out


func _decode_customization(saved_custom: Dictionary) -> Dictionary:
	var out := saved_custom.duplicate(true)
	for key in _CUSTOMIZATION_COLOR_KEYS:
		if not out.has(key):
			continue
		var parsed: Variant = _color_from_save(out[key])
		if parsed is Color:
			out[key] = parsed
		elif out[key] is String:
			# Drop unparseable color strings so callers fall back to defaults
			# instead of crashing on typed Color assignment.
			out.erase(key)
	var clothing: Variant = out.get("clothing_colors", null)
	if clothing is Dictionary:
		var decoded_clothing := { }
		for part in clothing:
			var parsed: Variant = _color_from_save(clothing[part])
			if parsed is Color:
				decoded_clothing[part] = parsed
		out["clothing_colors"] = decoded_clothing
	return out


## Collect per-stand house styles for saving. Colors are stored as
## "#rrggbbaa" strings since JSON can't encode Color natively.
func _collect_house_styles() -> Dictionary:
	var result := { }
	for stand_idx in LobbyManager.stand_house_styles:
		var style: Dictionary = LobbyManager.stand_house_styles[stand_idx]
		var entry := { }
		var wall: Variant = style.get("wall_color", null)
		var roof: Variant = style.get("roof_color", null)
		if wall is Color:
			entry["wall_color"] = "#" + wall.to_html(true)
		if roof is Color:
			entry["roof_color"] = "#" + roof.to_html(true)
		var fence := int(style.get("fence_gradient", -1))
		if fence >= 0:
			entry["fence_gradient"] = fence
		if not entry.is_empty():
			result[str(stand_idx)] = entry
	return result


## Restore per-stand house styles. Legacy saves kept them inside each
## player's customization dict — migrate the local player's keys to
## stand 0 so nothing is lost.
func _apply_house_styles(saved: Dictionary, saved_customization: Variant) -> void:
	LobbyManager.stand_house_styles.clear()
	for key in saved:
		var entry: Variant = saved[key]
		if not entry is Dictionary:
			continue
		var style := _parse_house_style(entry)
		if not style.is_empty():
			LobbyManager.stand_house_styles[int(key)] = style
	if LobbyManager.stand_house_styles.has(0) or not saved_customization is Dictionary:
		return
	var local_custom: Variant = saved_customization.get(str(multiplayer.get_unique_id()), { })
	if not local_custom is Dictionary or local_custom.is_empty():
		# The save's creator is always the host (peer id 1).
		local_custom = saved_customization.get("1", { })
	if local_custom is Dictionary:
		var style := _parse_house_style(local_custom)
		if not style.is_empty():
			LobbyManager.stand_house_styles[0] = style


func _parse_house_style(entry: Dictionary) -> Dictionary:
	var style := { }
	var wall: Variant = _color_from_save(entry.get("wall_color", null))
	var roof: Variant = _color_from_save(entry.get("roof_color", null))
	if wall is Color:
		style["wall_color"] = wall
	if roof is Color:
		style["roof_color"] = roof
	var fence := int(entry.get("fence_gradient", -1))
	if fence >= 0:
		style["fence_gradient"] = fence
	return style


## Colors saved through JSON arrive as strings — either "#rrggbbaa" from
## _collect_house_styles, or "(r, g, b, a)" from legacy customization dumps.
func _color_from_save(v: Variant) -> Variant:
	if v is Color:
		return v
	if v is String:
		var s: String = v.strip_edges()
		if s.begins_with("#") and s.is_valid_html_color():
			return Color.html(s)
		var t: String = s.trim_prefix("Color").trim_prefix("(").trim_suffix(")")
		var parts: PackedStringArray = t.split(",")
		if parts.size() >= 3:
			return Color(
				parts[0].to_float(),
				parts[1].to_float(),
				parts[2].to_float(),
				parts[3].to_float() if parts.size() >= 4 else 1.0,
			)
	return null


## Get the last saved customization for the local player.
## Used by the lobby UI to restore appearance after a save/load cycle.
func get_last_local_customization() -> Dictionary:
	return _last_local_customization


## Set the last saved customization for the local player.
## Called by the lobby UI when the player changes their appearance.
func set_last_local_customization(data: Dictionary) -> void:
	_last_local_customization = data.duplicate(true)


func _scan_placed_containers() -> Array:
	var result := []
	if get_tree() == null or get_tree().current_scene == null:
		return result
	var player: Node = get_tree().current_scene.get_node_or_null("Player")
	for node in get_tree().get_nodes_in_group("container"):
		if not is_instance_valid(node) or node.is_queued_for_deletion():
			continue
		# Skip placement-preview ghosts and held items
		if node.is_in_group("ghost"):
			continue
		# Skip containers currently held by the player
		if player != null and node.is_ancestor_of(player) or is_child_of_player(node, player):
			continue
		var ctype := get_container_type(node)
		if ctype == "" or not is_known_container_type(ctype):
			continue
		var stand_owner := _container_stand_owner(node)
		if not _stand_owner_is_active(stand_owner):
			continue
		var entry := {
			"type": ctype,
			"position": [node.global_position.x, node.global_position.y, node.global_position.z],
			"rotation": [node.global_rotation.x, node.global_rotation.y, node.global_rotation.z],
			"scale": [node.scale.x, node.scale.y, node.scale.z],
			"stand_owner": _container_stand_owner(node),
		}
		if node.has_meta("_saved_inventory_owner") and not node.visible:
			entry["inventory_owner"] = str(node.get_meta("_saved_inventory_owner"))
		var parent := node.get_parent()
		while parent is Node3D:
			if parent.has_meta("_saved_inventory_owner") and not parent.visible:
				entry["inventory_parent"] = str(parent.get_meta("_saved_inventory_owner"))
				break
			parent = parent.get_parent()
		if node is Lemonader:
			entry["machine_state"] = _inventory_value(node.machine_state, true)
		# Capture container contents
		if node is FruitBin:
			entry["fruit_amounts"] = _dict_to_arrays(node.fruit_amounts)
		elif node is IngredientBin:
			entry["current_amount"] = node.current_amount
			entry["ingredient_type"] = node.ingredient_type
		elif node is Pitcher:
			entry["fruit_type"] = node.fruit_type
			entry["fruit_count"] = node.fruit_count
			entry["water"] = node.water
			entry["sugar"] = node.sugar
			entry["ice"] = node.ice
			entry["pitcher_state"] = int(node.state)
			entry["cups_poured"] = node.cups_poured
			entry["serving_recipe"] = _serialize_recipe(node.serving_recipe)
		elif node is Cup:
			entry["cup_state"] = int(node.state)
			entry["cup_recipe"] = _serialize_recipe(node.recipe)
			entry["fill_color"] = _color_to_array(node.fill_color)
		elif node is Press:
			entry["fruit_type"] = node.fruit_type
			entry["fruit_count"] = node.fruit_count
		elif node is WaterDispenser:
			entry["water_fillings"] = node.water_fillings
		elif node is CupStack:
			entry["current_count"] = node.current_count
		result.append(entry)
	return result


func is_child_of_player(node: Node, player: Node) -> bool:
	if node == null:
		return false
	var parent := node.get_parent()
	while parent != null:
		if parent == player or parent is Player or parent.is_in_group("ghost"):
			return true
		parent = parent.get_parent()
	return false


## Recipes contain a Color under "color" which doesn't survive JSON —
## encode it as an [r,g,b,a] array when writing to the save file.
func _serialize_recipe(recipe: Dictionary) -> Dictionary:
	var out := recipe.duplicate(true)
	if out.get("color") is Color:
		out["color"] = _color_to_array(out["color"])
	return out


func _deserialize_recipe(data: Dictionary) -> Dictionary:
	var out := data.duplicate(true)
	var col: Variant = out.get("color")
	if col is Array and col.size() >= 4:
		out["color"] = Color(col[0], col[1], col[2], col[3])
	elif col != null and not col is Color:
		out.erase("color")
	return out


func _color_to_array(c: Color) -> Array:
	return [c.r, c.g, c.b, c.a]


func _array_to_color(v: Variant, fallback: Color) -> Color:
	if v is Array and v.size() >= 4:
		return Color(v[0], v[1], v[2], v[3])
	if v is Color:
		return v
	return fallback


func _dict_to_arrays(dict: Dictionary) -> Array:
	var result := []
	for key in dict:
		result.append([key, dict[key]])
	return result


func _arrays_to_dict(arrays: Array) -> Dictionary:
	var result := { }
	for pair in arrays:
		if pair is Array and pair.size() >= 2:
			result[pair[0]] = pair[1]
	return result


func _scan_supply_boxes() -> Array:
	var result := []
	if get_tree() == null or get_tree().current_scene == null:
		return result
	for node in get_tree().get_nodes_in_group("supply_box"):
		if not is_instance_valid(node) or node.is_queued_for_deletion():
			continue
		if node.is_in_group("ghost"):
			continue
		var box := node as SupplyBox
		if box == null or not _stand_owner_is_active(box.stand_owner):
			continue
		result.append(
			{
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
			},
		)
	return result


func get_container_type(node: Node) -> String:
	if node.has_meta("container_type"):
		return node.get_meta("container_type")
	if "container_type" in node:
		return node.container_type
	if node is FruitBin:
		return "fruit_bin"
	if node is IngredientBin:
		var itype: String = node.get("ingredient_type") if "ingredient_type" in node else ""
		match itype:
			"sugar":
				return "sugar_bin"
			"ice":
				return "ice_bin"
			_:
				return "fruit_bin"
	if node is Pitcher:
		return "pitcher"
	if node is Press:
		return "press"
	if node is WaterDispenser:
		return "water_dispenser"
	if node is CupStack:
		return "cup_stack"
	if node is Cup:
		return "cup"
	if node is CupTray:
		return "cup_tray"
	if node is FruitOMatic:
		# Subclass of Lemonader — must be checked first or it serializes
		# as the wrong machine type.
		return "fruitomatic"
	if node is Lemonader:
		return "lemonader"
	var node_script: Script = node.get_script() as Script
	if node_script != null and node_script.resource_path == "res://scripts/objects/workstation.gd":
		return "workstation"
	var n := node.name.to_lower()
	if n.contains("pitcher"):
		return "pitcher"
	if n.contains("press"):
		return "press"
	return ""


func is_world_restore_pending() -> bool:
	return _world_restore_pending


func has_restored_world() -> bool:
	return _world_restore_revision > 0


func _queue_world_restore() -> void:
	if not WorldSync.is_host():
		return
	_world_restore_revision += 1
	if _world_restore_pending:
		return
	_world_restore_pending = true
	call_deferred("_restore_world")


func _restore_world() -> void:
	while true:
		var revision := _world_restore_revision
		_do_respawn()
		await get_tree().process_frame
		if revision == _world_restore_revision:
			break
	_world_restore_pending = false
	world_restore_completed.emit()


func respawn_placed_containers() -> void:
	# Only the host respawns saved containers. Clients will receive them
	# via WorldSync replication.
	if not WorldSync.is_host():
		return
	_queue_world_restore()


func capture_default_containers() -> void:
	# Only capture once. The world scene is persistent (no scene reload
	# between games), so re-capturing on a later game would snapshot a
	# dirty world (containers moved/modified by a previous game).
	# The pristine defaults captured at first scene load are the
	# authoritative starting point for every new game.
	if not _default_container_positions.is_empty():
		return
	_default_container_positions = []
	if get_tree() == null or get_tree().current_scene == null:
		return
	for node in get_tree().get_nodes_in_group("container"):
		if not is_instance_valid(node) or node.is_queued_for_deletion():
			continue
		if node.is_in_group("ghost"):
			continue
		# Authored scene items only — they have owner != null wherever
		# they live (World subtrees or directly under Main). Save-restored
		# objects are add_child()'d at runtime so owner == null; capturing
		# them here would bake a loaded save's layout into every new game.
		if node.owner == null:
			continue
		var ctype := get_container_type(node)
		if ctype == "" or not is_known_container_type(ctype):
			continue
		var entry := {
			"type": ctype,
			"position": [node.global_position.x, node.global_position.y, node.global_position.z],
			"rotation": [node.global_rotation.x, node.global_rotation.y, node.global_rotation.z],
			"scale": [node.scale.x, node.scale.y, node.scale.z],
			"stand_owner": _container_stand_owner(node),
		}
		if node is WaterDispenser:
			entry["water_fillings"] = (node as WaterDispenser).max_fillings
		elif node is CupStack:
			entry["current_count"] = (node as CupStack).starting_count
		elif node is Press:
			entry["fruit_type"] = ""
			entry["fruit_count"] = 0.0
		_default_container_positions.append(entry)


func respawn_default_containers() -> void:
	_pending_container_respawn = _default_container_positions.duplicate(true)
	_queue_world_restore()


func _do_respawn() -> void:
	# Container respawn is host-authoritative — clients receive the world
	# exclusively via WorldSync snapshots. Running this on a client sweeps
	# every owner==null node (i.e. all snapshot-spawned objects, including
	# dispensers) then fails to reclaim the authored nodes it freed in
	# _clear_client_world_objects — permanently deleting them locally.
	if not WorldSync.is_host():
		return
	if get_tree() == null or get_tree().current_scene == null:
		return
	GameLog.log("[SAVE-DIAG] _do_respawn begin, pending=%d" % _pending_container_respawn.size())
	var root := get_tree().current_scene

	# --- Respawn containers ---
	var cdata: Array = _pending_container_respawn
	_pending_container_respawn = []
	# Fall back to pristine defaults when no save data was queued.
	# This happens for a brand-new game: start_new_game() runs before
	# capture_default_containers(), so _default_container_positions is
	# empty at that point and can't be pre-queued. By the time we get
	# here, capture_default_containers() has run, so use the defaults.
	if cdata.is_empty() and not _default_container_positions.is_empty():
		cdata = _default_container_positions.duplicate(true)
	cdata = _active_container_entries(cdata)
	# Free only dynamically-added containers (owner == null). Authored
	# scene objects are never destroyed — respawned entries below claim
	# the matching authored node and restore its state in place. Without
	# this, containers from a previous game persist when the new save has
	# no placed containers (e.g. a brand-new game).
	for node in root.get_tree().get_nodes_in_group("container"):
		var ctype := get_container_type(node)
		GameLog.log(
			"[SAVE-DIAG] container node: '%s' type=%s owner=%s parent=%s"
			% [
				node.name, ctype,
				"authored" if node.owner != null else "dynamic",
				node.get_parent().get_path() if node.get_parent() else "none",
			]
		)
		if ctype != "" and is_known_container_type(ctype) and node.owner == null \
				and not node.is_in_group("fixed_object"):
			node.queue_free()
	# Same for every spawned object — restored items from a previous save
	# aren't in the container sweep's coverage, so a switched save leaked
	# table/press/etc into the next world.
	WorldSync.despawn_all_spawned()
	var _claimed: Array[Node] = []
	var inventory_children: Array = []
	_inventory_sources.clear()
	if not cdata.is_empty():
		for entry in cdata:
			var ctype: String = entry.get("type", "")
			var pos: Array = entry.get("position", [])
			var rot: Array = entry.get("rotation", [])
			var scl: Array = entry.get("scale", [1.0, 1.0, 1.0])
			# Water dispensers are fixed appliances — players can't move them,
			# so a saved position is just a stale scene layout from when the
			# save was created. Respawn them where the scene currently puts
			# them so editor repositioning always wins.
			if ctype == "water_dispenser":
				var scene_entry := _default_container_entry(
					ctype,
					str(entry.get("stand_owner", "")),
				)
				if not scene_entry.is_empty():
					pos = scene_entry.get("position", pos)
					rot = scene_entry.get("rotation", rot)
					scl = scene_entry.get("scale", scl)
			if ctype == "" or pos.size() < 3:
				continue
			# A container at exact world origin is always a bug artifact
			# (e.g. a raycast-miss placement saved as Vector3.ZERO), never a
			# real spot on a stand — skip it instead of spawning it sunken
			# into the ground.
			if pos[0] == 0.0 and pos[1] == 0.0 and pos[2] == 0.0:
				continue
			# Reuse an authored scene object of this type when one is
			# unclaimed — the sweep above never frees authored nodes, and
			# reusing them keeps scene wiring/references intact. Extra
			# entries beyond the authored count spawn fresh instances.
			var instance: Node = _claim_authored_container(
				ctype, str(entry.get("stand_owner", "")), _claimed
			)
			var spawned := instance == null
			if spawned:
				var scene: PackedScene = _get_container_scene(ctype)
				if scene == null:
					continue
				instance = scene.instantiate()
			GameLog.log(
				"[SAVE-DIAG] respawn %s type=%s pos=%s"
				% ["spawn" if spawned else "reuse", ctype, str(pos)]
			)
			if instance is Lemonader:
				instance.machine_state = _inventory_value(
					entry.get("machine_state", instance.machine_state), false,
				)
			# Set state BEFORE add_child so _ready() sees correct values
			if instance is CupStack:
				instance.starting_count = entry.get("current_count", instance.starting_count)
			if instance is WaterDispenser:
				instance.water_fillings = entry.get("water_fillings", instance.water_fillings)
				# Reused authored nodes already ran _ready() — the fill
				# visual must be re-driven or it keeps the stale level.
				instance.call_deferred("_update_water_visual")
			if instance is Press:
				instance.fruit_type = entry.get("fruit_type", "")
				instance.fruit_count = entry.get("fruit_count", 0.0)
			# Restore stand ownership.
			if "stand_owner" in instance:
				instance.stand_owner = entry.get("stand_owner", "")
			if spawned:
				if scl.size() >= 3:
					instance.scale = Vector3(scl[0], scl[1], scl[2])
				root.add_child(instance)
				instance.global_position = Vector3(pos[0], pos[1], pos[2])
				instance.global_rotation = Vector3(
					rot[0] if rot.size() > 0 else 0.0,
					rot[1] if rot.size() > 1 else 0.0,
					rot[2] if rot.size() > 2 else 0.0,
				)
				instance.add_to_group("container")

			var inventory_owner: String = str(entry.get("inventory_owner", ""))
			if inventory_owner != "":
				instance.set_meta("_saved_inventory_owner", inventory_owner)
				_inventory_sources[inventory_owner] = instance
			elif instance.has_meta("_saved_inventory_owner"):
				instance.remove_meta("_saved_inventory_owner")
				instance.visible = true
			if entry.has("inventory_parent"):
				inventory_children.append([instance, str(entry.inventory_parent)])

			# Restore container contents
			if instance is FruitBin:
				var fa: Array = entry.get("fruit_amounts", [])
				instance.fruit_amounts.clear()
				for pair in fa:
					if pair is Array and pair.size() >= 2:
						instance.fruit_amounts[pair[0]] = pair[1]
				instance.update_display()
			elif instance is IngredientBin:
				instance.current_amount = entry.get("current_amount", 0.0)
				var itype: String = entry.get("ingredient_type", "")
				if itype != "":
					instance.ingredient_type = itype
				instance.update_display()
			elif instance is Pitcher:
				instance.fruit_type = entry.get("fruit_type", "")
				instance.fruit_count = entry.get("fruit_count", 0.0)
				instance.water = entry.get("water", 0.0)
				instance.sugar = entry.get("sugar", 0.0)
				instance.ice = entry.get("ice", 0.0)
				instance.cups_poured = entry.get("cups_poured", 0)
				instance.state = entry.get("pitcher_state", 0) as Pitcher.PitcherState
				instance.serving_recipe = _deserialize_recipe(entry.get("serving_recipe", { }))
				instance.add_to_group("pitcher")
				instance.set_pitcher_visible(true)
				instance.sync_fill_display()
				instance.update_liquid_color()
				instance.call_deferred("update_label")
				EventBus.pitcher_state_changed.emit(int(instance.state))
			elif instance is Cup:
				(
					instance as Cup
				).restore_state(
					int(entry.get("cup_state", 0)),
					_deserialize_recipe(entry.get("cup_recipe", { })),
					_array_to_color(entry.get("fill_color"), (instance as Cup).fill_color),
				)
			else:
				if "starting_amount" in instance:
					instance.starting_amount = 0.0
				if "starting_count" in instance:
					instance.starting_count = 0

		for link in inventory_children:
			var source: Node = _inventory_sources.get(link[1])
			if is_instance_valid(source):
				link[0].reparent(source, true)
		for source in _inventory_sources.values():
			source.visible = false
			for shape in source.find_children("*", "CollisionShape3D", true, false):
				shape.disabled = true

		# Link pitchers to presses/water dispensers based on proximity to snap points
		for container in root.get_tree().get_nodes_in_group("container"):
			if not is_instance_valid(container) or container.is_queued_for_deletion():
				continue
			var snap_pos: Vector3 = Vector3.ZERO
			if container is Press:
				snap_pos = (container as Press).get_snap_global_position()
			elif container is WaterDispenser:
				snap_pos = (container as WaterDispenser).get_snap_global_position()
			else:
				continue
			for pitcher in root.get_tree().get_nodes_in_group("pitcher"):
				if (
					not is_instance_valid(pitcher)
					or pitcher.is_queued_for_deletion()
					or not (pitcher is Pitcher)
				):
					continue
				if pitcher.global_position.is_equal_approx(snap_pos):
					if container is Press:
						(container as Press).snap_pitcher(pitcher as Pitcher)
					elif container is WaterDispenser:
						(container as WaterDispenser).snap_pitcher(pitcher as Pitcher)
					break

	# Editor height tweaks (workstation/counter collision drops) strand
	# previously-saved items in midair because positions restore absolutely.
	# Settle them back onto their surfaces once physics is ready — driven
	# from _process so it survives whatever timing state the load is in.
	# Multiple restore passes can run back-to-back (default layout, then
	# the loaded save) — re-arming resets the countdown so the settle
	# only fires after the LAST respawn.
	_settle_pending = true
	_settle_armed_frame = Engine.get_process_frames()
	GameLog.log("[SAVE-DIAG] settle: armed")

	# --- Respawn supply boxes ---
	var sdata: Array = _active_container_entries(_pending_supply_box_respawn)
	_pending_supply_box_respawn = []
	# Always remove existing supply boxes so the world is reset cleanly.
	for node in root.get_tree().get_nodes_in_group("supply_box"):
		node.queue_free()
	if not sdata.is_empty():
		for entry in sdata:
			var pos: Array = entry.get("position", [])
			var rot: Array = entry.get("rotation", [])
			var scl: Array = entry.get("scale", [1.0, 1.0, 1.0])
			if pos.size() < 3:
				continue
			if pos[0] == 0.0 and pos[1] == 0.0 and pos[2] == 0.0:
				continue
			if not WorldSync.is_host():
				continue
			var box: SupplyBox = SUPPLY_BOX_SCENE.instantiate()
			# Set properties BEFORE add_child so _ready() uses correct values
			box.ingredient_type = entry.get("ingredient_type", "lemon")
			box.quantity = entry.get("quantity", 10.0)
			box.is_equipment = entry.get("is_equipment", false)
			box.equipment_type = entry.get("equipment_type", "")
			box.is_trash_box = bool(entry.get("is_trash_box", false))
			box.trash_value = float(entry.get("trash_value", 0.0))
			box.trash_type = str(entry.get("trash_type", "empty_box"))
			box.stand_owner = entry.get("stand_owner", "")
			root.add_child(box)
			box.global_position = Vector3(pos[0], pos[1], pos[2])
			box.global_rotation = Vector3(
				rot[0] if rot.size() > 0 else 0.0,
				rot[1] if rot.size() > 1 else 0.0,
				rot[2] if rot.size() > 2 else 0.0,
			)
			if scl.size() >= 3:
				box.scale = Vector3(scl[0], scl[1], scl[2])
			box.add_to_group("supply_box")


## Drops restored containers straight down onto whatever supports them.
## Items were saved resting on surfaces; when an editor edit lowers that
## surface's collision, the absolute-position restore leaves them floating.
## A shape-cast measures exact free fall distance, so correctly-resting
## items (already in contact) don't move at all.
func _settle_resting_containers(root: Node) -> void:
	GameLog.log("[SAVE-DIAG] settle: entered")
	var tree := root.get_tree()
	if tree == null:
		GameLog.log("[SAVE-DIAG] settle: no tree, aborting")
		return
	# Physics space must be flushed before shape queries work.
	await tree.physics_frame
	await tree.physics_frame
	GameLog.log("[SAVE-DIAG] settle: physics ready, scanning")
	var dispensers: Array[Vector3] = []
	for node in tree.get_nodes_in_group("container"):
		if node is WaterDispenser:
			dispensers.append((node as WaterDispenser).get_snap_global_position())
	var total := 0
	var skip_reasons: Dictionary = {}
	var dropped := 0
	# Authored objects that rest on editable surfaces (the open/closed sign
	# on the stand counter) aren't save-restored containers, but they strand
	# the same way when a collision is lowered — scan them too.
	var scan_nodes: Array = tree.get_nodes_in_group("container")
	for extra in tree.get_nodes_in_group("settleable"):
		if not scan_nodes.has(extra):
			scan_nodes.append(extra)
	for node in scan_nodes:
		total += 1
		var reason := ""
		if not (node is Node3D) or not node.visible:
			reason = "not-node3d-or-hidden"
		elif node is WaterDispenser or node is Workstation:
			reason = "is-surface-or-fixed"
		elif node.is_in_group("fixed_object"):
			reason = "fixed-object"
		elif node.get_parent() != root and not node.is_in_group("settleable") and not (node.get_parent() is Node3D and (node.get_parent() as Node3D).is_in_group("placement_surface")):
			reason = "parented-away:" + str(node.get_parent())
		if reason != "":
			skip_reasons[reason] = int(skip_reasons.get(reason, 0)) + 1
			continue
		# Pitchers docked in water dispensers hover by design — skip them.
		if node is Pitcher:
			var docked := false
			for snap_pos in dispensers:
				if (node as Node3D).global_position.distance_to(snap_pos) < 0.08:
					docked = true
					break
			if docked:
				continue
		var n3d := node as Node3D
		var shapes := n3d.find_children("*", "CollisionShape3D", true, false)
		var shape_node: CollisionShape3D = null
		for sh in shapes:
			if not (sh as CollisionShape3D).disabled and (sh as CollisionShape3D).shape != null:
				shape_node = sh
				break
		if shape_node == null:
			skip_reasons["no-shape"] = int(skip_reasons.get("no-shape", 0)) + 1
			continue
		var space := n3d.get_world_3d().direct_space_state
		if space == null:
			skip_reasons["no-space"] = int(skip_reasons.get("no-space", 0)) + 1
			continue
		# Godot scales the query motion by the shape transform's scale —
		# container scales run 0.03-0.1, so an uncompensated 0.45m motion
		# effectively casts mere centimeters and finds nothing. Dividing
		# the motion by the scale restores the intended world-space sweep;
		# the returned fraction then maps back onto exactly 0.45m.
		var shape_scale: float = shape_node.global_transform.basis.get_scale().y
		if shape_scale < 0.0001:
			skip_reasons["zero-scale"] = int(skip_reasons.get("zero-scale", 0)) + 1
			continue
		var query := PhysicsShapeQueryParameters3D.new()
		query.shape = shape_node.shape
		query.transform = shape_node.global_transform
		query.motion = Vector3(0.0, -0.45 / shape_scale, 0.0)
		query.collision_mask = 1 | 8
		var exclude: Array[RID] = []
		if n3d is CollisionObject3D:
			exclude.append((n3d as CollisionObject3D).get_rid())
		# The collision bodies live on children (e.g. pitcher's Physics
		# StaticBody3D) — exclude them all or the shape starts overlapping
		# its own body.
		for body in n3d.find_children("*", "CollisionObject3D", true, false):
			exclude.append((body as CollisionObject3D).get_rid())
		query.exclude = exclude
		var result := space.cast_motion(query)
		if result.size() < 2:
			continue
		var safe_fraction: float = result[0]
		var drop := safe_fraction * 0.45
		# Already resting (contact within a centimeter) or no support in
		# range at all — either way leave the item untouched.
		if drop < 0.01 or safe_fraction >= 0.999:
			var key := "resting" if drop < 0.01 else "no-support"
			skip_reasons[key] = int(skip_reasons.get(key, 0)) + 1
			continue
		dropped += 1
		# Back off a hair so the item settles in contact, not intersecting.
		n3d.global_position.y -= maxf(drop - 0.005, 0.0)
		GameLog.log(
			"[SAVE-DIAG] settle %s dropped %.3f" % [n3d.name, drop],
		)
	GameLog.log(
		"[SAVE-DIAG] settle summary: total=%d dropped=%d skips=%s driver=%s" % [
			total, dropped, str(skip_reasons),
			RenderingServer.get_current_rendering_driver_name(),
		],
	)


func _process(_delta: float) -> void:
	if _settle_pending and Engine.get_process_frames() - _settle_armed_frame >= 10:
		_settle_pending = false
		if get_tree() != null and get_tree().current_scene != null:
			_settle_resting_containers(get_tree().current_scene)


func _on_game_saved() -> void:
	save_game()


func has_default_container_snapshot() -> bool:
	return not _default_container_positions.is_empty()


func _on_game_reset() -> void:
	delete_save()
	clear_street_trash()


func clear_street_trash() -> void:
	var tree := get_tree()
	if tree == null:
		return
	for node in tree.get_nodes_in_group("trash_item"):
		if is_instance_valid(node):
			node.queue_free()
