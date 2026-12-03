extends Control
## 2D lobby UI overlay. Lives inside main.tscn on top of the 3D world.
## Both panels (customize + lobby) are on the left side. The 3D world
## is visible on the right. Player models look at the camera and can
## be spun by clicking and dragging on the 3D viewport area.

const HOVER_POP: float = 1.12

@onready var _eye_button: Button = $LeftContainer/LobbyPanel/VBox/RoomRow/EyeButton
@onready var _room_code_label: Label = $LeftContainer/LobbyPanel/VBox/RoomRow/RoomCodeLabel
@onready var _copy_button: Button = $LeftContainer/LobbyPanel/VBox/RoomRow/CopyButton
@onready var _invite_button: Button = $LeftContainer/LobbyPanel/VBox/RoomRow/InviteButton
@onready var _switch_button: Button = $LeftContainer/LobbyPanel/VBox/SwitchRow/SwitchButton
@onready var _stand1_list: VBoxContainer = (
	$LeftContainer/LobbyPanel/VBox/PlayersRow/Stand1Col/Stand1List
)
@onready var _stand2_list: VBoxContainer = (
	$LeftContainer/LobbyPanel/VBox/PlayersRow/Stand2Col/Stand2List
)
@onready var _ready_button: Button = $LeftContainer/BottomRow/ReadyButton
@onready var _start_button: Button = $LeftContainer/BottomRow/StartButton
@onready var _start_spacer: Control = $LeftContainer/BottomRow/RightSpacer
@onready var _back_button: Button = $LeftContainer/BottomRow/BackButton
@onready var _version_label: Label = $VersionLabel
@onready var _customize_panel: PanelContainer = $LeftContainer/CustomizePanel
@onready var _lobby_panel: PanelContainer = $LeftContainer/LobbyPanel
@onready var _lobby_tab: Button = $LeftContainer/CustomizePanel/OptionsCol/TabRow/LobbyTab
@onready var _customize_tab: Button = $LeftContainer/CustomizePanel/OptionsCol/TabRow/CustomizeTab
@onready var _customize_title: HBoxContainer = $LeftContainer/CustomizePanel/OptionsCol/Title
@onready var _gender_row: HBoxContainer = $LeftContainer/CustomizePanel/OptionsCol/GenderRow
@onready var _random_button: Button = $LeftContainer/CustomizePanel/OptionsCol/RandomButton

# Customization UI — left column (under Male)
@onready var _male_button: Button = $LeftContainer/CustomizePanel/OptionsCol/GenderRow/MaleButton
@onready var _female_button: Button = (
	$LeftContainer/CustomizePanel/OptionsCol/GenderRow/FemaleButton
)
@onready var _columns_row: HBoxContainer = $LeftContainer/CustomizePanel/OptionsCol/ColumnsRow

# New single-line avatar controls (built dynamically).
var _hair_name_lbl: Label = null
var _eyebrow_name_lbl: Label = null
var _head_slider: HSlider = null
var _appearance_name_lbl: Label = null

const GENDER_NAMES: Array[String] = ["Male", "Female"]

## PlayerVisuals nodes in the 3D world. Customization applies to ALL of
## them so the player sees their character regardless of which stand
## the camera is looking at.
var _player_visuals: Array[PlayerVisuals] = []

## Signal emitted when the local player switches stands in the lobby.
## main.gd connects to this to tween the LobbyCamera.
signal stand_switched(stand_index: int)
signal return_to_menu_requested

const STAND_NAMES: Array[String] = ["Stand 1", "Stand 2"]

# Customization state
var _is_male: bool = true
var _hair_index: int = 0
var _hair_color: Color = Color(0.4, 0.25, 0.15) # medium brown
var _eyebrow_index: int = 0
var _eyebrow_color: Color = Color(0.05, 0.03, 0.02) # black
var _shirt_color: Color = Color(0.8, 0.2, 0.2) # red
var _pants_color: Color = Color(0.2, 0.3, 0.8) # blue
var _shoes_color: Color = Color(0.2, 0.5, 0.3) # green
var _head_size_index: int = 4 # 0-8, maps to 0.5x - 2.0x (index 4 = 1.3x default)
# TRANSPARENT = "not chosen" — house colors are picked in the morning hub,
# not the lobby, so the lobby must not inject palette defaults into the
# customization broadcast (doing so repaints the house on any change).
var _wall_color: Color = Color.TRANSPARENT
var _roof_color: Color = Color.TRANSPARENT
var _skin_color: Color = Color(0.98, 0.87, 0.75) # light

const HEAD_SIZE_MIN: float = 0.5
const HEAD_SIZE_MAX: float = 2.0
const HEAD_SIZE_STEPS: int = 9

const WALL_COLOR_NAMES: Array[String] = ["Cream", "Salmon", "Sky", "Sage", "Lilac"]
const ROOF_COLOR_NAMES: Array[String] = ["Brown", "Grey", "Green", "Blue", "Yellow"]
const NAME_WIDTH: float = 90.0
const ARROW_SIZE: float = 36.0
const COLOR_PICKER_SIZE: float = 40.0
const OPTION_FONT_SIZE: int = 24
const ROW_SEPARATION: float = 5.0

# ── State ─────────────────────────────────────────────────────────────────────
var _room_visible: bool = false
var _current_stand: int = 0
var _color_manager: Node = null

# ── Drag-to-spin state ────────────────────────────────────────────────────────
var _dragging: bool = false
var _drag_last_x: float = 0.0
var _model_yaw_offset: float = 0.0
## Original transforms of the player models from the scene, saved so
## yaw can be applied on top of them without losing base rotation.
var _model_base_transforms: Array[Transform3D] = []


## Called by main.gd to provide PlayerVisuals nodes from the 3D world.
func set_player_visuals(models: Array[PlayerVisuals]) -> void:
	_player_visuals = models
	_model_base_transforms.clear()
	for pv in _player_visuals:
		if pv:
			_model_base_transforms.append(pv.transform)
		else:
			_model_base_transforms.append(Transform3D.IDENTITY)
	# Now that the lobby is actually entered, default to stand 1 and refresh.
	# This can't happen in _ready because the roster isn't populated yet.
	_default_to_stand_1()
	_refresh()


## Called by main.gd to set the look-at target (the lobby camera) so
## player models track it with their eyes.
func set_look_at_target(target: Node3D) -> void:
	for pv in _player_visuals:
		if pv:
			pv.look_at_target = target


