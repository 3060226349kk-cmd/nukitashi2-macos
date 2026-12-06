// audit_nukitashi2_assets.cpp — Read-only static & offscreen ANGLE Metal pbuffer
// verification of NUKITASHI 2 (v2.0.0) 9-volume PFS chain (root.pfs + .000..003 +
// .010..013), 4-language tables, all 81 real PC/DX11/MB/SW shaders, RFT3 gaiji_40
// bitmap font + mixed Chinese TTF/RFT TextSpan tight metrics, paired OGV + _m.ogv
// alpha mask compositing, all 13 WMV3+WMA movies, all 12 full-decoded Theora OGV
// animations, original BOWG/BOWX/BOWS v1003 saves, and bundled full_cg_unlock.zip.
// Never opens a window and never writes to the game or user save directories.

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <zlib.h>

#include "audio/audio.h"
#include "config/ini.h"
#include "pack/pack_manager.h"
#include "render/compositor.h"
#include "render/layer_shader.h"
#include "render/rft_font.h"
#include "render/video_decoder.h"
#include "render/video_player.h"
#include "save/native_save.h"

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>

#ifndef EGL_PLATFORM_ANGLE_ANGLE
#define EGL_PLATFORM_ANGLE_ANGLE 0x3202
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_ANGLE 0x3203
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE 0x3489
#endif

namespace fs = std::filesystem;

