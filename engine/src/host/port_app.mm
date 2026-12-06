// port_app.mm — Shared native arm64 macOS shell for artemis-compat ports
// (ANGLE Metal + CoreAudio DefaultOutput). Each game supplies `port_config.h`
// (names, directories, PC-save / Full-CG paths, manuals, key map); everything
// else is common and follows galgame-mac-port & verifying-game-ports:
//   1. Native arm64 Mach-O entry point (no shell wrapper);
//   2. True Metal via Google ANGLE (`ANGLE_DEFAULT_PLATFORM=metal` + explicit
//      `EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE` on a `CAMetalLayer`);
//   3. 60 FPS lock on >65 Hz ProMotion panels (CADisplayLink 60 Hz range +
//      CLOCK_UPTIME_RAW pacer), hardware swap interval 1 on 60 Hz panels;
//   4. Retina backing, 1:1 logical mouse mapping, bidirectional usable-area
//      window fit, notch-safe fullscreen with bottom-up GL Y conversion, sRGB;
//   5. Simplified Chinese menu bar (app / 编辑 / 显示 / 窗口), unique ⌃⌘F,
//      ⌘V in dialogs, physical-keyCode monitor (IME-safe), trackpad step
//      accumulation, frame-boundary PNG screenshots (⌘S);
//   6. Interrupt handling: sleep/wake, hide, miniaturize and focus loss pause
//      the clock/audio and release held keys; screen-parameter changes redraw;
//   7. Read-only zero-copy game directory, isolated Application Support home
//      (`PORT_HOME_ENV` override for QA), timestamped ZIP backups before any
//      import/unlock, and g.script-only whitelist Full-CG unlock.

#include "port_config.h"

#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CADisplayLink.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <spawn.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <fcntl.h>
#include <unistd.h>

#include "audio/audio.h"
#include "audio/audio_channels.h"
#include "config/ini.h"
#include "core/engine_context.h"
#include "log/logger.h"
#include "pack/pack_manager.h"
#include "render/compositor.h"
#include "script/asb_parser.h"
#include "script/dialog_request.h"
#include "script/lua_engine.h"
#include "util/encoding.h"
#include "util/save_storage.h"
#include "util/snapshot_image.h"

#include <algorithm>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <deque>
#include <filesystem>
#include <fstream>
#include <limits>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <vector>

extern char **environ;

#ifndef EGL_PLATFORM_ANGLE_ANGLE
#define EGL_PLATFORM_ANGLE_ANGLE 0x3202
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_ANGLE 0x3203
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE 0x3489
#endif

#ifndef PORT_AUTO_SEED_SAVES_ON_FIRST_BOOT
#ifdef PORT_AUTO_SEED_SAVES
#define PORT_AUTO_SEED_SAVES_ON_FIRST_BOOT PORT_AUTO_SEED_SAVES
#else
#define PORT_AUTO_SEED_SAVES_ON_FIRST_BOOT 0
#endif
#endif

namespace fs = std::filesystem;

namespace {

constexpr int kKeyTap = 1;
constexpr NSString *kPrefGameDir = @PORT_PREF_GAME_DIR;
constexpr NSString *kPrefLimit60 = @PORT_PREF_LIMIT60;

std::string DefaultGameDirectory() {
    if (const char *home = std::getenv("HOME"); home && home[0]) {
        return std::string(home) + "/" PORT_DEFAULT_GAME_DIR_REL;
    }
    return {};
}

BOOL g_dialog_open = NO;
BOOL g_host_suspended = NO;
volatile sig_atomic_t g_qa_sigterm_received = 0;

void HandleQaTerminationSignal(int) {
    g_qa_sigterm_received = 1;
}

struct HostSession;
HostSession *g_session = nullptr;
__weak NSWindow *g_main_window = nil;

struct ScopedDialogGuard {
    BOOL prev;
    bool paused_engine = false;
    ScopedDialogGuard();
    ~ScopedDialogGuard();
};

std::mutex g_log_mutex;
FILE *g_log_file = nullptr;

void WriteLogLine(int level, const std::string &msg) {
    std::lock_guard<std::mutex> lk(g_log_mutex);
    if (!g_log_file) return;
    const char *tag = (level >= artc::kLogError) ? "ERR" :
                      (level >= artc::kLogWarn)  ? "WRN" :
                      (level >= artc::kLogInfo)  ? "INF" : "DBG";
    auto now = std::chrono::system_clock::now();
    std::time_t tt = std::chrono::system_clock::to_time_t(now);
    struct tm tmv{};
    localtime_r(&tt, &tmv);
    char ts[32]{};
    std::strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmv);
    std::fprintf(g_log_file, "[%s][%s] %s\n", ts, tag, msg.c_str());
    std::fflush(g_log_file);
}

NSString *AppDisplayName() {
    NSBundle *b = [NSBundle mainBundle];
    NSString *name = [b objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (![name isKindOfClass:[NSString class]] || name.length == 0)
        name = [b objectForInfoDictionaryKey:@"CFBundleName"];
    if (![name isKindOfClass:[NSString class]] || name.length == 0)
        name = @PORT_TITLE;
    return name;
}

std::string TimestampCompact() {
    std::time_t tt = std::time(nullptr);
    struct tm tmv{};
    localtime_r(&tt, &tmv);
    char buf[32]{};
    std::strftime(buf, sizeof(buf), "%Y%m%d-%H%M%S", &tmv);
    return buf;
}

void WaitUntilUptimeNs(uint64_t target_ns) {
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (target_ns <= now_ns) return;
    static int s_kq = -1;
    if (s_kq < 0) {
        s_kq = ::kqueue();
        if (s_kq >= 0) (void)::fcntl(s_kq, F_SETFD, FD_CLOEXEC);
    }
    constexpr uint64_t kTailSpinNs = 250000ULL;
    const uint64_t delta_ns = target_ns - now_ns;
    if (s_kq >= 0 && delta_ns > kTailSpinNs) {
        struct kevent kev{};
        EV_SET(&kev, 1, EVFILT_TIMER, EV_ADD | EV_ENABLE | EV_ONESHOT,
               NOTE_NSECONDS | NOTE_CRITICAL,
               static_cast<intptr_t>(delta_ns - kTailSpinNs), nullptr);
        struct kevent out{};
        struct timespec timeout{0, static_cast<long>(std::min<uint64_t>(999999999ULL, delta_ns + 5000000ULL))};
        (void)::kevent(s_kq, &kev, 1, &out, 1, &timeout);
    }
    while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < target_ns) {
#if defined(__aarch64__)
        __builtin_arm_yield();
#endif
    }
}

class FramePacer60 {
public:
    void Pace(bool limit60_enabled, int screen_max_fps) {
        if (!limit60_enabled || screen_max_fps <= 65) {
            last_end_ns_ = 0;
            return;
        }
        constexpr uint64_t kPeriod60Ns = 16666667ULL;
        uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        const uint64_t target_ns = (last_end_ns_ > 0) ? (last_end_ns_ + kPeriod60Ns) : 0;
        if (target_ns > now_ns + 200000ULL && (target_ns - now_ns) < 17500000ULL) {
            WaitUntilUptimeNs(target_ns);
            now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        }
        if (target_ns > 0 && now_ns >= target_ns && (now_ns - target_ns) < 2500000ULL) {
            last_end_ns_ = target_ns;
        } else {
            last_end_ns_ = now_ns;
        }
    }
    void Reset() { last_end_ns_ = 0; }

private:
    uint64_t last_end_ns_ = 0;
};

CGFloat QueryScreenNotchTopPoints(NSScreen *screen) {
    if (!screen) return 0.0;
    static CGDirectDisplayID s_cached_id = 0;
    static int s_cached_h = 0;
    static CGFloat s_cached_notch = 0.0;

    NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
    const CGDirectDisplayID did = num ? static_cast<CGDirectDisplayID>(num.unsignedIntValue) : 0;
    const int sh = static_cast<int>(std::lround(screen.frame.size.height));

    CGFloat top = screen.safeAreaInsets.top;
    if (@available(macOS 12.0, *)) {
        top = std::max(top, screen.auxiliaryTopLeftArea.size.height);
        top = std::max(top, screen.auxiliaryTopRightArea.size.height);
    }
    if (top > 0.0) {
        s_cached_id = did;
        s_cached_h = sh;
        s_cached_notch = top;
        return top;
    }
    if (did != 0 && did == s_cached_id && sh == s_cached_h) {
        return s_cached_notch;
    }
    return 0.0;
}

bool AtomicWriteBytes(const fs::path &dst, const uint8_t *data, size_t len) {
    std::error_code ec;
    fs::create_directories(dst.parent_path(), ec);
    const std::string tmp_tpl = (dst.string() + ".tmp.XXXXXX");
    std::vector<char> tpl(tmp_tpl.begin(), tmp_tpl.end());
    tpl.push_back('\0');
    const int fd = ::mkstemp(tpl.data());
    if (fd < 0) return false;
    size_t done = 0;
    while (done < len) {
        const ssize_t n = ::write(fd, data + done, len - done);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            ::close(fd);
            ::unlink(tpl.data());
            return false;
        }
        done += static_cast<size_t>(n);
    }
    if (::fsync(fd) != 0 || ::close(fd) != 0) {
        ::unlink(tpl.data());
        return false;
    }
    if (::rename(tpl.data(), dst.c_str()) != 0) {
        ::unlink(tpl.data());
        return false;
    }
    return true;
}

