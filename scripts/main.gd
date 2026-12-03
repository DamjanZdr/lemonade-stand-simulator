extends Node
## Main scene root. Wires everything together at startup.

const CASH_PICKUP_SCENE: PackedScene = preload("res://scenes/objects/cash_pickup.tscn")
const OUTLINE_SCENE: PackedScene = preload("res://scenes/ui/outline_overlay.tscn")
const DAY_SUMMARY_SCENE: PackedScene = preload("res://scenes/ui/day_summary.tscn")

const WORLD_MENU_SCENE: PackedScene = preload("res://scenes/ui/world_menu.tscn")
const PLAYER_SCENE_PATH := "res://scenes/player/player.tscn"
const COOP_LIGHTMAP_PATH := "res://scenes/world/world_coop.lmbake"
const VERSUS_LIGHTMAP_PATH := "res://scenes/world/world_versus.lmbake"
const DeliveryGrid := preload("res://scripts/systems/delivery_grid.gd")
const DIM_SHADER: Shader = preload("res://shaders/radial_dim_fade.gdshader")
const MENU_FONT: FontFile = preload("res://assets/fonts/AmaticSC-Bold.ttf")

## Game states. MAIN_MENU shows the in-world menu overlay; LOBBY is the
## pre-game customization phase; PLAYING is the active simulation.
enum MenuState {
	MAIN_MENU,
	LOBBY,
	PLAYING,
}

@onready var world: Node3D = $World
@onready var players_node: Node3D = $Players
@onready var world_objects: Node3D = $WorldObjects
@onready var player_spawner: MultiplayerSpawner = $MultiplayerSpawner
@onready var world_spawner: MultiplayerSpawner = $WorldSpawner
@onready var spawner: Node = $CustomerSpawner
@onready var spawner2: Node = $CustomerSpawner2
@onready var ped_spawner: Node = $PedestrianSpawner
@onready var delivery: Node = $DeliverySystem
@onready var delivery2: Node = $DeliverySystem2
@onready var hud: CanvasLayer = $HUD
@onready var stand_unit: StandUnit = world.find_child("StandUnit", true, false) as StandUnit
@onready var stand_unit2: StandUnit = world.find_child("StandUnit2", true, false) as StandUnit
@onready var lobby_camera: Camera3D = $LobbyCamera
@onready var main_menu_camera: Camera3D = $MainMenuCameras/MainMenuCamera
@onready var lobby_ui: Control = $LobbyUI
@onready var lobby_player_models: Node3D = $LobbyPlayerModels
@onready var lobby_cam_stand1: Camera3D = $LobbyCamStand1
@onready var lobby_cam_stand2: Camera3D = $LobbyCamStand2
@onready var stand_change_cam_end: Marker3D = $MainMenuCameras/StandChangeCameraEnd
@onready var stand_change_cam_start: Marker3D = $MainMenuCameras/StandChangeCameraStart
@onready var stand1_start_position: Marker3D = $Stand1StartPosition
@onready var stand2_start_position: Marker3D = $Stand2StartPosition
@onready var _transition_blur_rect: ColorRect = $TransitionOverlay/BlurRect
@onready var _transition_overlay: CanvasLayer = $TransitionOverlay

## In-game ESC menu (built at runtime).
var _esc_menu: CanvasLayer = null
var _esc_menu_visible: bool = false

## FPS counter label (toggled with F key)
var _fps_label: Label = null
var _fps_shown: bool = false
var _fps_timer: float = 0.0

## The locally-controlled player, once spawned. Player is now spawned
## dynamically per connected peer (host + anyone who joins) instead of
## being a static scene node, so a second real player can get their own
## instance instead of everyone sharing "the" Player.
var _local_player: Player = null
var _outline_sys: Node = null
var _duck_spawner: Node = null
## peer_id -> StandUnit this peer's spawned player was assigned to.
## Assignment order: the host (peer 1) always gets the primary stand;
## whoever connects next gets the next stand, and so on.
var _assigned_stands: Dictionary = { }

var _cash_drop_pos: Vector3 = Vector3(0, 1.05, -0.4)

var _world_env: WorldEnvironment
var _default_ambient_color: Color
var _default_exposure: float

var _voxel_gi: VoxelGI = null
var _reflection_probe: ReflectionProbe = null
var _fill_light: OmniLight3D = null
var _orig_ssr: bool = false
var _orig_ssao: bool = false
var _orig_ssil: bool = false
var _orig_sdfgi: bool = false
var _orig_sdfgi_energy: float = 1.0
var _orig_tonemap_mode: int = 0
var _orig_tonemap_white: float = 1.0
var _orig_tonemap_exposure: float = 1.0
## Last day-cycle multipliers applied by _on_day_timer_updated. The
## enhanced/disable lighting paths write static authored env values that
## would stomp time-of-day — these get re-applied on top after every
## lighting re-apply so a quality change can't snap the world to peak day.
var _tod_exposure_mult: float = 1.0
var _tod_ambient_mult: float = 1.0
var _orig_ambient_source: int = 0
var _orig_ambient_color: Color = Color.WHITE
var _orig_ambient_sky: float = 0.0
var _orig_glow: bool = false
## -1 = not captured yet. Captured on the FIRST enhanced-lighting apply so
## re-applying a different tier can't store enhanced values as "originals".
var _orig_shadow_blur: float = -1.0
var _orig_shadow_normal_bias: float = -1.0
var _orig_shadow_bias: float = -1.0
var _orig_fill_energy: float = -1.0

## Lobby phase: true while in the lobby, false once the game starts.
## During lobby, the LobbyCamera is active and game systems are paused.
var _in_lobby: bool = true

## Current game state. MAIN_MENU is the in-world menu overlay shown on
## first load; LOBBY is the pre-game customization; PLAYING is active sim.
var _game_state: MenuState = MenuState.LOBBY

## The in-world main menu overlay (instantiated when entering MAIN_MENU).
var _world_menu: CanvasLayer = null

## True for the local late joiner once the host has started their spawn-in.
var _late_join_camera_pending: bool = false
## Set when the client's world snapshot has finished applying. The
## late-join Day X screen stays up until this is true so the heavy
## world-state load happens behind the black screen instead of
## freezing the lobby/game mid-transition.
var _late_join_world_ready: bool = true

## True after the host has notified clients to start their game transition.
## Prevents duplicate notify_clients_start() calls.
var _host_ready_notified: bool = false

## Pending transition params for when the local player becomes ready.
## Stores {fade_rect, day_label, dim_panel} so _on_local_player_ready
## can run the full fade-to-black + Day X sequence once the player exists.
var _pending_transition: Dictionary = { }

## Camera tween time for stand switching and game-start transition.
const CAMERA_TWEEN_TIME: float = 1.0

## --- Stand change transition ---
## When the player selects/creates a save from the menu, we play a
## looping camera whip transition while the save loads in the background.
## The camera tweens from current pos -> StandChangeCameraEnd, snaps to
## StandChangeCameraStart, then tweens back toward MainMenuCamera. If the
## save isn't loaded yet, it loops again. Motion blur intensifies during
## the whip and fades at the settle point.
var _transition_active: bool = false
var _transition_loaded: bool = false
var _world_setup_done: bool = false

## True while the Day X intro fade is running. Blocks normal ESC so the
## opening tween isn't frozen partway through. ESC during the intro skips
## it and opens the menu instead.
var _day_intro_active: bool = false
var _day_intro_tween: Tween = null
## True while _day_intro_tween is the Phase 1 fade whose callback starts the game.
var _day_intro_in_phase1: bool = false
## Set while ESC > Back to Menu fades out, until the main menu is shown.
var _leaving_to_menu: bool = false
var _day_intro_fade_rect: ColorRect = null
var _day_intro_day_label: Label = null
var _day_intro_dim_panel: ColorRect = null
# When true, _finish_transition will host a new game after the whip
# transition completes. Used by _on_menu_new_stand so the loading
# transition plays before the lobby is created.
var _host_after_transition: bool = false
# Deferred save/mode apply — consumed at the whip's snap point (max
# blur, camera away) so object respawn and layout swaps are hidden.
var _pending_apply: Callable = Callable()
var _transition_tween: Tween = null
var _transition_blur_tween: Tween = null
const TRANSITION_WHIP_TIME: float = 0.5
const TRANSITION_SETTLE_TIME: float = 0.8
# Mouse parallax for main menu camera.
var _menu_cam_base_pos: Vector3 = Vector3.ZERO
var _menu_cam_parallax_current: Vector2 = Vector2.ZERO
const MENU_CAM_PARALLAX_STRENGTH: float = 0.2
const MENU_CAM_PARALLAX_SMOOTH: float = 3.0


## Returns the camera node for the given stand index. These are
## Camera3D nodes placed in the editor — select one and click
## "Preview" in the editor viewport to see exactly what it sees.
func _get_lobby_cam(stand_index: int) -> Camera3D:
	match stand_index:
		0:
			return lobby_cam_stand1
		1:
			return lobby_cam_stand2
		_:
			return lobby_cam_stand1


func _ready() -> void:
	# Use the sky material set up in the editor (ProceduralSkyMaterial).
	_world_env = world.find_child("WorldEnvironment", true, false) as WorldEnvironment
	if _world_env and _world_env.environment:
		_orig_ssr = _world_env.environment.ssr_enabled
		_orig_ssao = _world_env.environment.ssao_enabled
		_orig_ssil = _world_env.environment.ssil_enabled
		_orig_sdfgi = _world_env.environment.sdfgi_enabled
		_orig_sdfgi_energy = _world_env.environment.sdfgi_energy
		_orig_tonemap_mode = _world_env.environment.tonemap_mode
		_orig_tonemap_white = _world_env.environment.tonemap_white
		_orig_tonemap_exposure = _world_env.environment.tonemap_exposure
		_orig_glow = _world_env.environment.glow_enabled
		_orig_ambient_source = _world_env.environment.ambient_light_source
		_orig_ambient_color = _world_env.environment.ambient_light_color
		_orig_ambient_sky = _world_env.environment.ambient_light_sky_contribution
		_world_env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
		_world_env.environment.ambient_light_color = Color(0.35, 0.35, 0.38, 1)
		_world_env.environment.ambient_light_sky_contribution = 0.6
		_default_ambient_color = _world_env.environment.ambient_light_color
		_default_exposure = _world_env.environment.tonemap_exposure

	# Mark static meshes for LightmapGI baking
	_mark_static_gi(world)
	# Apply the quality preset's env flags (SSAO/SSIL/glow) to the freshly
	# loaded world environment, then let enhanced lighting override on top.
	SettingsManager.apply_graphics_quality(SettingsManager.get_graphics_quality())
	if not SettingsManager.graphics_quality_applied.is_connected(_on_graphics_quality_applied):
		SettingsManager.graphics_quality_applied.connect(_on_graphics_quality_applied)
	# Apply the lighting tier implied by the active graphics preset.
	_apply_lighting()
	# Supporter-DLC duck spawner — listens for the host's daily noon
	# signal and brings one duck per eligible stand.
	_duck_spawner = preload("res://scripts/managers/duck_spawner.gd").new()
	add_child(_duck_spawner)

	# Create FPS counter label (toggled with F key)
	_fps_label = Label.new()
	_fps_label.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_LEFT)
	_fps_label.offset_left = 8
	_fps_label.offset_top = -30
	_fps_label.offset_right = 120
	_fps_label.offset_bottom = -4
	_fps_label.add_theme_font_size_override("font_size", 14)
	_fps_label.add_theme_color_override("font_color", Color(1, 1, 0.4, 0.9))
	_fps_label.add_theme_color_override("font_outline_color", Color.BLACK)
	_fps_label.add_theme_constant_override("outline_size", 3)
	_fps_label.text = "FPS: --"
	_fps_shown = SettingsManager.get_graphics_bool("fps_counter", false)
	_fps_label.visible = _fps_shown
	hud.add_child(_fps_label)

	# Connect to game_starting signal — when the host starts the game,
	# transition from lobby to game phase (camera tween, hide UI, start systems).
	LobbyManager.game_starting.connect(_on_game_starting)
	LobbyManager.roster_changed.connect(_apply_game_mode_layout)
	LobbyManager.late_join_starting.connect(_on_late_join_starting)
	LobbyManager.late_join_denied.connect(_on_late_join_denied)
	WorldSync.world_snapshot_applied.connect(_on_world_snapshot_applied)

	# Steam lobby invite popup — works in menu and in-game; the player
	# accepts/ignores instead of being auto-joined.
	var invite_popup := preload("res://scripts/ui/invite_popup.gd").new()
	add_child(invite_popup)
	NetworkManager.lobby_invite_received.connect(invite_popup.show_invite)
	invite_popup.accepted.connect(NetworkManager.join_game)
	NetworkManager.switch_lobby_requested.connect(_on_switch_lobby_requested)

	# If we're connected to a server (joining an existing game), go
	# straight to the lobby/game flow. Otherwise, show the in-world
	# main menu so the player can choose Play, Saves, or Join.
	# Note: Steam init creates a default multiplayer peer, so
	# has_multiplayer_peer() is true even without hosting/joining.
	# Use NetworkManager.connected instead.
	var has_session := NetworkManager.connected or not LobbyManager.roster.is_empty()
	GameLog.log(
		"[Main] _ready: has_session=%s connected=%s roster=%s"
		% [has_session, NetworkManager.connected, not LobbyManager.roster.is_empty()]
	)
	if has_session:
		# Already connected or have a roster — set up networking and
		# enter lobby/game flow.
		_ensure_esc_menu()
		_setup_lobby()
		_setup_networking()
		NetworkManager.server_disconnected.connect(_on_host_left)
		_game_state = MenuState.LOBBY
	else:
		# No multiplayer session — show the in-world main menu.
		# _setup_lobby() is deferred until we actually enter the lobby.
		_enter_main_menu()
		# An invite accepted mid-session left that session and reloaded
		# this scene; finish the join now.
		if NetworkManager.pending_join_lobby_id != 0:
			var target := NetworkManager.pending_join_lobby_id
			NetworkManager.pending_join_lobby_id = 0
			NetworkManager.join_game.call_deferred(target)


## Steam invite accepted while already in a lobby/game: checkpoint, leave the
## current session cleanly, and join the new lobby after the scene reload.
func _on_switch_lobby_requested(_target_lobby_id: int) -> void:
	if _game_state == MenuState.PLAYING:
		UpgradeManager.flush_active_stand()
		SaveManager.save_game(true)
	_go_to_main_menu()


## Sets up the lobby phase: positions the lobby camera, wires the lobby UI
## to the player model, and hides the HUD.
## Set stand 2's sign name based on the game mode.
## In versus mode, it's the rival's stand. In solo/coop, it mirrors
## stand 1 (shared stand).
func _is_versus_mode() -> bool:
	return (
		GameState.game_mode == GameState.GameMode.VERSUS
		or LobbyManager.game_mode == GameState.GameMode.VERSUS
	)


