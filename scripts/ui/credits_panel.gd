extends Control
## Credits popup. Scrollable card listing the solo-dev roles, the music
## attribution (Kevin MacLeod CC-BY — required license text), and special
## thanks. Opened from the promo widget's Credits button; builds fresh each
## time so tr() text is always in the current language.

const MENU_THEME := preload("res://assets/themes/menu_theme.tres")
const FONT_GRANDSTANDER := preload("res://assets/fonts/Grandstander-clean.ttf")
const FONT_AMATIC := preload("res://assets/fonts/AmaticSC-Bold.ttf")

## The developer's display name — everything but the music.
const DEV_NAME := "DamianDev"

## Discord community members, transcribed from the server member list.
## Uses each member's server display name where readable, otherwise the
## account username. Emojis are dropped — the menu fonts have no emoji
## glyphs. Cyrillic/Arabic names are transliterated for the same reason.
const DISCORD_NAMES: Array[String] = [
	"aroundthegoofball", "Albert", "artuurss", "AttuneZerry", "Bean", "Bob",
	"Bodhisattva", "Brocord", "Buckley", "cheefilo", "chicken big mac",
	"Chicken Sandwich", "Cube", "Czorek_5", "D7do", "Dalg", "daxiKing_",
	"DevOmar", "DinoKnifer", "eggo", "emmakitty", "Gamer655", "Gaming_Gamer",
	"Gamingwithgriff", "GG", "Gilbert", "glorp", "HOOVY GAMING", "kaps",
	"l0wkey", "Lemon", "maxdev", "meteF1LM42", "Mexican guy", "MILOZOVITCHE",
	"MustacheBob", "Ninja_nacho64", "Pear", "Porpe Boris", "Preacher", "pyke",
	"Qwertzy", "Raven", "Sun Emoji Notebook", "sushiking3", "SyLo",
	"the_real_lebron_james_2", "TheEddResult", "Turkey", "Viktor", "Wall",
	"Wispo", "XmanDubs", "Yacine Extream", "Your Neighbor's Cat",
	"Artyom", "Amin",
]


func _ready() -> void:
	add_to_group("esc_modal")
	_build()


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel"):
		get_viewport().set_input_as_handled()
		close()


func close() -> void:
	queue_free()


