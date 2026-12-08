class_name StandUnit
extends Node3D
## A single, self-contained lemonade stand: counter, price board, delivery
## grid/marker, thermometer, water dispenser, and customer queue markers —
## AND its own independent economy (money, prices, recipes, popularity,
## upgrades, inventory). Two StandUnit instances can run side-by-side with
## fully separate economies; nothing here is shared between stands.
##
## Signals below are LOCAL to this stand (not the global EventBus). Code
## that cares about "my stand" connects directly to that stand's StandUnit
## signals — there is no filtering needed, because you simply never connect
## to another stand's signals.
##
## Cross-stand interactions (e.g. stealing a cup from a rival stand) are
## handled by code that holds references to both StandUnit instances and
## calls methods directly on each (e.g. `other_stand.remove_cup()` then
## `my_stand.add_cup()`), not through these per-stand signals.
##
## NOTE: This is Stage A of the Phase 2 migration. GameState/Inventory/
## UpgradeManager/DeliverySystem still exist as global autoloads and are
## still the actual source of truth used by the running game. This class
## currently only mirrors their API additively — nothing yet reads from or
## writes to it. Migrating each consumer (HUD, price board, save system,
## etc.) to use a specific StandUnit instead of the globals is future work,
## tracked in the plan file.

const FRUIT_TYPES: Array[String] = [
	"lemon",
	"raspberry",
	"strawberry",
	"blueberry",
	"peach",
	"watermelon",
]

signal money_changed(new_amount: float)
signal price_changed(fruit_type: String, new_price: float)
signal recipe_changed(fruit_type: String, recipe: Dictionary)
signal popularity_changed(new_rating: float)
signal feedback_tier_changed(new_tier: int)
signal stand_name_changed(new_name: String)
signal npc_collection_changed(collection: Dictionary)
signal open_state_changed(open: bool)

## Which peer (network) or debug slot controls this stand. -1 = uncontrolled
## (AI/empty). Set by whatever assigns players to stands (lobby, debug
## Tab-switch in Stage A, etc.) — this class doesn't decide that itself.
var controller_id: int = -1

## TEMPORARY (Stage A migration): true for exactly one StandUnit — the
## original stand that existed before multi-stand support — so it stays
## mirrored to/from the legacy global GameState/EventBus for systems that
## haven't been migrated yet (upgrades UI, shop/phone purchases, debug
## panel, save/load). A second (or third, ...) StandUnit must NOT mirror
## the legacy globals — it needs to be a fully independent economy from
## the start, or its money/prices would leak into/from the primary stand's.
## Set to true only on the primary StandUnit's node in the scene.
@export var is_legacy_primary: bool = false

var money: float = 0.0
var popularity: float = Balancing.STARTING_POPULARITY
var feedback_tier: int = 0
var prices: Dictionary = { }
var recipes: Dictionary = { }
var ice_degrees_per_scoop: float = 4.0
## Synchronized and persisted stand-owned tutorial/mastery state.
var onboarding_progress: Dictionary = { }
## True once this peer holds authoritative stand data — always for the
## host/solo, for clients only after the first _apply_state push. Used to
## keep join-time state replay from re-triggering announcements, demo
## completion, and achievements the joiner wasn't present for.
var _received_authoritative_state: bool = false
var stand_display_name: String = ""
## Whether the flip sign says OPEN — pedestrians only convert to this
## stand while it's open. New stands start closed so the onboarding step
## ("flip the sign") is real; loaded saves restore their own value.
var is_open: bool = false

## Mirrors UpgradeManager.purchased_nodes (node_name -> true) for this
## stand. The upgrade TREE STRUCTURE (tree_nodes, connections, positions,
## definitions) is legitimately shared/global — same tree exists for every
## stand — only which nodes are purchased is per-stand data. See the
## TEMPORARY bridge note in _ready() for how this is kept in sync for now.
var purchased_upgrade_nodes: Dictionary = { }

var customers_served_happy: int = 0
var customers_lost: int = 0
var total_customers_served: int = 0
var total_cups_sold: int = 0
var total_money_earned: float = 0.0
var total_money_earned_from_sales: float = 0.0
var total_money_spent: float = 0.0
var highest_purchase: float = 0.0
var highest_money: float = 0.0

## Daily stats reset each morning. Captured into last_day_stats at end_day.
var day_revenue: float = 0.0
var day_income_recycling: float = 0.0
var day_income_trash: float = 0.0
var day_customers_arrived: int = 0
var day_customers_bought: int = 0
var day_happy: int = 0
var day_complaints_fruit: int = 0
var day_complaints_sugar: int = 0
var day_complaints_ice: int = 0
var day_timeouts: int = 0
var day_too_expensive: int = 0
var day_wrong_order: int = 0
var day_scams: int = 0
var day_costs: float = 0.0
var day_start_popularity: float = Balancing.STARTING_POPULARITY
var last_day_stats: Dictionary = { }
## All-time stats accumulated in finish_day() (same keys as last_day_stats).
var lifetime_stats: Dictionary = { }

## Achievement / mastery counters (synced via STATE_PROPS).
var total_fruit_pressed: int = 0
## fruit_type -> true for every perfected recipe that has been set on the board.
var perfect_recipes_set: Dictionary = { }

@onready var delivery_grid: DeliveryGrid = $DeliveryGrid as DeliveryGrid
@onready var delivery_marker: Marker3D = $DeliveryMarker
@onready var queue_marker_active: Marker3D = $QueueMarkerActive
@onready var queue_marker_1: Marker3D = $QueueMarker1
@onready var queue_marker_2: Marker3D = $QueueMarker2
@onready var price_board: Node3D = $PriceBoard
@onready var thermometer: Node3D = get_node_or_null("Thermometer") as Node3D
@onready var water_dispenser: Node3D = $WaterDispenser
@onready var stand_mesh: Node3D = $Stand
@onready var _sign_label: Label3D = get_node_or_null("Stand/stand/SignLabel")


## Networked (Stage B): host-authoritative stand state. Instead of a
## MultiplayerSynchronizer (which only works reliably for nodes spawned
## via MultiplayerSpawner, not static scene nodes loaded independently
## on each peer), we use simple RPCs: the host applies mutations locally
## and broadcasts the new state to all clients via push_state().
## See _setup_replication() and the request_* / _rpc_* methods below.
const STATE_PROPS: Array[String] = [
	"money",
	"popularity",
	"feedback_tier",
	"prices",
	"recipes",
	"ice_degrees_per_scoop",
	"customers_served_happy",
	"customers_lost",
	"total_customers_served",
	"total_cups_sold",
	"total_money_earned",
	"total_money_earned_from_sales",
	"total_money_spent",
	"highest_purchase",
	"highest_money",
	"total_fruit_pressed",
	"perfect_recipes_set",
	"onboarding_progress",
	"stand_display_name",
	"last_day_stats",
	"lifetime_stats",
	"is_open",
]


func _setup_replication() -> void:
	# Host-authoritative: peer 1 always owns stand state, regardless of
	# which player is "assigned" to play this stand (see controller_id).
	set_multiplayer_authority(1)