bool BackupSaveDirectoryZip(const fs::path &save_dir, const fs::path &backup_dir,
                            std::string &out_zip) {
    std::error_code ec;
    if (!fs::exists(save_dir, ec)) return true;
    bool any_file = false;
    for (const auto &entry : fs::directory_iterator(save_dir, ec)) {
        if (!ec && entry.is_regular_file(ec)) {
            any_file = true;
            break;
        }
    }
    if (!any_file) return true; // empty SaveData needs no zip

    fs::create_directories(backup_dir, ec);
    fs::path zip_path = backup_dir / ("SaveData-" + TimestampCompact() + ".zip");
    int suffix = 1;
    while (fs::exists(zip_path, ec)) {
        zip_path = backup_dir / ("SaveData-" + TimestampCompact() + "-" +
                                 std::to_string(suffix++) + ".zip");
    }

    const std::string src_s = save_dir.string();
    const std::string dst_s = zip_path.string();
    const std::string tmp_s = dst_s + ".tmp." + std::to_string(::getpid());
    ::unlink(tmp_s.c_str());
    const char *argv[] = {
        "/usr/bin/ditto", "-c", "-k", "--sequesterRsrc",
        src_s.c_str(), tmp_s.c_str(), nullptr
    };
    pid_t pid = 0;
    if (posix_spawn(&pid, "/usr/bin/ditto", nullptr, nullptr,
                    const_cast<char *const *>(argv), environ) != 0) {
        ::unlink(tmp_s.c_str());
        return false;
    }
    int status = 0;
    if (waitpid(pid, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        ::unlink(tmp_s.c_str());
        return false;
    }
    const auto zip_sz = fs::file_size(tmp_s, ec);
    if (ec || zip_sz == 0 || ::rename(tmp_s.c_str(), dst_s.c_str()) != 0) {
        ::unlink(tmp_s.c_str());
        return false;
    }
    out_zip = dst_s;
    artc::Log(artc::kLogInfo, "backup: saved SaveData snapshot -> " + out_zip);
    return true;
}

// Locate bundled `full_cg_unlock.zip` (whitelist-extracting ONLY `saveg.dat` into an
// isolated temporary directory) or fall back to `<game_dir>/PORT_CG_UNLOCK_REL`.
// Shared by the GUI menu action (`onUnlockFullCg:`) and `--headless-qa --unlock <frame>`.
std::vector<uint8_t> LoadUnlockGalleryBowgBytes(const std::string &game_dir) {
    std::vector<uint8_t> bowgBytes;
    @autoreleasepool {
        NSString *zipRes = [[NSBundle mainBundle] pathForResource:@"full_cg_unlock" ofType:@"zip"];
        if (zipRes.length == 0) {
            NSString *exePath = [[NSBundle mainBundle] executablePath];
            if (exePath.length > 0) {
                NSString *cand = [[[exePath stringByDeletingLastPathComponent]
                    stringByDeletingLastPathComponent]
                    stringByAppendingPathComponent:@"Resources/full_cg_unlock.zip"];
                if ([[NSFileManager defaultManager] isReadableFileAtPath:cand]) {
                    zipRes = cand;
                }
            }
        }
        if (zipRes.length > 0) {
            std::string tmpTpl = (fs::temp_directory_path() / "artc_cg_XXXXXX").string();
            std::vector<char> tpl(tmpTpl.begin(), tmpTpl.end());
            tpl.push_back('\0');
            if (char *dir = ::mkdtemp(tpl.data())) {
                const fs::path tmpDir(dir);
                const std::string zipStr = [zipRes fileSystemRepresentation];
                const std::string outDirStr = tmpDir.string();
                const char *argv[] = {
                    "/usr/bin/unzip", "-q", "-j", zipStr.c_str(), "saveg.dat",
                    "-d", outDirStr.c_str(), nullptr
                };
                pid_t pid = 0;
                int st = 0;
                bool ok = false;
                if (posix_spawn(&pid, "/usr/bin/unzip", nullptr, nullptr,
                                const_cast<char *const *>(argv), environ) == 0) {
                    if (waitpid(pid, &st, 0) > 0 && WIFEXITED(st) && WEXITSTATUS(st) == 0) {
                        ok = true;
                    }
                }
                if (ok) {
                    const fs::path extracted = tmpDir / "saveg.dat";
                    std::ifstream in(extracted, std::ios::binary | std::ios::ate);
                    if (in && in.tellg() > 0) {
                        const auto sz = static_cast<size_t>(in.tellg());
                        bowgBytes.resize(sz);
                        in.seekg(0);
                        if (!in.read(reinterpret_cast<char *>(bowgBytes.data()),
                                     static_cast<std::streamsize>(sz))) {
                            bowgBytes.clear();
                        }
                    }
                }
                std::error_code ec;
                fs::remove_all(tmpDir, ec);
            }
        }
    }
    if (bowgBytes.empty()) {
        const fs::path sidecar = (std::strlen(PORT_CG_UNLOCK_REL) == 0 || game_dir.empty())
            ? fs::path()
            : (fs::path(game_dir) / PORT_CG_UNLOCK_REL);
        if (!sidecar.empty() && ::access(sidecar.c_str(), R_OK) == 0) {
            std::ifstream in(sidecar, std::ios::binary | std::ios::ate);
            if (in && in.tellg() > 0) {
                const auto sz = static_cast<size_t>(in.tellg());
                bowgBytes.resize(sz);
                in.seekg(0);
                if (!in.read(reinterpret_cast<char *>(bowgBytes.data()),
                             static_cast<std::streamsize>(sz))) {
                    bowgBytes.clear();
                }
            }
        }
    }
    return bowgBytes;
}

bool IsValidGameDirectory(const std::string &dir) {
    if (dir.empty()) return false;
    std::error_code ec;
    const fs::path p(dir);
    if (!fs::is_directory(p, ec)) return false;
    if (::access(dir.c_str(), R_OK | X_OK) != 0) return false;
    for (const auto &e : fs::directory_iterator(p, ec)) {
        std::error_code entry_ec;
        if (!e.is_regular_file(entry_ec) || entry_ec) continue;
        std::string ext = e.path().extension().string();
        for (char &c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (ext == ".pfs" && ::access(e.path().c_str(), R_OK) == 0) return true;
    }
    return false;
}

NSString *PromptForGameDirectory(NSString *message) {
    ScopedDialogGuard guard;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"选择" PORT_TITLE_QUOTED "游戏资源目录";
    panel.message = message ?: @"请选择包含 " PORT_PACK_HINT " 的游戏文件夹（只读挂载，不修改原文件）";
    panel.prompt = @"选择文件夹";
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.canCreateDirectories = NO;
    if ([panel runModal] == NSModalResponseOK && panel.URL.path.length > 0) {
        return panel.URL.path;
    }
    return nil;
}

std::string TruncateUtf8HalfWidth(const std::string &src, int max_units) {
    if (max_units <= 0 || src.empty()) return src;
    int units = 0;
    size_t i = 0;
    const size_t n = src.size();
    while (i < n) {
        const unsigned char c = static_cast<unsigned char>(src[i]);
        size_t len = 1;
        int w = 1;
        if ((c & 0x80u) == 0) {
            len = 1;
            w = 1;
        } else if ((c & 0xE0u) == 0xC0u) {
            len = 2;
            w = 2;
        } else if ((c & 0xF0u) == 0xE0u) {
            len = 3;
            w = 2;
        } else if ((c & 0xF8u) == 0xF0u) {
            len = 4;
            w = 2;
        }
        if (i + len > n || units + w > max_units) break;
        units += w;
        i += len;
    }
    return src.substr(0, i);
}

int KeyCodeForPhysicalKey(unsigned short keyCode) { return PortKeyCodeForPhysicalKey(keyCode); }

struct ScriptedTap {
    float x = 0, y = 0;
    long long frame = 0;
    int button = 1; // 0 = move only, 1 = left tap, 2 = right tap
};

struct ScriptedKey {
    int key = 0;
    long long frame = 0;
};

struct ScriptedSnapshot {
    std::string path;
    long long frame = 0;
};

struct HostSession {
    struct RawInput {
        bool is_key = false;
        bool is_move = false;
        int key = 0;
        bool down = false;
        float x = 0, y = 0;
    };

    std::unique_ptr<artc::EngineContext> ctx;
    std::string game_dir;
    fs::path app_home;
    fs::path save_dir;
    fs::path backup_dir;
    fs::path log_dir;

    int stage_w = 1600, stage_h = 900;
    bool limit_60fps = true;
    float qa_render_scale = 0.0f;
    bool isolated_prefs = false;
    bool qa_offscreen = false;
    bool qa_fullscreen = false;
    bool want_fullscreen = false;
    int last_windowed_x = 0, last_windowed_y = 0;
    int last_windowed_w = PORT_STAGE_W, last_windowed_h = PORT_STAGE_H;
    bool auto_seed_requested = false;
    bool pending_firstboot_cg_overlay = false;
    std::string gl_renderer_str;
    bool booted = false;
    bool flushed_exit = false;
    uint64_t drawn_rev = ~0ull;
    bool exit_requested = false;
    int exit_code = 0;
    long long frame_index = 0;
    long long exit_at_frame = 0;

    // Viewport geometry (updated each tick on main/GL thread)
    float pt_w = 1280, pt_h = 720;
    float fb_w = 1280, fb_h = 720;
    float top_inset_pt = 0;

    // Mutex-protected cross-action requests queued from AppKit menu callbacks
    std::mutex mutex;
    std::deque<RawInput> events;
    bool pending_user_screenshot = false;
    bool pending_session_reload = false;
    bool pending_release_all_keys = false;
    bool pending_unlock_gallery = false;
    std::vector<uint8_t> pending_unlock_bowg;
    std::string pending_unlock_backup;
    int pending_win_w = 0;
    int pending_win_h = 0;
    bool pending_fit_screen = false;

    std::vector<ScriptedTap> scripted_taps;
    std::vector<ScriptedKey> scripted_keys;
    std::vector<long long> scripted_unlocks;
    std::string qa_dialog_text;
    std::vector<std::pair<long long, int>> pending_key_up;
    std::vector<ScriptedSnapshot> snapshot_list;
    FramePacer60 pacer;

    bool Open(const std::string &os_id) {
        ctx = std::make_unique<artc::EngineContext>();
        ctx->SetStageOverride(0, 0);
        if (!ctx->Open(game_dir, os_id, {}, save_dir.string())) {
            ctx.reset();
            return false;
        }
        if (qa_offscreen) ctx->audio().SetMasterMute(true);
        stage_w = ctx->stageW();
        stage_h = ctx->stageH();
        flushed_exit = false;
        artc::Log(artc::kLogInfo, "host: opened game_dir=" + game_dir +
                                      " stage=" + std::to_string(stage_w) + "x" +
                                      std::to_string(stage_h) +
                                      " save_dir=" + save_dir.string());
        return true;
    }

    void FlushLiveSystemBank() {
        if (!booted || !ctx || !ctx->Started()) return;
        ctx->lua().DoString(
            "if type(saveWindowsSize)=='function' then pcall(saveWindowsSize) end\n"
            "if type(saveconv)=='function' and type(conf)=='table' and "
            "type(gscr)=='table' and type(sys)=='table' then pcall(saveconv, true) end",
            "live-saveconv");
        (void)ctx->lua().SaveSystemData();
    }

    void UpdateRenderResolution(float gl_vw, float gl_vh) {
        if (!ctx || !ctx->Started() || stage_w <= 0 || stage_h <= 0) return;
        int target_w = 0, target_h = 0;
        if (qa_offscreen) {
            if (qa_render_scale > 1.01f) {
                const float s = std::clamp(qa_render_scale, 1.0f, 2.0f);
                const int rw = static_cast<int>(std::lround(stage_w * s));
                const int rh = static_cast<int>(std::lround(stage_h * s));
                if (rw <= 4096 && rh <= 4096 &&
                    uint64_t(rw) * uint64_t(rh) <= 16777216ULL) {
                    target_w = rw;
                    target_h = rh;
                }
            }
        } else if (stage_w <= 1920 && stage_h <= 1080 &&
                   gl_vw > static_cast<float>(stage_w) * 1.05f &&
                   gl_vh > static_cast<float>(stage_h) * 1.05f) {
            const float ratio = std::min(gl_vw / static_cast<float>(stage_w),
                                         gl_vh / static_cast<float>(stage_h));
            float tier = 1.0f;
            if (ratio >= 1.5f) tier = 2.0f;        // 1600x900 -> 3200x1800 (Retina 2x)
            else if (ratio >= 1.15f) tier = 1.2f;  // 1600x900 -> 1920x1080 (1080p)
            if (tier > 1.0f) {
                int rw = static_cast<int>(std::lround(stage_w * tier));
                int rh = static_cast<int>(std::lround(stage_h * tier));
                if (rw > 4096 || rh > 4096 ||
                    uint64_t(rw) * uint64_t(rh) > 16777216ULL) {
                    const float cap = std::min({
                        4096.0f / static_cast<float>(stage_w),
                        4096.0f / static_cast<float>(stage_h),
                        std::sqrt(16777216.0f /
                                  (static_cast<float>(stage_w) * static_cast<float>(stage_h)))
                    });
                    if (cap > 1.05f) {
                        rw = static_cast<int>(std::lround(stage_w * cap));
                        rh = static_cast<int>(std::lround(stage_h * cap));
                    } else {
                        rw = 0;
                        rh = 0;
                    }
                }
                target_w = rw;
                target_h = rh;
            }
        }
        const int cur_w = ctx->compositor().RenderWidth();
        const int cur_h = ctx->compositor().RenderHeight();
        const int eff_w = target_w > 0 ? target_w : stage_w;
        const int eff_h = target_h > 0 ? target_h : stage_h;
        if (eff_w != cur_w || eff_h != cur_h) {
            ctx->compositor().SetRenderResolution(target_w, target_h);
            drawn_rev = ~0ull;
            artc::Log(artc::kLogInfo,
                      "host: render_fbo=" + std::to_string(eff_w) + "x" + std::to_string(eff_h) +
                          " (stage=" + std::to_string(stage_w) + "x" + std::to_string(stage_h) +
                          ", glyph_ss=" +
                          std::to_string(static_cast<int>(std::lround(
                              ctx->compositor().GlyphSupersampleScale() * 100.0f))) +
                          "%)");
        }
    }

    void FlushSystemDataOnExit() {
        if (flushed_exit || !booted || !ctx || !ctx->Started()) return;
        flushed_exit = true;
        FlushLiveSystemBank();
    }

    bool Boot() {
        if (!ctx || !ctx->Start(true)) return false;
        if (pending_firstboot_cg_overlay) {
            pending_firstboot_cg_overlay = false;
            std::vector<uint8_t> bowgBytes = LoadUnlockGalleryBowgBytes(game_dir);
            if (!bowgBytes.empty()) {
                std::string unlockErr;
                if (ctx->lua().ImportUnlockGallery(bowgBytes, unlockErr)) {
                    artc::Log(artc::kLogInfo,
                              "seed: merged first-boot Full-CG whitelist g.script into SaveData");
                } else {
                    artc::Log(artc::kLogWarn,
                              "seed: first-boot Full-CG whitelist merge failed: " + unlockErr);
                }
            } else {
                artc::Log(artc::kLogWarn,
                          "seed: first-boot Full-CG sidecar not found or unreadable");
            }
        }
        {
            artc::LuaEngine::WindowBridge wb;
            wb.is_fullscreen = [this]() -> bool {
                if (qa_offscreen) return qa_fullscreen;
                NSWindow *w = g_main_window;
                return w && ((w.styleMask & NSWindowStyleMaskFullScreen) != 0);
            };
            wb.set_fullscreen = [this](bool want_fs) -> bool {
                if (qa_offscreen) { qa_fullscreen = want_fs; drawn_rev = ~0ull; return true; }
                NSWindow *w = g_main_window;
                if (!w) return false;
                want_fullscreen = want_fs;
                if ((((w.styleMask & NSWindowStyleMaskFullScreen) != 0)) != want_fs)
                    [w toggleFullScreen:nil];
                return true;
            };
            wb.minimize = [this]() {
                if (qa_offscreen) { if (ctx) ctx->lua().SetSystemValue("minimize", "1"); return; }
                NSWindow *w = g_main_window;
                if (w && ((w.styleMask & NSWindowStyleMaskFullScreen) == 0)) [w miniaturize:nil];
            };
            wb.set_window_size = [this](int w, int h) -> bool {
                if (w <= 0 || h <= 0) return false;
                if (qa_offscreen) {
                    last_windowed_w = w;
                    last_windowed_h = h;
                    pt_w = float(w);
                    pt_h = float(h);
                    drawn_rev = ~0ull;
                    return true;
                }
                NSWindow *win = g_main_window;
                if (win && ((win.styleMask & NSWindowStyleMaskFullScreen) != 0)) {
                    want_fullscreen = false;
                    [win toggleFullScreen:nil];
                }
                last_windowed_w = w;
                last_windowed_h = h;
                std::lock_guard<std::mutex> lk(mutex);
                pending_fit_screen = false; pending_win_w = w; pending_win_h = h;
                return true;
            };
            wb.get_desktop_size = [this](int *x, int *y, int *w, int *h) -> bool {
                if (qa_offscreen) {
                    if (x) *x = 0; if (y) *y = 0; if (w) *w = 1920; if (h) *h = 1080;
                    return true;
                }
                NSScreen *scr = g_main_window ? g_main_window.screen : [NSScreen mainScreen];
                const NSRect vf = scr ? scr.visibleFrame : NSMakeRect(0, 0, 1920, 1080);
                if (x) *x = int(std::lround(vf.origin.x));
                if (y) *y = int(std::lround(vf.origin.y));
                if (w) *w = int(std::lround(vf.size.width));
                if (h) *h = int(std::lround(vf.size.height));
                return true;
            };
            wb.get_window_rect = [this](int *x, int *y, int *w, int *h) -> bool {
                if (qa_offscreen) {
                    if (x) *x = last_windowed_x; if (y) *y = last_windowed_y;
                    if (w) *w = last_windowed_w; if (h) *h = last_windowed_h;
                    return true;
                }
                NSWindow *win = g_main_window;
                if (!win) return false;
                const BOOL is_fs = ((win.styleMask & NSWindowStyleMaskFullScreen) != 0) || want_fullscreen;
                if (is_fs) {
                    if (x) *x = last_windowed_x;
                    if (y) *y = last_windowed_y;
                    if (w) *w = last_windowed_w;
                    if (h) *h = last_windowed_h;
                    return true;
                }
                const NSRect cr = [win contentRectForFrameRect:win.frame];
                last_windowed_x = int(std::lround(cr.origin.x));
                last_windowed_y = int(std::lround(cr.origin.y));
                last_windowed_w = int(std::lround(cr.size.width));
                last_windowed_h = int(std::lround(cr.size.height));
                if (x) *x = last_windowed_x;
                if (y) *y = last_windowed_y;
                if (w) *w = last_windowed_w;
                if (h) *h = last_windowed_h;
                return true;
            };
            ctx->lua().SetWindowBridge(std::move(wb));
        }
        ctx->lua().SetDialogHandler([this](artc::DialogRequest &req) -> bool {
            if (qa_offscreen) {
                RequestReleaseAllKeys();
                const std::string initial = !qa_dialog_text.empty()
                    ? qa_dialog_text
                    : (!req.text.empty() ? req.text : req.message);
                if (req.has_input) req.text = TruncateUtf8HalfWidth(initial, req.textfieldsize);
                req.accepted = true;
                return true;
            }
            ScopedDialogGuard guard;
            RequestReleaseAllKeys();
            bool accepted = false;
            @autoreleasepool {
                NSAlert *alert = [[NSAlert alloc] init];
                alert.messageText = [NSString
                    stringWithUTF8String:req.title.empty() ? "提示" : req.title.c_str()];
                if (req.has_input) {
                    [alert addButtonWithTitle:@"确定"];
                    [alert addButtonWithTitle:@"取消"];
                    NSTextField *field = [[NSTextField alloc]
                        initWithFrame:NSMakeRect(0, 0, 280, 24)];
                    const std::string &initial = !req.text.empty() ? req.text : req.message;
                    if (!initial.empty()) {
                        NSString *initNs = [NSString stringWithUTF8String:initial.c_str()] ?: @"";
                        field.stringValue = initNs;
                        field.placeholderString = initNs;
                    }
                    [alert setAccessoryView:field];
                    [alert layout];
                    [alert.window makeFirstResponder:field];
                    [field selectText:nil];
                    const NSModalResponse r = [alert runModal];
                    if (r == NSAlertFirstButtonReturn) {
                        accepted = true;
                        std::string s = field.stringValue ? [field.stringValue UTF8String] : "";
                        req.text = TruncateUtf8HalfWidth(s, req.textfieldsize);
                    }
                } else if (req.has_result) {
                    if (!req.message.empty()) {
                        alert.informativeText = [NSString stringWithUTF8String:req.message.c_str()] ?: @"";
                    }
                    [alert addButtonWithTitle:@"确定"];
                    [alert addButtonWithTitle:@"取消"];
                    accepted = ([alert runModal] == NSAlertFirstButtonReturn);
                } else {
                    if (!req.message.empty()) {
                        alert.informativeText = [NSString stringWithUTF8String:req.message.c_str()] ?: @"";
                    }
                    [alert addButtonWithTitle:@"确定"];
                    [alert runModal];
                    accepted = true;
                }
            }
            req.accepted = accepted;
            return accepted;
        });
        {
            float vx_pt = 0, vy_top_pt = 0, vw_pt = 1, vh_pt = 1;
            ComputeStageViewportPoints(&vx_pt, &vy_top_pt, &vw_pt, &vh_pt);
            const float rx = (pt_w > 0.f) ? (fb_w / pt_w) : 1.f;
            const float ry = (pt_h > 0.f) ? (fb_h / pt_h) : 1.f;
            UpdateRenderResolution(vw_pt * rx, vh_pt * ry);
        }
        if (!ctx->BootFramework(false)) return false;
        booted = true;
        return true;
    }

    void Enqueue(const RawInput &ev) {
        std::lock_guard<std::mutex> lk(mutex);
        events.push_back(ev);
        if (events.size() > 512) events.pop_front();
    }

    void Pointer(float x, float y, bool move, bool down) {
        RawInput ev;
        ev.x = x;
        ev.y = y;
        ev.is_move = move;
        ev.down = down;
        ev.key = kKeyTap;
        Enqueue(ev);
    }

    void Key(int key, bool down) {
        RawInput ev;
        ev.is_key = true;
        ev.key = key;
        ev.down = down;
        Enqueue(ev);
    }

    void RequestReleaseAllKeys() {
        std::lock_guard<std::mutex> lk(mutex);
        // Discard stale pre-resign input events so a keyDown queued right
        // before focus loss/modal open cannot replay after ReleaseAllKeys().
        events.clear();
        pending_release_all_keys = true;
    }

    void ReleaseAllKeysOnMainThread() {
        RequestReleaseAllKeys();
        if (ctx && ctx->Started()) ctx->lua().ReleaseAllKeys();
    }

    void ComputeStageViewportPoints(float *vx_pt, float *vy_top_pt,
                                    float *vw_pt, float *vh_pt) const {
        const float safe_y = std::max(0.0f, top_inset_pt);
        const float safe_h = std::max(1.0f, pt_h - safe_y);
        const float safe_w = std::max(1.0f, pt_w);
        const float s = std::min(safe_w / float(stage_w), safe_h / float(stage_h));
        *vw_pt = float(stage_w) * s;
        *vh_pt = float(stage_h) * s;
        *vx_pt = (safe_w - *vw_pt) * 0.5f;
        *vy_top_pt = safe_y + (safe_h - *vh_pt) * 0.5f;
    }

    void MapPoint(float px, float py, float *sx, float *sy) const {
        float vx = 0, vy_top = 0, vw = 1, vh = 1;
        ComputeStageViewportPoints(&vx, &vy_top, &vw, &vh);
        *sx = (px - vx) / vw * float(stage_w);
        *sy = (py - vy_top) / vh * float(stage_h);
    }

    void DrainInput() {
        std::deque<RawInput> batch;
        bool release_all = false;
        {
            std::lock_guard<std::mutex> lk(mutex);
            batch.swap(events);
            release_all = pending_release_all_keys;
            pending_release_all_keys = false;
        }
        if (!ctx || !ctx->Started()) return;
        artc::LuaEngine *lua = &ctx->lua();
        if (release_all) lua->ReleaseAllKeys();
        int touch = 0;
        bool tapped = false;
        float tap_x = 0, tap_y = 0;
        for (const auto &ev : batch) {
            if (ev.is_key) {
                if (ev.down) lua->PushKeyDown(ev.key);
                else lua->PushKeyUp(ev.key);
                continue;
            }
            float sx = 0, sy = 0;
            MapPoint(ev.x, ev.y, &sx, &sy);
            if (ev.is_move) {
                lua->SetMousePoint(sx, sy);
                lua->DragMove(sx, sy);
                continue;
            }
            lua->SetMousePoint(sx, sy);
            if (ev.down) {
                lua->PushKeyDown(kKeyTap);
                touch = 1;
                lua->BeginDrag(sx, sy);
            } else {
                lua->PushKeyUp(kKeyTap);
                touch = 0;
                const bool dragging = lua->DragMoved();
                lua->EndDrag();
                if (!dragging) {
                    tapped = true;
                    tap_x = sx;
                    tap_y = sy;
                }
            }
            lua->SetTouchCount(touch);
        }
        if (tapped) lua->ClickAt(tap_x, tap_y);
    }

    void DrainQueued() {
        if (!ctx || !ctx->Started()) return;
        artc::LuaEngine &lua = ctx->lua();
        artc::AsbRunner &runner = ctx->runner();
        while (!lua.IsWaiting() && lua.HasQueuedTag()) {
            std::string name;
            std::vector<std::pair<std::string, std::string>> attrs;
            if (!lua.PopQueuedTag(&name, &attrs)) break;
            if (name == "jump" || name == "call") {
                std::string file, label;
                for (const auto &kv : attrs) {
                    if (kv.first == "file") file = kv.second;
                    else if (kv.first == "label") label = kv.second;
                }
                if (name == "call") runner.Call(file, label);
                else runner.Jump(file, label);
            } else {
                lua.DispatchTag(name, attrs, false);
            }
        }
    }

    void Step() {
        if (!ctx || !ctx->Started()) return;
        artc::LuaEngine &lua = ctx->lua();
        artc::AsbRunner &runner = ctx->runner();
        if (runner.Loaded() && !runner.Halted() && !lua.IsWaiting()) {
            const int budget = lua.SkipActive() ? 32 : 4;
            for (int i = 0; i < budget && runner.Loaded() && !runner.Halted(); ++i) {
                runner.ExecuteLine(lua);
                DrainQueued();
                if (lua.IsWaiting()) break;
            }
        } else if (!lua.IsWaiting() && lua.HasQueuedTag()) {
            DrainQueued();
        }
    }

    void PresentToDefaultFramebuffer() {
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_DEPTH_TEST);
        glDisable(GL_CULL_FACE);
        glViewport(0, 0, static_cast<GLsizei>(fb_w), static_cast<GLsizei>(fb_h));
        glClearColor(0.f, 0.f, 0.f, 1.f);
        glClear(GL_COLOR_BUFFER_BIT);

        float vx_pt = 0, vy_top_pt = 0, vw_pt = 1, vh_pt = 1;
        ComputeStageViewportPoints(&vx_pt, &vy_top_pt, &vw_pt, &vh_pt);
        const float rx = (pt_w > 0.f) ? (fb_w / pt_w) : 1.f;
        const float ry = (pt_h > 0.f) ? (fb_h / pt_h) : 1.f;
        // Convert top-down AppKit view Y into bottom-up OpenGL ES viewport Y so
        // fullscreen Notch safe-area deduction pushes the stage down cleanly and
        // stays 1:1 aligned with MapPoint() mouse coordinates.
        const float bottom_y_pt = std::max(0.f, pt_h - (vy_top_pt + vh_pt));
        const GLint gl_vx = static_cast<GLint>(std::lround(vx_pt * rx));
        const GLint gl_vy = static_cast<GLint>(std::lround(bottom_y_pt * ry));
        const GLsizei gl_vw = std::max<GLsizei>(1, static_cast<GLsizei>(std::lround(vw_pt * rx)));
        const GLsizei gl_vh = std::max<GLsizei>(1, static_cast<GLsizei>(std::lround(vh_pt * ry)));
        UpdateRenderResolution(static_cast<float>(gl_vw), static_cast<float>(gl_vh));
        glViewport(gl_vx, gl_vy, gl_vw, gl_vh);
        ctx->compositor().Draw();
    }

    bool SaveStagePng(const fs::path &out_path) {
        if (!ctx || !ctx->Started()) return false;
        artc::SnapshotImage img;
        std::vector<uint8_t> png;
        if (!ctx->compositor().Snapshot(img) ||
            !img.EncodePng(img.width, img.height, png)) {
            return false;
        }
        return AtomicWriteBytes(out_path, png.data(), png.size());
    }

    bool Tick(float backing_w, float backing_h, float points_w, float points_h,
              float safe_top_pt, double advance_dt_ms = 0.0) {
        const float next_fb_w = std::max(1.f, backing_w);
        const float next_fb_h = std::max(1.f, backing_h);
        const float next_pt_w = std::max(1.f, points_w);
        const float next_pt_h = std::max(1.f, points_h);
        const float next_top_inset = std::max(0.f, safe_top_pt);
        if (std::fabs(next_fb_w - fb_w) > 0.5f || std::fabs(next_fb_h - fb_h) > 0.5f ||
            std::fabs(next_pt_w - pt_w) > 0.5f || std::fabs(next_pt_h - pt_h) > 0.5f ||
            std::fabs(next_top_inset - top_inset_pt) > 0.5f) {
            drawn_rev = ~0ull;
        }
        fb_w = next_fb_w;
        fb_h = next_fb_h;
        pt_w = next_pt_w;
        pt_h = next_pt_h;
        top_inset_pt = next_top_inset;

        bool do_reload = false;
        bool do_user_shot = false;
        bool do_unlock = false;
        std::vector<uint8_t> unlock_bowg;
        std::string unlock_backup;
        {
            std::lock_guard<std::mutex> lk(mutex);
            do_reload = pending_session_reload;
            pending_session_reload = false;
            do_user_shot = pending_user_screenshot;
            pending_user_screenshot = false;
            if (pending_unlock_gallery) {
                do_unlock = true;
                pending_unlock_gallery = false;
                unlock_bowg.swap(pending_unlock_bowg);
                unlock_backup.swap(pending_unlock_backup);
            }
        }

        if (do_unlock && ctx && ctx->Started()) {
            // Persist live conf/sys (e.g. first-boot language selection) to disk
            // BEFORE backing up SaveData and importing g.script, so same-session
            // first-boot unlocks create Backups/*.zip and preserve conf.language.
            FlushLiveSystemBank();
            if (unlock_backup.empty()) {
                (void)BackupSaveDirectoryZip(save_dir, backup_dir, unlock_backup);
            }
            std::string importErr;
            if (ctx->lua().ImportUnlockGallery(unlock_bowg, importErr)) {
                artc::Log(artc::kLogInfo, "unlock: full CG gallery imported at frame boundary");
                do_reload = true;
                if (!qa_offscreen) {
                    NSString *zipStr = unlock_backup.empty()
                        ? nil
                        : [NSString stringWithUTF8String:unlock_backup.c_str()];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        ScopedDialogGuard guard;
                        NSAlert *ok = [[NSAlert alloc] init];
                        ok.messageText = @"全 CG 与全回想已解锁";
                        ok.informativeText = zipStr
                            ? [NSString stringWithFormat:@"已导入全部鉴赏室 CG、回想与音乐解锁状态，现有进度槽与语言设置保持不变。\n原存档已备份至：\n%@", zipStr]
                            : @"已导入全部鉴赏室 CG、回想与音乐解锁状态，现有进度槽与语言设置保持不变。";
                        [ok addButtonWithTitle:@"好"];
                        [ok runModal];
                    });
                }
            } else {
                artc::Log(artc::kLogError, "unlock: failed: " + importErr);
                if (qa_offscreen) {
                    exit_code = 2;
                    exit_requested = true;
                } else {
                    NSString *errNs = [NSString stringWithUTF8String:importErr.c_str()] ?: @"未知错误";
                    dispatch_async(dispatch_get_main_queue(), ^{
                        ScopedDialogGuard guard;
                        NSAlert *err = [[NSAlert alloc] init];
                        err.alertStyle = NSAlertStyleCritical;
                        err.messageText = @"解锁数据校验失败";
                        err.informativeText = errNs;
                        [err addButtonWithTitle:@"好"];
                        [err runModal];
                    });
                }
            }
        }

        if (do_reload && ctx) {
            artc::Log(artc::kLogInfo, "host: reloading session at frame boundary");
            ctx->Shutdown();
            booted = false;
            drawn_rev = ~0ull;
            if (!Open("windows")) {
                exit_code = 1;
                exit_requested = true;
                return false;
            }
        }

        if (ctx && ctx->Started() && ctx->lua().ConsumeResetRequest()) {
            artc::Log(artc::kLogInfo, "host: script [reset] requested; re-running boot chain");
            ctx->ResetSession();
            booted = false;
            drawn_rev = ~0ull;
        }
        if (ctx && ctx->Started() && ctx->lua().ConsumeExitRequest()) {
            artc::Log(artc::kLogInfo, "host: script exit requested");
            FlushSystemDataOnExit();
            exit_requested = true;
            return false;
        }
        if (!booted && !Boot()) {
            exit_code = 1;
            exit_requested = true;
            return false;
        }
        if (advance_dt_ms > 0.0 && ctx && ctx->Started()) {
            ctx->lua().AdvanceClockMs(advance_dt_ms);
            if (ctx->audio().IsMasterMuted()) ctx->audio().AdvanceMuted(advance_dt_ms);
        }

        DrainInput();
        bool did_draw = false;
        if (ctx && ctx->Started()) {
            ++frame_index;
            for (auto it = scripted_unlocks.begin(); it != scripted_unlocks.end();) {
                if (*it == frame_index) {
                    std::vector<uint8_t> bowg = LoadUnlockGalleryBowgBytes(game_dir);
                    if (bowg.empty()) {
                        artc::Log(artc::kLogError,
                                  "unlock: scripted unlock failed (no readable full_cg_unlock.zip or sidecar saveg.dat)");
                        exit_code = 2;
                        exit_requested = true;
                    } else {
                        std::lock_guard<std::mutex> lk(mutex);
                        pending_unlock_bowg = std::move(bowg);
                        pending_unlock_backup.clear();
                        pending_unlock_gallery = true;
                    }
                    it = scripted_unlocks.erase(it);
                } else {
                    ++it;
                }
            }
            for (auto it = pending_key_up.begin(); it != pending_key_up.end();) {
                if (it->first == frame_index) {
                    ctx->lua().PushKeyUp(it->second);
                    it = pending_key_up.erase(it);
                } else {
                    ++it;
                }
            }
            for (auto it = scripted_keys.begin(); it != scripted_keys.end();) {
                if (it->frame == frame_index) {
                    ctx->lua().PushKeyDown(it->key);
                    pending_key_up.push_back({frame_index + 2, it->key});
                    it = scripted_keys.erase(it);
                } else {
                    ++it;
                }
            }
            for (auto it = scripted_taps.begin(); it != scripted_taps.end();) {
                if (it->frame == frame_index) {
                    if (it->button == 0) {
                        ctx->lua().SetMousePoint(it->x, it->y);
                    } else if (it->button == 2) {
                        ctx->lua().SetMousePoint(1, 1);
                        ctx->lua().SetMousePoint(it->x, it->y);
                        ctx->lua().PushKeyDown(2);
                        pending_key_up.push_back({frame_index + 3, 2});
                    } else {
                        ctx->lua().SetMousePoint(1, 1);
                        ctx->lua().SetMousePoint(it->x, it->y);
                        ctx->lua().PushKeyDown(kKeyTap);
                        ctx->lua().BeginDrag(it->x, it->y);
                        ctx->lua().PushKeyUp(kKeyTap);
                        ctx->lua().EndDrag();
                        ctx->lua().SetTouchCount(0);
                        ctx->lua().ClickAt(it->x, it->y);
                    }
                    it = scripted_taps.erase(it);
                } else {
                    ++it;
                }
            }

            ctx->lua().RunEnterFrame();
            DrainQueued();
            Step();

            ctx->compositor().Update(ctx->lua().NowMs());
            const double now = ctx->lua().NowMs();
            const bool animating =
                ctx->compositor().PendingAnimationMs(now) > 0 ||
                ctx->compositor().TransitionActive() ||
                ctx->compositor().PendingTextMs(now) > 0;
            if (drawn_rev != ctx->compositor().Revision() || animating) {
                PresentToDefaultFramebuffer();
                drawn_rev = ctx->compositor().Revision();
                did_draw = true;
            }

            for (auto it = snapshot_list.begin(); it != snapshot_list.end();) {
                if (it->frame == frame_index) {
                    if (!SaveStagePng(it->path)) {
                        artc::Log(artc::kLogError, "host: scripted snapshot failed: " + it->path);
                        exit_code = 1;
                        exit_requested = true;
                    } else {
                        artc::Log(artc::kLogInfo, "host: snapshot -> " + it->path);
                    }
                    it = snapshot_list.erase(it);
                } else {
                    ++it;
                }
            }

            if (do_user_shot) {
                @autoreleasepool {
                    NSString *pics = [NSSearchPathForDirectoriesInDomains(
                        NSPicturesDirectory, NSUserDomainMask, YES) firstObject];
                    if (pics.length == 0) pics = [@"~/Pictures" stringByExpandingTildeInPath];
                    NSString *sub = [pics stringByAppendingPathComponent:AppDisplayName()];
                    fs::path shot_dir([sub fileSystemRepresentation]);
                    const std::string stamp = TimestampCompact();
                    fs::path shot_path = shot_dir / ("Screenshot-" + stamp + ".png");
                    std::error_code shot_ec;
                    for (int suffix = 1; fs::exists(shot_path, shot_ec); ++suffix) {
                        shot_path = shot_dir / ("Screenshot-" + stamp + "-" +
                                                std::to_string(suffix) + ".png");
                    }
                    if (SaveStagePng(shot_path)) {
                        artc::Log(artc::kLogInfo, "screenshot: saved " + shot_path.string());
                        NSSound *shutter = [NSSound soundNamed:@"Tink"];
                        [shutter play];
                    } else {
                        artc::Log(artc::kLogError, "screenshot: failed to save " + shot_path.string());
                    }
                }
            }

            ctx->lua().EndFrame();
            if (exit_at_frame > 0 && frame_index >= exit_at_frame) {
                FlushSystemDataOnExit();
                exit_requested = true;
            }
        }
        return did_draw;
    }
};

