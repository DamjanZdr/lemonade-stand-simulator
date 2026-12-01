extends Node
## NpcRoster — fixed roster of named NPCs loaded from
## resources/data/npc_roster.txt. Each entry is a complete appearance
## definition; to change an NPC's look, edit its line in that file —
## no code changes needed.
##
## Spawn selection is rarity-weighted and never returns an id that is
## currently alive (no same-name duplicates on screen at once).

const ROSTER_PATH := "res://resources/data/npc_roster.txt"

## Relative spawn weight per rarity tier — a tier's chance is
## weight / total-weight across tiers that still have free names.
const RARITY_WEIGHTS: Dictionary = { "common": 60.0, "community": 25.0, "rare": 10.0, "elite": 5.0 }

## Optional name-label tint per rarity (used by the NPC name tag).
const RARITY_NAME_COLORS: Dictionary = {
	"common": Color(1.0, 1.0, 1.0),
	"community": Color(0.55, 0.85, 1.0),
	"rare": Color(0.80, 0.55, 1.0),
	"elite": Color(1.0, 0.80, 0.20),
}

## Tip as a fraction of the sale, once a customer is a regular
## (10 perfect cups).
const RARITY_TIP_PCT: Dictionary = {
	"common": 0.20,
	"community": 0.40,
	"rare": 0.70,
	"elite": 1.00,
}

## Family-friendly display names, keyed by the roster's original name.
## Applied when SettingsManager.family_friendly_names is on — the
## original names stay in the file unchanged.
const FAMILY_NAMES: Dictionary = {
	# [common] — every entry is a pun, replaced wholesale
	"Smell E. Feat": "Sheldon Pratt",
	"Yuri Khant": "Yuri Karpov",
	"Pour Nub": "Paul Norris",
	"Dixon Myaz": "Dixon Meyer",
	"Gabe Horn": "Gabe Horton",
	"Jack Hoff": "Jack Hoffman",
	"Isaac Ox": "Isaac Orson",
	"Mike Oxlong": "Mike Oxford",
	"Peter File": "Peter Field",
	"Ben Dover": "Ben Donnelly",
	"Anne P. Cee": "Annie Pace",
	"Sherlock Homeless": "Sherlock Holman",
	"Poe Kerr": "Peter Kerr",
	"Rou Lette": "Rosa Lett",
	"Moe Lester": "Morris Lester",
	"Hugh Janus": "Hugh Jansen",
	"Reta R. Dud": "Rita Dudley",
	"Yorak Hunt": "Derek Hunt",
	"Edanomel": "Ed Nolan",
	"Isaac Demnuts": "Isaac Denning",
	"Mike Rowfon": "Mike Rowley",
	"Mabal Zitch": "Mitchell Zwick",
	"Surry Fex": "Seth Furlong",
	"Paul Sack": "Paul Sackler",
	"Ema Teastick": "Emma Teasdale",
	"Jan Etalls": "Janet Tallis",
	"Maya Sizitchy": "Maya Sizemore",
	"Sal Moanella": "Sally Moreno",
	"Cree Perahman": "Chris Perryman",
	"Jack Mehoff": "Jack Merrill",
	"Paul E. Tician": "Paul Tedesco",
	"Dill Doe": "Bill Doyle",
	"Wayne Kerr": "Wayne Kurz",
	"Harry Kauk": "Harry Kline",
	"Muster Baiter": "Miles Baxter",
	"Zach Madik": "Zach Maddox",
	"Hugh Man": "Hugh Mason",
	"Justin Case": "Justin Chase",
	"Houl E. Sheet": "Hal Shepard",
	"Alf Artolot": "Alf Morton",
	"Drew P. Bowls": "Drew Powell",
	"Eileen Dover": "Eileen Dorsey",
	"Phoebe N. Jay": "Phoebe Jay",
	"Gabe Owners": "Gabe Owens",
	"Wood Jabloume": "Ward Bloom",
	"Alco Hoelick": "Alec Hollis",
	"Will U. Werwigz": "Will Warner",
	# [community] — crude or edgy entries only; playful ones stay
	"Lemon S. Kennedy": "Lester Kennedy",
	"Osama Bin Lemon": "Omar Bentley",
	"Sigma Bastard Ligmanius": "Simon Ligman",
	"Fanny Schmelar": "Frances Schuler",
	"Pulp Daddy": "Pete Dalton",
	"Salamanca Dihh": "Selma Dean",
}


## Display name for a roster entry — honors the family-friendly
## setting; falls back to the original name when no safe name exists.
static func display_name(entry: Dictionary) -> String:
	var name := str(entry.get("name", ""))
	if SettingsManager.get_family_friendly_names():
		return str(FAMILY_NAMES.get(name, name))
	return name


var _entries: Array[Dictionary] = []
var _by_tier: Dictionary = { }


