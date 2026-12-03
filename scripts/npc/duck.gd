class_name DuckVisitor
extends Interactable
## Supporter-DLC visitor. Spawned by DuckSpawner at noon, once per day
## per eligible stand, through WorldSync.spawn_networked so every peer
## has a copy. Players on the duck's stand can interact with it; rival
## stands are gated out by Interactable.can_player_use().
##
## Empty hands → it asks "got any grapes?" and shows a 1x Lemon
## Lemonade order bubble. Serving any all-lemon cup (sugar/ice don't
## matter) is host-authoritative: the host consumes the cup, broadcasts
## a +20% move-speed buff for the whole stand, then despawn. Wrong
## fruit gets no response at all, by design.

const LEAVING_LINE := "I'll pass."
const ASK_LINE := "Quack. Got any grapes?"
const RESPONSE_LINE := (
	"No, we just sell lemonade, but it's cold and it's fresh "
	+ "and it's all homemade. I'll get you a glass."
)
const ORDER_ICON_PATH := "res://assets/textures/ui/products/lemon.png"
## Waddle speed in m/s and how far the duck can be from its target
## before it counts as arrived.
const WALK_SPEED := 2.25
const ARRIVE_DIST := 0.05
## Average waddle-vocalization triggers per second while walking —
## waddle1 always followed immediately by waddle2.
const WADDLE_SFX_PER_SEC := 0.35
## Pitch shift on the duck sounds — the lines were recorded by a human,
## so they're pitched up to read as a duck.
const QUACK_PITCH := 1.1
const GRAPES_PITCH := 1.4
const WADDLE_PITCH := 1.25
## Extra yaw (radians) applied when facing the walk direction — set to
## PI if the model faces backwards while walking.
const FACE_ADJUST := PI
## Head-tracking bone: Bone.006 rotates toward the nearest player's head
## while the duck stands at its post. Rotation 0,0 = looking forward;
## X (pitch) clamps to ±0.6, Y (yaw) to ±1.0.
const HEAD_BONE_NAME := "Bone.006"
const LOOK_PITCH_MAX := 1.2
const LOOK_YAW_MAX := 2.0
const LOOK_RANGE := 8.0

## Waypoints the duck waddles through in order, set through spawn state
## (WorldSync.spawn_networked). Empty = static spawn, no walk. The last
## entry is where the duck stops and becomes interactable.
var walk_path: Array = [ ]
## Legacy single-target form — treated as a one-point path.
var walk_target: Vector3 = Vector3.ZERO
var _served: bool = false
var _walking: bool = false
## Spawn position + original forward path, kept so a served duck can
## retrace the route back to DuckSpawn before despawning.
var _spawn_pos := Vector3.ZERO
var _forward_path: Array = [ ]
## spawn_networked applies global_position AFTER _ready, so the spawn
## point is captured on the first physics tick instead.
var _spawn_pos_set := false
var _pending_recipe: Dictionary = { }
var _squish_tween: Tween = null
## Blocks new waddle pairs while one is still playing so triggers
## can't stack and sound doubled.
var _waddle_sfx_busy := false
var _anim: AnimationPlayer = null
var _base_scale := Vector3.ONE
## True while this client has the ask bubble + response button open.
var _dialogue_open: bool = false
## One full dialogue per duck (one duck spawns per day): after the first
## click's response-button flow, later clicks from any stand player just
## pop + re-show the ask bubble. Synced so one player's first click spends
## it for everyone.
var _dialogue_used: bool = false
## Invalidates pending re-show hide timers when the ask is shown again.
var _reshow_seq: int = 0

