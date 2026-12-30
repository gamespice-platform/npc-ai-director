@tool
class_name GSNpcDirector
extends "gs_npc_director_inputs.gd"

## Population and pacing. The co-operative survival shooters' director, over a
## [GSNpcSpawner].
##
## [b]Four phases and one number.[/b] BUILD_UP raises the population until the players
## are having a hard time; SUSTAIN holds it there briefly; FADE lets it fall; RELAX
## leaves them alone until they have both breathed and moved. The number is
## [method stress], and it is what makes this a director rather than a spawn
## timer: a team that is struggling gets a moment to recover and a team that is coasting
## gets something to do, from the same rules, with no difficulty setting.
##
## [b]It owns no NPCs.[/b] Every spawn, cap, reclaim and budget is [GSNpcSpawner]'s;
## this decides how many and where, and the spawner is free to refuse. That division is
## why a game can run a director on some maps and not others without two population
## systems.
##
## [codeblock]
## var director := GSNpcDirector.new()
## director.spawner = npcs
## director.rules = GSNpcDirectorRules.new()
## director.flow = GSNpcDirectorFlow.new(map.critical_path)
## director.population = [&"zombie", &"zombie", &"brute"]   # weighted by repetition
## add_child(director)
##
## # Every simulated tick, after the spawner has been given its candidates:
## director.report_player(&"alice", position, health / max_health)
## director.tick(delta)
## [/codeblock]


## The pacing moved on.
signal phase_changed(from: Phase, to: Phase)

## A wave was placed. [param count] is how many actually spawned, not how many were
## asked for — the spawner refuses past its own budget and a listener wants the truth.
signal wave_spawned(at: Vector3, count: int)

enum Phase {
	## Population rising. Ends when the players are having a hard enough time.
	BUILD_UP,
	## Held at the peak, briefly.
	SUSTAIN,
	## Falling back toward the relax figure.
	FADE,
	## Quiet. Ends when the players have both waited and travelled.
	RELAX,
}

@export_group("Wiring")

## The spawner this director drives. Required.
@export var spawner_ref: GSNodeRef = null

@export_group("Rules")

@export var rules: GSNpcDirectorRules = null

## What may be spawned, by id. Repetition is the weighting.
##
## [b]A flat list rather than a table of weights, deliberately.[/b] `[&"zombie",
## &"zombie", &"zombie", &"brute"]` is one brute in four, is obvious at a glance, is a
## line an operator can edit in a JSON file, and cannot express a weight that does not
## add up. A table of floats can, and the first thing anybody does with one is get it
## wrong by 0.05 and never notice.
@export var population: Array[StringName] = []

## Set false to leave the population exactly where it is. For a scripted set piece.
@export var enabled: bool = true

## While this grace runs the director spawns and reclaims nothing; the game ticks it.
var grace: GSNpcDirectorGrace = null

## The spawner, resolved. Assignable directly for a host that has one to hand.
var spawner: GSNpcSpawner = null

## The map's critical path. Null or empty for an arena.
var flow: GSNpcDirectorFlow = null


var _phase: Phase = Phase.BUILD_UP

## Simulated seconds when the current phase began.
var _phase_started: float = 0.0

## Simulated seconds. Advanced by [method tick], never a wall clock.
var _now: float = 0.0

var _last_spawn_at: float = -1000.0
var _last_reclaim_at: float = -1000.0

## How many spawns have come from behind the party, and how many in total. What
## [member GSNpcDirectorRules.behind_fraction] is enforced against.
var _behind_spawns: int = 0
var _total_spawns: int = 0

var _specials := GSNpcDirectorSpecials.new()

## How many live NPCs are near each player, in [member _players] order.
var _threats := PackedInt32Array()

## Numbers per player in GSSimDirectorStress's rows: position, health, stress, travelled, and what the last tick saw.
const STRESS_ROW := 12

## GameSpice Sim's GSSimNpcDirector.
var _sim: Object = GSNpcDirectorFlow.make_sim()

## [method _party_flow] for one spawn choice's scan, while [member _party_known].
var _scan_party: float = 0.0
var _party_known: bool = false

var wave_count: int = 0
var spawn_count: int = 0
var refused_placements: int = 0


## Whether [param site] is allowed in the current phase and by its cap and filter.
## Distance and sight are the caller's, because sight costs a raycast.
# native-twin: GSSimNpcDirector.allows
func _site_allows(site: Variant) -> bool:
	return _sim != null and _sim.allows(self, site)


