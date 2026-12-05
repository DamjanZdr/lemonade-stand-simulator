extends Node
## Evaluation logic for served drinks. Registered as an autoload singleton
## (hence these are plain instance methods, not `static` — Godot warns when
## a static function is called through a singleton instance). Uses
## RecipeManager for per-fruit ideal values.
##
## Returns one of 8 specific customer reactions:
##   happy, timeout, too_expensive, wrong_order,
##   too_sweet, not_sweet_enough, too_strong, not_enough_fruit,
##   too_cold, not_cold_enough

const FEEDBACK_LINES := {
	"not_enough_fruit": [
		"Just a little more fruit.",
		"Could use more fruit.",
		"Way too little fruit.",
	],
	"too_strong": ["Just a little too strong.", "Too much fruit.", "Far too much fruit."],
	"not_sweet_enough": [
		"Just a little more sugar.",
		"Could use more sugar.",
		"Way too little sugar.",
	],
	"too_sweet": ["Just a little too sweet.", "Too much sugar.", "Far too much sugar."],
	"not_cold_enough": ["Just a little more ice.", "Could use more ice.", "Way too little ice."],
	"too_cold": ["Just a little too cold.", "Too much ice.", "Far too much ice."],
}

## Templates used when several axes are off by the same distance in the
## same direction — one merged line reads better than two separate ones
## ("Just a little more lemon and sugar."). %s takes the joined nouns.
const MERGED_LINES := {
	"low": ["Just a little more %s.", "Could use more %s.", "Way too little %s."],
	"high": ["Just a little too much %s.", "Too much %s.", "Far too much %s."],
}

var _manager: Node = null


func set_manager(manager: Node) -> void:
	_manager = manager


func _get_manager() -> Node:
	if _manager == null:
		var scene: Node = Engine.get_main_loop().current_scene
		if scene:
			_manager = scene.find_child("RecipeManager", true, false)
		if _manager == null:
			push_warning("RecipeEvaluator: RecipeManager not found, using fallback values")
	return _manager


func get_base_price(fruit_type: String) -> float:
	## The "ideal" price customers mentally compare the current price against
	## when deciding whether it's a rip-off or a steal. Falls back to a
	## reasonable default if the fruit's data can't be found.
	var mgr := _get_manager()
	if mgr == null:
		return 1.5
	var data: IngredientData = mgr.get_ingredient_data(fruit_type)
	if data == null:
		return 1.5
	return data.ideal_price


func get_price_max(fruit_type: String) -> float:
	## Maximum acceptable price before every customer rejects the drink as
	## too expensive. Falls back to the global ceiling if data is missing.
	var mgr := _get_manager()
	if mgr == null:
		return Balancing.PRICE_MAX
	var data: IngredientData = mgr.get_ingredient_data(fruit_type)
	if data == null:
		return Balancing.PRICE_MAX
	var maxp: float = data.price_max
	var ideal: float = data.ideal_price
	if maxp <= ideal:
		maxp = Balancing.PRICE_MAX
	return maxp


## Temperature-perfect ice count for the current weather. Falls back to
## the simple temp/10 rule when the recipe data isn't available.
func get_ideal_ice(temperature: float) -> float:
	var mgr := _get_manager()
	if mgr == null:
		return maxf(1.0, floorf(temperature / 10.0))
	return mgr.get_ideal_ice(temperature)


func evaluate(
	recipe: Dictionary,
	temperature: float,
	price: float,
	wait_ratio: float,
	expected_fruit_type: String = "",
) -> String:
	## Main entry point. Returns a single string outcome for the customer flow.
	if wait_ratio <= 0.0:
		return "timeout"
	var fruit_type: String = recipe.get("fruit_type", expected_fruit_type)
	if price > get_price_max(fruit_type):
		return "too_expensive"

	var result := evaluate_detailed(recipe, temperature, expected_fruit_type)
	if result.complaints.is_empty():
		return "happy"
	# Return the first (most severe) complaint.
	return result.complaints[0]