func _set_mode_node_active(node: Node, active: bool) -> void:
	if node is Node3D:
		node.visible = active
	node.process_mode = Node.PROCESS_MODE_INHERIT if active else Node.PROCESS_MODE_DISABLED
	for shape in node.find_children("*", "CollisionShape3D", true, false):
		(shape as CollisionShape3D).set_deferred("disabled", not active)
	for area in node.find_children("*", "Area3D", true, false):
		(area as Area3D).set_deferred("monitoring", active)
		(area as Area3D).set_deferred("monitorable", active)


func _apply_mode_lightmap(versus: bool) -> void:
	var path := VERSUS_LIGHTMAP_PATH if versus else COOP_LIGHTMAP_PATH
	if not ResourceLoader.exists(path):
		GameLog.log("[Lighting] mode lightmap missing: %s" % path)
		return
	var lightmap := world.find_child("LightmapGI", true, false) as LightmapGI
	var data := ResourceLoader.load(path, "LightmapGIData") as LightmapGIData
	if lightmap != null and data != null:
		# Re-assigning the same data re-registers the atlas with the
		# renderer for no gain — _apply_game_mode_layout fires several
		# times per session start, so skip the redundant swap.
		if lightmap.light_data == data:
			return
		lightmap.light_data = data
		GameLog.log("[Lighting] applied mode lightmap: %s" % path)
	else:
		GameLog.log(
			"[Lighting] lightmap swap failed: node=%s data=%s" % [lightmap != null, data != null]
		)


func _apply_game_mode_layout() -> void:
	var versus := _is_versus_mode()
	var effective_mode := (GameState.GameMode.VERSUS if versus else GameState.GameMode.COOP)
	_apply_mode_lightmap(versus)
	var single_house := world.find_child("single_stand_house2", true, false)
	var player_house2 := world.find_child("player_house2", true, false)
	if single_house == null or player_house2 == null:
		push_error(
			"Main: missing mode house nodes (single=%s, player2=%s)" % [single_house, player_house2]
		)
	else:
		_set_mode_node_active(single_house, effective_mode != GameState.GameMode.VERSUS)
		_set_mode_node_active(player_house2, effective_mode == GameState.GameMode.VERSUS)
	if stand_unit2 != null:
		stand_unit2.visible = versus
		stand_unit2.process_mode = (
			Node.PROCESS_MODE_INHERIT if versus else Node.PROCESS_MODE_DISABLED
		)
		for shape in stand_unit2.find_children("*", "CollisionShape3D", true, false):
			(shape as CollisionShape3D).set_deferred("disabled", not versus)
	for node in [spawner2, delivery2]:
		if node != null:
			node.process_mode = (
				Node.PROCESS_MODE_INHERIT if versus else Node.PROCESS_MODE_DISABLED
			)
	if not versus and delivery2 != null and delivery2.has_method("stop"):
		delivery2.stop()
	_apply_player_house_colors()


## Recolor each stand's house from its own style state
## (LobbyManager.stand_house_styles — wall/roof/fence live on the stand,
## not on a player). Stand 0 -> player_house, stand 1 -> player_house2.
## Unset fields stay at the authored scene colors.
func _apply_player_house_colors() -> void:
	var neighborhood := get_tree().get_first_node_in_group("neighborhood")
	if neighborhood == null or not neighborhood.has_method("apply_player_house_colors"):
		return
	for stand_idx in range(2):
		var custom: Dictionary = LobbyManager.stand_house_styles.get(stand_idx, { })
		var wall = custom.get("wall_color", Color.TRANSPARENT)
		var roof = custom.get("roof_color", Color.TRANSPARENT)
		var fence_band := int(custom.get("fence_gradient", -1))
		var house_name := StringName("player_house" if stand_idx == 0 else "player_house2")
		neighborhood.apply_player_house_colors(
			house_name,
			wall if wall is Color else Color.TRANSPARENT,
			roof if roof is Color else Color.TRANSPARENT,
			fence_band,
		)
	# Kill specular reflections on player-house surfaces — some ship at
	# roughness 0.5 and read as plastic shine under the sun. Surface 11 is
	# exempt (glossy accent the user wants to keep).
	for house_name in [&"player_house", &"player_house2"]:
		var house := neighborhood.find_child(String(house_name), true, false)
		if house != null:
			_set_surfaces_rough_except(house, 11)


func _set_stand2_name() -> void:
	if stand_unit2 == null or not stand_unit2.stand_display_name.is_empty():
		return
	if LobbyManager.game_mode == GameState.GameMode.VERSUS:
		stand_unit2.set_stand_name("Rival Stand")
	else:
		stand_unit2.set_stand_name(GameState.stand_name)


func _setup_lobby() -> void:
	_in_lobby = true
	# LobbyCamera is the active camera during the lobby
	lobby_camera.current = true
	# Hide the HUD during lobby — it'll be shown when the game starts
	if hud:
		hud.visible = false
	# Make lobby player models visible again (they were hidden when a
	# game started; re-show them on return to lobby).
	if lobby_player_models:
		lobby_player_models.visible = true
	# Wire the lobby UI to all player models so customization applies
	# to both (player sees their character regardless of which stand
	# the camera is looking at).
	var models: Array[PlayerVisuals] = []
	for child in lobby_player_models.get_children():
		var pv := child as PlayerVisuals
		if pv:
			models.append(pv)
	if not models.is_empty() and lobby_ui.has_method("set_player_visuals"):
		lobby_ui.set_player_visuals(models)
	# Make player models look at the lobby camera with their eyes
	if lobby_ui.has_method("set_look_at_target"):
		lobby_ui.set_look_at_target(lobby_camera)
	# Position the lobby camera at the default stand (stand 1)
	_position_lobby_camera(0, false)
	# Connect stand switch signal from lobby UI for camera tweening
	if lobby_ui.has_signal("stand_switched"):
		if not lobby_ui.stand_switched.is_connected(_on_stand_switched):
			lobby_ui.stand_switched.connect(_on_stand_switched)
		if not lobby_ui.return_to_menu_requested.is_connected(_on_return_to_menu):
			lobby_ui.return_to_menu_requested.connect(_on_return_to_menu)
	# Lobby UI is visible during the lobby phase.
	lobby_ui.visible = true
	# Reset to the Lobby tab every time we enter the lobby so the
	# previous session's tab (e.g. Customize) is not preserved.
	if lobby_ui.has_method("show_lobby_tab"):
		lobby_ui.show_lobby_tab()
	# Re-apply the mode layout so the lobby UI reflects the current
	# game mode (it was read in _ready() before the mode was set).
	if lobby_ui.has_method("apply_mode_layout"):
		lobby_ui.apply_mode_layout()
	_log_lighting_state("lobby")


## Dumps renderer + lighting state to the GameLog so multiplayer lighting
## bugs can be diagnosed from the joiner's game_log.txt.
func _log_lighting_state(tag: String) -> void:
	var lines: Array[String] = []
	lines.append(
		"renderer=%s adapter=%s"
		% [
			ProjectSettings.get_setting("rendering/renderer/rendering_method", "?"),
			RenderingServer.get_video_adapter_name(),
		]
	)
	if get_viewport().get_camera_3d():
		lines.append("camera=%s" % get_viewport().get_camera_3d().name)
	var env := _world_env.environment if _world_env else null
	if env:
		lines.append(
			(
				"env: amb_src=%d amb_col=%s amb_sky=%.2f exposure=%.2f tonemap=%d ssao=%s sdfgi=%s"
				% [
					env.ambient_light_source,
					env.ambient_light_color,
					env.ambient_light_sky_contribution,
					env.tonemap_exposure,
					env.tonemap_mode,
					env.ssao_enabled,
					env.sdfgi_enabled,
				]
			)
		)
	var sun := world.find_child("DirectionalLight", true, false) as DirectionalLight3D
	if sun:
		lines.append(
			"sun: energy=%.2f rot=%s shadow=%s"
			% [sun.light_energy, sun.rotation_degrees, sun.shadow_enabled]
		)
	var lgi := world.find_child("LightmapGI", true, false) as LightmapGI
	if lgi:
		lines.append(
			"lightmap: data=%s" % (lgi.light_data.resource_path if lgi.light_data else "null")
		)
	lines.append(
		"lighting_tier=%d quality=%s mode=%s"
		% [
			SettingsManager.get_lighting_level(),
			SettingsManager.get_graphics_quality(),
			"versus" if _is_versus_mode() else "coop",
		]
	)
	GameLog.log("[Lighting %s] %s" % [tag, " | ".join(lines)])

## --- In-world main menu ---


## Enter the MAIN_MENU state: show the MainMenuCamera, instantiate the
## world menu overlay, and freeze game systems.
func _enter_main_menu() -> void:
	_game_state = MenuState.MAIN_MENU
	_in_lobby = false
	# Use the MainMenuCamera as the active camera.
	if main_menu_camera:
		main_menu_camera.current = true
		_menu_cam_base_pos = main_menu_camera.global_position
		# Eagerly store the home transform and FOV so they're available
		# even after _transition_to_lobby() moves the camera.
		set_meta("_main_menu_cam_transform", main_menu_camera.global_transform)
		set_meta("_main_menu_cam_fov", main_menu_camera.fov)
	if lobby_camera:
		lobby_camera.current = false
	# Hide the HUD and lobby UI during the menu.
	if hud:
		hud.visible = false
	if lobby_ui:
		lobby_ui.visible = false
	# Instantiate the world menu overlay if not already present.
	if _world_menu == null or not is_instance_valid(_world_menu):
		_world_menu = WORLD_MENU_SCENE.instantiate() as CanvasLayer
		add_child(_world_menu)
		_world_menu.play_pressed.connect(_on_menu_play)
		_world_menu.saves_pressed.connect(_on_menu_saves)
		_world_menu.join_pressed.connect(_on_menu_join)
		_world_menu.host_pressed.connect(_on_menu_host)
		_world_menu.new_stand_requested.connect(_on_menu_new_stand)
		_world_menu.load_stand_requested.connect(_on_menu_load_stand)
		_world_menu.fullscreen_toggled.connect(_on_fullscreen_toggled)
		_world_menu.vsync_toggled.connect(_on_vsync_toggled)
		_world_menu.fps_toggled.connect(_on_fps_toggled)
	_world_menu.show_menu()
	# Instantiate the in-game ESC menu.
	_ensure_esc_menu()
	# If no save has been loaded yet (current_slot is empty), peek at
	# the most recent save's stand name so the sign shows the right
	# name on startup. The full save is only loaded on Play.
	if SaveManager.current_slot == "":
		var saves := SaveManager.list_saves()
		if not saves.is_empty():
			GameState.stand_name = saves[0].get("stand_name", saves[0].get("slot", ""))
	# Update stand sign: show the loaded stand name, or default text
	# if no saves exist at all (brand new player).
	var sign_text := GameState.stand_name
	if sign_text == "Lemonade Stand" and SaveManager.list_saves().is_empty():
		sign_text = "🍋 LEMONADE STAND 🍋"
	if stand_unit:
		stand_unit.set_stand_name(sign_text)
	if stand_unit2:
		stand_unit2.set_stand_name(sign_text)
	# Freeze game systems while in the menu.
	_set_systems_paused(true)
	# Connect network signals so we transition to the lobby when a
	# session is established (from Play/Host or Join).
	if not NetworkManager.lobby_created.is_connected(_on_menu_session_ready):
		NetworkManager.lobby_created.connect(_on_menu_session_ready)
	if not NetworkManager.server_connected.is_connected(_on_menu_session_ready):
		NetworkManager.server_connected.connect(_on_menu_session_ready)
	if not NetworkManager.connection_failed.is_connected(_on_menu_session_failed):
		NetworkManager.connection_failed.connect(_on_menu_session_failed)
	GameLog.log("[Main] Entered MAIN_MENU state")


## Pause or unpause game systems (spawners, day cycle, etc.) so the world
## stays frozen during the main menu.
func _set_systems_paused(paused: bool) -> void:
	var process_mode_val := Node.PROCESS_MODE_DISABLED if paused else Node.PROCESS_MODE_INHERIT
	for node in [spawner, spawner2, ped_spawner, delivery, delivery2]:
		if node:
			var secondary: bool = node == spawner2 or node == delivery2
			node.process_mode = (
				Node.PROCESS_MODE_DISABLED
				if secondary and not _is_versus_mode()
				else process_mode_val
			)
	if DayManager:
		DayManager.process_mode = process_mode_val


## Play button: load the most recent save and go to lobby, or if no
## saves exist, prompt the player to name their first stand.
func _on_menu_play() -> void:
	# If the player already selected a save in the saves panel, host that one.
	# Otherwise fall back to the most recently saved slot.
	var slot := SaveManager.current_slot if SaveManager.has_save() else ""
	if slot == "":
		var saves := SaveManager.list_saves()
		if not saves.is_empty():
			slot = saves[0].get("slot", "")
	if slot != "":
		# Defer the apply to the whip's snap point so the world swap
		# is hidden by the blur — then host once it finishes.
		_pending_apply = func():
			SaveManager.load_existing_game(slot)
			LobbyManager.game_mode = GameState.game_mode
			_apply_game_mode_layout()
		_host_after_transition = true
		_start_stand_transition(slot, slot)
		return
	# No saves — prompt for a stand name.
	_world_menu.show_name_entry()


## New stand created from the saves panel name dialog.
func _on_menu_new_stand(stand_name: String, game_mode: int) -> void:
	# Defer the new-game apply to the whip's snap point so the world
	# reset is hidden by the blur. host_game() is deferred to
	# _finish_transition so the lobby transition doesn't conflict with
	# the whip camera tween.
	_pending_apply = func():
		SaveManager.start_new_game(stand_name, game_mode)
		LobbyManager.game_mode = GameState.normalize_game_mode(game_mode)
		_apply_game_mode_layout()
	_host_after_transition = true
	_start_stand_transition(stand_name, stand_name)


## Load an existing stand from the saves panel.
func _on_menu_load_stand(slot_name: String) -> void:
	var saves := SaveManager.list_saves()
	var stand_name := slot_name
	for s in saves:
		if s.get("slot", "") == slot_name:
			stand_name = s.get("stand_name", slot_name)
			break
	# Defer the apply to the whip's snap point (max blur) so objects
	# respawn out of sight. If a transition is already running, apply
	# immediately — the camera is mid-flight anyway.
	var apply := func():
		SaveManager.load_existing_game(slot_name)
		LobbyManager.game_mode = GameState.game_mode
		_apply_game_mode_layout()
	if _transition_active:
		apply.call()
	else:
		_pending_apply = apply
		_start_stand_transition(slot_name, stand_name)


## Host button (from Saves panel): a save was selected, host a new game.
func _on_menu_host() -> void:
	NetworkManager.host_game()