## Called by the host after any local state mutation to push the new
## values to all clients. Clients receive it via _apply_state() and
## update their local copy + emit signals so UI (HUD, price board, etc.)
## refreshes. Only the host calls this; only clients apply it (the host
## already has the correct values locally).
func push_state(peer_id: int = 0) -> void:
	# Guard: if no multiplayer peer is assigned (e.g. loading a save
	# from the main menu before hosting), skip the RPC entirely.
	if not multiplayer.has_multiplayer_peer():
		return
	if not is_multiplayer_authority():
		return
	if multiplayer.get_peers().is_empty():
		return
	var args: Array = [
		money,
		popularity,
		feedback_tier,
		prices.duplicate(true),
		recipes.duplicate(true),
		ice_degrees_per_scoop,
		customers_served_happy,
		customers_lost,
		total_customers_served,
		total_cups_sold,
		total_money_earned,
		total_money_earned_from_sales,
		total_money_spent,
		highest_purchase,
		highest_money,
		total_fruit_pressed,
		perfect_recipes_set.duplicate(true),
		onboarding_progress.duplicate(true),
		stand_display_name,
		purchased_upgrade_nodes.duplicate(true),
		last_day_stats.duplicate(true),
		lifetime_stats.duplicate(true),
		is_open,
	]
	# peer_id 0 = broadcast to everyone; otherwise target one peer (e.g.
	# a late joiner re-pulling state after its world finishes loading).
	if peer_id == 0:
		_apply_state.rpc.callv(args)
	else:
		_apply_state.rpc_id.callv([peer_id] + args)


@rpc("authority", "call_local", "reliable")
func _apply_state(
	new_money: float,
	new_popularity: float,
	new_feedback_tier: int,
	new_prices: Dictionary,
	new_recipes: Dictionary,
	new_ice_degrees_per_scoop: float,
	new_customers_served_happy: int,
	new_customers_lost: int,
	new_total_customers_served: int,
	new_total_cups_sold: int,
	new_total_money_earned: float,
	new_total_money_earned_from_sales: float,
	new_total_money_spent: float,
	new_highest_purchase: float,
	new_highest_money: float,
	new_total_fruit_pressed: int,
	new_perfect_recipes_set: Dictionary,
	new_onboarding_progress: Dictionary,
	new_stand_display_name: String,
	new_purchased_upgrade_nodes: Dictionary,
	new_last_day_stats: Dictionary,
	new_lifetime_stats: Dictionary,
	new_is_open: bool,
) -> void:
	if is_multiplayer_authority():
		return # Host already has correct values; don't overwrite
	var first_apply := not _received_authoritative_state
	var changed_money := not is_equal_approx(money, new_money)
	var changed_pop := not is_equal_approx(popularity, new_popularity)
	var changed_tier := feedback_tier != new_feedback_tier
	var had_onboarding_state := not onboarding_progress.is_empty()
	var old_discoveries: Dictionary = onboarding_progress.get("discovered_recipes", { }).duplicate()
	var old_ice_discovery = onboarding_progress.get("discovered_ice_ratio")
	# Detect per-fruit price/recipe changes so we can emit the right signals
	var changed_prices: Array[String] = []
	for ft in new_prices:
		if not is_equal_approx(prices.get(ft, -1.0), new_prices[ft]):
			changed_prices.append(ft)
	var changed_recipes: Array[String] = []
	for ft in new_recipes:
		var old_r: Dictionary = recipes.get(ft, { })
		var new_r: Dictionary = new_recipes[ft]
		if old_r.get("fruit_count", 0.0) != new_r.get("fruit_count", 0.0) \
				or old_r.get("sugar", 0.0) != new_r.get("sugar", 0.0):
			changed_recipes.append(ft)
	money = new_money
	popularity = new_popularity
	feedback_tier = new_feedback_tier
	prices = new_prices
	recipes = new_recipes
	ice_degrees_per_scoop = new_ice_degrees_per_scoop
	customers_served_happy = new_customers_served_happy
	customers_lost = new_customers_lost
	total_customers_served = new_total_customers_served
	total_cups_sold = new_total_cups_sold
	total_money_earned = new_total_money_earned
	total_money_earned_from_sales = new_total_money_earned_from_sales
	total_money_spent = new_total_money_spent
	highest_purchase = new_highest_purchase
	highest_money = new_highest_money
	total_fruit_pressed = new_total_fruit_pressed
	perfect_recipes_set = new_perfect_recipes_set.duplicate(true)
	onboarding_progress = new_onboarding_progress.duplicate(true)
	last_day_stats = new_last_day_stats.duplicate(true)
	var changed_open := is_open != new_is_open
	var old_npc_collection: Dictionary = lifetime_stats.get("npc_collection", { })
	lifetime_stats = new_lifetime_stats.duplicate(true)
	is_open = new_is_open
	if changed_open:
		open_state_changed.emit(is_open)
	var new_npc_collection: Dictionary = lifetime_stats.get("npc_collection", { })
	if new_npc_collection != old_npc_collection:
		npc_collection_changed.emit(get_npc_collection())
	_received_authoritative_state = true
	# Sync per-stand unlocks. Notify local UI (price/recipe boards) if they changed.
	var old_unlocks: Dictionary = purchased_upgrade_nodes.duplicate(true)
	purchased_upgrade_nodes = new_purchased_upgrade_nodes.duplicate(true)
	if not old_unlocks.is_empty() and not old_unlocks == purchased_upgrade_nodes:
		EventBus.upgrade_purchased.emit(0, 0.0)
	if stand_display_name != new_stand_display_name:
		stand_display_name = new_stand_display_name
		set_stand_name(stand_display_name)
		stand_name_changed.emit(stand_display_name)
	OnboardingManager.stand_progress_changed.emit(self, onboarding_progress.duplicate(true))
	var new_discoveries: Dictionary = onboarding_progress.get("discovered_recipes", { })
	for fruit in new_discoveries:
		if first_apply or not had_onboarding_state or old_discoveries.has(fruit):
			continue
		var found: Dictionary = new_discoveries[fruit]
		OnboardingManager.discovery_announced.emit(
			self,
			"Perfect %s Recipe Found" % str(fruit).capitalize(),
			"%s %s · %s sugar"
			% [
				str(int(found.get("fruit_count", 0.0))),
				str(fruit).capitalize(),
				str(int(found.get("sugar", 0.0))),
			],
		)
	var new_ice_discovery = onboarding_progress.get("discovered_ice_ratio")
	if (
		not first_apply and had_onboarding_state
		and old_ice_discovery == null and new_ice_discovery != null
	):
		OnboardingManager.discovery_announced.emit(
			self,
			"Perfect Ice Ratio Found",
			"1 cube every %s degrees" % str(int(new_ice_discovery)),
		)
	if changed_money:
		money_changed.emit(money)
	if changed_pop:
		popularity_changed.emit(popularity)
	if changed_tier:
		feedback_tier_changed.emit(feedback_tier)
	for ft in changed_prices:
		price_changed.emit(ft, prices[ft])
	for ft in changed_recipes:
		recipe_changed.emit(ft, recipes[ft])
		# Keep the global GameState in sync so other systems (morning hub,
		# save manager, etc.) see the new recipe on clients too — but only
		# for the legacy primary stand; a versus rival's recipes must not
		# leak into the global view.
		if is_legacy_primary:
			GameState.set_recipe(ft, recipes[ft])

	# Every peer checks achievements for its own stand when authoritative
	# state arrives. On the first push after joining, the synced totals are
	# recorded as the baseline instead — only progress made while this
	# player is present counts toward their unlocks.
	# Baselines exist only for joining clients, so a late joiner doesn't
	# inherit progress they weren't present for. The host is present for
	# their stand's entire lifetime — baselining them here would scope every
	# cumulative achievement to the current session, since the first push
	# after each save load re-baselines at the loaded totals.
	# Achievements read the stand's own lifetime counters directly — no
	# baselines. A co-op partner's progress persists on their stand across
	# sessions; re-baselining at every join reset their effective progress
	# to zero and put cumulative achievements permanently out of reach.
	AchievementManager.check_stand_thresholds(self)


