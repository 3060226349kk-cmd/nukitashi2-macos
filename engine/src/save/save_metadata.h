#pragma once
#include "util/save_storage.h"
struct lua_State;
namespace artc {
// Recover only empty dates written by early ARCV save implementations. The
// timestamp is taken from the matching compatibility file, never fabricated.
bool RepairCompatibilitySaveDates(lua_State* lua,VariableBank& bank,const std::string& directory);
// Register an orphan official C++ `[autosave allow="1"]` snapshot (`autosave.dat`)
// into the first unoccupied slot of `g.system.saveslot` during native BOWX/BOWG
// import so PC `autosave.dat` is visible and loadable from the in-game Load UI.
bool RegisterOrphanNativeAutosave(lua_State* lua,VariableBank& bank,const std::string& directory);
}