## Apply main menu visual style: blur/dim overlay, transparent panels,
## flat buttons with hover pop effects, white text with drop shadows.
func _apply_menu_style() -> void:
	# 1. Add blur + dim overlay on the left side (matching main menu).
	var bbc := BackBufferCopy.new()
	bbc.copy_mode = BackBufferCopy.COPY_MODE_VIEWPORT
	add_child(bbc)

	var blur_shader := load("res://shaders/ui_blur.gdshader") as Shader
	var blur_panel := ColorRect.new()
	# Keep the blur/dim overlay on the left side only so the 3D player preview
	# on the right is not obscured. 500 px covers the panel plus a small margin.
	blur_panel.anchor_left = 0.0
	blur_panel.anchor_top = 0.0
	blur_panel.anchor_right = 0.0
	blur_panel.anchor_bottom = 1.0
	blur_panel.offset_left = 0.0
	blur_panel.offset_top = 0.0
	blur_panel.offset_right = 500.0
	blur_panel.offset_bottom = 0.0
	blur_panel.grow_vertical = Control.GROW_DIRECTION_BOTH
	blur_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var blur_mat := ShaderMaterial.new()
	blur_mat.shader = blur_shader
	blur_mat.set_shader_parameter("blur_radius", 12.0)
	blur_mat.set_shader_parameter("fade_start", 0.35)
	blur_panel.material = blur_mat
	blur_panel.color = Color(0, 0, 0, 0)
	add_child(blur_panel)

	var dim_shader := load("res://shaders/ui_dim_fade.gdshader") as Shader
	var dim_panel := ColorRect.new()
	dim_panel.anchor_left = 0.0
	dim_panel.anchor_top = 0.0
	dim_panel.anchor_right = 0.0
	dim_panel.anchor_bottom = 1.0
	dim_panel.offset_left = 0.0
	dim_panel.offset_top = 0.0
	dim_panel.offset_right = 500.0
	dim_panel.offset_bottom = 0.0
	dim_panel.grow_vertical = Control.GROW_DIRECTION_BOTH
	dim_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var dim_mat := ShaderMaterial.new()
	dim_mat.shader = dim_shader
	dim_mat.set_shader_parameter("dim_color", Color(0, 0, 0, 0.35))
	dim_mat.set_shader_parameter("fade_start", 0.35)
	dim_panel.material = dim_mat
	dim_panel.color = Color(0, 0, 0, 0)
	add_child(dim_panel)

	# Move LeftContainer to be on top of blur/dim.
	move_child(_get_node("LeftContainer"), -1)

	# 2. Remove panel backgrounds — make transparent.
	var customize_panel: PanelContainer = $LeftContainer/CustomizePanel
	var lobby_panel: PanelContainer = $LeftContainer/LobbyPanel
	var empty_sb := StyleBoxEmpty.new()
	customize_panel.add_theme_stylebox_override("panel", empty_sb)
	lobby_panel.add_theme_stylebox_override("panel", empty_sb)

	# 3. Style all labels: white text, larger fonts.
	_style_labels_recursive(customize_panel)
	_style_labels_recursive(lobby_panel)

	# 4. Style main buttons: flat, white text, drop shadow, hover pop.
	var main_buttons: Array[Button] = [
		_start_button,
		_back_button,
		_switch_button,
		_invite_button,
		_copy_button,
		_eye_button,
		_lobby_tab,
		_customize_tab,
	]
	for btn in main_buttons:
		if btn:
			_make_flat_button(btn)
			_add_drop_shadow(btn)
			_setup_hover_effect(btn)
			btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.85))
			btn.add_theme_color_override("font_hover_color", Color(1, 0.95, 0.7, 1))
			btn.add_theme_font_size_override("font_size", 24)

	# The room-code eye button uses a system fallback font so the
	# show/hide symbols (◉ / ◎) render even when the menu font lacks glyphs.
	_eye_button.add_theme_font_override("font", SystemFont.new())

	# Ready button: pop effect + shadow, but no hover color change.
	_make_flat_button(_ready_button)
	_add_drop_shadow(_ready_button)
	_setup_hover_pop_only(_ready_button)
	_ready_button.add_theme_font_size_override("font_size", 30)
	_start_button.add_theme_font_size_override("font_size", 30)
	_back_button.add_theme_font_size_override("font_size", 26)

	# 5. Style arrow buttons: flat, smaller, white text.
	var arrow_buttons := _find_all_buttons_recursive(customize_panel)
	for btn in arrow_buttons:
		if btn not in main_buttons:
			_make_flat_button(btn)
			_setup_hover_effect(btn)
			btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
			btn.add_theme_color_override("font_hover_color", Color(1, 0.95, 0.7, 1))

	# Randomize button.
	var random_btn: Button = $LeftContainer/CustomizePanel/OptionsCol/RandomButton
	if random_btn:
		_make_flat_button(random_btn)
		_add_drop_shadow(random_btn)
		_setup_hover_effect(random_btn)
		random_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.85))
		random_btn.add_theme_color_override("font_hover_color", Color(1, 0.95, 0.7, 1))
		random_btn.add_theme_font_size_override("font_size", 24)

	# 6. Hide the lobby title (stand name is now in the Stand 1 header).
	var title_container: HBoxContainer = $LeftContainer/CustomizePanel/OptionsCol/Title
	title_container.visible = false

	# 7. Style separators to be subtle white.
	for sep in [
		_get_node("LeftContainer/LobbyPanel/VBox/Sep1"),
		_get_node("LeftContainer/Sep2"),
		_get_node("LeftContainer/LobbyPanel/VBox/PlayersRow/StandSep"),
		_get_node("LeftContainer/CustomizePanel/OptionsCol/TabSep"),
	]:
		if sep is ColorRect:
			(sep as ColorRect).color = Color(1, 1, 1, 0.15)

	# 8. Style stand headers.
	var s1h: Label = $LeftContainer/LobbyPanel/VBox/SwitchRow/Stand1Header
	var s2h: Label = $LeftContainer/LobbyPanel/VBox/SwitchRow/Stand2Header
	s1h.add_theme_color_override("font_color", Color(1, 0.95, 0.7, 0.9))
	s2h.add_theme_color_override("font_color", Color(1, 0.95, 0.7, 0.9))
	s1h.add_theme_font_size_override("font_size", 20)
	s2h.add_theme_font_size_override("font_size", 20)

	# 9. Style the skin color slider so the grabber reaches the track ends at 0/1.
	var skin_slider: HSlider = (
		$LeftContainer/CustomizePanel/OptionsCol/ColumnsRow/RightCol/SkinColorRow/SkinColorSlider
		as HSlider
	)
	if skin_slider:
		var slider_box := StyleBoxFlat.new()
		slider_box.bg_color = Color(0.12, 0.15, 0.22, 0.7)
		slider_box.corner_radius_top_left = 4
		slider_box.corner_radius_top_right = 4
		slider_box.corner_radius_bottom_left = 4
		slider_box.corner_radius_bottom_right = 4
		slider_box.content_margin_left = 6.0
		slider_box.content_margin_right = 6.0
		skin_slider.add_theme_stylebox_override("slider", slider_box)
		var grabber_box := StyleBoxFlat.new()
		grabber_box.bg_color = Color(0.9, 0.95, 1.0, 1.0)
		grabber_box.corner_radius_top_left = 6
		grabber_box.corner_radius_top_right = 6
		grabber_box.corner_radius_bottom_left = 6
		grabber_box.corner_radius_bottom_right = 6
		grabber_box.content_margin_left = 5.0
		grabber_box.content_margin_right = 5.0
		skin_slider.add_theme_stylebox_override("grabber", grabber_box)
		skin_slider.add_theme_stylebox_override("grabber_highlight", grabber_box)
		skin_slider.add_theme_stylebox_override("grabber_pressed", grabber_box)

	# 10. Version label: subtle white.
	_version_label.add_theme_color_override("font_color", Color(1, 1, 1, 0.3))


