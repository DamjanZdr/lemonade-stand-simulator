extends Node
## Holds all live game data. Updated via EventBus signals only.

const FRUIT_TYPES: Array[String] = [
	"lemon",
	"raspberry",
	"strawberry",
	"blueberry",
	"peach",
	"watermelon",
]

## Game mode enum. Stored in save data and read by the lobby to determine
## how many stands to show and how players are assigned.
enum GameMode {
	SOLO,
	COOP,
	VERSUS,
}

## The current game mode. Set when creating/loading a save.
var game_mode: GameMode = GameMode.COOP


func normalize_game_mode(mode: int) -> GameMode:
	return GameMode.COOP if mode == GameMode.SOLO else mode as GameMode


var money: float
var popularity: float
var temperature: float
var stand_name: String = "Lemonade Stand"
var prices: Dictionary = { }
var recipes: Dictionary = { }
var ice_degrees_per_scoop: float = 4.0
var feedback_tier: int
var _debug_popularity: float = -1.0

## Supporter DLC ("When Life Gives You Lemons - DUCK"). Queried from
## Steam at startup by NetworkManager; editor runs get it for free so
## the feature can be tested without entitlements.
const DUCK_DLC_APP_ID := 5601170
## Editor runs get the duck for free so the feature can be tested
## without Steam entitlements — exported builds start false and are
## filled in by NetworkManager._check_duck_dlc() after Steam init.
var has_duck_dlc: bool = OS.has_feature("editor")

# Dev panel toggles for house coloring.
var color_roofs: bool = false
var color_walls: bool = true

var customers_served_happy: int = 0
var customers_lost: int = 0

# Lifetime analytics
var total_customers_served: int = 0
var total_cups_sold: int = 0
var total_money_earned: float = 0.0
var total_money_earned_from_sales: float = 0.0
var total_money_spent: float = 0.0
var highest_purchase: float = 0.0
var highest_money: float = 0.0


func _ready() -> void:
	# Defaults only — the host explicitly loads a save via SaveManager
	# (start_new_game or load_existing_game) from the Host menu. Clients
	# receive state from the host via RPCs. Do NOT auto-load here.
	money = Balancing.STARTING_MONEY
	popularity = Balancing.STARTING_POPULARITY
	temperature = Balancing.TEMP_DEFAULT
	init_default_prices()
	init_default_recipes()
	feedback_tier = 0
	highest_money = money

	EventBus.debug_add_money.connect(_on_debug_add_money)
	EventBus.debug_set_temperature.connect(_on_debug_set_temperature)
	EventBus.debug_set_feedback_tier.connect(_on_debug_set_feedback_tier)
	EventBus.debug_set_popularity.connect(
		func(v: float):
			set_popularity(clampf(v, 0.0, Balancing.MAX_POPULARITY)),
	)
	# NOTE: change_finalized and customer_served are deliberately NOT
	# connected here anymore. With more than one StandUnit in the world,
	# blindly crediting money/popularity for every sale regardless of
	# which stand it was for would leak into this (primary/legacy) stand's
	# totals even when the sale was actually for a different stand.
	# customer.gd now explicitly routes each sale: to GameState directly
	# (calling add_money()/on_customer_served() below) when the customer
	# belongs to the primary stand (or no stand, e.g. a debug-spawned
	# customer), or to that specific StandUnit's own add_money()/
	# on_customer_served() otherwise.
	EventBus.price_changed.connect(_on_price_changed)
	EventBus.recipe_changed.connect(_on_recipe_changed)
	EventBus.weather_changed.connect(_on_weather_changed)

	# Auto-save whenever key state changes.
	EventBus.money_changed.connect(
		func(_v: float):
			EventBus.game_saved.emit(),
	)
	EventBus.popularity_changed.connect(
		func(_v: float):
			EventBus.game_saved.emit(),
	)
	EventBus.day_phase_changed.connect(_on_day_phase_changed)
	EventBus.feedback_tier_changed.connect(
		func(_v: int):
			EventBus.game_saved.emit(),
	)
	EventBus.game_reset.connect(_on_game_reset)


