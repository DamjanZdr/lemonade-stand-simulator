extends Node
## Steam multiplayer initialization, lobby management, and peer connection.
##
## Autoload singleton that handles:
## - Steam API initialization (app ID from steam_appid.txt, SteamAppID env, or 480)
## - Lobby creation (host) and joining (client)
## - SteamMultiplayerPeer setup for P2P connections
## - Connection state tracking and signals

signal lobby_created(lobby_id: int)
signal lobby_joined(lobby_id: int)
signal lobby_invite_received(lobby_id: int, friend_name: String)
signal connection_failed(reason: String)
signal peer_connected(peer_id: int)
signal peer_disconnected(peer_id: int)
signal server_connected()
signal server_disconnected()
signal lobby_list_received(lobbies: Array)
## A join was requested (Steam invite/overlay) while already in a lobby or
## game. main.gd leaves the current session, then joins pending_join_lobby_id.
signal switch_lobby_requested(target_lobby_id: int)

## Lobby to join once the current session has been left (see join_game).
var pending_join_lobby_id: int = 0

## The Steam app ID. 480 = Valve's Spacewar (test app).
var steam_app_id: int = 480

var steam_id: int = 0
var lobby_id: int = 0
var is_host: bool = false
var connected: bool = false

## Max seconds to wait for a lobby_created/lobby_joined callback before
## treating the call as swallowed (unlicensed appid, dead Steam backend).
const LOBBY_CALL_TIMEOUT := 15.0

var _steam_initialized: bool = false
var _pending_lobby_call: bool = false
var _lobby_call_gen: int = 0


func _ready() -> void:
	steam_app_id = _load_steam_app_id()
	_initialize_steam()
	_connect_signals()


func _process(_delta: float) -> void:
	if _steam_initialized:
		Steam.run_callbacks()


func _exit_tree() -> void:
	# Clean teardown so the process actually exits. Without steamShutdown()
	# the Steam API worker thread keeps the exe alive after the window
	# closes — Steam then shows "Running" and its Stop can't kill it.
	var t0 := Time.get_ticks_msec()
	if lobby_id != 0:
		Steam.leaveLobby(lobby_id)
		lobby_id = 0
	GameLog.log("[Quit] teardown: leaveLobby %dms" % (Time.get_ticks_msec() - t0))
	var t1 := Time.get_ticks_msec()
	if multiplayer != null and multiplayer.multiplayer_peer != null:
		multiplayer.multiplayer_peer.close()
	GameLog.log("[Quit] teardown: peer close %dms" % (Time.get_ticks_msec() - t1))
	var t2 := Time.get_ticks_msec()
	if _steam_initialized:
		Steam.steamShutdown()
		_steam_initialized = false
	GameLog.log("[Quit] teardown: steamShutdown %dms" % (Time.get_ticks_msec() - t2))


## Pick the Steam app ID at runtime: SteamAppId/SteamAppID environment variable
## takes priority (set when launched through Steam), then steam_appid.txt for
## local development, then 480 as a last resort.
func _load_steam_app_id() -> int:
	for env_name in ["SteamAppId", "SteamAppID"]:
		var env: String = OS.get_environment(env_name)
		if env.is_valid_int():
			return int(env)
	var file := FileAccess.open("res://steam_appid.txt", FileAccess.READ)
	if file:
		var txt := file.get_as_text().strip_edges()
		if txt.is_valid_int():
			return int(txt)
	push_warning(
		"[NetworkManager] No SteamAppId env or steam_appid.txt found; "
		+ "falling back to Spacewar (480). This will NOT work on your Steam page."
	)
	return 480


func _initialize_steam() -> void:
	var response: Dictionary = Steam.steamInitEx(steam_app_id, true)
	print("[NetworkManager] Steam init response: ", response)
	var status: int = response.get("status", 1)
	if status != 0:
		push_warning(
			"[NetworkManager] Steam init failed (status=%d): %s"
			% [status, response.get("verbal", "")]
		)
		# Retry on next frame — Steam client may not be fully ready.
		call_deferred("_retry_steam_init")
		return
	_steam_initialized = true
	steam_id = Steam.getSteamID()
	print("[NetworkManager] Steam ID: ", steam_id)
	print("[NetworkManager] Persona: ", Steam.getPersonaName())
	_check_duck_dlc()