## Adapt the lobby layout based on the game mode.
## Solo: hide stand 2, switch, invite. Single stand only.
## Co-op: hide stand 2, switch. Single stand, invite friends.
## Versus: show both stands, switch, invite.
func apply_mode_layout() -> void:
	var mode: int = LobbyManager.game_mode
	var is_versus := mode == GameState.GameMode.VERSUS
	# Stand 2 column + header + separator.
	var stand2_col: VBoxContainer = $LeftContainer/LobbyPanel/VBox/PlayersRow/Stand2Col
	var stand2_header: Label = $LeftContainer/LobbyPanel/VBox/SwitchRow/Stand2Header
	var stand_sep: ColorRect = $LeftContainer/LobbyPanel/VBox/PlayersRow/StandSep
	stand2_col.visible = is_versus
	stand2_header.visible = is_versus
	stand_sep.visible = is_versus
	# Switch button only makes sense in Versus.
	_switch_button.visible = is_versus
	_invite_button.visible = true
	var copy_invite_sep: Label = $LeftContainer/LobbyPanel/VBox/RoomRow/CopyInviteSep
	copy_invite_sep.visible = true
	# Stand 1 header: always show the stand/save name.
	var stand1_header: Label = $LeftContainer/LobbyPanel/VBox/SwitchRow/Stand1Header
	stand1_header.text = GameState.stand_name
	stand1_header.add_theme_font_size_override("font_size", 26)
	stand1_header.add_theme_color_override("font_color", Color(1, 0.9, 0.3, 1))
	# Stand 2 header: same styling (already declared above).
	stand2_header.add_theme_font_size_override("font_size", 26)
	stand2_header.add_theme_color_override("font_color", Color(1, 0.9, 0.3, 1))
	# Set stand 2 header text — in versus, it's the rival's stand.
	if is_versus:
		stand2_header.text = "Rival Stand"
	else:
		stand2_header.text = ""


## Build a silhouette icon for the given game mode.
func _build_mode_icon(mode: int) -> Control:
	var count := 1
	var vs := false
	match mode:
		GameState.GameMode.COOP:
			count = 4
		GameState.GameMode.VERSUS:
			count = 2
			vs = true
	return _build_silhouette_icon(count, vs)


## Build a person silhouette icon group.
func _build_silhouette_icon(count: int, vs: bool) -> Control:
	var container := HBoxContainer.new()
	container.add_theme_constant_override("separation", 4)
	container.alignment = BoxContainer.ALIGNMENT_CENTER
	if vs:
		var left := HBoxContainer.new()
		left.add_theme_constant_override("separation", 2)
		for i in count:
			left.add_child(_PersonSilhouette.new())
		container.add_child(left)
		var vs_label := Label.new()
		vs_label.text = "VS"
		vs_label.add_theme_font_size_override("font_size", 14)
		vs_label.add_theme_color_override("font_color", Color(1, 0.9, 0.3, 0.8))
		container.add_child(vs_label)
		var right := HBoxContainer.new()
		right.add_theme_constant_override("separation", 2)
		for i in count:
			right.add_child(_PersonSilhouette.new())
		container.add_child(right)
	else:
		for i in count:
			container.add_child(_PersonSilhouette.new())
	return container


## Recursively style all labels in a node tree: white text.
func _style_labels_recursive(node: Node) -> void:
	if node is Label:
		var lbl := node as Label
		var current_color: Color = lbl.get_theme_color("font_color")
		# If it's a small label (font_size <= 14), keep it dimmer.
		var fs: int = lbl.get_theme_font_size("font_size")
		if fs <= 13:
			lbl.add_theme_color_override("font_color", Color(0.8, 0.8, 0.8, 0.9))
		else:
			lbl.add_theme_color_override("font_color", Color(1, 1, 1, 0.9))
	for child in node.get_children():
		_style_labels_recursive(child)


## Find all Button nodes recursively in a tree.
func _find_all_buttons_recursive(node: Node) -> Array[Button]:
	var result: Array[Button] = []
	if node is Button:
		result.append(node as Button)
	for child in node.get_children():
		result.append_array(_find_all_buttons_recursive(child))
	return result


## Style an HSlider with a custom flat look: thin track + circular grabber.
func _style_slider(slider: HSlider) -> void:
	slider.add_theme_constant_override("center_grabber", 1)
	# Track: thin, semi-transparent white with rounded corners.
	var track := StyleBoxFlat.new()
	track.bg_color = Color(1, 1, 1, 0.15)
	track.set_corner_radius_all(3)
	track.content_margin_top = 6.0
	track.content_margin_bottom = 6.0
	slider.add_theme_stylebox_override("slider", track)
	# Grabber area (filled portion to the left of grabber): lemon yellow.
	var grab_area := StyleBoxFlat.new()
	grab_area.bg_color = Color(1, 0.85, 0.2, 0.7)
	grab_area.set_corner_radius_all(3)
	grab_area.content_margin_top = 6.0
	grab_area.content_margin_bottom = 6.0
	slider.add_theme_stylebox_override("grabber_area", grab_area)
	var grab_area_hl := StyleBoxFlat.new()
	grab_area_hl.bg_color = Color(1, 0.85, 0.2, 0.9)
	grab_area_hl.set_corner_radius_all(3)
	grab_area_hl.content_margin_top = 6.0
	grab_area_hl.content_margin_bottom = 6.0
	slider.add_theme_stylebox_override("grabber_area_highlight", grab_area_hl)
	# Lemon emoji grabber (set asynchronously via SubViewport rendering).
	_set_slider_emoji_icons(slider)


## Create a circular icon texture at runtime for slider grabbers.
func _make_circle_icon(size: int, fill: Color, border: Color, border_width: int) -> Texture2D:
	var img := Image.create(size, size, false, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))
	var center := Vector2(size / 2.0, size / 2.0)
	var radius: float = size / 2.0 - border_width
	for y in size:
		for x in size:
			var d := Vector2(x, y).distance_to(center)
			if d <= radius:
				img.set_pixel(x, y, fill)
			elif d <= radius + border_width:
				img.set_pixel(x, y, border)
	var tex := ImageTexture.create_from_image(img)
	return tex


## Set lemon emoji icons on a slider, rendered via SubViewport (async).
func _set_slider_emoji_icons(slider: HSlider) -> void:
	var grabber := await _render_emoji_texture("🍋", 16)
	var grabber_hl := await _render_emoji_texture("🍋", 20)
	if not is_instance_valid(slider):
		return
	if grabber != null:
		slider.add_theme_icon_override("grabber", grabber)
	if grabber_hl != null:
		slider.add_theme_icon_override("grabber_highlight", grabber_hl)
	slider.add_theme_icon_override(
		"grabber_disabled",
		_make_circle_icon(12, Color(0.5, 0.5, 0.5, 0.5), Color(0, 0, 0, 0), 0),
	)


