extends CanvasLayer
## Shop-manager style HUD: money, day, time, popularity, and customers.

const AMATIC_FONT := preload("res://assets/fonts/AmaticSC-Bold.ttf")
const TITLE_FONT := preload("res://assets/fonts/Grandstander-clean.ttf")
const DISCOVERY_SOUND := preload("res://assets/audio/sfx/perfect recipe.mp3")
const MOUSE_ICON := preload("res://assets/textures/ui/upgrades/mouse indicator.png")

const CIRCLE_SIZE := 120
const MONEY_BAR_HEIGHT := 52
const MONEY_GAP := 12.0
const RIGHT_PAD := 12.0
const MONEY_MIN_WIDTH := 80.0
const ICON_SIZE := 24
const POP_BAR_HEIGHT := 34.0
const POP_MARGIN := 3.0

@onready var _hint_label: Label = $HintLabel
@onready var _crosshair: CenterContainer = $Crosshair

var _hint_box: HBoxContainer
var _hint_container: VBoxContainer
var _contents_label: Label
var _mouse_icon_flipped: Texture2D

var _money_label: Label
var _day_label: Label
var _time_label: Label
var _temp_label: Label
var _pop_panel: Panel
var _pop_fill: Panel
var _pop_label: Label
var _pop_value: float = Balancing.STARTING_POPULARITY / Balancing.MAX_POPULARITY
var _last_popularity: float = 0.0
var _pop_delta_label: Label = null
var _day_progress: TextureProgressBar

var _main_style: StyleBoxFlat
var _circle_style: StyleBoxFlat
var _time_ring_under: ImageTexture
var _time_ring_progress: ImageTexture
var _pop_fill_tween: Tween = null

var _main_panel: Control
var _bar: Panel
var _hbox: HBoxContainer
var _info_col: VBoxContainer
var _prev_money: float = 0.0
var _gain_label: Label = null

# Throw charge bar
var _throw_charge_bar: ProgressBar = null
var _onboarding_panel: PanelContainer
var _onboarding_text: RichTextLabel
var _tab_sliver: Control
var _toast_box: Control = null
# Upgrade-available toast state: seeded silently on first sight so a
# loaded save / mid-game join doesn't spam, then one toast per level.
var _upgrade_toast_claimed: Dictionary = { }
var _upgrade_toast_seeded: Dictionary = { }
var _sliver_gate := false
var _onboarding_collapsed := false
const ONBOARDING_WIDTH := 400.0
const ONBOARDING_TAB_W := 26.0
var _displayed_task_id := ""
var _displayed_parts: Dictionary = { }
var _hud_suppressed := false
## Separate gate for the onboarding panel — full-screen UIs that the
## player voluntarily opens (computer, daily report) suppress the rest
## of the HUD but leave the task panel up, since TAB already gives the
## player manual control over it.
var _onboarding_suppressed := false
var _task_transitioning := false
var _discovery_overlay: Control
var _discovery_title: Label
var _discovery_detail: Label
var _discovery_player: AudioStreamPlayer
var _discovery_tween: Tween = null

## Which stand's economy this HUD displays. Assigned by whatever wires up
## the player-to-stand relationship (main.gd in Stage A; later, whichever
## system assigns a local player to their controlled StandUnit). Money
## signals are connected here rather than to the global EventBus, so this
## HUD only ever reacts to its own stand's money — never another stand's.
var _stand: StandUnit = null


func _unhandled_input(event: InputEvent) -> void:
	# F1 hides/shows the whole HUD (money, time, onboarding, hints, crosshair)
	# for clean screenshots. In debug builds the debug panel claims F1 in
	# _input first, so this never fires there.
	if event is InputEventKey and event.is_pressed() and not event.is_echo():
		if event.keycode == KEY_F1:
			# Only during gameplay: on the main menu / lobby (HUD hidden by
			# main.gd) F1 used to pop the gameplay HUD over the menus.
			if not _screenshot_toggle_allowed():
				return
			visible = not visible
			get_viewport().set_input_as_handled()


func _input(event: InputEvent) -> void:
	# TAB is handled in _input: with the computer or mailbox open, a focused
	# Control consumes TAB as focus navigation before _unhandled_input.
	if event is InputEventKey and event.is_pressed() and not event.is_echo() \
			and event.keycode == KEY_TAB:
		var focus := get_viewport().gui_get_focus_owner()
		if focus is LineEdit or focus is TextEdit:
			return
		if _toggle_onboarding_tab():
			get_viewport().set_input_as_handled()


func _screenshot_toggle_allowed() -> bool:
	if EventBus.esc_menu_open:
		return false
	var p := WorldSync.get_local_player()
	return p != null and is_instance_valid(p) and p.is_inside_tree()


func _ready() -> void:
	add_to_group("hud")
	_create_flipped_icon()
	_build_hint_box()
	_build_styles()
	_build_ui()
	_build_onboarding_panel()
	_build_discovery_overlay()
	_build_version_label()
	_remove_legacy()
	_connect_signals()
	_refresh()


func _build_version_label() -> void:
	# Version label is only shown in menus, not during gameplay.
	pass


func _on_money(value: float) -> void:
	if value > _prev_money:
		EventBus.interaction_hint_changed.emit("")
		_show_money_gain(value - _prev_money, value)
	else:
		_money_label.text = "$%.2f" % value
		_update_hud_size()
	_prev_money = value


func _update_hud_size() -> void:
	if _money_label == null or _hbox == null:
		return
	var money_w := _money_label.get_combined_minimum_size().x
	if money_w <= 0.0:
		money_w = AMATIC_FONT.get_string_size(_money_label.text, HORIZONTAL_ALIGNMENT_LEFT, 32).x
	var info_w := maxf(MONEY_MIN_WIDTH, money_w + 4.0)
	_info_col.custom_minimum_size = Vector2(info_w, 0)
	var hbox_w := CIRCLE_SIZE + MONEY_GAP + info_w + RIGHT_PAD
	var hbox_h := float(CIRCLE_SIZE)
	_hbox.offset_left = 0.0
	_hbox.offset_right = hbox_w
	_hbox.offset_bottom = hbox_h
	_bar.offset_left = float(CIRCLE_SIZE) / 2.0
	_bar.offset_top = (hbox_h - float(MONEY_BAR_HEIGHT)) * 0.5
	_bar.offset_right = hbox_w
	_bar.offset_bottom = _bar.offset_top + float(MONEY_BAR_HEIGHT)
	# Popularity bar panel directly under the money bar, touching its bottom edge.
	if _pop_panel != null:
		_pop_panel.offset_left = _bar.offset_left
		_pop_panel.offset_right = hbox_w
		_pop_panel.offset_top = _bar.offset_bottom
		_pop_panel.offset_bottom = _bar.offset_bottom + POP_BAR_HEIGHT
		_layout_pop_panel()
	if _toast_box != null:
		# Flush against the physical screen edge — the main panel itself
		# is inset 10px, so cancel that out — and well below the cluster.
		_toast_box.position = Vector2(
			-10.0, _bar.offset_bottom + POP_BAR_HEIGHT + 18.0
		)
	_main_panel.offset_right = 10.0 + hbox_w
	_main_panel.offset_bottom = 10.0 + hbox_h


func _on_weather(temp: float) -> void:
	var f := temp * 9.0 / 5.0 + 32.0
	_temp_label.text = "%.0f°C / %.0f°F" % [temp, f]