# Screen-space dialogue UI — same bubble style as Customer/easter-egg
# Duck: a dark Panel on a CanvasLayer above the outline overlay.
var _ui_layer: CanvasLayer = null
var _ui_panel: Panel = null
## Bubble wants to be shown but is hidden because it is behind the camera.
var _bubble_offscreen: bool = false
var _ui_label: Label = null
var _response_button: Button = null
## Customer-style order sign: a SubViewport rendered onto a billboarded
## Sprite3D above the head (dark disc + fruit icon + count).
var _order_sprite: Sprite3D = null
var _skel: Skeleton3D = null
var _head_bone: int = -1
## The head bone's "forward" axis expressed in bone-rest space — at pose
## (0,0) the head faces the model's forward (+Z), so we can solve look
## rotations in the bone's own frame instead of guessing its axes.
## X (pitch) clamps to ±LOOK_PITCH_MAX, Y (yaw) to ±LOOK_YAW_MAX.
var _head_fwd_local := Vector3.ZERO
var _look_yaw: float = 0.0
var _look_pitch: float = 0.0

@onready var _model: Node3D = $DuckModel


func _ready() -> void:
	add_to_group("duck")
	# stand_owner (the stand's name string) arrives via spawn state, so
	# can_player_use() already gates rival stands on every peer.
	if _model:
		_base_scale = _model.scale
		_anim = _model.find_child("AnimationPlayer", true, false) as AnimationPlayer
		_skel = _model.find_child("Skeleton3D", true, false) as Skeleton3D
		if _skel != null:
			_head_bone = _skel.find_bone(HEAD_BONE_NAME)
			if _head_bone >= 0:
				var rest_world_basis: Basis = (
					_skel.global_transform.basis
					* _skel.get_bone_global_rest(_head_bone).basis
				)
				_head_fwd_local = (
					rest_world_basis.inverse() * global_transform.basis.z
				).normalized()
	_build_dialogue_ui()
	_build_order_sign()
	# Snap to the ground — spawn Y comes from the spawner/player origin
	# and can hover above the floor. Every peer does the same raycast
	# against the same world, so the result is deterministic.
	_snap_to_ground()
	if walk_path.is_empty() and walk_target != Vector3.ZERO:
		walk_path = [walk_target]
	_forward_path = walk_path.duplicate()
	if not walk_path.is_empty():
		_walking = true
		if _anim and _anim.has_animation("Waddle"):
			var waddle := _anim.get_animation("Waddle")
			waddle.loop_mode = Animation.LOOP_LINEAR
			_anim.play("Waddle", -1.0, 2.0)

func _build_dialogue_ui() -> void:
	# Same screen-space bubble as the easter-egg duck / customers.
	_ui_layer = CanvasLayer.new()
	_ui_layer.name = "DuckDialogueLayer"
	_ui_layer.layer = 101
	add_child(_ui_layer)

	_ui_panel = Panel.new()
	_ui_panel.name = "SpeechPanel"
	_ui_panel.visible = false
	_ui_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.05, 0.05, 0.05, 0.8)
	sb.corner_radius_top_left = 5
	sb.corner_radius_top_right = 5
	sb.corner_radius_bottom_left = 5
	sb.corner_radius_bottom_right = 5
	_ui_panel.add_theme_stylebox_override("panel", sb)
	_ui_layer.add_child(_ui_panel)

	_ui_label = Label.new()
	_ui_label.name = "SpeechLabel"
	_ui_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_ui_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_ui_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_ui_label.add_theme_font_size_override("font_size", 12)
	_ui_label.add_theme_color_override("font_outline_color", Color.BLACK)
	_ui_label.add_theme_constant_override("outline_size", 2)
	_ui_panel.add_child(_ui_label)

	# Bottom-center clickable response — the player's reply line.
	_response_button = Button.new()
	_response_button.name = "ResponseButton"
	_response_button.text = RESPONSE_LINE
	_response_button.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_response_button.custom_minimum_size = Vector2(520, 0)
	_response_button.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	_response_button.position = Vector2(-260, -140)
	_response_button.visible = false
	_response_button.pressed.connect(_on_response_pressed)
	_ui_layer.add_child(_response_button)