## Reset this stand to its pristine starting state. Called when starting a
## brand-new game so a previous session's money/recipes don't carry over.
func reset_to_starting_state() -> void:
	_received_authoritative_state = false
	money = Balancing.STARTING_MONEY
	popularity = Balancing.STARTING_POPULARITY
	feedback_tier = 0
	customers_served_happy = 0
	customers_lost = 0
	total_customers_served = 0
	total_cups_sold = 0
	total_money_earned = 0.0
	total_money_earned_from_sales = 0.0
	total_money_spent = 0.0
	highest_purchase = 0.0
	highest_money = money
	total_fruit_pressed = 0
	perfect_recipes_set.clear()
	last_day_stats = { }
	lifetime_stats = { }
	is_open = false
	reset_daily_stats()
	init_default_prices()
	init_default_recipes()
	purchased_upgrade_nodes.clear()
	if is_legacy_primary:
		GameState.money = money
		GameState.popularity = popularity
		GameState.init_default_prices()
		GameState.init_default_recipes()
		GameState.feedback_tier = feedback_tier
		GameState.customers_served_happy = customers_served_happy
		GameState.customers_lost = customers_lost
		GameState.total_customers_served = total_customers_served
		GameState.total_cups_sold = total_cups_sold
		GameState.total_money_earned = total_money_earned
		GameState.total_money_earned_from_sales = total_money_earned_from_sales
		GameState.total_money_spent = total_money_spent
		GameState.highest_purchase = highest_purchase
		GameState.highest_money = highest_money
	AchievementManager.check_stand_thresholds(self)
	money_changed.emit(money)
	popularity_changed.emit(popularity)


func _ready() -> void:
	add_to_group("stand")
	_setup_replication()
	init_default_prices()
	init_default_recipes()
	highest_money = money
	if not EventBus.day_phase_changed.is_connected(_on_day_phase_for_assistants):
		EventBus.day_phase_changed.connect(_on_day_phase_for_assistants)
	if not EventBus.upgrade_purchased.is_connected(_on_upgrade_purchased_for_assistants):
		EventBus.upgrade_purchased.connect(_on_upgrade_purchased_for_assistants)

	if not is_legacy_primary:
		# Clean, fully independent stand — no legacy bridge, no GameState
		# involvement at all. Give it starting money and popularity from Balancing.
		money = Balancing.STARTING_MONEY
		popularity = Balancing.STARTING_POPULARITY
		highest_money = money
		return

	# On clients, GameState is an unsynced local default (starting money,
	# never updated by the host) — mirroring it here and via the EventBus
	# bridge below would clobber the host-pushed stand state every time a
	# client-side system emits EventBus.money_changed. Client stand state
	# arrives exclusively through _apply_state().
	if multiplayer.has_multiplayer_peer() and not is_multiplayer_authority():
		return

	# Sync the initial value — GameState.money is already correctly set by
	# the time this runs (starting money or loaded save applied during its
	# own _ready(), which as an autoload always runs before this node's),
	# but it doesn't emit money_changed for that initial assignment, so we
	# read it directly here rather than waiting for the first future change.
	money = GameState.money
	total_money_earned_from_sales = GameState.total_money_earned_from_sales
	highest_purchase = GameState.highest_purchase
	ice_degrees_per_scoop = GameState.ice_degrees_per_scoop
	highest_money = maxf(highest_money, money)

	# TEMPORARY migration bridge (primary stand only): many systems still
	# read/write GameState.money directly (upgrades, shop/phone purchases,
	# debug panel, save/load, day summary) rather than going through
	# StandUnit yet. All of those paths ultimately re-emit the global
	# EventBus.money_changed signal with the new total, so mirror that
	# value here rather than GameState.money's actual source of truth.
	# Once each of those systems is migrated to operate on a specific
	# StandUnit directly (tracked in the plan), this bridge — and
	# GameState's money field entirely — should be removed.
	EventBus.money_changed.connect(_on_global_money_changed_bridge)

	# Same reasoning for prices: customer.gd still charges based on
	# GameState.get_price() at checkout, and morning_hub/debug_panel/
	# save_manager still read/write GameState.prices directly. Mirror
	# both directions until those are migrated too.
	for ft in FRUIT_TYPES:
		prices[ft] = GameState.get_price(ft)
	EventBus.price_changed.connect(_on_global_price_changed_bridge)

	# Popularity: same bridging approach. NOTE: on_customer_served() below is
	# NOT wired to EventBus.customer_served here on purpose — GameState's own
	# listener remains the sole place popularity/stats are actually computed
	# for now (avoiding double-counting), and we just mirror the resulting
	# value. Once there are multiple stands, customer_served needs to route
	# to the correct stand's on_customer_served() directly instead — that's
	# deferred until the second stand exists (tracked in the plan).
	popularity = GameState.popularity
	EventBus.popularity_changed.connect(_on_global_popularity_changed_bridge)

	# Upgrades: UpgradeManager.purchased_nodes remains the actual source of
	# truth for now (the upgrade tree UI reads/writes it directly in many
	# places). Mirror the whole dict here so future per-stand consumers
	# (e.g. is_fruit_unlocked checks scoped to a specific stand) already
	# have something to read. Once a second stand exists and purchases
	# genuinely need to diverge per stand, UpgradeManager's purchase logic
	# itself should be parameterized by stand instead of this mirror.
	purchased_upgrade_nodes = UpgradeManager.get_purchased_for_stand(name).duplicate()
	EventBus.upgrade_purchased.connect(_on_global_upgrade_purchased_bridge)


## True when this peer is a connected client. Checked inside the bridge
## callbacks rather than at connect time because _ready() can run at the
## main menu — before any multiplayer peer exists — so a connect-time
## guard can't tell "solo" from "client that hasn't joined yet". A client
## that joined later still has this bridge connected, and its GameState is
## an unsynced local default ($150) that would clobber the host-pushed
## stand state on every EventBus emit.
func _is_remote_client() -> bool:
	return multiplayer.has_multiplayer_peer() and not is_multiplayer_authority()


## Whether this peer's stand data is authoritative yet. Hosts/solo are
## authoritative immediately; a multiplayer client only becomes so after
## the first _apply_state push from the host — signals emitted before
## that carry default progress and must not drive UI celebrations.
func has_authoritative_state() -> bool:
	return _received_authoritative_state or not _is_remote_client()


