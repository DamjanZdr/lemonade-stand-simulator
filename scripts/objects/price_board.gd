extends Interactable
## Interactive price board. LMB opens a screen UI where each fruit price can be edited.

const FRUIT_LABELS: Dictionary = {
	"lemon": "Lemon",
	"raspberry": "Raspberry",
	"strawberry": "Strawberry",
	"blueberry": "Blueberry",
	"peach": "Peach",
	"watermelon": "Watermelon",
}

@onready var label_3d: Label3D = $Label3D
@onready var board_camera: Camera3D = $Camera3D
## PriceBoard is a direct child of its StandUnit in the scene, so this is
## the stand whose prices this board displays/edits — no extra wiring
## needed from main.gd.
@onready var _stand: StandUnit = get_parent() as StandUnit

var _editing_index := -1
var _edit_buffer := ""

## The player who is currently editing prices on this board. Stored so we
## can release THEM from priceboard focus when editing ends — not just
## whichever player happens to be first in the "player" group (which in
## multiplayer would often be the wrong one).
var _editing_player: Player = null


func _ready() -> void:
	_setup_prices_label()
	if _stand:
		_stand.price_changed.connect(_on_price_changed)
		# Assign stand ownership based on parent StandUnit.
		stand_owner = _stand.name
	EventBus.upgrade_purchased.connect(_on_upgrade_purchased)
	# Fruit unlocks arrive as progress changes, not price changes —
	# without this the board only showed a newly unlocked fruit's row
	# after the player happened to interact with it.
	OnboardingManager.stand_progress_changed.connect(_on_stand_progress_changed)
	# Defer: children _ready() before their parent StandUnit, so prices
	# aren't populated yet and get_price() would hit the 1.50 fallback.
	call_deferred("_refresh_label")


func get_hint(_player: Node) -> String:
	if _editing_index >= 0:
		return "Price Board | Type price, Enter: next, Esc: save & close"
	return "Price Board | LMB: edit prices"


func interact(_player: Node) -> void:
	if _editing_index < 0:
		var p := _player as Player
		if p == null:
			return
		# Only the stand that owns this board can edit it.
		if not can_player_use(p):
			return
		if board_camera != null:
			_editing_player = p
			p.enter_priceboard_focus(board_camera.global_transform)
		_start_edit()


func _input(event: InputEvent) -> void:
	if _editing_index < 0:
		return
	if not event is InputEventKey or not event.pressed or event.echo:
		return

	var key: int = event.keycode
	var handled := true

	if key == KEY_ENTER or key == KEY_KP_ENTER:
		_confirm_and_next()
	elif key == KEY_ESCAPE:
		_cancel_edit()
	elif key == KEY_BACKSPACE:
		if _edit_buffer.length() > 1:
			_edit_buffer = _edit_buffer.substr(0, _edit_buffer.length() - 1)
		else:
			_edit_buffer = ""
		_commit_current_price()
		_refresh_label()
	elif key == KEY_0 or key == KEY_KP_0:
		_append_char("0")
	elif key == KEY_1 or key == KEY_KP_1:
		_append_char("1")
	elif key == KEY_2 or key == KEY_KP_2:
		_append_char("2")
	elif key == KEY_3 or key == KEY_KP_3:
		_append_char("3")
	elif key == KEY_4 or key == KEY_KP_4:
		_append_char("4")
	elif key == KEY_5 or key == KEY_KP_5:
		_append_char("5")
	elif key == KEY_6 or key == KEY_KP_6:
		_append_char("6")
	elif key == KEY_7 or key == KEY_KP_7:
		_append_char("7")
	elif key == KEY_8 or key == KEY_KP_8:
		_append_char("8")
	elif key == KEY_9 or key == KEY_KP_9:
		_append_char("9")
	elif key == KEY_PERIOD or key == KEY_KP_PERIOD:
		_append_char(".")
	elif key == KEY_UP or key == KEY_W:
		_move_vertical(-1)
	elif key == KEY_DOWN or key == KEY_S:
		_move_vertical(1)
	else:
		handled = false

	if handled:
		get_viewport().set_input_as_handled()


func _process(_delta: float) -> void:
	# ESC→menu and other focus exits can bypass _cancel_edit — if the editing
	# player is no longer in board focus, drop the ">" marker unconditionally.
	if (
		_editing_index >= 0
		and (
			_editing_player == null
			or not is_instance_valid(_editing_player)
			or not _editing_player.is_in_priceboard_mode()
		)
	):
		_editing_index = -1
		_edit_buffer = ""
		_editing_player = null
		_refresh_label()


func _setup_prices_label() -> void:
	label_3d.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	label_3d.vertical_alignment = VERTICAL_ALIGNMENT_TOP


func _start_edit() -> void:
	_editing_index = _next_editable_index(-1, 1)
	_edit_buffer = ""
	_refresh_label()