## Settings handlers.
func _on_fullscreen_toggled(enabled: bool) -> void:
	if enabled:
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN)
	else:
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_WINDOWED)


func _on_vsync_toggled(enabled: bool) -> void:
	DisplayServer.window_set_vsync_mode(
		DisplayServer.VSYNC_ENABLED if enabled else DisplayServer.VSYNC_DISABLED
	)


func _on_graphics_quality_applied() -> void:
	# Re-apply so the new preset's lighting tier wins over what the preset
	# just wrote to the env.
	_apply_lighting()


## Enhanced lighting is tiered by graphics preset (0=off … 3=full).
## The saved user toggle only gates it — the preset decides the strength.
func _apply_lighting() -> void:
	if _world_env == null:
		return
	var level := SettingsManager.get_lighting_level()
	if level > 0:
		_enable_enhanced_lighting(level)
	else:
		_disable_enhanced_lighting()
	if _world_env and _world_env.environment:
		var env := _world_env.environment
		env.tonemap_exposure *= _tod_exposure_mult
		env.ambient_light_color *= _tod_ambient_mult
		EventBus.exposure_changed.emit(env.tonemap_exposure)


func _on_fps_toggled(enabled: bool) -> void:
	_fps_shown = enabled
	if _fps_label:
		_fps_label.visible = _fps_shown

## --- Stand change transition ---


## Start the camera whip transition. The save should already be loaded
## (or loading) via SaveManager. We play a looping whip effect and
## settle once the world is ready.
var _loading_sound_player: AudioStreamPlayer = null


func _start_stand_transition(slot_name: String, stand_name: String) -> void:
	if _transition_active:
		return
	_transition_active = true
	_transition_loaded = false
	if _transition_overlay:
		_transition_overlay.visible = true
	# Play the transition swoosh sound immediately on click,
	# skipping the first 0.3s, sped up 1.3x, with a short fade-in.
	AudioManager.play_sfx_ui("stand_transition_swoosh", 1.3, 0.0, 0.3, 0.1)
	_world_menu.set_busy("Loading %s..." % stand_name)
	# Hide the menu UI but keep the blur panel.
	_world_menu.hide_menu()
	# Make sure the MainMenuCamera is the active camera.
	if main_menu_camera:
		main_menu_camera.current = true
	print("[Transition] START slot=%s stand=%s" % [slot_name, stand_name])
	print("[Transition] MainMenuCamera pos=%s" % main_menu_camera.global_position)
	print("[Transition] End marker pos=%s" % stand_change_cam_end.global_position)
	print("[Transition] Start marker pos=%s" % stand_change_cam_start.global_position)
	print("[Transition] Stored main menu cam transform: %s" % _get_main_menu_cam_transform())
	# Mark as loaded only after the midpoint apply and world restore finish.
	# Save data applies synchronously, but object restoration is deferred.
	# The midpoint callback waits before revealing the selected world.
	_transition_loaded = false
	# Start the whip loop.
	_do_transition_whip()


## One iteration of the whip: current pos -> End, snap to Start, then
## either settle to MainMenuCamera (if loaded) or loop again.
func _do_transition_whip() -> void:
	if not _transition_active:
		return
	print("[Transition] WHIP START from pos=%s" % main_menu_camera.global_position)
	# Blur in.
	_tween_blur(1.0, TRANSITION_WHIP_TIME * 0.5)
	# Whip to End.
	if _transition_tween:
		_transition_tween.kill()
	_transition_tween = create_tween()
	_transition_tween.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN)
	# Tween only position, keep rotation fixed to avoid dipping.
	_transition_tween.tween_property(
		main_menu_camera,
		"global_position",
		stand_change_cam_end.global_position,
		TRANSITION_WHIP_TIME,
	)
	_transition_tween.tween_callback(
		func():
			# Snap to Start position (keep rotation).
			main_menu_camera.global_position = stand_change_cam_start.global_position
			# Apply the pending save/mode change while the screen is
			# fully blurred and the camera is on the far side — the
			# world mutates where the player can't see it.
			SaveManager.capture_default_containers()
			if _pending_apply.is_valid():
				var apply := _pending_apply
				_pending_apply = Callable()
				apply.call()
				_world_setup_done = false
			_setup_world_systems()
			while SaveManager.is_world_restore_pending():
				await SaveManager.world_restore_completed
			if not _transition_active:
				return
			_transition_loaded = true
			print("[Transition] SNAP to Start, pos=%s" % main_menu_camera.global_position)
			# Blur out slightly.
			_tween_blur(0.3, TRANSITION_SETTLE_TIME * 0.3)
			# Tween toward MainMenuCamera position.
			var target := _get_main_menu_cam_transform()
			print("[Transition] SETTLE to target pos=%s" % target.origin)
			var settle := create_tween()
			settle.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
			settle.tween_property(
				main_menu_camera,
				"global_position",
				target.origin,
				TRANSITION_SETTLE_TIME,
			)
			settle.tween_callback(
				func():
					print(
						"[Transition] SETTLE DONE, pos=%s loaded=%s"
						% [main_menu_camera.global_position, _transition_loaded]
					)
					_tween_blur(0.0, 0.3)
					if _transition_loaded:
						_finish_transition()
					else:
						# Not loaded yet — loop.
						_do_transition_whip(),
			),
	)


## Finish the transition: restore the menu, stop blur, and run world setup
## (day cycle, containers, spawners, etc.) so it's ready before the lobby.
func _finish_transition() -> void:
	_transition_active = false
	if _loading_sound_player:
		_loading_sound_player.queue_free()
		_loading_sound_player = null
	_setup_world_systems()
	print("[Transition] FINISH, final pos=%s" % main_menu_camera.global_position)
	_tween_blur(0.0, 0.2)
	if _transition_overlay:
		# Hide after the blur fade completes.
		get_tree().create_timer(0.3).timeout.connect(
			func():
				if _transition_overlay:
					_transition_overlay.visible = false,
		)
	# If this was a new-stand creation, host the game now that the
	# transition is done. The session-ready signal will then transition
	# to the lobby smoothly without conflicting with the whip tween.
	if _host_after_transition:
		_host_after_transition = false
		NetworkManager.host_game()
		return
	# Show the menu again (without animation — animation tween may not
	# process reliably right after the transition tweens).
	if _world_menu and is_instance_valid(_world_menu):
		_world_menu.show_menu_immediate()
		_world_menu.set_status("")
		_world_menu.set_enabled(true)
	# Update stand sign with the newly loaded stand name.
	if stand_unit:
		stand_unit.set_stand_name(GameState.stand_name)
	if stand_unit2:
		_set_stand2_name()
		# Check MenuBox visibility
		var menu_box := _world_menu.get_node_or_null("MenuBox")
		if menu_box:
			print(
				"[Transition] MenuBox visible=%s modulate=%s"
				% [menu_box.visible, menu_box.modulate]
			)
		else:
			print("[Transition] MenuBox is NULL!")
	else:
		print("[Transition] _world_menu is NULL or invalid!")
	# Ensure camera is exactly at the main menu position.
	if main_menu_camera:
		main_menu_camera.global_transform = _get_main_menu_cam_transform()
		main_menu_camera.current = true


## Returns the stored original transform of the MainMenuCamera, since
## we may have moved it during the transition.
func _get_main_menu_cam_transform() -> Transform3D:
	# Store the original transform on first call.
	if not has_meta("_main_menu_cam_transform"):
		set_meta("_main_menu_cam_transform", main_menu_camera.global_transform)
	return get_meta("_main_menu_cam_transform") as Transform3D


## Tween the motion blur amount.
func _tween_blur(target: float, duration: float) -> void:
	if _transition_blur_tween:
		_transition_blur_tween.kill()
	if _transition_blur_rect == null or _transition_blur_rect.material == null:
		return
	var mat := _transition_blur_rect.material as ShaderMaterial
	var current: float = mat.get_shader_parameter("blur_amount")
	_transition_blur_tween = create_tween()
	_transition_blur_tween \
			.tween_method(
		func(v: float):
			mat.set_shader_parameter("blur_amount", v),
		current,
		target,
		duration,
	) \
			.set_ease(Tween.EASE_OUT)


## Join button: connect to an existing lobby by ID.
func _on_menu_join(lobby_id: int) -> void:
	NetworkManager.join_game(lobby_id)


## Called when a lobby is created or a server connection succeeds while
## in the MAIN_MENU state. Transitions to the LOBBY state.
func _on_menu_session_ready(_arg: Variant = null) -> void:
	if _game_state != MenuState.MAIN_MENU:
		return
	GameLog.log("[Main] Session ready, transitioning to lobby")
	_transition_to_lobby()


## Called when a connection fails while in the MAIN_MENU state.
func _on_menu_session_failed(reason: String) -> void:
	if _world_menu:
		# show_menu_immediate() hides the join panel — capture whether it
		# was open first so a join failure can be re-shown inline.
		var join_was_open: bool = _world_menu.is_join_panel_open()
		_world_menu.show_menu_immediate()
		if join_was_open:
			_world_menu.reopen_join_panel()
			_world_menu.set_join_error("Failed: %s" % reason)
		else:
			_world_menu.set_status("Failed: %s" % reason)
		_world_menu.set_enabled(true)


## Saves button: the world_menu handles showing the saves panel internally.
## Nothing extra needed here — the panel is toggled within world_menu.gd.
func _on_menu_saves() -> void:
	pass


## Transition from MAIN_MENU to LOBBY: tween the MainMenuCamera to the
## LobbyCamera, then activate the lobby UI.
func _transition_to_lobby() -> void:
	if _game_state != MenuState.MAIN_MENU:
		return
	_game_state = MenuState.LOBBY
	_in_lobby = true
	if _world_menu:
		_world_menu.hide_menu()
	# Set up the lobby now (camera, UI wiring, player models).
	# This was deferred from _ready() because we started in MAIN_MENU.
	_setup_lobby()
	# Tween MainMenuCamera to the LobbyCamera's transform, then switch.
	if main_menu_camera and lobby_camera:
		# Temporarily make lobby_camera current so _setup_lobby's wiring
		# works, then switch back to main_menu_camera for the tween.
		lobby_camera.current = false
		main_menu_camera.current = true
		# Show lobby UI now but at 0 alpha so it can fade in during the tween.
		if lobby_ui:
			lobby_ui.visible = true
			lobby_ui.modulate = Color(1, 1, 1, 0)
		var target := lobby_camera.global_transform
		var target_fov: float = lobby_camera.fov
		var tw := create_tween()
		tw.set_parallel(true)
		tw.tween_property(main_menu_camera, "global_transform", target, CAMERA_TWEEN_TIME) \
				.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
		tw.tween_property(main_menu_camera, "fov", target_fov, CAMERA_TWEEN_TIME) \
				.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
		tw.chain().tween_callback(
			func():
				main_menu_camera.global_transform = target
				main_menu_camera.fov = target_fov
				main_menu_camera.current = false
				lobby_camera.current = true,
		)
		# Fade in lobby UI right as the camera arrives.
		if lobby_ui:
			tw.tween_property(lobby_ui, "modulate:a", 1.0, 0.25) \
					.set_ease(Tween.EASE_OUT)
	else:
		if lobby_camera:
			lobby_camera.current = true
		if lobby_ui:
			lobby_ui.visible = true
	# Update stand signs with the loaded stand name.
	if stand_unit:
		stand_unit.set_stand_name(GameState.stand_name)
	if stand_unit2:
		_set_stand2_name()
	# Unfreeze game systems for the lobby phase (still no day cycle).
	_set_systems_paused(false)
	# Set up networking now that we're entering the lobby.
	_setup_networking()
	if not NetworkManager.server_disconnected.is_connected(_on_host_left):
		NetworkManager.server_disconnected.connect(_on_host_left)
	GameLog.log("[Main] Transitioned to LOBBY state")


## Clears per-session world state when returning to the menu: players,
## the placement ghost (parented to the world, not the player), the
## outline overlay, and autonomous delivery systems. The scene is reused
## rather than reloaded, so anything not freed here lingers into the
## next game (duplicate outlines, stale holograms, idle players).
func _cleanup_game_session() -> void:
	# Destroy the placement ghost before freeing the player — the ghost
	# is a child of the world root and would survive the player's free.
	if _local_player and is_instance_valid(_local_player):
		var placement := _local_player.get_node_or_null("PlayerPlacement")
		if placement and placement.has_method("clear_placement_ghost"):
			placement.clear_placement_ghost()
	for child in players_node.get_children():
		child.queue_free()
	_local_player = null
	# Dismiss any open in-game modal popups (AssistantMenu, BugReportPanel, CreditsPanel).
	for modal in get_tree().get_nodes_in_group("esc_modal"):
		if is_instance_valid(modal):
			modal.queue_free()
	if AchievementManager.has_method("reset_session"):
		AchievementManager.reset_session()
	for node in get_tree().get_nodes_in_group("stand"):
		if node is StandUnit:
			(node as StandUnit)._received_authoritative_state = false
	if _outline_sys and is_instance_valid(_outline_sys):
		_outline_sys.queue_free()
	_outline_sys = null
	# Stop autonomous systems that would keep simulating in the menu —
	# with no peer, WorldSync.is_host() returns true.
	if delivery and delivery.has_method("stop"):
		delivery.stop()
	if delivery2 and delivery2.has_method("stop"):
		delivery2.stop()
	# Free leftover NPCs locally on every peer. Clients can't rely on
	# WorldSync despawn RPCs here — the host may have already torn down
	# the session, so their replicated NPC copies would linger into the
	# next game and stack on top of freshly spawned ones.
	for group_name in ["pedestrians", "customers"]:
		for npc in get_tree().get_nodes_in_group(group_name):
			if is_instance_valid(npc):
				npc.queue_free()
	if ped_spawner and is_instance_valid(ped_spawner):
		ped_spawner.reset_session()
	var pm := get_tree().get_first_node_in_group("people_manager")
	if pm and pm.has_method("reset_session"):
		pm.reset_session()
	for cs in [spawner, spawner2]:
		if cs and is_instance_valid(cs) and cs.has_method("reset_session"):
			cs.reset_session()
	# Restore the world to its default equipment so the persistent scene
	# doesn't leak placed containers, supply boxes, trash, or cash pickups
	# into the next new/load game.
	if SaveManager.has_default_container_snapshot():
		SaveManager.respawn_default_containers()
	SaveManager.clear_street_trash()
	_clear_transient_world_objects()
	# Reset per-session flags so a second game isn't poisoned by leftover
	# state — a stale _host_ready_notified would skip notify_clients_start
	# and leave joiners stuck in the lobby; stale stand assignments leak
	# into the next session's ownership checks.
	_host_ready_notified = false
	_late_join_camera_pending = false
	_late_join_world_ready = true
	_pending_transition = { }
	_assigned_stands.clear()
	# The menu must not inherit the session's dusk/dawn darkening (exposure
	# multiplier bottoms out at 0.12x) — _apply_lighting reads these.
	_tod_exposure_mult = 1.0
	_tod_ambient_mult = 1.0
	# _set_stand2_name keeps any existing name, so the old session's sign
	# ("Rival Stand" / previous stand name) would stick otherwise.
	if stand_unit2 != null and is_instance_valid(stand_unit2):
		stand_unit2.stand_display_name = ""
	EventBus.session_ended.emit()