func _on_global_money_changed_bridge(new_amount: float) -> void:
	if _is_remote_client():
		return
	if is_equal_approx(new_amount, money):
		return
	money = new_amount
	if money > highest_money:
		highest_money = money
	money_changed.emit(money)
	push_state()


func _on_global_price_changed_bridge(fruit_type: String, new_price: float) -> void:
	if _is_remote_client():
		return
	if is_equal_approx(prices.get(fruit_type, -1.0), new_price):
		return
	prices[fruit_type] = new_price
	price_changed.emit(fruit_type, new_price)
	push_state()


func _on_global_popularity_changed_bridge(new_rating: float) -> void:
	if _is_remote_client():
		return
	if is_equal_approx(new_rating, popularity):
		return
	popularity = new_rating
	popularity_changed.emit(popularity)
	push_state()


func _on_global_upgrade_purchased_bridge(_upgrade_id: int, _cost: float) -> void:
	if _is_remote_client():
		return
	purchased_upgrade_nodes = UpgradeManager.get_purchased_for_stand(name).duplicate()
	push_state()


## Whether a fruit is unlocked for *this* stand. Boards/UI near this stand
## should use this instead of the global UpgradeManager active set, which
## can temporarily belong to another stand during a remote purchase.
func is_fruit_unlocked(fruit: String) -> bool:
	if fruit == "lemon":
		return true
	# Progress-bar claims write 'claimed' levels, not purchased_upgrade_nodes —
	# check both so claiming actually unlocks the fruit on boards/shop/UI.
	if UpgradeManager.is_fruit_unlocked_for_stand(fruit, self):
		return true
	var unlock_id := fruit + "_unlock"
	for node_name in purchased_upgrade_nodes.keys():
		var data: Dictionary = UpgradeManager.tree_nodes.get(node_name, { })
		if data.get("upgrade_id", "") == unlock_id:
			return true
	return false


func init_default_prices() -> void:
	for ft in FRUIT_TYPES:
		if prices.has(ft) and prices[ft] != 0.0:
			continue
		var res := load("res://resources/data/" + ft + ".tres") as IngredientData
		if res == null:
			prices[ft] = 1.50
			continue
		# start_price is the price the stand opens with; when unset (0) the
		# ideal_price is used so non-tutorial fruits start fairly.
		prices[ft] = res.start_price if res.start_price > 0.0 else res.ideal_price


func init_default_recipes() -> void:
	# Recipes start unconfigured ({}) — the board shows "?" until the player
	# writes values, and recipe discovery only triggers on a recipe the
	# player actually set (an empty dict never equals a discovered recipe).
	for ft in FRUIT_TYPES:
		if not recipes.has(ft) or recipes[ft].is_empty():
			recipes[ft] = { }


func _default_recipe_for(_fruit_type: String) -> Dictionary:
	return { }

## --- Economy API (mirrors GameState's public methods) ---


func add_money(amount: float) -> void:
	money += amount
	total_money_earned += amount
	if money > highest_money:
		highest_money = money
	money_changed.emit(money)
	if is_legacy_primary:
		# Write through to GameState — the save file persists
		# GameState.money, so a stand-only change would be lost on
		# reload. Same pattern as set_price/set_recipe. The resulting
		# EventBus.money_changed loops back through the bridge, which
		# early-returns because the values already match.
		GameState.add_money(amount)
	push_state()


func add_money_from_sale(amount: float) -> void:
	add_money(amount)
	total_money_earned_from_sales += amount
	if amount > highest_purchase:
		highest_purchase = amount
	if is_legacy_primary:
		GameState.total_money_earned_from_sales = total_money_earned_from_sales
		GameState.highest_purchase = highest_purchase
	AchievementManager.check_stand_thresholds(self)
	push_state()


func spend_money(amount: float, _category: String = "") -> bool:
	if money < amount:
		return false
	money -= amount
	total_money_spent += amount
	day_costs += amount
	money_changed.emit(money)
	if is_legacy_primary:
		GameState.spend_money(amount)
	if amount > 0.0:
		record_progress("supply_spend", amount)
		UpgradeManager.progress_changed.emit(self)
	else:
		push_state()
		AchievementManager.check_stand_thresholds(self)
	return true


## In-progress day counters as a plain Dictionary — persisted in the save
## so a mid-day quit doesn't wipe the day's sales/complaints/costs.
func collect_day_progress() -> Dictionary:
	return {
		"day_revenue": day_revenue,
		"day_income_recycling": day_income_recycling,
		"day_income_trash": day_income_trash,
		"day_customers_arrived": day_customers_arrived,
		"day_customers_bought": day_customers_bought,
		"day_happy": day_happy,
		"day_complaints_fruit": day_complaints_fruit,
		"day_complaints_sugar": day_complaints_sugar,
		"day_complaints_ice": day_complaints_ice,
		"day_timeouts": day_timeouts,
		"day_too_expensive": day_too_expensive,
		"day_wrong_order": day_wrong_order,
		"day_scams": day_scams,
		"day_costs": day_costs,
		"day_start_popularity": day_start_popularity,
	}


func apply_day_progress(d: Dictionary) -> void:
	day_revenue = float(d.get("day_revenue", 0.0))
	day_income_recycling = float(d.get("day_income_recycling", 0.0))
	day_income_trash = float(d.get("day_income_trash", 0.0))
	day_customers_arrived = int(d.get("day_customers_arrived", 0))
	day_customers_bought = int(d.get("day_customers_bought", 0))
	day_happy = int(d.get("day_happy", 0))
	day_complaints_fruit = int(d.get("day_complaints_fruit", 0))
	day_complaints_sugar = int(d.get("day_complaints_sugar", 0))
	day_complaints_ice = int(d.get("day_complaints_ice", 0))
	day_timeouts = int(d.get("day_timeouts", 0))
	day_too_expensive = int(d.get("day_too_expensive", 0))
	day_wrong_order = int(d.get("day_wrong_order", 0))
	day_scams = int(d.get("day_scams", 0))
	day_costs = float(d.get("day_costs", 0.0))
	day_start_popularity = float(
		d.get("day_start_popularity", Balancing.STARTING_POPULARITY)
	)


## Snapshot the finished day's stats into last_day_stats (synced via push_state).
func finish_day() -> void:
	var income := day_revenue + day_income_recycling + day_income_trash
	last_day_stats = {
		"day": DayManager.day_number,
		"stand_name": stand_display_name if stand_display_name != "" else name,
		"pedestrians": DayManager.day_pedestrians,
		"customers_arrived": day_customers_arrived,
		"customers_bought": day_customers_bought,
		"happy": day_happy,
		"complaints_fruit": day_complaints_fruit,
		"complaints_sugar": day_complaints_sugar,
		"complaints_ice": day_complaints_ice,
		"timeouts": day_timeouts,
		"too_expensive": day_too_expensive,
		"wrong_order": day_wrong_order,
		"scams": day_scams,
		"costs": day_costs,
		"sales": day_revenue,
		"recycling": day_income_recycling,
		"trash": day_income_trash,
		"income": income,
		"profit": income - day_costs,
		"popularity": popularity,
		"popularity_delta": popularity - day_start_popularity,
	}
	# Accumulate into lifetime totals (all keys except identity/popularity).
	for k in last_day_stats:
		if k in ["day", "stand_name", "popularity", "popularity_delta"]:
			continue
		lifetime_stats[k] = float(lifetime_stats.get(k, 0)) + float(last_day_stats[k])
	lifetime_stats["days_completed"] = int(lifetime_stats.get("days_completed", 0)) + 1
	lifetime_stats["popularity"] = popularity
	push_state()


