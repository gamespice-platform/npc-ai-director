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

## How many live NPCs are near each player, in [member _players] order; see [method _count_threats].
var _threats := PackedInt32Array()

## Overriding one of these keeps [method choose_spawn_point] scoring in script.
const SCORE_HOOKS: PackedStringArray = [
	"_spawn_score", "_distance_to_nearest_player", "_best_scored", "_is_visible_to_any_player",
]

## Numbers per player in GSSimDirectorStress's rows: position, health, stress, travelled, and what the last tick saw.
const STRESS_ROW := 12

## GameSpice Sim's GSSimNpcDirector, asked for once.
var _sim: Object = null
var _sim_asked: bool = false
var _scoring_asked: bool = false
var _scoring_overridden: bool = false

## [method _party_flow] for one spawn choice's scan, while [member _party_known].
var _scan_party: float = 0.0
var _party_known: bool = false

var wave_count: int = 0
var spawn_count: int = 0
var refused_placements: int = 0


## Whether [param site] is allowed in the current phase and by its cap and filter.
## Distance and sight are the caller's, because sight costs a raycast.
func _site_allows(site: Variant) -> bool:
	if not bool(_site_get(site, "enabled", true)):
		return false

	if float(_site_get(site, "weight", 1.0)) <= 0.0:
		return false

	var phases: Variant = _site_get(site, "phases", [])

	if phases is Array and not (phases as Array).is_empty():
		var current := String(Phase.keys()[_phase]).to_lower()
		var listed := false

		for phase_name in phases:
			listed = listed or String(phase_name).to_lower() == current

		if not listed:
			return false

	var cap := int(_site_get(site, "max_alive", 0))

	if cap > 0 and site_alive_fn.is_valid() and int(site_alive_fn.call(site)) >= cap:
		return false

	if site_filter.is_valid():
		return bool(site_filter.call(site, _site_get(site, "position", Vector3.ZERO)))

	return true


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

	return _table.multiplier(_players[id], rules.skill_column())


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

func tick(delta: float) -> void:
	if spawner == null or not enabled:
		return

	if grace != null and grace.is_active():
		return

	_now += delta

	_advance_stress(delta)
	_advance_skill(delta)
	_advance_phase()

	if rules.specials_enabled:
		_specials.advance(rules, delta)

	if _now - _last_spawn_at >= rules.spawn_interval:
		_last_spawn_at = _now
		_spawn_toward_target()

	# No `> 0.0` guard on the interval.
	#
	# Zero means "every tick" here, exactly as it does for `spawn_interval` and for
	# `GSNpcLimits.spawn_interval` — and the first version of this line read it as
	# "never", so a game that turned the wait off got a director that never reclaimed
	# anything. Two settings named the same way meaning opposite things at zero is the
	# kind of difference nobody reads twice.
	if _now - _last_reclaim_at >= rules.reclaim_interval:
		_last_reclaim_at = _now
		_reclaim_behind()


func _advance_stress(delta: float) -> void:
	if _players.is_empty():
		return

	_count_threats()
	_table.advance(delta, rules.stress_per_damage, rules.stress_per_threat, rules.stress_decay, _threats)


## Fills [member _threats] with the live NPCs within the threat radius of each player, in one spawner pass.
## Empty, which counts as none for everybody, with the radius off.
func _count_threats() -> void:
	if rules.stress_threat_radius <= 0.0 or _players.is_empty():
		_threats.clear()
		return

	_threats = spawner.count_near_each(_positions(), rules.stress_threat_radius)


func _advance_skill(delta: float) -> void:
	if rules.skill_enabled and not _players.is_empty():
		_table.advance_skill(delta, rules.skill_column())


## The party's stress: the worst player's, or the average.
func stress() -> float:
	if _players.is_empty():
		return 0.0

	return _table.stress(rules.stress_from_worst_player)


func _advance_phase() -> void:
	var elapsed := _now - _phase_started

	match _phase:
		Phase.BUILD_UP:
			if stress() >= rules.peak_stress:
				_go_to(Phase.SUSTAIN)

		Phase.SUSTAIN:
			if elapsed >= rules.sustain_seconds:
				_go_to(Phase.FADE)

		Phase.FADE:
			if elapsed >= rules.fade_seconds:
				_go_to(Phase.RELAX)

		Phase.RELAX:
			# Both, and this is the pair that makes a relax work. Time alone lets a team
			# that has stopped to argue about a door be attacked on schedule; distance
			# alone lets a team that is sprinting be attacked every few seconds.
			var rested := elapsed >= rules.relax_seconds
			var moved := party_travel() >= rules.relax_distance

			if rested and moved:
				_go_to(Phase.BUILD_UP)
			elif rules.relax_break_stress > 0.0 and stress() >= rules.relax_break_stress:
				# Something has gone wrong that the director did not cause. Left alone
				# the pacing would keep spawning into a fight that is already happening.
				_go_to(Phase.SUSTAIN)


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

