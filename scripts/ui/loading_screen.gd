extends Control
## Boot loading overlay: navy backdrop, game title, and a pitcher whose
## lemonade level tracks real loading progress of the main scene. Rather
## than flipping scenes (which froze the last frame mid-fill while the
## main scene instantiated), the main scene is spawned INTO the running
## tree beneath this overlay — the pitcher finishes filling in view, and
## the overlay simply fades out once the menu is live underneath.

const MAIN_SCENE := "res://scenes/main.tscn"
const FONT_AMATIC := preload("res://assets/fonts/AmaticSC-Bold.ttf")
const FONT_GRAND := preload("res://assets/fonts/Grandstander-clean.ttf")
const TEX_TITLE := preload("res://assets/textures/ui/Title.png")
const TEX_PITCHER_EMPTY := preload("res://assets/textures/ui/empty.png")
const TEX_PITCHER_FULL := preload("res://assets/textures/ui/full.png")
const TEX_DEVICON := preload("res://assets/textures/ui/devname_icon.png")

## Steam-navy backdrop.
const BG_COLOR := Color(0x1b / 255.0, 0x28 / 255.0, 0x38 / 255.0)
## The pitcher sits empty for a beat after the screen appears, then the
## load (and the juicing) actually starts — the fill is honest progress.
## Pause between the fade-in completing and the load starting — the
## moment the player registers the empty pitcher before it begins.
const EMPTY_BEAT := 0.35

var _liquid_mat: ShaderMaterial = null
const PITCHER_W := 227.0
const PITCHER_H := 259.0
var _elapsed: float = 0.0
var _beat: float = 0.0
var _shown_progress: float = 0.0
var _handed_off := false
var _load_requested := false
var _fade_done := false
var _overlay: Control = null


func _ready() -> void:
	_build()
	# Content fades in first; only when it's fully visible (plus a beat
	# to register the empty pitcher) does loading — and the fill — start.
	# Nothing overlaps: the player witnesses the whole sequence.
	if _overlay != null:
		_overlay.modulate.a = 0.0
		var tw := create_tween()
		tw.tween_property(_overlay, "modulate:a", 1.0, 0.45)
		tw.tween_callback(func(): _fade_done = true)


func _process(delta: float) -> void:
	_elapsed += delta
	if _handed_off:
		return

	# Empty pitcher visible for a beat first — only then does the load (and
	# the juicing) actually begin, so the fill honestly starts at zero.
	if not _load_requested:
		if _fade_done:
			_beat += delta
			if _beat >= EMPTY_BEAT:
				_load_requested = true
				_start_fill_sound()
				ResourceLoader.load_threaded_request(MAIN_SCENE, "", true)
		return

	var progress: Array = []
	var status := ResourceLoader.load_threaded_get_status(MAIN_SCENE, progress)
	var target: float = _shown_progress
	if not progress.is_empty():
		target = float(progress[0]) * 100.0
	if status == ResourceLoader.THREAD_LOAD_LOADED:
		target = 100.0
	# Exponential approach — the fill is always drifting toward the latest
	# real progress, so chunk jumps read as smooth acceleration rather than
	# snap-wait-snap steps.
	_shown_progress += (target - _shown_progress) * minf(delta * 5.0, 1.0)
	_update_fill()

	if status == ResourceLoader.THREAD_LOAD_LOADED:
		_handed_off = true
		_finish_loading()


func _update_fill() -> void:
	if _liquid_mat != null:
		_liquid_mat.set_shader_parameter(
			"fill_fraction", clampf(_shown_progress / 100.0, 0.0, 1.0)
		)


const WAVE_AMP := 0.014


var _fill_sound: AudioStreamPlayer = null


func _start_fill_sound() -> void:
	var stream := load("res://assets/audio/sfx/loading sound.mp3") as AudioStreamMP3
	if stream == null:
		return
	stream.loop = true
	_fill_sound = AudioStreamPlayer.new()
	_fill_sound.stream = stream
	_fill_sound.bus = "SFX"
	add_child(_fill_sound)
	_fill_sound.play()


func _stop_fill_sound() -> void:
	if _fill_sound == null:
		return
	# quick fade rather than a hard cut — the pour ends smoothly
	var tw := create_tween()
	tw.tween_property(_fill_sound, "volume_db", -30.0, 0.4)
	tw.tween_callback(_fill_sound.queue_free)
	_fill_sound = null


func _finish_loading() -> void:
	# Snap the pitcher full, then let the wave settle flat before the main
	# scene's tree-entry cost hits. That cost is a synchronous engine-side
	# block (~1.5s of server registration — measured; scripts are ~5ms of
	# it) which freezes ALL rendering no matter what. But a freeze is only
	# perceptible when motion stops — a calm full pitcher reads as a
	# perfectly still image, so the block passes invisibly underneath it.
	_shown_progress = 100.0
	_update_fill()
	_stop_fill_sound()
	var calm := create_tween()
	calm.tween_method(_set_wave_amp, WAVE_AMP, 0.0, 0.7)
	calm.tween_callback(_spawn_main)


func _set_wave_amp(v: float) -> void:
	if _liquid_mat != null:
		_liquid_mat.set_shader_parameter("wave_amp", v)


