// rft_and_message_regressions.cpp — Synthetic regressions for:
//   1. RFT3 bitmap/raster font parsing and PNG glyph decoding (gaiji);
//   2. GlyphAtlas::LookupBitmap face_id isolation + outline compositing;
//   3. Lua `var system="delete"` dotted subtree wipe;
//   4. Lua `var system="get_message_tags"` + inline `[font]...[/font]` stack;
//   5. Lua `var system="get_message_layer_width"` & `get_message_layer_height`;
//   6. Lua `[file command="delete"]` strictly sandboxed inside save_dir_.
#include "config/ini.h"
#include "pack/pack_manager.h"
#include "render/compositor.h"
#include "render/glyph_atlas.h"
#include "render/rft_font.h"
#include "script/lua_engine.h"
#include "util/snapshot_image.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

void Check(bool ok, const std::string &msg) {
    if (!ok) {
        std::cerr << "FAIL: " << msg << "\n";
        std::exit(1);
    }
}

void AppendU32(std::vector<uint8_t> &buf, uint32_t v) {
    buf.push_back(static_cast<uint8_t>(v & 0xff));
    buf.push_back(static_cast<uint8_t>((v >> 8) & 0xff));
    buf.push_back(static_cast<uint8_t>((v >> 16) & 0xff));
    buf.push_back(static_cast<uint8_t>((v >> 24) & 0xff));
}

// Build a valid synthetic RFT3 archive containing an embedded 4x4 PNG at codepoint '1' (0x31).
std::vector<uint8_t> BuildSyntheticRft3(bool color32) {
    artc::SnapshotImage img;
    img.width = 4;
    img.height = 4;
    img.rgba.assign(4 * 4 * 4, 255);
    std::vector<uint8_t> png;
    Check(img.EncodePng(4, 4, png), "encode synthetic 4x4 PNG for rft3");

    const std::string meta =
        std::string("[FONT]\r\nCOLOR_32 = ") + (color32 ? "1" : "0") +
        "\r\nCHARSET = UTF-8\r\n";

    constexpr uint32_t kTableEntries = 63454;
    const uint32_t meta_off = 12 + kTableEntries * 8;
    const uint32_t png_off = meta_off + static_cast<uint32_t>(meta.size());

    std::vector<uint8_t> rft;
    rft.reserve(png_off + png.size());
    rft.insert(rft.end(), {'r', 'f', 't', '3'});
    AppendU32(rft, meta_off);
    AppendU32(rft, static_cast<uint32_t>(meta.size()));
    rft.resize(meta_off, 0);

    // Codepoint '1' (0x31): table index = 0x31 - 0x21 = 16
    const size_t slot = 12 + static_cast<size_t>('1' - 0x21) * 8;
    const auto write_at = [&](size_t pos, uint32_t v) {
        rft[pos] = static_cast<uint8_t>(v & 0xff);
        rft[pos + 1] = static_cast<uint8_t>((v >> 8) & 0xff);
        rft[pos + 2] = static_cast<uint8_t>((v >> 16) & 0xff);
        rft[pos + 3] = static_cast<uint8_t>((v >> 24) & 0xff);
    };
    write_at(slot, png_off);
    write_at(slot + 4, static_cast<uint32_t>(png.size()));

    rft.insert(rft.end(), meta.begin(), meta.end());
    rft.insert(rft.end(), png.begin(), png.end());
    return rft;
}

} // namespace

