@tool
extends Node

## What the game tells a [GSNpcDirector]: spawn points and sites, the players' positions, health and
## skill records, and the plain questions about them. The pacing that reads these is [GSNpcDirector]'s own.

const CHANNEL := "npc.director"

## Candidate spawn positions, in world space; usually a map's nav data points. Given, not derived: which
## navigable point is a legal spawn (the dark corridor, not the safe room) is a level design question only the
## map can answer, so `GSNpcNavData.points` is a default and a game that wants better passes better.
var spawn_points: PackedVector3Array = PackedVector3Array()

## Optional per-point rules, parallel to [member spawn_points]; see [method set_sites].
var _sites: Array = []

## Called as [code]site_alive_fn.call(site) -> int[/code]: how many of this site's NPCs are
## alive, for a site's [code]max_alive[/code]. Unset means max_alive is not enforced.
var site_alive_fn: Callable = Callable()

## Called as [code]site_filter.call(site, point) -> bool[/code] after the built-in rules;
## false vetoes the site. For a game's own rule (a team, a class, a door state).
var site_filter: Callable = Callable()

## The site the last successful [method choose_spawn_point] used, or null.
var last_site: Variant = null

## Score, in metres of preference, that one unit of a site's [code]weight[/code] above 1 is worth.
const SITE_WEIGHT_METRES := 10.0

## Player id -> the player's slot in [member _table], in slot order.
var _players: Dictionary[StringName, int] = {}
## The players' positions for one spawn choice's scan of the candidate points; see [method _scan_players].
var _scan_positions: PackedVector3Array = PackedVector3Array()
var _scan_valid := false

## GameSpice Sim's GSSimDirectorStress: every player's position, health, stress, travel and skill record.
## Null without gs-sim, and then the director has no players and does nothing.
var _table: Object = null
var _table_asked := false
## The names of the last [method report_rows], kept to compare by identity, and each one's slot.
var _row_names: Array = []  # perf-lint: allow all compared by identity, as the native Array comes
var _row_slots := PackedInt32Array()


## Takes authored sites (duck-typed objects or Dictionaries, so no GameSpice Spawn dependency; a GSSpawnPointDef fits) with
## [code]position[/code] (Vector3, required), [code]enabled[/code], [code]weight[/code] (0 vetoes, above 1 preferred), [code]max_alive[/code] (0 none; needs [member site_alive_fn]), [code]phases[/code] (lower-case, empty is any),
## [code]sight[/code] (hidden_from_players / visible_to_players / any), [code]min_player_distance[/code] / [code]max_player_distance[/code] (above 0 replace the band). Returns how many had a Vector3 position.
func set_sites(sites: Array) -> int:
	var kept: Array = []
	var points := PackedVector3Array()

	for site in sites:
		var position: Variant = _site_get(site, "position", null)

		if position is Vector3:
			kept.append(site)
			points.append(position)

	_sites = kept
	spawn_points = points
	return kept.size()


static func _site_get(site: Variant, key: String, fallback: Variant) -> Variant:
	if site is Dictionary:
		return (site as Dictionary).get(key, fallback)

	if site is Object:
		var value: Variant = (site as Object).get(key)
		return fallback if value == null else value

	return fallback


## Fills [member spawn_points] from a map's navigation, thinned to [param minimum_spacing] (not a nicety: each candidate in
## band costs [method choose_spawn_point] a raycast, so a few thousand unthinned points is a few thousand per wave; 8 m is a room).
## [param filter] drops what an NPC should not stand on (`GSNpcNavFilter.walking_only()`, `exclude_flags = AVOID`). Returns how many were kept.
func set_spawn_points_from_nav(
	nav: GSNpcNavData,
	minimum_spacing: float = 8.0,
	filter: GSNpcNavFilter = null
) -> int:
	spawn_points = PackedVector3Array()

	if nav == null or nav.points.is_empty():
		return 0

	var usable := nav.points

	if filter != null:
		usable = PackedVector3Array()

		for i in nav.points.size():
			if filter.passes(nav.area_of(i), nav.flags_of(i)):
				usable.append(nav.points[i])

	var sim := GSNpcDirectorFlow.make_sim()

	if sim == null:
		push_error("GSNpcDirector: spawn points from navigation need GameSpice Sim's %s" % GSNpcDirectorFlow.NATIVE_CLASS)
		return 0

	spawn_points = sim.thin(usable, minimum_spacing)

	GSLog.info(CHANNEL, "spawn points taken from navigation", {
		"map": String(nav.map_id),
		"points": nav.points.size(),
		"kept": spawn_points.size(),
		"spacing": minimum_spacing,
	})

	return spawn_points.size()


