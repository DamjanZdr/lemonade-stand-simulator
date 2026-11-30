extends Interactable
## Flip sign standing beside the price board — the OPEN face lets
## pedestrians convert into customers, CLOSED turns them all away.
## Visual only: StandUnit.is_open is the authoritative state; this node
## listens to open_state_changed and animates the board 180 degrees.

@onready var _pivot: Node3D = $Pivot
@onready var _stand: StandUnit = get_parent() as StandUnit

var _flip_tween: Tween = null


func _ready() -> void:
	if _stand != null:
		stand_owner = _stand.name
		if not _stand.open_state_changed.is_connected(_on_open_state_changed):
			_stand.open_state_changed.connect(_on_open_state_changed)
	# Defer so StandUnit._ready and any first authoritative _apply_state
	# have populated is_open — snap to the matching face, no animation.
	call_deferred("_snap_to_state")


func _snap_to_state() -> void:
	if _stand == null or _pivot == null:
		return
	_pivot.rotation.y = 0.0 if _stand.is_open else PI


func get_hint(_player: Node) -> String:
	if _stand != null and _stand.is_open:
		return tr("Open Sign | LMB: flip to CLOSED")
	return tr("Open Sign | LMB: flip to OPEN")


func interact(player: Node) -> void:
	if _stand == null or not can_player_use(player):
		return
	AudioManager.play_sfx_ui("tab_click")
	_stand.request_set_open(not _stand.is_open)


func _on_open_state_changed(open: bool) -> void:
	if _pivot == null:
		return
	if _flip_tween != null and _flip_tween.is_valid():
		_flip_tween.kill()
	_flip_tween = create_tween()
	_flip_tween.tween_property(
		_pivot, "rotation:y", 0.0 if open else PI, 0.5
	).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