func _on_popularity(value: float) -> void:
	var delta := value - _last_popularity
	if absf(delta) >= 0.5:
		_show_popularity_change(delta)
	_last_popularity = value
	_pop_value = clampf(value / Balancing.MAX_POPULARITY, 0.0, 1.0)
	_refresh_pop_bar()


## Arrange the horizontal popularity fill and overlaid label.
func _layout_pop_panel() -> void:
	if _pop_panel == null or _pop_fill == null or _pop_label == null:
		return
	var width := _pop_panel.offset_right - _pop_panel.offset_left
	var height := _pop_panel.offset_bottom - _pop_panel.offset_top
	if width <= 0.0 or height <= 0.0:
		return
	_pop_panel.visible = true

	_pop_fill.position = Vector2(POP_MARGIN, POP_MARGIN)
	_pop_fill.size.y = height - POP_MARGIN * 2.0

	_pop_label.offset_left = POP_MARGIN
	_pop_label.offset_right = width - 24.0
	_pop_label.offset_top = POP_MARGIN
	_pop_label.offset_bottom = height - POP_MARGIN
	_pop_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_refresh_pop_bar()


func _refresh_pop_bar() -> void:
	if _pop_panel == null or _pop_fill == null:
		return
	var width := _pop_panel.offset_right - _pop_panel.offset_left
	var height := _pop_panel.offset_bottom - _pop_panel.offset_top
	if width <= 0.0 or height <= 0.0:
		return
	var inner_w := maxf(0.0, width - POP_MARGIN * 2.0)
	var target_width := maxf(0.0, inner_w * _pop_value)
	if _pop_fill_tween != null and _pop_fill_tween.is_valid():
		_pop_fill_tween.kill()
	_pop_fill_tween = create_tween()
	_pop_fill_tween \
			.tween_property(_pop_fill, "size:x", target_width, 0.25) \
			.set_trans(Tween.TRANS_QUAD) \
			.set_ease(Tween.EASE_OUT)
	_pop_fill.size.y = height - POP_MARGIN * 2.0


func _on_hint(hint: String) -> void:
	_hint_label.text = ""
	_contents_label.text = ""
	for child in _hint_box.get_children():
		child.queue_free()
	if hint == "":
		return
	# Split off contents line (before \n) if present
	var hint_line := hint
	var newline_idx := hint.find("\n")
	if newline_idx >= 0:
		_contents_label.text = hint.substr(0, newline_idx)
		hint_line = hint.substr(newline_idx + 1)
	var parts := hint_line.split("|", true)
	for i in range(parts.size()):
		# Each "|" segment is translated here so every get_hint()/emit
		# source localizes without per-file tr() calls. Emitters that
		# interpolate names/numbers tr() their template instead — the
		# composed segment then simply finds no key and stays as built.
		var part := tr(parts[i].strip_edges())
		if i > 0:
			_add_hint_text("  |  ")
		if part.begins_with("LMB:"):
			_add_mouse_icon(false)
			_add_hint_text(part.substr(4).strip_edges())
		elif part.begins_with("RMB:"):
			_add_mouse_icon(true)
			_add_hint_text(part.substr(4).strip_edges())
		else:
			_add_hint_text(part)


var _last_day := 1


func _on_day_phase_changed(_phase: int, day: int) -> void:
	_last_day = day
	_day_label.text = tr("Day %d") % day


func _on_language_changed() -> void:
	_day_label.text = tr("Day %d") % _last_day
	if _stand != null and not _stand.onboarding_progress.is_empty():
		_render_onboarding(_stand.onboarding_progress)


func _on_day_timer_updated(time_left: float, total_time: float) -> void:
	if total_time <= 0.0:
		return
	var t := clampf(1.0 - (time_left / total_time), 0.0, 1.0)
	_day_progress.value = t
	# Map 0→1 to 9:00 → 18:00 (9-hour workday)
	var total_minutes: float = 9.0 * 60.0 + t * 9.0 * 60.0
	var hour: int = int(total_minutes / 60.0)
	var minute: int = int(total_minutes) % 60
	var ampm := "AM" if hour < 12 else "PM"
	var display_hour: int = hour if hour <= 12 else hour - 12
	if display_hour == 0:
		display_hour = 12
	_time_label.text = tr("%d:%02d %s") % [display_hour, minute, ampm]


func _build_styles() -> void:
	_main_style = StyleBoxFlat.new()
	_main_style.bg_color = Color(0.08, 0.08, 0.12, 0.92)
	_main_style.corner_radius_top_left = 0
	_main_style.corner_radius_top_right = 8
	_main_style.corner_radius_bottom_left = 0
	_main_style.corner_radius_bottom_right = 0

	_circle_style = StyleBoxFlat.new()
	_circle_style.bg_color = Color(0.08, 0.08, 0.12, 1.0)
	_circle_style.corner_radius_top_left = 60
	_circle_style.corner_radius_top_right = 60
	_circle_style.corner_radius_bottom_left = 60
	_circle_style.corner_radius_bottom_right = 60

	_time_ring_under = _create_ring_texture(120, 8.0, Color(0.25, 0.25, 0.25, 0.85))
	_time_ring_progress = _create_ring_texture(120, 8.0, Color(0.95, 0.75, 0.15, 0.95))


