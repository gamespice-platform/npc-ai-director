class_name GSNpcDirectorSight
extends RefCounted

## Whether somebody could see a spawn happen: the rays [method GSNpcDirector.choose_spawn_point] casts.

## Eye height at both ends. A ray between two points on the floor is blocked by every kerb and doorstep, so nothing
## would ever count as visible.
const EYES := Vector3.UP * 1.6


## Whether a clear line runs from any of [param eyes] to [param point] in [param viewport]'s 3D world. False without a
## physics world, for [GSNpcSenses]' reason: a scene outside a viewport could otherwise place nothing.
static func any_sees(viewport: Viewport, eyes: PackedVector3Array, point: Vector3) -> bool:
	if viewport == null or viewport.world_3d == null:
		return false

	var space := viewport.world_3d.direct_space_state  # perf-lint: allow singleton_lookup only valid inside this step, so it cannot be kept

	if space == null:
		return false

	var query := PhysicsRayQueryParameters3D.new()  # perf-lint: allow alloc one per spawn point asked about, shared by its rays
	query.to = point + EYES

	for eye in eyes:
		query.from = eye + EYES

		if space.intersect_ray(query).is_empty():
			return true

	return false