func _clear_transient_world_objects() -> void:
	var root := get_tree().current_scene
	if root == null:
		return
	for node in get_tree().get_nodes_in_group("cash_pickup"):
		if is_instance_valid(node):
			node.queue_free()
	for node in get_tree().get_nodes_in_group("thrown_trash"):
		if is_instance_valid(node):
			node.queue_free()
	# Free anything left in the multiplayer spawn root (clients can have
	# replicated objects that didn't get despawned when the host left).
	var world_objects := root.get_node_or_null("WorldObjects")
	if world_objects != null:
		for child in world_objects.get_children():
			child.queue_free()


## Smoothly transition from the lobby back to the main menu.
## Tweens the lobby camera back to the main menu camera's transform,
## fades out the lobby UI, then switches to the main menu in-place
## (no scene reload = no black flash).
func _on_return_to_menu() -> void:
	if _transition_active:
		return
	_transition_active = true
	_host_after_transition = false
	# Clean up networking and save state now.
	NetworkManager.leave_game()
	LobbyManager.reset()
	SaveManager.clear_current_slot()
	_cleanup_game_session()
	# Stop the day cycle so it doesn't keep adjusting lighting while
	# in the menu/lobby. See _on_esc_back_to_menu for details.
	DayManager.stop_day_cycle()
	# Reset the world-setup guard so the next game re-captures
	# containers and re-spawns from the new save. Without this,
	# _setup_world_systems() is a no-op on the second game and the
	# previous game's containers/supply boxes persist.
	_world_setup_done = false
	# Reset lighting to the preset tier so the menu/lobby isn't
	# dark from the previous game's day-cycle exposure.
	_apply_lighting()
	var sun_node := world.find_child("DirectionalLight", true, false) as DirectionalLight3D
	if sun_node and sun_node.has_method("update_for_time"):
		sun_node.update_for_time(0.0)
	# Fade out lobby UI.
	if lobby_ui:
		var fade_tw := create_tween()
		fade_tw.tween_property(lobby_ui, "modulate:a", 0.0, 0.3) \
				.set_ease(Tween.EASE_OUT)
	# Switch to main menu camera immediately, but set it to the lobby
	# camera's current transform so there's no visual snap. Then tween
	# the main menu camera back to its home position.
	if main_menu_camera and lobby_camera:
		var start_transform := lobby_camera.global_transform
		var start_fov: float = lobby_camera.fov
		var target := _get_main_menu_cam_transform()
		var target_fov: float = main_menu_camera.fov
		if has_meta("_main_menu_cam_fov"):
			target_fov = get_meta("_main_menu_cam_fov") as float
		# Snap main menu camera to lobby camera's current view.
		main_menu_camera.global_transform = start_transform
		main_menu_camera.fov = start_fov
		lobby_camera.current = false
		main_menu_camera.current = true
		# Tween main menu camera to its home position.
		var tw := create_tween()
		tw.set_parallel(true)
		tw.tween_property(main_menu_camera, "global_transform", target, CAMERA_TWEEN_TIME) \
				.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
		tw.tween_property(main_menu_camera, "fov", target_fov, CAMERA_TWEEN_TIME) \
				.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
		tw.chain().tween_callback(
			func():
				main_menu_camera.global_transform = target
				main_menu_camera.fov = target_fov
				_menu_cam_base_pos = target.origin
				if lobby_ui:
					lobby_ui.visible = false
					lobby_ui.modulate = Color(1, 1, 1, 1)
				if _world_menu:
					_world_menu.show_menu()
				_game_state = MenuState.MAIN_MENU
				_in_lobby = false
				_transition_active = false,
		)
	else:
		if lobby_ui:
			lobby_ui.visible = false
		if _world_menu:
			_world_menu.show_menu_immediate(0.4)
		_game_state = MenuState.MAIN_MENU
		_in_lobby = false
		_transition_active = false


## Positions the lobby camera at the given stand index, optionally tweening.
## Reads the transform from the LobbyCamStand1 / LobbyCamStand2 Camera3D
## nodes — position and rotate those in the editor to set the view.
func _position_lobby_camera(stand_index: int, tween: bool) -> void:
	var cam := _get_lobby_cam(stand_index)
	if cam == null:
		return
	var target_transform := cam.global_transform

	if tween:
		# Tween position directly, but rotate the LONG way around Y
		# so the camera pans in the opposite direction from the
		# default shortest-path slerp.
		var start_basis := lobby_camera.global_transform.basis
		var end_basis := target_transform.basis
		var start_euler := start_basis.get_euler()
		var end_euler := end_basis.get_euler()
		var start_yaw: float = start_euler.y
		var end_yaw: float = end_euler.y
		var diff: float = end_yaw - start_yaw
		# Normalize to [-PI, PI] (shortest path)
		while diff > PI:
			diff -= TAU
		while diff < -PI:
			diff += TAU
		# Flip to go the long way around
		if diff > 0.0:
			diff -= TAU
		elif diff < 0.0:
			diff += TAU
		var start_pitch: float = start_euler.x
		var end_pitch: float = end_euler.x
		var tw := create_tween()
		var target_position := target_transform.origin
		var tween_time := CAMERA_TWEEN_TIME
		tw.set_parallel(true)
		tw.tween_property(lobby_camera, "global_position", target_position, tween_time) \
				.set_trans(Tween.TRANS_SINE) \
				.set_ease(Tween.EASE_IN_OUT)
		tw \
				.tween_method(
			func(t: float) -> void:
				var yaw: float = start_yaw + diff * t
				var pitch: float = lerpf(start_pitch, end_pitch, t)
				lobby_camera.global_rotation = Vector3(pitch, yaw, 0.0),
			0.0,
			1.0,
			CAMERA_TWEEN_TIME,
		) \
				.set_trans(Tween.TRANS_SINE) \
				.set_ease(Tween.EASE_IN_OUT)
	else:
		lobby_camera.global_transform = target_transform


## Called when the local player switches stands in the lobby UI.
func _on_stand_switched(stand_index: int) -> void:
	_position_lobby_camera(stand_index, true)


## Called when the host starts the game (LobbyManager.game_starting signal).
## Fades to black from the lobby, snaps the camera to the player's
## first-person position, then fades back in with a "Day X" overlay —
## like the player opening their eyes to start the day.
func _on_game_starting() -> void:
	print("[Main] _on_game_starting called, _in_lobby=%s" % _in_lobby)
	if not _in_lobby:
		return
	_day_intro_active = true
	_in_lobby = false
	_game_state = MenuState.PLAYING
	Analytics.session_begin()

	# Determine which stand this player is on
	var my_id := multiplayer.get_unique_id()
	var stand: StandUnit = _stand_for_peer(my_id)
	if stand == null:
		stand = stand_unit if stand_unit else stand_unit2
	if stand == null:
		_start_game_phase()
		return

	print("[Main] _on_game_starting: creating fade overlay")

	# Create the fade overlay immediately so it's on top of the lobby.
	# Start fully black so the game world is hidden from the very first frame;
	# this prevents the joiner "flash of gameworld" before the Day X overlay.
	_day_intro_fade_rect = ColorRect.new()
	var fade_rect := _day_intro_fade_rect
	fade_rect.color = Color(0, 0, 0, 1)
	fade_rect.set_anchors_preset(Control.PRESET_FULL_RECT)
	fade_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_transition_overlay.add_child(fade_rect)
	_transition_overlay.visible = true

	# Create a radial dim panel behind the "Day X" text (dark in center,
	# fading to transparent at edges — like the menu's dim layer).
	var dim_shader := DIM_SHADER
	_day_intro_dim_panel = ColorRect.new()
	var dim_panel := _day_intro_dim_panel
	dim_panel.color = Color(1, 1, 1, 1)
	dim_panel.set_anchors_preset(Control.PRESET_FULL_RECT)
	dim_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dim_panel.modulate = Color(1, 1, 1, 0)
	var dim_mat := ShaderMaterial.new()
	dim_mat.shader = dim_shader
	dim_panel.material = dim_mat
	_transition_overlay.add_child(dim_panel)

	# Create the "Day X" label with the theme font, drop shadow, bigger size.
	_day_intro_day_label = Label.new()
	var day_label := _day_intro_day_label
	var day_num := DayManager.day_number
	day_label.text = tr("Day %d") % day_num
	day_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	day_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	day_label.set_anchors_preset(Control.PRESET_FULL_RECT)
	day_label.modulate = Color(1, 1, 1, 0)
	# Explicitly load the menu font (AmaticSC-Bold) since the TransitionOverlay
	# CanvasLayer doesn't have the menu theme applied.
	var menu_font := MENU_FONT
	if menu_font:
		day_label.add_theme_font_override("font", menu_font)
	day_label.add_theme_font_size_override("font_size", 120)
	day_label.add_theme_color_override("font_color", Color(1, 0.98, 0.88, 1))
	day_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_transition_overlay.add_child(day_label)

	# Phase 1: Fade to black (0.4s) — lobby is still visible underneath.
	print(
		"[Main] _on_game_starting: starting fade tween, overlay visible=%s"
		% _transition_overlay.visible
	)
	# Stored so ESC can fast-forward it (see _skip_day_intro): the Phase 2
	# callback below starts the game, so this tween must never just be
	# killed or orphaned.
	_day_intro_tween = create_tween()
	_day_intro_in_phase1 = true
	var tw := _day_intro_tween
	# Phase 1: Fade to black immediately, Day X fades in 0.5s later.
	tw.set_parallel(true)
	tw.tween_property(fade_rect, "color:a", 1.0, 0.4) \
			.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	if day_label:
		tw.tween_interval(0.5)
		tw.tween_callback(func(): AudioManager.play_sfx_ui("press_fruits", 1.0, 0.0, 0.0, 0.0, 2.0))
		tw.tween_property(day_label, "modulate:a", 1.0, 1.0) \
				.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	if dim_panel:
		tw.tween_interval(0.5)
		tw.tween_property(dim_panel, "modulate:a", 1.0, 1.0) \
				.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	# Phase 2: Behind the black screen — hide lobby, spawn player, snap camera.
	# Day X label stays visible during the snap.
	tw.chain().tween_callback(
		func():
			_day_intro_in_phase1 = false
			if _day_intro_tween == tw:
				_day_intro_tween = null
			print("[Main] _on_game_starting: fade complete, storing transition")
			# Hide lobby UI and player models.
			if lobby_ui:
				lobby_ui.modulate = Color(1, 1, 1, 0)
				lobby_ui.visible = false
			if lobby_player_models:
				lobby_player_models.visible = false
			# Spawn the player (deferred on host, so camera snap is also deferred).
			Player.defer_camera_claim = true
			_start_game_phase()
			# Store transition params — _on_local_player_ready() will run
			# the camera snap + fade-in once the player actually exists.
			_pending_transition = {
				"fade_rect": fade_rect,
				"day_label": day_label,
				"dim_panel": dim_panel,
			}
			# If the local player is already ready (host path), snap now.
			if _local_player != null and is_instance_valid(_local_player):
				_run_pending_transition(),
	)


## Snap the camera to the player's first-person position, then fade in
## from black with a "Day X" overlay. Called after the player has spawned.
func _snap_to_player_camera(fade_rect: ColorRect, day_label: Label, dim_panel: ColorRect) -> void:
	if _local_player and _local_player.has_node("Head/Camera3D"):
		var player_cam := _local_player.get_node("Head/Camera3D") as Camera3D
		lobby_camera.current = false
		player_cam.make_current()
		Player.defer_camera_claim = false
	if hud:
		hud.visible = true
	# Start the day cycle (sun transitions smoothly).
	# Only the host drives the day cycle; clients receive it via RPC.
	# A loaded save carries pending day state — resume at the saved
	# time-of-day; a new game starts a fresh Day 1 morning.
	if multiplayer.is_server():
		if DayManager.has_pending_resume():
			DayManager.resume_from_save()
		else:
			DayManager.start_morning()
			DayManager.start_day()
	# The intro was skipped with ESC (its overlay nodes are already freed or
	# queued): keep the ESC menu's free cursor and skip the fade timeline.
	if not _day_intro_active:
		if _esc_menu_visible:
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		for node in [fade_rect, day_label, dim_panel]:
			if node != null and is_instance_valid(node) and not node.is_queued_for_deletion():
				node.queue_free()
		if _transition_overlay != null and is_instance_valid(_transition_overlay):
			_transition_overlay.visible = false
		return
	# Sequential timeline:
	# 1. Fade in from black (eyes opening) — 0.5s (Day X already visible)
	# 2. Hold for 1.5 seconds (Day X stays on screen)
	# 3. Fade out Day X label + dim panel — 0.5s
	# 4. Cleanup
	_day_intro_tween = create_tween()
	var tw := _day_intro_tween
	# Step 1: Fade in from black (eyes opening). Day X is already visible.
	tw.tween_property(fade_rect, "color:a", 0.0, 0.5) \
			.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
	# Step 2: Hold for a short moment.
	tw.tween_interval(1.5)
	# Step 3: Fade out label + dim panel (parallel) over 0.5 seconds.
	tw.set_parallel(true)
	if day_label:
		tw.tween_property(day_label, "modulate:a", 0.0, 0.5) \
				.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN)
	if dim_panel:
		tw.tween_property(dim_panel, "modulate:a", 0.0, 0.5) \
				.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN)
	# Step 4: Cleanup.
	tw.chain().tween_callback(
		func():
			if fade_rect != null and is_instance_valid(fade_rect):
				fade_rect.queue_free()
			if day_label != null and is_instance_valid(day_label):
				day_label.queue_free()
			if dim_panel != null and is_instance_valid(dim_panel):
				dim_panel.queue_free()
			if _transition_overlay != null and is_instance_valid(_transition_overlay):
				_transition_overlay.visible = false
			_day_intro_active = false
			_day_intro_tween = null
			_day_intro_fade_rect = null
			_day_intro_day_label = null
			_day_intro_dim_panel = null,
	)