## How many enemies the director wants alive right now.
##
## FADE interpolates rather than dropping, which is the whole difference between a wave
## breaking and a wave being deleted: the population it produces is the population that
## is already alive, walking away or being killed, and the director simply stops
## replacing it.
func target_population() -> int:
	var players := maxf(float(_players.size()), 1.0)
	var per_player := rules.build_up_per_player

	match _phase:
		Phase.BUILD_UP:
			per_player = rules.build_up_per_player
		Phase.SUSTAIN:
			per_player = rules.peak_per_player
		Phase.FADE:
			var t := (
				clampf((_now - _phase_started) / rules.fade_seconds, 0.0, 1.0)
				if rules.fade_seconds > 0.0 else 1.0
			)
			per_player = lerpf(rules.peak_per_player, rules.relax_per_player, t)
		Phase.RELAX:
			per_player = rules.relax_per_player

	var wanted := int(round(per_player * players))

	if rules.skill_enabled and not _players.is_empty() and (
		_phase == Phase.SUSTAIN or _phase == Phase.FADE
	):
		wanted = int(round(_skilled_population()))

	return mini(wanted, rules.absolute_cap) if rules.absolute_cap > 0 else wanted


## The sustain or fade population with each player's share of the peak scaled by skill.
func _skilled_population() -> float:
	var relax := rules.relax_per_player
	var t := 0.0

	if _phase == Phase.FADE:
		t = (
			clampf((_now - _phase_started) / rules.fade_seconds, 0.0, 1.0)
			if rules.fade_seconds > 0.0 else 1.0
		)

	if _players.is_empty():
		return 0.0

	return _table.skilled_total(rules.skill_column(), rules.peak_per_player, relax, t)


func _spawn_toward_target() -> void:
	if population.is_empty() or _players.is_empty():
		return

	var wanted := target_population() - spawner.world_count()

	if wanted <= 0:
		return

	var burst := mini(wanted, rules.spawn_burst) if rules.spawn_burst > 0 else wanted
	var placed := 0
	var at := Vector3.ZERO

	for i in burst:
		var spot := choose_spawn_point()

		if not spot.ok:
			refused_placements += 1
			break

		at = spot.value

		# Round-robin through the population list rather than a random pick, so the
		# weighting is exact rather than approached. A random pick from a four-entry
		# list gives four brutes in a row often enough for a player to notice and
		# conclude the director is broken.
		var kind := population[(_total_spawns + i) % population.size()]

		if rules.specials_enabled and rules.special_kinds.has(kind):
			kind = _kind_within_budget(kind, (_total_spawns + i) % population.size())

			if kind == &"":
				continue

		# [b]The spawner says which dimension its world is, and this is the only place the
		# director cares.[/b] Everything above — the stress, the phase, the population
		# target, the scoring of a spawn point — is arithmetic on points in GameSpice NPC's own
		# plane and is identical either way. A 2D game forking this file to change one
		# call would be forking the whole director to avoid a `Vector3`.
		var made: GSNpcInstance = (
			spawner.spawn_2d(kind, GSNpcInstance.from_plane(at), &"director")
			if spawner.two_dimensional
			else spawner.spawn(kind, at, &"director")
		)

		if made != null:
			placed += 1

			if rules.specials_enabled and rules.special_kinds.has(kind):
				_specials.spend()

	if placed <= 0:
		return

	_total_spawns += placed
	spawn_count += placed
	wave_count += 1

	wave_spawned.emit(at, placed)


## [param kind] if the specials budget allows it, else the next ordinary kind, else empty.
func _kind_within_budget(kind: StringName, start: int) -> StringName:
	var alive := 0

	for special in rules.special_kinds:
		alive += spawner.count_of(special)

	if _specials.allows(rules, alive):
		return kind

	_specials.denied += 1

	for offset in population.size():
		var other := population[(start + offset) % population.size()]

		if not rules.special_kinds.has(other):
			return other

	return &""


# --- Where ---------------------------------------------------------------------

