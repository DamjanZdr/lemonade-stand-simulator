extends Interactable
## Interactive recipe blackboard. Uses scene-placed Label3D nodes.

const EMPTY_VALUE := "?"

@export var columns: int = 2
@export var click_collider_size: Vector3 = Vector3(0.9, 0.45, 0.05)

@onready var board_camera: Camera3D = $Camera3D
@onready var _stand: StandUnit = get_parent() as StandUnit

var _label_nodes: Array[Label3D] = []
var _label_data: Array[Dictionary] = []
var _label_index := -1
var _field_index := 0 # 0 = primary, 1 = sugar
var _edit_buffer := ""
## The player currently editing recipes on this board. Stored so we
## can release THEM from focus when editing ends — not just whichever
## player happens to be first in the "player" group (which in MP
## would often be the wrong one).
var _editing_player: Player = null
## True while _editing_player was assigned for the current edit. A freed
## Player compares equal to null, so this is what tells "never had one"
## apart from "editor left mid-edit".
var _edit_has_player := false


func _process(_delta: float) -> void:
	# The editor disconnected / the session ended mid-edit: without this the
	# board stays in edit mode and interact() refuses everyone forever.
	if _label_index >= 0 and _edit_has_player and not is_instance_valid(_editing_player):
		_reset_edit_state()


## Drop edit mode without committing or touching any player's focus.
func _reset_edit_state() -> void:
	_label_index = -1
	_field_index = 0
	_edit_buffer = ""
	_editing_player = null
	_edit_has_player = false
	_refresh_all_labels()


func _ready() -> void:
	_scan_labels()
	_refresh_all_labels()
	EventBus.upgrade_purchased.connect(_on_upgrade_purchased)
	# Listen to THIS STAND's recipe changes so rival stands' recipes don't
	# leak onto this board. Fall back to the global event only in test scenes
	# that aren't parented to a StandUnit.
	if _stand != null:
		_stand.recipe_changed.connect(_on_recipe_changed)
	else:
		EventBus.recipe_changed.connect(_on_recipe_changed)
	EventBus.game_reset.connect(_on_game_reset)
	# Refresh when onboarding progress changes so the golden "perfect
	# recipe" check-mark appears the moment discovery lands — previously
	# labels only repainted when the board itself was edited.
	OnboardingManager.stand_progress_changed.connect(_on_stand_progress_changed)
	# "Fruit"/"Sugar" prefixes are baked into _label_data at scan time —
	# re-translate them when the locale changes or they stay frozen.
	SettingsManager.language_changed.connect(_on_language_changed)
	# Assign stand ownership based on parent StandUnit so rival players can't
	# edit this stand's recipes.
	if _stand != null:
		stand_owner = _stand.name


func get_hint(_player: Node) -> String:
	if _label_index >= 0:
		return "Blackboard | Enter: next / Esc: cancel"
	return "Blackboard | LMB: edit recipes"


func interact(_player: Node) -> void:
	if _label_index >= 0:
		return
	var p := _player as Player
	if p == null:
		return
	# Only this stand's players can edit its recipe board.
	if not can_player_use(p):
		return
	if p.is_multiplayer_authority() and board_camera != null:
		_editing_player = p
		_edit_has_player = true
		p.enter_priceboard_focus(board_camera.global_transform)
	_start_edit(0, 0)


## Populate _label_data value1/value2 from the nearest stand's current
## recipes so the board doesn't reset to "?" every time it's opened.
func _sync_label_values_from_stand() -> void:
	var stand := _find_nearest_stand()
	for i in range(_label_data.size()):
		var data: Dictionary = _label_data[i]
		var label_name: String = data.get("name", "").to_lower()
		if label_name == "ice":
			if stand != null:
				var c_val: float = stand.ice_degrees_per_scoop
				data["value1"] = str(int(c_val))
				data["value2"] = str(int(c_val * 1.8))
			else:
				data["value1"] = ""
				data["value2"] = ""
			continue
		if label_name == "" or not label_name in StandUnit.FRUIT_TYPES:
			data["value1"] = ""
			data["value2"] = ""
			continue
		if stand != null:
			var recipe: Dictionary = stand.get_recipe(label_name)
			# Unconfigured recipes are {} — keep "?" instead of showing 0.
			data["value1"] = "" if recipe.is_empty() else str(int(recipe.get("fruit_count", 0)))
			data["value2"] = "" if recipe.is_empty() else str(int(recipe.get("sugar", 0)))
		else:
			data["value1"] = ""
			data["value2"] = ""