## The "what do you want" sign customers wear — same look: a SubViewport
## with a dark disc, the lemon product icon, and a count badge, drawn on
## a billboarded Sprite3D so it reads as world-space signage.
func _build_order_sign() -> void:
	var viewport := SubViewport.new()
	viewport.name = "OrderViewport"
	viewport.transparent_bg = true
	viewport.render_target_update_mode = SubViewport.UPDATE_WHEN_VISIBLE
	viewport.disable_3d = true
	viewport.size = Vector2i(192, 192)
	add_child(viewport)

	var disc := TextureRect.new()
	disc.texture = _create_disc_texture(192)
	disc.modulate = Color(0.08, 0.09, 0.11, 1.0)
	disc.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	viewport.add_child(disc)

	var icon := TextureRect.new()
	icon.position = Vector2(32, 44)
	icon.size = Vector2(128, 128)
	icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	if ResourceLoader.exists(ORDER_ICON_PATH):
		icon.texture = load(ORDER_ICON_PATH) as Texture2D
	viewport.add_child(icon)

	var count := Label.new()
	count.text = "1"
	count.position = Vector2(108, 24)
	count.size = Vector2(52, 60)
	count.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var font := FontVariation.new()
	font.base_font = ThemeDB.fallback_font
	font.variation_embolden = 1.2
	count.add_theme_font_override("font", font)
	count.add_theme_font_size_override("font_size", 56)
	count.add_theme_constant_override("outline_size", 0)
	viewport.add_child(count)

	_order_sprite = Sprite3D.new()
	_order_sprite.name = "OrderSign"
	_order_sprite.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_order_sprite.double_sided = true
	_order_sprite.no_depth_test = true
	_order_sprite.render_priority = 127
	_order_sprite.shaded = false
	_order_sprite.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_order_sprite.pixel_size = 0.0011
	_order_sprite.position = Vector3(0, 1.05, 0)
	_order_sprite.texture = viewport.get_texture()
	_order_sprite.visible = false
	add_child(_order_sprite)


## Filled circle (alpha outside) — the backing disc for the order sign.
func _create_disc_texture(size: int) -> ImageTexture:
	var img := Image.create(size, size, false, Image.FORMAT_RGBA8)
	img.fill(Color(1, 1, 1, 0))
	var center := float(size) / 2.0
	var r_sq := center * center
	for x in range(size):
		var dx := float(x) - center
		for y in range(size):
			var dy := float(y) - center
			if dx * dx + dy * dy <= r_sq:
				img.set_pixel(x, y, Color.WHITE)
	return ImageTexture.create_from_image(img)


func _process(delta: float) -> void:
	if _ui_panel != null and (_ui_panel.visible or _bubble_offscreen):
		_update_bubble_screen_pos()
	_update_head_look(delta)


## Rotates Bone.006 toward the nearest player's head — pitch within
## ±LOOK_PITCH_MAX, yaw within ±LOOK_YAW_MAX, back to 0,0 when nobody is
## in range. The math happens in bone-rest space (Blender bone axes
## aren't world-aligned, so duck-space eulers undershoot). Skipped
## while walking: the Waddle clip owns the bone until the duck arrives.
func _update_head_look(delta: float) -> void:
	if _skel == null or _head_bone < 0 or _walking or _head_fwd_local == Vector3.ZERO:
		return
	var target_yaw := 0.0
	var target_pitch := 0.0
	var head_pos := _nearest_player_head_pos()
	var has_target := head_pos.y > -999999.0
	var rest_world := _skel.global_transform * _skel.get_bone_global_rest(_head_bone)
	# Frame where -Z = the bone's forward axis, so yaw/pitch fall out
	# as plain angles around the bone's own axes.
	var fwd_frame := Basis.looking_at(_head_fwd_local, Vector3.UP)
	if has_target:
		var want_local := (
			rest_world.basis.inverse() * (head_pos - rest_world.origin)
		).normalized()
		var w := fwd_frame.inverse() * want_local
		target_yaw = clampf(atan2(w.x, -w.z), -LOOK_YAW_MAX, LOOK_YAW_MAX)
		target_pitch = clampf(
			atan2(w.y, Vector2(w.x, w.z).length()), -LOOK_PITCH_MAX, LOOK_PITCH_MAX
		)
	_look_yaw = lerp_angle(_look_yaw, target_yaw, minf(delta * 6.0, 1.0))
	_look_pitch = lerp_angle(_look_pitch, target_pitch, minf(delta * 6.0, 1.0))
	# Rebuild the clamped direction in the forward frame, back into bone
	# space, then rotate the forward axis onto it (shortest arc).
	var dir_f := Vector3(
		sin(_look_yaw) * cos(_look_pitch),
		sin(_look_pitch),
		-cos(_look_yaw) * cos(_look_pitch)
	).normalized()
	var want_clamped := fwd_frame * dir_f
	_skel.set_bone_pose_rotation(
		_head_bone, Quaternion(_head_fwd_local, want_clamped)
	)


