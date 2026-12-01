extends Node
## Central 3D SFX player. Preloads all sound effects and plays them positionally.
##
## Usage:
##   AudioManager.play_sfx("pick_up_box", global_position)
##   AudioManager.play_sfx("press_fruits", global_position, _press_duration)

const SFX_DIR := "res://assets/audio/sfx/"
const MUSIC_DIR := "res://assets/audio/music tracks/"
const _PITCH_VARIATION: float = 0.05
const _UI_PITCH_VARIATION: float = 0.02
## UI sounds (play_sfx_ui) play through a plain, non-positional
## AudioStreamPlayer with no distance falloff, unlike world SFX (play_sfx)
## which get quieter with distance via AudioStreamPlayer3D. Without this
## offset, UI sounds always end up feeling loud relative to world sounds
## even when the underlying files are normalized to the same level.
const UI_VOLUME_DB: float = -8.0

var _streams: Dictionary = { }
var _music_player: AudioStreamPlayer = null
var _music_tracks: Array[String] = []
var _music_index: int = 0

signal music_track_changed(track_name: String)
signal music_progress(current: float, total: float)


func _ready() -> void:
	_ensure_buses()
	_preload_all()
	_preload_music()
	EventBus.change_finalized.connect(_on_change_finalized)
	# Start menu music immediately — it loops and persists across
	# scene transitions since AudioManager is an autoload.
	_play_music("Autumn Day")


func _process(_delta: float) -> void:
	if _music_player and _music_player.playing:
		var stream := _music_player.stream as AudioStreamMP3
		if stream:
			music_progress.emit(_music_player.get_playback_position(), stream.get_length())


## Ensure SFX and Music buses exist (created at runtime so we don't
## need a .bus layout file). Master is always bus 0.
func _ensure_buses() -> void:
	# Master is bus 0 by default.
	# Add SFX bus if missing.
	if AudioServer.get_bus_count() < 2:
		AudioServer.add_bus()
		AudioServer.set_bus_name(1, "SFX")
		AudioServer.set_bus_send(1, "Master")
	# Add Music bus if missing.
	if AudioServer.get_bus_count() < 3:
		AudioServer.add_bus()
		AudioServer.set_bus_name(2, "Music")
		AudioServer.set_bus_send(2, "Master")
	# Default all volumes to 50%.
	AudioServer.set_bus_volume_db(0, linear_to_db(0.5))
	AudioServer.set_bus_volume_db(1, linear_to_db(0.5))
	AudioServer.set_bus_volume_db(2, linear_to_db(0.5))


func _preload_all() -> void:
	var files := {
		"box_drop": "box drop on ground.mp3",
		"fill_up_cup": "fill up cup.mp3",
		"fruit_in_crate": "fruit in crate.mp3",
		"fruit_pickup_from_crate": "fruit pickup from crate.mp3",
		"pick_up_box": "pick up box.mp3",
		"press_fruits": "press fruits.mp3",
		"taking_cup": "taking cup.mp3",
		"ice_cubes": "ice cubes.mp3",
		"water_pour_in_pitcher": "water pour in pitcher.mp3",
		"coins": "coins.mp3",
		"cash": "cash.mp3",
		"transaction_complete": "transaction complete.mp3",
		"swoosh": "swoosh.mp3",
		"stand_transition_swoosh": "stand transition swoosh.mp3",
		"button_hover": "button hover.mp3",
		"hover": "hover.mp3",
		"blip_select": "blipSelect.wav",
		"hoverui": "hoverui.mp3",
		"pop": "pop.mp3",
		"click": "click.mp3",
		"start": "start.mp3",
		"tab_click": "tab click.mp3",
		"upgrade_bought": "upgradebought.mp3",
		"pitcher": "pitcher.mp3",
		"press": "press placed.mp3",
		"fruit_bin": "fruit bin placed.mp3",
		"table": "table placed.mp3",
		"trash": "trash.mp3",
		"task_done": "task done.mp3",
		"car_engine": "car engine.mp3",
		"car_beep": "car beep.mp3",
		"start_engine": "start engine.mp3",
		"step_concrete_1": "steps/concrete1.mp3",
		"step_concrete_2": "steps/concrete2.mp3",
		"step_concrete_3": "steps/concrete3.mp3",
		"step_dirt_1": "steps/dirt1.mp3",
		"step_dirt_2": "steps/dirt2.mp3",
		"npc_1": "npcs/1.mp3",
		"npc_2": "npcs/2.mp3",
		"npc_3": "npcs/3.mp3",
		"npc_4": "npcs/4.mp3",
		"duck_grapes": "duck/got any grapes.mp3",
		"duck_waddle_1": "duck/waddle1.mp3",
		"duck_waddle_2": "duck/waddle2.mp3",
		"duck_quack": "duck/quack.mp3",
		"bean_gamers_1": "whats up, gamers1.mp3",
		"bean_gamers_2": "whats up, gamers2.mp3",
		"bean_gamers_3": "whats up, gamers3.mp3",
		"bean_gamers_4": "whats up, gamers4.mp3",
		"bean_gamers_5": "whats up, gamers5.mp3",
		"bean_gamers_6": "whats up, gamers6.mp3",
		"bean_gamers_7": "whats up, gamers7.mp3",
		"bean_squeak": "squeak.mp3",
		"wow1": "wow1.mp3",
		"wow2": "wow2.mp3",
		"wow3": "wow3.mp3",
		"wow4": "wow4.mp3",
	}
	for key in files:
		var path: String = SFX_DIR + files[key]
		var stream := load(path) as AudioStream
		if stream:
			_streams[key] = stream
		else:
			push_warning("AudioManager: could not load '%s'" % path)


