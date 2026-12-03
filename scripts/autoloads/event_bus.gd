extends Node
## Central signal dispatcher. The ONLY channel for cross-system communication.
## No script holds a direct reference to another system's script.

## True when the in-game ESC menu is open. Player movement checks this.
static var esc_menu_open: bool = false

## True while a discovery announcement is showing. Freezes player movement.
static var announcement_open: bool = false

## True while the DLC duck's dialogue is open on this client. Freezes
## player movement the same way announcements do — set per-duck-interact,
## always local-only.
static var duck_dialogue_open: bool = false

## True while the day-end fade/"Day X" card is showing. Suppresses world
## hover highlights, which would otherwise bleed through the overlay (the
## outline canvas layer sits above every UI panel).
static var day_transition_active: bool = false


## Clear all static UI/modal state flags when leaving a session so none can
## freeze input or suppress hover in the next game.
static func reset_ui_flags() -> void:
	esc_menu_open = false
	announcement_open = false
	duck_dialogue_open = false
	day_transition_active = false

# --- Player ---
signal held_item_changed(item_type: int, item_data: Dictionary)
signal interaction_hint_changed(hint: String)
signal throw_charge_changed(charge: float, active: bool)

# --- Bins ---
signal bin_amount_changed(ingredient_type: String, new_amount: float)
signal ingredient_scoop_grabbed(ingredient_type: String, amount: float)
signal supply_box_deposited(ingredient_type: String, amount: float)

# --- Cups ---
signal cup_stack_changed(new_count: int)

# --- Pitcher ---
signal pitcher_ingredient_added(ingredient_type: String, amount: float)
signal pitcher_state_changed(new_state: int)
signal pitcher_cleared()
signal pitcher_cup_filled(recipe: Dictionary)

# --- Delivery ---
signal supply_order_placed(
	ingredient_type: String,
	quantity: float,
	cost: float,
	stand_name: String,
)
signal trash_disposed(item_type: String, refund: float, stand_name: String)
signal equipment_order_placed(container_type: String, stand_name: String)
signal supply_box_spawned(box: Node)
signal checkout_completed(stand_name: String)

# --- Customer ---
signal pedestrian_spawned(pedestrian: Node)
signal customer_arrived(customer: Node)
signal customer_patience_changed(customer: Node, ratio: float)
signal customer_served(customer: Node, outcome: String)
signal customer_left(customer: Node, outcome: String)
signal cash_dropped(position: Vector3, payment: float, change_due: float)
signal sale_initiated(payment: float, change_due: float)
signal change_finalized(earned: float)
signal change_tendered_updated(tendered_cents: int, change_due_cents: int)
signal cash_collected(amount: float)

# --- Containers ---
signal container_placed(container_type: String, container: Node)
signal container_picked_up(container_type: String, container: Node)

# --- Economy ---
signal money_changed(new_amount: float)
signal price_changed(fruit_type: String, new_price: float)
signal recipe_changed(fruit_type: String, recipe: Dictionary)
signal popularity_changed(new_rating: float)

# --- Upgrades ---
signal feedback_tier_changed(new_tier: int)
signal upgrade_purchased(upgrade: int, cost: float)

# --- Weather ---
signal weather_changed(temperature: float)

# --- Day Cycle ---
signal day_phase_changed(phase: int, day_number: int)
signal day_timer_updated(time_left: float, total_time: float)
signal day_time_over()
## Emitted host-side once per in-game day when the clock crosses noon.
## DuckSpawner listens for this to bring in the DLC duck.
signal duck_noon()
signal exposure_changed(exposure: float)

# --- Save ---
signal game_saved()
signal game_reset()
## The game session was torn down (Back to Menu / leaving). main.tscn and
## its UI persist across sessions, so per-session UI state resets here.
signal session_ended()

# --- Debug ---
signal debug_add_money(amount: float)
signal debug_refill_all_bins()
signal debug_empty_pitcher()
signal debug_force_spawn_customer()
signal debug_spawn_npc(npc_id: int)
signal npc_tip_earned(amount: float, npc_name: String)
signal npc_regular_unlocked(npc_name: String, rarity: String)
signal debug_set_temperature(temp: float)
signal debug_set_feedback_tier(tier: int)
signal debug_set_spawn_rate(per_minute: float)
signal debug_set_queue_max(max_size: int)
signal debug_set_outline_width(width: float)
signal debug_set_outline_color(color: Color)
signal debug_force_happy_serve()
signal debug_set_popularity(value: float)
signal debug_set_time_scale(scale: float)
signal debug_set_rain(enabled: bool)
signal debug_set_color_roofs(enabled: bool)
signal debug_set_color_walls(enabled: bool)
signal debug_house_palette_changed()