ScopedDialogGuard::ScopedDialogGuard() : prev(g_dialog_open) {
    g_dialog_open = YES;
    if (!prev && !g_host_suspended && g_session && g_session->ctx && g_session->ctx->Started()) {
        g_session->ctx->lua().PauseClock();
        g_session->ctx->lua().PauseAudio();
        paused_engine = true;
    }
}

ScopedDialogGuard::~ScopedDialogGuard() {
    g_dialog_open = prev;
    if (paused_engine && !g_host_suspended && g_session && g_session->ctx && g_session->ctx->Started()) {
        g_session->ctx->lua().ResumeClock();
        g_session->ctx->lua().ResumeAudio();
        g_session->pacer.Reset();
    }
}

} // namespace

// ---------------------------------------------------------------------------
// PortMetalView — CAMetalLayer + Google ANGLE (Metal Backend) NSView
// ---------------------------------------------------------------------------

@interface PortMetalView : NSView {
    EGLDisplay _eglDisplay;
    EGLConfig _eglConfig;
    EGLSurface _eglSurface;
    EGLContext _eglContext;
    CADisplayLink *_displayLink;
    CGSize _lastDrawablePx;
    CGFloat _scrollAccumY;
}
- (BOOL)setupAngleMetal;
- (void)startDisplayLink;
- (void)setDisplayLinkPaused:(BOOL)paused;
- (void)updateDisplayLinkRate;
- (void)syncLayerScaleAndDrawable;
- (void)teardownGl;
@end