## GameSpice Sim's player table, made on first use; null, and said once, without it.
func _player_table() -> Object:
	if not _table_asked:
		_table_asked = true

		if ClassDB.class_exists(&"GSSimDirectorStress"):
			_table = ClassDB.instantiate(&"GSSimDirectorStress")
		else:
			push_error("GSNpcDirector needs GameSpice Sim's GSSimDirectorStress: nobody is directed")

	return _table


## The slot of [param id], given one if it is new.
func _join(id: StringName) -> int:
	if not _players.has(id):
		_players[id] = int(_table.join())

	return _players[id]


## One player's position and health this tick, called before [method tick]. Health as a fraction, not damage
## reports: what lowers it is the loss, and the damage path a game forgets to report from is the one that matters.
func report_player(id: StringName, position: Vector3, health_fraction: float) -> void:
	if _player_table() == null:
		return

	_table.report_one(_join(id), position, health_fraction)


## [method report_player] for everybody at once: [param names] (StringNames), where each is, and health as a fraction.
## Hand the same Array while who is in it stays the same: the slots are looked up only for a new one.
func report_rows(names: Array, positions: PackedVector3Array, health: PackedFloat64Array) -> void:  # perf-lint: allow untyped_array compared by identity, as the native Array comes
	if positions.size() != names.size() or health.size() != names.size():
		push_error("GSNpcDirector.report_rows: the columns differ in length")
		return

	if _player_table() == null:
		return

	if not is_same(names, _row_names):
		_row_names = names
		_row_slots.resize(names.size())

		for i in names.size():
			_row_slots[i] = _join(names[i])

	_table.report(_row_slots, positions, health)


## Forgets a player who disconnected or is spectating, stress and all: a director must not build a peak for
## somebody who left, nor sit in a relax waiting for them to travel.
func forget_player(id: StringName) -> bool:
	if not _players.has(id):
		return false

	var slot: int = _players[id]
	_table.leave(slot)
	_players.erase(id)

	for other in _players:
		if _players[other] > slot:
			_players[other] -= 1

	_row_names = []
	_row_slots.clear()
	return true


## A reported player died. Feeds the skill estimate; no effect while skill is off, or for a player never reported.
func report_death(id: StringName) -> void:
	_note(id, 0)


## A player revived a teammate. Feeds the skill estimate.
func report_revive(id: StringName) -> void:
	_note(id, 1)


## A player killed an enemy. Feeds the skill estimate (weighted 0 by default).
func report_kill(id: StringName) -> void:
	_note(id, 2)


func _note(id: StringName, deed: int) -> void:
	if _players.has(id):
		_table.note(_players[id], deed)


func player_count() -> int:
	return _players.size()


## How far the least-travelled player has come since the relax began. The least, not the most: one player
## scouting ahead while the rest hold a door has not moved the party, and ending the relax then drops a wave on three
## people standing still.
func party_travel() -> float:
	return 0.0 if _players.is_empty() else float(_table.travel())


## Distance from [param point] to the closest player; INF with none. Squared distances over the positions
## [method _scan_players] gathered, one square root at the end: same value as the per-player distance_to
## minimum, and no Dictionary walk or Object cast per candidate point.
func _distance_to_nearest_player(point: Vector3) -> float:
	var one_off := not _scan_valid

	if one_off:
		_scan_players()

	var nearest := INF

	for position in _scan_positions:
		nearest = minf(nearest, point.distance_squared_to(position))

	_scan_valid = _scan_valid and not one_off
	return sqrt(nearest)


## Gathers the players' positions once for a run of [method _distance_to_nearest_player] calls (one spawn
## choice scans every candidate point); [method _end_scan] drops them so a later call sees moved players.
func _scan_players() -> void:
	_scan_valid = true

	_scan_positions = PackedVector3Array() if _players.is_empty() else _table.positions()


func _end_scan() -> void:
	_scan_valid = false


## Where the players are, in [member _players] order: this scan's, or gathered now.
func _positions() -> PackedVector3Array:
	if not _scan_valid:
		_scan_players()
		_scan_valid = false

	return _scan_positions
