extends Node
## Online multiplayer (autoload "Net"). v27.
##
## Topology: ONE small relay server (this same game run headless) + any number of phones / PCs that connect to it.
## Phones behind a mobile network cannot accept connections, so nobody "hosts" on the phone: everybody is a client.
## The server keeps rooms. A room = one world (seed + layout + every block edit made so far) + its players.
## - The world itself is NOT sent: every client builds it from the seed. Only block edits and player positions travel.
## - A player who "HOSTS" a world uploads its seed and its saved edits and gets a room code. Friends JOIN with that code.
## Transport is WebSocket (also works from browser builds). Server: godot --headless --path . -- --server --port=9080

signal welcomed(info: Dictionary)       # client: the room accepted us
signal failed(reason: String)           # client: could not connect / room error
signal left(reason: String)             # client: connection lost
signal roster_changed
signal remote_state(id: int, pos: Vector3, yaw: float, pitch: float)
signal blocks_received(arr: PackedInt32Array)   # groups of 4: world x, y, z, block id
signal snapshot_done
signal clock_received(time: float, day: int)
signal voice_received(id: int, data: PackedByteArray)   # Fix 32: voice chat packet from another player
signal friends_presence(list: Array)   # Fix 40: [{"u": friend UID, "n": name, "r": room code}] friends who are in a world right now

const Worlds := preload("res://worlds.gd")
const DEFAULT_PORT := 9080
const MAX_PLAYERS := 8
const MAX_ROOMS := 20
const MAX_EDITS := 400000
const BATCH := 3000                  # ints per message (750 edits)
const SEND_INTERVAL := 0.066         # ~15 position updates per second
const WORLD_HEIGHT := 96
const CHUNK_SIZE := 16

# ---- client state ----
var active := false                  # connected and inside a room
var guest := false                   # joined somebody else's world: no local save, world comes from the room
var is_clock := false                # this client tells the others the time of day
var room_code := ""
var room_info: Dictionary = {}
var names: Dictionary = {}           # peer id -> {"n": name, "l": [skin, shirt, hair]}
var gate_done := false              # the sign-in prompt at game start was shown once in this run
var open_online_next := false        # in-game menu -> main menu: open the ONLINE screen (Host / Join) right away
var pending_host: Dictionary = {}    # menu -> game: {"address", "code"}; the game connects once the world exists
var _create: Dictionary = {}
var _edits_ref: Dictionary = {}      # the world's edits (flattened and uploaded when the room is created)
var _out := PackedInt32Array()
var _out_t := 0.0
var _attempt := 0
var _connecting := false

# ---- server state ----
var dedicated := false
var rooms: Dictionary = {}           # code -> room dictionary
var peer_room: Dictionary = {}       # peer id -> code
var peer_info: Dictionary = {}       # peer id -> {"n", "l", "u"}
var uid_peer: Dictionary = {}        # account UID -> peer id (one connection per account)
var auth_required := false           # true when SUPABASE_URL + SUPABASE_KEY are set on the server
var _voice_rate: Dictionary = {}     # peer id -> [window start ms, packets] (voice flood guard)
var _joining: Dictionary = {}        # peer id -> true while its login token is being checked
var _where_t: Dictionary = {}        # Fix 40: peer id -> ms of its last "where are my friends" question (rate limit)
var _tok_ok: Dictionary = {}         # Fix 40: peer id -> the login token already checked for that connection
var _sb_url := ""
var _sb_key := ""