@implementation PortMetalView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _eglDisplay = EGL_NO_DISPLAY;
        _eglConfig = nullptr;
        _eglSurface = EGL_NO_SURFACE;
        _eglContext = EGL_NO_CONTEXT;
        _displayLink = nil;
        _lastDrawablePx = CGSizeZero;
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
    }
    return self;
}

- (CALayer *)makeBackingLayer {
    CAMetalLayer *metalLayer = [CAMetalLayer layer];
    metalLayer.opaque = YES;
    // Keep colorspace nil so NSWindow's explicit sRGB colorSpace governs output
    // without Display P3 oversaturation (galgame-mac-port §4.5).
    return metalLayer;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)becomeFirstResponder { return YES; }

- (void)syncLayerScaleAndDrawable {
    CAMetalLayer *ml = (CAMetalLayer *)self.layer;
    if (![ml isKindOfClass:[CAMetalLayer class]]) return;
    const CGFloat scale = self.window ? self.window.backingScaleFactor : 2.0;
    if (std::fabs(ml.contentsScale - scale) > 1e-3) {
        ml.contentsScale = scale;
    }
    const NSRect bounds = self.bounds;
    const CGSize px = CGSizeMake(std::max(1.0, std::round(bounds.size.width * scale)),
                                 std::max(1.0, std::round(bounds.size.height * scale)));
    if (std::fabs(px.width - _lastDrawablePx.width) > 0.5 ||
        std::fabs(px.height - _lastDrawablePx.height) > 0.5) {
        ml.drawableSize = px;
        _lastDrawablePx = px;
        if (g_session) g_session->drawn_rev = ~0ull; // force redraw on resize
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self syncLayerScaleAndDrawable];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self syncLayerScaleAndDrawable];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self syncLayerScaleAndDrawable];
}

- (BOOL)setupAngleMetal {
    setenv("ANGLE_DEFAULT_PLATFORM", "metal", 1);
    [self syncLayerScaleAndDrawable];

    PFNEGLGETPLATFORMDISPLAYEXTPROC getPlatformDisplayEXT =
        reinterpret_cast<PFNEGLGETPLATFORMDISPLAYEXTPROC>(
            eglGetProcAddress("eglGetPlatformDisplayEXT"));
    if (getPlatformDisplayEXT) {
        const EGLint displayAttrs[] = {
            EGL_PLATFORM_ANGLE_TYPE_ANGLE,
            EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE,
            EGL_NONE
        };
        _eglDisplay = getPlatformDisplayEXT(
            EGL_PLATFORM_ANGLE_ANGLE,
            reinterpret_cast<void *>(EGL_DEFAULT_DISPLAY),
            displayAttrs);
    }
    if (_eglDisplay == EGL_NO_DISPLAY) {
        _eglDisplay = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    }
    if (_eglDisplay == EGL_NO_DISPLAY) {
        artc::Log(artc::kLogError, "metal: eglGetDisplay failed");
        return NO;
    }
    EGLint major = 0, minor = 0;
    if (!eglInitialize(_eglDisplay, &major, &minor)) {
        artc::Log(artc::kLogError, "metal: eglInitialize failed");
        return NO;
    }
    eglBindAPI(EGL_OPENGL_ES_API);

    const EGLint configAttrs[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_NONE
    };
    EGLint numConfigs = 0;
    if (!eglChooseConfig(_eglDisplay, configAttrs, &_eglConfig, 1, &numConfigs) ||
        numConfigs < 1) {
        artc::Log(artc::kLogError, "metal: eglChooseConfig failed");
        return NO;
    }

    _eglSurface = eglCreateWindowSurface(
        _eglDisplay, _eglConfig,
        (__bridge EGLNativeWindowType)self.layer, nullptr);
    if (_eglSurface == EGL_NO_SURFACE) {
        artc::Log(artc::kLogError, "metal: eglCreateWindowSurface on CAMetalLayer failed");
        return NO;
    }

    const EGLint ctxAttrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    _eglContext = eglCreateContext(_eglDisplay, _eglConfig, EGL_NO_CONTEXT, ctxAttrs);
    if (_eglContext == EGL_NO_CONTEXT) {
        artc::Log(artc::kLogError, "metal: eglCreateContext failed");
        return NO;
    }
    if (!eglMakeCurrent(_eglDisplay, _eglSurface, _eglSurface, _eglContext)) {
        artc::Log(artc::kLogError, "metal: eglMakeCurrent failed");
        return NO;
    }
    eglSwapInterval(_eglDisplay, 1);

    const char *vendor = reinterpret_cast<const char *>(glGetString(GL_VENDOR));
    const char *renderer = reinterpret_cast<const char *>(glGetString(GL_RENDERER));
    const char *version = reinterpret_cast<const char *>(glGetString(GL_VERSION));
    GLint max_tex = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &max_tex);
    artc::Log(artc::kLogInfo,
              std::string("metal: EGL ") + std::to_string(major) + "." +
                  std::to_string(minor) + " | vendor=" + (vendor ? vendor : "?") +
                  " | renderer=" + (renderer ? renderer : "?") +
                  " | version=" + (version ? version : "?") +
                  " | max_tex=" + std::to_string(max_tex));

    if (!renderer || std::strstr(renderer, "Metal") == nullptr) {
        artc::Log(artc::kLogError,
                  std::string("metal: expected ANGLE Metal Renderer, got ") +
                      (renderer ? renderer : "null"));
        return NO;
    }
    return YES;
}

- (void)updateDisplayLinkRate {
    if (!_displayLink) return;
    const bool limit60 = g_session ? g_session->limit_60fps : true;
    NSScreen *scr = self.window.screen ?: [NSScreen mainScreen];
    const int maxFps = scr ? static_cast<int>(scr.maximumFramesPerSecond) : 60;
    if (limit60) {
        _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, 60.0f, 60.0f);
    } else {
        const float hi = static_cast<float>(std::max(60, maxFps));
        _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, hi, hi);
    }
    if (g_session) g_session->pacer.Reset();
}

