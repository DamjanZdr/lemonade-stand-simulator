extends Node
## Persists user settings (audio volumes, graphics toggles) across sessions
## using a ConfigFile at user://settings.cfg.

const CONFIG_PATH := "user://settings.cfg"
const SECTION_AUDIO := "audio"
const SECTION_GRAPHICS := "graphics"
const SECTION_GAMEPLAY := "gameplay"
const SECTION_CONTROLS := "controls"

## Actions the player can remap from the Controls settings tab.
const REMAPPABLE_ACTIONS: Array[String] = [
	"move_forward",
	"move_back",
	"move_left",
	"move_right",
	"sprint",
	"jump",
	"crouch",
	"primary_interact",
	"secondary_interact",
]

const DEFAULT_MASTER_VOLUME := 0.5
const DEFAULT_SFX_VOLUME := 0.5
const DEFAULT_MUSIC_VOLUME := 0.5
const DEFAULT_FULLSCREEN := true
const DEFAULT_VSYNC := false
const DEFAULT_ENHANCED_LIGHTING := true
const DEFAULT_FPS_COUNTER := false
const DEFAULT_AUTOSAVE_MINUTES := 5.0
const DEFAULT_GRAPHICS_QUALITY := "high"
const DEFAULT_FPS_CAP := 120
const FPS_CAP_OPTIONS: Array[int] = [60, 120, 240, 0] # 0 = uncapped
const AUTOSAVE_MIN_MINUTES := 2.0
const AUTOSAVE_MAX_MINUTES := 15.0
const DEFAULT_MOUSE_SENSITIVITY := 1.3
const MOUSE_SENSITIVITY_MIN := 0.5
const MOUSE_SENSITIVITY_MAX := 2.0
const DEFAULT_FOV := 90.0
const FOV_MIN := 75.0
const FOV_MAX := 105.0
const DEFAULT_LANGUAGE := "auto"
const SUPPORTED_LOCALES: Array[String] = ["en", "de", "pl", "zh_CN"]

const GRAPHICS_PRESETS := {
	"epic": {
		"shadow_size": 4096,
		"soft_shadow": 3,
		"msaa": 2,
		"fxaa": false,
		"grass_multiplier": 1.2,
		"grass_draw_mult": 1.3,
		"grass_max_blades": 6000,
		"grass_view_distance": 74.0,
		"house_lod_distance": 200.0,
		"lighting_level": 3,
		"ssao": true,
		"ssil": true,
		"glow": true,
	},
	"high": {
		"shadow_size": 2048,
		"soft_shadow": 2,
		"msaa": 2,
		"fxaa": true,
		"grass_multiplier": 0.6,
		"grass_draw_mult": 1.1,
		"grass_max_blades": 4000,
		"grass_view_distance": 66.7,
		"house_lod_distance": 140.0,
		"lighting_level": 2,
		"ssao": true,
		"ssil": false,
		"glow": true,
	},
	"medium": {
		"shadow_size": 2048,
		"soft_shadow": 1,
		"msaa": 0,
		"fxaa": true,
		"grass_multiplier": 0.3,
		"grass_draw_mult": 0.8,
		"grass_max_blades": 1800,
		"grass_view_distance": 53.3,
		"house_lod_distance": 90.0,
		"lighting_level": 1,
		"ssao": true,
		"ssil": false,
		"glow": true,
	},
	"low": {
		"shadow_size": 1024,
		"soft_shadow": 0,
		"msaa": 0,
		"fxaa": true,
		"grass_multiplier": 0.12,
		"grass_draw_mult": 0.5,
		"grass_max_blades": 700,
		"grass_view_distance": 40.0,
		"house_lod_distance": 55.0,
		"lighting_level": 0,
		"ssao": true,
		"ssil": false,
		"glow": true,
	},
}

signal settings_loaded()
signal gameplay_changed()
signal graphics_quality_applied()
signal language_changed()
## A rebind changed one or more actions (every SettingsPanel refreshes).
signal keybinds_changed()
## Saved value for an action that lost its key to another action's rebind.
const UNBOUND_BINDING := "none"