## Called by Trashcan when this stand receives a disposal refund.
func record_disposal_income(amount: float, is_regular_trash: bool) -> void:
	if is_regular_trash:
		day_income_trash += amount
	else:
		day_income_recycling += amount


func set_popularity(value: float) -> void:
	popularity = clampf(value, 0.0, Balancing.MAX_POPULARITY)
	popularity_changed.emit(popularity)
	if is_legacy_primary and not is_equal_approx(GameState.popularity, popularity):
		GameState.set_popularity(popularity)
	AchievementManager.check_stand_thresholds(self)


func get_price(fruit_type: String) -> float:
	return prices.get(fruit_type, 1.50)


func set_price(fruit_type: String, new_price: float) -> void:
	prices[fruit_type] = new_price
	price_changed.emit(fruit_type, new_price)
	OnboardingManager.report(
		self,
		"price_changed",
		{ "fruit_type": fruit_type, "value": new_price },
	)
	if not is_legacy_primary:
		return
	# Primary stand only: GameState is the read-only global view of this
	# stand's authoritative prices. Use GameState.set_price() so the signal
	# is emitted consistently for UI, save/load, etc.
	GameState.set_price(fruit_type, new_price)


func get_recipe(fruit_type: String) -> Dictionary:
	return recipes.get(fruit_type, _default_recipe_for(fruit_type))

## --- Networked mutation requests (Stage B) ---
## Call these instead of the direct methods above so the change is routed
## to whichever peer has authority (the host, in our host-authoritative
## design) via RPC, applied there, and the resulting state pushed back
## out to every peer via push_state(). With no multiplayer peer (menu,
## lobby, solo before hosting) the RPC can't be sent — callers apply the
## mutation locally instead, which is exactly what the handler does on
## the authority.


func request_add_money(amount: float) -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_add_money.rpc_id(1, amount)
	else:
		add_money(amount)


func request_add_money_from_sale(amount: float) -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_add_money_from_sale.rpc_id(1, amount)
	else:
		add_money_from_sale(amount)


@rpc("any_peer", "call_local", "reliable")
func _rpc_add_money(amount: float) -> void:
	if not is_multiplayer_authority():
		return
	add_money(amount)
	push_state()


@rpc("any_peer", "call_local", "reliable")
func _rpc_add_money_from_sale(amount: float) -> void:
	if not is_multiplayer_authority():
		return
	add_money_from_sale(amount)
	push_state()


func record_fruit_pressed(fruit: String = "") -> void:
	total_fruit_pressed += 1
	if fruit != "":
		var pressed: Dictionary = lifetime_stats.get("pressed_fruits", { })
		pressed[fruit] = true
		lifetime_stats["pressed_fruits"] = pressed
	AchievementManager.check_stand_thresholds(self)
	push_state()


func record_perfect_recipe_set(fruit_type: String) -> void:
	perfect_recipes_set[fruit_type] = true
	AchievementManager.check_stand_thresholds(self)
	push_state()


## Per-machine pitcher tally in lifetime_stats — AchievementManager reads
## machine_pitchers[<type>] for the machine-related achievements.
func record_machine_pitcher(machine_type: String) -> void:
	var m: Dictionary = lifetime_stats.get("machine_pitchers", { })
	m[machine_type] = int(m.get(machine_type, 0)) + 1
	lifetime_stats["machine_pitchers"] = m
	AchievementManager.check_stand_thresholds(self)
	push_state()


## Litter tally in lifetime_stats — AchievementManager reads trash_thrown
## for Clean Neighborhood / Squeaky Clean / Ecologist.
func record_trash_thrown() -> void:
	lifetime_stats["trash_thrown"] = int(lifetime_stats.get("trash_thrown", 0)) + 1
	AchievementManager.check_stand_thresholds(self)
	push_state()


## Onboarding grace: pedestrians won't convert for this stand until a
## player fills their first cup, then the next GRACE_CONVERSIONS
## conversion attempts succeed guaranteed. Lives in onboarding_progress
## so it syncs, saves, and resets with the rest of the per-stand state.
func note_first_cup_filled() -> void:
	if not is_multiplayer_authority():
		return
	if onboarding_progress.get("first_cup_filled", false):
		return
	onboarding_progress["first_cup_filled"] = true
	onboarding_progress["grace_conversions"] = Balancing.GRACE_CONVERSIONS
	push_state()


## Old saves predate the flag: any stand that already sold cups has
## filled them, so it skips the gate (and the grace tokens).
func conversion_gated() -> bool:
	return not onboarding_progress.get("first_cup_filled", false) \
			and total_cups_sold <= 0


func has_grace_conversion() -> bool:
	return int(onboarding_progress.get("grace_conversions", 0)) > 0


func consume_grace_conversion() -> void:
	if not is_multiplayer_authority():
		return
	var left := int(onboarding_progress.get("grace_conversions", 0))
	if left <= 0:
		return
	onboarding_progress["grace_conversions"] = left - 1
	push_state()


func request_set_open(open: bool) -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_set_open.rpc_id(1, open)
	else:
		_apply_set_open(open)


@rpc("any_peer", "call_local", "reliable")
func _rpc_set_open(open: bool) -> void:
	if not is_multiplayer_authority():
		return
	_apply_set_open(open)
	push_state()


func _apply_set_open(open: bool) -> void:
	if is_open == open:
		return
	is_open = open
	open_state_changed.emit(is_open)
	# Host-side report (the RPC always lands on the host) — drives the
	# "flip the sign" onboarding step; stand_closed is recorded for
	# future triggered lessons.
	OnboardingManager.report(
		self,
		"stand_opened" if is_open else "stand_closed",
		{ "type": "open" if is_open else "closed" },
	)


func request_set_price(fruit_type: String, new_price: float) -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_set_price.rpc_id(1, fruit_type, new_price)
	else:
		set_price(fruit_type, new_price)


@rpc("any_peer", "call_local", "reliable")
func _rpc_set_price(fruit_type: String, new_price: float) -> void:
	if not is_multiplayer_authority():
		return
	set_price(fruit_type, new_price)
	push_state()


func request_set_recipe(fruit_type: String, recipe: Dictionary) -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_set_recipe.rpc_id(1, fruit_type, recipe)
	else:
		set_recipe(fruit_type, recipe)


@rpc("any_peer", "call_local", "reliable")
func _rpc_set_recipe(fruit_type: String, recipe: Dictionary) -> void:
	if not is_multiplayer_authority():
		return
	set_recipe(fruit_type, recipe)
	push_state()


func request_set_ice_degrees(value: float) -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_set_ice_degrees.rpc_id(1, value)
	else:
		_apply_set_ice_degrees(value)


@rpc("any_peer", "call_local", "reliable")
func _rpc_set_ice_degrees(value: float) -> void:
	if not is_multiplayer_authority():
		return
	_apply_set_ice_degrees(value)
	push_state()