int main() {
    // 1. RftFont parsing + glyph decode + GlyphAtlas::LookupBitmap
    {
        artc::RftFont rft;
        Check(rft.Load(BuildSyntheticRft3(true), 40), "RftFont::Load synthetic rft3");
        Check(rft.Valid() && rft.IsColor32(), "RftFont metadata COLOR_32=1");
        Check(rft.HasGlyph('1'), "RftFont has codepoint '1'");
        Check(!rft.HasGlyph('2'), "RftFont absent codepoint '2'");
        std::vector<uint8_t> px;
        int w = 0, h = 0;
        bool is_rgba = false;
        Check(rft.DecodeGlyph('1', px, w, h, is_rgba), "RftFont::DecodeGlyph '1'");
        Check(w == 4 && h == 4 && is_rgba && px.size() == 64, "decoded 4x4 RGBA glyph");

        artc::GlyphAtlas atlas;
        std::vector<uint8_t> cov(4 * 4, 255);
        const auto *e1 = atlas.LookupBitmap({'1', 4.f, 1, 0xFF0000, 0x000000, 1},
                                            cov.data(), 4, 4, 0, -4, false);
        const auto *e2 = atlas.LookupBitmap({'1', 4.f, 1, 0xFF0000, 0x000000, 1},
                                            cov.data(), 4, 4, 0, -4, false);
        Check(e1 != nullptr && e2 == e1 && atlas.Hits() == 1 && atlas.Misses() == 1,
              "GlyphAtlas::LookupBitmap caches by face_id");
        Check(e1->w == 6 && e1->h == 6, "coverage bitmap adds 2*outline padding");
        const auto *e3 = atlas.LookupBitmap({'1', 4.f, 1, 0xFF0000, 0x000000, 2},
                                            px.data(), 4, 4, 0, -4, true);
        Check(e3 != nullptr && e3 != e1 && e3->w == 4 && e3->h == 4,
              "distinct face_id & RGBA bitmap packs without outline expansion");
    }

    // 2. Lua get_message_tags, inline [font]/[/font], get_message_layer_width/height,
    //    var system="delete" subtree clear, and sandboxed [file command="delete"]
    {
        const fs::path tmp = fs::temp_directory_path() / "artc_rft_msg_test";
        std::error_code ec;
        fs::remove_all(tmp, ec);
        fs::create_directories(tmp / "save", ec);
        fs::create_directories(tmp / "outside", ec);
        {
            std::ofstream f(tmp / "save/slot1.dat");
            f << "savedata";
        }
        {
            std::ofstream f(tmp / "outside/keep.dat");
            f << "must_survive";
        }

        artc::Compositor comp;
        comp.Init(1600, 900);
        artc::Ini ini;
        artc::LuaEngine lua;
        Check(lua.Init(nullptr, ini, "windows", 1600, 900, &comp), "LuaEngine::Init");
        lua.SetSaveDir((tmp / "save").string());

        const std::string script = R"lua(
            e:tag{"chgmsg", id="1.0.mw", layered="1"}
            e:tag{"font", face="font/main.ttf", size="32", width="1000", height="200", spacebottom="10"}
            e:tag{"print", data="Hello"}

            -- Verify get_message_tags returns active base font attributes for gaiji()
            e:tag{"var", name="t.ly", system="delete"}
            e:tag{"var", name="t.ly", system="get_message_tags", id="1.0.mw", allfont="1"}
            local a0 = e:var("t.ly.0")
            assert(a0:sub(1, 5) == "font,", "expected font, prefix got: " .. tostring(a0))
            assert(e:var("t.ly.1") == "0", "expected terminator '0' at t.ly.1")
            local r = {}
            local parts = {}
            for tok in string.gmatch(a0, "[^,]+") do table.insert(parts, tok) end
            for i = 2, #parts, 2 do r[parts[i]] = parts[i + 1] end
            assert(tonumber(r.size) == 32, "expected size=32")
            assert(tonumber(r.spacebottom) == 10, "expected spacebottom=10")

            -- Inline [font] ... [/font] (gaiji pattern) must not overwrite base font
            e:tag{"font", face="font/gaiji", size="40", shadow="0", outline="0"}
            e:tag{"print", data="1"}
            e:tag{"/font"}
            e:tag{"print", data="World"}

            -- Verify get_message_tags still sees base size=32 after [/font]
            e:tag{"var", name="t.ly", system="delete"}
            assert(e:var("t.ly.0") == "", "delete must clear dotted child t.ly.0")
            e:tag{"var", name="t.ly", system="get_message_tags", id="1.0.mw", allfont="1"}
            assert(string.find(e:var("t.ly.0"), "size,32", 1, true) ~= nil, "base size restored")

            -- Verify get_message_layer_width / height return positive numbers
            e:tag{"var", name="t.w", system="get_message_layer_width"}
            e:tag{"var", name="t.h", system="get_message_layer_height"}
            assert(tonumber(e:var("t.w")) > 0, "expected positive message width")
            assert(tonumber(e:var("t.h")) > 0, "expected positive message height")

            -- iarsys64.dll GetDllVersion returns "1.0"; unknown callnative methods remain safe no-ops returning ""
            e:tag{"callnative", module="iarsys64.dll", method="GetDllVersion", result="t.dllver"}
            assert(e:var("t.dllver") == "1.0", "iarsys64 GetDllVersion returns 1.0")
            e:tag{"callnative", module="unknown.dll", method="NoSuchMethod", result="t.unk"}
            assert(e:var("t.unk") == "", "unknown callnative returns empty string")
            e:callOeAPI{ type=0 }
            e:callShellExecute{ file="Updater.exe" }
            assert(os.execute() == 0, "sandboxed os.execute returns 0 (no shell)")

            -- Sandboxed [file command="delete"] removes file in save_dir but rejects traversal
            local sp = e:var("s.savepath")
            e:tag{"file", command="delete", target=(sp .. "/slot1.dat")}
            e:tag{"file", command="delete", target="../outside/keep.dat"}
        )lua";
        Check(lua.DoString(script, "rft_and_message_regressions"), "Lua script assertions passed");
        Check(!fs::exists(tmp / "save/slot1.dat"), "file delete removed slot1.dat inside save_dir");
        Check(fs::exists(tmp / "outside/keep.dat"), "file delete refused path traversal outside save_dir");

        // 3. Per-segment numeric Z-order (e.g. save thumbnail .10.0 above card .2,
        //    title logo .10 above heroine .6, negative -273 below basefont below 1.0)
        {
            artc::Compositor zc;
            zc.Init(1600, 900);
            const uint8_t px[4] = {255, 255, 255, 255};
            const char *ids[] = {
                "500.z.bt.1.bg.2", "500.z.bt.1.bg.10.0", "500.z.bt.1.bg.19",
                "500.z.bg.6", "500.z.bg.10", "500.0", "500.d.1",
                "1.80", "1.0", "basefont.font01", "-273"
            };
            for (const char *id : ids) zc.SetPixels(id, px, 1, 1);
            const std::string desc = zc.DescribeDrawList(32);
            auto pos = [&](const std::string &id) {
                const size_t p = desc.find(" " + id + "[");
                Check(p != std::string::npos, "layer present in draw list: " + id);
                return p;
            };
            Check(pos("-273") < pos("basefont.font01") &&
                  pos("basefont.font01") < pos("1.0") &&
                  pos("1.0") < pos("1.80") &&
                  pos("1.80") < pos("500.0") &&
                  pos("500.0") < pos("500.d.1"),
                  "top-level and child rank order preserved");
            Check(pos("500.z.bg.6") < pos("500.z.bg.10"),
                  "title logo segment 10 draws above heroine segment 6");
            Check(pos("500.z.bt.1.bg.2") < pos("500.z.bt.1.bg.10.0") &&
                  pos("500.z.bt.1.bg.10.0") < pos("500.z.bt.1.bg.19"),
                  "save thumbnail segment 10.0 and tag 19 draw above card segment 2");
            zc.Shutdown();
        }

        // 4. lyevent mode="enable"/"disable" preserves init attrs (e.g. key) and
        //    actually toggles rollover/rollout gates (not just click).
        {
            const uint8_t px[4] = {255, 255, 255, 255};
            comp.SetPixels("500.z.bt.1.bg.0", px, 1, 1);
            comp.SetProps("500.z.bt.1.bg.0", {{"left", "0"}, {"top", "0"}, {"w", "100"}, {"h", "100"}});
            comp.SetPixels("500.z.bt.1.bg.2", px, 1, 1);
            comp.SetProps("500.z.bt.1.bg.2", {{"left", "0"}, {"top", "0"}, {"w", "100"}, {"h", "100"}});
            const std::string ev_script = R"lua(
                _over_keys = {}
                _click_keys = {}
                function test_over(e, p) table.insert(_over_keys, tostring(p.key)) end
                function test_click(e, p) table.insert(_click_keys, tostring(p.key)) end
                e:tag{"lyevent", id="500.z.bt.1.bg.0", type="click", handler="calllua", ["function"]="test_click", over="test_over", key="bt_save01", mode="init"}
                e:tag{"lyevent", id="500.z.bt.1.bg.0", type="rollover", handler="calllua", ["function"]="test_over", key="bt_save01", mode="init"}
                e:tag{"lyevent", id="500.z.bt.1.bg.2", type="click", handler="calllua", ["function"]="test_click", over="test_over", key="bt_save01_occ", mode="init"}
                e:tag{"lyevent", id="500.z.bt.1.bg.2", type="rollover", handler="calllua", ["function"]="test_over", key="bt_save01_occ", mode="init"}
                -- Re-enable .0 and disable .2 WITHOUT passing `key` (mirrors NUKITASHI save.lua empty-slot path)
                e:tag{"lyevent", id="500.z.bt.1.bg.0", type="click", handler="calllua", ["function"]="test_click", over="test_over", mode="enable"}
                e:tag{"lyevent", id="500.z.bt.1.bg.0", type="rollover", handler="calllua", ["function"]="test_over", mode="enable"}
                e:tag{"lyevent", id="500.z.bt.1.bg.2", type="click", handler="calllua", ["function"]="test_click", over="test_over", mode="disable"}
                e:tag{"lyevent", id="500.z.bt.1.bg.2", type="rollover", handler="calllua", ["function"]="test_over", mode="disable"}
            )lua";
            Check(lua.DoString(ev_script, "lyevent_toggle_setup"), "lyevent toggle setup");
            lua.SetMousePoint(50.0f, 50.0f);
            lua.ClickAt(50.0f, 50.0f);
            lua.RunEnterFrame();
            lua.EndFrame();
            Check(lua.DoString(
                      "assert(#_over_keys == 1 and _over_keys[1] == 'bt_save01', 'rollover must hit enabled .0 with preserved key, got ' .. tostring(_over_keys[1]))"
                      "assert(#_click_keys == 1 and _click_keys[1] == 'bt_save01', 'click must preserve init key, got ' .. tostring(_click_keys[1]))",
                      "lyevent_toggle_assert"),
                  "lyevent mode toggle preserves key and gates rollover");
        }

        fs::remove_all(tmp, ec);
    }

    std::cout << "rft_and_message_regressions: PASS\n";
    return 0;
}