- (void)startDisplayLink {
    if (_displayLink) return;
    _displayLink = [self displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
    [self updateDisplayLinkRate];
    [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)setDisplayLinkPaused:(BOOL)paused {
    if (_displayLink) _displayLink.paused = paused;
    if (!paused && g_session) {
        g_session->pacer.Reset();
        g_session->drawn_rev = ~0ull;
    }
}

- (void)onDisplayLink:(CADisplayLink *)sender {
    (void)sender;
    if (!g_session || g_dialog_open || _eglDisplay == EGL_NO_DISPLAY) return;

    NSWindow *win = self.window;
    NSScreen *scr = win.screen ?: [NSScreen mainScreen];
    const int maxFps = scr ? static_cast<int>(scr.maximumFramesPerSecond) : 60;
    g_session->pacer.Pace(g_session->limit_60fps, maxFps);

    // Process queued window size changes on the main thread before drawing.
    // While exiting fullscreen, keep the request queued until windowed mode
    // is active so presets / fit-screen are never silently dropped.
    const BOOL inFullScreen = win && ((win.styleMask & NSWindowStyleMaskFullScreen) != 0);
    int reqW = 0, reqH = 0;
    bool reqFit = false;
    if (!inFullScreen && !g_session->want_fullscreen) {
        std::lock_guard<std::mutex> lk(g_session->mutex);
        reqW = g_session->pending_win_w;
        reqH = g_session->pending_win_h;
        reqFit = g_session->pending_fit_screen;
        g_session->pending_win_w = 0;
        g_session->pending_win_h = 0;
        g_session->pending_fit_screen = false;
    }
    if (win && !inFullScreen && !g_session->want_fullscreen && (reqFit || (reqW > 0 && reqH > 0))) {
        const NSRect usable = scr ? scr.visibleFrame : NSMakeRect(0, 0, 1440, 900);
        const NSRect sampleFrame = [win frameRectForContentRect:NSMakeRect(0, 0, 100, 100)];
        const double titleBar = std::max(0.0, double(sampleFrame.size.height - 100.0));
        const double availW = std::max(320.0, double(usable.size.width));
        const double availH = std::max(240.0, double(usable.size.height) - titleBar);
        const double maxW = reqFit ? availW : std::min(availW, double(reqW));
        const double maxH = reqFit ? availH : std::min(availH, double(reqH));
        const double aspect = double(g_session->stage_w) / std::max(1.0, double(g_session->stage_h));
        double fitW = maxW;
        double fitH = fitW / aspect;
        if (fitH > maxH) {
            fitH = maxH;
            fitW = fitH * aspect;
        }
        const NSSize newContent = NSMakeSize(std::max(320.0, std::floor(fitW)),
                                             std::max(180.0, std::floor(fitH)));
        [win setContentSize:newContent];
        [win center];
        const NSRect cr = [win contentRectForFrameRect:win.frame];
        g_session->last_windowed_x = int(std::lround(cr.origin.x));
        g_session->last_windowed_y = int(std::lround(cr.origin.y));
        g_session->last_windowed_w = int(std::lround(cr.size.width));
        g_session->last_windowed_h = int(std::lround(cr.size.height));
        [self syncLayerScaleAndDrawable];
        g_session->drawn_rev = ~0ull;
    }

    [self syncLayerScaleAndDrawable];
    eglMakeCurrent(_eglDisplay, _eglSurface, _eglSurface, _eglContext);

    const NSRect bounds = self.bounds;
    const CGFloat scale = win ? win.backingScaleFactor : 2.0;
    const float fbW = static_cast<float>(std::round(bounds.size.width * scale));
    const float fbH = static_cast<float>(std::round(bounds.size.height * scale));
    float safeTopPt = 0.0f;
    if (inFullScreen && scr) {
        const CGFloat notchPt = QueryScreenNotchTopPoints(scr);
        if (notchPt > 0.0) {
            const NSRect inWin = [self convertRect:bounds toView:nil];
            const NSRect onScreen = [win convertRectToScreen:inWin];
            const CGFloat safeCeilingY = NSMaxY(scr.frame) - notchPt;
            const CGFloat overlap = NSMaxY(onScreen) - safeCeilingY;
            if (overlap > 0.5) safeTopPt = static_cast<float>(std::ceil(overlap));
        }
    }

    const int prevStageW = g_session->stage_w;
    const int prevStageH = g_session->stage_h;
    const bool drew = g_session->Tick(fbW, fbH,
                                      static_cast<float>(bounds.size.width),
                                      static_cast<float>(bounds.size.height),
                                      safeTopPt);
    if (win && (g_session->stage_w != prevStageW || g_session->stage_h != prevStageH)) {
        win.contentAspectRatio = NSMakeSize(g_session->stage_w, g_session->stage_h);
    }
    if (drew) {
        eglSwapBuffers(_eglDisplay, _eglSurface);
    }

    if (g_session->exit_requested) {
        [_displayLink invalidate];
        _displayLink = nil;
        if (g_session->exit_at_frame > 0 || g_session->exit_code != 0) {
            [NSApp stop:nil];
            [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
                context:nil subtype:0 data1:0 data2:0] atStart:NO];
        } else {
            [NSApp terminate:nil];
        }
    }
}

- (void)teardownGl {
    if (_displayLink) {
        [_displayLink invalidate];
        _displayLink = nil;
    }
    if (_eglDisplay != EGL_NO_DISPLAY) {
        eglMakeCurrent(_eglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, _eglContext);
        if (g_session && g_session->ctx) {
            g_session->ctx->Shutdown();
        }
        eglMakeCurrent(_eglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (_eglContext != EGL_NO_CONTEXT) {
            eglDestroyContext(_eglDisplay, _eglContext);
            _eglContext = EGL_NO_CONTEXT;
        }
        if (_eglSurface != EGL_NO_SURFACE) {
            eglDestroySurface(_eglDisplay, _eglSurface);
            _eglSurface = EGL_NO_SURFACE;
        }
        eglTerminate(_eglDisplay);
        _eglDisplay = EGL_NO_DISPLAY;
    }
}

- (void)sendPointer:(NSEvent *)event down:(BOOL)down move:(BOOL)move {
    if (!g_session) return;
    const NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    g_session->Pointer(static_cast<float>(p.x), static_cast<float>(p.y), move, down);
}

- (void)mouseDown:(NSEvent *)event { [self sendPointer:event down:YES move:NO]; }
- (void)mouseUp:(NSEvent *)event { [self sendPointer:event down:NO move:NO]; }
- (void)mouseDragged:(NSEvent *)event { [self sendPointer:event down:YES move:YES]; }
- (void)mouseMoved:(NSEvent *)event { [self sendPointer:event down:NO move:YES]; }

- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
    if (g_session) g_session->Key(2, true);
}
- (void)rightMouseUp:(NSEvent *)event {
    (void)event;
    if (g_session) g_session->Key(2, false);
}
- (void)otherMouseDown:(NSEvent *)event {
    (void)event;
    if (g_session) g_session->Key(4, true);
}
- (void)otherMouseUp:(NSEvent *)event {
    (void)event;
    if (g_session) g_session->Key(4, false);
}

- (void)scrollWheel:(NSEvent *)event {
    if (!g_session) return;
    if (event.phase == NSEventPhaseBegan || event.momentumPhase == NSEventPhaseBegan) {
        _scrollAccumY = 0.0;
    }
    const CGFloat dy = event.scrollingDeltaY;
    if (event.hasPreciseScrollingDeltas) {
        _scrollAccumY += dy;
        constexpr CGFloat kTrackpadStep = 28.0;
        int steps = 0;
        while (std::fabs(_scrollAccumY) >= kTrackpadStep && steps < 8) {
            const int key = (_scrollAccumY > 0.0) ? 136 : 137; // HUP = backlog/scroll up, HDW = advance/scroll down
            g_session->Key(key, true);
            g_session->Key(key, false);
            _scrollAccumY += (_scrollAccumY > 0.0) ? -kTrackpadStep : kTrackpadStep;
            ++steps;
        }
        if (steps >= 8) _scrollAccumY = 0.0;
    } else if (std::fabs(dy) >= 0.1) {
        const int key = (dy > 0.0) ? 136 : 137;
        g_session->Key(key, true);
        g_session->Key(key, false);
    }
}

@end

// ---------------------------------------------------------------------------
// AppController — Chinese Menus, Save Management, Manuals & Window Lifecycle
// ---------------------------------------------------------------------------

@interface PortAppController : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate> {
    BOOL _sleeping;
    BOOL _hidden;
    BOOL _miniaturized;
    BOOL _inactive;
    BOOL _suspended;
    BOOL _observersInstalled;
}
@property (nonatomic, strong) NSWindow *mainWindow;
@property (nonatomic, strong) PortMetalView *metalView;
@property (nonatomic, strong) NSMenuItem *fullscreenMenuItem;
@property (nonatomic, strong) NSMenuItem *limit60MenuItem;
@property (nonatomic, strong) NSWindow *manualWindow;
- (void)installLifecycleObservers;
- (void)removeLifecycleObservers;
- (void)refreshMenuStates;
@end

@implementation PortAppController

- (void)installLifecycleObservers {
    if (_observersInstalled) return;
    _observersInstalled = YES;
    NSNotificationCenter *ws = [[NSWorkspace sharedWorkspace] notificationCenter];
    [ws addObserver:self selector:@selector(onWorkspaceWillSleep:)
               name:NSWorkspaceWillSleepNotification object:nil];
    [ws addObserver:self selector:@selector(onWorkspaceDidWake:)
               name:NSWorkspaceDidWakeNotification object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self selector:@selector(onScreenParametersChanged:)
               name:NSApplicationDidChangeScreenParametersNotification object:nil];
}

- (void)removeLifecycleObservers {
    if (!_observersInstalled) return;
    _observersInstalled = NO;
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)syncSuspendState:(const char *)reason {
    const BOOL wantSuspended = (_sleeping || _hidden || _miniaturized || _inactive);
    if (wantSuspended == _suspended) return;
    _suspended = wantSuspended;
    g_host_suspended = _suspended;
    if (_suspended) {
        artc::Log(artc::kLogInfo, std::string("host: suspend (") + reason + ")");
        [self.metalView setDisplayLinkPaused:YES];
        if (g_session) {
            g_session->ReleaseAllKeysOnMainThread();
            if (g_session->ctx && g_session->ctx->Started()) {
                g_session->ctx->lua().PauseClock();
                g_session->ctx->lua().PauseAudio();
            }
        }
    } else {
        artc::Log(artc::kLogInfo, std::string("host: resume (") + reason + ")");
        if (g_session && g_session->ctx && g_session->ctx->Started() && !g_dialog_open) {
            g_session->ctx->lua().ResumeClock();
            g_session->ctx->lua().ResumeAudio();
        }
        [self.metalView syncLayerScaleAndDrawable];
        [self.metalView updateDisplayLinkRate];
        [self.metalView setDisplayLinkPaused:NO];
    }
}

- (void)applicationWillResignActive:(NSNotification *)notification {
    (void)notification;
    _inactive = YES;
    [self syncSuspendState:"resignActive"];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    _inactive = NO;
    [self syncSuspendState:"becomeActive"];
}

- (void)onWorkspaceWillSleep:(NSNotification *)notification {
    (void)notification;
    _sleeping = YES;
    [self syncSuspendState:"sleep"];
}

- (void)onWorkspaceDidWake:(NSNotification *)notification {
    (void)notification;
    _sleeping = NO;
    [self syncSuspendState:"wake"];
}

- (void)onScreenParametersChanged:(NSNotification *)notification {
    (void)notification;
    NSScreen *scr = self.mainWindow.screen ?: [NSScreen mainScreen];
    if (scr) (void)QueryScreenNotchTopPoints(scr);
    [self.metalView syncLayerScaleAndDrawable];
    [self.metalView updateDisplayLinkRate];
    if (g_session) g_session->drawn_rev = ~0ull;
    [self refreshMenuStates];
}

- (void)windowDidMiniaturize:(NSNotification *)notification {
    (void)notification;
    _miniaturized = YES;
    [self syncSuspendState:"miniaturize"];
}

- (void)windowDidDeminiaturize:(NSNotification *)notification {
    (void)notification;
    _miniaturized = NO;
    [self syncSuspendState:"deminiaturize"];
}

- (void)applicationWillHide:(NSNotification *)notification {
    (void)notification;
    _hidden = YES;
    [self syncSuspendState:"hide"];
}

- (void)applicationDidUnhide:(NSNotification *)notification {
    (void)notification;
    _hidden = NO;
    [self syncSuspendState:"unhide"];
}

- (void)refreshMenuStates {
    const BOOL isFs = self.mainWindow &&
                      ((self.mainWindow.styleMask & NSWindowStyleMaskFullScreen) != 0);
    if (self.fullscreenMenuItem) {
        self.fullscreenMenuItem.title = isFs ? @"退出全屏幕" : @"进入全屏幕";
    }
    if (self.limit60MenuItem && g_session) {
        NSScreen *scr = self.mainWindow.screen ?: [NSScreen mainScreen];
        const int maxFps = scr ? static_cast<int>(scr.maximumFramesPerSecond) : 60;
        self.limit60MenuItem.state = g_session->limit_60fps ? NSControlStateValueOn
                                                            : NSControlStateValueOff;
        if (maxFps > 65) {
            self.limit60MenuItem.title = @"限 60 帧（ProMotion 锁稳 60FPS）";
        } else {
            self.limit60MenuItem.title = @"垂直同步（60Hz 锁稳 60FPS）";
        }
    }
}

// Strip any duplicate fullscreen item AppKit attempts to inject into 窗口 menu.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    for (NSInteger i = menu.numberOfItems - 1; i >= 0; --i) {
        NSMenuItem *item = [menu itemAtIndex:i];
        if (item != self.fullscreenMenuItem && item.action == @selector(toggleFullScreen:)) {
            [menu removeItemAtIndex:i];
        }
    }
    [self refreshMenuStates];
}

- (void)windowWillEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) {
        if (self.mainWindow && ((self.mainWindow.styleMask & NSWindowStyleMaskFullScreen) == 0)) {
            bool hasPending = false;
            {
                std::lock_guard<std::mutex> lk(g_session->mutex);
                hasPending = (g_session->pending_win_w > 0 && g_session->pending_win_h > 0) ||
                             g_session->pending_fit_screen;
            }
            if (!hasPending) {
                const NSRect cr = [self.mainWindow contentRectForFrameRect:self.mainWindow.frame];
                g_session->last_windowed_x = int(std::lround(cr.origin.x));
                g_session->last_windowed_y = int(std::lround(cr.origin.y));
                g_session->last_windowed_w = int(std::lround(cr.size.width));
                g_session->last_windowed_h = int(std::lround(cr.size.height));
            }
        }
        g_session->want_fullscreen = true;
        g_session->ReleaseAllKeysOnMainThread();
    }
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) {
        g_session->want_fullscreen = true;
        g_session->drawn_rev = ~0ull;
        if (g_session->ctx && g_session->ctx->Started())
            g_session->ctx->lua().SetSystemValue("fullscreen", "1");
    }
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (void)windowWillExitFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) g_session->ReleaseAllKeysOnMainThread();
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) {
        g_session->want_fullscreen = false;
        g_session->drawn_rev = ~0ull;
        if (g_session->ctx && g_session->ctx->Started())
            g_session->ctx->lua().SetSystemValue("fullscreen", "0");
    }
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (void)windowDidChangeScreen:(NSNotification *)notification {
    (void)notification;
    if (self.mainWindow.screen) (void)QueryScreenNotchTopPoints(self.mainWindow.screen);
    [self.metalView syncLayerScaleAndDrawable];
    [self.metalView updateDisplayLinkRate];
    if (g_session) g_session->drawn_rev = ~0ull;
    [self refreshMenuStates];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    if (g_session) g_session->ReleaseAllKeysOnMainThread();
}

- (IBAction)onToggleFullScreen:(id)sender {
    (void)sender;
    if (self.mainWindow) [self.mainWindow toggleFullScreen:nil];
}

- (IBAction)onMinimizeWindow:(id)sender {
    (void)sender;
    if (self.mainWindow) [self.mainWindow performMiniaturize:nil];
}

- (IBAction)onToggleLimit60:(id)sender {
    (void)sender;
    if (!g_session) return;
    g_session->limit_60fps = !g_session->limit_60fps;
    if (!g_session->isolated_prefs) {
        [[NSUserDefaults standardUserDefaults] setBool:g_session->limit_60fps forKey:kPrefLimit60];
    }
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (IBAction)onWindowFitScreen:(id)sender {
    (void)sender;
    if (!g_session) return;
    g_session->want_fullscreen = false;
    if (self.mainWindow && (self.mainWindow.styleMask & NSWindowStyleMaskFullScreen) != 0) {
        [self.mainWindow toggleFullScreen:nil];
    }
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_win_w = 0;
    g_session->pending_win_h = 0;
    g_session->pending_fit_screen = true;
}

- (void)requestWindowPresetWidth:(int)w height:(int)h {
    if (!g_session) return;
    g_session->want_fullscreen = false;
    if (self.mainWindow && (self.mainWindow.styleMask & NSWindowStyleMaskFullScreen) != 0) {
        [self.mainWindow toggleFullScreen:nil];
    }
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_fit_screen = false;
    g_session->pending_win_w = w;
    g_session->pending_win_h = h;
}

- (IBAction)onPresetHalf:(id)sender     { (void)sender; if (g_session) [self requestWindowPresetWidth:g_session->stage_w / 2 height:g_session->stage_h / 2]; }
- (IBAction)onPreset1280x720:(id)sender  { (void)sender; [self requestWindowPresetWidth:1280 height:720]; }
- (IBAction)onPresetNative:(id)sender   { (void)sender; if (g_session) [self requestWindowPresetWidth:g_session->stage_w height:g_session->stage_h]; }
- (IBAction)onPreset1920x1080:(id)sender { (void)sender; [self requestWindowPresetWidth:1920 height:1080]; }


- (IBAction)onTakeScreenshot:(id)sender {
    (void)sender;
    if (!g_session) return;
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_user_screenshot = true;
}

- (IBAction)onOpenSaveFolder:(id)sender {
    (void)sender;
    if (!g_session) return;
    NSString *path = [NSString stringWithUTF8String:g_session->app_home.c_str()];
    if (path) [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]];
}

- (IBAction)onChooseGameFolder:(id)sender {
    (void)sender;
    if (!g_session) return;
    ScopedDialogGuard guard;
    g_session->RequestReleaseAllKeys();
    NSString *picked = PromptForGameDirectory(@"选择新的" PORT_TITLE_QUOTED "游戏目录后将自动重载游戏：");
    if (!picked) return;
    const std::string dir = [picked fileSystemRepresentation];
    if (!IsValidGameDirectory(dir)) {
        NSAlert *err = [[NSAlert alloc] init];
        err.alertStyle = NSAlertStyleWarning;
        err.messageText = @"无效的游戏目录";
        err.informativeText = @"所选目录中未找到可读的 .pfs 游戏封包文件，请确认路径与读取权限。";
        [err addButtonWithTitle:@"好"];
        [err runModal];
        return;
    }
    if (!g_session->isolated_prefs) {
        [[NSUserDefaults standardUserDefaults] setObject:picked forKey:kPrefGameDir];
    }
    g_session->game_dir = dir;
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_session_reload = true;
}