## Called on the host when a late joiner hits ready. Spawns the player and
## tells the client to transition from lobby to the game.
func _on_late_join_starting(peer_id: int) -> void:
	if not multiplayer.is_server():
		return
	print("[Main] Late join starting for peer %d" % peer_id)
	_spawn_player_for_peer(peer_id)
	# Send manual spawn RPCs for ALL existing players to the late joiner
	# so they can see the host and any other players already in the game.
	# The MultiplayerSpawner may not replicate spawns that happened before
	# the client connected.
	for existing in players_node.get_children():
		var ep := existing as Player
		if ep == null or not is_instance_valid(ep):
			continue
		_spawn_player_on_client.rpc_id(
			peer_id,
			PLAYER_SCENE_PATH,
			ep.name,
			ep.global_position,
			ep.global_rotation,
		)
	# Defer the world state push so the client doesn't process everything
	# in a single frame (which causes the 1fps freeze).
	call_deferred("_push_world_state_to_client", peer_id)
	_start_late_join.rpc_id(peer_id, peer_id)


## Manually spawn a player on a late-joining client. This is a fallback
## for when the MultiplayerSpawner fails to replicate the spawn (which
## happens on repeated join/leave cycles). The client creates the player
## node directly and claims authority if it's their own.
@rpc("authority", "reliable")
func _spawn_player_on_client(
	scene_path: String,
	player_name: String,
	spawn_pos: Vector3,
	spawn_rot: Vector3,
) -> void:
	GameLog.log(
		"[Main] _spawn_player_on_client received: %s pos=%s" % [player_name, str(spawn_pos)]
	)
	var p: Player = null
	# If the spawner already created it, use the existing node but still
	# apply the correct position (the spawner may have placed it at 0,0,0).
	if players_node.has_node(player_name):
		p = players_node.get_node(player_name) as Player
		GameLog.log("[Main] Player %s already exists, updating pos" % player_name)
	else:
		var scene := load(scene_path) as PackedScene
		if scene == null:
			GameLog.log("[Main] Failed to load player scene: %s" % scene_path)
			return
		p = scene.instantiate() as Player
		p.name = player_name
		players_node.add_child(p)
		GameLog.log(
			"[Main] Manually spawned player %s, authority=%d my_id=%d"
			% [p.name, p.get_multiplayer_authority(), multiplayer.get_unique_id()]
		)
	# Always apply the host-provided position.
	p.global_position = spawn_pos
	p.global_rotation = spawn_rot
	p.reset_physics_interpolation()
	# If this is our own player, claim authority and configure as local.
	var name_peer: int = int(player_name) if player_name.is_valid_int() else 0
	var is_local := name_peer == multiplayer.get_unique_id()
	if is_local and not p.is_multiplayer_authority():
		p.set_multiplayer_authority(name_peer)
		var sync := p.get_node_or_null("PositionSync") as MultiplayerSynchronizer
		if sync:
			sync.set_multiplayer_authority(name_peer)
		p.configure_local_player()
		p.visuals.visible = false
	# Set assigned stand from roster.
	if is_local:
		var stand := _stand_for_peer(multiplayer.get_unique_id())
		if stand:
			p.assigned_stand = stand
			p.assigned_stand_name = stand.name
			_assigned_stands[multiplayer.get_unique_id()] = stand
		_on_local_player_ready(p)
	else:
		# Remote player — just cache it for WorldSync lookups.
		WorldSync._node_cache[p.name] = p


@rpc("authority", "reliable")
func _assign_local_player_stand(peer_id: int, stand_name: String) -> void:
	if peer_id != multiplayer.get_unique_id():
		return
	var p: Player = null
	var stand: StandUnit = null
	# Wait until BOTH our player node and the target stand exist. On a
	# fresh join this RPC can arrive while the world is still loading —
	# giving up at ~2s left the joiner permanently stand-less, which is
	# why owned-surface placement and the placement ghost broke until
	# the assignment somehow arrived later.
	for attempt in range(3600):
		p = players_node.get_node_or_null(str(peer_id)) as Player if players_node != null else null
		if p != null:
			for candidate in [stand_unit, stand_unit2]:
				if candidate != null and candidate.name == stand_name:
					stand = candidate
					break
			if stand != null:
				break
		await get_tree().process_frame
	if p == null or stand == null:
		return
	p.assigned_stand = stand
	p.assigned_stand_name = stand.name
	_assigned_stands[peer_id] = stand
	if p == _local_player and hud and hud.has_method("set_stand"):
		hud.set_stand(stand)


## Tells a specific peer to transition from the late-join lobby into the game.
@rpc("authority", "call_local", "reliable")
func _start_late_join(peer_id: int) -> void:
	if peer_id != multiplayer.get_unique_id():
		return
	print("[Main] Starting late join transition for peer %d" % peer_id)
	_late_join_camera_pending = true
	# The world snapshot RPC arrives right after this on the reliable
	# channel — mark the world as not-ready so the Day X screen holds
	# until _apply_world_snapshot finishes on this client.
	_late_join_world_ready = false
	_do_late_join_transition()
	if _local_player != null and is_instance_valid(_local_player):
		_complete_pending_local_transition()


## Transitions the local player from the late-join lobby into the running game.
func _do_late_join_transition() -> void:
	_in_lobby = false
	_game_state = MenuState.PLAYING
	Analytics.session_begin()
	# Hide the lobby UI and player models, show the HUD.
	if lobby_ui:
		lobby_ui.visible = false
	if lobby_player_models:
		lobby_player_models.visible = false
	if hud:
		hud.visible = true
	# Prevent the player's camera from claiming "current" immediately so
	# the lobby camera can tween into first-person smoothly.
	Player.defer_camera_claim = true
	# The local player will be spawned by the spawner; _on_local_player_ready
	# will finish the camera tween when it's ready.


## Shows a popup and returns to the main menu if a late join is denied.
func _on_late_join_denied(reason: String) -> void:
	var dialog := AcceptDialog.new()
	dialog.name = "LateJoinDeniedDialog"
	dialog.title = "Can't Join"
	dialog.dialog_text = reason
	dialog.ok_button_text = "Back to Menu"
	dialog.confirmed.connect(_go_to_main_menu)
	dialog.canceled.connect(_go_to_main_menu)
	add_child(dialog)
	dialog.popup_centered()


## Sets up world systems (stand signs, spawners, delivery, day cycle,
## containers, etc.) during the main menu stand transition so they're
## ready before the player enters the lobby. Called from _finish_transition().
func _setup_world_systems() -> void:
	if _world_setup_done:
		return
	_world_setup_done = true
	_apply_game_mode_layout()
	# Update stand signs with the loaded stand name.
	if stand_unit:
		stand_unit.set_stand_name(GameState.stand_name)
	if stand_unit2:
		_set_stand2_name()
	# Queue markers / spawner wiring.
	if stand_unit:
		spawner.set_queue_spots(stand_unit.get_queue_spots(), stand_unit.get_queue_step())
		spawner.set_stand(stand_unit)
	if stand_unit2 and _is_versus_mode():
		spawner2.set_queue_spots(stand_unit2.get_queue_spots(), stand_unit2.get_queue_step())
		spawner2.set_stand(stand_unit2)
	ped_spawner.register_stand(spawner, stand_unit)
	if stand_unit2 and _is_versus_mode():
		ped_spawner.register_stand(spawner2, stand_unit2)
	# Wire delivery grid.
	if stand_unit:
		delivery.set_stand_name(stand_unit.name)
		var dgrid := stand_unit.get_delivery_grid()
		if dgrid == null:
			delivery.set_delivery_zone(stand_unit.get_delivery_marker_position())
		else:
			delivery.set_grid(dgrid)
	if stand_unit2 and _is_versus_mode():
		delivery2.set_truck_name("DeliveryTruck2")
		delivery2.set_stand_name(stand_unit2.name)
		var dgrid2 := stand_unit2.get_delivery_grid()
		if dgrid2 == null:
			delivery2.set_delivery_zone(stand_unit2.get_delivery_marker_position())
		else:
			delivery2.set_grid(dgrid2)
	# Cash pickup position.
	var cash_template: Node3D = world.find_child("CashPickup", true, false) as Node3D
	if cash_template:
		_cash_drop_pos = cash_template.global_position
		cash_template.visible = false
		var phys: Area3D = cash_template.get_node_or_null("Physics") as Area3D
		if phys:
			phys.collision_layer = 0
	# Event wiring.
	if not EventBus.cash_dropped.is_connected(_on_cash_dropped):
		EventBus.cash_dropped.connect(_on_cash_dropped)
	if not EventBus.day_timer_updated.is_connected(_on_day_timer_updated):
		EventBus.day_timer_updated.connect(_on_day_timer_updated)
	if not EventBus.debug_set_rain.is_connected(_on_debug_set_rain):
		EventBus.debug_set_rain.connect(_on_debug_set_rain)
	# Containers + evening summary (no day cycle yet — that starts
	# when the camera tween runs from lobby to first-person).
	SaveManager.capture_default_containers()
	if not SaveManager.has_restored_world():
		SaveManager.respawn_placed_containers()
	# Only create the DaySummary once. _setup_world_systems can run
	# again after returning to menu (we reset _world_setup_done), so
	# guard against duplicate DaySummary nodes.
	if not has_node("DaySummary"):
		add_child(DAY_SUMMARY_SCENE.instantiate())


## Starts the multiplayer game phase: spawns players and sets up network
## sync. World systems are already set up from the stand transition.
func _start_game_phase() -> void:
	# If world systems weren't set up during the stand transition
	# (e.g. late join, direct testing), do it now.
	_setup_world_systems()
	# Sync stand name to all clients so they see the host's save name.
	if multiplayer.is_server():
		_sync_stand_name.rpc(GameState.stand_name)
	# Spawn players and set up network sync.
	_spawn_all_players()
	WorldSync.setup(world_objects, world_spawner)
	# Push initial stand state to clients (money, prices, etc.)
	if WorldSync.is_host():
		call_deferred("_push_initial_stand_state")
		call_deferred("_push_world_state_to_clients")


## --- Networking / per-peer player spawning ---
## By the time this scene loads, hosting/joining already happened back in
## the MainMenu/Lobby scenes (see main_menu.gd, lobby.gd, lobby_manager.gd)
## Sets up the multiplayer spawner so it's ready to receive spawn
## requests. Called during _ready() so the spawner is available
## before any client requests arrive. Actual player spawning happens
## in _start_game_phase() or on-demand when clients request it.
func _setup_networking() -> void:
	# Spawner config is set in the scene file (spawn_path + spawnable_scenes).
	# Set a spawn_function so spawn() works for custom-named player nodes.
	player_spawner.spawn_function = _spawn_player
	if not player_spawner.spawned.is_connected(_on_spawner_spawned):
		player_spawner.spawned.connect(_on_spawner_spawned)
	if not NetworkManager.peer_connected.is_connected(_on_peer_connected):
		NetworkManager.peer_connected.connect(_on_peer_connected)
	if not NetworkManager.peer_disconnected.is_connected(_on_peer_disconnected):
		NetworkManager.peer_disconnected.connect(_on_peer_disconnected)
	GameLog.log(
		"[Main] _setup_networking done, spawner=%s spawn_path=%s"
		% [player_spawner.name, player_spawner.spawn_path]
	)


## Spawns players for all connected peers. Called from _start_game_phase()
## when the host starts the game.
func _spawn_all_players() -> void:
	if multiplayer.is_server():
		# Defer spawning so the spawner is fully ready before we add nodes
		# to its spawn_path. Without this, the spawner may not detect
		# manually-added nodes and fail to replicate them to clients.
		call_deferred("_host_spawn_players")
	else:
		# We're a client; our connection to the host was already
		# established during the lobby phase, so we can request our
		# spawn immediately instead of waiting for it again.
		print("[Main] Client requesting spawn from host")
		_request_spawn.rpc_id(1)


## Spawn function for MultiplayerSpawner. Called by the spawner when
## spawn() is invoked. The data parameter is the peer ID (int).
func _spawn_player(data: Variant) -> Node:
	var peer_id: int = int(data)
	GameLog.log("[Main] _spawn_player called with data=%s peer_id=%d" % [str(data), peer_id])
	var scene := load(PLAYER_SCENE_PATH) as PackedScene
	var p: Player = scene.instantiate()
	p.name = str(peer_id)
	return p


func _host_spawn_players() -> void:
	if LobbyManager.roster.is_empty():
		# No lobby was actually used to get here (e.g. testing
		# main.tscn directly in the editor) — fall back to plain
		# solo behavior: just spawn ourselves on the primary stand.
		_spawn_player_for_peer(1)
	else:
		for peer_id in LobbyManager.roster.keys():
			# Skip players who haven't selected a stand — they don't spawn.
			var stand_idx: int = LobbyManager.roster[peer_id].get("stand_index", -1)
			if stand_idx < 0:
				GameLog.log("[Main] Skipping player %d (no stand selected)" % peer_id)
				continue
			_spawn_player_for_peer(peer_id)


func _push_initial_stand_state() -> void:
	# Push both stands' initial state to clients so they see correct
	# money, prices, etc. from the start (not just 0).
	if stand_unit:
		stand_unit.push_state()
	if stand_unit2 and _is_versus_mode():
		stand_unit2.push_state()


## Send all placed containers and supply boxes to clients so they see
## the same world as the host immediately on join (not just empty space
## until the host moves something).
func _push_world_state_to_clients() -> void:
	WorldSync.sync_world_state_to_clients()
	if players_node != null and is_instance_valid(players_node):
		for child in players_node.get_children():
			var player := child as Player
			if (
				player != null
				and player.get_multiplayer_authority() != multiplayer.get_unique_id()
			):
				SaveManager.restore_player_inventory(player)


## Same as above but only to a specific peer (for late joiners).
func _push_world_state_to_client(peer_id: int) -> void:
	WorldSync.sync_world_state_to_peer(peer_id)
	var player := players_node.get_node_or_null(str(peer_id)) as Player
	if player != null:
		SaveManager.restore_player_inventory(player)
	# Static StandUnit nodes use their own RPC payload instead of the world snapshot.
	if stand_unit:
		stand_unit.push_state()
	if stand_unit2 and _is_versus_mode():
		stand_unit2.push_state()
	# Sync the current day/phase to the late joiner
	if multiplayer.is_server():
		DayManager.sync_day_state_to_peer(peer_id)
	# Trucks are static scene nodes — not part of the world snapshot — so
	# their transform/visibility must be pushed separately.
	if delivery and delivery.has_method("sync_state_to_peer"):
		delivery.sync_state_to_peer(peer_id)
	if delivery2 and delivery2.has_method("sync_state_to_peer"):
		delivery2.sync_state_to_peer(peer_id)


## Client → host: "my world finished loading — send me the current
## authoritative state." The join-time push fires ~1 frame after the
## joiner readies up, which can land before the client's nodes are
## ready to receive it; this pull guarantees stand money, day time,
## and truck state are applied on an already-loaded world.
@rpc("any_peer", "reliable")
func _request_world_state() -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0 or sender == multiplayer.get_unique_id():
		return
	if stand_unit:
		stand_unit.push_state(sender)
	if stand_unit2 and _is_versus_mode():
		stand_unit2.push_state(sender)
	DayManager.sync_day_state_to_peer(sender)
	if delivery and delivery.has_method("sync_state_to_peer"):
		delivery.sync_state_to_peer(sender)
	if delivery2 and _is_versus_mode() and delivery2.has_method("sync_state_to_peer"):
		delivery2.sync_state_to_peer(sender)


