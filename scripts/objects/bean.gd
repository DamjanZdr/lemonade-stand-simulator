extends Interactable
## Joke prop — Y-rotates toward the local player every frame, hovers above
## its pedestal, and answers clicks with a push-down pop plus a random
## "whats up gamers" voice line (never the same one twice in a row).

const LINE := "whats up gamers"
const WOW_LINE := "Wow, that was really cool!"
const SFX_COUNT := 7
## Per-take volume offsets so all seven land at the same loudness — the
## exports ranged -18.7 to -12.6 LUFS; these gains pull each to the
## -15.0 LUFS median (measured via ffmpeg loudnorm). Re-measure and update
## if the clips are ever re-exported.
const _SFX_DB: Array[float] = [3.7, 0.0, 1.5, 0.3, -1.3, -2.4, -0.4]
## Overall trim for the voice line — the normalized-to-each-other takes
## still landed loud relative to everything else on the desk.
const _SFX_MASTER_DB := -6.0

var _bob_base_y: float = 0.0
var _bob_time: float = 0.0
var _bob_phase_a: float = 0.0
var _bob_phase_b: float = 0.0
## Parent scale compensation — Bean sits under BeanPlatform (scale ~0.1),
## so local position deltas need boosting to read as world-space motion.
var _bob_scale_mul: float = 1.0
## Push-down offset applied on top of the hover bob during the pop tween.
var _dip: float = 0.0
## Horizontal shove offset (local XZ) during the pop tween — the bean gets
## pushed away along the clicking player's facing, then springs back.
var _push := Vector2.ZERO
var _base_x: float = 0.0
var _base_z: float = 0.0

var _pop_tween: Tween = null
var _last_sfx_idx: int = -1
var _ui_layer: CanvasLayer = null
var _ui_panel: Panel = null
var _ui_label: Label = null
var _reshow_seq: int = 0
var _body: StaticBody3D = null


func _ready() -> void:
	_fix_sunglasses_materials()
	_bob_base_y = position.y
	var parent := get_parent() as Node3D
	if parent != null:
		_bob_scale_mul = 1.0 / maxf(parent.global_transform.basis.get_scale().y, 0.001)
	# Per-instance random phases so the float never syncs to a fixed rhythm.
	_bob_phase_a = randf() * TAU
	_bob_phase_b = randf() * TAU
	_base_x = position.x
	_base_z = position.z
	_build_collision()
	_build_bubble_ui()
	_build_count_label()


func _process(delta: float) -> void:
	# Gentle hover: two slow sine layers at non-harmonic frequencies.
	# Bean is a child of BeanPlatform, so this stays relative to the
	# pedestal — it levitates above it rather than moving with it.
	_bob_time += delta
	var bob := (
		sin(_bob_time * 1.4 + _bob_phase_a) * 0.014
		+ sin(_bob_time * 2.3 + _bob_phase_b) * 0.007
	)
	position.y = _bob_base_y + bob * _bob_scale_mul + _dip
	position.x = _base_x + _push.x
	position.z = _base_z + _push.y
	# The collider is top_level — keep it glued to the bean's bob/dip/shove.
	if _body != null:
		_body.global_position = global_position
	if _count_label != null:
		_count_label.global_position = global_position + Vector3(0, 0.22, 0)
	# Face the NEAREST player, not the local one — the rotation is computed
	# per-peer but the input (synced positions) is the same everywhere, so
	# all peers watch it look at the same person instead of at themselves.
	var p := _nearest_player()
	if p == null:
		return
	var to := p.global_position - global_position
	to.y = 0.0
	if to.length_squared() < 0.001:
		return
	# rotation.y is LOCAL — subtract the parent's world yaw so the facing
	# is correct under a rotated desk (each stand's desk yaw differs).
	var parent_yaw := 0.0
	var par := get_parent() as Node3D
	if par != null:
		parent_yaw = par.global_transform.basis.get_euler().y
	rotation.y = lerp_angle(rotation.y, atan2(to.x, to.z) - parent_yaw, 0.08)
	if _ui_panel != null and _ui_panel.visible:
		_update_bubble_screen_pos()


func _nearest_player() -> Node3D:
	var nearest: Node3D = null
	var best := INF
	for pl in get_tree().get_nodes_in_group("player"):
		var p3 := pl as Node3D
		if p3 == null or not p3.is_inside_tree():
			continue
		var d := p3.global_position.distance_squared_to(global_position)
		if d < best:
			best = d
			nearest = p3
	return nearest


## Shared click counter — replicated to every peer through the same
## sync_call path as the pop. Each replicated click carries the sender's
## absolute total and receivers take max(local + 1, sender), which commutes
## under simultaneous clicks AND self-heals late joiners on the next click.
var _count: int = 0
var _count_label: Label3D = null