func _input(event: InputEvent) -> void:
	if _label_index < 0:
		return
	# Only the editing peer should process blackboard keystrokes.
	if _editing_player == null or not is_instance_valid(_editing_player) \
			or not _editing_player.is_multiplayer_authority():
		return
	if not event is InputEventKey or not event.pressed or event.echo:
		return

	var key: int = event.keycode
	var handled := true

	match key:
		KEY_ENTER, KEY_KP_ENTER:
			_confirm_and_next()
		KEY_ESCAPE:
			_finish_edit()
		KEY_BACKSPACE:
			# Only edits the typing buffer. Clearing the stored value showed
			# "?" while the stand kept the old recipe (an empty field can't
			# be applied), so the board no longer matched what gets mixed.
			if _edit_buffer.length() > 0:
				_edit_buffer = _edit_buffer.substr(0, _edit_buffer.length() - 1)
			_refresh_label(_label_index)
		KEY_0, KEY_KP_0:
			_append_char("0")
		KEY_1, KEY_KP_1:
			_append_char("1")
		KEY_2, KEY_KP_2:
			_append_char("2")
		KEY_3, KEY_KP_3:
			_append_char("3")
		KEY_4, KEY_KP_4:
			_append_char("4")
		KEY_5, KEY_KP_5:
			_append_char("5")
		KEY_6, KEY_KP_6:
			_append_char("6")
		KEY_7, KEY_KP_7:
			_append_char("7")
		KEY_8, KEY_KP_8:
			_append_char("8")
		KEY_9, KEY_KP_9:
			_append_char("9")
		KEY_LEFT, KEY_A:
			_move_horizontal(-1)
		KEY_RIGHT, KEY_D:
			_move_horizontal(1)
		KEY_UP, KEY_W:
			_move_vertical(-1)
		KEY_DOWN, KEY_S:
			_move_vertical(1)
		_:
			handled = false

	if handled:
		get_viewport().set_input_as_handled()


func _scan_labels() -> void:
	_label_nodes.clear()
	_label_data.clear()
	for child in find_children("*", "Label3D"):
		var label := child as Label3D
		if label.name.ends_with("Locked"):
			continue
		if label.text.find(EMPTY_VALUE) < 0:
			continue
		var fruit_id := label.name.to_lower()
		# Ice has been moved off the recipe board; hide its title/label.
		if fruit_id == "ice":
			label.visible = false
			var ice_title := label.get_parent() as Label3D
			if ice_title != null:
				ice_title.visible = false
			continue
		var is_locked := (
			fruit_id in StandUnit.FRUIT_TYPES
			and (_stand == null or not _stand.is_fruit_unlocked(fruit_id))
		)
		_label_nodes.append(label)
		var lines := label.text.split("\n")
		var prefix1 := tr("Fruit") + "  ->  "
		var prefix2 := tr("Sugar") + " ->  "
		_label_data.append(
			{
				"name": label.name,
				"prefix1": prefix1,
				"prefix2": prefix2,
				"value1": "",
				"value2": "",
				"locked": is_locked,
			}
		)
		if fruit_id in StandUnit.FRUIT_TYPES:
			var parent_title := label.get_parent() as Label3D
			if parent_title != null:
				var locked_lbl := parent_title.get_node_or_null(label.name + "Locked") as Label3D
				if locked_lbl != null:
					locked_lbl.visible = is_locked
		_add_click_area(label, _label_nodes.size() - 1)


func _extract_prefix(line: String) -> String:
	var idx := line.find(EMPTY_VALUE)
	if idx < 0:
		return line
	return line.substr(0, idx)


func _add_click_area(label: Label3D, index: int) -> void:
	var area := Area3D.new()
	area.name = label.name + "Area"
	area.input_ray_pickable = true
	add_child(area)
	area.global_position = label.global_position
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = click_collider_size
	shape.shape = box
	area.add_child(shape)
	area.input_event.connect(_on_label_clicked.bind(index))


func _refresh_all_labels() -> void:
	for i in range(_label_nodes.size()):
		_refresh_label(i)