func _build_ui() -> void:
	var font: Font = AMATIC_FONT

	# Top-left control: circular clock with a bar emerging from behind it
	_main_panel = Control.new()
	_main_panel.name = "MainPanel"
	_main_panel.anchors_preset = Control.PRESET_TOP_LEFT
	_main_panel.anchor_left = 0.0
	_main_panel.anchor_top = 0.0
	_main_panel.anchor_right = 0.0
	_main_panel.anchor_bottom = 0.0
	_main_panel.offset_left = 10.0
	_main_panel.offset_top = 10.0
	_main_panel.offset_right = 10.0
	_main_panel.offset_bottom = 10.0
	_main_panel.grow_horizontal = Control.GROW_DIRECTION_END
	_main_panel.grow_vertical = Control.GROW_DIRECTION_END
	add_child(_main_panel)

	# Shorter bar behind the circle, centered vertically (money panel)
	_bar = Panel.new()
	_bar.name = "Bar"
	_bar.add_theme_stylebox_override("panel", _main_style)
	_main_panel.add_child(_bar)

	# Popularity / reputation panel directly under the money bar.
	_pop_panel = Panel.new()
	_pop_panel.name = "PopularityPanel"
	_pop_panel.anchors_preset = Control.PRESET_TOP_LEFT
	_pop_panel.anchor_left = 0.0
	_pop_panel.anchor_right = 0.0
	_pop_panel.anchor_top = 0.0
	_pop_panel.anchor_bottom = 0.0
	var pop_bg := StyleBoxFlat.new()
	pop_bg.bg_color = Color(0.08, 0.08, 0.12, 0.92)
	pop_bg.border_color = Color(0.12, 0.12, 0.16, 1.0)
	pop_bg.border_width_left = 2
	pop_bg.border_width_top = 2
	pop_bg.border_width_right = 2
	pop_bg.border_width_bottom = 2
	pop_bg.corner_radius_top_left = 0
	pop_bg.corner_radius_top_right = 0
	pop_bg.corner_radius_bottom_left = 6
	pop_bg.corner_radius_bottom_right = 6
	_pop_panel.add_theme_stylebox_override("panel", pop_bg)
	# Hidden until _layout_pop_panel gives it a valid rect — otherwise the
	# fill flashes as a full-width sliver on the first frame.
	_pop_panel.visible = false
	_main_panel.add_child(_pop_panel)

	_pop_fill = Panel.new()
	_pop_fill.name = "PopBarFill"
	_pop_fill.size = Vector2.ZERO
	var pop_fill_style := StyleBoxFlat.new()
	pop_fill_style.bg_color = Color(0.95, 0.25, 0.95, 0.7)
	pop_fill_style.corner_radius_top_left = 0
	pop_fill_style.corner_radius_top_right = 0
	pop_fill_style.corner_radius_bottom_left = 0
	pop_fill_style.corner_radius_bottom_right = 4
	_pop_fill.add_theme_stylebox_override("panel", pop_fill_style)
	_pop_panel.add_child(_pop_fill)

	_pop_label = _make_label("POPULARITY", 18, font, Color(1.0, 1.0, 1.0, 0.7))
	_pop_label.name = "PopularityLabel"
	_pop_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_pop_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_pop_label.add_theme_constant_override("outline_size", 2)
	_pop_label.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.9))
	_pop_panel.add_child(_pop_label)

	# Toast stack — small event popups ("loyal customer", "upgrade
	# available") under the whole top-left cluster. Positioned in
	# _update_hud_size; children stack top-down, newest at the bottom.
	_toast_box = Control.new()
	_toast_box.name = "ToastBox"
	_toast_box.size = Vector2(500, 400)
	_toast_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_main_panel.add_child(_toast_box)

	# Content row: circle on the left, money on the right
	_hbox = HBoxContainer.new()
	_hbox.add_theme_constant_override("separation", 0)
	_main_panel.add_child(_hbox)

	# Circular clock face
	var time_circle := Panel.new()
	time_circle.name = "TimeCircle"
	time_circle.custom_minimum_size = Vector2(CIRCLE_SIZE, CIRCLE_SIZE)
	time_circle.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	time_circle.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	time_circle.add_theme_stylebox_override("panel", _circle_style)
	_hbox.add_child(time_circle)

	_day_progress = TextureProgressBar.new()
	_day_progress.anchors_preset = Control.PRESET_FULL_RECT
	_day_progress.min_value = 0.0
	_day_progress.max_value = 1.0
	_day_progress.step = 0.001
	_day_progress.value = 0.0
	_day_progress.texture_under = _time_ring_under
	_day_progress.texture_progress = _time_ring_progress
	_day_progress.radial_initial_angle = 270.0
	_day_progress.radial_fill_degrees = 360.0
	_day_progress.fill_mode = TextureProgressBar.FILL_CLOCKWISE
	time_circle.add_child(_day_progress)

	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT, Control.PRESET_MODE_MINSIZE, 0)
	time_circle.add_child(center)

	var time_vbox := VBoxContainer.new()
	time_vbox.alignment = BoxContainer.ALIGNMENT_CENTER
	time_vbox.add_theme_constant_override("separation", 0)
	center.add_child(time_vbox)

	_day_label = _make_label("Day 1", 14, font)
	_day_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_day_label.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	# Fix each label's width to its widest possible text so the centered text
	# doesn't shift left/right when numbers change.
	_day_label.custom_minimum_size.x = font \
			.get_string_size("Day 9", HORIZONTAL_ALIGNMENT_LEFT, 14) \
			.x + 4.0
	time_vbox.add_child(_day_label)

	_time_label = _make_label("9:00 AM", 26, font, Color(1.0, 0.95, 0.7))
	_time_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_time_label.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_time_label.custom_minimum_size.x = font \
			.get_string_size("12:59 PM", HORIZONTAL_ALIGNMENT_LEFT, 26) \
			.x + 8.0
	time_vbox.add_child(_time_label)

	_temp_label = _make_label("25°C / 77°F", 18, font, Color(0.65, 0.85, 1.0))
	_temp_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_temp_label.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_temp_label.custom_minimum_size.x = font \
			.get_string_size("100°C / 212°F", HORIZONTAL_ALIGNMENT_LEFT, 18) \
			.x + 4.0
	time_vbox.add_child(_temp_label)

	# Spacer between the circle and the money
	var left_spacer := Control.new()
	left_spacer.custom_minimum_size = Vector2(MONEY_GAP, 0)
	left_spacer.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_hbox.add_child(left_spacer)

	# Money to the right of the circle
	_info_col = VBoxContainer.new()
	_info_col.alignment = BoxContainer.ALIGNMENT_BEGIN
	_info_col.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_info_col.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_info_col.custom_minimum_size = Vector2(MONEY_MIN_WIDTH, 0)
	_hbox.add_child(_info_col)

	# Placeholder until set_stand() assigns a real stand and refreshes this.
	_money_label = _make_label("$%.2f" % 0.0, 32, font, Color(0.25, 0.95, 0.35))
	_money_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	_info_col.add_child(_money_label)

	# Small right padding that stays fixed while the money area grows
	var tail := Control.new()
	tail.custom_minimum_size = Vector2(RIGHT_PAD, 0)
	tail.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_hbox.add_child(tail)

	_update_hud_size()


func _make_label(text: String, size: int, font: Font, color: Color = Color.WHITE) -> Label:
	var label := Label.new()
	label.text = text
	label.add_theme_font_override("font", font)
	label.add_theme_font_size_override("font_size", size)
	label.add_theme_color_override("font_color", color)
	label.add_theme_constant_override("outline_size", 2)
	label.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.8))
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	return label


func _create_ring_texture(size: int, thickness: float, color: Color) -> ImageTexture:
	var img := Image.create(size, size, false, Image.FORMAT_RGBA8)
	img.fill(Color.TRANSPARENT)
	var center := Vector2(size * 0.5, size * 0.5)
	var outer := float(size) * 0.5
	var inner := outer - thickness
	var edge := 0.8
	for y in range(size):
		for x in range(size):
			var d := Vector2(x + 0.5, y + 0.5).distance_to(center)
			var a: float
			if d < inner - edge:
				a = 0.0
			elif d < inner + edge:
				a = (d - (inner - edge)) / (2.0 * edge)
			elif d < outer - edge:
				a = 1.0
			elif d < outer + edge:
				a = 1.0 - (d - (outer - edge)) / (2.0 * edge)
			else:
				a = 0.0
			img.set_pixel(x, y, Color(color.r, color.g, color.b, color.a * clampf(a, 0.0, 1.0)))
	return ImageTexture.create_from_image(img)


func _remove_legacy() -> void:
	var legacy := $VBox
	if legacy:
		legacy.queue_free()
	var legacy_time := $TimeLabel
	if legacy_time:
		legacy_time.queue_free()


func _create_flipped_icon() -> void:
	var img := MOUSE_ICON.get_image()
	var flipped := img.duplicate()
	flipped.flip_x()
	_mouse_icon_flipped = ImageTexture.create_from_image(flipped)