## Global position of the nearest player's Head node within LOOK_RANGE,
## or the sentinel (0, -1e6, 0) when nobody is close.
func _nearest_player_head_pos() -> Vector3:
	var best := Vector3(0.0, -1000000.0, 0.0)
	var best_d := LOOK_RANGE
	for pl in get_tree().get_nodes_in_group("player"):
		var p3 := pl as Node3D
		if p3 == null:
			continue
		var head := p3.get_node_or_null("Head") as Node3D
		var pos: Vector3 = (
			head.global_position
			if head != null
			else p3.global_position + Vector3(0.0, 1.5, 0.0)
		)
		var d := global_position.distance_to(pos)
		if d < best_d:
			best_d = d
			best = pos
	return best


func _snap_to_ground() -> void:
	var body := get_node_or_null("Body") as CollisionObject3D
	var q := PhysicsRayQueryParameters3D.create(
		global_position + Vector3(0, 0.5, 0),
		global_position + Vector3(0, -5.0, 0)
	)
	if body != null:
		q.exclude = [body.get_rid()]
	var hit := get_world_3d().direct_space_state.intersect_ray(q)
	if hit:
		global_position.y = hit["position"].y


## Deterministic waddle through walk_path — every peer runs the same
## path so no position sync is needed. NPCs move the same way (no
## navmesh in this world).
func _physics_process(delta: float) -> void:
	if not _spawn_pos_set:
		_spawn_pos_set = true
		_spawn_pos = global_position
	if not _walking:
		return
	var target: Vector3 = walk_path[0]
	var to := target - global_position
	to.y = 0.0
	var dist := to.length()
	if dist <= ARRIVE_DIST:
		global_position.x = target.x
		global_position.z = target.z
		walk_path.pop_front()
		if walk_path.is_empty():
			_walking = false
			if _served:
				# Finished waddling back to spawn — host despawns it
				# for every peer.
				if multiplayer.is_server():
					WorldSync.despawn_networked(self)
				return
			if _anim:
				if _anim.has_animation("Idle"):
					var idle := _anim.get_animation("Idle")
					idle.loop_mode = Animation.LOOP_LINEAR
					_anim.play("Idle", -1.0, 0.7)
				else:
					_anim.pause() # freeze mid-waddle; no idle clip in the model
		return
	var dir := to / dist
	global_position += dir * minf(WALK_SPEED * delta, dist)
	_snap_to_ground() # follow terrain — walks only adjust X/Z
	# Random waddle vocalizations — positional, each peer rolls its own.
	if randf() < delta * WADDLE_SFX_PER_SEC:
		play_waddle_pair()
	# Face travel direction (model forward is -Z by convention).
	var target_yaw := atan2(dir.x, dir.z) + PI + FACE_ADJUST
	rotation.y = lerp_angle(rotation.y, target_yaw, minf(delta * 8.0, 1.0))


func interact(player: Node) -> void:
	var p := player as Player
	if p == null or _served or _walking:
		return
	if not can_player_use(p):
		return
	if p.held_item == HeldItem.CUP_FILLED:
		var recipe: Dictionary = p.held_item_data.get("recipe", { })
		if recipe.get("fruit_type", "") == "lemon":
			_play_squish()
			_request_serve(p, recipe)
		# Wrong fruit: the duck ignores it entirely.
		return
	_play_squish()
	if _dialogue_used:
		_re_show_ask()
	else:
		_dialogue_used = true
		WorldSync.sync_call(self, "_mark_dialogue_used")
		_open_dialogue()