## Weak integrated GPUs render at 65 % scale on first launch — native res
## is what kills them. Persisted once saved; the settings slider wins after.
const WEAK_GPU_HINTS := ["intel", "iris", "uhd", "graphics", "mx130", "mx150"]
## Cached result of _default_graphics_quality() (adapter name never changes).
var _detected_quality: String = ""
## Mobile dGPUs ("RTX 3050 Laptop GPU" etc.) — capable but thermally
## limited, so they get a lighter default (90% scale, Medium) not the floor.
const LAPTOP_GPU_HINTS := ["laptop"]
const RENDER_SCALE_MIN := 0.5
const RENDER_SCALE_MAX := 1.0

var _mouse_sensitivity := DEFAULT_MOUSE_SENSITIVITY
var _fov := DEFAULT_FOV
var _family_friendly_names := false


func _ready() -> void:
	load_settings()


## Load settings from disk and apply them to AudioServer / DisplayServer.
func load_settings() -> void:
	var cfg := ConfigFile.new()
	var err := cfg.load(CONFIG_PATH)
	# Always launch fullscreen. The Settings fullscreen toggle still works
	# for the current session, but every launch starts fullscreen.
	DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN)
	# Language resolves to a saved choice or falls back to Steam/OS
	# detection — applies even on a fresh install (early return below).
	apply_language()
	# FPS cap defaults on (saves power on high-refresh machines) even
	# before a config exists — a saved value overrides it below.
	Engine.max_fps = DEFAULT_FPS_CAP
	# Render scale: saved value wins; otherwise auto-detect weak iGPUs.
	apply_render_scale(
		float(
			cfg.get_value(
				SECTION_GRAPHICS, "render_scale", _detect_default_render_scale()
			)
		)
	)
	if err != OK:
		# Fresh install on weak hardware: pair the lower render scale with a
		# lighter preset — scale alone can't save iGPUs, and laptop dGPUs
		# throttle under Medium+ anyway.
		# Capable GPUs get DEFAULT_GRAPHICS_QUALITY explicitly — without it the
		# render state stays at raw project defaults while the settings UI
		# claims the default preset.
		apply_graphics_quality(_default_graphics_quality())
		settings_loaded.emit()
		return
	# Audio
	var master := cfg.get_value(SECTION_AUDIO, "master", DEFAULT_MASTER_VOLUME) as float
	var sfx := cfg.get_value(SECTION_AUDIO, "sfx", DEFAULT_SFX_VOLUME) as float
	var music := cfg.get_value(SECTION_AUDIO, "music", DEFAULT_MUSIC_VOLUME) as float
	AudioServer.set_bus_volume_db(0, linear_to_db(master))
	if AudioServer.get_bus_count() > 1:
		AudioServer.set_bus_volume_db(1, linear_to_db(sfx))
	if AudioServer.get_bus_count() > 2:
		AudioServer.set_bus_volume_db(2, linear_to_db(music))
	# Graphics
	var vsync := cfg.get_value(SECTION_GRAPHICS, "vsync", DEFAULT_VSYNC) as bool
	DisplayServer.window_set_vsync_mode(
		DisplayServer.VSYNC_ENABLED if vsync else DisplayServer.VSYNC_DISABLED
	)
	var quality := cfg.get_value(
		SECTION_GRAPHICS, "graphics_quality", _default_graphics_quality()
	) as String
	apply_graphics_quality(quality)
	# Gameplay
	_mouse_sensitivity = clampf(
		cfg.get_value(SECTION_GAMEPLAY, "mouse_sensitivity", DEFAULT_MOUSE_SENSITIVITY) as float,
		MOUSE_SENSITIVITY_MIN,
		MOUSE_SENSITIVITY_MAX,
	)
	_fov = clampf(cfg.get_value(SECTION_GAMEPLAY, "fov", DEFAULT_FOV) as float, FOV_MIN, FOV_MAX)
	_family_friendly_names = cfg.get_value(SECTION_GAMEPLAY, "family_friendly_names", false) as bool
	var cap := cfg.get_value(SECTION_GRAPHICS, "fps_cap", DEFAULT_FPS_CAP) as int
	if cap > 0 and cap not in FPS_CAP_OPTIONS:
		cap = DEFAULT_FPS_CAP
	Engine.max_fps = cap
	# Keybinds
	apply_saved_keybinds()
	settings_loaded.emit()


