// gen_full_cg_bowg.cpp — Read-only generator for NUKITASHI 2 (v2.0.0) 100% gallery,
// scene, BGM, movie, route, and scenario unlock BOWG v1003 global bank (`saveg.dat`).
// Mounts the 9-volume `root.pfs` chain read-only, parses `list_windows*.tbl` and
// `system/extend/user.lua` in Lua 5.1.5, serializes `gscr` via `pluto.persist`,
// encodes BOWG v1003 (`g.script` only, zero slot pollution), and self-verifies via
// `artc::DecodeNativeGlobals`, `pluto.unpersist`, and `artc::LuaEngine::ImportUnlockGallery`.

#include "config/ini.h"
#include "pack/pack_manager.h"
#include "save/native_save.h"
#include "script/lua_engine.h"
#include "script/pluto_codec.h"
#include "script/pluto_lua.h"

extern "C" {
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
}

#include <zlib.h>

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <unistd.h>
#include <vector>

namespace fs = std::filesystem;

namespace {

void Require(bool ok, const std::string &msg) {
    if (!ok) {
        std::cerr << "GEN_BOWG FAIL: " << msg << "\n";
        std::exit(1);
    }
}

void LoadPackLuaChunk(lua_State *L, const artc::PackManager &pm, const std::string &path) {
    std::vector<uint8_t> bytes;
    Require(pm.Read(path, bytes), "PackManager::Read(" + path + ")");
    const std::string chunk_name = "@" + path;
    Require(luaL_loadbuffer(L, reinterpret_cast<const char *>(bytes.data()),
                            bytes.size(), chunk_name.c_str()) == 0,
            "luaL_loadbuffer(" + path + "): " +
                std::string(lua_tostring(L, -1) ? lua_tostring(L, -1) : "unknown"));
    Require(lua_pcall(L, 0, 0, 0) == 0,
            "lua_pcall(" + path + "): " +
                std::string(lua_tostring(L, -1) ? lua_tostring(L, -1) : "unknown"));
}

std::vector<uint8_t> EncodeBowgV1003(const std::string &g_script_blob) {
    std::vector<uint8_t> payload;
    payload.reserve(g_script_blob.size() + 64);

    auto append_u32 = [&](uint32_t v) {
        for (unsigned i = 0; i < 4; ++i) {
            payload.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFFu));
        }
    };
    auto append_str = [&](const std::string &s) {
        append_u32(static_cast<uint32_t>(s.size()));
        payload.insert(payload.end(),
                       reinterpret_cast<const uint8_t *>(s.data()),
                       reinterpret_cast<const uint8_t *>(s.data()) + s.size());
    };

    // Root object (start = 0):
    // Field 1: empty read_lines map (count = 0)
    const uint32_t field1_offset = static_cast<uint32_t>(payload.size());
    append_u32(0);

    // Field 2: global variable map Strings (count = 1: "g.script" -> g_script_blob)
    const uint32_t field2_offset = static_cast<uint32_t>(payload.size());
    append_u32(1);
    append_str("g.script");
    append_str(g_script_blob);

    // CSerializer object directory + trailing directory offset u32
    const uint32_t directory_offset = static_cast<uint32_t>(payload.size());
    append_u32(1); // object count = 1
    append_u32(0); // root object start = 0
    append_u32(2); // nfields = 2
    append_u32(1);
    append_u32(field1_offset);
    append_u32(2);
    append_u32(field2_offset);
    append_u32(directory_offset);

    std::vector<uint8_t> out = {'B', 'O', 'W', 'G'};
    const uint32_t version = 1003;
    const uint32_t expanded_len = static_cast<uint32_t>(payload.size());
    for (unsigned i = 0; i < 4; ++i) out.push_back(static_cast<uint8_t>((version >> (i * 8)) & 0xFFu));
    for (unsigned i = 0; i < 4; ++i) out.push_back(static_cast<uint8_t>((expanded_len >> (i * 8)) & 0xFFu));

    uLongf comp_len = compressBound(static_cast<uLong>(payload.size()));
    out.resize(12 + static_cast<size_t>(comp_len));
    const int zrc = compress2(out.data() + 12, &comp_len,
                              payload.data(), static_cast<uLong>(payload.size()), 6);
    Require(zrc == Z_OK, "zlib compress2 failed");
    out.resize(12 + static_cast<size_t>(comp_len));
    return out;
}