func _apply_set_ice_degrees(value: float) -> void:
	ice_degrees_per_scoop = clampf(value, 0.5, 10.0)
	if is_legacy_primary:
		GameState.ice_degrees_per_scoop = ice_degrees_per_scoop
	OnboardingManager.notify_ice_changed(self, ice_degrees_per_scoop)


func request_customer_served(outcome: String, pop_delta: float, cups_served: int = 1) -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_on_customer_served.rpc_id(1, outcome, pop_delta, cups_served)
	else:
		on_customer_served(outcome, pop_delta, cups_served)


@rpc("any_peer", "call_local", "reliable")
func _rpc_on_customer_served(outcome: String, pop_delta: float, cups_served: int = 1) -> void:
	if not is_multiplayer_authority():
		return
	on_customer_served(outcome, pop_delta, cups_served)
	push_state()


func set_recipe(fruit_type: String, recipe: Dictionary) -> void:
	recipes[fruit_type] = recipe.duplicate()
	if is_legacy_primary:
		# Keep the global GameState view in sync so UI, save/load, and other
		# not-yet-migrated systems that read GameState see the authoritative
		# primary-stand value. Non-primary stands must not pollute GameState.
		GameState.set_recipe(fruit_type, recipes[fruit_type])
	recipe_changed.emit(fruit_type, recipes[fruit_type])
	OnboardingManager.notify_recipe_changed(self, fruit_type, recipes[fruit_type])


func set_feedback_tier(tier: int) -> void:
	feedback_tier = clampi(tier, 0, 2)
	feedback_tier_changed.emit(feedback_tier)


## Per-stand NPC collection, stored inside lifetime_stats under
## "npc_collection" so it rides the existing save + push_state channels:
## { npc_id: { "affinity": float, "perfect_fruits": Array[String] } }.
## Presence in the dict = discovered; "perfect_fruits" is the set of fruits
## the NPC has received a clean (zero-complaint) cup of — one per fruit —
## and "affinity" mirrors its size for display. Legacy saves that only have
## a raw affinity counter (>= 10) stay regular via npc_is_regular.
## Host-authoritative — NPC scripts call this on the host only.
static func npc_is_regular(entry: Dictionary) -> bool:
	# Daily-rolled requirement: every required fruit at its cup count.
	var required: Dictionary = entry.get("required", { })
	if not required.is_empty():
		var cups: Dictionary = entry.get("perfect_cups", { })
		for ft in required:
			if float(cups.get(ft, 0.0)) < float(required[ft]):
				return false
		return true
	# Legacy saves: all-6 set or the old raw counter.
	if (entry.get("perfect_fruits", []) as Array).size() >= FRUIT_TYPES.size():
		return true
	return float(entry.get("affinity", 0.0)) >= 10.0


func record_npc_encounter(
	npc_id: int,
	perfect_fruits: Array = [],
	notify_peer_id: int = 0,
) -> void:
	if npc_id < 0:
		return
	if multiplayer.has_multiplayer_peer() and not is_multiplayer_authority():
		return
	var collection := get_npc_collection()
	var is_new := not collection.has(npc_id)
	var entry: Dictionary = collection.get(npc_id, { })
	var was_regular := npc_is_regular(entry)
	if is_new:
		entry["order"] = collection.size()
	# Requirement is rolled once per NPC and stays fixed.
	if not entry.has("required"):
		entry["required"] = NpcRoster.slots_for(npc_id, NpcRoster.get_entry(npc_id))
	var required: Dictionary = entry.get("required", { })
	var cups: Dictionary = entry.get("perfect_cups", { })
	for f in perfect_fruits:
		var fs := str(f)
		if required.has(fs):
			cups[fs] = mini(float(cups.get(fs, 0.0)) + 1.0, float(required[fs]))
	entry["perfect_cups"] = cups
	# Keep the older fields in sync for save/display back-compat.
	var merged: Array = entry.get("perfect_fruits", [])
	for f in perfect_fruits:
		var fs := str(f)
		if fs != "" and fs not in merged:
			merged.append(fs)
	entry["perfect_fruits"] = merged
	var done := 0
	for ft in required:
		if float(cups.get(ft, 0.0)) >= float(required[ft]):
			done += 1
	entry["affinity"] = float(done)
	collection[npc_id] = entry
	lifetime_stats["npc_collection"] = collection
	if not was_regular and npc_is_regular(entry):
		_notify_regular_unlocked(npc_id, notify_peer_id)
	if is_new or not perfect_fruits.is_empty():
		npc_collection_changed.emit(collection.duplicate(true))
		push_state()
		# NPCs met / regulars feed collection achievements.
		AchievementManager.check_stand_thresholds(self)


## An NPC crossed to 10/10 — tell the serving/interacting peer's HUD so
## only that player sees the "became a regular" toast. Save/load and
## push_state never call this, so syncs can't spam it.
func _notify_regular_unlocked(npc_id: int, notify_peer_id: int) -> void:
	if not NpcRoster.has_id(npc_id):
		return
	var entry := NpcRoster.get_entry(npc_id)
	var who := NpcRoster.display_name(entry) if not entry.is_empty() else "Someone"
	var rarity := str(entry.get("rarity", "common"))
	if notify_peer_id == 0 or notify_peer_id == multiplayer.get_unique_id() \
			or not multiplayer.has_multiplayer_peer():
		EventBus.npc_regular_unlocked.emit(who, rarity)
	else:
		_rpc_npc_regular_unlocked.rpc_id(notify_peer_id, who, rarity)


@rpc("authority", "reliable")
func _rpc_npc_regular_unlocked(who: String, rarity: String) -> void:
	EventBus.npc_regular_unlocked.emit(who, rarity)


## Debug RPCs rewrite the NPC collection (achievement inputs): only in dev
## builds, and only from the host or a player assigned to this stand.
func _debug_rpc_allowed() -> bool:
	if not (OS.is_debug_build() or GameState.DEV_TOOLS):
		return false
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0 or sender == multiplayer.get_unique_id():
		return true
	var root := get_tree().current_scene
	var player := root.get_node_or_null("Players/" + str(sender)) as Player if root else null
	return player != null and player.assigned_stand == self


## Debug helper: mark every roster NPC as met (used by the dev panel).
func request_meet_all_npcs() -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_meet_all_npcs.rpc_id(1)
	else:
		_debug_meet_all_npcs()


@rpc("any_peer", "call_local", "reliable")
func _rpc_meet_all_npcs() -> void:
	if not is_multiplayer_authority() or not _debug_rpc_allowed():
		return
	_debug_meet_all_npcs()


func _debug_meet_all_npcs() -> void:
	var collection := get_npc_collection()
	for id in NpcRoster.size():
		if not collection.has(id):
			collection[id] = { "affinity": 0.0, "order": collection.size() }
	lifetime_stats["npc_collection"] = collection
	npc_collection_changed.emit(collection.duplicate(true))
	push_state()


## Debug helper: every roster NPC at 9/10 perfect cups (one away from
## becoming a regular — for testing the regular unlock + tip flow).
func request_set_all_npcs_nine() -> void:
	if multiplayer.has_multiplayer_peer():
		_rpc_set_all_npcs_nine.rpc_id(1)
	else:
		_debug_set_all_npcs_nine()