func apply_graphics_quality(quality: String) -> void:
	var preset: Dictionary = GRAPHICS_PRESETS.get(
		quality,
		GRAPHICS_PRESETS[DEFAULT_GRAPHICS_QUALITY],
	)
	# Directional shadow map size / soft shadow filter are read from
	# ProjectSettings when the shadow atlas is allocated.
	ProjectSettings.set_setting(
		"rendering/lights_and_shadows/directional_shadow/size",
		preset["shadow_size"],
	)
	ProjectSettings.set_setting(
		"rendering/lights_and_shadows/directional_shadow/soft_shadow_filter_quality",
		preset["soft_shadow"],
	)
	# MSAA / FXAA live on the root viewport.
	var tree := Engine.get_main_loop() as SceneTree
	if tree != null:
		var vp := tree.root
		vp.msaa_3d = preset["msaa"] as Viewport.MSAA
		if preset["fxaa"]:
			vp.screen_space_aa = Viewport.SCREEN_SPACE_AA_FXAA
		else:
			vp.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
		var env := vp.world_3d.environment if vp.world_3d != null else null
		if env != null:
			env.ssao_enabled = preset["ssao"]
			env.ssil_enabled = preset["ssil"]
			env.glow_enabled = preset["glow"]
	# Tell grass scatterers to regenerate with the new density multiplier,
	# baked grass patches to thin out, and houses to re-evaluate their
	# LOD swap distance.
	if tree != null:
		tree.call_group("grass_scatterer", "regenerate")
		tree.call_group("neighborhood", "apply_grass_quality")
		tree.call_group(
			"neighborhood",
			"apply_house_lod_distance",
			float(preset.get("house_lod_distance", 200.0)),
		)
	graphics_quality_applied.emit()


## Save current settings to disk.
func save_settings() -> void:
	var cfg := ConfigFile.new()
	# Load existing keys first so other sections (e.g. gameplay) survive.
	cfg.load(CONFIG_PATH)
	# Audio
	var master := db_to_linear(AudioServer.get_bus_volume_db(0))
	var sfx := master
	var music := master
	if AudioServer.get_bus_count() > 1:
		sfx = db_to_linear(AudioServer.get_bus_volume_db(1))
	if AudioServer.get_bus_count() > 2:
		music = db_to_linear(AudioServer.get_bus_volume_db(2))
	cfg.set_value(SECTION_AUDIO, "master", master)
	cfg.set_value(SECTION_AUDIO, "sfx", sfx)
	cfg.set_value(SECTION_AUDIO, "music", music)
	# Graphics
	cfg.set_value(
		SECTION_GRAPHICS,
		"fullscreen",
		DisplayServer.window_get_mode() == DisplayServer.WINDOW_MODE_FULLSCREEN,
	)
	cfg.set_value(
		SECTION_GRAPHICS,
		"vsync",
		DisplayServer.window_get_vsync_mode() != DisplayServer.VSYNC_DISABLED,
	)
	cfg.set_value(SECTION_GRAPHICS, "graphics_quality", get_graphics_quality())
	cfg.set_value(SECTION_GRAPHICS, "fps_cap", get_fps_cap())
	cfg.set_value(SECTION_GRAPHICS, "render_scale", get_render_scale())
	cfg.save(CONFIG_PATH)


func _detect_default_render_scale() -> float:
	var gpu := RenderingServer.get_video_adapter_name().to_lower()
	for hint in WEAK_GPU_HINTS:
		if gpu.contains(hint):
			return 0.65
	for hint in LAPTOP_GPU_HINTS:
		if gpu.contains(hint):
			return 0.9
	return 1.0


func apply_render_scale(scale: float) -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		return
	tree.root.scaling_3d_scale = clampf(scale, RENDER_SCALE_MIN, RENDER_SCALE_MAX)


func get_render_scale() -> float:
	var cfg := ConfigFile.new()
	if cfg.load(CONFIG_PATH) != OK:
		return _detect_default_render_scale()
	return clampf(
		float(
			cfg.get_value(SECTION_GRAPHICS, "render_scale", _detect_default_render_scale())
		),
		RENDER_SCALE_MIN,
		RENDER_SCALE_MAX,
	)