## Render an emoji to a texture via a SubViewport Label (supports emoji fallback).
## Renders at high resolution, removes dark outline pixels, then uses GPU scaling.
func _render_emoji_texture(emoji: String, font_size: int) -> Texture2D:
	var sz := 128
	var vp := SubViewport.new()
	vp.size = Vector2(sz, sz)
	vp.transparent_bg = true
	vp.render_target_clear_mode = SubViewport.CLEAR_MODE_ALWAYS
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var lbl := Label.new()
	lbl.text = emoji
	lbl.add_theme_font_size_override("font_size", 96)
	lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	lbl.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	lbl.size = Vector2(sz, sz)
	vp.add_child(lbl)
	add_child(vp)
	await get_tree().process_frame
	await get_tree().process_frame
	var img := vp.get_texture().get_image()
	vp.queue_free()
	if img == null:
		# Headless/no-GPU environments can't render SubViewports.
		return null
	# Remove dark outline pixels: make near-black pixels transparent.
	_remove_dark_outline(img)
	var tex := ImageTexture.create_from_image(img)
	tex.set_size_override(Vector2(font_size + 8, font_size + 8))
	return tex


## Remove dark outline pixels from an emoji render by making them transparent.
func _remove_dark_outline(img: Image) -> void:
	if img == null:
		return
	var w := img.get_width()
	var h := img.get_height()
	for y in h:
		for x in w:
			var c := img.get_pixel(x, y)
			# If pixel is dark (low brightness) and not fully transparent,
			# fade it out based on darkness.
			var brightness := (c.r + c.g + c.b) / 3.0
			if brightness < 0.25 and c.a > 0.0:
				img.set_pixel(x, y, Color(c.r, c.g, c.b, brightness * c.a * 2.0))


## Remove all stylebox backgrounds so the button looks like plain text.
func _make_flat_button(btn: Button) -> void:
	if btn == null:
		return
	var empty := StyleBoxEmpty.new()
	btn.add_theme_stylebox_override("normal", empty)
	btn.add_theme_stylebox_override("hover", empty)
	btn.add_theme_stylebox_override("pressed", empty)
	btn.add_theme_stylebox_override("focus", empty)
	btn.add_theme_stylebox_override("disabled", empty)


## Add a drop shadow to a button's text.
func _add_drop_shadow(btn: Button) -> void:
	if btn == null:
		return
	btn.add_theme_color_override("shadow_color", Color(0, 0, 0, 0.6))
	btn.add_theme_constant_override("shadow_offset_x", 2)
	btn.add_theme_constant_override("shadow_offset_y", 2)
	btn.add_theme_constant_override("shadow_outline_size", 4)


## Wire hover sound + pop animation for a button.
func _setup_hover_effect(btn: Button) -> void:
	if btn == null:
		return
	var base_scale := btn.scale
	btn.set_meta("_base_scale", base_scale)
	btn.mouse_entered.connect(
		func():
			if btn.disabled:
				return
			AudioManager.play_sfx_ui("hoverui", 1.0, 0.0)
			if btn.has_meta("_hover_tween") and btn.get_meta("_hover_tween") is Tween:
				(btn.get_meta("_hover_tween") as Tween).kill()
			btn.pivot_offset = Vector2(btn.size.x / 2.0, btn.size.y / 2.0)
			var tw := create_tween()
			btn.set_meta("_hover_tween", tw)
			tw.set_parallel(true)
			tw.tween_property(btn, "scale", base_scale * HOVER_POP, 0.06) \
					.set_ease(Tween.EASE_OUT)
			tw.tween_property(btn, "modulate", Color(1.0, 0.95, 0.7), 0.06) \
					.set_ease(Tween.EASE_OUT),
	)
	btn.mouse_exited.connect(
		func():
			if btn.has_meta("_hover_tween") and btn.get_meta("_hover_tween") is Tween:
				(btn.get_meta("_hover_tween") as Tween).kill()
			btn.pivot_offset = Vector2(btn.size.x / 2.0, btn.size.y / 2.0)
			var tw := create_tween()
			btn.set_meta("_hover_tween", tw)
			tw.set_parallel(true)
			tw.tween_property(btn, "scale", base_scale, 0.08) \
					.set_ease(Tween.EASE_OUT)
			tw.tween_property(btn, "modulate", Color.WHITE, 0.08) \
					.set_ease(Tween.EASE_OUT),
	)
	btn.pressed.connect(
		func():
			AudioManager.play_sfx_ui("click", 1.0, 0.0),
	)


## Wire hover sound + pop animation only (no modulate color change).
func _setup_hover_pop_only(btn: Button) -> void:
	if btn == null:
		return
	var base_scale := btn.scale
	btn.set_meta("_base_scale", base_scale)
	btn.mouse_entered.connect(
		func():
			if btn.disabled:
				return
			AudioManager.play_sfx_ui("hoverui", 1.0, 0.0)
			if btn.has_meta("_hover_tween") and btn.get_meta("_hover_tween") is Tween:
				(btn.get_meta("_hover_tween") as Tween).kill()
			btn.pivot_offset = Vector2(btn.size.x / 2.0, btn.size.y / 2.0)
			var tw := create_tween()
			btn.set_meta("_hover_tween", tw)
			tw.tween_property(btn, "scale", base_scale * HOVER_POP, 0.06) \
					.set_ease(Tween.EASE_OUT),
	)
	btn.mouse_exited.connect(
		func():
			if btn.has_meta("_hover_tween") and btn.get_meta("_hover_tween") is Tween:
				(btn.get_meta("_hover_tween") as Tween).kill()
			btn.pivot_offset = Vector2(btn.size.x / 2.0, btn.size.y / 2.0)
			var tw := create_tween()
			btn.set_meta("_hover_tween", tw)
			tw.tween_property(btn, "scale", base_scale, 0.08) \
					.set_ease(Tween.EASE_OUT),
	)
	btn.pressed.connect(
		func():
			AudioManager.play_sfx_ui("click", 1.0, 0.0),
	)


func _get_node(path: String) -> Node:
	return get_node_or_null(path)


func _ready() -> void:
	_color_manager = get_tree().get_first_node_in_group("color_manager")
	_apply_menu_style()
	apply_mode_layout()
	_update_room_display()
	_eye_button.pressed.connect(_on_eye_pressed)
	_copy_button.pressed.connect(_on_copy_pressed)
	_invite_button.pressed.connect(
		func():
			NetworkManager.invite_friend(),
	)
	_switch_button.pressed.connect(_on_switch_stand)
	_ready_button.pressed.connect(_on_ready_pressed)
	_start_button.pressed.connect(
		func():
			LobbyManager.start_game(),
	)
	_back_button.pressed.connect(_on_leave_pressed)
	_lobby_tab.pressed.connect(_on_lobby_tab)
	_customize_tab.pressed.connect(_on_customize_tab)
	LobbyManager.roster_changed.connect(_refresh)
	NetworkManager.server_disconnected.connect(_on_server_disconnected)
	NetworkManager.peer_disconnected.connect(
		func(_id):
			_refresh(),
	)
	LobbyManager.request_refresh()
	_version_label.text = "v" + ProjectSettings.get_setting("application/config/version", "0.0.0")
	call_deferred("_setup_customization")