func _build_hint_box() -> void:
	_hint_container = VBoxContainer.new()
	_hint_container.name = "HintContainer"
	_hint_container.anchor_left = 0.0
	_hint_container.anchor_top = 1.0
	_hint_container.anchor_right = 1.0
	_hint_container.anchor_bottom = 1.0
	_hint_container.offset_left = 20.0
	_hint_container.offset_top = -70.0
	_hint_container.offset_right = -20.0
	_hint_container.offset_bottom = -30.0
	_hint_container.alignment = BoxContainer.ALIGNMENT_CENTER
	_hint_container.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_hint_container)

	_contents_label = Label.new()
	_contents_label.name = "ContentsLabel"
	_contents_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_contents_label.add_theme_font_override("font", AMATIC_FONT)
	_contents_label.add_theme_font_size_override("font_size", 22)
	_contents_label.add_theme_color_override("font_color", Color(0.85, 0.85, 0.9, 0.85))
	_contents_label.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.7))
	_contents_label.add_theme_constant_override("shadow_offset_x", 1)
	_contents_label.add_theme_constant_override("shadow_offset_y", 1)
	_contents_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hint_container.add_child(_contents_label)

	_hint_box = HBoxContainer.new()
	_hint_box.name = "HintBox"
	_hint_box.alignment = BoxContainer.ALIGNMENT_CENTER
	_hint_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hint_container.add_child(_hint_box)
	_hint_label.visible = false


func _add_mouse_icon(flipped: bool) -> void:
	var icon_h := 22
	var icon_w := int(
		float(icon_h) * float(MOUSE_ICON.get_width()) / float(MOUSE_ICON.get_height())
	)
	var wrapper := Control.new()
	wrapper.custom_minimum_size = Vector2(icon_w, icon_h)
	wrapper.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	wrapper.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	wrapper.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var shadow := TextureRect.new()
	shadow.texture = _mouse_icon_flipped if flipped else MOUSE_ICON
	shadow.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	shadow.stretch_mode = TextureRect.STRETCH_SCALE
	shadow.position = Vector2(1, 1)
	shadow.size = Vector2(icon_w, icon_h)
	shadow.modulate = Color(0, 0, 0, 0.7)
	shadow.mouse_filter = Control.MOUSE_FILTER_IGNORE
	wrapper.add_child(shadow)
	var tex := TextureRect.new()
	tex.texture = _mouse_icon_flipped if flipped else MOUSE_ICON
	tex.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	tex.stretch_mode = TextureRect.STRETCH_SCALE
	tex.size = Vector2(icon_w, icon_h)
	tex.mouse_filter = Control.MOUSE_FILTER_IGNORE
	wrapper.add_child(tex)
	_hint_box.add_child(wrapper)


func _add_hint_text(text: String) -> void:
	if text == "":
		return
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_override("font", AMATIC_FONT)
	lbl.add_theme_font_size_override("font_size", 22)
	lbl.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	lbl.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	lbl.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.7))
	lbl.add_theme_constant_override("shadow_offset_x", 1)
	lbl.add_theme_constant_override("shadow_offset_y", 1)
	_hint_box.add_child(lbl)


func _connect_signals() -> void:
	EventBus.session_ended.connect(_on_session_ended)
	# Shared/global — the same for every stand (one day cycle, one weather).
	EventBus.day_timer_updated.connect(_on_day_timer_updated)
	EventBus.day_phase_changed.connect(_on_day_phase_changed)
	EventBus.weather_changed.connect(_on_weather)
	EventBus.interaction_hint_changed.connect(_on_hint)
	EventBus.throw_charge_changed.connect(_on_throw_charge)
	OnboardingManager.stand_progress_changed.connect(_on_onboarding_progress)
	OnboardingManager.discovery_announced.connect(_on_discovery)
	SettingsManager.language_changed.connect(_on_language_changed)
	EventBus.npc_tip_earned.connect(_on_npc_tip)
	EventBus.npc_regular_unlocked.connect(_on_npc_regular_unlocked)
	_build_throw_charge_bar()


## Assigns which stand this HUD displays and hooks up its per-stand money
## signal. Call this once the local player's controlled stand is known
## (main.gd does this right after finding/creating the StandUnit).
func set_stand(stand: StandUnit) -> void:
	if _stand:
		if _stand.money_changed.is_connected(_on_money):
			_stand.money_changed.disconnect(_on_money)
		if _stand.popularity_changed.is_connected(_on_popularity):
			_stand.popularity_changed.disconnect(_on_popularity)
	_stand = stand
	_displayed_task_id = ""
	_displayed_parts = { }
	if _stand == null:
		return
	_stand.money_changed.connect(_on_money)
	_stand.popularity_changed.connect(_on_popularity)
	_prev_money = _stand.money
	_last_popularity = _stand.popularity
	_on_money(_stand.money)
	_on_popularity(_stand.popularity)
	_on_onboarding_progress(_stand, _stand.onboarding_progress)


func _build_onboarding_panel() -> void:
	_onboarding_panel = PanelContainer.new()
	_onboarding_panel.name = "OnboardingPanel"
	_onboarding_panel.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	# Vertically centered on the money HUD: the main panel spans y=10..130
	# (offset_top 10 + CIRCLE_SIZE 120), so center is y=70. This panel is
	# 90px tall -> top 25, bottom 115.
	_onboarding_panel.offset_left = -400.0
	_onboarding_panel.offset_top = 25.0
	_onboarding_panel.offset_right = 0.0
	_onboarding_panel.offset_bottom = 115.0
	var panel_style := StyleBoxFlat.new()
	panel_style.bg_color = Color(0.04, 0.045, 0.055, 0.82)
	panel_style.border_width_left = 4
	panel_style.border_color = Color(0.96, 0.83, 0.32)
	panel_style.corner_radius_top_left = 8
	panel_style.corner_radius_top_right = 0
	panel_style.corner_radius_bottom_left = 8
	panel_style.corner_radius_bottom_right = 0
	# Left margin is wider than the tab sliver (26px) + border so the
	# task text never slides under the "TAB" legend.
	panel_style.content_margin_left = 34.0
	panel_style.content_margin_top = 10.0
	panel_style.content_margin_right = 18.0
	panel_style.content_margin_bottom = 10.0
	_onboarding_panel.add_theme_stylebox_override("panel", panel_style)
	# VBoxContainer with center alignment vertically centers the text and
	# lets the panel size to its content instead of always being tall
	# enough for 3 lines.
	var box := VBoxContainer.new()
	box.alignment = BoxContainer.ALIGNMENT_CENTER
	box.add_theme_constant_override("separation", 4)
	_onboarding_panel.add_child(box)
	_onboarding_text = RichTextLabel.new()
	_onboarding_text.bbcode_enabled = true
	_onboarding_text.fit_content = true
	_onboarding_text.custom_minimum_size = Vector2(344, 0)
	_onboarding_text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_onboarding_text.add_theme_font_override("normal_font", AMATIC_FONT)
	_onboarding_text.add_theme_font_size_override("normal_font_size", 20)
	_onboarding_text.add_theme_color_override("default_color", Color(0.96, 0.96, 0.92))
	box.add_child(_onboarding_text)
	add_child(_onboarding_panel)
	# Collapse tab: a thin sliver matching the panel's yellow left edge.
	# It sits at the panel's left edge while expanded and slides to the
	# screen edge with the panel when collapsed, so it reads as the
	# panel's "handle" in both states. Tab key or a click toggles it.
	_tab_sliver = TabSliver.new()
	_tab_sliver.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	_tab_sliver.offset_left = -ONBOARDING_WIDTH
	_tab_sliver.offset_right = -ONBOARDING_WIDTH + ONBOARDING_TAB_W
	_tab_sliver.offset_top = _onboarding_panel.offset_top
	_tab_sliver.offset_bottom = _onboarding_panel.offset_bottom
	_tab_sliver.mouse_filter = Control.MOUSE_FILTER_STOP
	_tab_sliver.visible = false
	_tab_sliver.pressed.connect(_toggle_onboarding_tab)
	add_child(_tab_sliver)