## Picks somewhere to put one enemy, or a refusal saying why not.
##
## [b]Preference, not a search for the best.[/b] The candidates are scored and the best
## legal one wins, which sounds like the same thing and is not: an unscored search that
## takes the first legal point puts every wave in the same doorway, because the point
## list is in the order the map generated it.
func choose_spawn_point() -> GSResult:
	if spawn_points.is_empty():
		return GSResult.fail(
			GSError.CODE_STATE,
			"The director has no spawn points, so it has nowhere to put anything."
		)

	var ahead_of := _wanted_flow()
	var allow_behind := (
		rules.behind_fraction > 0.0
		and float(_behind_spawns) < float(maxi(_total_spawns, 1)) * rules.behind_fraction
	)

	var use_sites := not _sites.is_empty() and _sites.size() == spawn_points.size()

	_scan_players()
	_scan_party = _party_flow()
	_party_known = true
	var found := (
		_best_scored(use_sites, allow_behind, ahead_of) if _is_scoring_overridden()
		else _best_native(use_sites, allow_behind, ahead_of)
	)
	_party_known = false
	_end_scan()

	if found < 0:
		return GSResult.fail(
			GSError.CODE_STATE,
			"No spawn point is far enough, near enough and out of sight.",
			"%d considered" % spawn_points.size()
		)

	var best := spawn_points[found]

	# Asked again of the winner alone, exactly as [method _spawn_score] asked it.
	if flow != null and flow.has_route() and flow.flow_of(best) < _party_flow():
		_behind_spawns += 1

	last_site = _sites[found] if use_sites else null
	return GSResult.success(best)


## The index of the point [method _spawn_score] likes best, the first among equals, or -1.
## Runs only for a director or a flow that overrides a hook; everybody else gets [method _best_native].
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


## The same choice in one native call: distances, route, sites and sight rays.
func _best_native(use_sites: bool, allow_behind: bool, ahead_of: float) -> int:
	var sim := _native()

	if sim == null:
		return -1

	var want := PackedFloat64Array([  # perf-lint: allow alloc one per spawn choice
		rules.spawn_min_distance, rules.spawn_max_distance, _scan_party, ahead_of,
		1.0 if allow_behind else 0.0, 1.0 if rules.spawn_out_of_sight else 0.0,
	])
	var route := flow.points if flow != null else PackedVector3Array()
	return sim.choose(route, spawn_points, _scan_positions, want, _site_columns() if use_sites else [], _world())


## The authored sites as GameSpice Sim reads them. Whether a site may be used now stays a rule of ours: it asks the
## game's own callables.
func _site_columns() -> Array:  # perf-lint: allow untyped_array one column of each kind
	var allowed := PackedByteArray()
	var least := PackedFloat64Array()
	var most := PackedFloat64Array()
	var sight := PackedByteArray()
	var weight := PackedFloat64Array()

	for site in _sites:
		allowed.append(1 if _site_allows(site) else 0)
		least.append(float(_site_get(site, "min_player_distance", 0.0)))
		most.append(float(_site_get(site, "max_player_distance", 0.0)))
		weight.append(float(_site_get(site, "weight", 1.0)))

		match String(_site_get(site, "sight", "any")):
			"any":
				sight.append(0)
			"visible_to_players":
				sight.append(2)
			_:
				sight.append(1)

	return [allowed, least, most, sight, weight]


## Whether this director or its flow overrides something the native choice would skip.
func _is_scoring_overridden() -> bool:
	if not _scoring_asked:
		_scoring_asked = true
		_scoring_overridden = GSNativeHooks.overridden(self, GSNpcDirector, SCORE_HOOKS, "npc director spawn choice")

	return _scoring_overridden or _is_flow_overridden()


func _is_flow_overridden() -> bool:
	return flow != null and _native() != null and flow.native_sim() == null


func _native() -> Object:
	if not _sim_asked:
		_sim_asked = true
		_sim = GSNpcDirectorFlow.make_sim()

	return _sim


func _world() -> World3D:
	var viewport := spawner.get_viewport() if spawner != null else null
	return viewport.world_3d if viewport != null else null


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


func _wanted_flow() -> float:
	return _party_flow() + rules.spawn_ahead


## Whether any player has a clear line from eye height to somebody standing at [param point].
func _is_visible_to_any_player(point: Vector3) -> bool:
	var sim := _native()
	return sim != null and sim.sees(_world(), _positions(), point)


# --- Reclaiming ------------------------------------------------------------------

## Removes what the party has left behind.
##
## [b]Behind along the ROUTE, not merely far away.[/b] Distance alone reclaims the wave
## waiting in the room the party is about to walk into, which is the wave that was the
## whole point. GameSpice NPC's own reclaim is the distance-based safety net underneath this.
func _reclaim_behind() -> void:
	var sim := _native()

	if sim == null or flow == null or not flow.has_route() or _players.is_empty():
		return

	var behind_of := _party_flow() - rules.spawn_max_distance

	if not _is_flow_overridden():
		for id in sim.left_behind(spawner, flow.points, behind_of):
			spawner.remove(id, GSNpcSpawner.REASON_RECLAIMED)

		return

	var idle: Array = sim.idle(spawner)  # perf-lint: allow untyped_array ids and places, one call per reclaim
	var flows := flow.flows_of(idle[1])

	for i in flows.size():
		if flows[i] < behind_of:
			spawner.remove(idle[0][i], GSNpcSpawner.REASON_RECLAIMED)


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