## Defaults the local player to stand 1 on entering the lobby, if they
## haven't already selected a stand.
func _default_to_stand_1() -> void:
	var mine := LobbyManager.get_my_entry()
	if mine.get("stand_index", -1) < 0:
		for index in range(LobbyManager.stand_count()):
			if LobbyManager.can_join_stand(multiplayer.get_unique_id(), index):
				LobbyManager.set_my_stand(index)
				break
		# Let the authoritative roster update drive _refresh and stand selection.
		mine = LobbyManager.get_my_entry()
		_current_stand = maxi(0, int(mine.get("stand_index", 0)))
		stand_switched.emit(_current_stand)
	else:
		_current_stand = mine.get("stand_index", 0)
	# Set initial drag offset to 0 — per-model base yaw is handled
	# in _apply_yaw_to_models (model 0 = 0°, model 1 = 180°).
	_model_yaw_offset = 0.0
	_apply_yaw_to_models()


func _on_eye_pressed() -> void:
	_room_visible = not _room_visible
	_update_room_display()


func _update_room_display() -> void:
	if _room_visible:
		_room_code_label.text = tr("Room: %d") % NetworkManager.lobby_id
		_eye_button.text = "◉"
	else:
		_room_code_label.text = "Room: ************"
		_eye_button.text = "◎"


func _on_switch_stand() -> void:
	var next_stand := 1 - _current_stand
	if not LobbyManager.can_join_stand(multiplayer.get_unique_id(), next_stand):
		return
	LobbyManager.set_my_stand(next_stand)
	# Smoothly tween the drag offset back to 0 so the model rotates
	# gracefully instead of snapping.
	var start_yaw := _model_yaw_offset
	var tw := create_tween()
	tw \
			.tween_method(
		func(t: float) -> void:
			_model_yaw_offset = lerpf(start_yaw, 0.0, t)
			_apply_yaw_to_models(),
		0.0,
		1.0,
		0.4,
	) \
			.set_trans(Tween.TRANS_SINE) \
			.set_ease(Tween.EASE_IN_OUT)
	_refresh()


func _on_copy_pressed() -> void:
	DisplayServer.clipboard_set(str(NetworkManager.lobby_id))
	_copy_button.text = "Copied!"
	get_tree().create_timer(1.5).timeout.connect(
		func():
			_copy_button.text = "Copy",
	)


func _on_ready_pressed() -> void:
	var mine := LobbyManager.get_my_entry()
	var currently_ready: bool = mine.get("ready", false)
	LobbyManager.set_my_ready(not currently_ready)


func _on_leave_pressed() -> void:
	return_to_menu_requested.emit()


## Switch to the Lobby tab — show room/players, hide customization.
## Public method to switch to the Lobby tab. Called externally by main.gd.
func show_lobby_tab() -> void:
	_on_lobby_tab()


func _on_lobby_tab() -> void:
	_lobby_tab.add_theme_color_override("font_color", Color(1, 0.9, 0.3, 1))
	_customize_tab.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
	_lobby_panel.visible = true
	_gender_row.visible = false
	_random_button.visible = false
	_set_node_visible("LeftContainer/CustomizePanel/OptionsCol/AvatarOptionsRow", false)


## Switch to the Customize tab — show all customization.
func _on_customize_tab() -> void:
	_lobby_tab.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
	_customize_tab.add_theme_color_override("font_color", Color(1, 0.9, 0.3, 1))
	_lobby_panel.visible = false
	# GenderRow is hidden — gender is now an Appearance option in the list.
	_gender_row.visible = false
	_random_button.visible = true
	_set_node_visible("LeftContainer/CustomizePanel/OptionsCol/AvatarOptionsRow", true)


## Helper to set a node's visibility by path.
func _set_node_visible(path: String, visible: bool) -> void:
	var node := get_node_or_null(path)
	if node is CanvasItem:
		(node as CanvasItem).visible = visible


func _on_server_disconnected() -> void:
	# main.gd already handles the blackout + return-to-menu transition, so
	# don't show a duplicate AcceptDialog here.
	pass


func _go_to_main_menu() -> void:
	return_to_menu_requested.emit()


func _refresh() -> void:
	# Re-apply mode layout in case the mode was synced from the host.
	apply_mode_layout()
	# Update stand 1 header with the host's stand name (synced via
	# LobbyManager._sync_stand_name when joining).
	var stand1_header: Label = $LeftContainer/LobbyPanel/VBox/SwitchRow/Stand1Header
	if stand1_header:
		stand1_header.text = GameState.stand_name
	for child in _stand1_list.get_children():
		child.queue_free()
	for child in _stand2_list.get_children():
		child.queue_free()

	var my_id := multiplayer.get_unique_id()
	var mine: Dictionary = LobbyManager.roster.get(my_id, { })

	# Keep _current_stand in sync with roster
	var my_stand: int = mine.get("stand_index", _current_stand)
	if my_stand >= 0 and my_stand != _current_stand:
		_current_stand = my_stand
		stand_switched.emit(my_stand)

	for peer_id in LobbyManager.roster:
		var entry: Dictionary = LobbyManager.roster[peer_id]
		var stand_idx: int = entry.get("stand_index", -1)
		if stand_idx < 0:
			continue
		var ready_mark := "✓ " if entry.get("ready", false) else ""
		var you_text := " (you)" if peer_id == my_id else ""
		var player_name: String = entry.get("name", "Player")

		var label := Label.new()
		label.text = "%s%s%s" % [ready_mark, player_name, you_text]
		label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		label.add_theme_color_override(
			"font_color",
			Color(0.3, 0.9, 0.3, 1) if entry.get("ready", false) else Color(1, 0.6, 0.2, 1),
		)
		label.add_theme_font_size_override("font_size", 20)
		if stand_idx == 0:
			_stand1_list.add_child(label)
		elif stand_idx == 1:
			_stand2_list.add_child(label)

	var is_ready: bool = mine.get("ready", false)
	_ready_button.text = "Ready" if is_ready else "Not Ready"
	var ready_color := Color(0.3, 0.9, 0.3, 1) if is_ready else Color(1, 0.6, 0.2, 1)
	_ready_button.add_theme_color_override("font_color", ready_color)
	_ready_button.add_theme_color_override("font_hover_color", ready_color)
	_ready_button.add_theme_color_override("font_pressed_color", ready_color)
	_ready_button.add_theme_color_override("font_focus_color", ready_color)

	var is_host := multiplayer.is_server()
	_start_button.visible = is_host
	_start_spacer.visible = is_host
	_start_button.disabled = not LobbyManager.all_ready()