## Thin vertical strip drawn like the panel's left border with a rotated
## "TAB" legend — the affordance for collapsing/expanding the task panel.
class TabSliver:
	extends Control
	signal pressed

	# Fully transparent in both states — expanded, the panel's own curved
	# border shows through; collapsed, the visible stub IS the panel's
	# left edge, which already carries the border + fill. Only the "TAB"
	# legend draws.
	var collapsed := false

	func _gui_input(event: InputEvent) -> void:
		if (
			event is InputEventMouseButton and event.pressed
			and event.button_index == MOUSE_BUTTON_LEFT
		):
			pressed.emit()

	func _draw() -> void:
		var f := ThemeDB.fallback_font
		if f == null:
			return
		var fs := 15
		# Rotate +90° about the center so the legend reads top-to-bottom.
		draw_set_transform_matrix(
			Transform2D(PI * 0.5, Vector2(size.x * 0.5, size.y * 0.5))
		)
		draw_string(
			f, Vector2(-size.y * 0.5, fs * 0.12), "TAB",
			HORIZONTAL_ALIGNMENT_CENTER, size.y, fs,
			Color(0.96, 0.83, 0.32, 0.75)
		)
		draw_set_transform(Vector2.ZERO)


func _build_discovery_overlay() -> void:
	_discovery_overlay = Control.new()
	_discovery_overlay.name = "DiscoveryOverlay"
	_discovery_overlay.set_anchors_preset(Control.PRESET_FULL_RECT)
	_discovery_overlay.mouse_filter = Control.MOUSE_FILTER_STOP
	_discovery_overlay.visible = false

	# Use the same radial dim shader as the Day X / menu transition:
	# dark in the center, fading to transparent at the edges, fitted to
	# the full screen via UVs (no square gradient texture).
	var vignette := ColorRect.new()
	vignette.name = "Vignette"
	vignette.set_anchors_preset(Control.PRESET_FULL_RECT)
	vignette.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var dim_mat := ShaderMaterial.new()
	dim_mat.shader = load("res://shaders/radial_dim_fade.gdshader")
	dim_mat.set_shader_parameter("dim_color", Color(0.0, 0.0, 0.0, 1.0))
	dim_mat.set_shader_parameter("fade_radius", 0.0)
	dim_mat.set_shader_parameter("blur_amount", 12.0)
	vignette.material = dim_mat
	_discovery_overlay.add_child(vignette)

	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	_discovery_overlay.add_child(center)

	var vbox := VBoxContainer.new()
	vbox.alignment = BoxContainer.ALIGNMENT_CENTER
	vbox.add_theme_constant_override("separation", 16)
	center.add_child(vbox)

	_discovery_title = _make_label("", 56, TITLE_FONT, Color(1.0, 0.9, 0.3))
	_discovery_title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_discovery_title.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.8))
	_discovery_title.add_theme_constant_override("shadow_offset_x", 2)
	_discovery_title.add_theme_constant_override("shadow_offset_y", 2)
	vbox.add_child(_discovery_title)

	_discovery_detail = _make_label("", 32, TITLE_FONT, Color(0.95, 0.95, 0.95))
	_discovery_detail.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_discovery_detail.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.8))
	_discovery_detail.add_theme_constant_override("shadow_offset_x", 1)
	_discovery_detail.add_theme_constant_override("shadow_offset_y", 1)
	vbox.add_child(_discovery_detail)

	_discovery_player = AudioStreamPlayer.new()
	_discovery_player.bus = "SFX"
	_discovery_player.stream = DISCOVERY_SOUND
	_discovery_overlay.add_child(_discovery_player)

	# Put the discovery overlay on its own high CanvasLayer so it renders
	# above customer order bubbles (layer 101) and the outline overlay.
	var discovery_layer := CanvasLayer.new()
	discovery_layer.name = "DiscoveryLayer"
	discovery_layer.layer = 200
	discovery_layer.add_child(_discovery_overlay)
	add_child(discovery_layer)


func _on_onboarding_progress(stand: StandUnit, progress: Dictionary) -> void:
	if stand != _stand or _onboarding_panel == null:
		return
	_check_upgrade_toasts(stand)
	if progress.is_empty():
		_onboarding_panel.visible = false
		if _tab_sliver:
			_tab_sliver.visible = false
		return
	var task := OnboardingManager.get_task(progress)
	var next_id: String = task.get("id", "")
	var should_hold_completion: bool = (
		_displayed_task_id != "" and next_id != _displayed_task_id
		and next_id != "day_end" and not bool(progress.get("day_end_active", false))
	)
	if (
		not should_hold_completion and not _task_transitioning
		and next_id == _displayed_task_id and next_id != ""
	):
		var new_parts: Dictionary = progress.get("completed_parts", { })
		for part in new_parts:
			if new_parts.get(part, false) and not _displayed_parts.get(part, false):
				_play_onboarding_completion_sound()
				break
	if should_hold_completion and not _task_transitioning:
		_task_transitioning = true
		# Resuming the real task after the day-end note isn't a completion
		# — the note is informational, nothing was finished. Same for the
		# intro beat: it auto-advances at spawn, so the jingle would fire
		# right as the player walks in unearned. No jingle for either.
		if _displayed_task_id != "day_end" and _displayed_task_id != "intro":
			_play_onboarding_completion_sound()
		# Render the old task as crossed out, then animate it out. Claim the
		# new id up front — rapid-fire events during the animation would
		# otherwise re-enter this branch and replay the transition.
		var old_progress := progress.duplicate(true)
		old_progress["current_task_id"] = _displayed_task_id
		old_progress["completed_parts"] = { }
		_displayed_task_id = next_id
		_render_onboarding(old_progress, true, true)
		# Brief pause to show the crossed-out state, then exit animation.
		await get_tree().create_timer(1.0).timeout
		if _stand == stand:
			await _animate_task_exit()
		if _stand == stand:
			_displayed_parts = { }
			# Use the live progress — events that arrived mid-animation may
			# have already advanced or part-completed the new task.
			var latest: Dictionary = stand.onboarding_progress
			_render_onboarding(latest)
			await _animate_task_enter()
			if _stand == stand:
				var latest_task := OnboardingManager.get_task(latest)
				_displayed_task_id = latest_task.get("id", "")
				_displayed_parts = latest.get("completed_parts", { }).duplicate(true)
		_task_transitioning = false
		return
	if _task_transitioning:
		return
	_displayed_task_id = next_id
	_displayed_parts = progress.get("completed_parts", { }).duplicate(true)
	_render_onboarding(progress)


func _play_onboarding_completion_sound() -> void:
	var player := WorldSync.get_local_player() as Node3D
	var position := player.global_position if player != null else Vector3.ZERO
	AudioManager.play_sfx("task_done", position)