std::vector<uint8_t> ReadDiskBytes(const fs::path &p) {
    std::ifstream in(p, std::ios::binary | std::ios::ate);
    Require(bool(in), "open written file " + p.string());
    const auto sz = static_cast<size_t>(in.tellg());
    std::vector<uint8_t> buf(sz);
    in.seekg(0);
    if (sz > 0) {
        Require(bool(in.read(reinterpret_cast<char *>(buf.data()),
                             static_cast<std::streamsize>(sz))),
                "read written file " + p.string());
    }
    return buf;
}

} // namespace

int main(int argc, char **argv) {
    const char *home_env = std::getenv("HOME");
    const std::string home = (home_env && home_env[0]) ? std::string(home_env) : std::string();
    const std::string game_dir =
        (argc >= 2) ? std::string(argv[1]) : (home + "/Projects/Gal/NUKITASHI 2/game");
    const std::string out_path =
        (argc >= 3) ? std::string(argv[2])
                    : (home + "/Projects/Gal/NUKITASHI 2/macos-port/state/qa/saveg.dat");
    Require(!game_dir.empty() && !out_path.empty(),
            "Usage: gen_full_cg_bowg <game_dir> <out_saveg_dat_path>");

    // 1. Mount all 9 PFS volumes read-only
    artc::PackManager pm;
    Require(pm.OpenChain((fs::path(game_dir) / "root.pfs").string(), {}),
            "PackManager::OpenChain(root.pfs)");
    Require(pm.Packs().size() == 9,
            "Expected all 9 PFS volumes (root.pfs + .000..003 + .010..013), got " +
                std::to_string(pm.Packs().size()));

    // Verify presence of the reference Lua system scripts inspected by this generator
    for (const char *req_script : {
             "system/extra/cg.lua",
             "system/extra/scene.lua",
             "system/extra/bgm.lua",
             "system/extra/etc.lua",
             "system/extra/scenario.lua",
             "system/ui/title.lua",
             "system/extend/user.lua",
         }) {
        Require(pm.Exists(req_script), std::string("Missing system script ") + req_script);
    }

    // 2. Build 100% unlocked `gscr` table in Lua 5.1.5 + Pluto
    lua_State *L = luaL_newstate();
    Require(L != nullptr, "luaL_newstate");
    luaL_openlibs(L);
    Require(luaL_dostring(L, PLUTO_LUA_SRC) == 0, "register pluto.lua");
    artc::RegisterPlutoCodec(L);

    Require(luaL_dostring(L, "tags = {}; __scenario_vars = {}") == 0, "init Lua globals");
    LoadPackLuaChunk(L, pm, "system/table/list_windows.tbl");
    LoadPackLuaChunk(L, pm, "system/extend/user.lua");

    for (const char *lang_tbl : {
             "system/table/list_windows_ja.tbl",
             "system/table/list_windows_en.tbl",
             "system/table/list_windows_cn.tbl",
             "system/table/list_windows_tw.tbl",
         }) {
        LoadPackLuaChunk(L, pm, lang_tbl);
        const char *collect_scenarios = R"LUA(
            assert(type(lang) == "table", "lang table missing")
            local found_pages = 0
            for k, page_tbl in pairs(lang) do
                if type(k) == "string" and k:match("^ui_scenario%d+$") and type(page_tbl) == "table" then
                    found_pages = found_pages + 1
                    for bk, btn in pairs(page_tbl) do
                        if type(bk) == "string" and bk:find("bt_r", 1, true) and type(btn) == "table" then
                            if type(btn.p2) == "string" and btn.p2 ~= "" then
                                __scenario_vars[string.lower(btn.p2)] = 1
                            end
                        end
                    end
                end
            end
            assert(found_pages >= 10, "expected ui_scenario1..9 + ui_scenario11")
        )LUA";
        Require(luaL_dostring(L, collect_scenarios) == 0,
                std::string("collect scenarios from ") + lang_tbl + ": " +
                    (lua_tostring(L, -1) ? lua_tostring(L, -1) : ""));
    }

    const char *build_gscr_lua = R"LUA(
        assert(type(init) == "table" and init.save_global == "g.script", "unexpected save_global")
        assert(type(csv) == "table", "csv table missing")
        assert(type(csv.extra_cgmode) == "table", "csv.extra_cgmode missing")
        assert(type(csv.extra_scene) == "table", "csv.extra_scene missing")
        assert(type(csv.extra_bgm) == "table", "csv.extra_bgm missing")
        assert(type(csv.extra_movie) == "table", "csv.extra_movie missing")

        gscr = {
            vari = {},
            bg = {},
            ev = {},
            evset = {},
            bgm = {},
            movie = {},
            scr = {},
            scene = {},
            select = {},
            aread = {},
            adv = {},
            vosave = {},
            conf = { page = 1 },
            scenario = { page = 1 },
            cgmd = { [1] = { page = 1 } },
            scen = { [1] = { page = 1 } },
            bgmd = { [1] = { page = 1 }, rep = 0 },
            movi = { [1] = { page = 1 } },
            extraname = "cgmd",
        }

        -- 1) CG sets + all differential CGs from csv.extra_cgmode (+ optional extra_cgopen)
        local cgset_count, cgev_count = 0, 0
        for set, v in pairs(csv.extra_cgmode) do
            gscr.evset[set] = true
            cgset_count = cgset_count + 1
            local m = table.maxn(v) - 2
            for i = 1, m do
                local nm = v[i + 2]
                if type(nm) == "string" and nm ~= "" then
                    if not gscr.ev[nm] then
                        gscr.ev[nm] = true
                        cgev_count = cgev_count + 1
                    end
                end
            end
        end
        if type(_G["extra_cgopen"]) == "function" then
            _G["extra_cgopen"]()
        end

        -- 2) H-scene / event recollections from csv.extra_scene
        local scene_count = 0
        for set, _ in pairs(csv.extra_scene) do
            gscr.scene[set] = true
            scene_count = scene_count + 1
        end

        -- 3) BGM tracks from csv.extra_bgm
        local bgm_count = 0
        for id, _ in pairs(csv.extra_bgm) do
            gscr.bgm[id] = true
            bgm_count = bgm_count + 1
        end

        -- 4) Movies & ending rolls from csv.extra_movie (+ explicit op = true)
        local movie_count = 0
        for id, _ in pairs(csv.extra_movie) do
            gscr.movie[id] = true
            movie_count = movie_count + 1
        end
        gscr.movie.op = true

        -- 5) Top-level clear / open flags on gscr (matching title.lua, route.lua, scenario.lua)
        gscr.extraopen     = true
        gscr.scenariosopen = true
        gscr.clear         = 1
        gscr.allclear      = true
        gscr.logo          = 1
        gscr.mizuhiki24    = true
        gscr.mizuhikiclear = true
        gscr.tokaclear     = true
        gscr.reiclear      = true
        gscr.ikukoclear    = true
        gscr.asaneclear    = true
        gscr.nanaseclear   = true
        gscr.hinamiclear   = true
        gscr.misakiclear   = true
        gscr.fumino01      = true
        gscr.fumino02open  = true
        gscr.fuminolast    = true
        gscr.fuminoclear   = true

        -- 6) Global eval dictionary gscr.vari (read via get_eval("g.<key>"))
        local explicit_vars = {
            "extraopen", "scenariosopen", "clear", "allclear",
            "mizuhiki24", "mizuhikiclear", "tokaclear", "reiclear",
            "ikukoclear", "asaneclear", "nanaseclear", "hinamiclear",
            "misakiclear", "fumino01", "fumino02open", "fuminolast", "fuminoclear",
            "01_c00", "01_c09_tr01", "01_c09_rt01", "01_c09_io01",
            "02_c24", "02_c24_ma01", "06_at01", "07_nk01",
            "08_hw01", "09_mh01", "10_fk01", "10_fk02", "10_fk07",
        }
        for _, k in ipairs(explicit_vars) do
            gscr.vari[k] = 1
        end
        for k, v in pairs(__scenario_vars) do
            gscr.vari[k] = v
        end

        local vari_count = 0
        for _ in pairs(gscr.vari) do vari_count = vari_count + 1 end

        assert(cgset_count == 82, "expected 82 CG sets, got " .. tostring(cgset_count))
        assert(cgev_count > 1000, "expected >1000 CG diffs, got " .. tostring(cgev_count))
        assert(scene_count == 36, "expected 36 scenes, got " .. tostring(scene_count))
        assert(bgm_count == 46, "expected 46 BGM tracks, got " .. tostring(bgm_count))
        assert(movie_count == 6, "expected 6 movies, got " .. tostring(movie_count))
        assert(vari_count >= 120, "expected >=120 vari entries, got " .. tostring(vari_count))

        __persisted = pluto.persist({}, gscr)
        assert(type(__persisted) == "string" and #__persisted > 0, "pluto.persist failed")
        __summary = string.format(
            "cgsets=%d cgdiffs=%d scenes=%d bgms=%d movies=%d vari=%d persisted_bytes=%d",
            cgset_count, cgev_count, scene_count, bgm_count, movie_count, vari_count, #__persisted)
    )LUA";
    Require(luaL_dostring(L, build_gscr_lua) == 0,
            std::string("build_gscr_lua failed: ") +
                (lua_tostring(L, -1) ? lua_tostring(L, -1) : ""));

    lua_getglobal(L, "__persisted");
    size_t raw_len = 0;
    const char *raw_ptr = lua_tolstring(L, -1, &raw_len);
    Require(raw_ptr != nullptr && raw_len > 0, "retrieve __persisted");
    const std::string g_script_blob(raw_ptr, raw_len);
    lua_pop(L, 1);

    lua_getglobal(L, "__summary");
    const std::string summary = lua_tostring(L, -1) ? lua_tostring(L, -1) : "";
    lua_pop(L, 1);
    lua_close(L);

    // 3. Encode BOWG v1003 and write to out_path
    const std::vector<uint8_t> bowg_bytes = EncodeBowgV1003(g_script_blob);
    const fs::path target_path(out_path);
    if (target_path.has_parent_path()) {
        fs::create_directories(target_path.parent_path());
    }
    {
        std::ofstream out(target_path, std::ios::binary | std::ios::trunc);
        Require(bool(out), "open output path " + target_path.string());
        Require(bool(out.write(reinterpret_cast<const char *>(bowg_bytes.data()),
                               static_cast<std::streamsize>(bowg_bytes.size()))),
                "write output path " + target_path.string());
    }

    // 4. Dual self-verification: DecodeNativeGlobals + fresh Lua pluto.unpersist + LuaEngine::ImportUnlockGallery
    const std::vector<uint8_t> disk_bowg = ReadDiskBytes(target_path);
    Require(disk_bowg == bowg_bytes, "disk roundtrip mismatch");

    artc::NativeGlobals decoded;
    std::string decode_err;
    Require(artc::DecodeNativeGlobals(disk_bowg, decoded, decode_err),
            "DecodeNativeGlobals failed: " + decode_err);
    Require(decoded.read_lines.empty(), "Expected empty read_lines in generated BOWG");
    Require(decoded.variables.size() == 1 && decoded.variables.count("g.script") == 1,
            "Expected ONLY 'g.script' in generated BOWG variables");
    Require(decoded.variables.at("g.script") == g_script_blob,
            "Decoded g.script bytes do not match persisted blob");

    lua_State *V = luaL_newstate();
    Require(V != nullptr, "verification luaL_newstate");
    luaL_openlibs(V);
    Require(luaL_dostring(V, PLUTO_LUA_SRC) == 0, "verification pluto.lua");
    artc::RegisterPlutoCodec(V);
    const std::string &ver_blob = decoded.variables.at("g.script");
    lua_pushlstring(V, ver_blob.data(), ver_blob.size());
    lua_setglobal(V, "__ver_blob");
    const char *verify_lua = R"LUA(
        local u = pluto.unpersist({}, __ver_blob)
        assert(type(u) == "table", "unpersisted gscr is not a table")
        local function cnt(t)
            assert(type(t) == "table", "expected subtable")
            local n = 0
            for _ in pairs(t) do n = n + 1 end
            return n
        end
        assert(cnt(u.evset) == 82, "evset count mismatch")
        assert(cnt(u.ev) > 1000, "ev count mismatch")
        assert(cnt(u.scene) == 36, "scene count mismatch")
        assert(cnt(u.bgm) == 46, "bgm count mismatch")
        assert(cnt(u.movie) == 6 and u.movie.op == true, "movie count mismatch")
        assert(u.extraopen == true and u.scenariosopen == true, "open flags mismatch")
        assert(u.clear == 1 and u.allclear == true and u.logo == 1, "clear/logo mismatch")
        assert(u.mizuhiki24 == true and u.mizuhikiclear == true and u.tokaclear == true and
               u.reiclear == true and u.ikukoclear == true and u.asaneclear == true and
               u.nanaseclear == true and u.hinamiclear == true and u.misakiclear == true and
               u.fumino01 == true and u.fumino02open == true and u.fuminolast == true and
               u.fuminoclear == true, "route clear booleans mismatch")
        for _, req in ipairs({
            "extraopen", "scenariosopen", "clear", "allclear",
            "mizuhiki24", "mizuhikiclear", "tokaclear", "reiclear",
            "ikukoclear", "asaneclear", "nanaseclear", "hinamiclear",
            "misakiclear", "fumino01", "fumino02open", "fuminolast", "fuminoclear",
            "01_c00", "01_c09_tr01", "01_c09_rt01", "01_c09_io01",
            "02_c24", "02_c24_ma01", "06_at01", "07_nk01", "08_hw01", "08_hw06",
            "09_mh01", "10_fk01", "10_fk02", "10_fk07"
        }) do
            assert(u.vari[req] == 1, "missing vari[" .. req .. "]=1")
        end
    )LUA";
    Require(luaL_dostring(V, verify_lua) == 0,
            std::string("pluto.unpersist self-check failed: ") +
                (lua_tostring(V, -1) ? lua_tostring(V, -1) : ""));
    lua_close(V);

    // Verify LuaEngine::ImportUnlockGallery accepts the generated BOWG cleanly in an isolated temp dir
    {
        std::string tpl_str = (fs::temp_directory_path() / "nuki2_bowg_chk_XXXXXX").string();
        std::vector<char> tpl(tpl_str.begin(), tpl_str.end());
        tpl.push_back('\0');
        char *tmp_dir = ::mkdtemp(tpl.data());
        Require(tmp_dir != nullptr, "mkdtemp for ImportUnlockGallery check");
        const fs::path iso_dir(tmp_dir);
        artc::PackManager empty_packs;
        artc::LuaEngine eng;
        eng.SetSaveDir(iso_dir.string());
        Require(eng.Init(&empty_packs, artc::Ini{}, "windows", 1600, 900, nullptr),
                "LuaEngine::Init for ImportUnlockGallery check");
        std::string imp_err;
        Require(eng.ImportUnlockGallery(disk_bowg, imp_err),
                "LuaEngine::ImportUnlockGallery failed: " + imp_err);
        fs::remove_all(iso_dir);
    }

    std::cout << "[gen_full_cg_bowg] OK -> " << target_path.string()
              << " (" << bowg_bytes.size() << " bytes BOWG v1003; " << summary << ")\n";
    return 0;
}