- (IBAction)onImportPcSaves:(id)sender {
    (void)sender;
    if (!g_session) return;
    ScopedDialogGuard guard;
    g_session->RequestReleaseAllKeys();
    fs::path defaultChs = fs::path(g_session->game_dir) / PORT_PC_SAVE_REL;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"导入 " PORT_PC_SAVE_LABEL "存档";
    panel.message = @"请选择 " PORT_PC_SAVE_LABEL " savedata 存档文件夹（导入前将自动把当前存档备份至 Backups/）";
    panel.prompt = @"导入存档";
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    std::error_code ec;
    if (fs::is_directory(defaultChs, ec)) {
        panel.directoryURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:defaultChs.c_str()]];
    }
    if ([panel runModal] != NSModalResponseOK || !panel.URL.path) return;

    const fs::path srcDir([panel.URL.path fileSystemRepresentation]);
    if (fs::exists(srcDir, ec) && fs::exists(g_session->save_dir, ec) &&
        fs::equivalent(srcDir, g_session->save_dir, ec) && !ec) {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"无需重复导入";
        a.informativeText = @"所选目录正是当前应用正在使用的存档目录。";
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    if (::access(srcDir.c_str(), R_OK | X_OK) != 0) {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"无法读取存档目录";
        a.informativeText = [NSString stringWithFormat:
            @"所选存档目录权限受限，请在终端执行：\nsudo chmod -R a+rX \"%@\"",
            panel.URL.path];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    std::vector<fs::path> readable;
    std::vector<std::string> unreadable;
    for (const auto &entry : fs::directory_iterator(srcDir, ec)) {
        std::error_code entry_ec;
        if (!entry.is_regular_file(entry_ec) || entry_ec) continue;
        std::string ext = entry.path().extension().string();
        for (char &c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (ext != ".dat" && ext != ".png") continue;
        if (::access(entry.path().c_str(), R_OK) != 0) {
            unreadable.push_back(entry.path().string());
            continue;
        }
        readable.push_back(entry.path());
    }

    if (readable.empty()) {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"未找到可导入的存档文件";
        if (!unreadable.empty()) {
            a.informativeText = [NSString stringWithFormat:
                @"检测到 %zu 个无读取权限的存档文件。请在终端执行：\nsudo chmod a+r \"%@\"/*",
                unreadable.size(), panel.URL.path];
        } else {
            a.informativeText = @"所选目录中没有 .dat 或 .png 存档文件。";
        }
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }

    g_session->FlushLiveSystemBank();
    std::string zipOut;
    if (!BackupSaveDirectoryZip(g_session->save_dir, g_session->backup_dir, zipOut)) {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleCritical;
        a.messageText = @"自动备份失败，已中止导入";
        a.informativeText = @"无法在 Backups/ 创建现有存档备份压缩包，未修改任何现有存档。";
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }

    size_t copied = 0;
    bool imported_system = false;
    bool imported_saveg = false;
    for (const auto &src : readable) {
        std::ifstream in(src, std::ios::binary | std::ios::ate);
        if (!in) continue;
        const auto sz = in.tellg();
        if (sz < 0 || sz > 64 * 1024 * 1024) continue;
        std::vector<uint8_t> buf(static_cast<size_t>(sz));
        in.seekg(0);
        if (sz > 0 && !in.read(reinterpret_cast<char *>(buf.data()), sz)) continue;
        if (AtomicWriteBytes(g_session->save_dir / src.filename(), buf.data(), buf.size())) {
            ++copied;
            std::string lower = src.filename().string();
            for (char &c : lower) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
            if (lower == "system.dat") imported_system = true;
            else if (lower == "saveg.dat") imported_saveg = true;
        }
    }
    // When importing a PC folder that supplies BOWG `saveg.dat` without its own
    // `system.dat`, remove the stale macOS compatibility `system.dat` (already
    // backed up into Backups/ above) so LoadSystemData ingests the imported BOWG.
    if (imported_saveg && !imported_system) {
        std::error_code rm_ec;
        fs::remove(g_session->save_dir / "system.dat", rm_ec);
    } else if (imported_system && !imported_saveg) {
        std::error_code rm_ec;
        fs::remove(g_session->save_dir / "saveg.dat", rm_ec);
    }

    {
        std::lock_guard<std::mutex> lk(g_session->mutex);
        g_session->pending_session_reload = true;
    }

    NSAlert *done = [[NSAlert alloc] init];
    done.messageText = @"PC 存档导入完成";
    NSMutableString *msg = [NSMutableString stringWithFormat:@"已导入 %zu 个存档与缩略图文件，并正在重载存档数据。", copied];
    if (!zipOut.empty()) {
        [msg appendFormat:@"\n原存档已自动备份至：\n%s", zipOut.c_str()];
    }
    if (!unreadable.empty()) {
        [msg appendFormat:@"\n另有 %zu 个权限受限文件已安全跳过（可用 sudo chmod a+r 修复）。", unreadable.size()];
    }
    done.informativeText = msg;
    [done addButtonWithTitle:@"好"];
    [done runModal];
}

- (IBAction)onUnlockFullCg:(id)sender {
    (void)sender;
    if (!g_session || !g_session->ctx || !g_session->ctx->Started()) return;
    ScopedDialogGuard guard;
    g_session->RequestReleaseAllKeys();

    NSAlert *confirm = [[NSAlert alloc] init];
    confirm.messageText = @"解锁全 CG 与全回想";
    confirm.informativeText =
        @"操作前将自动把当前 SaveData 备份为时间戳 ZIP 至 Backups/。\n\n"
        @"本功能采用严格白名单：仅向全局图鉴库写入 CG/回想解锁标记（g.script），"
        @"不会覆盖您的任何进度存档槽（save0001.dat 等），也不会改动您的中文语言与音量设置。";
    [confirm addButtonWithTitle:@"确认解锁"];
    [confirm addButtonWithTitle:@"取消"];
    if ([confirm runModal] != NSAlertFirstButtonReturn) return;

    // Locate bundled full_cg_unlock.zip (whitelist extract only `saveg.dat`) or
    // fallback to `<GameDir>/PORT_CG_UNLOCK_REL` (config-provided sidecar).
    std::vector<uint8_t> bowgBytes = LoadUnlockGalleryBowgBytes(g_session->game_dir);
    if (bowgBytes.empty()) {
        NSAlert *err = [[NSAlert alloc] init];
        err.alertStyle = NSAlertStyleWarning;
        err.messageText = @"未找到全 CG 解锁数据包";
        err.informativeText = @"应用内置包与游戏原目录均未找到可读的 saveg.dat 解锁数据。";
        [err addButtonWithTitle:@"好"];
        [err runModal];
        return;
    }

    g_session->FlushLiveSystemBank();
    std::string zipOut;
    if (!BackupSaveDirectoryZip(g_session->save_dir, g_session->backup_dir, zipOut)) {
        NSAlert *err = [[NSAlert alloc] init];
        err.alertStyle = NSAlertStyleCritical;
        err.messageText = @"自动备份失败，已中止解锁";
        err.informativeText = @"无法创建 Backups/ 时间戳备份，未改动任何存档。";
        [err addButtonWithTitle:@"好"];
        [err runModal];
        return;
    }

    // Queue unlock + atomic reload for execution at the next frame boundary
    // before any script step or syssave() can race against the live VM.
    {
        std::lock_guard<std::mutex> lk(g_session->mutex);
        g_session->pending_unlock_bowg = std::move(bowgBytes);
        g_session->pending_unlock_backup = std::move(zipOut);
        g_session->pending_unlock_gallery = true;
    }
}

- (void)showManualFile:(const fs::path &)filePath title:(NSString *)winTitle cp932:(BOOL)isCp932 {
    if (::access(filePath.c_str(), R_OK) != 0) {
        ScopedDialogGuard guard;
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"说明文件不存在或不可读";
        a.informativeText = [NSString stringWithUTF8String:filePath.c_str()] ?: @"";
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    std::ifstream in(filePath, std::ios::binary | std::ios::ate);
    const auto sz = in.tellg();
    std::string raw(sz > 0 ? static_cast<size_t>(sz) : 0, '\0');
    if (sz > 0) {
        in.seekg(0);
        in.read(raw.data(), sz);
    }
    std::string utf8 = raw;
    if (isCp932) {
        artc::ShiftJisToUtf8(raw, utf8);
    }
    NSString *text = [[NSString alloc] initWithBytes:utf8.data()
                                              length:utf8.size()
                                            encoding:NSUTF8StringEncoding];
    if (!text) text = @"（无法解码说明文本）";

    if (!self.manualWindow) {
        self.manualWindow = [[NSWindow alloc]
            initWithContentRect:NSMakeRect(0, 0, 720, 540)
                      styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                 NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable)
                        backing:NSBackingStoreBuffered
                          defer:NO];
        self.manualWindow.releasedWhenClosed = NO;
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 720, 540)];
        scroll.hasVerticalScroller = YES;
        scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        NSTextView *tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 700, 540)];
        tv.editable = NO;
        tv.selectable = YES;
        tv.horizontallyResizable = NO;
        tv.verticallyResizable = YES;
        tv.minSize = NSMakeSize(0, 540);
        tv.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
        tv.textContainer.containerSize = NSMakeSize(700, CGFLOAT_MAX);
        tv.textContainer.widthTracksTextView = YES;
        tv.font = [NSFont monospacedSystemFontOfSize:13.0 weight:NSFontWeightRegular];
        tv.textContainerInset = NSMakeSize(14, 14);
        tv.autoresizingMask = NSViewWidthSizable;
        scroll.documentView = tv;
        self.manualWindow.contentView = scroll;
        [self.manualWindow center];
    }
    self.manualWindow.title = winTitle;
    NSScrollView *scroll = (NSScrollView *)self.manualWindow.contentView;
    NSTextView *tv = (NSTextView *)scroll.documentView;
    tv.string = text;
    [self.manualWindow makeKeyAndOrderFront:nil];
}

- (fs::path)resolveGameFile:(const char *)rel {
    // Match NFC or NFD filenames on APFS (Japanese manual names are often NFD).
    NSString *target = [[NSString stringWithUTF8String:rel] precomposedStringWithCanonicalMapping];
    std::error_code ec;
    for (const auto &e : fs::directory_iterator(g_session->game_dir, ec)) {
        std::error_code entry_ec;
        if (!e.is_regular_file(entry_ec) || entry_ec) continue;
        NSString *fn = [NSString stringWithUTF8String:e.path().filename().c_str()];
        if (fn && [[fn precomposedStringWithCanonicalMapping] isEqualToString:target]) return e.path();
    }
    return fs::path(g_session->game_dir) / rel;
}

- (IBAction)onOpenManual1:(id)sender {
    (void)sender;
    if (!g_session) return;
    [self showManualFile:[self resolveGameFile:PORT_MANUAL1_REL]
                   title:@PORT_TITLE_QUOTED PORT_MANUAL1_TITLE
                   cp932:PORT_MANUAL1_CP932];
}

- (IBAction)onOpenManual2:(id)sender {
    (void)sender;
    if (!g_session) return;
    [self showManualFile:[self resolveGameFile:PORT_MANUAL2_REL]
                   title:@PORT_TITLE_QUOTED PORT_MANUAL2_TITLE
                   cp932:PORT_MANUAL2_CP932];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if (g_session && g_session->exit_code == 0) {
        g_session->FlushSystemDataOnExit();
    }
    if (g_session && g_session->exit_at_frame > 0) {
        [sender stop:nil];
        [sender postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
            location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
            context:nil subtype:0 data1:0 data2:0] atStart:NO];
        return NSTerminateCancel;
    }
    [self removeLifecycleObservers];
    [self.metalView teardownGl];
    return NSTerminateNow;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

@end

// ---------------------------------------------------------------------------
// Menu Bar Construction (100% Simplified Chinese, top-level & submenu titles set)
// ---------------------------------------------------------------------------

static NSMenuItem *AddMenuItem(NSMenu *menu, NSString *title, id target, SEL action,
                               NSString *key, NSEventModifierFlags mods) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                  action:action
                                           keyEquivalent:key ?: @""];
    item.target = target;
    if (mods != 0 || (key && key.length > 0)) {
        [item setKeyEquivalentModifierMask:mods];
    }
    [menu addItem:item];
    return item;
}