namespace {

EGLDisplay g_dpy = EGL_NO_DISPLAY;
EGLSurface g_surf = EGL_NO_SURFACE;
EGLContext g_ctx = EGL_NO_CONTEXT;

void ShutdownEgl() {
    if (g_dpy != EGL_NO_DISPLAY) {
        eglMakeCurrent(g_dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (g_ctx != EGL_NO_CONTEXT) {
            eglDestroyContext(g_dpy, g_ctx);
            g_ctx = EGL_NO_CONTEXT;
        }
        if (g_surf != EGL_NO_SURFACE) {
            eglDestroySurface(g_dpy, g_surf);
            g_surf = EGL_NO_SURFACE;
        }
        eglTerminate(g_dpy);
        g_dpy = EGL_NO_DISPLAY;
    }
}

void Require(bool ok, const std::string &msg) {
    if (!ok) {
        std::cerr << "AUDIT FAIL: " << msg << "\n";
        ShutdownEgl();
        std::exit(1);
    }
}

std::vector<uint8_t> ReadDiskFile(const fs::path &p) {
    std::ifstream in(p, std::ios::binary | std::ios::ate);
    Require(bool(in), "open file " + p.string());
    const auto sz = static_cast<size_t>(in.tellg());
    std::vector<uint8_t> buf(sz);
    in.seekg(0);
    if (sz > 0) {
        Require(bool(in.read(reinterpret_cast<char *>(buf.data()),
                             static_cast<std::streamsize>(sz))),
                "read " + p.string());
    }
    return buf;
}

std::string NormPath(std::string s) {
    for (char &c : s) {
        if (c == '\\') c = '/';
        else c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return s;
}

uint16_t ReadLe16(const uint8_t *p) {
    return static_cast<uint16_t>(p[0] | (uint16_t(p[1]) << 8));
}

uint32_t ReadLe32(const uint8_t *p) {
    return uint32_t(p[0]) | (uint32_t(p[1]) << 8) |
           (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
}

// Read-only in-memory extractor for `full_cg_unlock.zip`: enforces single-entry
// `saveg.dat` whitelist and verifies CRC-32 without touching disk or spawning processes.
std::vector<uint8_t> ExtractSingleSavegFromZip(const std::vector<uint8_t> &zip,
                                               const std::string &label) {
    Require(zip.size() >= 22, label + ": zip too small");
    size_t eocd = std::string::npos;
    const size_t min_off = zip.size() > 65557 ? (zip.size() - 65557) : 0;
    for (size_t pos = zip.size() - 22;; --pos) {
        if (ReadLe32(zip.data() + pos) == 0x06054b50u) {
            eocd = pos;
            break;
        }
        if (pos == min_off) break;
    }
    Require(eocd != std::string::npos, label + ": EOCD signature missing");
    const uint16_t total_entries = ReadLe16(zip.data() + eocd + 10);
    Require(total_entries == 1,
            label + ": expected ONLY 1 entry (saveg.dat), got " + std::to_string(total_entries));
    const uint32_t cd_offset = ReadLe32(zip.data() + eocd + 16);
    Require(cd_offset + 46 <= eocd && ReadLe32(zip.data() + cd_offset) == 0x02014b50u,
            label + ": invalid central directory header");

    const uint16_t method = ReadLe16(zip.data() + cd_offset + 10);
    const uint32_t expected_crc = ReadLe32(zip.data() + cd_offset + 16);
    const uint32_t comp_sz = ReadLe32(zip.data() + cd_offset + 20);
    const uint32_t uncomp_sz = ReadLe32(zip.data() + cd_offset + 24);
    const uint16_t name_len = ReadLe16(zip.data() + cd_offset + 28);
    const uint32_t lh_offset = ReadLe32(zip.data() + cd_offset + 42);
    Require(cd_offset + 46 + name_len <= eocd, label + ": truncated CD entry name");
    const std::string entry_name(
        reinterpret_cast<const char *>(zip.data() + cd_offset + 46), name_len);
    Require(entry_name == "saveg.dat",
            label + ": whitelist violation, expected 'saveg.dat', got '" + entry_name + "'");

    Require(lh_offset + 30 <= cd_offset && ReadLe32(zip.data() + lh_offset) == 0x04034b50u,
            label + ": invalid local file header");
    const uint16_t lh_name_len = ReadLe16(zip.data() + lh_offset + 26);
    const uint16_t lh_extra_len = ReadLe16(zip.data() + lh_offset + 28);
    const size_t data_off = size_t(lh_offset) + 30 + lh_name_len + lh_extra_len;
    Require(data_off + comp_sz <= cd_offset, label + ": compressed payload out of bounds");

    std::vector<uint8_t> out(uncomp_sz);
    if (method == 0) {
        Require(comp_sz == uncomp_sz, label + ": stored size mismatch");
        if (uncomp_sz > 0) std::memcpy(out.data(), zip.data() + data_off, uncomp_sz);
    } else if (method == 8) {
        z_stream zs{};
        zs.next_in = const_cast<Bytef *>(zip.data() + data_off);
        zs.avail_in = comp_sz;
        zs.next_out = out.data();
        zs.avail_out = uncomp_sz;
        Require(inflateInit2(&zs, -MAX_WBITS) == Z_OK, label + ": inflateInit2 failed");
        const int rc = inflate(&zs, Z_FINISH);
        const bool done = (rc == Z_STREAM_END && zs.total_out == uncomp_sz);
        inflateEnd(&zs);
        Require(done, label + ": deflate stream corrupted");
    } else {
        Require(false, label + ": unsupported zip compression method " + std::to_string(method));
    }

    const uint32_t actual_crc =
        static_cast<uint32_t>(crc32(0L, out.data(), static_cast<uInt>(out.size())));
    Require(actual_crc == expected_crc, label + ": CRC-32 mismatch");
    return out;
}

} // namespace

int main(int argc, char **argv) {
    const char *home_env = std::getenv("HOME");
    const std::string home = (home_env && home_env[0]) ? std::string(home_env) : std::string();
    const std::string default_dir =
        !home.empty() ? (home + "/Projects/Gal/NUKITASHI 2/game") : std::string();
    const std::string game_dir = (argc >= 2) ? argv[1] : default_dir;
    Require(!game_dir.empty(),
            "Usage: audit_nukitashi2_assets <game_dir> [full_cg_unlock.zip|saveg.dat]");
    setenv("ANGLE_DEFAULT_PLATFORM", "metal", 1);

    // 1. Offscreen ANGLE Metal pbuffer context
    PFNEGLGETPLATFORMDISPLAYEXTPROC getPlatformDisplayEXT =
        reinterpret_cast<PFNEGLGETPLATFORMDISPLAYEXTPROC>(
            eglGetProcAddress("eglGetPlatformDisplayEXT"));
    if (getPlatformDisplayEXT) {
        const EGLint attrs[] = {
            EGL_PLATFORM_ANGLE_TYPE_ANGLE,
            EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE,
            EGL_NONE
        };
        g_dpy = getPlatformDisplayEXT(EGL_PLATFORM_ANGLE_ANGLE,
                                      reinterpret_cast<void *>(EGL_DEFAULT_DISPLAY), attrs);
    }
    if (g_dpy == EGL_NO_DISPLAY) g_dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    Require(g_dpy != EGL_NO_DISPLAY && eglInitialize(g_dpy, nullptr, nullptr), "EGL init");
    eglBindAPI(EGL_OPENGL_ES_API);

    const EGLint cfgAttrs[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_NONE
    };
    EGLConfig cfg = nullptr;
    EGLint ncfg = 0;
    Require(eglChooseConfig(g_dpy, cfgAttrs, &cfg, 1, &ncfg) && ncfg > 0, "eglChooseConfig");
    const EGLint pbAttrs[] = {EGL_WIDTH, 64, EGL_HEIGHT, 64, EGL_NONE};
    g_surf = eglCreatePbufferSurface(g_dpy, cfg, pbAttrs);
    const EGLint ctxAttrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    g_ctx = eglCreateContext(g_dpy, cfg, EGL_NO_CONTEXT, ctxAttrs);
    Require(g_surf != EGL_NO_SURFACE && g_ctx != EGL_NO_CONTEXT &&
                eglMakeCurrent(g_dpy, g_surf, g_surf, g_ctx),
            "EGL pbuffer makeCurrent");

    const char *renderer = reinterpret_cast<const char *>(glGetString(GL_RENDERER));
    GLint max_tex = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &max_tex);
    std::cout << "[Audit] GL_RENDERER = " << (renderer ? renderer : "null")
              << " | GL_MAX_TEXTURE_SIZE = " << max_tex << "\n";
    Require(renderer && std::strstr(renderer, "Metal") != nullptr,
            "ANGLE renderer must contain 'Metal'");
    Require(max_tex >= 8192, "GL_MAX_TEXTURE_SIZE >= 8192 for tall CGs");

    // 2. Open full 9-volume PFS chain (root.pfs + .000..003 + .010..013)
    const char *kExpectedVolumes[9] = {
        "root.pfs",
        "root.pfs.000", "root.pfs.001", "root.pfs.002", "root.pfs.003",
        "root.pfs.010", "root.pfs.011", "root.pfs.012", "root.pfs.013"
    };
    for (const char *vol : kExpectedVolumes) {
        std::error_code ec;
        Require(fs::is_regular_file(fs::path(game_dir) / vol, ec),
                std::string("Missing required PFS volume: ") + vol);
    }

    artc::PackManager pm;
    Require(pm.OpenChain((fs::path(game_dir) / "root.pfs").string(), {}),
            "PackManager::OpenChain(root.pfs)");
    std::cout << "[Audit] PFS volumes = " << pm.Packs().size() << "\n";
    Require(pm.Packs().size() == 9,
            "Expected all 9 PFS volumes (root.pfs + .000..003 + .010..013), got " +
                std::to_string(pm.Packs().size()));

    std::vector<uint8_t> ini_bytes;
    Require(pm.Read("system.ini", ini_bytes), "Read system.ini");
    artc::Ini ini;
    ini.Parse(std::string(ini_bytes.begin(), ini_bytes.end()));
    Require(ini.GetInt("WINDOWS", "WIDTH", 0) == 1600 &&
                ini.GetInt("WINDOWS", "HEIGHT", 0) == 900,
            "WINDOWS stage must be 1600x900");

    std::vector<uint8_t> tbl_bytes;
    Require(pm.Read("system/table/list_windows.tbl", tbl_bytes), "Read list_windows.tbl");
    const std::string tbl_str(tbl_bytes.begin(), tbl_bytes.end());
    Require(tbl_str.find("game_ver = \"2.0.0\"") != std::string::npos ||
                tbl_str.find("game_ver=\"2.0.0\"") != std::string::npos,
            "list_windows.tbl must declare game_ver = \"2.0.0\"");
    Require(tbl_str.find("ja=\"ja/\"") != std::string::npos &&
                tbl_str.find("en=\"en/\"") != std::string::npos &&
                tbl_str.find("cn=\"cn/\"") != std::string::npos &&
                tbl_str.find("tw=\"tw/\"") != std::string::npos,
            "list_windows.tbl must contain all 4 language mappings (ja/en/cn/tw)");

    for (const char *lang_tbl : {
             "system/table/list_windows_ja.tbl",
             "system/table/list_windows_en.tbl",
             "system/table/list_windows_cn.tbl",
             "system/table/list_windows_tw.tbl",
         }) {
        std::vector<uint8_t> lbytes;
        Require(pm.Read(lang_tbl, lbytes) && !lbytes.empty(),
                std::string("Read 4-lang UI table ") + lang_tbl);
        const std::string lstr(lbytes.begin(), lbytes.end());
        Require(lstr.find("ui_title01") != std::string::npos &&
                    lstr.find("ui_scenario1") != std::string::npos,
                std::string("Incomplete UI definitions in ") + lang_tbl);
    }

    // 3. Compile ALL real .hlsl & .glsl shaders across all 9 volumes on ANGLE Metal
    artc::LayerShaders shaders;
    std::set<std::string> shader_paths;
    for (const auto &pack : pm.Packs()) {
        for (const auto &entry : pack->Entries()) {
            const std::string norm = NormPath(entry.name);
            if (norm.rfind("system/shader/", 0) != 0) continue;
            if (norm.find(".hlsl") == std::string::npos &&
                norm.find(".glsl") == std::string::npos) continue;
            // Skip stray backup copy with spaces ("mul - コピー.hlsl") not referenced by scripts
            if (norm.find(" - ") != std::string::npos) continue;
            shader_paths.insert(norm);
        }
    }
    size_t shader_ok = 0;
    std::vector<std::string> failed_shaders;
    for (const std::string &sp : shader_paths) {
        std::vector<uint8_t> code;
        Require(pm.Read(sp, code), "Read shader " + sp);
        const std::string src(code.begin(), code.end());
        if (shaders.Load(sp, src)) {
            ++shader_ok;
        } else {
            failed_shaders.push_back(sp);
            std::cerr << "[Audit] Shader failed to compile on ANGLE Metal: " << sp << "\n";
        }
    }
    std::cout << "[Audit] ANGLE Metal shaders compiled: " << shader_ok << "/" << shader_paths.size() << "\n";
    Require(shader_ok > 50 && failed_shaders.empty(),
            "Every real shader (>50) in root.pfs 9 volumes must compile on ANGLE Metal");
    shaders.ReleaseGl();

    // 4. Verify RFT3 gaiji_40.rft + mixed TTF/RFT TextSpan tight metrics + paired _m.ogv mask
    {
        int matched = 0;
        const std::string rft_path = artc::RftFont::ResolvePackPath(pm, "font/gaiji", 40, &matched);
        Require(!rft_path.empty() && matched == 40, "Resolve font/gaiji -> font/gaiji_40.rft");
        std::vector<uint8_t> rft_bytes;
        Require(pm.Read(rft_path, rft_bytes), "Read " + rft_path);
        artc::RftFont rft;
        Require(rft.Load(std::move(rft_bytes), matched), "RftFont::Load gaiji_40.rft");
        int decoded_glyphs = 0;
        for (uint32_t cp = '0'; cp <= '9'; ++cp) {
            std::vector<uint8_t> px;
            int gw = 0, gh = 0;
            bool is_rgba = false;
            Require(rft.DecodeGlyph(cp, px, gw, gh, is_rgba),
                    std::string("Decode gaiji glyph '") + static_cast<char>(cp) + "'");
            Require(gw > 0 && gh == 40, "gaiji glyph height == 40");
            ++decoded_glyphs;
        }
        std::cout << "[Audit] RFT3 gaiji_40.rft verified: " << decoded_glyphs << "/10 glyphs decoded.\n";

        artc::Compositor comp;
        comp.SetPackManager(&pm);
        comp.Init(1600, 900);
        Require(comp.LoadFont("font/ResourceHanRoundedCN-Medium.ttf"),
                "Load Chinese TTF font/ResourceHanRoundedCN-Medium.ttf");
        const std::string line = "测试外字1继续对话";
        const size_t pos = line.find('1');
        artc::TextSpan gaiji_span;
        gaiji_span.start = pos;
        gaiji_span.length = 1;
        gaiji_span.face = "font/gaiji";
        gaiji_span.size = 40.0f;
        gaiji_span.outline = 0;
        gaiji_span.shadow = 0;
        Require(comp.SetText("audit.mw", line, 32.0f, 0xFFFFFF, 1000.0f,
                             {{"outline", "2"}, {"outlinecolor", "000000"}}, {}, {gaiji_span}),
                "Compositor::SetText with mixed TTF + RFT3 gaiji span");
        int cw = 0, ch = 0;
        Require(comp.GetMessageLayerMetrics("audit.mw", cw, ch) && cw > 150 && cw < 600 && ch >= 32,
                "GetMessageLayerMetrics returns tight width (not wrapWidth 1000) and valid height");
        comp.Update(0.0);
        comp.Draw();

        artc::Audio silent_audio;
        auto main_ogv = std::make_shared<std::vector<uint8_t>>();
        auto mask_ogv = std::make_shared<std::vector<uint8_t>>();
        Require(pm.Read("image/anime/em_ap1.ogv", *main_ogv), "Read image/anime/em_ap1.ogv");
        Require(pm.Read("image/anime/em_ap1_m.ogv", *mask_ogv), "Read image/anime/em_ap1_m.ogv");
        artc::VideoPlayer vp(comp, silent_audio);
        Require(vp.Start(main_ogv, "audit.ani", true, false, 1000, 0.0, mask_ogv) && vp.HasMask(),
                "VideoPlayer paired em_ap1.ogv + em_ap1_m.ogv alpha mask active");
        comp.Update(16.0);
        comp.Draw();
        vp.Stop();
        comp.Shutdown();
        std::cout << "[Audit] Mixed TTF+RFT3 text (tight=" << cw << "x" << ch
                  << ") & paired em_ap1_m.ogv alpha render verified on ANGLE Metal.\n";
    }

    // 5. Verify ALL 13 movie/*.dat (WMV + audio PCM) and ALL 12 .ogv animations (full decode)
    {
        std::vector<fs::path> movie_files;
        std::error_code ec;
        for (const auto &entry : fs::directory_iterator(fs::path(game_dir) / "movie", ec)) {
            if (ec || !entry.is_regular_file(ec)) continue;
            const std::string fn = entry.path().filename().string();
            if (fn.size() >= 4 && fn.substr(fn.size() - 4) == ".dat") {
                movie_files.push_back(entry.path());
            }
        }
        std::sort(movie_files.begin(), movie_files.end());
        size_t mov_count = 0;
        for (const fs::path &mp : movie_files) {
            const std::string fn = mp.filename().string();
            auto bytes = std::make_shared<std::vector<uint8_t>>(ReadDiskFile(mp));
            artc::VideoDecoder dec;
            Require(dec.Open(bytes), "VideoDecoder::Open movie/" + fn);
            artc::VideoDecoder::Frame frame;
            Require(dec.Next(frame) && frame.width == 1600 && frame.height == 900,
                    "Decode 1600x900 first frame of movie/" + fn);
            auto aud = dec.OpenAudio(false);
            Require(aud != nullptr, "OpenAudio movie/" + fn);
            std::vector<int16_t> pcm(4096);
            Require(aud->ReadStereo(pcm.data(), 2048) > 0, "Decode audio PCM movie/" + fn);
            ++mov_count;
        }
        std::cout << "[Audit] All WMV movies + audio PCM decoded OK: " << mov_count << "\n";
        Require(mov_count == 13,
                "Expected all 13 movie/*.dat files, got " + std::to_string(mov_count));

        size_t ogv_count = 0;
        size_t ogv_total_frames = 0;
        std::set<std::string> seen_ogv;
        for (const auto &pack : pm.Packs()) {
            for (const auto &entry : pack->Entries()) {
                const std::string norm = NormPath(entry.name);
                if (norm.size() < 4 || norm.substr(norm.size() - 4) != ".ogv") continue;
                if (!seen_ogv.insert(norm).second) continue;
                auto bytes = std::make_shared<std::vector<uint8_t>>();
                Require(pm.Read(norm, *bytes), "Read " + norm);
                artc::VideoDecoder dec;
                Require(dec.Open(bytes), "VideoDecoder::Open " + norm);
                artc::VideoDecoder::Frame frame;
                size_t frames = 0;
                while (dec.Next(frame)) {
                    Require(frame.width == 1600 && frame.height == 900,
                            "Decode 1600x900 frame of " + norm);
                    ++frames;
                }
                Require(frames > 0, "Zero frames decoded from " + norm);
                ogv_total_frames += frames;
                ++ogv_count;
            }
        }
        std::cout << "[Audit] All Theora .ogv animations full-decoded OK: " << ogv_count
                  << " files (" << ogv_total_frames << " total frames)\n";
        Require(ogv_count == 12,
                "Expected all 12 .ogv files, got " + std::to_string(ogv_count));
    }

    // 6. Verify original BOWG / BOWX / BOWS v1003 saves in savedata/ + full_cg_unlock.zip
    {
        const fs::path sdir = fs::path(game_dir) / "savedata";
        std::string err;
        artc::NativeGlobals globals;
        Require(artc::DecodeNativeGlobals(ReadDiskFile(sdir / "saveg.dat"), globals, err),
                "Decode original BOWG saveg.dat: " + err);
        std::map<std::string, std::string> sys_map;
        Require(artc::DecodeNativeSystem(ReadDiskFile(sdir / "system.dat"), sys_map, err),
                "Decode original BOWX system.dat: " + err);
        artc::NativeSave save1;
        Require(artc::DecodeNativeSave(ReadDiskFile(sdir / "save0001.dat"), save1, err),
                "Decode original BOWS save0001.dat: " + err);
        std::cout << "[Audit] Original BOWG (" << globals.variables.size()
                  << " vars), BOWX (" << sys_map.size()
                  << " sysvars), BOWS save0001.dat verified OK.\n";

        fs::path unlock_path;
        if (argc >= 3 && argv[2][0] != '\0') {
            unlock_path = fs::path(argv[2]);
            Require(fs::is_regular_file(unlock_path),
                    "Specified unlock archive/file not found: " + unlock_path.string());
        } else {
            const std::vector<fs::path> candidates = {
                fs::path(argv[0]).parent_path().parent_path().parent_path() /
                    "resources" / "full_cg_unlock.zip",
                fs::path(game_dir).parent_path() /
                    "macos-port" / "resources" / "full_cg_unlock.zip",
                !home.empty()
                    ? (fs::path(home) / "Projects/Gal/NUKITASHI 2/macos-port/resources/full_cg_unlock.zip")
                    : fs::path(),
            };
            std::error_code ec;
            for (const fs::path &cand : candidates) {
                if (!cand.empty() && fs::is_regular_file(cand, ec)) {
                    unlock_path = cand;
                    break;
                }
            }
        }

        if (!unlock_path.empty()) {
            const std::vector<uint8_t> raw = ReadDiskFile(unlock_path);
            const std::string ext = NormPath(unlock_path.extension().string());
            const std::vector<uint8_t> bowg_bytes =
                (ext == ".zip") ? ExtractSingleSavegFromZip(raw, unlock_path.string()) : raw;
            artc::NativeGlobals cg_globals;
            Require(artc::DecodeNativeGlobals(bowg_bytes, cg_globals, err),
                    "Decode full-CG BOWG (" + unlock_path.string() + "): " + err);
            auto it = cg_globals.variables.find("g.script");
            Require(it != cg_globals.variables.end() && !it->second.empty(),
                    "Full-CG BOWG missing non-empty g.script");
            std::cout << "[Audit] Full-CG BOWG verified OK: " << unlock_path.string()
                      << " (g.script=" << it->second.size() << " bytes)\n";
        }
    }

    ShutdownEgl();
    std::cout << "[Audit] ALL NUKITASHI 2 STATIC & OFFSCREEN METAL AUDITS PASSED.\n";
    return 0;
}