func _ready() -> void:
	if Engine.is_editor_hint():
		return

	if rules == null:
		rules = GSNpcDirectorRules.new()

	var valid := rules.validate()

	if not valid.ok:
		GSLog.warn(CHANNEL, "director rules are not usable", {
			"why": valid.error.message
		})

	if spawner == null and spawner_ref != null:
		var resolved := spawner_ref.resolve(self)

		if resolved.ok:
			spawner = resolved.value as GSNpcSpawner

	if spawner == null:
		GSLog.warn(CHANNEL, "the director has no spawner and will do nothing", {})

	_specials.reset(rules)

	if rules.skill_enabled or rules.difficulty_enabled or rules.specials_enabled:
		GSLog.info(CHANNEL, "director adaptation on", {
			"skill": rules.skill_enabled,
			"difficulty": rules.difficulty_enabled,
			"specials": rules.specials_enabled,
		})


# --- What the game tells it ---------------------------------------------------


## The multiplier on one player's share of the peak: 1.0 while skill is off or unknown.
func skill_multiplier(id: StringName) -> float:
	if rules == null or not rules.skill_enabled or not _players.has(id):
		return 1.0

	return _table.multiplier(_players[id], rules)


## Enemy accuracy multiplier for the host to apply; 1.0 while difficulty is off.
func enemy_accuracy_multiplier() -> float:
	return GSNpcDirectorDifficulty.accuracy(rules)


## Enemy damage multiplier for the host to apply; 1.0 while difficulty is off.
func enemy_damage_multiplier() -> float:
	return GSNpcDirectorDifficulty.damage(rules)


## Specials that may still be spawned right now by the budget alone.
func special_budget() -> float:
	return _specials.budget


# --- The tick -----------------------------------------------------------------

## One simulated tick: stress, pacing, spawning and reclaiming. gs-sim's own ticks run it without coming here.
# native-twin: GSSimNpcDirector.tick
func tick(delta: float) -> void:
	if _sim != null: _sim.tick(self, delta)


## The party's stress: the worst player's, or the average.
func stress() -> float:
	if _players.is_empty():
		return 0.0

	return _table.stress(rules.stress_from_worst_player)


func _go_to(to: Phase) -> void:
	var from := _phase
	_phase = to
	_phase_started = _now

	if to == Phase.RELAX:
		# The travel counters start now, or the relax ends on distance the party covered
		# during the fight — which is most of it, and the relax would be over before it
		# began.
		if _table != null:
			_table.reset_travel()

	phase_changed.emit(from, to)

	GSLog.debug(CHANNEL, "pacing", {
		"from": Phase.keys()[from],
		"to": Phase.keys()[to],
		"stress": "%.2f" % stress(),
	})


func phase() -> Phase:
	return _phase


func phase_name() -> String:
	return Phase.keys()[_phase]


# --- How many ------------------------------------------------------------------

## How many enemies the director wants alive right now. FADE interpolates rather than dropping: the wave already alive
## walks away or is killed, and the director simply stops replacing it.
# native-twin: GSSimNpcDirector.target
func target_population() -> int:
	return 0 if _sim == null else _sim.target(self)


# --- Where ---------------------------------------------------------------------

## Picks somewhere to put one enemy, or a refusal saying why not. The best-scored legal point wins, not the first: the
## point list is in the order the map generated it, and the first would put every wave in the same doorway.
# native-twin: GSSimNpcDirector.choice
func choose_spawn_point() -> GSResult:
	if spawn_points.is_empty():
		return GSResult.fail(
			GSError.CODE_STATE,
			"The director has no spawn points, so it has nowhere to put anything."
		)

	var found: int = -1 if _sim == null else _sim.choice(self)

	if found < 0:
		return GSResult.fail(
			GSError.CODE_STATE,
			"No spawn point is far enough, near enough and out of sight.",
			"%d considered" % spawn_points.size()
		)

	return GSResult.success(spawn_points[found])


## The index of the point [method _spawn_score] likes best, the first among equals, or -1.
## Runs only for a director or a flow that overrides a hook; everybody else gets the native choice.
func _best_scored(use_sites: bool, allow_behind: bool, ahead_of: float) -> int:
	var best := -1
	var best_score := -INF

	for index in spawn_points.size():
		var site: Variant = _sites[index] if use_sites else null  # perf-lint: allow untyped_var a site is duck-typed
		var score := _spawn_score(spawn_points[index], site, use_sites, allow_behind, ahead_of)

		if score > best_score:
			best_score = score
			best = index

	return best