func _refresh_label(index: int) -> void:
	var label: Label3D = _label_nodes[index]
	var data: Dictionary = _label_data[index]
	if data.get("locked", false):
		label.text = ""
		return
	var stand := _find_nearest_stand()
	var fruit_id: String = data.get("name", "").to_lower()
	var is_perfect := false
	if stand != null and fruit_id in StandUnit.FRUIT_TYPES:
		var found: Dictionary = stand.onboarding_progress.get("discovered_recipes", { }).get(
			fruit_id,
			{ },
		)
		var shown := {
			"fruit_count": float(data.value1) if str(data.value1).is_valid_float() else -1.0,
			"sugar": float(data.value2) if str(data.value2).is_valid_float() else -1.0,
		}
		is_perfect = not found.is_empty() and shown == found
	var line1 := _build_line(data["prefix1"], data["value1"], 0, index, is_perfect)
	var line2 := _build_line(data["prefix2"], data["value2"], 1, index, is_perfect)
	label.text = line1 + "\n" + line2
	label.modulate = Press.FRUIT_COLORS.get(fruit_id, Color.WHITE) if is_perfect else Color.WHITE


func _build_line(
	prefix: String,
	value: String,
	field: int,
	index: int,
	is_perfect: bool = false,
) -> String:
	var data: Dictionary = _label_data[index]
	if data.get("locked", false):
		return prefix + tr("Locked")
	var is_active := index == _label_index and field == _field_index
	var display := value if value != "" else EMPTY_VALUE
	var line := ""
	if is_active:
		if _edit_buffer == "":
			line = "> " + prefix + display
		else:
			line = "> " + prefix + _edit_buffer
	else:
		line = prefix + display
	if is_perfect:
		line = "✓ " + line
	return line


func _start_edit(label_idx: int, field_idx: int) -> void:
	if _label_data[label_idx].get("locked", false):
		var next := _next_editable_index(label_idx, 1)
		if next < 0:
			_apply_and_finish_edit()
			return
		label_idx = next
	_label_index = label_idx
	_field_index = field_idx
	_edit_buffer = ""
	_refresh_all_labels()


func _confirm_and_next() -> void:
	_store_buffer()
	if _field_index == 0:
		# For ice, apply immediately after the first field (Celsius OR
		# Fahrenheit) and auto-convert the other. The user should not
		# have to fill both fields.
		var data: Dictionary = _label_data[_label_index]
		if data.get("name", "").to_lower() == "ice":
			_apply_current_fruit_recipe()
		_start_edit(_label_index, 1)
	else:
		# Apply the recipe for the current fruit immediately when both
		# fields are filled, rather than requiring the user to tab through
		# ALL fruits before any recipe is applied. This was the root cause
		# of the recipe-board onboarding task never completing: the user
		# edited lemon's values, pressed Enter, and the cursor moved to
		# the next fruit (strawberry) instead of applying the recipe.
		_apply_current_fruit_recipe()
		var next_idx := _next_editable_index(_label_index, 1)
		if next_idx < 0:
			_apply_and_finish_edit()
		else:
			_start_edit(next_idx, 0)


## Apply the recipe for the currently-edited fruit only. Called after
## both fields (fruit_count and sugar) have been entered.
func _apply_current_fruit_recipe() -> void:
	var stand := _find_nearest_stand()
	if stand == null:
		return
	if _label_index < 0 or _label_index >= _label_data.size():
		return
	var data: Dictionary = _label_data[_label_index]
	if data.get("locked", false):
		return
	var label_name: String = data.get("name", "").to_lower()
	var v1: String = data.get("value1", "")
	var v2: String = data.get("value2", "")
	if v1 == "" and v2 == "":
		return
	if label_name == "ice":
		_apply_ice_to_stand(stand, v1, v2, _field_index == 1)
		return
	if label_name == "" or not label_name in StandUnit.FRUIT_TYPES:
		return
	var recipe := stand.get_recipe(label_name).duplicate()
	if v1 != "" and v1.is_valid_float():
		recipe["fruit_count"] = float(v1)
	if v2 != "" and v2.is_valid_float():
		recipe["sugar"] = float(v2)
	stand.request_set_recipe(label_name, recipe)


func _move_horizontal(direction: int) -> void:
	_store_buffer()
	var row := int(_label_index / columns)
	var col := int(_label_index % columns)
	col = wrapi(col + direction, 0, columns)
	var new_index := row * columns + col
	if new_index < _label_nodes.size():
		_start_edit(new_index, _field_index)