## Flags the one-time dialogue as spent on every peer — the first click can
## come from any player assigned to the stand.
func _mark_dialogue_used() -> void:
	_dialogue_used = true


## Repeat click: pop already happened, so just re-show the "got any grapes?"
## bubble (and replay the line) without freezing the player or requiring the
## response click. Auto-hides after a few seconds.
func _re_show_ask() -> void:
	_set_speech_text(ASK_LINE)
	_play_grapes_sound()
	WorldSync.sync_call(self, "_play_grapes_sound")
	_reshow_seq += 1
	var seq := _reshow_seq
	var wr: WeakRef = weakref(self)
	get_tree().create_timer(3.0).timeout.connect(
		func() -> void:
			var duck := wr.get_ref() as DuckVisitor
			if duck != null:
				duck.hide_reshow_ask(seq)
	)


## Timer callback for _re_show_ask — hides the re-shown ask bubble unless a
## newer re-show bumped the sequence or the real dialogue is somehow open.
func hide_reshow_ask(seq: int) -> void:
	if seq != _reshow_seq or _dialogue_open:
		return
	if _ui_panel != null:
		_ui_panel.visible = false
		_bubble_offscreen = false


## Duck asks in the NPC-style bubble, player is frozen, and the reply is
## a clickable button. All local — other peers aren't involved.
func _open_dialogue() -> void:
	if _dialogue_open:
		return
	_dialogue_open = true
	EventBus.duck_dialogue_open = true
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	_set_speech_text(ASK_LINE)
	_play_grapes_sound()
	# Nearby players hear the duck ask too — positional audio.
	WorldSync.sync_call(self, "_play_grapes_sound")
	if _response_button != null:
		_response_button.visible = true

## Waits for the quack that pairs with the squish to finish, then plays
## the voice line. Runs on every peer via the sync_call above.
func _play_grapes_sound() -> void:
	var quack := AudioManager.get_sfx_stream("duck_quack")
	if quack == null:
		play_grapes_line()
		return
	var wr: WeakRef = weakref(self)
	get_tree().create_timer(quack.get_length() / QUACK_PITCH).timeout.connect(
		func() -> void:
			var duck := wr.get_ref() as DuckVisitor
			if duck != null:
				duck.play_grapes_line()
	)


func play_grapes_line() -> void:
	# One take pitched up — no random variation.
	AudioManager.play_sfx("duck_grapes", global_position, -1.0, 0.0, GRAPES_PITCH)


func _close_dialogue() -> void:
	if not _dialogue_open:
		return
	_dialogue_open = false
	EventBus.duck_dialogue_open = false
	if not EventBus.esc_menu_open:
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	if _ui_panel != null:
		_ui_panel.visible = false
		_bubble_offscreen = false
	if _response_button != null:
		_response_button.visible = false


func _on_response_pressed() -> void:
	_close_dialogue()
	_show_order_sign()
	# Same sign on every other peer once anyone asks the duck.
	WorldSync.sync_call(self, "_show_order_sign")


func _show_order_sign() -> void:
	if _order_sprite != null:
		_order_sprite.visible = true


func _set_speech_text(text: String) -> void:
	if _ui_panel == null or _ui_label == null:
		return
	_ui_label.text = text
	var label_size := _ui_label.get_combined_minimum_size()
	var pad := Vector2(8, 4)
	_ui_panel.size = label_size + pad * 2
	_ui_label.position = pad
	_ui_label.size = label_size
	_ui_panel.visible = true


