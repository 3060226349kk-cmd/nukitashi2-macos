#include "save/save_metadata.h"
#include "save/native_save.h"
extern "C" {
#include "lua.h"
#include "lauxlib.h"
}
#include <ctime>
#include <cstring>
#include <fstream>
#include <sys/stat.h>

namespace artc {
bool RepairCompatibilitySaveDates(lua_State* L,VariableBank& bank,const std::string& directory) {
    auto entry=bank.find("g.system");if(entry==bank.end())return false;
    const int top=lua_gettop(L);
    lua_getglobal(L,"pluto");lua_getfield(L,-1,"unpersist");lua_newtable(L);
    lua_pushlstring(L,entry->second.data(),entry->second.size());
    if(lua_pcall(L,2,1,0) || !lua_istable(L,-1)){lua_settop(L,top);return false;}
    const int root=lua_gettop(L);lua_getfield(L,root,"saveslot");
    if(!lua_istable(L,-1)){lua_settop(L,top);return false;}
    const int slots=lua_gettop(L);bool changed=false;lua_pushnil(L);
    while(lua_next(L,slots)) {
        const int slot=lua_gettop(L);
        if(lua_istable(L,slot)) {
            lua_getfield(L,slot,"date");
            bool empty=lua_isnil(L,-1) || (lua_istable(L,-1) && lua_objlen(L,-1)==0);
            lua_pop(L,1);
            if(empty) {
                lua_getfield(L,slot,"file");const char* name=lua_tostring(L,-1);
                const auto path=name?SavePath(directory,std::string(name)+".dat"):std::string{};lua_pop(L,1);
                char magic[4]{};std::ifstream file(path,std::ios::binary);file.read(magic,4);
                struct stat st{};std::tm date{};
                if(file.gcount()==4 && !std::memcmp(magic,"ARCV",4) && stat(path.c_str(),&st)==0) {
#if defined(_WIN32)
                    const bool valid=localtime_s(&date,&st.st_mtime)==0;
#else
                    const bool valid=localtime_r(&st.st_mtime,&date)!=nullptr;
#endif
                    if(valid) {
                        lua_newtable(L);const int fields[]={date.tm_year+1900,date.tm_mon+1,date.tm_mday,date.tm_hour,date.tm_min,date.tm_sec};
                        for(int i=0;i<6;++i){lua_pushinteger(L,fields[i]);lua_rawseti(L,-2,i+1);}
                        lua_setfield(L,slot,"date");changed=true;
                    }
                }
            }
        }
        lua_pop(L,1);
    }
    if(changed) {
        lua_getglobal(L,"pluto");lua_getfield(L,-1,"persist");lua_newtable(L);lua_pushvalue(L,root);
        if(lua_pcall(L,2,1,0) || !lua_isstring(L,-1))changed=false;
        else {size_t size;const char* value=lua_tolstring(L,-1,&size);entry->second.assign(value,size);}
    }
    lua_settop(L,top);return changed;
}

bool RegisterOrphanNativeAutosave(lua_State* L,VariableBank& bank,const std::string& directory) {
    if(!L || directory.empty()) return false;
    auto entry=bank.find("g.system");
    if(entry==bank.end() || entry->second.empty()) return false;
    const auto auto_path=SavePath(directory,"autosave.dat");
    std::vector<uint8_t> auto_bytes;
    if(auto_path.empty() || !ReadSaveFile(auto_path,auto_bytes)) return false;
    NativeSave auto_save;
    std::string err;
    if(!DecodeNativeSave(auto_bytes,auto_save,err)) return false;

    struct stat st{};
    std::time_t stamp=(stat(auto_path.c_str(),&st)==0) ? st.st_mtime : std::time(nullptr);
    std::tm date{};
#if defined(_WIN32)
    if(localtime_s(&date,&stamp)!=0) return false;
#else
    if(localtime_r(&stamp,&date)==nullptr) return false;
#endif

    static const char* kBridgeLua = R"LUA(
local raw_sys, raw_scr, raw_log, y, mo, d, h, mi, s = ...
if type(pluto) ~= "table" or type(pluto.unpersist) ~= "function" or type(pluto.persist) ~= "function" then
    return nil
end
local ok_s, sys_tbl = pcall(pluto.unpersist, {}, raw_sys)
if not ok_s or type(sys_tbl) ~= "table" or type(sys_tbl.saveslot) ~= "table" then
    return nil
end
local slots = sys_tbl.saveslot
for _, v in pairs(slots) do
    if type(v) == "table" and v.file == "autosave" then
        return nil
    end
end
local target = nil
for i = 1, 8 do
    if slots[i] == nil then
        target = i
        break
    end
end
if not target then return nil end
local title = ""
local text = "AutoSave"
if type(raw_scr) == "string" and #raw_scr > 0 then
    local ok_c, scr_tbl = pcall(pluto.unpersist, {}, raw_scr)
    if ok_c and type(scr_tbl) == "table" and type(scr_tbl.adv) == "table" and type(scr_tbl.adv.title) == "string" then
        title = scr_tbl.adv.title
    end
end
if type(raw_log) == "string" and #raw_log > 0 then
    local ok_l, log_tbl = pcall(pluto.unpersist, {}, raw_log)
    if ok_l and type(log_tbl) == "table" and type(log_tbl.stack) == "table" and #log_tbl.stack > 0 then
        local last_item = log_tbl.stack[#log_tbl.stack]
        if type(last_item) == "table" and type(last_item.text) == "table" then
            local buf = {}
            for _, seg in ipairs(last_item.text) do
                if type(seg) == "string" then buf[#buf + 1] = seg end
            end
            local joined = table.concat(buf)
            if #joined > 0 then text = joined end
        elseif type(last_item) == "table" and type(last_item.text) == "string" and #last_item.text > 0 then
            text = last_item.text
        end
    end
end
slots[target] = {
    file = "autosave",
    title = title,
    text = text,
    date = { y, mo, d, h, mi, s },
}
if type(slots.check) ~= "table" then slots.check = {} end
slots.check["autosave"] = true
if not slots.last then slots.last = target end
if not slots.cont then slots.cont = target end
if not slots.page then slots.page = 1 end
local ok_p, out = pcall(pluto.persist, {}, sys_tbl)
if ok_p and type(out) == "string" and #out > 0 then
    return out
end
return nil
)LUA";

    const int top=lua_gettop(L);
    if(luaL_loadstring(L,kBridgeLua)!=0) {
        lua_settop(L,top);
        return false;
    }
    lua_pushlstring(L,entry->second.data(),entry->second.size());
    const auto scr_it=auto_save.variables.find("scr");
    if(scr_it!=auto_save.variables.end()) lua_pushlstring(L,scr_it->second.data(),scr_it->second.size());
    else lua_pushliteral(L,"");
    const auto log_it=auto_save.variables.find("log");
    if(log_it!=auto_save.variables.end()) lua_pushlstring(L,log_it->second.data(),log_it->second.size());
    else lua_pushliteral(L,"");
    const int fields[]={date.tm_year+1900,date.tm_mon+1,date.tm_mday,date.tm_hour,date.tm_min,date.tm_sec};
    for(int i=0;i<6;++i) lua_pushinteger(L,fields[i]);
    bool registered=false;
    if(lua_pcall(L,9,1,0)==0 && lua_isstring(L,-1)) {
        size_t sz=0;
        const char* out=lua_tolstring(L,-1,&sz);
        if(out && sz>0) {
            entry->second.assign(out,sz);
            registered=true;
        }
    }
    lua_settop(L,top);
    return registered;
}
}