## Exit animation: slide the onboarding panel left slightly, then off to
## the right. The panel's rest position is offset_left=-400, offset_right=0.
func _animate_task_exit() -> void:
	if _onboarding_panel == null or not is_instance_valid(_onboarding_panel):
		return
	var tw := create_tween()
	var left := _onboarding_panel.offset_left
	var right := _onboarding_panel.offset_right
	# Slide left a bit (nudge 25px left).
	tw \
			.tween_property(_onboarding_panel, "offset_left", left - 25.0, 0.15) \
			.set_trans(Tween.TRANS_QUAD) \
			.set_ease(Tween.EASE_OUT)
	tw \
			.parallel() \
			.tween_property(_onboarding_panel, "offset_right", right - 25.0, 0.15) \
			.set_trans(Tween.TRANS_QUAD) \
			.set_ease(Tween.EASE_OUT)
	if _tab_sliver != null and is_instance_valid(_tab_sliver):
		var s_left := _tab_sliver.offset_left
		tw \
				.parallel() \
				.tween_property(_tab_sliver, "offset_left", s_left - 25.0, 0.15) \
				.set_trans(Tween.TRANS_QUAD) \
				.set_ease(Tween.EASE_OUT)
		tw \
				.parallel() \
				.tween_property(_tab_sliver, "offset_right", s_left - 25.0 + ONBOARDING_TAB_W, 0.15) \
				.set_trans(Tween.TRANS_QUAD) \
				.set_ease(Tween.EASE_OUT)
	# Then slide off-screen to the right.
	tw \
			.tween_property(_onboarding_panel, "offset_left", 420.0, 0.35) \
			.set_trans(Tween.TRANS_QUAD) \
			.set_ease(Tween.EASE_IN)
	tw \
			.parallel() \
			.tween_property(_onboarding_panel, "offset_right", 420.0, 0.35) \
			.set_trans(Tween.TRANS_QUAD) \
			.set_ease(Tween.EASE_IN)
	if _tab_sliver != null and is_instance_valid(_tab_sliver):
		tw \
				.parallel() \
				.tween_property(_tab_sliver, "offset_left", 420.0, 0.35) \
				.set_trans(Tween.TRANS_QUAD) \
				.set_ease(Tween.EASE_IN)
		tw \
				.parallel() \
				.tween_property(_tab_sliver, "offset_right", 420.0 + ONBOARDING_TAB_W, 0.35) \
				.set_trans(Tween.TRANS_QUAD) \
				.set_ease(Tween.EASE_IN)
	await tw.finished


## Enter animation: start the panel off-screen to the right and slide it to
## its rest position flush with the right edge (offset_left=-400, offset_right=0).
func _animate_task_enter() -> void:
	if _onboarding_panel == null or not is_instance_valid(_onboarding_panel):
		return
	_onboarding_panel.offset_left = 420.0
	_onboarding_panel.offset_right = 420.0
	var rest_left := _panel_rest_left()
	if _tab_sliver != null and is_instance_valid(_tab_sliver):
		_tab_sliver.offset_left = 420.0
		_tab_sliver.offset_right = 420.0 + ONBOARDING_TAB_W
	var tw := create_tween()
	tw \
			.tween_property(_onboarding_panel, "offset_left", rest_left, 0.35) \
			.set_trans(Tween.TRANS_QUAD) \
			.set_ease(Tween.EASE_OUT)
	tw \
			.parallel() \
			.tween_property(_onboarding_panel, "offset_right", _panel_rest_right(), 0.35) \
			.set_trans(Tween.TRANS_QUAD) \
			.set_ease(Tween.EASE_OUT)
	if _tab_sliver != null and is_instance_valid(_tab_sliver):
		tw \
				.parallel() \
				.tween_property(_tab_sliver, "offset_left", rest_left, 0.35) \
				.set_trans(Tween.TRANS_QUAD) \
				.set_ease(Tween.EASE_OUT)
		tw \
				.parallel() \
				.tween_property(_tab_sliver, "offset_right", rest_left + ONBOARDING_TAB_W, 0.35) \
				.set_trans(Tween.TRANS_QUAD) \
				.set_ease(Tween.EASE_OUT)
	await tw.finished


## Rest position: expanded is flush with the right edge (-400..0); the
## collapsed panel slides right until only a tab-width sliver shows.
func _panel_rest_left() -> float:
	return -ONBOARDING_TAB_W if _onboarding_collapsed else -ONBOARDING_WIDTH


func _panel_rest_right() -> float:
	return ONBOARDING_WIDTH - ONBOARDING_TAB_W if _onboarding_collapsed else 0.0


## Returns true when the toggle happened (so the TAB key is consumed).
func _toggle_onboarding_tab() -> bool:
	# Gate on the onboarding panel's own suppression: the computer and
	# mailbox suppress the rest of the HUD but deliberately keep the task
	# panel up, and TAB is how the player collapses it there.
	if (
		_onboarding_panel == null or not _onboarding_panel.visible
		or _onboarding_suppressed or not visible
	):
		return false
	_onboarding_collapsed = not _onboarding_collapsed
	_tab_sliver.collapsed = _onboarding_collapsed
	_tab_sliver.queue_redraw()
	var tw := create_tween()
	tw.set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	tw.tween_property(
		_onboarding_panel, "offset_left", _panel_rest_left(), 0.25
	)
	tw.parallel().tween_property(
		_onboarding_panel, "offset_right", _panel_rest_right(), 0.25
	)
	# The sliver glides with the panel's left edge: over the padded left
	# band at -400 when expanded, at the screen edge when collapsed.
	var sliver_left := (
		-ONBOARDING_TAB_W if _onboarding_collapsed else -ONBOARDING_WIDTH
	)
	tw.parallel().tween_property(
		_tab_sliver, "offset_left", sliver_left, 0.25
	)
	tw.parallel().tween_property(
		_tab_sliver, "offset_right", sliver_left + ONBOARDING_TAB_W, 0.25
	)
	return true


func _render_onboarding(
	progress: Dictionary,
	force_visible: bool = false,
	whole_task_complete: bool = false,
) -> void:
	# Suppression wins over everything: the computer view (and any other
	# full-screen UI) hides the whole HUD, and a mid-refresh progress
	# event must not pop the task panel back over it.
	_onboarding_panel.visible = (
		not _onboarding_suppressed
		and (
			force_visible
			or (not progress.get("completed", false) and not progress.get("skipped", false))
			or not (progress.get("pending_lessons", []) as Array).is_empty()
		)
	)
	var task := OnboardingManager.get_task(progress)
	# The collapse tab only applies to real tutorial tasks — lessons and
	# the day-end note show no edge marker.
	var tid := str(task.get("id", ""))
	_sliver_gate = (
		not progress.get("completed", false)
		and not progress.get("skipped", false)
		and not progress.get("day_end_active", false)
		and tid != ""
		and not tid.begins_with("lesson_")
	)
	if _tab_sliver:
		_tab_sliver.visible = _onboarding_panel.visible and _sliver_gate
	var text: String = tr(task.get("text", ""))
	var parts: Dictionary = task.get("parts", { })
	if whole_task_complete:
		for part in parts:
			text = text.replace("{%s}" % part, tr(part))
		text = "[s][color=#f4d350]%s[/color][/s]" % text
	elif parts.size() > 1:
		for part in parts:
			var done: bool = progress.get("completed_parts", { }).get(part, false)
			var label := tr(part)
			var spec = parts[part]
			if not done and spec is Dictionary:
				# Dict-spec parts can carry their own count/amount goals —
				# show live progress inline, e.g. "10 lemons (6/10)".
				var need_n := int(spec.get("count", 0))
				var need_amt := float(spec.get("amount", 0.0))
				if need_amt > 0.0:
					var amounts: Dictionary = progress.get("part_amounts", { })
					var have := int(floor(float(amounts.get(part, 0.0))))
					label = "%s (%d/%d)" % [label, mini(have, int(need_amt)), int(need_amt)]
				elif need_n > 1:
					var counts: Dictionary = progress.get("part_counts", { })
					var have_n := int(counts.get(part, 0))
					label = "%s (%d/%d)" % [label, mini(have_n, need_n), need_n]
			text = text.replace(
				"{%s}" % part,
				("[s][color=#f4d350]%s[/color][/s]" % label) if done else label,
			)
	else:
		for part in parts:
			text = text.replace("{%s}" % part, tr(part))
	var task_id: String = task.get("id", "")
	# Show count progress for tasks that require N occurrences (e.g. 3 cups).
	var required: int = int(task.get("required_count", 0))
	if required > 1:
		var placed := required if whole_task_complete else 0
		if not whole_task_complete:
			var counts: Dictionary = progress.get("part_counts", { })
			for part in parts:
				placed = maxi(placed, int(counts.get(part, 0)))
		text += "\n" + tr("Progress: %d / %d") % [mini(placed, required), required]
	if task_id == "mastery":
		var candidate: Dictionary = progress.get("active_recipe_candidates", { }).get("lemon", { })
		text += "\n" + tr("Streak: %d / 5") % int(candidate.get("streak", 0))
	if _onboarding_text.text == text:
		return
	_onboarding_text.text = text
	# Size the panel to the text content instead of a fixed height. The
	# RichTextLabel with fit_content reports its required height after the
	# text is set; defer so the layout updates first.
	call_deferred("_resize_onboarding_panel")