## Query Steam for the supporter-DLC entitlement and store the result
## on GameState. Peers later report this flag to the host via
## WorldSync.report_duck_dlc() so the host can decide per-stand
## eligibility. Editor/headless runs get the duck for free so the
## feature can be tested without Steam entitlements.
func _check_duck_dlc() -> void:
	if OS.has_feature("editor"):
		GameState.has_duck_dlc = true # default already; keep for clarity
		return
	var owned := false
	# Method name differs across GodotSteam builds — try the known ones.
	# This build's binding is "isDLCInstalled" (verified against the
	# template binary); the others cover alternate spellings.
	for method in ["isDLCInstalled", "isDlcInstalled", "bIsDlcInstalled", "apps_b_is_dlc_installed"]:
		if Steam.has_method(method):
			var res = Steam.call(method, GameState.DUCK_DLC_APP_ID)
			if res is Dictionary:
				owned = bool(res.get("ret", res.get("installed", false)))
			elif res is bool:
				owned = res
			if owned:
				break
	GameState.has_duck_dlc = owned
	print("[NetworkManager] Duck DLC owned: ", owned)


## Retry Steam initialization after a short delay. The Steam client
## may not be fully ready when the game first starts.
func _retry_steam_init() -> void:
	if _steam_initialized:
		return
	# Wait a bit before retrying to give Steam time to initialize.
	await get_tree().create_timer(1.0).timeout
	var response: Dictionary = Steam.steamInitEx(steam_app_id, true)
	print("[NetworkManager] Steam retry init response: ", response)
	var status: int = response.get("status", 1)
	if status == 0:
		_steam_initialized = true
		steam_id = Steam.getSteamID()
		print("[NetworkManager] Steam ID: ", steam_id)
		print("[NetworkManager] Persona: ", Steam.getPersonaName())
		_check_duck_dlc()
	else:
		push_warning("[NetworkManager] Steam retry failed (status=%d)" % status)


func _connect_signals() -> void:
	# Steam lobby signals
	Steam.lobby_created.connect(_on_lobby_created)
	Steam.lobby_joined.connect(_on_lobby_joined)
	Steam.join_requested.connect(_on_join_requested)
	Steam.lobby_invite.connect(_on_lobby_invite)
	Steam.lobby_match_list.connect(_on_lobby_match_list)
	# Multiplayer peer signals
	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	multiplayer.connected_to_server.connect(_on_connected_to_server)
	multiplayer.connection_failed.connect(_on_connection_failed)
	multiplayer.server_disconnected.connect(_on_server_disconnected)

# --- Public API ---


func is_steam_initialized() -> bool:
	return _steam_initialized


## Create a lobby and start hosting.
func host_game() -> void:
	if not _steam_initialized:
		if OS.has_feature("editor"):
			_host_offline_editor_session()
			return
		push_warning("[NetworkManager] Cannot host: Steam not initialized")
		connection_failed.emit(
			"Steam is not initialized. Please restart the game with Steam running."
		)
		return
	is_host = true
	print("[NetworkManager] Creating lobby...")
	Steam.createLobby(Steam.LOBBY_TYPE_PUBLIC, 4)
	_watch_lobby_call("host")


## Watchdog: some app/license states swallow lobby calls entirely (the
## callback never arrives — e.g. running under the playtest app ID without
## a license). If nothing comes back in time, fail gracefully instead of
## leaving the caller waiting on a signal that never fires.
func _watch_lobby_call(op: String) -> void:
	_pending_lobby_call = true
	# Generation token: a newer lobby call (e.g. a quick host → leave → join)
	# must not be failed by the timer an older call armed.
	_lobby_call_gen += 1
	var gen := _lobby_call_gen
	await get_tree().create_timer(LOBBY_CALL_TIMEOUT).timeout
	if not _pending_lobby_call or gen != _lobby_call_gen:
		return
	_pending_lobby_call = false
	push_warning("[NetworkManager] Lobby %s call timed out — Steam never responded" % op)
	_lobby_call_failed(op, "Lobby %s timed out — Steam did not respond." % op)