static void InstallSimplifiedChineseMenuBar(PortAppController *ctrl, NSString *appName) {
    NSMenu *bar = [[NSMenu alloc] initWithTitle:@"主菜单"];
    [NSApp setMainMenu:bar];

    // 1. 应用主菜单
    NSMenuItem *appTop = [[NSMenuItem alloc] initWithTitle:appName action:nil keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:appName];
    appTop.submenu = appMenu;
    [bar addItem:appTop];

    AddMenuItem(appMenu, [@"关于 " stringByAppendingString:appName], nil,
                @selector(orderFrontStandardAboutPanel:), @"", 0);
    [appMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(appMenu, @"打开存档与日志目录", ctrl, @selector(onOpenSaveFolder:),
                @"o", NSEventModifierFlagCommand | NSEventModifierFlagShift);
    AddMenuItem(appMenu, @"导入 " PORT_PC_SAVE_LABEL "存档…", ctrl, @selector(onImportPcSaves:), @"", 0);
    if (PORT_HAS_CG_UNLOCK)
        AddMenuItem(appMenu, @"解锁全 CG 与回想…", ctrl, @selector(onUnlockFullCg:), @"", 0);
    AddMenuItem(appMenu, @"重新选择游戏目录…", ctrl, @selector(onChooseGameFolder:), @"", 0);
    [appMenu addItem:[NSMenuItem separatorItem]];
    if (std::string(PORT_MANUAL1_REL).size())
        AddMenuItem(appMenu, @PORT_MANUAL1_MENU, ctrl, @selector(onOpenManual1:), @"", 0);
    if (std::string(PORT_MANUAL2_REL).size())
        AddMenuItem(appMenu, @PORT_MANUAL2_MENU, ctrl, @selector(onOpenManual2:), @"", 0);
    [appMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(appMenu, [@"隐藏 " stringByAppendingString:appName], nil,
                @selector(hide:), @"h", NSEventModifierFlagCommand);
    AddMenuItem(appMenu, @"隐藏其他", nil, @selector(hideOtherApplications:),
                @"h", NSEventModifierFlagCommand | NSEventModifierFlagOption);
    AddMenuItem(appMenu, @"全部显示", nil, @selector(unhideAllApplications:), @"", 0);
    [appMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(appMenu, [@"退出 " stringByAppendingString:appName], nil,
                @selector(terminate:), @"q", NSEventModifierFlagCommand);

    // 2. 编辑菜单（确保姓名输入等弹窗内 ⌘V 粘贴可用）
    NSMenuItem *editTop = [[NSMenuItem alloc] initWithTitle:@"编辑" action:nil keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    editTop.submenu = editMenu;
    [bar addItem:editTop];

    AddMenuItem(editMenu, @"撤销", nil, @selector(undo:), @"z", NSEventModifierFlagCommand);
    AddMenuItem(editMenu, @"重做", nil, @selector(redo:), @"Z",
                NSEventModifierFlagCommand | NSEventModifierFlagShift);
    [editMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(editMenu, @"剪切", nil, @selector(cut:), @"x", NSEventModifierFlagCommand);
    AddMenuItem(editMenu, @"拷贝", nil, @selector(copy:), @"c", NSEventModifierFlagCommand);
    AddMenuItem(editMenu, @"粘贴", nil, @selector(paste:), @"v", NSEventModifierFlagCommand);
    AddMenuItem(editMenu, @"全选", nil, @selector(selectAll:), @"a", NSEventModifierFlagCommand);

    // 3. 显示菜单（唯一全屏切换入口 + 限 60 帧开关 + 窗口档位 + 舞台档位 + 截图）
    NSMenuItem *viewTop = [[NSMenuItem alloc] initWithTitle:@"显示" action:nil keyEquivalent:@""];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"显示"];
    viewMenu.delegate = ctrl;
    viewTop.submenu = viewMenu;
    [bar addItem:viewTop];

    ctrl.fullscreenMenuItem = AddMenuItem(
        viewMenu, @"进入全屏幕", ctrl, @selector(onToggleFullScreen:),
        @"f", NSEventModifierFlagCommand | NSEventModifierFlagControl);
    ctrl.limit60MenuItem = AddMenuItem(
        viewMenu, @"限 60 帧（ProMotion 锁稳 60FPS）", ctrl, @selector(onToggleLimit60:), @"", 0);
    [viewMenu addItem:[NSMenuItem separatorItem]];

    AddMenuItem(viewMenu, @"自适应屏幕居中", ctrl, @selector(onWindowFitScreen:),
                @"0", NSEventModifierFlagCommand);
    AddMenuItem(viewMenu, [NSString stringWithFormat:@"%d × %d（Retina 点对点）", PORT_STAGE_W / 2, PORT_STAGE_H / 2],
                ctrl, @selector(onPresetHalf:), @"1", NSEventModifierFlagCommand);
    AddMenuItem(viewMenu, @"1280 × 720（标准高清窗口）", ctrl, @selector(onPreset1280x720:),
                @"2", NSEventModifierFlagCommand);
    AddMenuItem(viewMenu, [NSString stringWithFormat:@"%d × %d（原生分辨率窗口）", PORT_STAGE_W, PORT_STAGE_H],
                ctrl, @selector(onPresetNative:), @"3", NSEventModifierFlagCommand);
    AddMenuItem(viewMenu, @"1920 × 1080（大尺寸窗口）", ctrl, @selector(onPreset1920x1080:),
                @"4", NSEventModifierFlagCommand);
    [viewMenu addItem:[NSMenuItem separatorItem]];

    AddMenuItem(viewMenu, @"保存无损截图", ctrl, @selector(onTakeScreenshot:),
                @"s", NSEventModifierFlagCommand);

    // 4. 窗口菜单（最小化改为 ⌥⌘M，禁止重复注入 toggleFullScreen:）
    NSMenuItem *winTop = [[NSMenuItem alloc] initWithTitle:@"窗口" action:nil keyEquivalent:@""];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"窗口"];
    winMenu.delegate = ctrl;
    winTop.submenu = winMenu;
    [bar addItem:winTop];
    [NSApp setWindowsMenu:winMenu];

    AddMenuItem(winMenu, @"最小化", ctrl, @selector(onMinimizeWindow:),
                @"m", NSEventModifierFlagCommand | NSEventModifierFlagOption);
    AddMenuItem(winMenu, @"缩放", nil, @selector(performZoom:), @"", 0);
    AddMenuItem(winMenu, @"前置全部窗口", nil, @selector(arrangeInFront:), @"", 0);
    [winMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(winMenu, @"关闭窗口", nil, @selector(performClose:),
                @"w", NSEventModifierFlagCommand);
}

// ---------------------------------------------------------------------------
// Main Entry Point
// ---------------------------------------------------------------------------

int main(int argc, char **argv) {
    @autoreleasepool {
        setenv("ANGLE_DEFAULT_PLATFORM", "metal", 1);
        id<NSObject> latencyActivity = [[NSProcessInfo processInfo]
            beginActivityWithOptions:(NSActivityUserInitiatedAllowingIdleSystemSleep |
                                      NSActivityLatencyCritical)
                              reason:@"Steady 60 FPS frame pacing"];
        (void)latencyActivity;

        auto session = std::make_unique<HostSession>();
        const char *qa_env = std::getenv("ARTC_HEADLESS_QA");
        session->qa_offscreen = (qa_env && qa_env[0] != '\0' && std::strcmp(qa_env, "0") != 0);

        std::string explicit_game_dir;
        std::string explicit_save_dir;
        std::string state_json_path;
        std::string os_id = "windows";
        for (int i = 1; i < argc; ++i) {
            const std::string arg = argv[i] ? argv[i] : "";
            if (arg == "--help") {
                std::fprintf(stderr,
                             "用法: " PORT_EXEC_NAME " [游戏目录] [--os windows|android] [--save-dir 路径]\n"
                             "               [--headless-qa] [--auto-seed] [--frames N] [--tap x,y@frame] [--rtap x,y@frame]\n"
                             "               [--key frame:vk] [--unlock frame] [--dialog-text 文本]\n"
                             "               [--snapshot out.png@frame | frame:out.png] [--state-json out.json]\n");
                return 0;
            } else if (arg == "--headless-qa") {
                session->qa_offscreen = true;
            } else if (arg == "--render-scale" && i + 1 < argc) {
                session->qa_render_scale = std::strtof(argv[++i], nullptr);
            } else if (arg == "--auto-seed") {
                session->auto_seed_requested = true;
            } else if (arg == "--state-json" && i + 1 < argc) {
                state_json_path = argv[++i];
            } else if (arg == "--os" && i + 1 < argc) {
                os_id = argv[++i];
            } else if (arg == "--save-dir" && i + 1 < argc) {
                explicit_save_dir = argv[++i];
            } else if ((arg == "--frames" || arg == "--exit-at-frame") && i + 1 < argc) {
                session->exit_at_frame = std::atoll(argv[++i]);
            } else if ((arg == "--tap" || arg == "--rtap" || arg == "--move") && i + 1 < argc) {
                const std::string val = argv[++i];
                const int btn = (arg == "--move") ? 0 : (arg == "--rtap" ? 2 : 1);
                const auto c = val.find(','), at = val.rfind('@');
                if (c != std::string::npos && at != std::string::npos && c < at) {
                    const float x = std::strtof(val.substr(0, c).c_str(), nullptr);
                    const float y = std::strtof(val.substr(c + 1, at - c - 1).c_str(), nullptr);
                    const long long fr = std::atoll(val.substr(at + 1).c_str());
                    if (fr >= 0) session->scripted_taps.push_back({x, y, std::max(1LL, fr), btn});
                } else {
                    long long fr = -1;
                    float x = 0, y = 0;
                    if (std::sscanf(val.c_str(), "%lld:%f:%f", &fr, &x, &y) == 3 && fr >= 0) {
                        session->scripted_taps.push_back({x, y, std::max(1LL, fr), btn});
                    }
                }
            } else if (arg == "--key" && i + 1 < argc) {
                const std::string val = argv[++i];
                long long fr = -1;
                int kc = 0;
                if (std::sscanf(val.c_str(), "%lld:%d", &fr, &kc) == 2 && fr >= 0 && kc > 0) {
                    session->scripted_keys.push_back({kc, std::max(1LL, fr)});
                } else if (std::sscanf(val.c_str(), "%d@%lld", &kc, &fr) == 2 && fr >= 0 && kc > 0) {
                    session->scripted_keys.push_back({kc, std::max(1LL, fr)});
                }
            } else if ((arg == "--unlock-gallery" || arg == "--unlock") && i + 1 < argc) {
                const long long fr = std::atoll(argv[++i]);
                if (fr >= 0) session->scripted_unlocks.push_back(std::max(1LL, fr));
            } else if (arg == "--dialog-text" && i + 1 < argc) {
                session->qa_dialog_text = argv[++i];
            } else if (arg == "--snapshot" && i + 1 < argc) {
                const std::string val = argv[++i];
                const auto at = val.rfind('@');
                const auto colon = val.find(':');
                if (at != std::string::npos && at > 0) {
                    const std::string p = val.substr(0, at);
                    const long long fr = std::atoll(val.substr(at + 1).c_str());
                    if (fr > 0) session->snapshot_list.push_back({p, fr});
                } else if (colon != std::string::npos && colon > 0) {
                    const long long fr = std::atoll(val.substr(0, colon).c_str());
                    const std::string p = val.substr(colon + 1);
                    if (fr >= 0 && !p.empty()) {
                        session->snapshot_list.push_back({p, std::max(1LL, fr)});
                    }
                }
            } else if (!arg.empty() && arg[0] != '-' && explicit_game_dir.empty()) {
                explicit_game_dir = arg;
            }
        }

        // Isolated Application Support layout (`PORT_HOME_ENV` overrides for QA isolation).
        NSString *appSup = [NSSearchPathForDirectoriesInDomains(
            NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
        if (appSup.length == 0)
            appSup = [@"~/Library/Application Support" stringByExpandingTildeInPath];
        NSString *realHomeNs = [appSup stringByAppendingPathComponent:@PORT_SUPPORT_DIR];
        const fs::path real_player_home([realHomeNs fileSystemRepresentation]);

        const char *env_home = std::getenv(PORT_HOME_ENV);
        if (session->qa_offscreen) {
            if (!env_home || env_home[0] == '\0') {
                std::fprintf(stderr,
                             "REFUSED: --headless-qa requires isolated " PORT_HOME_ENV ".\n");
                return 2;
            }
            std::error_code ec1, ec2;
            const fs::path c = fs::weakly_canonical(fs::path(env_home), ec1);
            const fs::path r = fs::weakly_canonical(real_player_home, ec2);
            const std::string cs = (ec1 ? fs::path(env_home).lexically_normal() : c).string();
            const std::string rs = (ec2 ? real_player_home.lexically_normal() : r).string();
            if (cs == rs || (cs.size() > rs.size() && cs.compare(0, rs.size(), rs) == 0 && cs[rs.size()] == '/')) {
                std::fprintf(stderr,
                             "REFUSED: " PORT_HOME_ENV " points to real player Application Support.\n");
                return 2;
            }
            setenv("ARTC_MUTE", "1", 1);
        }

        session->isolated_prefs = session->qa_offscreen || (env_home && env_home[0] != '\0');
        if (!session->isolated_prefs) {
            // Prevent AppKit from auto-injecting a duplicate fullscreen item into 窗口.
            [[NSUserDefaults standardUserDefaults] setBool:NO
                                                    forKey:@"NSFullScreenMenuItemEverywhere"];
            [[NSUserDefaults standardUserDefaults] registerDefaults:@{kPrefLimit60 : @YES}];
            session->limit_60fps = [[NSUserDefaults standardUserDefaults] boolForKey:kPrefLimit60];
        } else {
            session->limit_60fps = true;
        }

        if (env_home && env_home[0]) {
            session->app_home = fs::path(env_home);
        } else {
            session->app_home = real_player_home;
        }
        session->save_dir = explicit_save_dir.empty()
                                ? (session->app_home / PORT_SAVE_SUBDIR)
                                : fs::path(explicit_save_dir);
        session->backup_dir = session->app_home / "Backups";
        session->log_dir = session->app_home / "Logs";

        std::error_code ec;
        fs::create_directories(session->save_dir, ec);
        fs::create_directories(session->backup_dir, ec);
        fs::create_directories(session->log_dir, ec);

        const fs::path log_path = session->log_dir / "engine.log";
        g_log_file = std::fopen(log_path.c_str(), "a");
        artc::SetLogSink(WriteLogLine);

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:session->qa_offscreen
                                       ? NSApplicationActivationPolicyProhibited
                                       : NSApplicationActivationPolicyRegular];

        NSString *appName = AppDisplayName();
        PortAppController *ctrl = nil;
        if (!session->qa_offscreen) {
            ctrl = [[PortAppController alloc] init];
            [NSApp setDelegate:ctrl];
            InstallSimplifiedChineseMenuBar(ctrl, appName);
        }

        if (!session->qa_offscreen) {
            NSString *iconPath = [[NSBundle mainBundle] pathForResource:@"AppIcon" ofType:@"icns"];
            if (iconPath) {
                NSImage *icon = [[NSImage alloc] initWithContentsOfFile:iconPath];
                if (icon) [NSApp setApplicationIconImage:icon];
            }
        }

        // Resolve game directory: CLI -> PORT_GAME_DIR_ENV -> UserDefaults -> default -> OpenPanel.
        std::string resolved_dir = explicit_game_dir;
        if (!IsValidGameDirectory(resolved_dir)) {
            if (const char *env_gd = std::getenv(PORT_GAME_DIR_ENV); env_gd && env_gd[0]) {
                if (IsValidGameDirectory(env_gd)) resolved_dir = env_gd;
            }
        }
        if (!IsValidGameDirectory(resolved_dir) && !session->isolated_prefs) {
            NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:kPrefGameDir];
            if (saved.length > 0 && IsValidGameDirectory([saved fileSystemRepresentation])) {
                resolved_dir = [saved fileSystemRepresentation];
            }
        }
        const std::string fallback_dir = DefaultGameDirectory();
        if (!IsValidGameDirectory(resolved_dir) && IsValidGameDirectory(fallback_dir)) {
            resolved_dir = fallback_dir;
        }
        if (session->qa_offscreen && !IsValidGameDirectory(resolved_dir)) {
            std::fprintf(stderr, "QA ERROR: valid game directory not found.\n");
            artc::SetLogSink(nullptr);
            if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
            return 1;
        }
        while (!IsValidGameDirectory(resolved_dir)) {
            NSString *picked = PromptForGameDirectory(nil);
            if (!picked) {
                artc::SetLogSink(nullptr);
                if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
                return 1;
            }
            resolved_dir = [picked fileSystemRepresentation];
        }
        {
            std::error_code canon_ec;
            const fs::path canon = fs::weakly_canonical(fs::path(resolved_dir), canon_ec);
            if (!canon_ec && !canon.empty()) resolved_dir = canon.string();
        }
        if (!session->isolated_prefs) {
            [[NSUserDefaults standardUserDefaults]
                setObject:[NSString stringWithUTF8String:resolved_dir.c_str()]
                   forKey:kPrefGameDir];
        }
        session->game_dir = resolved_dir;
        if (session->qa_offscreen) {
            std::error_code ec_ah, ec_gd;
            const fs::path cah = fs::weakly_canonical(session->app_home, ec_ah);
            const fs::path cgd = fs::weakly_canonical(fs::path(session->game_dir), ec_gd);
            const std::string ahs = (ec_ah ? session->app_home.lexically_normal() : cah).string();
            const std::string gds = (ec_gd ? fs::path(session->game_dir).lexically_normal() : cgd).string();
            if (!gds.empty() &&
                (ahs == gds || (ahs.size() > gds.size() && ahs.compare(0, gds.size(), gds) == 0 && ahs[gds.size()] == '/'))) {
                std::fprintf(stderr, "REFUSED: " PORT_HOME_ENV " points inside game_dir.\n");
                artc::SetLogSink(nullptr);
                if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
                return 2;
            }
        }

        const bool should_auto_seed = session->qa_offscreen
            ? session->auto_seed_requested
            : (PORT_AUTO_SEED_SAVES_ON_FIRST_BOOT != 0 || session->auto_seed_requested);
        if (should_auto_seed && std::strlen(PORT_PC_SAVE_REL) > 0) {
            std::error_code seed_ec1, seed_ec2;
            const bool has_saveg = fs::is_regular_file(session->save_dir / "saveg.dat", seed_ec1);
            const bool has_sys = fs::is_regular_file(session->save_dir / "system.dat", seed_ec2);
            if (!has_saveg && !has_sys) {
                const fs::path pc_save_src = fs::path(session->game_dir) / PORT_PC_SAVE_REL;
                std::error_code dir_ec;
                size_t seeded_files = 0;
                if (fs::is_directory(pc_save_src, dir_ec) &&
                    !(fs::exists(session->save_dir, dir_ec) &&
                      fs::equivalent(pc_save_src, session->save_dir, dir_ec) && !dir_ec)) {
                    for (const auto &entry : fs::directory_iterator(pc_save_src, dir_ec)) {
                        std::error_code ent_ec;
                        if (!entry.is_regular_file(ent_ec) || ent_ec) continue;
                        std::string ext = entry.path().extension().string();
                        for (char &c : ext) {
                            c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
                        }
                        if (ext != ".dat" && ext != ".png") continue;
                        if (::access(entry.path().c_str(), R_OK) != 0) continue;
                        const fs::path dst_file = session->save_dir / entry.path().filename();
                        if (fs::exists(dst_file, ent_ec)) continue;
                        std::ifstream in(entry.path(), std::ios::binary | std::ios::ate);
                        if (!in) continue;
                        const auto sz = in.tellg();
                        if (sz < 0 || sz > 64 * 1024 * 1024) continue;
                        std::vector<uint8_t> buf(static_cast<size_t>(sz));
                        in.seekg(0);
                        if (sz > 0 && !in.read(reinterpret_cast<char *>(buf.data()), sz)) continue;
                        if (AtomicWriteBytes(dst_file, buf.data(), buf.size())) {
                            ++seeded_files;
                        }
                    }
                }
                if (seeded_files > 0) {
                    artc::Log(artc::kLogInfo,
                              "seed: copied " + std::to_string(seeded_files) +
                                  " initial PC save file(s) from " + pc_save_src.string() +
                                  " -> " + session->save_dir.string());
                }
                if (PORT_HAS_CG_UNLOCK) {
                    session->pending_firstboot_cg_overlay = true;
                }
            }
        }

        if (!session->Open(os_id)) {
            if (!session->qa_offscreen) {
                NSAlert *err = [[NSAlert alloc] init];
                err.alertStyle = NSAlertStyleCritical;
                err.messageText = @"无法加载" PORT_TITLE_QUOTED "资源封包";
                err.informativeText = @"请检查游戏目录下 " PORT_PACK_HINT " 是否完整且具备读取权限。";
                [err addButtonWithTitle:@"退出"];
                [err runModal];
            }
            artc::SetLogSink(nullptr);
            if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
            return 1;
        }
        g_session = session.get();

        if (session->qa_offscreen) {
            struct sigaction sa{};
            sa.sa_handler = HandleQaTerminationSignal;
            sigemptyset(&sa.sa_mask);
            sa.sa_flags = 0;
            sigaction(SIGTERM, &sa, nullptr);
            sigaction(SIGINT, &sa, nullptr);

            PFNEGLGETPLATFORMDISPLAYEXTPROC getPlatformDisplayEXT =
                reinterpret_cast<PFNEGLGETPLATFORMDISPLAYEXTPROC>(
                    eglGetProcAddress("eglGetPlatformDisplayEXT"));
            EGLDisplay dpy = EGL_NO_DISPLAY;
            if (getPlatformDisplayEXT) {
                const EGLint attrs[] = {
                    EGL_PLATFORM_ANGLE_TYPE_ANGLE,
                    EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE,
                    EGL_NONE
                };
                dpy = getPlatformDisplayEXT(EGL_PLATFORM_ANGLE_ANGLE,
                                            reinterpret_cast<void *>(EGL_DEFAULT_DISPLAY), attrs);
            }
            if (dpy == EGL_NO_DISPLAY) dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
            EGLConfig cfg = nullptr;
            EGLint ncfg = 0;
            const EGLint cfgAttrs[] = {
                EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
                EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
                EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
                EGL_NONE
            };
            const EGLint pbW = std::max(64, session->stage_w);
            const EGLint pbH = std::max(64, session->stage_h);
            const EGLint pbAttrs[] = {EGL_WIDTH, pbW, EGL_HEIGHT, pbH, EGL_NONE};
            const EGLint ctxAttrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
            if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, nullptr, nullptr) ||
                !eglBindAPI(EGL_OPENGL_ES_API) ||
                !eglChooseConfig(dpy, cfgAttrs, &cfg, 1, &ncfg) || ncfg < 1) {
                g_session = nullptr;
                artc::SetLogSink(nullptr);
                if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
                return 1;
            }
            EGLSurface surf = eglCreatePbufferSurface(dpy, cfg, pbAttrs);
            EGLContext ectx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctxAttrs);
            const char *renderer = nullptr;
            if (surf != EGL_NO_SURFACE && ectx != EGL_NO_CONTEXT &&
                eglMakeCurrent(dpy, surf, surf, ectx)) {
                renderer = reinterpret_cast<const char *>(glGetString(GL_RENDERER));
            }
            if (!renderer || std::strstr(renderer, "Metal") == nullptr) {
                if (dpy != EGL_NO_DISPLAY) eglTerminate(dpy);
                g_session = nullptr;
                artc::SetLogSink(nullptr);
                if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
                return 1;
            }
            session->gl_renderer_str = renderer;
            {
                const char *vendor = reinterpret_cast<const char *>(glGetString(GL_VENDOR));
                const char *version = reinterpret_cast<const char *>(glGetString(GL_VERSION));
                GLint max_tex = 0;
                glGetIntegerv(GL_MAX_TEXTURE_SIZE, &max_tex);
                artc::Log(artc::kLogInfo,
                          std::string("metal: offscreen pbuffer ") + std::to_string(pbW) + "x" +
                              std::to_string(pbH) + " | vendor=" + (vendor ? vendor : "?") +
                              " | renderer=" + renderer +
                              " | version=" + (version ? version : "?") +
                              " | max_tex=" + std::to_string(max_tex));
            }
            const long long target = session->exit_at_frame > 0 ? session->exit_at_frame : 60;
            session->exit_at_frame = target;
            const float sw = static_cast<float>(pbW);
            const float sh = static_cast<float>(pbH);
            while (!session->exit_requested && !g_qa_sigterm_received && session->frame_index < target) {
                session->Tick(sw, sh, sw, sh, 0.f, 16.6667);
            }
            if (g_qa_sigterm_received) {
                session->exit_code = 0;
                session->exit_requested = true;
            }
            if (session->exit_code == 0) session->FlushSystemDataOnExit();
            if (!state_json_path.empty() && session->ctx && session->ctx->Started()) {
                std::string bgm_file;
                bool bgm_loop = false;
                int bgm_gain = 0;
                const bool bgm_playing = session->ctx->sounds().GetPlayingChannelInfo(
                    "bgm", &bgm_file, &bgm_loop, &bgm_gain);
                const std::string msg_txt = session->ctx->lua().ActiveMessageText();
                NSDictionary *st = @{
                    @"frame" : @(session->frame_index),
                    @"exit_requested" : @(session->exit_requested),
                    @"gl_renderer" : ([NSString stringWithUTF8String:session->gl_renderer_str.c_str()] ?: @""),
                    @"stage_w" : @(session->stage_w),
                    @"stage_h" : @(session->stage_h),
                    @"render_w" : @(session->ctx->compositor().RenderWidth()),
                    @"render_h" : @(session->ctx->compositor().RenderHeight()),
                    @"script_file" : ([NSString stringWithUTF8String:session->ctx->runner().CurrentFile().c_str()] ?: @""),
                    @"script_line" : @(static_cast<unsigned long long>(session->ctx->runner().CurrentIndex())),
                    @"active_message_text" : ([NSString stringWithUTF8String:msg_txt.c_str()] ?: @""),
                    @"bgm_playing" : @(bgm_playing),
                    @"bgm_file" : ([NSString stringWithUTF8String:bgm_file.c_str()] ?: @""),
                    @"audio_master_muted" : @(session->ctx->audio().IsMasterMuted())
                };
                NSError *jerr = nil;
                NSData *jd = [NSJSONSerialization dataWithJSONObject:st
                                                             options:NSJSONWritingPrettyPrinted
                                                               error:&jerr];
                if (!jd || jerr ||
                    !AtomicWriteBytes(fs::path(state_json_path),
                                      reinterpret_cast<const uint8_t *>(jd.bytes),
                                      static_cast<size_t>(jd.length))) {
                    session->exit_code = 1;
                }
            }
            const int qarc = session->exit_code;
            eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ectx);
            if (session->ctx) session->ctx->Shutdown();
            eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
            eglDestroyContext(dpy, ectx);
            eglDestroySurface(dpy, surf);
            eglTerminate(dpy);
            g_session = nullptr;
            artc::SetLogSink(nullptr);
            if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
            return qarc;
        }

        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigtermSrc = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigtermSrc, ^{
            if (g_session) g_session->FlushSystemDataOnExit();
            [NSApp terminate:nil];
        });
        dispatch_resume(sigtermSrc);
        dispatch_source_t sigintSrc = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigintSrc, ^{
            if (g_session) g_session->FlushSystemDataOnExit();
            [NSApp terminate:nil];
        });
        dispatch_resume(sigintSrc);

        // Warm up hardware Notch metrics before window/fullscreen creation.
        NSScreen *mainScreen = [NSScreen mainScreen];
        (void)QueryScreenNotchTopPoints(mainScreen);

        // Compute initial window size clamped by BOTH usable width and usable height
        // (16" MacBook Pro XDR default scaling usable area is only ~1728x986 pt).
        const NSWindowStyleMask styleMask =
            NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
            NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable;
        const NSRect sampleFrame =
            [NSWindow frameRectForContentRect:NSMakeRect(0, 0, 100, 100) styleMask:styleMask];
        const double titleBar = std::max(0.0, double(sampleFrame.size.height - 100.0));
        const NSRect usable = mainScreen ? mainScreen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
        const double availW = std::max(480.0, double(usable.size.width));
        const double availH = std::max(270.0, double(usable.size.height) - titleBar);
        // Target the native stage size, clamped bidirectionally.
        const double targetW = double(session->stage_w);
        const double targetH = double(session->stage_h);
        const double winScale = std::min({1.0, availW / targetW, availH / targetH});
        const NSRect initRect = NSMakeRect(0, 0,
                                           std::floor(targetW * winScale),
                                           std::floor(targetH * winScale));

        NSWindow *window = [[NSWindow alloc]
            initWithContentRect:initRect
                      styleMask:styleMask
                        backing:NSBackingStoreBuffered
                          defer:NO];
        window.title = appName;
        window.colorSpace = [NSColorSpace sRGBColorSpace];
        window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
        window.contentAspectRatio = NSMakeSize(session->stage_w, session->stage_h);
        window.delegate = ctrl;
        ctrl.mainWindow = window;
        g_main_window = window;

        PortMetalView *view = [[PortMetalView alloc] initWithFrame:initRect];
        window.contentView = view;
        [window makeFirstResponder:view];
        ctrl.metalView = view;

        if (![view setupAngleMetal]) {
            NSAlert *err = [[NSAlert alloc] init];
            err.alertStyle = NSAlertStyleCritical;
            err.messageText = @"Metal 渲染管线初始化失败";
            err.informativeText = @"无法初始化 ANGLE Metal 图形上下文，请查看 Logs/engine.log。";
            [err addButtonWithTitle:@"退出"];
            [err runModal];
            if (g_log_file) std::fclose(g_log_file);
            return 1;
        }

        // Physical keyCode local event monitor: prevents Chinese Pinyin IME or
        // fullscreen transitions from swallowing custom shortcuts and game keys.
        [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged)
                                              handler:^NSEvent *(NSEvent *event) {
            if (g_dialog_open || NSApp.modalWindow != nil) return event;
            if (event.window && event.window != ctrl.mainWindow) return event;
            NSResponder *fr = NSApp.keyWindow.firstResponder;
            if ([fr isKindOfClass:[NSTextView class]]) return event;

            const NSEventModifierFlags mods = event.modifierFlags &
                (NSEventModifierFlagCommand | NSEventModifierFlagControl |
                 NSEventModifierFlagOption | NSEventModifierFlagShift);

            if (event.type == NSEventTypeFlagsChanged) {
                const bool ctrlOnly = ((mods & NSEventModifierFlagControl) != 0) &&
                                      ((mods & (NSEventModifierFlagCommand | NSEventModifierFlagOption)) == 0);
                if (g_session) g_session->Key(17, ctrlOnly);
                return event;
            }

            const BOOL isDown = (event.type == NSEventTypeKeyDown);

            // ⌃⌘F (physical F = 3) -> unique fullscreen toggle
            if (isDown && event.keyCode == 3 &&
                mods == (NSEventModifierFlagCommand | NSEventModifierFlagControl)) {
                [ctrl onToggleFullScreen:nil];
                return nil;
            }
            // ⌘S (physical S = 1) -> frame-boundary lossless screenshot (CapsLock-safe)
            if (isDown && event.keyCode == 1 &&
                mods == NSEventModifierFlagCommand) {
                [ctrl onTakeScreenshot:nil];
                return nil;
            }
            // Let standard ⌘ shortcuts (⌘Q, ⌘H, ⌘W, ⌘0..4, ⌥⌘M) reach menu bar,
            // and let macOS ⌃ combos (⌃Space, ⌃←/⌃→) pass through untouched on keyDown.
            // KeyUp always releases any previously pressed game key.
            if (isDown && (mods & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) != 0) {
                return event;
            }

            const int gameKey = KeyCodeForPhysicalKey(event.keyCode);
            if (gameKey > 0 && g_session) {
                g_session->Key(gameKey, isDown);
                return nil;
            }
            return event;
        }];

        [ctrl installLifecycleObservers];
        [ctrl refreshMenuStates];
        [window center];
        {
            const NSRect cr = [window contentRectForFrameRect:window.frame];
            session->last_windowed_x = int(std::lround(cr.origin.x));
            session->last_windowed_y = int(std::lround(cr.origin.y));
            session->last_windowed_w = int(std::lround(cr.size.width));
            session->last_windowed_h = int(std::lround(cr.size.height));
        }
        [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        window.acceptsMouseMovedEvents = YES;

        [view startDisplayLink];
        [NSApp run];

        const int rc = session->exit_code;
        if (rc == 0) session->FlushSystemDataOnExit();
        [ctrl removeLifecycleObservers];
        [view teardownGl];
        g_main_window = nil;
        g_session = nullptr;
        artc::SetLogSink(nullptr);
        if (g_log_file) {
            std::fclose(g_log_file);
            g_log_file = nullptr;
        }
        return rc;
    }
}