@rpc("any_peer", "call_local", "reliable")
func _rpc_set_all_npcs_nine() -> void:
	if not is_multiplayer_authority() or not _debug_rpc_allowed():
		return
	_debug_set_all_npcs_nine()


func _debug_set_all_npcs_nine() -> void:
	var collection := get_npc_collection()
	for id in NpcRoster.size():
		if not collection.has(id):
			collection[id] = { "affinity": 9.0, "order": collection.size() }
		else:
			collection[id]["affinity"] = 9.0
	lifetime_stats["npc_collection"] = collection
	npc_collection_changed.emit(collection.duplicate(true))
	push_state()


## Read-side helper — normalizes keys to int (JSON saves stringify them).
func get_npc_collection() -> Dictionary:
	var out := { }
	for k in lifetime_stats.get("npc_collection", { }):
		out[int(k)] = lifetime_stats["npc_collection"][k]
	return out


func on_customer_served(outcome: String, pop_delta: float, cups_served: int = 1) -> void:
	total_customers_served += 1
	if outcome != "timeout":
		total_cups_sold += cups_served
	if outcome == "happy":
		customers_served_happy += 1
	else:
		customers_lost += 1
	set_popularity(popularity + pop_delta)
	if is_legacy_primary:
		GameState.total_customers_served = total_customers_served
		GameState.total_cups_sold = total_cups_sold
		GameState.customers_served_happy = customers_served_happy
		GameState.customers_lost = customers_lost
		GameState.set_popularity(popularity)
		AchievementManager.check_game_state_thresholds()
	AchievementManager.check_stand_thresholds(self)


## Reset per-day counters at the start of each morning. Called by
## DayManager.start_morning() after the previous day was snapshotted into
## last_day_stats by finish_day().
func reset_daily_stats() -> void:
	customers_served_happy = 0
	customers_lost = 0
	day_revenue = 0.0
	day_income_recycling = 0.0
	day_income_trash = 0.0
	day_customers_arrived = 0
	day_customers_bought = 0
	day_happy = 0
	day_complaints_fruit = 0
	day_complaints_sugar = 0
	day_complaints_ice = 0
	day_timeouts = 0
	day_too_expensive = 0
	day_wrong_order = 0
	day_scams = 0
	day_costs = 0.0
	day_start_popularity = popularity


## --- Scoped inventory: totals of items physically placed within THIS
## stand's subtree only (bins, pitcher, cup stacks, unopened supply boxes,
## water dispenser), instead of scanning the entire scene tree. ---
func get_inventory() -> Dictionary:
	var result := {
		"lemon": 0,
		"strawberry": 0,
		"blueberry": 0,
		"peach": 0,
		"watermelon": 0,
		"sugar": 0.0,
		"ice": 0.0,
		"water": 0.0,
		"cups": 0,
	}
	for node in get_tree().get_nodes_in_group("container"):
		if not is_ancestor_of(node):
			continue
		if node is FruitBin:
			for ftype in node.fruit_amounts:
				result[ftype] = result.get(ftype, 0) + node.fruit_amounts[ftype]
		elif node is IngredientBin:
			var itype: String = node.ingredient_type
			result[itype] = result.get(itype, 0.0) + node.current_amount
		elif node is CupStack:
			result["cups"] = result.get("cups", 0) + node.current_count
		elif node is Pitcher:
			if node.fruit_type != "" and node.fruit_count > 0.0:
				result[node.fruit_type] = result.get(node.fruit_type, 0) + node.fruit_count
			result["water"] = result.get("water", 0.0) + node.water
			result["sugar"] = result.get("sugar", 0.0) + node.sugar
			result["ice"] = result.get("ice", 0.0) + node.ice
	for node in get_tree().get_nodes_in_group("supply_box"):
		if not is_ancestor_of(node):
			continue
		var box := node as SupplyBox
		if box == null or box.is_equipment:
			continue
		var btype: String = box.ingredient_type
		result[btype] = result.get(btype, 0.0) + box.quantity
	if water_dispenser and "water_fillings" in water_dispenser:
		result["water"] = result.get("water", 0.0) + water_dispenser.water_fillings
	return result


## Returns the customer queue spots (active spot + up to 299 waiting spots),
## matching the logic previously inlined in main.gd.
func get_queue_spots() -> Array[Vector3]:
	var active_pos := Vector3(0.0, 0.0, -1.0)
	var start := Vector3(0.0, 0.0, -2.0)
	var step := Vector3(0.0, 0.0, -1.0)
	if queue_marker_active:
		active_pos = queue_marker_active.global_position
	if queue_marker_1:
		start = queue_marker_1.global_position
		if queue_marker_2:
			step = queue_marker_2.global_position - queue_marker_1.global_position
	var spots: Array[Vector3] = []
	spots.append(active_pos)
	for i in range(299):
		spots.append(start + step * float(i))
	return spots


func get_queue_step() -> Vector3:
	if queue_marker_1 and queue_marker_2:
		return queue_marker_2.global_position - queue_marker_1.global_position
	return Vector3(0.0, 0.0, -1.0)


func get_delivery_grid() -> DeliveryGrid:
	return delivery_grid


func get_delivery_marker_position() -> Vector3:
	if delivery_marker:
		return delivery_marker.global_position
	return global_position


## Whether the given player is allowed to serve/interact with this stand's
## customers. In solo/offline play (no other connected peer) this is
## always true — there's no "your customers vs their customers" concept
## with only one person playing, and locking it down would break being
## able to test every stand locally. In real multiplayer (at least one
## other peer connected), a player may only interact with the stand they
## were actually assigned to.
## Assistant NPCs hired via the "assistant" upgrade — one worker per
## purchased node. Spawned at DAY start, removed at EVENING. Host-only
## sim; clients receive spawned nodes + transform sync via WorldSync.
var assistants: Array = []
const ASSISTANT_SCENE := "res://scenes/npc/assistant.tscn"


func _on_day_phase_for_assistants(phase: DayManager.Phase, _day: int) -> void:
	if multiplayer.has_multiplayer_peer() and not is_multiplayer_authority():
		return
	if phase == DayManager.Phase.DAY:
		_spawn_assistants()
	elif phase == DayManager.Phase.EVENING:
		_despawn_assistants()


## Upgrades can be bought mid-day via the computer — spawn any missing
## workers immediately instead of waiting for the next day transition.
func _on_upgrade_purchased_for_assistants(_upgrade: int, _cost: float) -> void:
	if multiplayer.has_multiplayer_peer() and not is_multiplayer_authority():
		return
	if DayManager.current_phase == DayManager.Phase.DAY:
		_spawn_assistants()


func _spawn_assistants() -> void:
	# Clear any stale refs before counting (e.g. a previous day whose
	# despawn didn't run because the game was saved mid-evening).
	assistants = assistants.filter(
		func(a):
			return is_instance_valid(a),
	)
	var want := int(UpgradeManager.get_effect_total_for_stand("assistant", name))
	for i in range(assistants.size(), want):
		var pos := to_global(Vector3(-2.0 - i * 0.9, 0.0, 2.0))
		var a := WorldSync.spawn_networked(
			ASSISTANT_SCENE,
			get_parent(),
			pos,
			Vector3.ZERO,
			{
				"stand_name": name,
				"assistant_index": i,
				"appearance_seed": abs(hash(name)) + i * 7919,
			},
		)
		if a != null:
			assistants.append(a)