func _on_change_finalized(_earned: float) -> void:
	var player := WorldSync.get_local_player()
	var pos: Vector3 = (player as Node3D).global_position if player else Vector3.ZERO
	play_sfx("transaction_complete", pos, -1.0, 0.1)


## Random NPC voice blurb — played whenever an NPC shows a new dialogue line
## (order, feedback, offer response). Females are pitched up; males stay at
## the default pitch. Both get slight random variation.
func play_npc_dialogue(pos: Vector3, pitch: float = 1.0) -> void:
	var key := "npc_%d" % (randi() % 4 + 1)
	# No per-line pitch variation — NPCAppearance gives each NPC one
	# consistent voice_pitch so a single NPC always sounds the same.
	play_sfx(key, pos, -1.0, 0.0, pitch)


## Preload music tracks. The list is explicit because directory scanning
## does not work reliably in exported PCK builds.
func _preload_music() -> void:
	var tracks: Array[String] = [
		"Autumn Day",
		"Clear Air",
		"Crinoline Dreams",
		"Easy Lemon",
		"Morning",
	]
	for key in tracks:
		var path: String = MUSIC_DIR + key + ".mp3"
		var stream := load(path) as AudioStreamMP3
		if stream:
			stream.loop = false
			_streams["music_" + key] = stream
			_music_tracks.append(key)
	_music_tracks.sort()


## Play a music track on the Music bus.
## When the track finishes, automatically advances to the next track,
## looping back to the first when all tracks have played.
## Since AudioManager is an autoload, this persists across scene changes.
func _play_music(track_name: String) -> void:
	var key := "music_" + track_name
	var stream: AudioStream = _streams.get(key)
	if stream == null:
		push_warning("AudioManager: music track '%s' not found" % track_name)
		return
	if _music_player and _music_player.playing:
		if _music_player.stream == stream:
			return # Already playing this track.
		_music_player.stop()
	if _music_player == null:
		_music_player = AudioStreamPlayer.new()
		_music_player.bus = "Music"
		add_child(_music_player)
	# Disconnect any previous finished connection to avoid duplicates.
	if _music_player.finished.is_connected(_on_music_finished):
		_music_player.finished.disconnect(_on_music_finished)
	_music_player.stream = stream
	_music_player.play()
	# Auto-advance to the next track when this one finishes.
	if not _music_player.finished.is_connected(_on_music_finished):
		_music_player.finished.connect(_on_music_finished)
	var idx := _music_tracks.find(track_name)
	if idx >= 0:
		_music_index = idx
	music_track_changed.emit(track_name)


## Called when the current music track finishes playing.
## Advances to the next track, looping back to the first after the last.
func _on_music_finished() -> void:
	if _music_tracks.is_empty():
		return
	_music_index = (_music_index + 1) % _music_tracks.size()
	var track := _music_tracks[_music_index]
	_play_music(track)


## Get the current track name.
func get_current_track() -> String:
	if _music_tracks.is_empty():
		return ""
	return _music_tracks[_music_index]


## Cycle to the next music track. Returns the new track name.
func next_track() -> String:
	if _music_tracks.is_empty():
		return ""
	_music_index = (_music_index + 1) % _music_tracks.size()
	var track := _music_tracks[_music_index]
	_play_music(track)
	return track