func _on_spawner_spawned(node: Node) -> void:
	var p := node as Player
	if p == null:
		GameLog.log("[Main] Spawner spawned non-player node: %s" % node.name)
		return
	GameLog.log(
		"[Main] Spawner spawned player: %s, is_auth=%s, my_id=%d"
		% [p.name, p.is_multiplayer_authority(), multiplayer.get_unique_id()]
	)
	# Cache the player node in WorldSync so transform RPCs can find it
	# quickly without doing a full scene tree search every frame.
	WorldSync._node_cache[p.name] = p
	# Determine if this is the local player (the one we have authority over).
	var name_peer: int = int(p.name) if p.name.is_valid_int() else 0
	var is_local := name_peer == multiplayer.get_unique_id()
	# Only set up local-player stuff for OUR own player. Remote players
	# are just visual representations — skip the rest.
	if not is_local:
		return
	# Claim authority if not already set (Player._enter_tree may have
	# already done this when the name matched the peer ID).
	if not p.is_multiplayer_authority():
		p.set_multiplayer_authority(name_peer)
		var sync := p.get_node_or_null("PositionSync") as MultiplayerSynchronizer
		if sync:
			sync.set_multiplayer_authority(name_peer)
		p.configure_local_player()
		p.visuals.visible = false
	# Set spawn position from the assigned stand's start marker.
	# The spawner creates the node at (0,0,0) and the host sets the
	# correct position AFTER spawn — but since we're the authority,
	# the host's position won't sync to us. We must set it ourselves.
	var my_stand := _stand_for_peer(name_peer)
	if my_stand:
		p.assigned_stand = my_stand
		p.assigned_stand_name = my_stand.name
		var marker := _get_stand_start_marker(my_stand)
		if marker:
			p.global_position = marker.global_position
			p.global_rotation = Vector3(0, marker.global_rotation.y, 0)
		else:
			p.global_position = my_stand.global_position + Vector3(0, 0, 2)
	_assigned_stands[name_peer] = my_stand
	_on_local_player_ready(p)


## Handles a peer connecting AFTER we've already loaded into the
## gameworld. If the game hasn't started yet, the normal lobby flow will
## spawn them when the host starts. If it has started, they're a late
## joiner: their stand is auto-assigned and they spawn once they hit ready.
func _on_peer_connected(peer_id: int) -> void:
	# During the active lobby, late joiners are spawned from the ready-up flow.
	if multiplayer.is_server() and not _in_lobby and LobbyManager.game_started:
		# Don't spawn here; _on_late_join_starting handles it after they ready up.
		return
	# Normal post-lobby connection (e.g. a peer that reconnected while still
	# transitioning) — spawn immediately and push world state.
	if multiplayer.is_server() and not _in_lobby:
		_spawn_player_for_peer(peer_id)
		# Send the full world state to the newly joined client so they
		# see all containers/supply boxes that were placed before they joined.
		call_deferred("_push_world_state_to_client", peer_id)
		# Sync the host's stand name to the new client.
		_sync_stand_name.rpc_id(peer_id, GameState.stand_name)


## Called when a client disconnects. The host removes their player
## from the world so they don't linger as a frozen body.
func _on_peer_disconnected(peer_id: int) -> void:
	if not multiplayer.is_server():
		return
	GameLog.log("[Main] Peer %d disconnected, removing player" % peer_id)
	var player_name := str(peer_id)
	if players_node.has_node(player_name):
		var p := players_node.get_node(player_name) as Player
		if p != null:
			SaveManager.capture_player_inventory(p)
			SaveManager.save_game()
		p.queue_free()
	# Clean up any cached references
	WorldSync.erase_node_cache(player_name)
	_assigned_stands.erase(peer_id)


@rpc("any_peer", "call_local", "reliable")
func _request_spawn() -> void:
	var sender_id := multiplayer.get_remote_sender_id()
	print("[Main] Host received spawn request from peer %d" % sender_id)
	if sender_id != 0 and multiplayer.is_server():
		if _in_lobby:
			# Still in lobby — defer spawn until game starts.
			# _spawn_all_players() will handle it when the host
			# starts the game.
			print("[Main] Still in lobby, deferring spawn for peer %d" % sender_id)
		else:
			_spawn_player_for_peer(sender_id)


## Host -> client: sync the host's stand name so all players see the
## same name on the stand sign.
@rpc("authority", "call_local", "reliable")
func _sync_stand_name(name: String) -> void:
	GameState.stand_name = name
	if stand_unit:
		stand_unit.set_stand_name(name)
	if stand_unit2:
		# In versus mode, stand 2 is the rival stand. In cooperative,
		# both stands share the same name.
		if LobbyManager.game_mode == GameState.GameMode.VERSUS:
			stand_unit2.set_stand_name("Rival Stand")
		else:
			stand_unit2.set_stand_name(name)


func _spawn_player_for_peer(peer_id: int) -> void:
	if players_node.has_node(str(peer_id)):
		GameLog.log("[Main] Spawn skipped — player %d already exists" % peer_id)
		return
	var stand := _stand_for_peer(peer_id)
	# Use the spawner's spawn() with the peer_id as data. The spawn_function
	# (_spawn_player) creates the node with the correct name.
	GameLog.log("[Main] Spawning player for peer %d via spawner.spawn()" % peer_id)
	var p: Player = player_spawner.spawn(peer_id) as Player
	if p == null:
		GameLog.log("[Main] Failed to spawn player for peer %d — spawn() returned null" % peer_id)
		return
	GameLog.log("[Main] Spawned player %s, now in tree=%s" % [p.name, p.is_inside_tree()])
	_assigned_stands[peer_id] = stand
	if stand:
		p.assigned_stand = stand
		p.assigned_stand_name = stand.name
		# Spawn the player at the stand's start marker position + rotation.
		var spawn_marker := _get_stand_start_marker(stand)
		if spawn_marker != null:
			p.global_position = spawn_marker.global_position
			p.global_rotation = Vector3(0, spawn_marker.global_rotation.y, 0)
		else:
			p.global_position = stand.global_position + Vector3(0, 0, 2)
		p.reset_physics_interpolation()
		if peer_id != multiplayer.get_unique_id():
			_assign_local_player_stand.rpc_id(peer_id, peer_id, stand.name)
	GameLog.log(
		"[Main] Spawned player %d (stand=%s, is_me=%s)"
		% [peer_id, stand.name if stand else "null", peer_id == multiplayer.get_unique_id()]
	)
	SaveManager.register_player_inventory(p)
	if peer_id == multiplayer.get_unique_id():
		SaveManager.restore_player_inventory(p)
		_on_local_player_ready(p)


## Returns the start marker for the given stand, or null if not found.
func _get_stand_start_marker(stand: StandUnit) -> Marker3D:
	if stand == stand_unit and stand1_start_position:
		return stand1_start_position
	if stand == stand_unit2 and stand2_start_position:
		return stand2_start_position
	return null


## Returns the world position of the lobby player visual for the given
## peer, or Vector3.ZERO if not found.
func _get_lobby_visual_position(peer_id: int) -> Vector3:
	if lobby_player_models == null:
		return Vector3.ZERO
	var stand_idx: int = LobbyManager.roster.get(peer_id, { }).get("stand_index", -1)
	if stand_idx < 0:
		return Vector3.ZERO
	var model_idx := stand_idx
	if model_idx >= lobby_player_models.get_child_count():
		return Vector3.ZERO
	var model := lobby_player_models.get_child(model_idx) as Node3D
	if model:
		return model.global_position
	return Vector3.ZERO


## Returns the Y rotation of the lobby player visual for the given peer.
func _get_lobby_visual_yaw(peer_id: int) -> float:
	if lobby_player_models == null:
		return 0.0
	var stand_idx: int = LobbyManager.roster.get(peer_id, { }).get("stand_index", -1)
	if stand_idx < 0:
		return 0.0
	var model_idx := stand_idx
	if model_idx >= lobby_player_models.get_child_count():
		return 0.0
	var model := lobby_player_models.get_child(model_idx) as Node3D
	if model:
		return model.global_rotation.y
	return 0.0


## Returns the stand this peer picked in the lobby (LobbyManager.roster),
## or falls back to "next unassigned stand in a fixed order" if no lobby
## data exists for them (solo/direct-testing fallback, or a peer who
## somehow reached the gameworld without picking a stand).
func _stand_for_peer(peer_id: int) -> StandUnit:
	var entry: Dictionary = LobbyManager.roster.get(peer_id, { })
	var stand_index: int = entry.get("stand_index", -1)
	var stands: Array[StandUnit] = [stand_unit, stand_unit2]
	if stand_index >= 0 and stand_index < stands.size() and stands[stand_index] != null:
		return stands[stand_index]
	for s in stands:
		if s == null:
			continue
		if not _assigned_stands.values().has(s):
			return s
	return null


func _on_local_player_ready(p: Player) -> void:
	if _local_player != null and is_instance_valid(_local_player):
		# Already set up — don't create a second outline system.
		GameLog.log("[Main] _on_local_player_ready already called, finishing pending state")
		_complete_pending_local_transition()
		return
	_local_player = p
	# Report the supporter-DLC entitlement to the host. The host needs
	# every peer's flag to decide which stands get the duck at noon.
	WorldSync.report_duck_dlc(GameState.has_duck_dlc)
	# Self-heal stand assignment: the host's one-shot
	# _assign_local_player_stand RPC can be dropped while this peer is
	# still loading the world. Now that the player is actually ready,
	# ask the host again if the assignment never arrived.
	if (
		multiplayer.has_multiplayer_peer() and not multiplayer.is_server()
		and p.assigned_stand == null and p.assigned_stand_name == ""
	):
		_request_stand_assignment.rpc_id(1)
	# Ensure the player's camera is current. There's a race condition
	# during game start: configure_local_player() may have been called
	# while defer_camera_claim was true (camera not made current), and
	# _snap_to_player_camera() may have run before _local_player was set
	# (so it couldn't switch the camera either). This ensures the camera
	# is always claimed when the local player becomes ready.
	var player_cam := p.get_node_or_null("Head/Camera3D") as Camera3D
	if player_cam and not player_cam.is_current():
		lobby_camera.current = false
		player_cam.make_current()
		GameLog.log("[Main] _on_local_player_ready: camera claimed for %s" % p.name)
	# Ensure mouse is captured for gameplay — unless the ESC menu was opened
	# during the Day X intro, which needs its cursor.
	Input.mouse_mode = (
		Input.MOUSE_MODE_VISIBLE if _esc_menu_visible else Input.MOUSE_MODE_CAPTURED
	)
	# Hide lobby UI and player models — this is the single point where
	# the player takes control, so lobby must be hidden here to avoid
	# it being visible while the player is already moving.
	if lobby_ui:
		lobby_ui.modulate = Color(1, 1, 1, 0)
		lobby_ui.visible = false
	if lobby_player_models:
		lobby_player_models.visible = false
	# Spawn the screen-space outline overlay and hand it the local
	# player's camera so it can mirror the transform every frame.
	# Tracked in _outline_sys so session cleanup can free it — a leftover
	# overlay would stack with the next game's and draw a second outline.
	var outline_sys: Node = OUTLINE_SCENE.instantiate()
	add_child(outline_sys)
	outline_sys.setup(p.get_node("Head/Camera3D") as Camera3D)
	_outline_sys = outline_sys
	if hud:
		# Re-show the HUD panels — the computer/phone/board UIs hide them
		# via set_hud_visible(false), which persists on the shared HUD
		# node and would otherwise leave the next session with no UI.
		hud.visible = true
		if hud.has_method("set_hud_visible"):
			hud.set_hud_visible(true)
		if hud.has_method("set_stand") and p.assigned_stand:
			hud.set_stand(p.assigned_stand)
	if _fps_label:
		_fps_label.visible = _fps_shown
	# Run the pending fade-to-black + Day X transition if one was stored
	# by _on_game_starting() or _do_late_join_transition().
	_complete_pending_local_transition()
	# Host-first readiness: after the host's local player is ready and
	# world state has been pushed (both deferred), notify clients that
	# they can safely start their game transition. This prevents joiners
	# from loading into an incomplete world with a broken camera.
	if multiplayer.is_server() and not _host_ready_notified and not _late_join_camera_pending:
		_host_ready_notified = true
		call_deferred("_notify_clients_ready")


## Complete whichever game-start transition is pending for the local player.
func _complete_pending_local_transition() -> void:
	if not _pending_transition.is_empty():
		_run_pending_transition()
	elif _late_join_camera_pending:
		_late_join_camera_pending = false
		_start_late_join_day_transition()


func _run_pending_transition() -> void:
	if _pending_transition.is_empty():
		return
	var fade_rect: ColorRect = _pending_transition.get("fade_rect")
	var day_label: Label = _pending_transition.get("day_label")
	var dim_panel: ColorRect = _pending_transition.get("dim_panel")
	_pending_transition = { }
	call_deferred("_snap_to_player_camera", fade_rect, day_label, dim_panel)


## Create a full Day X fade transition for late joiners who don't have
## a stored transition from _on_game_starting().
func _start_late_join_day_transition() -> void:
	var fade_rect := ColorRect.new()
	fade_rect.color = Color(0, 0, 0, 1)
	fade_rect.set_anchors_preset(Control.PRESET_FULL_RECT)
	fade_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_transition_overlay.add_child(fade_rect)
	_transition_overlay.visible = true
	# Create dim panel
	var dim_shader := DIM_SHADER
	var dim_panel := ColorRect.new()
	dim_panel.color = Color(1, 1, 1, 1)
	dim_panel.set_anchors_preset(Control.PRESET_FULL_RECT)
	dim_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dim_panel.modulate = Color(1, 1, 1, 0)
	if dim_shader:
		var dim_mat := ShaderMaterial.new()
		dim_mat.shader = dim_shader
		dim_panel.material = dim_mat
	_transition_overlay.add_child(dim_panel)
	# Create Day X label
	var day_label := Label.new()
	day_label.text = tr("Day %d") % DayManager.day_number
	day_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	day_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	day_label.set_anchors_preset(Control.PRESET_FULL_RECT)
	day_label.modulate = Color(1, 1, 1, 0)
	var menu_font := MENU_FONT
	if menu_font:
		day_label.add_theme_font_override("font", menu_font)
	day_label.add_theme_font_size_override("font_size", 120)
	day_label.add_theme_color_override("font_color", Color(1, 0.98, 0.88, 1))
	day_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_transition_overlay.add_child(day_label)
	# Fade in Day X label and dim panel
	var tw := create_tween()
	tw.set_parallel(true)
	AudioManager.play_sfx_ui("press_fruits", 1.0, 0.0, 0.0, 0.0, 2.0)
	tw.tween_property(day_label, "modulate:a", 1.0, 1.0) \
			.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	tw.tween_property(dim_panel, "modulate:a", 1.0, 1.0) \
			.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	# Hold the black screen until the world snapshot has been applied —
	# the chunked instantiate yields frames, so this keeps animating while
	# the world loads. Safety timeout so a missing snapshot can't softlock.
	var wait_start := Time.get_ticks_msec()
	while not _late_join_world_ready and Time.get_ticks_msec() - wait_start < 15000:
		await get_tree().process_frame
	# Day number syncs inside the same push — refresh the label now that
	# the world state (and _sync_day_phase) has been applied.
	day_label.text = tr("Day %d") % DayManager.day_number
	call_deferred("_snap_to_player_camera", fade_rect, day_label, dim_panel)