# ── Drag to spin player models ────────────────────────────────────────────────


func _gui_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT:
			if mb.pressed:
				_dragging = true
				_drag_last_x = mb.position.x
			else:
				_dragging = false
	elif event is InputEventMouseMotion and _dragging:
		var mm := event as InputEventMouseMotion
		var delta_x := mm.position.x - _drag_last_x
		_model_yaw_offset += delta_x * 0.01
		_apply_yaw_to_models()
		_drag_last_x = mm.position.x


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT and not mb.pressed:
			_dragging = false


func _apply_yaw_to_models() -> void:
	for i in _player_visuals.size():
		var pv := _player_visuals[i]
		if pv == null or i >= _model_base_transforms.size():
			continue
		var base := _model_base_transforms[i]
		var pos := base.origin
		var base_basis := base.basis
		var scale := base_basis.get_scale()
		var base_rot := base_basis.get_rotation_quaternion()
		# Both models use 0° base yaw — the scene transforms already
		# orient each model to face its respective stand camera.
		# The drag offset is added on top for click-to-spin.
		var base_yaw: float = 0.0
		var total_yaw: float = base_yaw + _model_yaw_offset
		var yaw_rot := Quaternion(Vector3.UP, total_yaw)
		var combined := (yaw_rot * base_rot).normalized()
		var new_basis := Basis(combined).scaled(scale)
		pv.transform = Transform3D(new_basis, pos)

# ── Character Customization ──────────────────────────────────────────────────


func _setup_customization() -> void:
	if _player_visuals.is_empty():
		var models := get_tree().current_scene.find_child("LobbyPlayerModels", true, false) as Node
		if models:
			for child in models.get_children():
				var pv := child as PlayerVisuals
				if pv:
					_player_visuals.append(pv)
	if _player_visuals.is_empty():
		push_warning("LobbyUI: no PlayerVisuals found, customization will not be visible")
		return

	# Restore saved customization if available (from a previous session).
	_load_saved_customization()

	# Hide the old two-column layout — we build a single-line row instead.
	_columns_row.visible = false

	# Build the single-line avatar options row.
	_build_avatar_options_row()

	# Gender is now an Appearance option — no toggle buttons to wire.
	$LeftContainer/CustomizePanel/OptionsCol/RandomButton.pressed.connect(_on_randomize)

	_apply_customization_to_all()
	_update_all_names()
	_update_gender_buttons()
	# Push the default preset to LobbyManager so in-game player visuals
	# use the lobby defaults instead of randomizing when the player
	# never changed anything.
	_broadcast_customization()
	# Default to Lobby tab — must be called after AvatarOptionsRow is built.
	_on_lobby_tab()


## Restore customization from SaveManager if a previous session saved it.
func _load_saved_customization() -> void:
	var saved: Dictionary = SaveManager.get_last_local_customization()
	if saved.is_empty():
		return
	_is_male = saved.get("male", true)
	_hair_index = int(saved.get("hair_index", 0))
	if saved.get("hair_color") is Color:
		_hair_color = saved["hair_color"]
	_eyebrow_index = int(saved.get("eyebrow_index", 0))
	if saved.get("eyebrow_color") is Color:
		_eyebrow_color = saved["eyebrow_color"]
	if saved.get("skin_color") is Color:
		_skin_color = saved["skin_color"]
	var clothing: Dictionary = saved.get("clothing_colors", { })
	if clothing.get("shirt") is Color:
		_shirt_color = clothing["shirt"]
	if clothing.get("pants") is Color:
		_pants_color = clothing["pants"]
	if clothing.get("shoes") is Color:
		_shoes_color = clothing["shoes"]
	if saved.get("wall_color") is Color:
		_wall_color = saved["wall_color"]
	if saved.get("roof_color") is Color:
		_roof_color = saved["roof_color"]
	# Older builds hardcoded palette[0] wall/roof colors into every
	# customization broadcast, polluting saves. Treat those exact legacy
	# defaults as "not chosen" so the house keeps its authored colors.
	if _wall_color == Color(0.95, 0.85, 0.55):
		_wall_color = Color.TRANSPARENT
	if _roof_color == Color(0.5, 0.25, 0.2):
		_roof_color = Color.TRANSPARENT
	var head_size: float = saved.get("head_size", 1.3)
	# head_size is derived from _head_size_index; reverse the mapping.
	_head_size_index = _head_size_to_index(head_size)


## Build a vertical stack of avatar customization rows, one option per row:
## Hair   [<] name [>] [color]
## Brows  [<] name [>] [color]
## Shirt  [color]
## Pants  [color]
## Shoes  [color]
## Skin   [color]
## Head   [slider]
func _build_avatar_options_row() -> void:
	var options_col: VBoxContainer = $LeftContainer/CustomizePanel/OptionsCol
	var vbox := VBoxContainer.new()
	vbox.name = "AvatarOptionsRow"
	vbox.add_theme_constant_override("separation", 8)
	# Fill the panel width so the 50/50 split + divider align with tabs.
	vbox.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	options_col.add_child(vbox)
	# Move it above the ColumnsRow (which is hidden) and below GenderRow.
	options_col.move_child(vbox, options_col.get_child_count() - 2)

	var pv := _player_visuals[0]

	# -- Appearance: [<] Male/Female [>] --
	_appearance_name_lbl = _add_style_section(
		vbox,
		"Appearance",
		func(delta):
			var idx := 0 if _is_male else 1
			idx = (idx + delta + GENDER_NAMES.size()) % GENDER_NAMES.size()
			_is_male = idx == 0
			_on_customization_changed(),
	)

	# -- Hair: [<] name [>] --
	_hair_name_lbl = _add_style_section(
		vbox,
		"Hair",
		func(delta):
			_hair_index = (_hair_index + delta + pv.get_hair_count()) % pv.get_hair_count()
			_on_customization_changed(),
	)

	# -- Hair Color: [color picker] (aligned with <> area) --
	_add_color_section(
		vbox,
		"Hair Color",
		_hair_color,
		func(color):
			_hair_color = color
			_on_customization_changed(),
	)

	# -- Brows: [<] name [>] --
	_eyebrow_name_lbl = _add_style_section(
		vbox,
		"Brows",
		func(delta):
			var n := pv.get_eyebrow_count()
			_eyebrow_index = (_eyebrow_index + delta + n) % n
			_on_customization_changed(),
	)

	# -- Brow Color: [color picker] (aligned with <> area) --
	_add_color_section(
		vbox,
		"Brow Color",
		_eyebrow_color,
		func(color):
			_eyebrow_color = color
			_on_customization_changed(),
	)

	# -- Shirt: [color picker] --
	_add_color_section(
		vbox,
		"Shirt",
		_shirt_color,
		func(color):
			_shirt_color = color
			_on_customization_changed(),
	)

	# -- Pants: [color picker] --
	_add_color_section(
		vbox,
		"Pants",
		_pants_color,
		func(color):
			_pants_color = color
			_on_customization_changed(),
	)

	# -- Shoes: [color picker] --
	_add_color_section(
		vbox,
		"Shoes",
		_shoes_color,
		func(color):
			_shoes_color = color
			_on_customization_changed(),
	)

	# -- Skin: [color picker] --
	_add_color_section(
		vbox,
		"Skin",
		_skin_color,
		func(color):
			_skin_color = color
			_on_customization_changed(),
	)

	# -- Head: [slider] --
	var head_row := HBoxContainer.new()
	head_row.add_theme_constant_override("separation", ROW_SEPARATION)
	vbox.add_child(head_row)
	var head_lbl := Label.new()
	head_lbl.text = "Head"
	head_lbl.add_theme_font_size_override("font_size", OPTION_FONT_SIZE)
	head_lbl.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
	head_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	head_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	head_row.add_child(head_lbl)
	var head_opts := HBoxContainer.new()
	head_opts.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	head_row.add_child(head_opts)
	_head_slider = HSlider.new()
	_head_slider.custom_minimum_size = Vector2(120, 28)
	_head_slider.min_value = 0
	_head_slider.max_value = HEAD_SIZE_STEPS - 1
	_head_slider.value = _head_size_index
	_head_slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_style_slider(_head_slider)
	_head_slider.value_changed.connect(
		func(v: float):
			_head_size_index = int(v)
			_on_customization_changed(),
	)
	head_opts.add_child(_head_slider)