func evaluate_detailed(
	recipe: Dictionary,
	temperature: float,
	expected_fruit_type: String = "",
	deterministic: bool = true,
) -> EvaluationResult:
	## Returns full per-axis scores and an ordered list of complaints.
	## When `deterministic` is true, every axis that deviates produces its
	## complaint instead of rolling the unhappy chance — used for free-sample
	## NPCs whose whole purpose is accurate recipe feedback.
	var result := EvaluationResult.new()

	var fruit_type: String = recipe.get("fruit_type", "")
	var fruit_count: float = recipe.get("fruit_count", recipe.get("lemons", 0.0))
	var water: float = recipe.get("water", 0.0)
	var sugar: float = recipe.get("sugar", 0.0)
	var ice: float = recipe.get("ice", 0.0)
	var liquid: float = fruit_count + water

	if liquid <= 0.0:
		result.complaints.append("not_enough_fruit")
		result.summary = "FAIL: empty pitcher"
		return result

	# Wrong order check (only if we know what they ordered).
	if expected_fruit_type != "" and fruit_type != expected_fruit_type:
		result.complaints.append("wrong_order")
		result.summary = "FAIL: wrong fruit type"
		return result

	# Use RecipeManager for all ideal values and unhappy chances.
	var mgr := _get_manager()
	if mgr == null:
		result.complaints.append("not_enough_fruit")
		result.summary = "FAIL: RecipeManager not found"
		return result

	var data: IngredientData = mgr.get_ingredient_data(fruit_type)
	if data == null:
		result.complaints.append("wrong_order")
		result.summary = "FAIL: unknown fruit type"
		return result

	# --- Calculate deltas and unhappy chances ---
	var ideal_sugar: float = data.get_ideal_sugar_for(fruit_count)
	var ideal_ice: float = mgr.get_ideal_ice(temperature)

	result.fruit_delta = absf(fruit_count - data.ideal_fruit_count)
	result.sugar_delta = absf(sugar - ideal_sugar)
	result.ice_delta = absf(ice - ideal_ice)
	result.fruit_high = fruit_count > data.ideal_fruit_count
	result.sugar_high = sugar > ideal_sugar
	result.ice_high = ice > ideal_ice

	var fruit_unhappy: float = mgr.get_unhappy_chance_fruit(fruit_type, fruit_count)
	var sugar_unhappy: float = mgr.get_unhappy_chance_sugar(fruit_type, sugar, fruit_count)
	var ice_unhappy: float = mgr.get_unhappy_chance_ice(ice, temperature)

	# Store scores as 1.0 - unhappy_chance for debug display.
	result.strength_score = 1.0 - fruit_unhappy
	result.sweetness_score = 1.0 - sugar_unhappy
	result.temperature_score = 1.0 - ice_unhappy
	result.overall_score = result.strength_score * result.sweetness_score * result.temperature_score
	result.is_perfect = (
		is_zero_approx(result.fruit_delta) and is_zero_approx(result.sugar_delta)
		and is_zero_approx(result.ice_delta)
	)

	# --- Complaint generation: roll for each axis ---
	# In deterministic mode every off-ideal axis complains; otherwise each
	# axis rolls its unhappy chance so mild misses sometimes get a pass.
	var complains_fruit := (
		not is_zero_approx(result.fruit_delta) if deterministic else randf() < fruit_unhappy
	)
	var complains_sugar := (
		not is_zero_approx(result.sugar_delta) if deterministic else randf() < sugar_unhappy
	)
	var complains_ice := (
		not is_zero_approx(result.ice_delta) if deterministic else randf() < ice_unhappy
	)
	if complains_fruit:
		if fruit_count > data.ideal_fruit_count:
			result.complaints.append("too_strong")
		else:
			result.complaints.append("not_enough_fruit")

	if complains_sugar:
		if sugar > ideal_sugar:
			result.complaints.append("too_sweet")
		else:
			result.complaints.append("not_sweet_enough")

	if complains_ice:
		if ice > ideal_ice:
			result.complaints.append("too_cold")
		else:
			result.complaints.append("not_cold_enough")

	result.summary = get_verdict_string(recipe, temperature)
	return result


func _axis_noun(axis: String, deltas: Dictionary) -> String:
	if axis == "fruit":
		var fruit := str(deltas.get("snapshot", { }).get("fruit_type", ""))
		return fruit if fruit != "" else "fruit"
	return axis


