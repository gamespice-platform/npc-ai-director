class_name GSNpcStuckRescue
extends RefCounted

## Notices an NPC that makes no progress toward the survivors: repath, then relocate, then remove so the caller can re-spawn it.
## Pure bookkeeping on the caller's think tick: ask [method due] first, measure distance only then. Progress is the best distance reached, not movement.
## When few are left ([member low_count]) the waits shrink to a third.

const NONE := 0
const REPATH := 1
const RELOCATE := 2
const REMOVE := 3

## GameSpice Sim's GSSimStuckRescue, which holds every number and every NPC's record. Null without gs-sim, and then nothing is stuck.
# native-twin: GSSimStuckRescue.observe
var _native: Object = ClassDB.instantiate(&"GSSimStuckRescue") if ClassDB.class_exists(&"GSSimStuckRescue") else null

## Seconds without progress before a repath, and before a relocation.
var repath_after: float:
	get: return 0.0 if _native == null else _native.repath_after
	set(value):
		if _native != null: _native.repath_after = value
var relocate_after: float:
	get: return 0.0 if _native == null else _native.relocate_after
	set(value):
		if _native != null: _native.relocate_after = value
## Metres closer than its best that counts as progress.
var min_progress: float:
	get: return 0.0 if _native == null else _native.min_progress
	set(value):
		if _native != null: _native.min_progress = value
## Within this of a survivor it is fighting, not stuck.
var engaged_range: float:
	get: return 0.0 if _native == null else _native.engaged_range
	set(value):
		if _native != null: _native.engaged_range = value
## Seconds between checks of one NPC.
var interval: float:
	get: return 0.0 if _native == null else _native.interval
	set(value):
		if _native != null: _native.interval = value
## At or under this many left, the waits shrink to a third. 0 off.
var low_count: int:
	get: return 0 if _native == null else _native.low_count
	set(value):
		if _native != null: _native.low_count = value
## Relocations without progress in between after which it is removed instead. 0 never removes.
var remove_after_relocations: int:
	get: return 0 if _native == null else _native.remove_after_relocations
	set(value):
		if _native != null: _native.remove_after_relocations = value

var repaths: int:
	get: return 0 if _native == null else _native.repaths
	set(value):
		if _native != null: _native.repaths = value
var relocations: int:
	get: return 0 if _native == null else _native.relocations
	set(value):
		if _native != null: _native.relocations = value
var removals: int:
	get: return 0 if _native == null else _native.removals
	set(value):
		if _native != null: _native.removals = value


## Whether [param id] is worth measuring at [param now].
func due(id: int, now: float) -> bool:
	return _native != null and _native.due(id, now)


## Records [param distance] (metres to the nearest survivor) and returns [constant NONE], [constant REPATH],
## [constant RELOCATE] or [constant REMOVE]. A repath is offered once per stall, a relocation after it; relocating resets the clock.
func observe(id: int, distance: float, now: float, live_count: int = 99) -> int:
	return NONE if _native == null else _native.observe(id, distance, now, live_count)


func forget(id: int) -> void:
	if _native != null: _native.forget(id)


func clear() -> void:
	if _native != null: _native.clear()


func describe() -> Dictionary:
	return {} if _native == null else _native.describe()
