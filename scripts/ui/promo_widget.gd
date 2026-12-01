extends Control
## Promo column (bug report + Discord / Wishlist buttons). Anchors itself
## above the bottom-right music player. Used by the main menu and the ESC
## pause menu.

const FONT_GRANDSTANDER := preload("res://assets/fonts/Grandstander-clean.ttf")
const FONT_AMATIC := preload("res://assets/fonts/AmaticSC-Bold.ttf")
const BugReportPanel := preload("res://scripts/ui/bug_report_panel.gd")
const PROMO_DISCORD_URL := "https://discord.com/invite/h8GZZd8Fnb"
const PROMO_WISHLIST_URL := (
	"https://store.steampowered.com/app/5000810/When_Life_Gives_You_Lemons/"
	+ "?utm_source=demo&utm_medium=menu&utm_campaign=nextfest"
)
const STORE_APP_ID := 5000810
const PROMO_REVIEW_URL := "https://steamcommunity.com/app/5000810/recommend/"

# Same width as the music player.
const WIDGET_W: float = 280.0
const MUSIC_WIDGET_H: float = 88.0
const BTN_H: float = 34.0
const PLEA_H: float = 46.0
const GAP: float = 6.0

@export var show_wishlist: bool = false

var _report_btn: Button = null
var _review_btn: Button = null
var _plea: Label = null


func _ready() -> void:
	_build()
	SettingsManager.language_changed.connect(_refresh_texts)


func _refresh_texts() -> void:
	if _report_btn != null:
		_report_btn.text = tr("Found a bug?")
	if _plea != null:
		_plea.text = tr("I'm a solo developer, I'd love the chance to fix this bug and earn your positive review!")
	if _review_btn != null:
		_review_btn.text = tr("Leave a review!")


func _build() -> void:
	var margin := 12.0
	var music_h := MUSIC_WIDGET_H + margin * 2.0
	# Column height: bug button + plea + discord (+ wishlist).
	var widget_h := BTN_H + GAP + PLEA_H + GAP + BTN_H
	# Exactly one CTA always shows below Discord: wishlist in the demo,
	# review in the full game.
	widget_h += GAP + BTN_H
	name = "PromoWidget"
	anchor_left = 1.0
	anchor_top = 1.0
	anchor_right = 1.0
	anchor_bottom = 1.0
	offset_left = -(WIDGET_W + margin)
	offset_top = -(widget_h + music_h)
	offset_right = -margin
	offset_bottom = -music_h
	custom_minimum_size = Vector2(WIDGET_W, widget_h)

	var col := VBoxContainer.new()
	col.set_anchors_preset(Control.PRESET_FULL_RECT)
	col.add_theme_constant_override("separation", int(GAP))
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(col)

	# "Found a bug?" bar.
	var report_btn := _make_menu_button(tr("Found a bug?"))
	report_btn.name = "ReportBug"
	report_btn.pressed.connect(_on_report_bug)
	col.add_child(report_btn)
	_report_btn = report_btn

	# Small plea under the button — review friction is real for solo
	# devs: players who hit a bug often go straight to a negative review.
	var plea := Label.new()
	plea.name = "ReportPlea"
	plea.text = tr("I'm a solo developer, I'd love the chance to fix this bug and earn your positive review!")
	plea.custom_minimum_size = Vector2(0, PLEA_H)
	plea.add_theme_font_override("font", FONT_AMATIC)
	plea.add_theme_font_size_override("font_size", 12)
	plea.add_theme_color_override("font_color", Color(1, 1, 1, 1))
	plea.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	plea.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	plea.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	plea.mouse_filter = Control.MOUSE_FILTER_IGNORE
	col.add_child(plea)
	_plea = plea

	# Discord + wishlist buttons — same visual treatment as the bug button.
	# Labels stay English by design (brand/community actions).
	if not show_wishlist:
		var review_btn := _make_menu_button(tr("Leave a review!"))
		review_btn.name = "ReviewOnSteam"
		review_btn.pressed.connect(_on_review)
		col.add_child(review_btn)
		_review_btn = review_btn

	var discord_btn := _make_menu_button("Join the Discord")
	discord_btn.name = "JoinDiscord"
	discord_btn.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	discord_btn.pressed.connect(_on_discord)
	col.add_child(discord_btn)

	if show_wishlist:
		var wishlist_btn := _make_menu_button("Wishlist on Steam")
		wishlist_btn.name = "Wishlist"
		wishlist_btn.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		wishlist_btn.pressed.connect(_on_wishlist)
		col.add_child(wishlist_btn)


## Slim dark-navy menu button — the shared visual language of this column.
func _make_menu_button(text: String) -> Button:
	var btn := Button.new()
	btn.text = text
	btn.custom_minimum_size = Vector2(0, BTN_H)
	btn.add_theme_font_override("font", FONT_GRANDSTANDER)
	btn.add_theme_font_size_override("font_size", 20)
	btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.9))
	btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 1))
	var normal := StyleBoxFlat.new()
	normal.bg_color = Color(0.15, 0.22, 0.32, 0.92)
	normal.set_corner_radius_all(8)
	normal.set_border_width_all(0)
	btn.add_theme_stylebox_override("normal", normal)
	var hover := StyleBoxFlat.new()
	hover.bg_color = Color(0.22, 0.30, 0.42, 0.95)
	hover.set_corner_radius_all(8)
	hover.set_border_width_all(0)
	btn.add_theme_stylebox_override("hover", hover)
	btn.add_theme_stylebox_override("pressed", normal)
	btn.add_theme_stylebox_override("focus", StyleBoxEmpty.new())
	btn.mouse_entered.connect(func(): AudioManager.play_sfx_ui("hoverui", 1.0, 0.0))
	btn.pressed.connect(func(): AudioManager.play_sfx_ui("click", 1.0, 0.03))
	return btn


func _on_report_bug() -> void:
	# Wrap in a dedicated high-order CanvasLayer so the form renders above
	# every menu element (title logo, music player, this widget) regardless
	# of where in the tree the parent sits.
	var layer := CanvasLayer.new()
	layer.layer = 100
	var panel := BugReportPanel.new()
	panel.tree_exited.connect(layer.queue_free)
	layer.add_child(panel)
	get_parent().add_child(layer)


func _menu_location() -> String:
	return "main_menu" if Analytics.session_id == "" else "pause"


func _on_discord() -> void:
	var location := _menu_location()
	Analytics.track("discord")
	Analytics.track("discord_" + location)
	OS.shell_open(PROMO_DISCORD_URL)


func _on_review() -> void:
	var location := _menu_location()
	Analytics.track("review")
	Analytics.track("review_" + location)
	# Prefer the in-game overlay browser when Steam is running.
	if Steam.isSteamRunning() and Steam.has_method("activateGameOverlayToWebPage"):
		Steam.activateGameOverlayToWebPage(PROMO_REVIEW_URL)
		return
	OS.shell_open(PROMO_REVIEW_URL)


func _on_wishlist() -> void:
	var location := _menu_location()
	Analytics.track("wishlist_menu")
	Analytics.track("wishlist_" + location)
	# Prefer the in-game Steam overlay store page when Steam is running.
	if Steam.isSteamRunning():
		Steam.activateGameOverlayToStore(STORE_APP_ID)
		return
	OS.shell_open(PROMO_WISHLIST_URL)
