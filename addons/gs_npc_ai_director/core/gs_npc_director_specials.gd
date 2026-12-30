class_name GSNpcDirectorSpecials
extends RefCounted

## A cooldown budget for special and elite spawns: one is earned per cooldown, up to a cap.
## GameSpice Sim's GSSimNpcDirector.tick earns and spends it.

## Spawns currently available.
var budget: float = 0.0

var spawned: int = 0
var denied: int = 0


## Starts with a full budget so the first special is not delayed.
func reset(rules: GSNpcDirectorRules) -> void:
	budget = float(rules.special_budget_cap)
	spawned = 0
	denied = 0