func get_hint(player: Node) -> String:
	if not can_player_use(player):
		return ""
	return tr("Bean | LMB: talk")


func interact(player: Node) -> void:
	if not can_player_use(player):
		return
	# Shove direction: knocked back away from the clicker (player → bean).
	var dir := Vector2(0.0, 1.0)
	var p := player as Node3D
	if p != null:
		var away := global_position - p.global_position
		away.y = 0.0
		if away.length_squared() > 0.001:
			away = away.normalized()
			dir = Vector2(away.x, away.z)
	# _push moves position.x/z in the platform's LOCAL frame — convert the
	# world-space direction through the parent basis or it pushes sideways.
	var par := get_parent() as Node3D
	if par != null:
		var local := par.global_transform.basis.inverse() * Vector3(dir.x, 0.0, dir.y)
		local.y = 0.0
		if local.length_squared() > 0.001:
			local = local.normalized()
			dir = Vector2(local.x, local.z)
	_pop_effects(dir.x, dir.y)
	# Same gag for every other peer — sound, dip, and bubble included.
	# Include our post-increment count — receivers take max(theirs, ours)
	# so late joiners and any lost-click drift self-heal on the next click.
	WorldSync.sync_call(self, "_pop_effects", [dir.x, dir.y, _count])


## Squash + push-down + shove, speech bubble, random voice line. Called
## locally on the clicking peer and via sync_call on the others.
func _pop_effects(dir_x: float = 0.0, dir_z: float = 1.0, sender_count: int = -1) -> void:
	if sender_count >= 0:
		# Replicated click: the +1 counts the click itself, the sender's
		# total heals any drift (late join, lost packet). Increments and
		# the max both commute, so simultaneous clicks still land exact.
		_count = maxi(_count + 1, sender_count)
	else:
		_count += 1
	_update_count_label()
	if _count % 100 == 0:
		# Milestone click — a random-ish wow instead of the voice line.
		# Deterministic pick (derived from the count) so every peer hears
		# the same clip without extra replication.
		var wow_idx := int(_count / 100 - 1) % 4
		AudioManager.play_sfx("wow%d" % (wow_idx + 1), global_position, -1.0, 0.05)
	else:
		_play_gamers_sfx()
	AudioManager.play_sfx("bean_squeak", global_position, -1.0, 0.08)
	_show_bubble(WOW_LINE if _count % 100 == 0 else LINE)
	if _pop_tween != null and _pop_tween.is_valid():
		_pop_tween.kill()
	_dip = 0.0
	_push = Vector2.ZERO
	scale = Vector3.ONE
	# Everything below is in LOCAL units — the bean is a child of the
	# pedestal, so the pop plays out relative to the platform surface
	# (top at local y ≈ 0.1) and never sinks through it. With the 0.6
	# squash the capsule's bottom lands right on the platform top.
	var push := Vector2(dir_x, dir_z) * 0.7
	_pop_tween = create_tween()
	# Down fast like it was pushed. parallel() chains the next tweener onto
	# the previous one — a bare set_parallel() would run ALL tweeners at
	# once and cancel the dip against the spring-back.
	_pop_tween.tween_property(self, "_dip", -0.6, 0.1)
	_pop_tween.parallel().tween_property(self, "scale", Vector3(1.2, 0.6, 1.2), 0.1)
	_pop_tween.parallel().tween_property(self, "_push", push, 0.14)
	# Un-squash and rise first — only ~35% of the shove slides back during
	# this phase so the push-back stays readable.
	_pop_tween.tween_property(self, "scale", Vector3.ONE, 0.4) \
		.set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	_pop_tween.parallel().tween_property(self, "_dip", 0.0, 0.4) \
		.set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	_pop_tween.parallel().tween_property(self, "_push", push * 0.35, 0.4) \
		.set_ease(Tween.EASE_OUT)
	# Remaining forward drift after the pop is back up — this is what makes
	# the shove actually feel like a knock instead of a wobble.
	_pop_tween.tween_property(self, "_push", Vector2.ZERO, 0.35) \
		.set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)


func _play_gamers_sfx() -> void:
	var idx := randi() % SFX_COUNT
	if idx == _last_sfx_idx:
		idx = (idx + 1) % SFX_COUNT
	_last_sfx_idx = idx
	AudioManager.play_sfx(
		"bean_gamers_%d" % (idx + 1), global_position, -1.0, 0.05, 1.0, _SFX_DB[idx] + _SFX_MASTER_DB
	)