func set_render_scale(scale: float) -> void:
	scale = clampf(scale, RENDER_SCALE_MIN, RENDER_SCALE_MAX)
	var cfg := ConfigFile.new()
	cfg.load(CONFIG_PATH)
	cfg.set_value(SECTION_GRAPHICS, "render_scale", scale)
	cfg.save(CONFIG_PATH)
	apply_render_scale(scale)


## Preset for a machine with no saved choice: weak iGPUs get "low", laptop
## dGPUs "medium", everything else DEFAULT_GRAPHICS_QUALITY. Every reader
## (main.gd, grass, lighting, LOD) must fall back to this, not to "high" —
## otherwise a fresh install's auto-detected preset is overridden at once.
func _default_graphics_quality() -> String:
	if _detected_quality == "":
		var scale := _detect_default_render_scale()
		if scale <= 0.65:
			_detected_quality = "low"
		elif scale < 1.0:
			_detected_quality = "medium"
		else:
			_detected_quality = DEFAULT_GRAPHICS_QUALITY
	return _detected_quality


func get_graphics_quality() -> String:
	var cfg := ConfigFile.new()
	if cfg.load(CONFIG_PATH) != OK:
		return _default_graphics_quality()
	var q := cfg.get_value(
		SECTION_GRAPHICS, "graphics_quality", _default_graphics_quality()
	) as String
	if not GRAPHICS_PRESETS.has(q):
		return _default_graphics_quality()
	return q


func set_graphics_quality(quality: String) -> void:
	if not GRAPHICS_PRESETS.has(quality):
		quality = DEFAULT_GRAPHICS_QUALITY
	var cfg := ConfigFile.new()
	cfg.load(CONFIG_PATH)
	cfg.set_value(SECTION_GRAPHICS, "graphics_quality", quality)
	cfg.save(CONFIG_PATH)
	apply_graphics_quality(quality)


func get_fps_cap() -> int:
	var cfg := ConfigFile.new()
	if cfg.load(CONFIG_PATH) != OK:
		return DEFAULT_FPS_CAP
	var cap := cfg.get_value(SECTION_GRAPHICS, "fps_cap", DEFAULT_FPS_CAP) as int
	return cap if cap in FPS_CAP_OPTIONS else DEFAULT_FPS_CAP


func set_fps_cap(cap: int) -> void:
	if cap not in FPS_CAP_OPTIONS:
		cap = DEFAULT_FPS_CAP
	var cfg := ConfigFile.new()
	cfg.load(CONFIG_PATH)
	cfg.set_value(SECTION_GRAPHICS, "fps_cap", cap)
	cfg.save(CONFIG_PATH)
	Engine.max_fps = cap


func get_grass_density_multiplier() -> float:
	return GRAPHICS_PRESETS[get_graphics_quality()].grass_multiplier


func get_grass_draw_multiplier() -> float:
	return GRAPHICS_PRESETS[get_graphics_quality()].grass_draw_mult


func get_grass_max_blades() -> int:
	return GRAPHICS_PRESETS[get_graphics_quality()].grass_max_blades


## Draw radius for baked grass patches — Epic keeps the authored 80m,
## Low halves it, tiers interpolate.
func get_grass_view_distance() -> float:
	return GRAPHICS_PRESETS[get_graphics_quality()].grass_view_distance


## Enhanced-lighting tier for the current preset: 0=off (Low), 1=light
## (Medium), 2=reduced (High), 3=full (Epic). Lighting strength follows
## the preset — there is no separate user toggle.
func get_lighting_level() -> int:
	return int(GRAPHICS_PRESETS[get_graphics_quality()].lighting_level)


## Distance at which full house meshes swap to the cheap LOD shell.
func get_house_lod_distance() -> float:
	return float(GRAPHICS_PRESETS[get_graphics_quality()].get("house_lod_distance", 200.0))