func _on_world_snapshot_applied() -> void:
	_late_join_world_ready = true
	# Pull fresh stand/day/truck state now that the snapshot has been
	# applied — the host's join-time push can arrive before this client's
	# nodes are ready, leaving scene defaults (e.g. $150 stand money,
	# morning sun) in place.
	if multiplayer.has_multiplayer_peer() and not multiplayer.is_server():
		_request_world_state.rpc_id(1)
	# The client-side VoxelGI bakes at world load — before the snapshot
	# replicates the world's meshes — so its probes capture an empty scene
	# and the volume around the stand renders near-black. Rebake now that
	# the world actually exists, deferred so the new nodes render first.
	var vg: WeakRef = weakref(_voxel_gi)
	get_tree().create_timer(0.5).timeout.connect(
		func():
			var g: VoxelGI = vg.get_ref() as VoxelGI
			if g and g.visible:
				g.bake()
	)


## Client→host: a ready local player without a stand asks the host to
## re-send its assignment (the original one-shot RPC can race scene load).
@rpc("any_peer", "reliable")
func _request_stand_assignment() -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	var stand := _stand_for_peer(sender)
	if stand:
		_assign_local_player_stand.rpc_id(sender, sender, stand.name)


## Host-first readiness: called after the host's local player is ready
## and world state has been pushed. Tells all clients to start their
## game transition so they don't load into an incomplete world.
func _notify_clients_ready() -> void:
	if not multiplayer.is_server():
		return
	# Give deferred world-state pushes time to arrive before clients start.
	await get_tree().process_frame
	LobbyManager.notify_clients_start()


## Called when the server (host) disconnects. Fades to black with a
## centered message, then returns the client to the main menu.
func _on_host_left() -> void:
	# Only show this for clients (not the host themselves)
	if multiplayer.is_server():
		return
	# Avoid stacking multiple overlays
	if has_node("HostLeftOverlay"):
		return
	Analytics.end_session("host_disconnected")
	# Suppress any connection-failed popup that might fire during the
	# transition back to the main menu.
	if NetworkManager.connection_failed.is_connected(_on_menu_session_failed):
		NetworkManager.connection_failed.disconnect(_on_menu_session_failed)
	# Snap out of any priceboard/custom camera so the fade happens from a
	# normal view instead of a stuck price-board angle.
	if main_menu_camera != null and is_instance_valid(main_menu_camera):
		main_menu_camera.current = true
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	var overlay := CanvasLayer.new()
	overlay.name = "HostLeftOverlay"
	overlay.layer = 200
	var black := ColorRect.new()
	black.name = "Black"
	black.color = Color(0, 0, 0, 0)
	black.set_anchors_preset(Control.PRESET_FULL_RECT)
	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	var label := Label.new()
	label.text = "Host has left the game"
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.add_theme_font_override("font", MENU_FONT)
	label.add_theme_font_size_override("font_size", 64)
	label.add_theme_color_override("font_color", Color.WHITE)
	center.add_child(label)
	overlay.add_child(black)
	overlay.add_child(center)
	add_child(overlay)
	var tween := create_tween()
	tween.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	tween.tween_property(black, "color:a", 1.0, 0.4)
	tween.tween_interval(1.5)
	tween.tween_callback(_go_to_main_menu)


func _ensure_esc_menu() -> void:
	if _esc_menu != null and is_instance_valid(_esc_menu):
		return
	var esc_menu_script := load("res://scripts/ui/esc_menu.gd") as GDScript
	_esc_menu = CanvasLayer.new()
	_esc_menu.set_script(esc_menu_script)
	add_child(_esc_menu)
	_esc_menu.back_to_game.connect(_on_esc_back_to_game)
	_esc_menu.back_to_menu.connect(_on_esc_back_to_menu)
	_esc_menu.quit_game.connect(_on_esc_quit_game)
	_esc_menu.fullscreen_toggled.connect(_on_fullscreen_toggled)
	_esc_menu.vsync_toggled.connect(_on_vsync_toggled)
	_esc_menu.fps_toggled.connect(_on_fps_toggled)


func _go_to_main_menu() -> void:
	Analytics.end_session("exit_to_menu")
	NetworkManager.leave_game()
	LobbyManager.game_started = false
	LobbyManager.reset()
	DayManager.stop_day_cycle()
	EventBus.reset_ui_flags()
	SaveManager.clear_current_slot()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	get_tree().change_scene_to_file("res://scenes/main.tscn")


func _on_cash_dropped(drop_pos: Vector3, payment: float, change_due: float) -> void:
	if not WorldSync.is_host():
		return
	# Use the passed drop_pos (e.g. NPC CashPoint) if valid, otherwise fallback to register.
	var base_pos := drop_pos if drop_pos.length_squared() > 0.001 else _cash_drop_pos
	# Slight random offset so bills don't stack exactly
	var pos := base_pos + Vector3(randf_range(-0.1, 0.1), 0, randf_range(-0.1, 0.1))
	WorldSync.spawn_networked(
		"res://scenes/objects/cash_pickup.tscn",
		self,
		pos,
		Vector3.ZERO,
		{ "payment": payment, "change_due": change_due },
	)


func _on_day_timer_updated(time_left: float, total_time: float) -> void:
	if total_time <= 0.0:
		return
	var t := 1.0 - time_left / total_time
	var sun_brightness := clampf(sin(t * PI) * 0.5 + 0.5, 0.0, 1.0)
	if _world_env:
		var ambient_brightness := clampf(sin(t * PI) * 0.4 + 0.6, 0.6, 1.15)
		var exposure_brightness := clampf(sin(t * PI) * 0.95 + 0.12, 0.12, 1.15)
		_tod_ambient_mult = ambient_brightness
		_tod_exposure_mult = exposure_brightness
		_world_env.environment.ambient_light_color = (_default_ambient_color * ambient_brightness)
		_world_env.environment.tonemap_exposure = _default_exposure * exposure_brightness
		EventBus.exposure_changed.emit(_default_exposure * exposure_brightness)


func _on_debug_set_rain(enabled: bool) -> void:
	if _world_env:
		var ambient := Color(0.35, 0.35, 0.37, 1) if enabled else _default_ambient_color
		var exposure := 0.75 if enabled else _default_exposure
		_world_env.environment.ambient_light_color = ambient
		_world_env.environment.tonemap_exposure = exposure


## Subtle mouse parallax for the main menu camera.
## Offsets the camera position slightly based on mouse position
## relative to the screen center, smoothed for a living feel.
func _menu_cam_parallax(delta: float) -> void:
	var viewport_size := get_viewport().get_visible_rect().size
	var mouse_pos := get_viewport().get_mouse_position()
	# Normalize to -1..1 range from screen center.
	var target := Vector2(
		(mouse_pos.x / viewport_size.x - 0.5),
		(mouse_pos.y / viewport_size.y - 0.5),
	)
	# Smooth toward target.
	_menu_cam_parallax_current = _menu_cam_parallax_current.lerp(
		target,
		clamp(delta * MENU_CAM_PARALLAX_SMOOTH, 0.0, 1.0),
	)
	# Apply offset to camera position. X already moves opposite to the mouse;
	# invert Y so it also goes opposite to the mouse (scene pushes back).
	var offset := Vector3(
		_menu_cam_parallax_current.x * MENU_CAM_PARALLAX_STRENGTH,
		_menu_cam_parallax_current.y * MENU_CAM_PARALLAX_STRENGTH,
		0.0,
	)
	main_menu_camera.global_position = _menu_cam_base_pos + offset


func _process(_delta: float) -> void:
	if _fps_shown and _fps_label:
		_fps_timer += _delta
		if _fps_timer >= 0.25:
			_fps_timer = 0.0
			_fps_label.text = "FPS: %d" % Engine.get_frames_per_second()
	# Mouse parallax on main menu camera — subtle, smoothed.
	if _game_state == MenuState.MAIN_MENU and main_menu_camera and not _transition_active:
		_menu_cam_parallax(_delta)


func _notification(what: int) -> void:
	# auto_accept_quit is disabled so the quit path can checkpoint + flush the
	# analytics summary with a bounded wait before exiting.
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		_on_window_close_requested()


func _on_window_close_requested() -> void:
	# Window X (OS close) bypasses the ESC menu entirely — checkpoint here
	# too. No-op outside a session (no active slot / not host).
	var t0 := Time.get_ticks_msec()
	if _game_state == MenuState.PLAYING:
		UpgradeManager.flush_active_stand()
		SaveManager.save_game(true)
	GameLog.log("[Main] quit: save+flush took %dms" % (Time.get_ticks_msec() - t0))
	await Analytics.send_and_wait("quit")
	GameLog.log("[Main] quit: exiting after %dms total" % (Time.get_ticks_msec() - t0))
	get_tree().quit()


func _input(event: InputEvent) -> void:
	if event is InputEventKey and event.keycode == KEY_ESCAPE and event.pressed:
		# Close any topmost modal popup (BugReportPanel, CreditsPanel,
		# AssistantMenu) before toggling the ESC menu so ESC never hides
		# the menu behind a layer-100 modal or captures the mouse over it.
		var modals := get_tree().get_nodes_in_group("esc_modal")
		for i in range(modals.size() - 1, -1, -1):
			var modal := modals[i]
			if is_instance_valid(modal) and not modal.is_queued_for_deletion():
				if modal.has_method("close"):
					modal.close()
				else:
					modal.queue_free()
				get_viewport().set_input_as_handled()
				return
		if _game_state == MenuState.PLAYING:
			# Back to Menu is fading out: ESC must not reopen the menu (and
			# stick EventBus.esc_menu_open) mid-transition.
			if _leaving_to_menu:
				get_viewport().set_input_as_handled()
				return
			# ESC during the Day X intro skips it and opens the menu.
			if _day_intro_active:
				_skip_day_intro()
				_toggle_esc_menu()
				get_viewport().set_input_as_handled()
				return
			# Mailbox report open: ESC closes it instead of pausing —
			# otherwise the mouse re-captures and hover bleeds through.
			var summary := get_tree().get_first_node_in_group("day_summary")
			if summary != null and summary.has_method("is_report_open") \
					and summary.is_report_open():
				summary.close_report()
				get_viewport().set_input_as_handled()
				return
			if _local_player != null and is_instance_valid(_local_player):
				if (
					_local_player.controller != null
					and _local_player.controller.is_emote_wheel_open()
				):
					_local_player.controller.close_emote_wheel()
					get_viewport().set_input_as_handled()
					return
				if _local_player.is_in_priceboard_mode():
					return
				if _local_player.is_money_mode() and not _esc_menu_visible:
					get_viewport().set_input_as_handled()
					return
			_toggle_esc_menu()
			get_viewport().set_input_as_handled()
		return


## Toggle the in-game ESC menu.
func _toggle_esc_menu() -> void:
	if _esc_menu == null or not is_instance_valid(_esc_menu):
		return
	if _esc_menu_visible:
		_esc_menu.hide_menu()
		_esc_menu_visible = false
		EventBus.esc_menu_open = false
		# Restore captured mouse unless an interactive cursor mode is active.
		var keep_cursor := (
			_local_player != null and is_instance_valid(_local_player)
			and (_local_player.is_money_mode() or _local_player.is_in_priceboard_mode())
		)
		Input.mouse_mode = (
			Input.MOUSE_MODE_VISIBLE if keep_cursor else Input.MOUSE_MODE_CAPTURED
		)
	else:
		_esc_menu.show_menu()
		_esc_menu_visible = true
		EventBus.esc_menu_open = true
		# Free the mouse.
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		# Upload progress while the player sits in the menu — if they quit,
		# most of the report is already delivered and exit stays fast.
		Analytics.checkpoint()


## Skip the Day X intro and clean up its overlay/tween immediately.
func _skip_day_intro() -> void:
	_day_intro_active = false
	var tw := _day_intro_tween
	_day_intro_tween = null
	if tw != null and tw.is_valid():
		if _day_intro_in_phase1:
			# Phase 1's final callback hides the lobby, spawns the player and
			# queues the camera snap — run it now instead of discarding it.
			tw.custom_step(60.0)
		tw.kill()
	_day_intro_in_phase1 = false
	if _day_intro_fade_rect != null and is_instance_valid(_day_intro_fade_rect):
		_day_intro_fade_rect.queue_free()
		_day_intro_fade_rect = null
	if _day_intro_day_label != null and is_instance_valid(_day_intro_day_label):
		_day_intro_day_label.queue_free()
		_day_intro_day_label = null
	if _day_intro_dim_panel != null and is_instance_valid(_day_intro_dim_panel):
		_day_intro_dim_panel.queue_free()
		_day_intro_dim_panel = null
	if _transition_overlay != null and is_instance_valid(_transition_overlay):
		_transition_overlay.visible = false


## ESC menu: Back to Game.
func _on_esc_back_to_game() -> void:
	_esc_menu_visible = false
	EventBus.esc_menu_open = false
	var keep_cursor := (
		_local_player != null and is_instance_valid(_local_player)
		and (_local_player.is_money_mode() or _local_player.is_in_priceboard_mode())
	)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if keep_cursor else Input.MOUSE_MODE_CAPTURED