func _despawn_assistants() -> void:
	for a in assistants:
		if is_instance_valid(a):
			WorldSync.despawn_networked(a)
	assistants.clear()


func can_be_served_by(player: Node) -> bool:
	if not multiplayer.has_multiplayer_peer():
		return true
	if player == null or not ("assigned_stand" in player):
		return false
	return player.assigned_stand == self


func request_set_stand_name(new_name: String) -> void:
	var cleaned := new_name.strip_edges().substr(0, 32)
	if cleaned.is_empty():
		return
	if multiplayer.has_multiplayer_peer():
		_rpc_set_stand_name.rpc_id(1, cleaned)
	else:
		_apply_stand_name(cleaned)


@rpc("any_peer", "call_local", "reliable")
func _rpc_set_stand_name(new_name: String) -> void:
	if not is_multiplayer_authority():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != 1:
		var allowed := false
		for player in get_tree().get_nodes_in_group("player"):
			if player.get_multiplayer_authority() == sender and player.assigned_stand == self:
				allowed = true
				break
		if not allowed:
			return
	_apply_stand_name(new_name.strip_edges().substr(0, 32))
	push_state()


func _apply_stand_name(new_name: String) -> void:
	if new_name.is_empty() or stand_display_name == new_name:
		return
	var previous := stand_display_name
	set_stand_name(new_name)
	if is_legacy_primary:
		if not SaveManager.rename_current_stand(stand_display_name):
			# Another save already uses that name: the slot keeps its old
			# name, so the stand must too (sign, GameState, save stay in step).
			set_stand_name(previous if previous != "" else GameState.stand_name)
			return
	else:
		SaveManager.save_game(true)
	stand_name_changed.emit(stand_display_name)


## Set the text on the stand's sign (the Label3D above the counter).
## Wraps the name in lemon emojis unless it already has them.
func set_stand_name(name: String) -> void:
	stand_display_name = name.strip_edges()
	if not _sign_label:
		return
	if stand_display_name.begins_with("🍋"):
		_sign_label.text = stand_display_name
	else:
		_sign_label.text = tr("🍋 %s 🍋") % stand_display_name


## Get the current stand sign text.
func get_stand_name() -> String:
	if _sign_label:
		return _sign_label.text
	return ""

func is_fruit_unlocked_for_stand(fruit: String) -> bool:
	return UpgradeManager.is_fruit_unlocked_for_stand(fruit, self)


func record_progress(key: String, amount: float = 1.0) -> void:
	if not WorldSync.is_host():
		return
	var p: Dictionary = onboarding_progress.get("progress", { })
	p[key] = float(p.get(key, 0.0)) + amount
	onboarding_progress["progress"] = p
	_touch_progress()


func get_progress(key: String) -> float:
	return float(onboarding_progress.get("progress", { }).get(key, 0.0))


func record_perfect_serve(fruit: String) -> void:
	if not WorldSync.is_host():
		return
	var p: Dictionary = onboarding_progress.get("progress", { })
	var serves: Dictionary = p.get("perfect_serves", { })
	serves[fruit] = int(serves.get(fruit, 0)) + 1
	p["perfect_serves"] = serves
	onboarding_progress["progress"] = p
	_touch_progress()


func get_perfect_serves(fruit: String) -> int:
	var serves: Dictionary = onboarding_progress.get("progress", { }).get("perfect_serves", { })
	return int(serves.get(fruit, 0))


func get_claimed(branch_id: String) -> int:
	return int(onboarding_progress.get("progress", { }).get("claimed", { }).get(branch_id, 0))


func claim_progress_tier(branch_id: String, level: int) -> void:
	if not WorldSync.is_host():
		return
	var p: Dictionary = onboarding_progress.get("progress", { })
	var claimed: Dictionary = p.get("claimed", { })
	claimed[branch_id] = level
	p["claimed"] = claimed
	onboarding_progress["progress"] = p
	_touch_progress()


func _touch_progress() -> void:
	onboarding_progress["revision"] = int(onboarding_progress.get("revision", 0)) + 1
	OnboardingManager.stand_progress_changed.emit(self, onboarding_progress.duplicate(true))
	push_state()
	AchievementManager.check_stand_thresholds(self)

func apply_debug_action(action: String, params: Dictionary = { }) -> void:
	if not (OS.is_debug_build() or GameState.DEV_TOOLS) or not WorldSync.is_host():
		return
	match action:
		"add_money":
			add_money(float(params.get("amount", 0.0)))
		"set_popularity":
			set_popularity(
				clampf(float(params.get("value", popularity)), 0.0, Balancing.MAX_POPULARITY)
			)
		"set_feedback_tier":
			set_feedback_tier(clampi(int(params.get("tier", feedback_tier)), 0, 2))
		"spawn_npc", "force_spawn_customer":
			var spawner := _debug_customer_spawner()
			if spawner != null:
				spawner.debug_spawn_at_free_slot(int(params.get("npc_id", -1)))
		"force_happy_serve":
			var spawner := _debug_customer_spawner()
			if spawner != null:
				spawner.debug_force_happy()
		"set_queue_max":
			var spawner := _debug_customer_spawner()
			if spawner != null:
				spawner.debug_set_queue_max(int(params.get("value", 0)))
		"refill_bins":
			_debug_refill_owned_bins()
		"empty_pitcher":
			_debug_empty_owned_pitchers()
		"set_temperature":
			GameState.temperature = clampf(
				float(params.get("value", Balancing.TEMP_DEFAULT)),
				Balancing.TEMP_MIN,
				Balancing.TEMP_MAX,
			)
			EventBus.weather_changed.emit(GameState.temperature)
		"end_day":
			DayManager.end_day()
		"spawn_duck":
			for n in get_tree().get_nodes_in_group("duck_spawner"):
				n.debug_spawn_for_stand(self)
				break
		_:
			return
	push_state()


func _debug_customer_spawner() -> Node:
	var scene := get_tree().current_scene
	if scene == null:
		return null
	for sp in scene.find_children("CustomerSpawner*", "", true, false):
		if sp.get("stand") == self:
			return sp
	return null


func _debug_refill_owned_bins() -> void:
	for node in get_tree().get_nodes_in_group("container"):
		var owner := OnboardingManager.stand_for_node(node)
		if owner != null and owner != self:
			continue
		if node.has_method("debug_refill"):
			node.debug_refill()


func _debug_empty_owned_pitchers() -> void:
	for node in get_tree().get_nodes_in_group("pitcher"):
		var owner := OnboardingManager.stand_for_node(node)
		if owner != null and owner != self:
			continue
		if node.has_method("debug_empty"):
			node.debug_empty()


## The last in-game day the supporter-DLC duck visited this stand.
## Stored inside lifetime_stats so it rides the existing push_state
## sync and save/load persistence without a signature change.
func get_duck_last_day() -> int:
	return int(lifetime_stats.get("duck_last_day", 0))


func set_duck_last_day(day: int) -> void:
	lifetime_stats["duck_last_day"] = day
	push_state()