func _build() -> void:
	set_anchors_preset(Control.PRESET_TOP_LEFT)
	position = Vector2.ZERO
	_size_to_viewport()
	get_viewport().size_changed.connect(_size_to_viewport)
	mouse_filter = Control.MOUSE_FILTER_STOP
	theme = MENU_THEME

	# Dim backdrop — click anywhere outside the card closes the credits.
	var dim := ColorRect.new()
	dim.set_anchors_preset(Control.PRESET_FULL_RECT)
	dim.mouse_filter = Control.MOUSE_FILTER_STOP
	var blur_mat := ShaderMaterial.new()
	blur_mat.shader = preload("res://shaders/promo_panel_blur.gdshader")
	blur_mat.set_shader_parameter("overlay_color", Color(0, 0, 0, 0.45))
	blur_mat.set_shader_parameter("blur_radius", 10.0)
	blur_mat.set_shader_parameter("corner_radius", 0.0)
	blur_mat.set_shader_parameter("size_pixels", Vector2(4096, 4096))
	dim.material = blur_mat
	dim.gui_input.connect(func(ev: InputEvent):
		if ev is InputEventMouseButton and ev.pressed:
			close()
	)
	add_child(dim)

	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(center)

	var card := PanelContainer.new()
	card.custom_minimum_size = Vector2(560, 0)
	card.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	card.mouse_filter = Control.MOUSE_FILTER_STOP
	var card_style := StyleBoxFlat.new()
	card_style.bg_color = Color(0.08, 0.10, 0.14, 0.97)
	card_style.set_corner_radius_all(10)
	card_style.set_border_width_all(1)
	card_style.border_color = Color(1, 1, 1, 0.15)
	card_style.content_margin_left = 24
	card_style.content_margin_right = 24
	card_style.content_margin_top = 18
	card_style.content_margin_bottom = 18
	card.add_theme_stylebox_override("panel", card_style)
	center.add_child(card)

	var outer := VBoxContainer.new()
	outer.add_theme_constant_override("separation", 10)
	card.add_child(outer)

	var title := Label.new()
	title.text = tr("Credits")
	title.add_theme_font_override("font", FONT_AMATIC)
	title.add_theme_font_size_override("font_size", 34)
	title.add_theme_color_override("font_color", Color(1, 0.9, 0.4))
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	outer.add_child(title)

	var scroll := ScrollContainer.new()
	scroll.custom_minimum_size = Vector2(0, minf(430.0, get_viewport_rect().size.y * 0.6))
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	outer.add_child(scroll)

	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 6)
	col.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(col)

	# --- Solo dev block ---
	col.add_child(_spacer(4))
	col.add_child(_body(tr("A game by"), 15, Color(1, 1, 1, 0.6)))
	var devname := _body(DEV_NAME, 30, Color(1, 1, 1, 1))
	devname.add_theme_font_override("font", FONT_AMATIC)
	col.add_child(devname)
	col.add_child(_body(tr("Design, development, modelling, animation, marketing"), 14, Color(1, 1, 1, 0.6)))

	# --- Music block (attribution text stays English — license standard) ---
	col.add_child(_spacer(10))
	col.add_child(_header(tr("Music")))
	var tracklist := Label.new()
	tracklist.text = "\"Autumn Day\"  ·  \"Clear Air\"  ·  \"Crinoline Dreams\"\n\"Easy Lemon\"  ·  \"Morning\""
	tracklist.add_theme_font_override("font", FONT_GRANDSTANDER)
	tracklist.add_theme_font_size_override("font_size", 15)
	tracklist.add_theme_color_override("font_color", Color(1, 1, 1, 0.9))
	tracklist.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	tracklist.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	col.add_child(tracklist)
	col.add_child(_body("Kevin MacLeod (incompetech.com)", 15, Color(1, 1, 1, 0.9)))
	col.add_child(_body(
		"Licensed under Creative Commons: By Attribution 4.0",
		12, Color(1, 1, 1, 0.5),
	))

	# --- Special thanks ---
	col.add_child(_spacer(10))
	col.add_child(_header(tr("Special Thanks")))
	col.add_child(_body(tr("Family and friends"), 15, Color(1, 1, 1, 0.9)))
	col.add_child(_body("Marnix", 15, Color(1, 1, 1, 0.9)))
	col.add_child(_body(tr("Everyone on YouTube"), 15, Color(1, 1, 1, 0.9)))
	col.add_child(_body(tr("and the community on Discord"), 14, Color(1, 1, 1, 0.6)))

	# Names in a 3-column grid — 57+ names need the compactness.
	var grid := GridContainer.new()
	grid.columns = 3
	grid.add_theme_constant_override("h_separation", 12)
	grid.add_theme_constant_override("v_separation", 3)
	grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	col.add_child(grid)
	for n in DISCORD_NAMES:
		var l := Label.new()
		l.text = n
		l.add_theme_font_override("font", FONT_GRANDSTANDER)
		l.add_theme_font_size_override("font_size", 13)
		l.add_theme_color_override("font_color", Color(1, 1, 1, 0.75))
		l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		l.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		l.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		grid.add_child(l)

	# --- Close button ---
	var close_btn := Button.new()
	close_btn.text = tr("Close")
	close_btn.custom_minimum_size = Vector2(0, 32)
	close_btn.add_theme_font_override("font", FONT_GRANDSTANDER)
	close_btn.add_theme_font_size_override("font_size", 18)
	close_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.9))
	close_btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 1))
	close_btn.add_theme_color_override("font_pressed_color", Color(1, 1, 1, 0.75))
	close_btn.add_theme_color_override("font_focus_color", Color(1, 1, 1, 0.9))
	var normal := StyleBoxFlat.new()
	normal.bg_color = Color(0.15, 0.22, 0.32, 0.92)
	normal.set_corner_radius_all(8)
	close_btn.add_theme_stylebox_override("normal", normal)
	var hover := StyleBoxFlat.new()
	hover.bg_color = Color(0.22, 0.30, 0.42, 0.95)
	hover.set_corner_radius_all(8)
	close_btn.add_theme_stylebox_override("hover", hover)
	close_btn.add_theme_stylebox_override("pressed", normal)
	close_btn.mouse_entered.connect(func(): AudioManager.play_sfx_ui("hoverui", 1.0, 0.0))
	close_btn.pressed.connect(func(): AudioManager.play_sfx_ui("click", 1.0, 0.03))
	close_btn.pressed.connect(close)
	outer.add_child(close_btn)


func _header(text: String) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_override("font", FONT_AMATIC)
	l.add_theme_font_size_override("font_size", 22)
	l.add_theme_color_override("font_color", Color(1, 0.9, 0.4))
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	return l


func _body(text: String, font_size: int, color: Color) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_override("font", FONT_GRANDSTANDER)
	l.add_theme_font_size_override("font_size", font_size)
	l.add_theme_color_override("font_color", color)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	return l


func _spacer(height: float) -> Control:
	var c := Control.new()
	c.custom_minimum_size = Vector2(0, height)
	c.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return c


func _size_to_viewport() -> void:
	size = get_viewport_rect().size