## Add a style row: [Label (left half)] [<] [name] [>] (right half, centered)
## Returns the name label so it can be updated.
func _add_style_section(parent: Control, title: String, on_step: Callable) -> Label:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", ROW_SEPARATION)
	parent.add_child(row)

	# Left half: label (expand fill, matching Lobby tab).
	var lbl := Label.new()
	lbl.text = title
	lbl.add_theme_font_size_override("font_size", OPTION_FONT_SIZE)
	lbl.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
	lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	row.add_child(lbl)

	# Right half: options centered (expand fill, matching Customize tab).
	var opts := HBoxContainer.new()
	opts.add_theme_constant_override("separation", 0)
	opts.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(opts)

	# Left spacer to center the <> group.
	var left_spacer := Control.new()
	left_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	opts.add_child(left_spacer)

	var prev := Button.new()
	prev.text = "<"
	prev.custom_minimum_size = Vector2(ARROW_SIZE, ARROW_SIZE)
	prev.add_theme_font_size_override("font_size", OPTION_FONT_SIZE)
	prev.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
	prev.add_theme_color_override("font_hover_color", Color(1, 0.95, 0.7, 1))
	_make_flat_button(prev)
	_setup_hover_effect(prev)
	prev.pressed.connect(
		func():
			on_step.call(-1),
	)
	opts.add_child(prev)

	var name_lbl := Label.new()
	name_lbl.text = "—"
	name_lbl.add_theme_font_size_override("font_size", OPTION_FONT_SIZE)
	name_lbl.add_theme_color_override("font_color", Color(1, 1, 1, 0.85))
	name_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	name_lbl.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	opts.add_child(name_lbl)

	var next := Button.new()
	next.text = ">"
	next.custom_minimum_size = Vector2(ARROW_SIZE, ARROW_SIZE)
	next.add_theme_font_size_override("font_size", OPTION_FONT_SIZE)
	next.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
	next.add_theme_color_override("font_hover_color", Color(1, 0.95, 0.7, 1))
	_make_flat_button(next)
	_setup_hover_effect(next)
	next.pressed.connect(
		func():
			on_step.call(1),
	)
	opts.add_child(next)

	# Right spacer to center the <> group.
	var right_spacer := Control.new()
	right_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	opts.add_child(right_spacer)

	return name_lbl


## Add a color row: [Label (left half)] [centered color picker] (right half)
func _add_color_section(
	parent: Control,
	title: String,
	initial_color: Color,
	on_color: Callable,
) -> void:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", ROW_SEPARATION)
	parent.add_child(row)

	# Left half: label (expand fill, matching style rows).
	var lbl := Label.new()
	lbl.text = title
	lbl.add_theme_font_size_override("font_size", OPTION_FONT_SIZE)
	lbl.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
	lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	row.add_child(lbl)

	# Right half: color picker centered (expand fill, matching style rows).
	var opts := HBoxContainer.new()
	opts.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(opts)

	var left_spacer := Control.new()
	left_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	opts.add_child(left_spacer)
	_add_color_picker(opts, initial_color, on_color)
	var right_spacer := Control.new()
	right_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	opts.add_child(right_spacer)


## Add a color picker button with a custom rounded swatch.
## Uses a plain Button + ColorPicker popup for full control over styling.
func _add_color_picker(parent: Control, initial_color: Color, on_color: Callable) -> void:
	var btn := Button.new()
	btn.custom_minimum_size = Vector2(COLOR_PICKER_SIZE, COLOR_PICKER_SIZE)
	btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	# Flat button — no background at all.
	var empty := StyleBoxEmpty.new()
	btn.add_theme_stylebox_override("normal", empty)
	btn.add_theme_stylebox_override("hover", empty)
	btn.add_theme_stylebox_override("pressed", empty)
	btn.add_theme_stylebox_override("focus", empty)
	btn.add_theme_stylebox_override("disabled", empty)
	btn.text = ""
	# Custom rounded swatch drawn on top.
	var swatch := _ColorSwatch.new()
	swatch.color = initial_color
	swatch.set_anchors_preset(Control.PRESET_FULL_RECT)
	swatch.mouse_filter = Control.MOUSE_FILTER_IGNORE
	btn.add_child(swatch)
	# Build a ColorPicker popup.
	var popup := PopupPanel.new()
	var picker := ColorPicker.new()
	picker.color = initial_color
	picker.sampler_visible = false
	picker.color_modes_visible = false
	picker.sliders_visible = false
	picker.hex_visible = false
	picker.presets_visible = false
	popup.add_child(picker)
	btn.add_child(popup)
	picker.color_changed.connect(
		func(color):
			on_color.call(color)
			swatch.color = color,
	)
	# Show popup to the right of the button on press + click sound.
	btn.pressed.connect(
		func():
			AudioManager.play_sfx_ui("click", 1.0, 0.0)
			popup.position = btn.global_position + Vector2(btn.size.x + 4, 0)
			popup.popup(),
	)
	# Hover sound + pop effect.
	var base_scale := btn.scale
	btn.mouse_entered.connect(
		func():
			if btn.disabled:
				return
			AudioManager.play_sfx_ui("hoverui", 1.0, 0.0)
			btn.pivot_offset = Vector2(btn.size.x / 2.0, btn.size.y / 2.0)
			var tw := create_tween()
			tw.tween_property(btn, "scale", base_scale * HOVER_POP, 0.06) \
					.set_ease(Tween.EASE_OUT),
	)
	btn.mouse_exited.connect(
		func():
			btn.pivot_offset = Vector2(btn.size.x / 2.0, btn.size.y / 2.0)
			var tw := create_tween()
			tw.tween_property(btn, "scale", base_scale, 0.08) \
					.set_ease(Tween.EASE_OUT),
	)
	parent.add_child(btn)


