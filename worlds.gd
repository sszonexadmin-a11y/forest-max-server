extends RefCounted
## World list (create / delete / last played) and small global preferences.
## Everything is static, no node needed. Every world has its own save file: user://worlds/<id>.dat

const INDEX_PATH := "user://worlds.json"
const DIR_PATH := "user://worlds"
const PREFS_PATH := "user://prefs.cfg"
const OLD_SAVE := "user://voxelworld_save.dat"      # single-save file of v19 and older (imported once)
const OLD_BACKUP := "user://voxelworld_save.dat.bak"
const MAX_WORLDS := 20

## The world the game scene is going to play (set by the menu before the scene changes).
static var current_id := ""
static var current_seed := 0

static var _list: Array = []
static var _loaded := false
static var _prefs: ConfigFile = null


static func save_path(id: String) -> String:
	return "%s/%s.dat" % [DIR_PATH, id]


static func all() -> Array:
	if not _loaded:
		_load()
	return _list


## Newest played first.
static func sorted() -> Array:
	var a: Array = all().duplicate()
	a.sort_custom(func(x, y): return int(x["played"]) > int(y["played"]))
	return a


static func find(id: String) -> Dictionary:
	for e in all():
		if e["id"] == id:
			return e
	return {}


static func last_played() -> Dictionary:
	var s := sorted()
	if s.is_empty():
		return {}
	return s[0]


static func create(world_name: String, world_seed: int) -> Dictionary:
	var now := int(Time.get_unix_time_from_system())
	var e := {"id": _new_id(), "name": world_name.substr(0, 24), "seed": world_seed, "created": now, "played": now}
	all().append(e)
	_store()
	return e


static func delete(id: String) -> void:
	var p := save_path(id)
	for path in [p, p + ".bak", p + ".tmp"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	var l := all()
	for i in range(l.size() - 1, -1, -1):
		if l[i]["id"] == id:
			l.remove_at(i)
	_store()


static func touch(id: String) -> void:
	var e := find(id)
	if e.is_empty():
		return
	e["played"] = int(Time.get_unix_time_from_system())
	_store()


static func update_seed(id: String, world_seed: int) -> void:
	var e := find(id)
	if not e.is_empty() and int(e["seed"]) != world_seed:
		e["seed"] = world_seed
		_store()


static func pref(key: String, default_value: Variant) -> Variant:
	_load_prefs()
	# v26.19: a missing prefs file / key returns the default quietly (a null default made Godot print an error per key)
	if not _prefs.has_section_key("p", key):
		return default_value
	return _prefs.get_value("p", key, default_value)


static func set_pref(key: String, value: Variant, flush := true) -> void:
	_load_prefs()
	_prefs.set_value("p", key, value)
	if flush:
		_prefs.save(PREFS_PATH)


static func flush_prefs() -> void:
	_load_prefs()
	_prefs.save(PREFS_PATH)


static func _load_prefs() -> void:
	if _prefs == null:
		_prefs = ConfigFile.new()
		_prefs.load(PREFS_PATH)


static func _new_id() -> String:
	var id := ""
	while id == "" or not find(id).is_empty():
		id = "w%d_%d" % [int(Time.get_unix_time_from_system()), randi() % 100000]
	return id


static func _store() -> void:
	DirAccess.make_dir_recursive_absolute(DIR_PATH)
	# v26.7: write a temp file first, keep the last good list as .bak, then swap (a crash can no longer empty the list)
	var tmp := INDEX_PATH + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		push_error("Cannot write the world list")
		return
	f.store_string(JSON.stringify(_list))
	f.flush()
	var err := f.get_error()
	f.close()
	if err != OK:
		push_error("Could not write the world list")
		return
	if FileAccess.file_exists(INDEX_PATH):
		DirAccess.copy_absolute(INDEX_PATH, INDEX_PATH + ".bak")
	if DirAccess.rename_absolute(tmp, INDEX_PATH) != OK:
		push_error("Could not replace the world list")


## Reads one world-list file. Returns null if it is missing or not a valid list.
static func _read_index(path: String) -> Variant:
	if not FileAccess.file_exists(path):
		return null
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return null
	var v = JSON.parse_string(f.get_as_text())
	f.close()
	if v is Array:
		return v
	return null


## v26.7: save files that exist on disk but are missing from the list (damaged list) come back as "Recovered World".
static func _recover_orphans() -> bool:
	var dir := DirAccess.open(DIR_PATH)
	if dir == null:
		return false
	var added := false
	for fn in dir.get_files():
		if not fn.ends_with(".dat"):
			continue
		var id := fn.substr(0, fn.length() - 4)
		if not id.is_valid_identifier() or not find(id).is_empty():
			continue
		var wseed := 0
		var rf := FileAccess.open(save_path(id), FileAccess.READ)
		if rf != null:
			var sv = rf.get_var(false)
			rf.close()
			if sv is Dictionary and sv.get("seed") is int:
				wseed = int(sv["seed"])
		var t := int(FileAccess.get_modified_time(save_path(id)))
		_list.append({"id": id, "name": "Recovered World", "seed": wseed, "created": t, "played": t})
		added = true
	return added


static func _load() -> void:
	_loaded = true
	_list = []
	DirAccess.make_dir_recursive_absolute(DIR_PATH)
	var idx = _read_index(INDEX_PATH)
	if idx == null:
		idx = _read_index(INDEX_PATH + ".bak")
	if idx != null:
		for d in idx:
			if d is Dictionary and d.get("id") is String and String(d["id"]).is_valid_identifier():
				_list.append({
					"id": d["id"],
					"name": str(d.get("name", "World")).substr(0, 24),
					"seed": int(d.get("seed", 0)),
					"created": int(d.get("created", 0)),
					"played": int(d.get("played", 0)),
				})
		if _recover_orphans():
			_store()
	elif FileAccess.file_exists(INDEX_PATH):
		# the list file exists but is broken and there is no usable backup: rebuild it from the save files
		if _recover_orphans():
			_store()
	elif FileAccess.file_exists(OLD_SAVE):
		# the single save of an older version becomes the first world
		var id := _new_id()
		DirAccess.copy_absolute(OLD_SAVE, save_path(id))
		if FileAccess.file_exists(OLD_BACKUP):
			DirAccess.copy_absolute(OLD_BACKUP, save_path(id) + ".bak")
		var t := int(FileAccess.get_modified_time(OLD_SAVE))
		_list.append({"id": id, "name": "My World", "seed": 0, "created": t, "played": t})
		_store()
