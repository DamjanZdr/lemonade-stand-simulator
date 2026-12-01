extends Node
## Simple file logger + in-memory buffer. Writes to user://game_log.txt so
## we can see output even when running outside the editor. Also keeps a
## rolling buffer of recent log lines and emits a signal so the in-game
## DebugConsolePanel can display them live.

signal log_added(msg: String)

const MAX_BUFFER: int = 200

var _buffer: Array[String] = []
var _last_frame_usec: int = 0
var _last_post_draw_usec: int = 0
var _trace_stalls: bool = false


## Worst frame hitches this session (memory only — never file-spammed).
## Each entry: {ms: float, mark: String}.
var _worst_stalls: Array = []
## FPS tracking: cumulative average + worst 1s low.
var _fps_frames: int = 0
var _fps_time: float = 0.0
var _fps_worst_low: float = 999.0
var _fps_low_frames: int = 0
var _fps_low_time: float = 0.0
## True when the previous session's sentinel survived — i.e. it ended
## without a clean shutdown (crash, kill, power loss).
var prev_session_crashed: bool = false
const CRASH_SENTINEL := "user://session_alive"


func _ready() -> void:
	# Crash detection: the sentinel is written at startup and removed on
	# clean shutdown. Surviving = previous session died mid-run.
	if FileAccess.file_exists(CRASH_SENTINEL):
		prev_session_crashed = true
		_write("[GameLog] WARNING: previous session did not exit cleanly (crash or kill)")
	var f := FileAccess.open(CRASH_SENTINEL, FileAccess.WRITE)
	if f:
		f.store_string(str(Time.get_unix_time_from_system()))
		f.close()
	set_process(true)
	_write("=== GameLog started at %s ===" % str(Time.get_datetime_dict_from_system()))
	# Performance instrumentation from the frame-hitch investigation —
	# dormant by default. Opt in per-run with --diagnose-stalls when a
	# hitch report ever needs fresh data.
	_trace_stalls = "--diagnose-stalls" in OS.get_cmdline_user_args()
	set_process(_trace_stalls)
	if _trace_stalls:
		RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
		RenderingServer.frame_post_draw.connect(_record_post_draw)
		self.log("[STALL] diagnostics enabled; GPU timings may lag behind the reported frame")


func _record_post_draw() -> void:
	_last_post_draw_usec = Time.get_ticks_usec()


func _exit_tree() -> void:
	# Clean shutdown — clear the sentinel. Crashes never reach this.
	if FileAccess.file_exists(CRASH_SENTINEL):
		DirAccess.remove_absolute(CRASH_SENTINEL)


func _process(_delta: float) -> void:
	var now := Time.get_ticks_usec()
	var elapsed := now - _last_frame_usec if _last_frame_usec > 0 else 0
	_last_frame_usec = now
	# Rolling FPS stats — cheap, always on.
	if elapsed > 0:
		_fps_time += elapsed / 1000000.0
		_fps_frames += 1
		_fps_low_time += elapsed / 1000000.0
		_fps_low_frames += 1
		if _fps_low_time >= 1.0:
			_fps_worst_low = minf(_fps_worst_low, _fps_low_frames / _fps_low_time)
			_fps_low_time = 0.0
			_fps_low_frames = 0
	# Hitch ring: worst 5 frames over 100ms, tagged with the last mark.
	var elapsed_ms := elapsed / 1000.0
	if elapsed_ms > 100.0 and _last_frame_usec > 0:
		if _worst_stalls.size() < 5 or elapsed_ms > _worst_stalls[-1]["ms"]:
			_worst_stalls.append({"ms": elapsed_ms, "mark": _last_mark_label})
			_worst_stalls.sort_custom(func(a, b): return a["ms"] > b["ms"])
			if _worst_stalls.size() > 5:
				_worst_stalls.resize(5)
	if not _trace_stalls or elapsed < 250000:
		return
	var viewport_rid := get_viewport().get_viewport_rid()
	self.log(
		(
			"[STALL] frame=%.1fms process=%.1fms physics=%.1fms "
			+ "render_cpu=%.1fms render_gpu=%.1fms since_post_draw=%.1fms "
			+ "mark=%s mark_age=%dms nodes=%d"
		)
		% [
			elapsed / 1000.0,
			Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0,
			Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS) * 1000.0,
			RenderingServer.viewport_get_measured_render_time_cpu(viewport_rid),
			RenderingServer.viewport_get_measured_render_time_gpu(viewport_rid),
			(now - _last_post_draw_usec) / 1000.0 if _last_post_draw_usec > 0 else -1.0,
			_last_mark_label,
			Time.get_ticks_msec() - _last_mark,
			get_tree().get_node_count(),
		]
	)