func _spawn_main() -> void:
	var packed := ResourceLoader.load_threaded_get(MAIN_SCENE) as PackedScene
	if packed == null:
		# Extremely defensive: fall back to a plain scene change.
		get_tree().change_scene_to_file(MAIN_SCENE)
		return
	var inst := packed.instantiate()
	get_tree().root.add_child(inst)
	# NOTE: during the add_child cascade above, current_scene is still this
	# loading screen — and assigning it earlier is impossible (the property
	# silently refuses nodes that aren't in the tree yet — verified). Any
	# boot-time world lookups in the cascade therefore can't work; consumers
	# like the delivery truck resolve their nodes lazily at runtime instead.
	get_tree().current_scene = inst

	# Menu is live underneath — stop the squeeze and lift the overlay.
	if _overlay != null:
		var tw := create_tween()
		tw.tween_property(_overlay, "modulate:a", 0.0, 0.45)
		tw.tween_callback(queue_free)
	else:
		queue_free()


func _build() -> void:
	set_anchors_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE

	# Everything visual lives in a high CanvasLayer so it stays above the
	# main scene once that's spawned beneath the overlay.
	var layer := CanvasLayer.new()
	layer.layer = 127
	add_child(layer)

	# The navy background is NOT part of the fade — it's identical to the
	# boot splash color, so it renders solid from the very first frame and
	# the transition is invisible. Fading it would waste half the fade in
	# navy-on-navy nothingness.
	var bg := ColorRect.new()
	bg.color = BG_COLOR
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layer.add_child(bg)

	var overlay := Control.new()
	overlay.set_anchors_preset(Control.PRESET_FULL_RECT)
	overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layer.add_child(overlay)
	_overlay = overlay

	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	overlay.add_child(center)

	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 26)
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	center.add_child(col)

	# Title with the filling pitcher immediately to its right.
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 28)
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	col.add_child(row)

	var title_wrap := Control.new()
	title_wrap.custom_minimum_size = Vector2(434, 259)
	title_wrap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_child(title_wrap)

	var title := TextureRect.new()
	title.texture = TEX_TITLE
	title.set_anchors_preset(Control.PRESET_FULL_RECT)
	title.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	title.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	title_wrap.add_child(title)

	var pitcher_holder := CenterContainer.new()
	pitcher_holder.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_child(pitcher_holder)

	# Empty pitcher ghosted at 70% as the base; the full pitcher is drawn
	# on top inside a clip_contents window that rises bottom-to-top with
	# load progress, so the glass appears to fill with lemonade.
	var holder := Control.new()
	holder.custom_minimum_size = Vector2(PITCHER_W, PITCHER_H)
	holder.mouse_filter = Control.MOUSE_FILTER_IGNORE
	pitcher_holder.add_child(holder)

	var glass := TextureRect.new()
	glass.texture = TEX_PITCHER_EMPTY
	glass.modulate = Color(1, 1, 1, 0.7)
	glass.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	glass.stretch_mode = TextureRect.STRETCH_SCALE
	glass.custom_minimum_size = Vector2(PITCHER_W, PITCHER_H)
	glass.mouse_filter = Control.MOUSE_FILTER_IGNORE
	holder.add_child(glass)

	# The fill clipping lives in the shader now — the liquid sits static at
	# full size and the shader reveals it bottom-to-top with a sloshing
	# sine surface instead of a flat line.
	var liquid := TextureRect.new()
	liquid.texture = TEX_PITCHER_FULL
	liquid.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	liquid.stretch_mode = TextureRect.STRETCH_SCALE
	liquid.custom_minimum_size = Vector2(PITCHER_W, PITCHER_H)
	liquid.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var liquid_mat := ShaderMaterial.new()
	liquid_mat.shader = preload("res://shaders/liquid_fill.gdshader")
	liquid_mat.set_shader_parameter("fill_fraction", 0.0)
	liquid.material = liquid_mat
	holder.add_child(liquid)
	_liquid_mat = liquid_mat

	# Bottom-anchored brand line: "A game by [icon] DamianDev" — the icon
	# is part of the brand, so it sits between the words rather than in front.
	var byrow := HBoxContainer.new()
	byrow.add_theme_constant_override("separation", 14)
	byrow.alignment = BoxContainer.ALIGNMENT_CENTER
	byrow.mouse_filter = Control.MOUSE_FILTER_IGNORE
	byrow.anchor_left = 0.0
	byrow.anchor_right = 1.0
	byrow.anchor_top = 1.0
	byrow.anchor_bottom = 1.0
	byrow.offset_left = 0.0
	byrow.offset_right = 0.0
	byrow.offset_top = -112.0
	byrow.offset_bottom = -34.0
	byrow.grow_horizontal = Control.GROW_DIRECTION_BOTH
	overlay.add_child(byrow)

	var bylabel := Label.new()
	bylabel.text = tr("a game by")
	bylabel.add_theme_font_override("font", FONT_GRAND)
	bylabel.add_theme_font_size_override("font_size", 34)
	bylabel.add_theme_color_override("font_color", Color(1, 1, 1, 0.65))
	bylabel.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	bylabel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	byrow.add_child(bylabel)

	var icon := TextureRect.new()
	icon.texture = TEX_DEVICON
	icon.custom_minimum_size = Vector2(62, 72)
	icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	icon.mouse_filter = Control.MOUSE_FILTER_IGNORE
	byrow.add_child(icon)

	var namelabel := Label.new()
	namelabel.text = "DamianDev"
	namelabel.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	namelabel.add_theme_font_override("font", FONT_GRAND)
	namelabel.add_theme_font_size_override("font_size", 46)
	namelabel.add_theme_color_override("font_color", Color(1, 1, 1, 0.95))
	namelabel.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	namelabel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	byrow.add_child(namelabel)