func get_feedback_lines(complaints: Array, deltas: Dictionary) -> Array[String]:
	# Group complaints by direction + distance tier. Axes that are off by
	# the same amount in the same direction collapse into one merged line
	# ("Just a little more lemon and sugar.") instead of separate clauses.
	var buckets: Array[Dictionary] = []
	var bucket_index := { }
	for complaint in complaints:
		if not FEEDBACK_LINES.has(complaint):
			continue
		var axis := "fruit"
		if complaint in ["too_sweet", "not_sweet_enough"]:
			axis = "sugar"
		elif complaint in ["too_cold", "not_cold_enough"]:
			axis = "ice"
		var direction := (
			"low"
			if complaint in ["not_enough_fruit", "not_sweet_enough", "not_cold_enough"]
			else "high"
		)
		var tier := clampi(roundi(float(deltas.get(axis + "_delta", 1.0))), 1, 3) - 1
		var key := direction + "|" + str(tier)
		if not bucket_index.has(key):
			bucket_index[key] = buckets.size()
			buckets.append({ "direction": direction, "tier": tier, "items": [] })
		buckets[bucket_index[key]].items.append(
			{ "complaint": complaint, "noun": _axis_noun(axis, deltas) }
		)
	var lines: Array[String] = []
	for bucket in buckets:
		var items: Array = bucket.items
		if items.size() == 1:
			lines.append(tr(FEEDBACK_LINES[items[0].complaint][bucket.tier]))
		else:
			var nouns: Array[String] = []
			for item in items:
				nouns.append(tr(item.noun))
			var conj := " %s " % tr("and")
			var noun_text := (
				conj.join(nouns)
				if nouns.size() == 2
				else ", ".join(nouns.slice(0, -1)) + conj + nouns[-1]
			)
			lines.append(tr(MERGED_LINES[bucket.direction][bucket.tier]) % noun_text)
	var deduped: Array[String] = []
	for line in lines:
		if not deduped.has(line):
			deduped.append(line)
	return deduped


func join_feedback_lines(lines: Array) -> String:
	## Flatten complaint lines into one flowing sentence. The bubble wraps
	## on width on its own, so nothing here forces line breaks.
	var fragments: Array[String] = []
	for line in lines:
		var text := str(line).strip_edges()
		if text != "" and not fragments.has(text):
			fragments.append(text)
	# Lines with exclamation/question punctuation are full dramatic sentences
	# (the tier-3 extremes) — they must stand alone and keep their casing.
	# Only plain complaint phrases get comma-merged into one flowing sentence.
	var simple: Array[String] = []
	var exclaims: Array[String] = []
	for f in fragments:
		if "!" in f or "?" in f or "！" in f or "？" in f:
			exclaims.append(f)
		else:
			var plain := f.trim_suffix(".").trim_suffix("。")
			if plain != "":
				simple.append(plain)
	var parts: Array[String] = []
	if not simple.is_empty():
		for i in range(1, simple.size()):
			simple[i] = simple[i].substr(0, 1).to_lower() + simple[i].substr(1)
		parts.append(", ".join(simple) + ".")
	parts.append_array(exclaims)
	return " ".join(parts)


## Resolves a broadcast text spec into locally-translated text. NPC
## dialogue is generated host-side but broadcast as a spec instead of a
## finished string, so each peer renders it in its own language — a host
## switching languages no longer changes everyone else's UI.
##   String                        → returned as-is (literal/already local)
##   {"k": key}                    → tr(key)
##   {"k": key, "a": [...]}        → tr(key) % args; {"fruit": "lemon"} args → tr("Lemon")
##   {"lines": [spec, ...]}        → resolved lines joined with "\n"
##   {"fb": {complaints, deltas}}  → free-sample feedback lines
##   {"outcome": o, "evals": [...]}→ customer outcome feedback
func loc_text(spec: Variant) -> String:
	if spec is String:
		return spec
	if spec is Dictionary:
		if spec.has("lines"):
			var parts: Array[String] = []
			for s in spec["lines"]:
				parts.append(loc_text(s))
			return "\n".join(parts)
		if spec.has("outcome"):
			return outcome_feedback_text(
				str(spec["outcome"]), spec.get("evals", [])
			)
		if spec.has("fb"):
			return _fb_spec_text(spec["fb"])
		var key := str(spec.get("k", ""))
		var args: Array = spec.get("a", [])
		if args.is_empty():
			return tr(key)
		var resolved: Array = []
		for a in args:
			if a is Dictionary and a.has("fruit"):
				resolved.append(tr(str(a["fruit"]).capitalize()))
			else:
				resolved.append(a)
		return tr(key) % resolved
	return str(spec)