## The raycast needs a real collider in the Bean's ancestor chain to find
## this Interactable. top_level + world-baked capsule dims keep the body's
## scale uniform — Jolt can't non-uniformly scale capsules (the desk +
## platform chain would warn every frame), so we detach it from all parent
## scaling and just follow the bean's position each frame.
func _build_collision() -> void:
	_body = StaticBody3D.new()
	_body.name = "Body"
	_body.top_level = true
	add_child(_body)
	var ws := global_transform.basis.get_scale()
	var shape := CollisionShape3D.new()
	var capsule := CapsuleShape3D.new()
	capsule.radius = 0.55 * ws.x
	capsule.height = 2.4 * ws.y
	shape.shape = capsule
	_body.add_child(shape)
	_body.global_position = global_position


func _build_bubble_ui() -> void:
	_ui_layer = CanvasLayer.new()
	_ui_layer.name = "BeanBubbleLayer"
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


func _show_bubble(text: String = LINE) -> void:
	if _ui_panel == null or _ui_label == null:
		return
	_ui_label.text = tr(text)
	var label_size := _ui_label.get_combined_minimum_size()
	var pad := Vector2(8, 4)
	_ui_panel.size = label_size + pad * 2
	_ui_label.position = pad
	_ui_label.size = label_size
	_ui_panel.visible = true
	_update_bubble_screen_pos()
	_reshow_seq += 1
	var seq := _reshow_seq
	var wr: WeakRef = weakref(self)
	get_tree().create_timer(3.0).timeout.connect(
		func() -> void:
			var bean: Node = wr.get_ref()
			if bean != null:
				bean.hide_bubble(seq)
	)


## Timer callback — hides the bubble unless a newer pop bumped the
## sequence, so rapid clicks keep it on screen. Public: invoked through a
## WeakRef from the timer lambda, which lints as outside access.
func hide_bubble(seq: int) -> void:
	if seq != _reshow_seq:
		return
	if _ui_panel != null:
		_ui_panel.visible = false


func _update_bubble_screen_pos() -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null or _ui_panel == null:
		return
	var bubble_pos := global_position + Vector3(0, -0.08, 0)
	if cam.is_position_behind(bubble_pos):
		_ui_panel.visible = false
		return
	_ui_panel.visible = true
	var screen_pos := cam.unproject_position(bubble_pos)
	var dist := cam.global_position.distance_to(bubble_pos)
	var ui_scale := clampf(4.0 / dist, 0.25, 1.3)
	_ui_panel.scale = Vector2(ui_scale, ui_scale)
	var panel_size := _ui_panel.size * ui_scale
	_ui_panel.position = screen_pos - panel_size * 0.5


## Floating 3D counter above the bean. top_level + repositioned per frame
## (same pattern as the collider) because the pedestal chain is scaled
## ~0.1 — inheriting would shrink the digits to nothing.
func _build_count_label() -> void:
	_count_label = Label3D.new()
	# Opt out of the global label_style always-on-top pass BEFORE entering
	# the tree (the style is applied on node_added) — this counter is a
	# physical desk ornament, it shouldn't be visible through walls.
	_count_label.set_meta("no_depth_override", true)
	_count_label.name = "CountLabel"
	_count_label.top_level = true
	_count_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_count_label.text = "0"
	_count_label.font_size = 32
	_count_label.pixel_size = 0.002
	_count_label.modulate = Color(1, 0.9, 0.3, 1)
	_count_label.outline_size = 0
	add_child(_count_label)
	_count_label.global_position = global_position + Vector3(0, 0.22, 0)


func _update_count_label() -> void:
	if _count_label != null:
		_count_label.text = str(_count)


## The sunglasses GLB ships a near-mirror black (roughness ~0.008) that
## reflects the green environment instead of reading as black. Flatten the
## materials so the glasses look like the meme's solid pixels.
func _fix_sunglasses_materials() -> void:
	var scene := get_node_or_null("Sketchfab_Scene")
	if scene == null:
		return
	for node in scene.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		if mi == null or mi.mesh == null:
			continue
		for i in mi.mesh.get_surface_count():
			var src := mi.get_active_material(i)
			if src == null:
				continue
			var mat := src.duplicate() as StandardMaterial3D
			if mat == null:
				continue
			# Flat meme pixels — unshaded + forced albedo so nothing in the
			# environment (ambient bounce, GI, fog) can tint them.
			mat.metallic_specular = 0.0
			mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
			match mat.resource_name:
				"black":
					mat.albedo_color = Color(0.02, 0.02, 0.02)
				"white":
					mat.albedo_color = Color(0.95, 0.95, 0.95)
			mi.set_surface_override_material(i, mat)