## Cycle to the previous music track. Returns the new track name.
func prev_track() -> String:
	if _music_tracks.is_empty():
		return ""
	_music_index = (_music_index - 1 + _music_tracks.size()) % _music_tracks.size()
	var track := _music_tracks[_music_index]
	_play_music(track)
	return track


## Get all available music track names.
func get_track_list() -> Array[String]:
	return _music_tracks.duplicate()


## Look up a preloaded stream (e.g. to read its length for sequencing).
func get_sfx_stream(key: String) -> AudioStream:
	return _streams.get(key)


func play_sfx(
	key: String,
	pos: Vector3 = Vector3.ZERO,
	duration_match: float = -1.0,
	pitch_variation: float = _PITCH_VARIATION,
	base_pitch: float = 1.0,
	volume_db: float = 0.0,
	fade_out: float = 0.0,
) -> void:
	var stream: AudioStream = _streams.get(key)
	if stream == null:
		return
	var scene := get_tree().current_scene
	if scene == null:
		return

	var player := AudioStreamPlayer3D.new()
	player.stream = stream
	player.bus = "SFX"
	player.attenuation_model = AudioStreamPlayer3D.ATTENUATION_INVERSE_SQUARE_DISTANCE
	player.unit_size = 5.0
	player.max_distance = 50.0
	player.volume_db = volume_db

	# Pitch variation so each play sounds slightly different
	var pitch := randf_range(base_pitch - pitch_variation, base_pitch + pitch_variation)
	player.pitch_scale = pitch

	player.finished.connect(player.queue_free)
	scene.add_child(player)
	player.global_position = pos

	# Duration matching: play the last `duration_match` seconds of the sound
	# with a short fade-in, instead of pitch-shifting.
	if duration_match > 0.0 and stream is AudioStreamMP3:
		var orig_len: float = (stream as AudioStreamMP3).get_length()
		if orig_len > duration_match:
			var seek_pos := orig_len - duration_match
			player.play(seek_pos)
			# Fade in over 0.3s
			player.volume_db = -40.0
			var tween := scene.create_tween()
			tween.tween_property(player, "volume_db", volume_db, 0.3)
			return

	player.play()
	if fade_out > 0.0:
		# Tail fade — eases the clip out instead of a hard cut at the end.
		# pitch_scale shifts playback speed, so account for it; the tween
		# is bound to the player and dies with it.
		var clip_len: float = stream.get_length() / maxf(pitch, 0.01)
		var fade := player.create_tween()
		# EASE_IN on a dB ramp holds perceived loudness until the tail —
		# a linear dB fade sounds like it cuts out far too early.
		fade.tween_property(player, "volume_db", -60.0, fade_out).set_delay(
			maxf(clip_len - fade_out, 0.0)
		).set_ease(Tween.EASE_IN)


func play_sfx_ui(
	key: String,
	base_pitch: float = 1.0,
	pitch_variation: float = _UI_PITCH_VARIATION,
	seek_offset: float = 0.0,
	fade_in: float = 0.0,
	duration_match: float = -1.0,
) -> void:
	var stream: AudioStream = _streams.get(key)
	if stream == null:
		return
	var player := AudioStreamPlayer.new()
	player.stream = stream
	player.bus = "SFX"
	player.volume_db = UI_VOLUME_DB
	player.pitch_scale = randf_range(base_pitch - pitch_variation, base_pitch + pitch_variation)
	player.finished.connect(player.queue_free)
	add_child(player)
	# Duration matching: play only the last `duration_match` seconds of the
	# clip (the squeezing tail), fading in so the cut isn't audible.
	if duration_match > 0.0 and stream is AudioStreamMP3:
		var orig_len: float = (stream as AudioStreamMP3).get_length()
		if orig_len > duration_match:
			player.play(orig_len - duration_match)
			player.volume_db = -40.0
			var tw := create_tween()
			tw.tween_property(player, "volume_db", UI_VOLUME_DB, 0.3)
		else:
			player.play()
	elif seek_offset > 0.0 and stream is AudioStreamMP3:
		player.play(seek_offset)
	else:
		player.play()
	if fade_in > 0.0:
		var start_vol := player.volume_db
		player.volume_db = -40.0
		var tween := create_tween()
		tween.tween_property(player, "volume_db", start_vol, fade_in)