## Free-sample feedback: same construction Pedestrian._feedback_text used
## (perfect vs joined complaint lines), run on the receiving peer so it
## renders in that peer's language.
func _fb_spec_text(fb: Dictionary) -> String:
	var complaints: Array = fb.get("complaints", [])
	if complaints.is_empty():
		return tr("Mmm, perfect! Thanks!")
	var lines := get_feedback_lines(complaints, fb.get("deltas", fb))
	var joined := join_feedback_lines(lines)
	if joined == "":
		return tr("Hmm, something isn't right.")
	return "Hmm, " + joined.substr(0, 1).to_lower() + joined.substr(1)


## Customer outcome feedback with evaluations passed in — mirrors
## Customer._feedback_for_outcome but resolvable on any peer.
func outcome_feedback_text(outcome: String, evaluations: Array) -> String:
	match outcome:
		"happy":
			return tr("Delicious!")
		"too_expensive":
			return tr("Too expensive.")
		"wrong_order":
			return tr("That's not what I ordered.")
		"timeout":
			return tr("This takes too long, I have places to be!")
		_:
			return format_feedback(evaluations) if FEEDBACK_LINES.has(outcome) else ""


func format_feedback(evaluations: Array) -> String:
	# Feedback only describes the last cup served — per-cup labels made
	# multi-cup orders produce walls of text nobody reads.
	# Prefer the last cup; if it was clean, fall back to the most recent cup
	# that had complaints — an unhappy multi-cup customer whose final cup
	# was fine used to answer "Delicious!" (and untranslated at that).
	for i in range(evaluations.size() - 1, -1, -1):
		var eval: Dictionary = evaluations[i]
		var lines := get_feedback_lines(eval.get("complaints", []), eval)
		if not lines.is_empty():
			return join_feedback_lines(lines)
	return tr("Delicious!")


func get_verdict_string(recipe: Dictionary, temperature: float) -> String:
	## Human-readable summary for debug panel.
	var fruit_type: String = recipe.get("fruit_type", "")
	var fruit_count: float = recipe.get("fruit_count", recipe.get("lemons", 0.0))
	var water: float = recipe.get("water", 0.0)
	var sugar: float = recipe.get("sugar", 0.0)
	var ice: float = recipe.get("ice", 0.0)
	var liquid: float = fruit_count + water

	if liquid <= 0.0:
		return "FAIL: empty pitcher"

	if fruit_count <= 0.0 and water > 0.0:
		return "Just water"

	var mgr := _get_manager()
	if mgr == null:
		return "FAIL: RecipeManager not found"

	var data: IngredientData = mgr.get_ingredient_data(fruit_type)
	if data == null:
		return "FAIL: unknown fruit type"

	var ideal_ice: float = mgr.get_ideal_ice(temperature)
	var f_delta: float = absf(fruit_count - data.ideal_fruit_count)
	var s_delta: float = absf(sugar - data.get_ideal_sugar_for(fruit_count))
	var i_delta: float = absf(ice - ideal_ice)

	var f_chance: float = mgr.get_unhappy_chance_fruit(fruit_type, fruit_count) * 100.0
	var s_chance: float = mgr.get_unhappy_chance_sugar(fruit_type, sugar, fruit_count) * 100.0
	var i_chance: float = mgr.get_unhappy_chance_ice(ice, temperature) * 100.0

	return "%s  Fruit: %.1f off (%d%%)  Sugar: %.1f off (%d%%)  Ice: %.1f off (%d%%)" % [
		data.display_name,
		f_delta,
		roundi(f_chance),
		s_delta,
		roundi(s_chance),
		i_delta,
		roundi(i_chance),
	]

# --- Helpers ---