func _update_bubble_screen_pos() -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	# Anchor at the duck's vertical middle so the bubble reads as its
	# label rather than floating over its head.
	var bubble_pos := global_position + Vector3(0, 0.35, 0)
	if cam.is_position_behind(bubble_pos):
		_ui_panel.visible = false
		# Only hidden because the camera turned away — keep tracking so it
		# reappears (it used to stay hidden after a single frame offscreen).
		_bubble_offscreen = true
		return
	_ui_panel.visible = true
	_bubble_offscreen = false
	var screen_pos := cam.unproject_position(bubble_pos)
	var dist := cam.global_position.distance_to(bubble_pos)
	var ui_scale := clampf(4.0 / dist, 0.25, 1.3)
	_ui_panel.scale = Vector2(ui_scale, ui_scale)
	var panel_size := _ui_panel.size * ui_scale
	_ui_panel.position = screen_pos - panel_size * 0.5


## Quick squash-and-pop on interact — visual only. Paired with a quack,
## broadcast so nearby peers hear it on any click.
func _play_squish() -> void:
	_play_quack_sound()
	WorldSync.sync_call(self, "_play_quack_sound")
	if _model == null:
		return
	if _squish_tween != null and _squish_tween.is_valid():
		_squish_tween.kill()
	_squish_tween = create_tween()
	_squish_tween.tween_property(_model, "scale", _base_scale * Vector3(1.25, 0.7, 1.25), 0.08)
	_squish_tween.tween_property(_model, "scale", _base_scale, 0.35) \
		.set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)


func _play_quack_sound() -> void:
	AudioManager.play_sfx("duck_quack", global_position, -1.0, 0.05, QUACK_PITCH, 9.0)


func _request_serve(p: Player, recipe: Dictionary) -> void:
	if multiplayer.is_server():
		_host_serve(p.get_multiplayer_authority(), recipe)
		return
	# Optimistic consume like customer serving: the cup leaves the hand
	# now and _serve_result restores it if the host rejects the serve.
	_pending_recipe = recipe.duplicate(true)
	p.held_item_data["serve_pending"] = true
	p.inventory.clear_held()
	_rpc_request_serve.rpc_id(1, recipe)


@rpc("any_peer", "reliable")
func _rpc_request_serve(recipe: Dictionary) -> void:
	if not multiplayer.is_server():
		return
	_host_serve(multiplayer.get_remote_sender_id(), recipe)


func _host_serve(peer_id: int, recipe: Dictionary) -> void:
	var scene_root := get_tree().current_scene
	var player: Node = null
	if scene_root != null:
		player = scene_root.get_node_or_null("Players/%d" % peer_id)
	else:
		# Headless/test contexts have no current_scene — check tree root.
		player = get_tree().root.get_node_or_null("Players/%d" % peer_id)
	var accepted := false
	if (
		not _served
		and player != null
		and can_player_use(player)
		and recipe.get("fruit_type", "") == "lemon"
	):
		accepted = true
		_served = true
		WorldSync.broadcast_duck_buff(stand_owner)
		# sync_call only delivers to clients — run it locally on the host too.
		# The duck waddles back to spawn and the host despawns it on arrival.
		_play_leaving()
		WorldSync.sync_call(self, "_play_leaving")
	if peer_id == multiplayer.get_unique_id():
		# rpc_id to self is not allowed under "authority" mode.
		_serve_result(accepted)
	else:
		_serve_result.rpc_id(peer_id, accepted)


@rpc("authority", "reliable")
func _serve_result(accepted: bool) -> void:
	var p := WorldSync.get_local_player() as Player
	if p == null:
		return
	p.held_item_data.erase("serve_pending")
	if accepted:
		if p.held_item == HeldItem.CUP_FILLED:
			p.inventory.clear_held()
	elif p.held_item == HeldItem.NONE and not _pending_recipe.is_empty():
		# Restore with a hand mesh — without one the returned cup was
		# invisible in the player's hand.
		var cup_color: Color = _pending_recipe.get("color", Color(0.0, 0.0, 0.0, -1.0))
		p.inventory.set_held(
			HeldItem.CUP_FILLED,
			{ "recipe": _pending_recipe },
			Cup.make_hand_mesh(true, cup_color),
		)
	_pending_recipe = { }