func _resize_onboarding_panel() -> void:
	if _onboarding_panel == null or not is_instance_valid(_onboarding_panel):
		return
	# The RichTextLabel's get_content_height gives the rendered text height.
	# Add padding (stylebox margins ~20px top+bottom) for the panel size.
	var text_h: float = float(_onboarding_text.get_content_height())
	var min_h: float = maxf(text_h + 20.0, 36.0)
	# Keep the panel vertically centered on the money HUD (spans y=10..130,
	# center 70) no matter how tall the task text gets.
	var center_y := 10.0 + float(CIRCLE_SIZE) * 0.5
	_onboarding_panel.offset_top = center_y - min_h * 0.5
	_onboarding_panel.offset_bottom = center_y + min_h * 0.5
	if _tab_sliver:
		_tab_sliver.offset_top = _onboarding_panel.offset_top
		_tab_sliver.offset_bottom = _onboarding_panel.offset_bottom


## HUD persists with main.tscn: drop per-session toast bookkeeping and any
## discovery popup still on screen so neither leaks into the next game.
func _on_session_ended() -> void:
	_upgrade_toast_claimed.clear()
	if _discovery_tween != null and _discovery_tween.is_valid():
		_discovery_tween.kill()
	_discovery_tween = null
	if _discovery_overlay != null:
		_discovery_overlay.visible = false
	if _discovery_player != null:
		_discovery_player.stop()
	EventBus.announcement_open = false


func _on_discovery(stand: StandUnit, title: String, detail: String) -> void:
	if stand != _stand or _discovery_overlay == null:
		return
	_discovery_title.text = tr(title)
	_discovery_detail.text = tr(detail)
	_discovery_overlay.visible = true
	_discovery_overlay.modulate.a = 1.0
	EventBus.announcement_open = true

	var duration := 4.0
	if _discovery_player.stream != null:
		duration = _discovery_player.stream.get_length()
	_discovery_player.play()

	if _discovery_tween != null and _discovery_tween.is_valid():
		_discovery_tween.kill()
	var tween := create_tween()
	_discovery_tween = tween
	tween.tween_interval(duration)
	tween.tween_property(_discovery_overlay, "modulate:a", 0.0, 0.5)
	tween.tween_callback(
		func():
			_discovery_overlay.visible = false
			EventBus.announcement_open = false,
	)


func _animate_floating_label(label: Label, start_pos: Vector2, drift_y: float) -> void:
	## Shared "pop in, hold, drift, fade out" animation for money/popularity
	## change labels. Matches the same pacing on both.
	label.position = start_pos
	label.modulate.a = 0.0
	label.scale = Vector2(0.5, 0.5)
	var tw := create_tween()
	tw.set_parallel(true)
	tw.tween_property(label, "modulate:a", 1.0, 0.15)
	tw \
			.tween_property(label, "scale", Vector2(1.2, 1.2), 0.25) \
			.set_trans(Tween.TRANS_BACK) \
			.set_ease(Tween.EASE_OUT)
	tw \
			.chain() \
			.tween_property(label, "scale", Vector2.ONE, 0.15) \
			.set_trans(Tween.TRANS_QUAD) \
			.set_ease(Tween.EASE_OUT)
	tw.chain().tween_interval(0.4)
	tw.chain().tween_property(label, "modulate:a", 0.0, 0.6)
	tw.parallel().tween_property(label, "position:y", start_pos.y + drift_y, 0.6)
	tw.chain().tween_callback(label.queue_free)


func _show_money_gain(amount: float, new_total: float) -> void:
	if _main_panel == null:
		return
	# Replace existing gain label if a new income event comes in.
	if _gain_label != null and is_instance_valid(_gain_label):
		_gain_label.queue_free()
	# +$X.XX pops in to the right of the money, holds, drifts up, then fades.
	_gain_label = _make_label("+$%.2f" % amount, 32, AMATIC_FONT, Color(0.3, 1.0, 0.4))
	_gain_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	# Position right after the money panel edge, same vertical position.
	var money_pos := _money_label.global_position - _main_panel.global_position
	var start_pos := Vector2(_main_panel.size.x + 12.0, money_pos.y)
	_main_panel.add_child(_gain_label)
	_animate_floating_label(_gain_label, start_pos, -20.0)
	# Money label: count up after +x appears.
	var old_val := _prev_money
	_money_label.text = "$%.2f" % old_val
	var mt := create_tween()
	mt.tween_interval(0.4)
	mt.tween_method(
		func(t: float) -> void:
			_money_label.text = "$%.2f" % lerpf(old_val, new_total, t),
		0.0,
		1.0,
		0.5,
	)
	mt.tween_callback(
		func() -> void:
			_money_label.text = "$%.2f" % new_total
			_update_hud_size(),
	)


func _on_npc_tip(amount: float, npc_name: String) -> void:
	## Regular-customer tip toast — sits just below the popularity bar.
	if _main_panel == null or _pop_panel == null:
		return
	var text := "%s tipped +$%.2f" % [npc_name if npc_name != "" else "Loyal customer", amount]
	var lbl := _make_label(text, 26, AMATIC_FONT, Color(1.0, 0.75, 0.3))
	lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	var start_pos := Vector2(8.0, _pop_panel.offset_top + POP_BAR_HEIGHT + 8.0)
	_main_panel.add_child(lbl)
	_animate_floating_label(lbl, start_pos, 20.0)


func _on_npc_regular_unlocked(npc_name: String, rarity: String) -> void:
	## "Became loyal" toast in the stack under the time cluster — edge
	## colored by the NPC's rarity so an elite reads differently.
	if npc_name == "":
		return
	var color: Color = NpcRoster.RARITY_NAME_COLORS.get(rarity, Color.WHITE)
	_show_toast(tr("%s is now a loyal customer!") % npc_name, color)