func add_money(amount: float) -> void:
	money += amount
	total_money_earned += amount
	if money > highest_money:
		highest_money = money
	AchievementManager.check_game_state_thresholds()
	EventBus.money_changed.emit(money)


func add_money_from_sale(amount: float) -> void:
	add_money(amount)
	total_money_earned_from_sales += amount
	if amount > highest_purchase:
		highest_purchase = amount
	AchievementManager.check_game_state_thresholds()


func spend_money(amount: float) -> bool:
	if money < amount:
		return false
	money -= amount
	total_money_spent += amount
	AchievementManager.check_game_state_thresholds()
	EventBus.money_changed.emit(money)
	return true


func set_popularity(value: float) -> void:
	popularity = clampf(value, 0.0, Balancing.MAX_POPULARITY)
	EventBus.popularity_changed.emit(popularity)


func _on_debug_add_money(amount: float) -> void:
	add_money(amount)


func _on_debug_set_temperature(temp: float) -> void:
	temperature = clampf(temp, Balancing.TEMP_MIN, Balancing.TEMP_MAX)
	EventBus.weather_changed.emit(temperature)


func _on_debug_set_feedback_tier(tier: int) -> void:
	feedback_tier = clampi(tier, 0, 2)
	EventBus.feedback_tier_changed.emit(feedback_tier)


func _on_change_finalized(earned: float) -> void:
	add_money(earned)


func get_price(fruit_type: String) -> float:
	return prices.get(fruit_type, 1.50)


func set_price(fruit_type: String, new_price: float) -> void:
	prices[fruit_type] = new_price
	EventBus.price_changed.emit(fruit_type, new_price)


func _on_price_changed(fruit_type: String, new_price: float) -> void:
	prices[fruit_type] = new_price


func _on_recipe_changed(fruit_type: String, recipe: Dictionary) -> void:
	recipes[fruit_type] = recipe


func _on_weather_changed(temp: float) -> void:
	temperature = temp


## Public (unlike the other _on_* handlers here) because customer.gd now
## calls this directly for the primary stand instead of GameState listening
## to EventBus.customer_served globally — see the note above _ready().
func on_customer_served(
	_customer: Node,
	outcome: String,
	pop_delta: float,
	cups_served: int = 1,
) -> void:
	total_customers_served += 1
	if outcome != "timeout":
		total_cups_sold += cups_served
	if outcome == "happy":
		customers_served_happy += 1
	else:
		customers_lost += 1
	set_popularity(popularity + pop_delta)
	AchievementManager.check_game_state_thresholds()


func _on_day_phase_changed(phase: int, _day: int) -> void:
	if phase == DayManager.Phase.EVENING:
		EventBus.game_saved.emit()
	elif phase == DayManager.Phase.MORNING:
		# Reset daily stats
		customers_served_happy = 0
		customers_lost = 0


func _default_recipe_for(_fruit_type: String) -> Dictionary:
	# Unconfigured — recipes only exist once the player writes them on the
	# board. Returning the ideal values here made every board show the
	# perfect recipe from day one and poisoned the discovery comparison.
	return { }


func get_recipe(fruit_type: String) -> Dictionary:
	return recipes.get(fruit_type, _default_recipe_for(fruit_type))


func set_recipe(fruit_type: String, recipe: Dictionary) -> void:
	recipes[fruit_type] = recipe.duplicate()
	EventBus.recipe_changed.emit(fruit_type, recipes[fruit_type])


func init_default_prices() -> void:
	for ft in FRUIT_TYPES:
		var res := load("res://resources/data/" + ft + ".tres") as IngredientData
		if res:
			# start_price (when set) is the opening price; ideal_price
			# stays the ideal anchor customers compare against.
			prices[ft] = (res.start_price if res.start_price > 0.0 else res.ideal_price)
		else:
			prices[ft] = 1.50


func init_default_recipes() -> void:
	for ft in FRUIT_TYPES:
		recipes[ft] = _default_recipe_for(ft)


func _on_game_reset() -> void:
	_debug_popularity = -1.0

## Dev tools gate — debug panel/console check this in release builds.
var DEV_TOOLS := false