## Per-NPC chunk requirement — deterministic from npc_id so every peer
## computes the same set without syncing, fixed for the NPC's lifetime.
## Slot count is a seeded roll inside the rarity range (CaseOh gets the
## joke number); fruit per slot is rolled WITH replacement, so repeats
## mean extra cups of that fruit. Any-order fill; all lit = regular.
const RARITY_SLOT_RANGES: Dictionary = {
	"common": [1, 3], "community": [2, 3], "rare": [2, 4], "elite": [2, 5],
}

static func slots_for(npc_id: int, entry: Dictionary = { }) -> Dictionary:
	var rarity := str(entry.get("rarity", "common"))
	var name := str(entry.get("name", ""))
	var rng := RandomNumberGenerator.new()
	rng.seed = int(npc_id) * 100003
	var range: Array = RARITY_SLOT_RANGES.get(rarity, [1, 3])
	var count: int = (
		10 if name.to_lower() == "caseoh"
		else rng.randi_range(int(range[0]), int(range[1]))
	)
	var fruits := StandUnit.FRUIT_TYPES
	var out := { }
	for _i in count:
		var ft: String = fruits[rng.randi() % fruits.size()]
		out[ft] = int(out.get(ft, 0)) + 1
	return out


func _ready() -> void:
	_load_roster()


func size() -> int:
	return _entries.size()


func has_id(npc_id: int) -> bool:
	return npc_id >= 0 and npc_id < _entries.size()


func get_entry(npc_id: int) -> Dictionary:
	if not has_id(npc_id):
		return { }
	return _entries[npc_id]


## Looks up a roster id by name — exact case-insensitive match first,
## then substring ("dani" finds DaniDev). -1 when nothing matches.
func find_id_by_name(query: String) -> int:
	var q := query.strip_edges().to_lower()
	if q.is_empty():
		return -1
	for i in _entries.size():
		if str(_entries[i].get("name", "")).to_lower() == q:
			return i
	for i in _entries.size():
		if str(_entries[i].get("name", "")).to_lower().contains(q):
			return i
	return -1


## Picks a roster id that is not in [alive_ids]. -1 when the roster is
## empty or every name is currently alive (caller falls back to random).
func pick_id(alive_ids: Dictionary) -> int:
	var available_by_tier: Dictionary = { }
	var total := 0.0
	for tier in RARITY_WEIGHTS:
		var free_ids: Array = _by_tier.get(tier, []).filter(
			func(id):
				return not alive_ids.has(id),
		)
		if free_ids.is_empty():
			continue
		available_by_tier[tier] = free_ids
		total += RARITY_WEIGHTS[tier]
	if total <= 0.0:
		return -1
	var roll := randf() * total
	for tier in available_by_tier:
		roll -= RARITY_WEIGHTS[tier]
		if roll <= 0.0:
			var ids: Array = available_by_tier[tier]
			return int(ids[randi() % ids.size()])
	var last_ids: Array = available_by_tier.values()[-1]
	return int(last_ids[randi() % last_ids.size()])


func _load_roster() -> void:
	_entries.clear()
	_by_tier.clear()
	var file := FileAccess.open(ROSTER_PATH, FileAccess.READ)
	if file == null:
		push_warning("NpcRoster: roster file missing at %s" % ROSTER_PATH)
		return
	var tier := ""
	while not file.eof_reached():
		var line := file.get_line().strip_edges()
		if line.is_empty() or line.begins_with("#"):
			continue
		if line.begins_with("["):
			tier = line.trim_prefix("[").trim_suffix("]").to_lower()
			continue
		var parts := line.split("|")
		if (parts.size() < 10 or parts.size() > 12) or tier.is_empty():
			push_warning("NpcRoster: skipping malformed line '%s'" % line)
			continue
		var fields: Array[String] = []
		for p in parts:
			fields.append(p.strip_edges())
		var id := _entries.size()
		_entries.append(
			{
				"id": id,
				"name": fields[0],
				"rarity": tier,
				"gender": fields[1],
				"hair": fields[2],
				"hair_color": fields[3],
				"skin": fields[4],
				"shirt": fields[5],
				"pants": fields[6],
				"shoes": fields[7],
				"height": float(fields[8]),
				"head": float(fields[9]),
				"fat": float(fields[10]) if fields.size() > 10 else 0.0,
				"accessory": fields[11] if fields.size() > 11 else "",
			}
		)
		_by_tier.get_or_add(tier, []).append(id)
	if _entries.is_empty():
		push_warning("NpcRoster: no NPC entries loaded")
	else:
		GameLog.log(
			"[NpcRoster] Loaded %d NPCs: %s"
			% [
				_entries.size(),
				str(
					_by_tier.keys().map(
						func(t):
							return "%s=%d" % [t, _by_tier[t].size()],
					)
				),
			]
		)