func _move_vertical(direction: int) -> void:
	_store_buffer()
	var rows := int(_label_nodes.size() / columns)
	if _field_index == 0:
		if direction < 0:
			var row := int(_label_index / columns)
			var col := int(_label_index % columns)
			row = wrapi(row - 1, 0, rows)
			var new_index := row * columns + col
			if new_index < _label_nodes.size():
				_start_edit(new_index, 1)
		else:
			_start_edit(_label_index, 1)
	else:
		if direction > 0:
			var row := int(_label_index / columns)
			var col := int(_label_index % columns)
			row = wrapi(row + 1, 0, rows)
			var new_index := row * columns + col
			if new_index < _label_nodes.size():
				_start_edit(new_index, 0)
		else:
			_start_edit(_label_index, 0)


func _store_buffer() -> void:
	if _label_index < 0:
		return
	if _edit_buffer == "":
		return
	var key := "value%d" % (_field_index + 1)
	# Don't spam the host if the value hasn't changed.
	if _label_data[_label_index].get(key, "") == _edit_buffer:
		return
	_label_data[_label_index][key] = _edit_buffer
	# Apply the field the moment it is left (arrow key, click, Enter, Esc),
	# so the player does not have to press Enter explicitly on the last value.
	_apply_current_fruit_recipe()


func _append_char(c: String) -> void:
	# Append like PriceBoard does — typing commits on Enter/navigation,
	# not per keystroke (the old version replaced the buffer and
	# auto-confirmed, making two-digit values impossible to type).
	if _label_index < 0:
		return
	# Ice fields are temperatures (two digits, e.g. 45°/99°F); fruit and
	# sugar counts are single digits.
	var cap := 2 if _label_data[_label_index].get("name", "").to_lower() == "ice" else 1
	if _edit_buffer.length() >= cap:
		return
	_edit_buffer += c
	_refresh_label(_label_index)


func _on_label_clicked(
	_camera: Node,
	event: InputEvent,
	_pos: Vector3,
	_normal: Vector3,
	_shape: int,
	index: int,
) -> void:
	if _label_index < 0:
		return
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
		_store_buffer()
		_start_edit(index, 0)


func _finish_edit() -> void:
	_store_buffer() # Commit any pending field before exiting.
	_label_index = -1
	_field_index = 0
	_edit_buffer = ""
	_refresh_all_labels()
	if _editing_player != null and is_instance_valid(_editing_player):
		_editing_player.exit_priceboard_focus()
	_editing_player = null
	_edit_has_player = false


## Finish editing and apply the entered recipe values to the stand.
func _apply_and_finish_edit() -> void:
	_store_buffer()
	_apply_recipes_to_stand()
	_finish_edit()


## Send all edited recipe values to the nearest stand via RPC so
## the host and all clients see the same recipes.
func _apply_recipes_to_stand() -> void:
	var stand := _find_nearest_stand()
	if stand == null:
		return
	for i in range(_label_data.size()):
		var data: Dictionary = _label_data[i]
		if data.get("locked", false):
			continue
		var label_name: String = data.get("name", "").to_lower()
		var v1: String = data.get("value1", "")
		var v2: String = data.get("value2", "")
		if v1 == "" and v2 == "":
			continue
		if label_name == "ice":
			_apply_ice_to_stand(stand, v1, v2)
			continue
		if label_name == "" or not label_name in StandUnit.FRUIT_TYPES:
			continue
		# Build recipe from current GameState values, then override
		# with the edited fields. The request is sent to the host, which
		# applies it and broadcasts the authoritative state; GameState
		# is updated by StandUnit.set_recipe on the host and by _apply_state
		# on clients, so we don't duplicate the write here.
		var recipe := stand.get_recipe(label_name).duplicate()
		if v1 != "" and v1.is_valid_float():
			recipe["fruit_count"] = float(v1)
		if v2 != "" and v2.is_valid_float():
			recipe["sugar"] = float(v2)
		stand.request_set_recipe(label_name, recipe)