## ESC menu: Back to Menu — fade to black, leave the game, fade back in.
func _on_esc_back_to_menu() -> void:
	if _leaving_to_menu:
		return
	_leaving_to_menu = true
	_esc_menu_visible = false
	EventBus.esc_menu_open = false
	_host_after_transition = false
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	# Checkpoint before leaving — force a synchronous write; the debounced
	# save_game() may not fire before the slot is released during the fade.
	# _do_save() still gates on is_host(), so clients write nothing.
	UpgradeManager.flush_active_stand()
	SaveManager.save_game(true)
	Analytics.end_session("exit_to_menu")
	# Create the fade overlay.
	var fade_rect := ColorRect.new()
	fade_rect.color = Color(0, 0, 0, 0)
	fade_rect.set_anchors_preset(Control.PRESET_FULL_RECT)
	fade_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_transition_overlay.add_child(fade_rect)
	_transition_overlay.visible = true
	# Phase 1: Fade to black (0.4s).
	var tw := create_tween()
	tw.tween_property(fade_rect, "color:a", 1.0, 0.4) \
			.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_IN_OUT)
	# Phase 2: Behind the black screen — leave game, clean up, swap camera.
	tw.chain().tween_callback(
		func():
			# Now that the screen is fully black, hide the ESC menu's blur/dim.
			if _esc_menu and is_instance_valid(_esc_menu):
				_esc_menu.hide_full()
			# Leave the multiplayer session.
			NetworkManager.leave_game()
			# Reset lobby state so the next game doesn't auto-start.
			LobbyManager.game_started = false
			LobbyManager.reset()
			# Release the slot so timed autosaves stop while in the menu.
			SaveManager.clear_current_slot()
			# Stop the day cycle so it doesn't keep adjusting lighting
			# while in the menu/lobby. Without this, the exposure/ambient
			# from the previous game's day cycle persists and makes the
			# lobby appear dark (exposure drops to ~0.12 at dawn/dusk).
			DayManager.stop_day_cycle()
			EventBus.reset_ui_flags()
			# Reset the world-setup guard so the next game re-captures
			# containers and re-spawns from the new save. Without this,
			# the previous game's containers/supply boxes persist.
			_world_setup_done = false
			# Clean up players, the outline overlay, the placement ghost,
			# and autonomous systems (delivery trucks, spawners via the
			# day-phase reset in stop_day_cycle above).
			_cleanup_game_session()
			# Reset game state.
			_game_state = MenuState.MAIN_MENU
			_leaving_to_menu = false
			# Show the main menu.
			if _world_menu:
				_world_menu.show_menu()
			# Hide the HUD.
			if hud:
				hud.visible = false
			# Restore the main menu camera.
			if main_menu_camera:
				main_menu_camera.global_transform = _get_main_menu_cam_transform()
				if has_meta("_main_menu_cam_fov"):
					main_menu_camera.fov = get_meta("_main_menu_cam_fov") as float
				main_menu_camera.current = true
			if lobby_camera:
				lobby_camera.current = false,
	)
	# Hold at full black, then reset lighting (so it settles invisibly).
	tw.tween_interval(0.1)
	tw.tween_callback(
		func():
			_apply_lighting()
			var sun_node := world.find_child("DirectionalLight", true, false) as DirectionalLight3D
			if sun_node and sun_node.has_method("update_for_time"):
				sun_node.update_for_time(0.0),
	)
	# Hold a bit more so lighting fully settles.
	tw.tween_interval(0.3)
	# Phase 3: Fade in from black (eyes opening) — 1.5s.
	tw.tween_property(fade_rect, "color:a", 0.0, 1.5) \
			.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
	# Phase 4: Cleanup.
	tw.chain().tween_callback(
		func():
			fade_rect.queue_free()
			_transition_overlay.visible = false,
	)


## ESC menu: Quit Game.
func _on_esc_quit_game() -> void:
	# Minimize the window immediately: the player already chose to leave, so
	# save + report delivery + teardown run invisibly instead of freezing
	# the menu for seconds. (The root window can't be hidden — minimized
	# is the closest equivalent.)
	get_window().mode = Window.MODE_MINIMIZED
	# Checkpoint before exiting — must be a synchronous write: the debounced
	# save_game() timer never fires because get_tree().quit() destroys the
	# tree first. _do_save() still gates on is_host(), so clients write nothing.
	GameLog.log("[Main] quit: clicked at %.1f epoch" % Time.get_unix_time_from_system())
	var t0 := Time.get_ticks_msec()
	UpgradeManager.flush_active_stand()
	SaveManager.save_game(true)
	GameLog.log("[Main] quit: save+flush took %dms" % (Time.get_ticks_msec() - t0))
	await Analytics.send_and_wait("quit")
	GameLog.log("[Main] quit: exiting after %dms total" % (Time.get_ticks_msec() - t0))
	get_tree().quit()


## Tier-scaled enhanced lighting: 1=light (Medium), 2=reduced (High),
## 3=full (Epic). Scales SSAO depth, sun shadow distance, volumetric fog
## and VoxelGI — the look (filmic, low ambient, no fill) stays the same.
func _enable_enhanced_lighting(level: int = 3) -> void:
	level = clampi(level, 1, 3)
	if _world_env and _world_env.environment:
		var env := _world_env.environment
		env.ssr_enabled = false
		env.ssil_enabled = false
		# High contrast: SSAO for dark corners and crevices (depth scales
		# with the tier — deep AO is the most expensive piece here)
		env.ssao_enabled = true
		env.ssao_radius = 0.5
		env.ssao_intensity = [1.5, 2.5, 3.0][level - 1]
		env.ssao_power = [1.2, 1.8, 1.9][level - 1]
		# VoxelGI only (not SDFGI) — VoxelGI respects gi_mode=DISABLED so grass
		# ground plane won't contribute green bounced light.
		env.sdfgi_enabled = false
		# Filmic tonemapping for natural contrast
		env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
		env.tonemap_white = 5.0
		env.tonemap_exposure = 1.0
		# Glow stays at whatever the graphics preset chose — this used to
		# force it off, which is why streetlights only bloomed on Low.
		env.glow_enabled = SettingsManager.GRAPHICS_PRESETS[
			SettingsManager.get_graphics_quality()
		]["glow"]
		# Very low ambient so shadows are actually dark — but only where
		# VoxelGI (level 2+) actually supplies the missing bounce light.
		# On Medium there's no runtime GI, so keep a warm ambient floor
		# or unbaked surfaces go almost black.
		env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
		if level >= 2:
			env.ambient_light_color = Color(0.18, 0.18, 0.20, 1)
			env.ambient_light_sky_contribution = 0.4
		else:
			env.ambient_light_color = Color(0.35, 0.35, 0.38, 1)
			env.ambient_light_sky_contribution = 0.6
		# Volumetric fog only on High+ — it costs every frame
		env.volumetric_fog_density = 0.002 if level >= 2 else 0.001
		env.volumetric_fog_length = 64.0 if level >= 2 else 333.13
	# Sun: sharper, stronger shadows for clear definition
	var sun := world.find_child("DirectionalLight", true, false) as DirectionalLight3D
	if sun:
		if _orig_shadow_blur < 0.0:
			_orig_shadow_blur = sun.shadow_blur
			_orig_shadow_normal_bias = sun.shadow_normal_bias
			_orig_shadow_bias = sun.shadow_bias
		sun.shadow_enabled = true
		sun.shadow_blur = 1.2
		sun.shadow_normal_bias = 1.0
		sun.shadow_bias = 0.04
		sun.directional_shadow_split_1 = 0.1
		sun.directional_shadow_split_2 = 0.3
		sun.directional_shadow_split_3 = 0.6
		sun.directional_shadow_blend_splits = true
		sun.directional_shadow_fade_start = 0.9
		sun.directional_shadow_max_distance = [45.0, 45.0, 60.0][level - 1]
	# Kill the fill light on tiers with VoxelGI — we want dark shadows,
	# not flat fill. On Medium keep it: no runtime GI means the fill is
	# the only thing stopping unbaked surfaces from going black.
	var fill := world.find_child("FillLight", true, false) as DirectionalLight3D
	if fill:
		if _orig_fill_energy < 0.0:
			_orig_fill_energy = fill.light_energy
		fill.visible = level < 2
	# No warm fill point light — let shadows be shadows
	# VoxelGI: small volume covering dynamic objects near the stand.
	# SUBDIV scales with the tier — Medium gets the cheap 64 bake, which
	# still supplies bounce light where the lightmap radius ends.
	if _voxel_gi == null:
		_voxel_gi = VoxelGI.new()
		_voxel_gi.position = Vector3(2, 2, -2)
		_voxel_gi.size = Vector3(16, 6, 12)
		world.add_child(_voxel_gi)
	var subdiv_options: Array[int] = [
		VoxelGI.SUBDIV_64, VoxelGI.SUBDIV_128, VoxelGI.SUBDIV_256,
	]
	var target_subdiv: int = subdiv_options[level - 1]
	if _voxel_gi.subdiv != target_subdiv:
		_voxel_gi.subdiv = target_subdiv
		_voxel_gi.bake()
	_voxel_gi.visible = true
	# Reflection probe: subtle, just for a hint of reflection on surfaces.
	# UPDATE_ONCE — cheap, so it stays on at every enhanced tier.
	if _reflection_probe == null:
		_reflection_probe = ReflectionProbe.new()
		_reflection_probe.position = Vector3(2, 2.5, -2)
		_reflection_probe.size = Vector3(16, 6, 12)
		_reflection_probe.update_mode = ReflectionProbe.UPDATE_ONCE
		_reflection_probe.intensity = 0.5
		_reflection_probe.max_distance = 15.0
		_reflection_probe.interior = false
		world.add_child(_reflection_probe)
	_reflection_probe.visible = true
	# Disable GI contribution on grass surfaces to prevent green color bleeding
	_set_grass_gi(false)
	print("[Lighting] Enhanced mode ON (tier %d)" % level)


func _disable_enhanced_lighting() -> void:
	if _world_env and _world_env.environment:
		var env := _world_env.environment
		# SSAO/SSIL/glow belong to the graphics preset — restore the
		# preset's values, not the pre-preset originals.
		var preset: Dictionary = (
			SettingsManager.GRAPHICS_PRESETS[SettingsManager.get_graphics_quality()]
		)
		env.ssr_enabled = _orig_ssr
		env.ssao_enabled = preset["ssao"]
		# Low tier runs a light contact AO — just enough to darken
		# corners/edges without the higher tiers' cost.
		if preset["ssao"]:
			env.ssao_intensity = 1.0
			env.ssao_power = 1.0
			env.ssao_radius = 0.5
		env.ssil_enabled = preset["ssil"]
		env.glow_enabled = preset["glow"]
		env.sdfgi_enabled = _orig_sdfgi
		env.sdfgi_energy = _orig_sdfgi_energy
		env.tonemap_mode = _orig_tonemap_mode as Environment.ToneMapper
		env.tonemap_white = _orig_tonemap_white
		env.tonemap_exposure = _orig_tonemap_exposure
		env.ambient_light_source = _orig_ambient_source as Environment.AmbientSource
		env.ambient_light_color = _orig_ambient_color
		env.ambient_light_sky_contribution = _orig_ambient_sky
		env.volumetric_fog_density = 0.001
		env.volumetric_fog_length = 333.13
	var sun := world.find_child("DirectionalLight", true, false) as DirectionalLight3D
	if sun and _orig_shadow_blur >= 0.0:
		sun.shadow_blur = _orig_shadow_blur
		sun.shadow_normal_bias = _orig_shadow_normal_bias
		sun.shadow_bias = _orig_shadow_bias
	var fill := world.find_child("FillLight", true, false) as DirectionalLight3D
	if fill:
		fill.visible = true
		if _orig_fill_energy >= 0.0:
			fill.light_energy = _orig_fill_energy
	if _voxel_gi:
		_voxel_gi.visible = false
	if _reflection_probe:
		_reflection_probe.visible = false
	if _fill_light:
		_fill_light.visible = false
	# Re-enable GI on grass surfaces
	_set_grass_gi(true)
	print("[Lighting] Enhanced mode OFF — original settings restored")


func _set_grass_gi(enabled: bool) -> void:
	var mode := (
		GeometryInstance3D.GI_MODE_DYNAMIC
		if enabled
		else GeometryInstance3D.GI_MODE_DISABLED
	)
	for node in get_tree().get_nodes_in_group(&"grass_surface"):
		if node is GeometryInstance3D:
			(node as GeometryInstance3D).gi_mode = mode


const BAKE_RADIUS := 70.0
const STAND_POSITIONS := [
	Vector3(2.0, 0.0, -2.0), # StandUnit
	Vector3(-8.1, 0.0, -24.0), # StandUnit2
]


func _mark_static_gi(node: Node) -> void:
	# Distance-based GI mode matching lightmap_bake_prep.gd: every mesh
	# within BAKE_RADIUS of either stand is STATIC (samples the bake),
	# outside is DYNAMIC (runtime GI). Street lights are DISABLED.
	# Previously this also required a StaticBody3D/static_gi parent —
	# that flipped most baked meshes to DYNAMIC at runtime, so the
	# lightmap only applied on tiers with VoxelGI to cover the gap.
	if node is GeometryInstance3D:
		var mi := node as GeometryInstance3D
		# Grass never samples the bake (would bleed green) — same
		# exclusion the bake prep applies. "no_bake"-grouped ancestors
		# (trucks, desks with broken bake texels) stay dynamic too.
		var excluded := mi.is_in_group(&"grass_surface")
		var no_bake := false
		var p: Node = mi
		while p:
			if p.name.begins_with("street light"):
				excluded = true
			if p.is_in_group(&"no_bake"):
				no_bake = true
			if excluded and no_bake:
				break
			p = p.get_parent()
		# no_bake nodes skip the lightmap but still sample runtime GI —
		# DISABLED would get no bounce light at all (pure black in shade).
		if no_bake:
			mi.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
		elif excluded:
			mi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		else:
			var min_dist := INF
			for pos in STAND_POSITIONS:
				var d := mi.global_position.distance_to(pos)
				if d < min_dist:
					min_dist = d
			if min_dist <= BAKE_RADIUS:
				mi.gi_mode = GeometryInstance3D.GI_MODE_STATIC
			else:
				mi.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	for child in node.get_children():
		_mark_static_gi(child)


## Set roughness=1 on every mesh surface under root except `skip_index`
## (the mesh surface index to leave alone). Uses per-surface overrides so
## the source materials stay untouched for other instances.
func _set_surfaces_rough_except(root: Node, skip_index: int) -> void:
	if root is MeshInstance3D:
		var mi := root as MeshInstance3D
		var mesh := mi.mesh
		if mesh != null:
			for i in range(mesh.get_surface_count()):
				if i == skip_index:
					continue
				var mat := (
					mi.get_surface_override_material(i)
					if mi.get_surface_override_material(i) != null
					else mesh.surface_get_material(i)
				)
				if mat is BaseMaterial3D:
					var dup := (mat as BaseMaterial3D).duplicate() as BaseMaterial3D
					dup.roughness = 1.0
					mi.set_surface_override_material(i, dup)
	for child in root.get_children():
		_set_surfaces_rough_except(child, skip_index)


func _set_material_roughness(node: Node, roughness: float) -> void:
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		for i in range(mi.get_surface_override_material_count()):
			var mat := mi.get_surface_override_material(i)
			if mat == null:
				mat = mi.mesh.surface_get_material(i) if mi.mesh else null
			if mat == null:
				continue
			if mat is StandardMaterial3D:
				var dup := (mat as StandardMaterial3D).duplicate() as StandardMaterial3D
				dup.roughness = roughness
				mi.set_surface_override_material(i, dup)
	for child in node.get_children():
		_set_material_roughness(child, roughness)
