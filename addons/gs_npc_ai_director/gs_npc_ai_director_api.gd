extends RefCounted

## gs-npc-ai-director's API level. The rule for bumping it is on [GSAddonApi].
## LEVEL rises by one for anything new a game could call; OLDEST rises to LEVEL when something callable is removed or changes meaning.

# 1 before this file; 2 GSNpcDirectorWaves; 3 skill, difficulty, specials budget; 4 GSWaveSet, GSWaveSpec,
# GSNpcDirectorWaves.from_profile (needs gs-core API level 17); 5 GSNpcDirector.report_rows (one native table);
# 6 GSNpcDirectorFlow.flows_of, furthest_of and native (route and spawn ranking in gs-sim GSSimNpcDirector);
# 7 the director runs in gs-sim (GSSimDirectorStress, GSSimNpcDirector); GSNpcDirectorStress, GSNpcDirectorSkill,
# GSNpcDirectorSight and GSNpcDirectorFlow.native are gone;

# 8 the whole tick is GSSimNpcDirector.tick (needs gs-sim API 390); GSNpcDirectorSpecials.advance, allows and spend are gone.
# 9 GSNpcDirectorWaves.tick is GSSimDirectorWaves.tick (needs gs-sim API 395).
# 10 seconds_left, remaining and daylight run in GSSimDirectorWaves (needs gs-sim API 419).
# 11 GSNpcDirectorFlow.native_sim is gone: the flow always runs in gs-sim (needs gs-sim API 1129).
const LEVEL := 11
const OLDEST := 11