func _lobby_call_failed(op: String, msg: String) -> void:
	is_host = false
	connected = false
	if op == "host" and OS.has_feature("editor"):
		GameLog.log("[NetworkManager] %s; falling back to offline editor session" % msg)
		_host_offline_editor_session()
	else:
		connection_failed.emit(msg)


func _host_offline_editor_session() -> void:
	is_host = true
	connected = true
	lobby_id = 0
	multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
	GameLog.log("[NetworkManager] Steam unavailable; hosting editor-only offline session")
	lobby_created.emit(lobby_id)


## Join a lobby by its ID.
func join_game(target_lobby_id: int) -> void:
	if not _steam_initialized:
		push_warning("[NetworkManager] Cannot join: Steam not initialized")
		connection_failed.emit(
			"Steam is not initialized. Please restart the game with Steam running."
		)
		return
	if connected:
		if target_lobby_id == lobby_id:
			print("[NetworkManager] Already in lobby %s, ignoring join request" % target_lobby_id)
			return
		# Lobby or in-game (solo games are connected too): the current session
		# must be torn down first, which only main.gd can do cleanly.
		print("[NetworkManager] Already connected; switching to lobby ", target_lobby_id)
		pending_join_lobby_id = target_lobby_id
		switch_lobby_requested.emit(target_lobby_id)
		return
	is_host = false
	print("[NetworkManager] Joining lobby: ", target_lobby_id)
	Steam.joinLobby(target_lobby_id)
	_watch_lobby_call("join")


## Invite a friend via Steam overlay.
func invite_friend() -> void:
	if lobby_id == 0:
		print("[NetworkManager] No lobby to invite to")
		return
	Steam.activateGameOverlayInviteDialog(lobby_id)


## Search for lobbies created by this game. Filters by the "game" lobby
## data key so we only show Lemonade Stand lobbies, not random SpaceWar
## test lobbies. Results come back via lobby_list_received signal.
func search_lobbies() -> void:
	print("[NetworkManager] Searching for lobbies...")
	Steam.addRequestLobbyListStringFilter("game", "lemonade_stand", Steam.LOBBY_COMPARISON_EQUAL)
	Steam.addRequestLobbyListResultCountFilter(20)
	Steam.requestLobbyList()


func _on_lobby_match_list(lobbies: Array) -> void:
	print("[NetworkManager] Found %d lobbies" % lobbies.size())
	var results: Array = []
	for lobby_id in lobbies:
		var name: String = Steam.getLobbyData(lobby_id, "name")
		var host_name: String = Steam.getLobbyData(lobby_id, "host_name")
		var member_count: int = Steam.getNumLobbyMembers(lobby_id)
		results.append(
			{ "id": lobby_id, "name": name, "host_name": host_name, "member_count": member_count }
		)
	lobby_list_received.emit(results)


## Disconnect and clean up.
func leave_game() -> void:
	if lobby_id != 0:
		Steam.leaveLobby(lobby_id)
	lobby_id = 0
	is_host = false
	connected = false
	_pending_lobby_call = false
	multiplayer.multiplayer_peer = null
	print("[NetworkManager] Left game")

# --- Steam callbacks ---