## Save a single graphics toggle value (for enhanced_lighting / fps_counter,
## which are handled by main.gd and not queryable from DisplayServer).
func save_graphics_bool(key: String, value: bool) -> void:
	var cfg := ConfigFile.new()
	cfg.load(CONFIG_PATH)
	cfg.set_value(SECTION_GRAPHICS, key, value)
	cfg.save(CONFIG_PATH)


## Read a graphics bool from the config file (with default).
func get_graphics_bool(key: String, default: bool) -> bool:
	var cfg := ConfigFile.new()
	var err := cfg.load(CONFIG_PATH)
	if err != OK:
		return default
	return cfg.get_value(SECTION_GRAPHICS, key, default) as bool


## Autosave interval in minutes (2-15, default 5).
func get_autosave_minutes() -> float:
	var cfg := ConfigFile.new()
	if cfg.load(CONFIG_PATH) != OK:
		return DEFAULT_AUTOSAVE_MINUTES
	var v := cfg.get_value(SECTION_GAMEPLAY, "autosave_minutes", DEFAULT_AUTOSAVE_MINUTES) as float
	return clampf(v, AUTOSAVE_MIN_MINUTES, AUTOSAVE_MAX_MINUTES)


func set_autosave_minutes(minutes: float) -> void:
	_set_gameplay_value(
		"autosave_minutes",
		clampf(minutes, AUTOSAVE_MIN_MINUTES, AUTOSAVE_MAX_MINUTES),
	)


## Mouse sensitivity multiplier (0.5-2.0, default 1.0).
func get_mouse_sensitivity() -> float:
	return _mouse_sensitivity


func set_mouse_sensitivity(value: float, persist := true) -> void:
	_mouse_sensitivity = clampf(value, MOUSE_SENSITIVITY_MIN, MOUSE_SENSITIVITY_MAX)
	if persist:
		_set_gameplay_value("mouse_sensitivity", _mouse_sensitivity)
	gameplay_changed.emit()


## First-person camera field of view (75-105, default 90).
func get_fov() -> float:
	return _fov


func set_fov(value: float, persist := true) -> void:
	_fov = clampf(value, FOV_MIN, FOV_MAX)
	if persist:
		_set_gameplay_value("fov", _fov)
	gameplay_changed.emit()


## Streamer-safe mode: replaces pun/edgy NPC names with regular ones.
## Display-side only — npc ids and save data are untouched.
func get_family_friendly_names() -> bool:
	return _family_friendly_names


func set_family_friendly_names(value: bool, persist := true) -> void:
	_family_friendly_names = value
	if persist:
		_set_gameplay_value("family_friendly_names", value)
	gameplay_changed.emit()


func _set_gameplay_value(key: String, value: Variant) -> void:
	var cfg := ConfigFile.new()
	cfg.load(CONFIG_PATH)
	cfg.set_value(SECTION_GAMEPLAY, key, value)
	cfg.save(CONFIG_PATH)


# === LANGUAGE ===


## Raw setting: "auto" or one of SUPPORTED_LOCALES.
func get_language_setting() -> String:
	var cfg := ConfigFile.new()
	if cfg.load(CONFIG_PATH) != OK:
		return DEFAULT_LANGUAGE
	var lang := cfg.get_value(SECTION_GAMEPLAY, "language", DEFAULT_LANGUAGE) as String
	return lang if lang == DEFAULT_LANGUAGE or lang in SUPPORTED_LOCALES else DEFAULT_LANGUAGE


## Effective locale — the saved choice, or Steam/OS detection on "auto".
func get_language() -> String:
	var saved := get_language_setting()
	if saved != DEFAULT_LANGUAGE:
		return saved
	return _detect_language()


func set_language(lang: String) -> void:
	if lang != DEFAULT_LANGUAGE and lang not in SUPPORTED_LOCALES:
		lang = DEFAULT_LANGUAGE
	_set_gameplay_value("language", lang)
	TranslationServer.set_locale(lang if lang != DEFAULT_LANGUAGE else _detect_language())
	language_changed.emit()


func apply_language() -> void:
	TranslationServer.set_locale(get_language())


func _detect_language() -> String:
	var candidates: Array[String] = []
	if NetworkManager.is_steam_initialized():
		candidates.append(Steam.getCurrentGameLanguage().to_lower())
	candidates.append(OS.get_locale().to_lower())
	for c in candidates:
		if c.begins_with("zh") or c.contains("chinese"):
			return "zh_CN"
		if c.begins_with("de") or c == "german":
			return "de"
		if c.begins_with("pl") or c == "polish":
			return "pl"
	return "en"


