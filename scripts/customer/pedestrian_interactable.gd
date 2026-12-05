class_name PedestrianInteractable
extends Interactable
## Child of a walking Pedestrian. Lets the player click them for a free lemonade offer.


func _ready() -> void:
	pass


func interact(player: Node) -> void:
	var ped := get_parent() as Pedestrian
	if ped == null or ped.is_stunned():
		return
	var p := player as Player
	if p == null:
		return
	# Route through the host via RPC so the host processes the interaction
	# and syncs the state change to all clients
	var peer_id := int(p.name)
	if ped.can_interact():
		ped.request_offer(peer_id)
		return
	if p.held_item == HeldItem.CUP_FILLED:
		var recipe: Dictionary = p.held_item_data.get("recipe", { })
		ped.request_serve(peer_id, recipe)


func set_highlight(on: bool) -> void:
	_clear_highlight_outlines()
	var ped := get_parent() as Pedestrian
	if on:
		_apply_outline(get_parent(), true)
		if ped != null and ped.can_interact():
			ped.show_interact_prompt(WorldSync.get_local_player())
	elif ped != null:
		ped.hide_interact_prompt()


func get_hint(player: Node) -> String:
	var ped := get_parent() as Pedestrian
	if ped == null:
		return ""
	# Mirrors interact(): a walking pedestrian is stopped to talk (even
	# with a cup in hand); a stopped one takes the filled cup. The hints
	# used to be the other way round.
	if ped.can_interact():
		# Don't spoil the free-lemonade offer — it only comes up in dialogue
		# after the player stops them.
		var who: String = ped.npc_display_name()
		return tr("Pedestrian | LMB: talk to %s") % who if who != "" else tr("Pedestrian | LMB: talk")
	var p := player as Player
	if ped.is_awaiting_sample() and p != null and p.held_item == HeldItem.CUP_FILLED:
		return "Pedestrian | LMB: serve lemonade"
	return ""