## Apply ice degrees to the stand. v1 is Celsius, v2 is Fahrenheit.
## prefer_fahrenheit is true when the F field was the one just edited —
## otherwise Celsius would always win (it auto-fills on first edit, so
## it's never empty on later edits) and the typed F value would snap
## back to C×1.8. Auto-fills the OTHER unit with the converted value.
func _apply_ice_to_stand(
	stand: StandUnit,
	v1: String,
	v2: String,
	prefer_fahrenheit: bool = false,
) -> void:
	var c_val: float = -1.0
	if prefer_fahrenheit and v2 != "" and v2.is_valid_float():
		c_val = float(v2) / 1.8
	elif v1 != "" and v1.is_valid_float():
		c_val = float(v1)
	elif v2 != "" and v2.is_valid_float():
		c_val = float(v2) / 1.8
	if c_val < 0.0:
		return
	stand.request_set_ice_degrees(c_val)
	# Auto-convert and fill the other field
	if _label_index >= 0 and _label_index < _label_data.size():
		var data: Dictionary = _label_data[_label_index]
		if prefer_fahrenheit:
			data["value1"] = str(int(c_val))
		else:
			data["value2"] = str(int(c_val * 1.8))
		_refresh_label(_label_index)


## Find the StandUnit this blackboard belongs to. We already know our
## parent from _ready, so prefer that. Only fall back to distance search
## if the parent wasn't a StandUnit (e.g., a dev/test scene layout).
func _find_nearest_stand() -> StandUnit:
	if _stand != null and is_instance_valid(_stand):
		return _stand
	var best: StandUnit = null
	var best_dist := INF
	for node in get_tree().get_nodes_in_group("stand"):
		var s := node as StandUnit
		if s == null or not is_instance_valid(s):
			continue
		var d := global_position.distance_squared_to(s.global_position)
		if d < best_dist:
			best_dist = d
			best = s
	return best


func _next_editable_index(from: int, direction: int) -> int:
	var count := _label_nodes.size()
	var idx := from
	for _i in range(count):
		idx = wrapi(idx + direction, 0, count)
		if not _label_data[idx].get("locked", false):
			return idx
	return -1


func _on_upgrade_purchased(_upgrade: int, _cost: float) -> void:
	_reevaluate_locked()
	_refresh_all_labels()


## Re-check fruit unlocks against the stand's current claimed tiers.
## Unlocks arrive via stand_progress_changed (tier claims, state pushes)
## — the locked flag/labels must follow or a freshly unlocked fruit keeps
## showing its "Locked" overlay and stays uneditable.
func _reevaluate_locked() -> void:
	for i in range(_label_data.size()):
		var data: Dictionary = _label_data[i]
		var fruit_id: String = data.get("name", "").to_lower()
		if fruit_id in StandUnit.FRUIT_TYPES:
			var was_locked: bool = data.get("locked", false)
			var now_locked := _stand == null or not _stand.is_fruit_unlocked(fruit_id)
			data["locked"] = now_locked
			if was_locked != now_locked:
				var label: Label3D = _label_nodes[i]
				var parent_title := label.get_parent() as Label3D
				if parent_title != null:
					var locked_name := label.name + "Locked"
					var locked_lbl := parent_title.get_node_or_null(locked_name) as Label3D
					if locked_lbl != null:
						locked_lbl.visible = now_locked


func _on_game_reset() -> void:
	for data in _label_data:
		data["value1"] = ""
		data["value2"] = ""
	# A reset mid-edit must also leave edit mode, or the board stays locked.
	if _label_index >= 0 and is_instance_valid(_editing_player):
		_editing_player.exit_priceboard_focus()
	_reset_edit_state()


func _on_stand_progress_changed(stand: StandUnit, _progress: Dictionary) -> void:
	if stand != _find_nearest_stand():
		return
	_reevaluate_locked()
	_refresh_all_labels()


func _on_language_changed() -> void:
	for data in _label_data:
		data["prefix1"] = tr("Fruit") + "  ->  "
		data["prefix2"] = tr("Sugar") + " ->  "
	_refresh_all_labels()


func _on_recipe_changed(fruit_type: String, recipe: Dictionary) -> void:
	if recipe.is_empty():
		return
	for i in range(_label_data.size()):
		var data: Dictionary = _label_data[i]
		var fruit_id: String = data.get("name", "").to_lower()
		if fruit_id != fruit_type:
			continue
		# Update both recipe fields on the blackboard labels so all
		# players see the same values.
		if recipe.has("fruit_count"):
			data["value1"] = str(int(recipe["fruit_count"]))
		if recipe.has("sugar"):
			data["value2"] = str(int(recipe["sugar"]))
		break
	_refresh_all_labels()