func _write(msg: String) -> void:
	var path := "user://game_log.txt"
	var file := FileAccess.open(path, FileAccess.READ_WRITE)
	if file == null:
		file = FileAccess.open(path, FileAccess.WRITE)
	if file:
		file.seek_end()
		file.store_line(msg)
		file.close()
	_buffer.append(msg)
	if _buffer.size() > MAX_BUFFER:
		_buffer.pop_front()
	log_added.emit(msg)


## Public log method for other scripts to use.
func log(msg: String) -> void:
	_write(msg)
	print(msg)


var _marks: Dictionary = { }
var _last_mark: int = 0
var _last_mark_label: String = ""


## Breadcrumb marker for diagnostics — records the time since the
## previous mark under a rolling label. Silent (no file write) so hot
## paths can call it freely; used by the spike-dump tooling.
func mark(label: String) -> void:
	var now := Time.get_ticks_msec()
	_marks[label] = now
	_last_mark = now
	_last_mark_label = label


## Log how long a measured section took. t0 is a Time.get_ticks_usec()
## snapshot taken by the caller before the work ran.
func time_log(label: String, t0: int) -> void:
	if not _trace_stalls:
		return
	var elapsed_us := Time.get_ticks_usec() - t0
	_write("[time] %s: %.1fms" % [label, elapsed_us / 1000.0])


## Noise prefixes excluded from bug-report tails — they crowd out signal.
const REPORT_NOISE := ["[Analytics]", "[Warmup]", "[Player] _enter_tree", "[Player] _ready", "[Player] PositionSync", "[SAVE-DIAG]", "[time]"]


## Structured snapshot for bug reports: crash flag, fps, worst hitches,
## then a noise-filtered tail of recent events. Budgeted to fit Discord's
## 1024-char field limit with margin for the code fence.
func get_report_text(budget: int = 920) -> String:
	var lines: Array[String] = []
	if prev_session_crashed:
		lines.append("!! PREVIOUS SESSION CRASHED OR WAS KILLED")
	if _fps_frames > 0 and _fps_time > 0.0:
		var avg := _fps_frames / _fps_time
		var low := _fps_worst_low if _fps_worst_low < 999.0 else avg
		lines.append("FPS avg %.0f | worst 1s low %.0f" % [avg, low])
	for stall in _worst_stalls:
		lines.append(
			"hitch %.0fms (last action: %s)" % [stall["ms"], stall["mark"] if stall["mark"] != "" else "?"]
		)
	# Recent events, noise-filtered, newest last.
	var events: Array[String] = []
	for line in _buffer:
		var noisy := false
		for prefix in REPORT_NOISE:
			if line.begins_with(prefix):
				noisy = true
				break
		if not noisy:
			events.append(line)
	var out := "
".join(lines)
	for i in range(events.size() - 1, -1, -1):
		var candidate := out + "
" + events[i] if out != "" else events[i]
		if candidate.length() > budget:
			break
		out = candidate
	return out


## Get all buffered log lines as a single string.
func get_buffer_text() -> String:
	return "\n".join(_buffer)


## Copy the full buffer to the OS clipboard.
func copy_to_clipboard() -> void:
	DisplayServer.clipboard_set(get_buffer_text())


## Clear the buffer and the log file.
func clear() -> void:
	_buffer.clear()
	var path := "user://game_log.txt"
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file:
		file.store_string("")
		file.close()