## How much [method choose_spawn_point] wants [param point] (higher is better), or -INF where
## the rules or its [param site] forbid it.
func _spawn_score(point: Vector3, site: Variant, use_sites: bool, allow_behind: bool, ahead_of: float) -> float:
	var nearest := _distance_to_nearest_player(point)
	var min_distance := rules.spawn_min_distance
	var max_distance := rules.spawn_max_distance
	var sight := "any"

	if use_sites:
		if not _site_allows(site):
			return -INF

		var site_min := float(_site_get(site, "min_player_distance", 0.0))
		var site_max := float(_site_get(site, "max_player_distance", 0.0))
		min_distance = site_min if site_min > 0.0 else min_distance
		max_distance = site_max if site_max > 0.0 else max_distance
		sight = String(_site_get(site, "sight", "any"))

	if nearest < min_distance or nearest > max_distance:
		return -INF

	if sight == "any":
		if rules.spawn_out_of_sight and _is_visible_to_any_player(point):
			return -INF
	elif _is_visible_to_any_player(point) != (sight == "visible_to_players"):
		return -INF

	var score := 0.0

	if flow != null and flow.has_route():
		var point_flow := flow.flow_of(point)
		var party := _scan_party if _party_known else _party_flow()
		if point_flow < party and not allow_behind:
			return -INF

		# Closest to the preferred flow position wins. A director that simply took
		# the furthest-ahead point spawns everything at the end of the map, where it
		# waits for the party for two minutes and then arrives as one enormous wave.
		score = -absf(point_flow - ahead_of)
	else:
		# No route: prefer the middle of the legal band. In an arena "ahead" has no
		# meaning and the useful preference is "not right on top of them, not so far
		# away it never arrives".
		var middle := (min_distance + max_distance) * 0.5
		score = -absf(nearest - middle)

	if use_sites:
		score += (float(_site_get(site, "weight", 1.0)) - 1.0) * SITE_WEIGHT_METRES

	return score


func _party_flow() -> float:
	if flow == null or not flow.has_route() or _players.is_empty():
		return 0.0

	return flow.furthest_of(_positions())


## Whether any player has a clear line from eye height to somebody standing at [param point].
# native-twin: GSSimNpcDirector.sees_from
func _is_visible_to_any_player(point: Vector3) -> bool:
	return _sim != null and _sim.sees_from(spawner, _positions(), point)


# --- Reporting -------------------------------------------------------------------

func now() -> float:
	return _now


func describe() -> Dictionary:
	return {
		"phase": phase_name(),
		"for": "%.1fs" % (_now - _phase_started),
		"stress": "%.2f" % stress(),
		"players": _players.size(),
		"alive": spawner.world_count() if spawner != null else 0,
		"target": target_population(),
		"waves": wave_count,
		"refused": refused_placements,
		"skill": rules.skill_enabled,
		"difficulty": "%.2f acc, %.2f dmg" % [enemy_accuracy_multiplier(), enemy_damage_multiplier()],
		"specials": "%.1f budget, %d spawned, %d denied" % [
			_specials.budget, _specials.spawned, _specials.denied
		],
	}


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()

	out.append("phase        %s for %.1fs" % [phase_name(), _now - _phase_started])
	out.append("stress       %.2f (%s), peak at %.2f" % [
		stress(),
		"worst player" if rules.stress_from_worst_player else "party average",
		rules.peak_stress,
	])
	out.append("population   %d alive, %d wanted" % [
		spawner.world_count() if spawner != null else 0, target_population()
	])
	out.append("travel       %.0f m of %.0f m" % [party_travel(), rules.relax_distance])
	out.append("waves        %d, %d spawned, %d placements refused" % [
		wave_count, spawn_count, refused_placements
	])

	if rules.difficulty_enabled:
		out.append("difficulty   dial %.2f, accuracy x%.2f, damage x%.2f" % [
			GSNpcDirectorDifficulty.dial_of(rules), enemy_accuracy_multiplier(), enemy_damage_multiplier()
		])

	if rules.specials_enabled:
		out.append("specials     %.1f budget, %d spawned, %d denied" % [
			_specials.budget, _specials.spawned, _specials.denied
		])

	var rows: PackedFloat64Array = _table.rows() if not _players.is_empty() else PackedFloat64Array()

	for id in _players:
		var at := _players[id] * STRESS_ROW
		out.append("  %-16s stress %.2f  health %.0f%%  travelled %.0f m%s" % [
			String(id), rows[at + 4], rows[at + 3] * 100.0, rows[at + 5],
			"  skill x%.2f" % skill_multiplier(id) if rules.skill_enabled else ""
		])

	return out