func _commit_current_price() -> void:
	if _editing_index < 0 or _editing_index >= StandUnit.FRUIT_TYPES.size():
		return
	var raw := _edit_buffer
	if raw != "" and raw.is_valid_float():
		_stand.request_set_price(StandUnit.FRUIT_TYPES[_editing_index], float(raw))


func _confirm_and_next() -> void:
	_commit_current_price()
	var next := -1
	for idx in range(_editing_index + 1, StandUnit.FRUIT_TYPES.size()):
		if _stand != null and _stand.is_fruit_unlocked(StandUnit.FRUIT_TYPES[idx]):
			next = idx
			break
	if next < 0:
		_editing_index = -1
		_edit_buffer = ""
		if _editing_player != null and is_instance_valid(_editing_player):
			_editing_player.exit_priceboard_focus()
		_editing_player = null
		_refresh_label()
	else:
		_editing_index = next
		_edit_buffer = ""
		_refresh_label()


func _move_vertical(direction: int) -> void:
	if _editing_index < 0 or _editing_index >= StandUnit.FRUIT_TYPES.size():
		return
	_commit_current_price()
	var next := _next_editable_index(_editing_index, direction)
	if next >= 0:
		_editing_index = next
	_edit_buffer = ""
	_refresh_label()


func _cancel_edit() -> void:
	_commit_current_price()
	_editing_index = -1
	_edit_buffer = ""
	if _editing_player != null and is_instance_valid(_editing_player):
		_editing_player.exit_priceboard_focus()
	_editing_player = null
	_refresh_label()


func _append_char(c: String) -> void:
	var candidate := _edit_buffer + c
	if _is_valid_price_prefix(candidate):
		_edit_buffer = candidate
	elif _is_valid_price_prefix(c):
		# Typing past the valid format restarts the buffer with the
		# new character, so the player can immediately start a new price.
		_edit_buffer = c
	else:
		return
	_commit_current_price()
	_refresh_label()


func _refresh_label() -> void:
	if _stand == null:
		return
	# Price column width = longest visible label + dot padding, so every
	# line's dots equalize instead of using the scene's authored counts.
	var max_len := 0
	for ft in StandUnit.FRUIT_TYPES:
		if _stand.is_fruit_unlocked(ft):
			max_len = maxi(max_len, tr(String(FRUIT_LABELS.get(ft, ft.capitalize()))).length())
	var col := max_len + 4
	# The two-space gutter only exists while a row is being edited — it
	# reserves room for the "> " marker so rows don't shift relative to
	# each other. Outside edit mode the list sits flush-left.
	var gutter := "  " if _editing_index >= 0 else ""
	var txt := ""
	for i in range(StandUnit.FRUIT_TYPES.size()):
		var ft: String = StandUnit.FRUIT_TYPES[i]
		if _stand == null or not _stand.is_fruit_unlocked(ft):
			continue
		var label: String = tr(FRUIT_LABELS.get(ft, ft.capitalize()))
		var prefix := label + ".".repeat(maxi(3, col - label.length()))
		if i == _editing_index:
			if _edit_buffer == "":
				txt += "> %s%.2f\n" % [prefix, _stand.get_price(ft)]
			else:
				txt += "> %s%s\n" % [prefix, _edit_buffer]
		else:
			txt += "%s%s%.2f\n" % [gutter, prefix, _stand.get_price(ft)]
	label_3d.text = txt


func _on_price_changed(_fruit: String, _new_price: float) -> void:
	_refresh_label()


func _on_upgrade_purchased(_upgrade: int, _cost: float) -> void:
	_refresh_label()


func _on_stand_progress_changed(stand: StandUnit, _progress: Dictionary) -> void:
	if stand != _stand:
		return
	_refresh_label()


func _next_editable_index(from: int, direction: int) -> int:
	var count := StandUnit.FRUIT_TYPES.size()
	var idx := from
	for _i in range(count):
		idx = wrapi(idx + direction, 0, count)
		var ft: String = StandUnit.FRUIT_TYPES[idx]
		if _stand != null and _stand.is_fruit_unlocked(ft):
			return idx
	return -1


## Returns true if the text is a valid prefix of a price string.
## Valid prefixes: "", "1", "12", "1.", "1.2", "1.20", "12.34".
## Invalid: "1.200" (3+ decimal digits), "1.." (two dots), ".5" (no int part).
func _is_valid_price_prefix(text: String) -> bool:
	if text == "":
		return true
	var dot_idx := text.find(".")
	if dot_idx == -1:
		return text.is_valid_int() and text.length() <= 4
	var int_part := text.substr(0, dot_idx)
	var dec_part := text.substr(dot_idx + 1)
	if int_part == "" or not int_part.is_valid_int():
		return false
	if dec_part == "":
		return true
	return dec_part.is_valid_int() and dec_part.length() <= 2