func _get_wall_colors() -> Array[Color]:
	if (
		_color_manager and _color_manager.has_method("get")
		and _color_manager.get("wall_colors") != null
	):
		return _color_manager.wall_colors
	return []


func _get_roof_colors() -> Array[Color]:
	if (
		_color_manager and _color_manager.has_method("get")
		and _color_manager.get("roof_colors") != null
	):
		return _color_manager.roof_colors
	return []


func _on_customization_changed() -> void:
	if _player_visuals.is_empty():
		return
	_apply_customization_to_all()
	_update_all_names()
	_update_gender_buttons()
	_broadcast_customization()


func _apply_customization_to_all() -> void:
	for pv in _player_visuals:
		if pv == null:
			continue
		pv.set_gender(_is_male)
		pv.set_hair(_hair_index, _hair_color)
		pv.set_eyebrow(_eyebrow_index)
		pv.set_eyebrow_color(_eyebrow_color)
		var colors: Dictionary = {
			"shirt": _shirt_color,
			"top": _shirt_color,
			"pants": _pants_color,
			"trousers": _pants_color,
			"shoes": _shoes_color,
		}
		pv.set_clothing_colors(colors)
		pv.set_skin_color_value(_skin_color)
		pv.scale_head_bone(_head_size_to_scale())
		pv.play_anim("Idle")


func _head_size_to_scale() -> float:
	var step: float = (HEAD_SIZE_MAX - HEAD_SIZE_MIN) / float(HEAD_SIZE_STEPS - 1)
	return HEAD_SIZE_MIN + step * _head_size_index


## Reverse mapping: convert a head_size scale value back to the index.
func _head_size_to_index(scale_val: float) -> int:
	var step: float = (HEAD_SIZE_MAX - HEAD_SIZE_MIN) / float(HEAD_SIZE_STEPS - 1)
	if step <= 0.0:
		return 4
	var idx := roundi((scale_val - HEAD_SIZE_MIN) / step)
	return clampi(idx, 0, HEAD_SIZE_STEPS - 1)


func _update_gender_buttons() -> void:
	# Gender is now an Appearance option in the list, not toggle buttons.
	# Just update the appearance name label.
	if _appearance_name_lbl:
		_appearance_name_lbl.text = GENDER_NAMES[0] if _is_male else GENDER_NAMES[1]


func _update_all_names() -> void:
	if _player_visuals.is_empty():
		return
	var pv := _player_visuals[0]
	if _appearance_name_lbl:
		_appearance_name_lbl.text = GENDER_NAMES[0] if _is_male else GENDER_NAMES[1]
	if _hair_name_lbl:
		_hair_name_lbl.text = tr("Style %d") % (_hair_index + 1)
	if _eyebrow_name_lbl:
		_eyebrow_name_lbl.text = tr("Style %d") % (_eyebrow_index + 1)


func _on_randomize() -> void:
	if _player_visuals.is_empty():
		return
	_is_male = randi() % 2 == 0
	_hair_index = randi() % _player_visuals[0].get_hair_count()
	_hair_color = Color(randf(), randf(), randf())
	_eyebrow_index = randi() % _player_visuals[0].get_eyebrow_count()
	_eyebrow_color = Color(randf(), randf(), randf())
	_shirt_color = Color(randf(), randf(), randf())
	_pants_color = Color(randf(), randf(), randf())
	_shoes_color = Color(randf(), randf(), randf())
	_head_size_index = randi() % HEAD_SIZE_STEPS
	_skin_color = Color(randf_range(0.3, 0.95), randf_range(0.2, 0.8), randf_range(0.15, 0.7))
	if _head_slider:
		_head_slider.value = _head_size_index
	# Update the color picker buttons to reflect new colors.
	_sync_color_picker_buttons()
	_on_customization_changed()


## Sync all color picker swatches to the current state (used by randomize).
## The color pickers are plain Buttons with _ColorSwatch children, nested
## inside HBoxContainers. We recursively search for _ColorSwatch instances.
func _sync_color_picker_buttons() -> void:
	var row := get_node_or_null("LeftContainer/CustomizePanel/OptionsCol/AvatarOptionsRow")
	if row == null:
		return
	# Recursively find all _ColorSwatch children in tree order.
	var swatches: Array = []
	_collect_swatches(row, swatches)
	var colors := [
		_hair_color,
		_eyebrow_color,
		_shirt_color,
		_pants_color,
		_shoes_color,
		_skin_color,
	]
	for i in mini(swatches.size(), colors.size()):
		swatches[i].color = colors[i]


## Recursively collect _ColorSwatch instances in tree order.
func _collect_swatches(node: Node, out: Array) -> void:
	for child in node.get_children():
		if child is _ColorSwatch:
			out.append(child)
		else:
			_collect_swatches(child, out)


func _broadcast_customization() -> void:
	var data := _get_customization_data()
	LobbyManager.set_my_customization(data)
	# Also cache in SaveManager so it persists across scene transitions.
	SaveManager.set_last_local_customization(data)


func _get_customization_data() -> Dictionary:
	return {
		"male": _is_male,
		"hair_index": _hair_index,
		"hair_color": _hair_color,
		"eyebrow_index": _eyebrow_index,
		"eyebrow_color": _eyebrow_color,
		"head_size": _head_size_to_scale(),
		"skin_color": _skin_color,
		"clothing_colors": {
			"shirt": _shirt_color,
			"top": _shirt_color,
			"pants": _pants_color,
			"trousers": _pants_color,
			"shoes": _shoes_color,
		},
		"wall_color": _wall_color,
		"roof_color": _roof_color,
	}


## Custom Control that draws a simple person silhouette (head + body).
class _PersonSilhouette:
	extends Control

	func _init() -> void:
		custom_minimum_size = Vector2(10, 22)
		mouse_filter = Control.MOUSE_FILTER_IGNORE


	func _draw() -> void:
		var c := Color(1, 1, 1, 0.85)
		draw_circle(Vector2(5, 4), 3.5, c)
		var body := Rect2(1.5, 8, 7, 12)
		draw_rect(body, c, true)
		draw_circle(Vector2(2.5, 9), 1.5, c)
		draw_circle(Vector2(7.5, 9), 1.5, c)


## Custom Control that draws a rounded-rect color swatch with a border.
class _ColorSwatch:
	extends Control

	var color: Color = Color.WHITE:
		set(v):
			color = v
			queue_redraw()


	func _init() -> void:
		mouse_filter = Control.MOUSE_FILTER_IGNORE


	func _draw() -> void:
		var s := StyleBoxFlat.new()
		s.bg_color = color
		s.set_border_width_all(2)
		s.border_color = Color(1, 1, 1, 0.6)
		s.set_corner_radius_all(6)
		s.content_margin_left = 2.0
		s.content_margin_top = 2.0
		s.content_margin_right = 2.0
		s.content_margin_bottom = 2.0
		draw_style_box(s, Rect2(Vector2.ZERO, size))
