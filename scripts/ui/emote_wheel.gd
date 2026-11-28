class_name EmoteWheel
extends Control
## Radial emote picker. Shown while the emote key is held; the cursor is
## freed and the hovered wedge is highlighted. Releasing the key or
## left-clicking picks the hovered emote (the controller reads
## `hovered_anim`); the center dead zone means "cancel".


signal emote_picked(anim_name: String)


const EMOTES: Array[Dictionary] = [
	{
		"anim": "BackflipEmote",
		"label": "Backflip",
		"icon": preload("res://assets/textures/backflip.png"),
	},
	{
		"anim": "DabEmote",
		"label": "Dab",
		"icon": preload("res://assets/textures/dab.png"),
	},
	{
		"anim": "SixSevenEmote",
		"label": "6-7",
		"icon": preload("res://assets/textures/sixseven.png"),
	},
]
const RADIUS_OUTER := 175.0
const RADIUS_INNER := 55.0
## Angular gap trimmed off each side of a wedge so segments read separately.
const SEGMENT_GAP := 0.05
const ARC_STEPS := 24
const FONT_SIZE := 18
const ICON_SIZE := 64.0
const COLOR_IDLE := Color(0.19, 0.23, 0.30, 0.92)
const COLOR_HOVER := Color(0.30, 0.38, 0.50, 0.96)
const COLOR_CENTER := Color(0.14, 0.17, 0.22, 0.75)

var hovered_anim := ""
var _hovered_index := -1


func _ready() -> void:
	set_anchors_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_STOP
	hide()


func open() -> void:
	_hovered_index = -1
	hovered_anim = ""
	show()
	queue_redraw()


func close() -> void:
	hide()
	_hovered_index = -1
	hovered_anim = ""


func _process(_delta: float) -> void:
	if not visible:
		return
	var center := get_viewport_rect().size * 0.5
	var offset := get_global_mouse_position() - center
	var idx := -1
	var dist := offset.length()
	if dist >= RADIUS_INNER and dist <= RADIUS_OUTER * 1.15:
		# Angle measured clockwise from straight up.
		var angle := fposmod(offset.angle() + PI * 0.5, TAU)
		idx = int(angle / (TAU / EMOTES.size())) % EMOTES.size()
	if idx != _hovered_index:
		_hovered_index = idx
		hovered_anim = EMOTES[idx]["anim"] if idx >= 0 else ""
		queue_redraw()


func _gui_input(event: InputEvent) -> void:
	if (
		event is InputEventMouseButton
		and event.pressed
		and event.button_index == MOUSE_BUTTON_LEFT
	):
		accept_event()
		emote_picked.emit(hovered_anim)


func _draw() -> void:
	if not visible:
		return
	var center := get_viewport_rect().size * 0.5
	var step := TAU / EMOTES.size()
	var font := get_theme_default_font()
	for i in EMOTES.size():
		var a0 := i * step - PI * 0.5 + SEGMENT_GAP
		var a1 := (i + 1) * step - PI * 0.5 - SEGMENT_GAP
		var points := PackedVector2Array()
		for s in ARC_STEPS + 1:
			var a := lerpf(a0, a1, float(s) / ARC_STEPS)
			points.append(center + Vector2(cos(a), sin(a)) * RADIUS_OUTER)
		for s in range(ARC_STEPS, -1, -1):
			var a := lerpf(a0, a1, float(s) / ARC_STEPS)
			points.append(center + Vector2(cos(a), sin(a)) * RADIUS_INNER)
		var col := COLOR_HOVER if i == _hovered_index else COLOR_IDLE
		draw_colored_polygon(points, col)
		var mid := (a0 + a1) * 0.5
		var seg_pos := (
			center
			+ Vector2(cos(mid), sin(mid)) * (RADIUS_INNER + RADIUS_OUTER) * 0.5
		)
		var icon: Texture2D = EMOTES[i]["icon"]
		draw_texture_rect(
			icon,
			Rect2(
				seg_pos - Vector2(ICON_SIZE, ICON_SIZE) * 0.5 - Vector2(0, 10),
				Vector2(ICON_SIZE, ICON_SIZE),
			),
			false,
		)
		draw_string(
			font,
			seg_pos + Vector2(-60, ICON_SIZE * 0.5 + 4),
			EMOTES[i]["label"],
			HORIZONTAL_ALIGNMENT_CENTER,
			120,
			FONT_SIZE,
			Color.WHITE,
		)
	draw_circle(center, RADIUS_INNER * 0.8, COLOR_CENTER)
	draw_string(
		font,
		center + Vector2(-40, FONT_SIZE * 0.35),
		tr("Cancel"),
		HORIZONTAL_ALIGNMENT_CENTER,
		80,
		FONT_SIZE,
		Color(1, 1, 1, 0.5),
	)