func _show_toast(text: String, accent: Color) -> void:
	if _toast_box == null:
		return
	while _toast_box.get_child_count() >= 4:
		var oldest := _toast_box.get_child(0)
		_toast_box.remove_child(oldest)
		oldest.queue_free()
	var pc := PanelContainer.new()
	pc.mouse_filter = Control.MOUSE_FILTER_IGNORE
	# Hug the text width instead of stretching — each toast is only as
	# wide as its message.
	pc.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	var st := StyleBoxFlat.new()
	st.bg_color = Color(0.05, 0.055, 0.07, 0.92)
	st.border_width_right = 4
	st.border_color = accent
	st.corner_radius_top_right = 4
	st.corner_radius_bottom_right = 4
	st.content_margin_left = 12.0
	st.content_margin_right = 12.0
	st.content_margin_top = 6.0
	st.content_margin_bottom = 6.0
	pc.add_theme_stylebox_override("panel", st)
	var lbl := _make_label(text, 22, AMATIC_FONT, Color(0.95, 0.93, 0.88))
	pc.add_child(lbl)
	# Manual stacking — a container would reset positions mid-slide.
	var y := 0.0
	for child in _toast_box.get_children():
		var c := child as Control
		y = maxf(y, c.position.y + maxf(c.size.y, c.get_combined_minimum_size().y) + 6.0)
	# Slide in from the physical screen edge, same motion language as
	# the tutorial tasks sliding in from the right.
	pc.position = Vector2(-pc.get_combined_minimum_size().x - 24.0, y)
	_toast_box.add_child(pc)
	AudioManager.play_sfx_ui("pop")
	var weak: WeakRef = weakref(pc)
	var tw := create_tween()
	tw.tween_property(pc, "position:x", 0.0, 0.35) 		.set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)
	get_tree().create_timer(4.2).timeout.connect(
		func():
			var node: Variant = weak.get_ref()
			if node == null:
				return
			var fade := (node as Node).create_tween()
			fade.tween_property((node as Control), "modulate:a", 0.0, 0.6)
			fade.tween_callback((node as Node).queue_free),
	)

## Fires one toast per newly claimable upgrade tier on the local stand.
## Keyed on the claimable transition per level because the fruit branch's
## counter resets per fruit — a raw value-crossing check would re-fire.
func _check_upgrade_toasts(stand: StandUnit) -> void:
	if stand == null:
		return
	for b in UpgradeManager.get_branches():
		var bid := str(b.get("id", ""))
		var p := UpgradeManager.get_branch_progress(bid, stand)
		if p.is_empty():
			continue
		var skey := "%s|%s" % [stand.name, bid]
		var level := int(p.get("level", 0))
		var key := "%s|%d" % [skey, level]
		if not _upgrade_toast_seeded.get(skey, false):
			_upgrade_toast_seeded[skey] = true
			if bool(p.get("claimable", false)):
				_upgrade_toast_claimed[key] = true
			continue
		if bool(p.get("claimable", false)) and not _upgrade_toast_claimed.get(key, false):
			_upgrade_toast_claimed[key] = true
			var rewards: Array = b.get("rewards", [])
			if level < rewards.size():
				_show_toast(
					tr("Upgrade available: %s") % tr(str(rewards[level])),
					b.get("color", Color(0.95, 0.82, 0.37)) as Color,
				)


func _show_popularity_change(delta: float) -> void:
	if _main_panel == null or _pop_panel == null:
		return
	if _pop_delta_label != null and is_instance_valid(_pop_delta_label):
		_pop_delta_label.queue_free()
	var text := "+%.0f" % delta if delta > 0.0 else "%.0f" % delta
	var color := Color(0.95, 0.25, 0.95) if delta > 0.0 else Color(1.0, 0.35, 0.35)
	_pop_delta_label = _make_label(text, 26, AMATIC_FONT, color)
	_pop_delta_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	_pop_delta_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	# Same horizontal placement as the money gain label: just outside the
	# right edge of the main panel.
	var start_x := _main_panel.size.x + 12.0
	var start_y := _pop_panel.offset_top + (POP_BAR_HEIGHT - 26.0) * 0.5
	var start_pos := Vector2(start_x, start_y)
	var drift := -20.0 if delta > 0.0 else 20.0
	_main_panel.add_child(_pop_delta_label)
	_animate_floating_label(_pop_delta_label, start_pos, drift)


func _refresh() -> void:
	# Money is refreshed separately in set_stand() once a stand is assigned.
	_on_weather(GameState.temperature)
	_on_day_phase_changed(DayManager.current_phase, DayManager.day_number)


func set_hud_visible(vis: bool, suppress_onboarding: bool = true) -> void:
	_hud_suppressed = not vis
	_onboarding_suppressed = not vis and suppress_onboarding
	if _main_panel:
		_main_panel.visible = vis
	if _hint_box:
		_hint_box.visible = vis
	# The contents line ("[3 Lemon · 2 sugar]") is a sibling of _hint_box in
	# the container; hiding only the box left it floating over full-screen UI.
	if _hint_container:
		_hint_container.visible = vis
	if _crosshair:
		_crosshair.visible = vis
	if _onboarding_panel:
		# Same visibility rule as _render_onboarding: a finished/skipped
		# tutorial still shows queued lesson prompts — restoring the HUD
		# used to drop them.
		var progress: Dictionary = _stand.onboarding_progress if _stand != null else { }
		_onboarding_panel.visible = (
			not _onboarding_suppressed and not progress.is_empty()
			and (
				not (progress.get("completed", false) or progress.get("skipped", false))
				or not (progress.get("pending_lessons", []) as Array).is_empty()
			)
		)
		if _tab_sliver:
			_tab_sliver.visible = _onboarding_panel.visible and _sliver_gate

# ─── Throw Charge Bar ───


func _build_throw_charge_bar() -> void:
	_throw_charge_bar = ProgressBar.new()
	_throw_charge_bar.name = "ThrowChargeBar"
	_throw_charge_bar.min_value = 0.0
	_throw_charge_bar.max_value = 1.0
	_throw_charge_bar.value = 0.0
	_throw_charge_bar.custom_minimum_size = Vector2(80, 6)
	_throw_charge_bar.show_percentage = false
	_throw_charge_bar.visible = false
	_throw_charge_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	# Position below the crosshair (center of screen, offset down).
	_throw_charge_bar.anchor_left = 0.5
	_throw_charge_bar.anchor_top = 0.5
	_throw_charge_bar.anchor_right = 0.5
	_throw_charge_bar.anchor_bottom = 0.5
	_throw_charge_bar.offset_left = -40.0
	_throw_charge_bar.offset_top = 16.0
	_throw_charge_bar.offset_right = 40.0
	_throw_charge_bar.offset_bottom = 22.0
	# Style: minimal bar with golden fill.
	var bg := StyleBoxFlat.new()
	bg.bg_color = Color(0, 0, 0, 0.5)
	bg.set_corner_radius_all(3)
	_throw_charge_bar.add_theme_stylebox_override("background", bg)
	var fill := StyleBoxFlat.new()
	fill.bg_color = Color(1, 0.85, 0.3, 0.9)
	fill.set_corner_radius_all(3)
	_throw_charge_bar.add_theme_stylebox_override("fill", fill)
	add_child(_throw_charge_bar)


func _on_throw_charge(charge: float, active: bool) -> void:
	if _throw_charge_bar == null:
		return
	_throw_charge_bar.visible = active
	_throw_charge_bar.value = charge