## Broadcast by the host on a successful serve — runs on every peer so
## the leaving line is visible for the despawn delay.
func _play_leaving() -> void:
	_served = true
	# If this client's dialogue is still open, release the player — the
	# ask bubble gets replaced by the leaving line below.
	if _dialogue_open:
		_dialogue_open = false
		EventBus.duck_dialogue_open = false
		if not EventBus.esc_menu_open:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	if _response_button != null:
		_response_button.visible = false
	if _order_sprite != null:
		_order_sprite.visible = false
	_set_speech_text(LEAVING_LINE)
	# Let the line land, then waddle back along the reversed route to
	# DuckSpawn. Runs on every peer — same stored path, same result.
	var wr: WeakRef = weakref(self)
	get_tree().create_timer(1.0).timeout.connect(func() -> void:
		var duck := wr.get_ref() as DuckVisitor
		if duck != null:
			duck.start_return_walk()
	)


## Builds the reversed route (… → waypoint → spawn) and resumes the
## waddle. The host despawns the duck when the path empties.
func start_return_walk() -> void:
	var back: Array = _forward_path.duplicate()
	if not back.is_empty():
		back.pop_back() # last waypoint is where the duck already stands
		back.reverse()
	back.push_back(_spawn_pos)
	walk_path = back
	_walking = true
	if _ui_panel != null:
		_ui_panel.visible = false # "I'll pass" hides once it starts leaving
		_bubble_offscreen = false
	if _anim and _anim.has_animation("Waddle"):
		_anim.play("Waddle", -1.0, 2.0)
	# The one mandatory waddle — half a second into the walk home.
	var wr: WeakRef = weakref(self)
	get_tree().create_timer(0.5).timeout.connect(func() -> void:
		var duck := wr.get_ref() as DuckVisitor
		if duck != null:
			duck.play_waddle_pair()
	)


## waddle1 followed by waddle2 at the SAME rolled pitch — waddle2 cuts
## in 0.15s before waddle1 ends so it doesn't wait for dead air, but
## doesn't stack audibly. Ignored while a pair is already playing.
func play_waddle_pair() -> void:
	if _waddle_sfx_busy:
		return
	var first := AudioManager.get_sfx_stream("duck_waddle_1")
	if first == null:
		return
	var pitch := randf_range(WADDLE_PITCH - 0.08, WADDLE_PITCH + 0.08)
	AudioManager.play_sfx("duck_waddle_1", global_position, -1.0, 0.0, pitch)
	_waddle_sfx_busy = true
	var first_len := first.get_length() / pitch
	var second := AudioManager.get_sfx_stream("duck_waddle_2")
	var second_len := second.get_length() / pitch if second != null else 0.0
	var wr: WeakRef = weakref(self)
	get_tree().create_timer(maxf(first_len - 0.15, 0.0)).timeout.connect(
		func() -> void:
			var duck := wr.get_ref() as DuckVisitor
			if duck != null:
				duck.play_waddle_two(pitch)
	)
	get_tree().create_timer(first_len + second_len).timeout.connect(
		func() -> void:
			var duck := wr.get_ref() as DuckVisitor
			if duck != null:
				duck.release_waddle_sfx()
	)


func play_waddle_two(pitch: float) -> void:
	AudioManager.play_sfx("duck_waddle_2", global_position, -1.0, 0.0, pitch)


func release_waddle_sfx() -> void:
	_waddle_sfx_busy = false


func _exit_tree() -> void:
	# Despawned mid-dialogue (day end) — don't leave the player frozen
	# with a released cursor.
	if _dialogue_open:
		_dialogue_open = false
		EventBus.duck_dialogue_open = false
		if not EventBus.esc_menu_open:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func get_hint(player: Node) -> String:
	var p := player as Player
	if p == null or _served or _walking or _dialogue_open:
		return ""
	if p.held_item == HeldItem.CUP_FILLED:
		return "Duck | LMB: offer lemonade"
	return "Duck | LMB: talk"


func set_highlight(on: bool) -> void:
	_clear_highlight_outlines()
	if on:
		_apply_outline(self, true)