func _on_lobby_created(connect: int, this_lobby_id: int) -> void:
	_pending_lobby_call = false
	if connect != 1:
		print("[NetworkManager] Lobby creation failed: ", connect)
		_lobby_call_failed("host", "Lobby creation failed (code: %d)" % connect)
		return
	lobby_id = this_lobby_id
	print("[NetworkManager] Lobby created: ", lobby_id)
	Steam.setLobbyData(lobby_id, "name", "Lemonade Stand - " + Steam.getPersonaName())
	Steam.setLobbyData(lobby_id, "host", str(steam_id))
	Steam.setLobbyData(lobby_id, "host_name", Steam.getPersonaName())
	Steam.setLobbyData(lobby_id, "game", "lemonade_stand")
	# Create host peer
	var peer = SteamMultiplayerPeer.new()
	peer.create_host(0)
	peer.server_relay = true
	multiplayer.set_multiplayer_peer(peer)
	connected = true
	lobby_created.emit(lobby_id)


func _on_lobby_joined(this_lobby_id: int, _permissions: int, _locked: bool, response: int) -> void:
	_pending_lobby_call = false
	if response != Steam.CHAT_ROOM_ENTER_RESPONSE_SUCCESS:
		print("[NetworkManager] Lobby join failed: ", response)
		_lobby_call_failed("join", "Lobby join failed (code: %d)" % response)
		return
	lobby_id = this_lobby_id
	print("[NetworkManager] Lobby joined: ", lobby_id)
	# Note: we can't rely on comparing Steam IDs here, since testing with two
	# instances under the SAME Steam account gives them identical IDs. Use
	# is_host (set explicitly by which button the user pressed) instead.
	# Guard against duplicate peer creation if this callback fires more than once.
	if not is_host and not connected:
		var owner_id = Steam.getLobbyOwner(this_lobby_id)
		# Create client peer and connect to host
		var peer = SteamMultiplayerPeer.new()
		peer.create_client(owner_id, 0)
		peer.server_relay = true
		multiplayer.set_multiplayer_peer(peer)
	lobby_joined.emit(lobby_id)


func _on_join_requested(this_lobby_id: int, _friend_id: int) -> void:
	# The player already accepted inside Steam's own UI — join directly,
	# showing our invite popup on top would be redundant.
	print("[NetworkManager] Join requested for lobby: ", this_lobby_id)
	join_game(this_lobby_id)


## Steam lobby_invite callback — fires the moment an invite ARRIVES,
## before any overlay interaction. This is what shows the in-game popup.
func _on_lobby_invite(inviter_id: int, this_lobby_id: int, _game_id: int) -> void:
	var friend_name := Steam.getFriendPersonaName(inviter_id)
	print("[NetworkManager] Invite from %s for lobby %s" % [friend_name, this_lobby_id])
	lobby_invite_received.emit(this_lobby_id, friend_name)

# --- Multiplayer callbacks ---


func _on_peer_connected(peer_id: int) -> void:
	print(
		"[NetworkManager] Peer connected: ",
		peer_id,
		" | my unique_id=",
		multiplayer.get_unique_id(),
		" is_server=",
		multiplayer.is_server(),
	)
	peer_connected.emit(peer_id)


func _on_peer_disconnected(peer_id: int) -> void:
	print("[NetworkManager] Peer disconnected: ", peer_id)
	peer_disconnected.emit(peer_id)


func _on_connected_to_server() -> void:
	print("[NetworkManager] Connected to server")
	connected = true
	server_connected.emit()


func _on_connection_failed() -> void:
	print("[NetworkManager] Connection failed")
	# Leave the Steam lobby and drop the dead client peer — otherwise the
	# player stays a lobby member and the next host/join reuses a broken peer.
	if lobby_id != 0:
		Steam.leaveLobby(lobby_id)
	lobby_id = 0
	is_host = false
	connected = false
	_pending_lobby_call = false
	# Deferred: this runs inside the multiplayer poll that reported failure.
	_clear_dead_peer.call_deferred(multiplayer.multiplayer_peer)
	connection_failed.emit("Failed to connect to server")


func _clear_dead_peer(dead_peer: MultiplayerPeer) -> void:
	# Only if nothing replaced it meanwhile (an immediate retry).
	if multiplayer.multiplayer_peer == dead_peer:
		multiplayer.multiplayer_peer = null


func _on_server_disconnected() -> void:
	print("[NetworkManager] Server disconnected")
	connected = false
	server_disconnected.emit()