# === KEYBINDS ===
# Saved as "key:<physical_keycode>" or "mouse:<button_index>" per action.


## Rebind an action to a single input event. Any other remappable action
## holding the same binding loses it — two actions never share one key.
func rebind_action(action: String, event: InputEvent) -> void:
	var serialized := _serialize_input_event(event)
	if serialized == "":
		return
	if not InputMap.has_action(action):
		InputMap.add_action(action)
	var cfg := ConfigFile.new()
	cfg.load(CONFIG_PATH)
	for other in REMAPPABLE_ACTIONS:
		if other == action or not InputMap.has_action(other):
			continue
		for ev in InputMap.action_get_events(other):
			if _events_equal(ev, event):
				InputMap.action_erase_event(other, ev)
				# Persist "explicitly unbound". Erasing the key made the next
				# launch fall back to the project default — the same key the
				# rebound action now uses, i.e. a duplicate binding.
				cfg.set_value(SECTION_CONTROLS, other, UNBOUND_BINDING)
	InputMap.action_erase_events(action)
	InputMap.action_add_event(action, event)
	cfg.set_value(SECTION_CONTROLS, action, serialized)
	cfg.save(CONFIG_PATH)
	keybinds_changed.emit()


## Re-apply persisted keybinds over the project.godot defaults.
func apply_saved_keybinds() -> void:
	var cfg := ConfigFile.new()
	if cfg.load(CONFIG_PATH) != OK:
		return
	for action in REMAPPABLE_ACTIONS:
		var saved: String = str(cfg.get_value(SECTION_CONTROLS, action, ""))
		if saved == "":
			continue
		if saved == UNBOUND_BINDING:
			# Lost its key to another action's rebind — stay unbound.
			if InputMap.has_action(action):
				InputMap.action_erase_events(action)
			continue
		var event := _deserialize_input_event(saved)
		if event == null:
			continue
		if not InputMap.has_action(action):
			InputMap.add_action(action)
		InputMap.action_erase_events(action)
		InputMap.action_add_event(action, event)


## First bound event for an action, or null when unbound.
func get_action_binding(action: String) -> InputEvent:
	if not InputMap.has_action(action):
		return null
	var events := InputMap.action_get_events(action)
	return events[0] if not events.is_empty() else null


func _events_equal(a: InputEvent, b: InputEvent) -> bool:
	if a is InputEventKey and b is InputEventKey:
		var ka := a as InputEventKey
		var kb := b as InputEventKey
		if ka.physical_keycode != KEY_NONE and kb.physical_keycode != KEY_NONE:
			return ka.physical_keycode == kb.physical_keycode
		# project.godot defaults may be keycode-only (physical 0): compare
		# layout keycodes, or a rebind never strips a default and two
		# actions end up sharing a key.
		return _logical_keycode(ka) == _logical_keycode(kb)
	if a is InputEventMouseButton and b is InputEventMouseButton:
		return (
			(a as InputEventMouseButton).button_index == (b as InputEventMouseButton).button_index
		)
	return false


func _logical_keycode(ev: InputEventKey) -> int:
	if ev.keycode != KEY_NONE:
		return ev.keycode
	return DisplayServer.keyboard_get_keycode_from_physical(ev.physical_keycode)


func _serialize_input_event(event: InputEvent) -> String:
	if event is InputEventKey:
		return "key:%d" % (event as InputEventKey).physical_keycode
	if event is InputEventMouseButton:
		return "mouse:%d" % (event as InputEventMouseButton).button_index
	return ""


func _deserialize_input_event(data: String) -> InputEvent:
	var parts := data.split(":")
	if parts.size() != 2:
		return null
	if parts[0] == "key":
		var e := InputEventKey.new()
		e.physical_keycode = parts[1].to_int() as Key
		return e
	if parts[0] == "mouse":
		var e := InputEventMouseButton.new()
		e.button_index = parts[1].to_int() as MouseButton
		return e
	return null