func _ready() -> void:
	multiplayer.connected_to_server.connect(_on_connected)
	multiplayer.connection_failed.connect(_on_connection_failed)
	multiplayer.server_disconnected.connect(_on_server_disconnected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	_parse_server_args()


func _process(delta: float) -> void:
	if not active or _out.is_empty():
		return
	_out_t += delta
	if _out_t < 0.1:
		return
	_out_t = 0.0
	_flush_blocks()


# =====================================================================
#  client API
# =====================================================================

## address: "host", "host:port", "ws://host:port" or "wss://domain". create: {} to join a room,
## {"seed","layout","time","day"} to create one (then `edits` is uploaded).
func connect_to(address: String, code: String, create: Dictionary = {}, edits: Dictionary = {}) -> Error:
	leave()
	_create = create
	_edits_ref = edits
	room_code = _clean_code(code)
	var peer := WebSocketMultiplayerPeer.new()
	peer.inbound_buffer_size = 1 << 20
	peer.outbound_buffer_size = 1 << 20
	var err := peer.create_client(_normalize(address))
	if err != OK:
		return err
	multiplayer.multiplayer_peer = peer
	_connecting = true
	_attempt += 1
	get_tree().create_timer(60.0).timeout.connect(_connect_timeout.bind(_attempt))
	return OK


func leave() -> void:
	var p := multiplayer.multiplayer_peer
	if p != null and not (p is OfflineMultiplayerPeer):
		p.close()
	multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
	active = false
	guest = false
	is_clock = false
	_connecting = false
	names.clear()
	room_info = {}
	_out = PackedInt32Array()
	_create = {}
	_edits_ref = {}


func my_id() -> int:
	return multiplayer.get_unique_id() if active else 0


## Called by world.gd for every block that changes on this machine.
func queue_block(wx: int, wy: int, wz: int, id: int) -> void:
	_out.append(wx)
	_out.append(wy)
	_out.append(wz)
	_out.append(id)


func send_state(pos: Vector3, yaw: float, pitch: float) -> void:
	if active:
		_c_state.rpc_id(1, pos, yaw, pitch)


## Fix 32: one voice packet (mu-law bytes, see voice.gd). Goes unreliable; the server relays it to the room.
func send_voice(data: PackedByteArray) -> void:
	if active:
		_c_voice.rpc_id(1, data)


func send_clock(t: float, day: int) -> void:
	if active and is_clock:
		_c_clock.rpc_id(1, t, day)


func request_snapshot() -> void:
	if active:
		_c_snapshot.rpc_id(1)


## Fix 40: asks the server which of my friends are in a world right now (the answer arrives as `friends_presence`).
## No room code is ever typed: the server knows every account's room and only tells you about your accepted friends.
func ask_friends() -> void:
	if not active:
		return
	var sup := get_node_or_null("/root/Sup")
	if sup == null or str(sup.access_token) == "":
		return
	_c_friends.rpc_id(1, str(sup.access_token))


static func flatten_edits(edits: Dictionary) -> PackedInt32Array:
	var out := PackedInt32Array()
	for key in edits:
		var k: Vector2i = key
		var d: Dictionary = edits[key]
		for lk in d:
			var p: Vector3i = lk
			out.append(k.x * CHUNK_SIZE + p.x)
			out.append(p.y)
			out.append(k.y * CHUNK_SIZE + p.z)
			out.append(int(d[lk]))
	return out


func _flush_blocks() -> void:
	var i := 0
	while i < _out.size():
		_c_blocks.rpc_id(1, _out.slice(i, i + BATCH))
		i += BATCH
	_out = PackedInt32Array()


# =====================================================================
#  RPCs  (c = client -> server, s = server -> client)
# =====================================================================

@rpc("any_peer", "call_remote", "reliable")
func _c_join(code: String, pname: String, look: Array, create: Dictionary, token: String) -> void:
	if not multiplayer.is_server():
		return
	var id := multiplayer.get_remote_sender_id()
	if peer_room.has(id) or _joining.has(id):
		return
	var account := {}
	if auth_required:
		_joining[id] = true
		account = await _verify_token(token)
		_joining.erase(id)
		if not multiplayer.get_peers().has(id) or peer_room.has(id):
			return
		if account.is_empty():
			_s_fail.rpc_id(id, "Please sign in again")
			return
		if str(account["name"]) == "":
			_s_fail.rpc_id(id, "Set your player name first")
			return
		pname = str(account["name"])
		# the same account joining again (e.g. after a dropped connection) replaces the old connection
		var old: int = uid_peer.get(str(account["uid"]), 0)
		if old != 0 and old != id:
			_kick(old)
		uid_peer[str(account["uid"])] = id
	code = _clean_code(code)
	if code == "":
		_s_fail.rpc_id(id, "Type a room code")
		return
	var room = rooms.get(code)
	if create.is_empty():
		if room == null:
			_s_fail.rpc_id(id, "Room \"%s\" not found" % code)
			return
		if not room["ready"]:
			_s_fail.rpc_id(id, "The room is still being prepared, try again in a moment")
			return
	else:
		if room != null:
			_s_fail.rpc_id(id, "Room code \"%s\" is already used, pick another" % code)
			return
		if rooms.size() >= MAX_ROOMS:
			_s_fail.rpc_id(id, "The server is full")
			return
		room = {
			"seed": int(create.get("seed", 0)), "layout": clampi(int(create.get("layout", 1)), 1, 99),
			"time": float(create.get("time", 0.12)), "day": int(create.get("day", 10)),
			"edits": {}, "members": [], "clock": 0, "ready": false, "creator": id,
		}
		rooms[code] = room
		print("[Net] room ", code, " created (seed ", room["seed"], ")")
	if room["members"].size() >= MAX_PLAYERS:
		_s_fail.rpc_id(id, "The room is full (%d players)" % MAX_PLAYERS)
		return
	room["members"].append(id)
	peer_room[id] = code
	var l: Array = [0, 0, 0]
	for i in 3:
		if i < look.size():
			l[i] = clampi(int(look[i]), 0, 9)
	peer_info[id] = {"n": _clean_name(pname, id), "l": l, "u": str(account.get("uid", ""))}
	if room["clock"] == 0:
		room["clock"] = id
	_s_welcome.rpc_id(id, {
		"seed": room["seed"], "layout": room["layout"], "time": room["time"], "day": room["day"],
		"clock": room["clock"] == id, "creator": room["creator"] == id, "edits": room["edits"].size(),
	})
	_send_roster(code)


@rpc("any_peer", "call_remote", "reliable")
func _c_upload(arr: PackedInt32Array, last: bool) -> void:
	if not multiplayer.is_server():
		return
	var id := multiplayer.get_remote_sender_id()
	var room = rooms.get(peer_room.get(id, ""))
	if room == null or room["creator"] != id or room["ready"]:
		return
	_merge(room, arr)
	if last:
		room["ready"] = true
		print("[Net] room ready, edits: ", room["edits"].size())


@rpc("any_peer", "call_remote", "reliable")
func _c_blocks(arr: PackedInt32Array) -> void:
	if not multiplayer.is_server():
		return
	var id := multiplayer.get_remote_sender_id()
	var room = rooms.get(peer_room.get(id, ""))
	if room == null or arr.size() > BATCH * 2 or arr.size() % 4 != 0:
		return
	_merge(room, arr)
	for m in room["members"]:
		if m != id:
			_s_blocks.rpc_id(m, arr)


@rpc("any_peer", "call_remote", "reliable")
func _c_snapshot() -> void:
	if not multiplayer.is_server():
		return
	var id := multiplayer.get_remote_sender_id()
	var room = rooms.get(peer_room.get(id, ""))
	if room != null:
		_stream_snapshot(id, room)


@rpc("any_peer", "call_remote", "unreliable_ordered")
func _c_state(pos: Vector3, yaw: float, pitch: float) -> void:
	if not multiplayer.is_server():
		return
	var id := multiplayer.get_remote_sender_id()
	var room = rooms.get(peer_room.get(id, ""))
	if room == null or absf(pos.x) > 1.0e6 or absf(pos.z) > 1.0e6 or absf(pos.y) > 1.0e4:
		return
	for m in room["members"]:
		if m != id:
			_s_state.rpc_id(m, id, pos, yaw, pitch)


@rpc("any_peer", "call_remote", "unreliable")
func _c_voice(data: PackedByteArray) -> void:
	if not multiplayer.is_server() or data.size() == 0 or data.size() > 1000:
		return
	var id := multiplayer.get_remote_sender_id()
	var room = rooms.get(peer_room.get(id, ""))
	if room == null:
		return
	# flood guard: a normal speaker sends 25 packets/s; more than 60 in a second are dropped
	var now := Time.get_ticks_msec()
	var w: Array = _voice_rate.get(id, [now, 0])
	if now - int(w[0]) >= 1000:
		w = [now, 0]
	w[1] = int(w[1]) + 1
	_voice_rate[id] = w
	if int(w[1]) > 60:
		return
	for m in room["members"]:
		if m != id:
			_s_voice.rpc_id(m, id, data)


@rpc("any_peer", "call_remote", "reliable")
func _c_clock(t: float, day: int) -> void:
	if not multiplayer.is_server():
		return
	var id := multiplayer.get_remote_sender_id()
	var room = rooms.get(peer_room.get(id, ""))
	if room == null or room["clock"] != id:
		return
	room["time"] = t
	room["day"] = day
	for m in room["members"]:
		if m != id:
			_s_clock.rpc_id(m, t, day)


@rpc("authority", "call_remote", "reliable")
func _s_welcome(info: Dictionary) -> void:
	_connecting = false
	active = true
	room_info = info
	is_clock = bool(info.get("clock", false))
	guest = _create.is_empty()
	if not guest:
		_upload_world()
	welcomed.emit(info)


@rpc("authority", "call_remote", "reliable")
func _s_fail(reason: String) -> void:
	leave()
	failed.emit(reason)


@rpc("authority", "call_remote", "reliable")
func _s_roster(r: Dictionary) -> void:
	names = r
	roster_changed.emit()


@rpc("authority", "call_remote", "reliable")
func _s_blocks(arr: PackedInt32Array) -> void:
	blocks_received.emit(arr)


@rpc("authority", "call_remote", "reliable")
func _s_batch(arr: PackedInt32Array, last: bool) -> void:
	blocks_received.emit(arr)
	if last:
		snapshot_done.emit()


@rpc("authority", "call_remote", "unreliable_ordered")
func _s_state(id: int, pos: Vector3, yaw: float, pitch: float) -> void:
	remote_state.emit(id, pos, yaw, pitch)


@rpc("authority", "call_remote", "unreliable")
func _s_voice(id: int, data: PackedByteArray) -> void:
	voice_received.emit(id, data)


@rpc("authority", "call_remote", "reliable")
func _s_clock(t: float, day: int) -> void:
	clock_received.emit(t, day)


@rpc("authority", "call_remote", "reliable")
func _s_is_clock() -> void:
	is_clock = true


## Fix 40 (server): who of the asker's friends is in a ready room? Needs the server to run with SUPABASE_URL / SUPABASE_KEY.
@rpc("any_peer", "call_remote", "reliable")
func _c_friends(token: String) -> void:
	if not multiplayer.is_server():
		return
	var id := multiplayer.get_remote_sender_id()
	if not auth_required or not peer_room.has(id) or token.length() < 20 or token.length() > 4096:
		_s_friends.rpc_id(id, [])
		return
	var now := Time.get_ticks_msec()
	if now - int(_where_t.get(id, -100000)) < 4000:
		return
	_where_t[id] = now
	var mine := str(peer_info.get(id, {}).get("u", ""))
	if str(_tok_ok.get(id, "")) != token:   # the token must belong to the account that is connected
		var acc := await _verify_token(token)
		if acc.is_empty() or mine == "" or str(acc["uid"]) != mine:
			if multiplayer.get_peers().has(id):
				_s_friends.rpc_id(id, [])
			return
		_tok_ok[id] = token
	var r := await _sb_request(HTTPClient.METHOD_POST, "/rest/v1/rpc/list_friends", token, {})
	if not multiplayer.get_peers().has(id):
		return
	var out: Array = []
	if r["ok"] and r["data"] is Array:
		for f in r["data"]:
			if str(f.get("status", "")) != "accepted":
				continue
			var u := str(f.get("uid", ""))
			var pid: int = int(uid_peer.get(u, 0))
			if pid == 0:
				continue
			var code: String = str(peer_room.get(pid, ""))
			var room = rooms.get(code)
			if room == null or not room["ready"]:
				continue
			out.append({"u": u, "n": str(f.get("name", "")), "r": code})
	_s_friends.rpc_id(id, out)


@rpc("authority", "call_remote", "reliable")
func _s_friends(list: Array) -> void:
	friends_presence.emit(list)


# =====================================================================
#  internals
# =====================================================================

func _upload_world() -> void:
	var flat := flatten_edits(_edits_ref)
	var i := 0
	while i < flat.size():
		_c_upload.rpc_id(1, flat.slice(i, i + BATCH), false)
		i += BATCH
	_c_upload.rpc_id(1, PackedInt32Array(), true)


func _on_connected() -> void:
	var look: Array = [int(Worlds.pref("c_skin", 0)), int(Worlds.pref("c_shirt", 0)), int(Worlds.pref("c_hair", 0))]
	var sup := get_node_or_null("/root/Sup")    # account autoload (client only; the server has none)
	var token := ""
	var pname := str(Worlds.pref("name", "Survivor"))
	if sup != null:
		token = str(sup.access_token)
		if str(sup.player_name()) != "":
			pname = str(sup.player_name())
	_c_join.rpc_id(1, room_code, pname, look, _create, token)


func _on_connection_failed() -> void:
	leave()
	failed.emit("Could not connect to the server")


func _on_server_disconnected() -> void:
	var was_active := active
	leave()
	if was_active:
		left.emit("Disconnected from the server")
	else:
		failed.emit("Disconnected from the server")


func _connect_timeout(attempt: int) -> void:
	if _connecting and attempt == _attempt:
		leave()
		failed.emit("Timed out. Check the address and that the server is running")


func _on_peer_disconnected(id: int) -> void:
	if not multiplayer.is_server():
		return
	var code: String = peer_room.get(id, "")
	var u := str(peer_info.get(id, {}).get("u", ""))
	if u != "" and uid_peer.get(u, 0) == id:
		uid_peer.erase(u)
	peer_room.erase(id)
	peer_info.erase(id)
	_voice_rate.erase(id)
	_where_t.erase(id)
	_tok_ok.erase(id)
	var room = rooms.get(code)
	if room == null:
		return
	room["members"].erase(id)
	if room["members"].is_empty():
		rooms.erase(code)
		print("[Net] room ", code, " closed")
		return
	if room["clock"] == id:
		room["clock"] = room["members"][0]
		_s_is_clock.rpc_id(room["clock"])
	_send_roster(code)


func _kick(old: int) -> void:
	var p := multiplayer.multiplayer_peer
	if p != null:
		p.disconnect_peer(old)
	_on_peer_disconnected(old)      # safe to run twice, the signal may fire again later


## Asks Supabase who owns this token. Returns {"uid", "name"} or {} when the token is not valid.
func _verify_token(token: String) -> Dictionary:
	if token.length() < 20 or token.length() > 4096:
		return {}
	var who := await _sb_request(HTTPClient.METHOD_GET, "/auth/v1/user", token, null)
	if not who["ok"] or not (who["data"] is Dictionary) or str(who["data"].get("id", "")) == "":
		return {}
	var prof := await _sb_request(HTTPClient.METHOD_POST, "/rest/v1/rpc/get_my_profile", token, {})
	if not prof["ok"] or not (prof["data"] is Dictionary):
		return {}
	var uid := str(prof["data"].get("uid", ""))
	if uid == "":
		return {}
	return {"uid": uid, "name": str(prof["data"].get("player_name", "")).strip_edges()}


func _sb_request(method: int, path: String, token: String, body: Variant) -> Dictionary:
	var req := HTTPRequest.new()
	req.timeout = 10.0
	add_child(req)
	var headers := PackedStringArray(["apikey: " + _sb_key, "Authorization: Bearer " + token, "Content-Type: application/json"])
	var err := req.request(_sb_url + path, headers, method, "" if body == null else JSON.stringify(body))
	if err != OK:
		req.queue_free()
		return {"ok": false, "data": null}
	var res: Array = await req.request_completed
	req.queue_free()
	var text: String = (res[3] as PackedByteArray).get_string_from_utf8()
	var data = JSON.parse_string(text) if text != "" else null
	var code: int = res[1]
	return {"ok": res[0] == HTTPRequest.RESULT_SUCCESS and code >= 200 and code < 300, "data": data}


func _send_roster(code: String) -> void:
	var room = rooms.get(code)
	if room == null:
		return
	var r := {}
	for m in room["members"]:
		r[m] = peer_info[m]
	for m in room["members"]:
		_s_roster.rpc_id(m, r)


func _merge(room: Dictionary, arr: PackedInt32Array) -> void:
	var e: Dictionary = room["edits"]
	var i := 0
	while i + 3 < arr.size():
		var y := arr[i + 1]
		var id := arr[i + 3]
		if y >= 0 and y < WORLD_HEIGHT and id >= 0 and id < 256 and (e.size() < MAX_EDITS or e.has(Vector3i(arr[i], y, arr[i + 2]))):
			e[Vector3i(arr[i], y, arr[i + 2])] = id
		i += 4


func _stream_snapshot(id: int, room: Dictionary) -> void:
	var flat := PackedInt32Array()
	var e: Dictionary = room["edits"]
	for k in e:
		var p: Vector3i = k
		flat.append(p.x)
		flat.append(p.y)
		flat.append(p.z)
		flat.append(int(e[k]))
	var i := 0
	var sent := 0
	while true:
		var part := flat.slice(i, i + BATCH)
		i += BATCH
		var last := i >= flat.size()
		if not multiplayer.get_peers().has(id):
			return
		_s_batch.rpc_id(id, part, last)
		if last:
			return
		sent += 1
		if sent % 4 == 0:
			await get_tree().process_frame


func _clean_code(c: String) -> String:
	var out := ""
	for ch in c.strip_edges().to_upper():
		if (ch >= "A" and ch <= "Z") or (ch >= "0" and ch <= "9"):
			out += ch
	return out.substr(0, 8)


func _clean_name(n: String, id: int) -> String:
	n = n.strip_edges().substr(0, 16)
	return n if n != "" else "Player%d" % (id % 1000)


func _normalize(a: String) -> String:
	a = a.strip_edges()
	if a == "":
		a = "127.0.0.1"
	if not a.contains("://"):
		a = "ws://" + a
	var start := a.find("://") + 3
	var slash := a.find("/", start)
	var hostpart := a.substr(start) if slash == -1 else a.substr(start, slash - start)
	if a.begins_with("ws://") and not hostpart.contains(":"):
		a = a.insert(start + hostpart.length(), ":%d" % DEFAULT_PORT)
	return a


## godot --headless --path . -- --server --port=9080      (env PORT is used too: Render / Railway / Fly)
## TLS directly: --cert=fullchain.pem --key=privkey.pem   (or put Caddy / nginx / Cloudflare Tunnel in front)
func _parse_server_args() -> void:
	var port := DEFAULT_PORT
	var cert_path := ""
	var key_path := ""
	var env_port := OS.get_environment("PORT")
	if env_port.is_valid_int():
		port = env_port.to_int()
	for arg in OS.get_cmdline_user_args():
		if arg == "--server":
			dedicated = true
		elif arg.begins_with("--port="):
			port = arg.substr(7).to_int()
		elif arg.begins_with("--cert="):
			cert_path = arg.substr(7)
		elif arg.begins_with("--key="):
			key_path = arg.substr(6)
	if not dedicated:
		return
	_sb_url = OS.get_environment("SUPABASE_URL").strip_edges().trim_suffix("/")
	_sb_key = OS.get_environment("SUPABASE_KEY").strip_edges()
	auth_required = _sb_url != "" and _sb_key != ""
	if auth_required:
		print("[Net] account login is REQUIRED (Supabase)")
	else:
		push_warning("[Net] SUPABASE_URL / SUPABASE_KEY not set: anybody can join without an account")
	var tls: TLSOptions = null
	if cert_path != "" and key_path != "":
		var c := X509Certificate.new()
		var k := CryptoKey.new()
		if c.load(cert_path) == OK and k.load(key_path) == OK:
			tls = TLSOptions.server(k, c)
		else:
			push_error("[Net] could not load the TLS certificate / key")
	var peer := WebSocketMultiplayerPeer.new()
	peer.inbound_buffer_size = 1 << 20
	peer.outbound_buffer_size = 1 << 20
	var err := peer.create_server(port, "*", tls)
	if err != OK:
		push_error("[Net] server could not start on port %d (error %d)" % [port, err])
		return
	multiplayer.multiplayer_peer = peer
	print("[Net] Forest Max relay server listening on port ", port, " (", "wss" if tls else "ws", ")")
	get_tree().change_scene_to_file.call_deferred("res://scenes/server.tscn")
