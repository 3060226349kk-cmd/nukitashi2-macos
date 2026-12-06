// mac_main.mm — native macOS host for the compat engine.
//
// Opens a Cocoa window with a legacy (OpenGL 2.1) context, boots the pack
// chain exactly like the Android host (packs -> system.ini -> Lua ->
// system/first.iet -> native .asb runner) and drives the per-frame loop on an
// NSTimer. Mouse/keyboard events feed the same normalized input model as the
// Android JNI host, so the button/lyevent flow behaves identically.
//
//   artemis-mac <game-dir|pack.pfs> [--os windows|android]
//
// The compositor is compiled with ARTC_HAS_GLES for this target; the GLES2
// calls are mapped onto desktop GL by render/gles2_headers.h and the GLSL ES
// sources are adapted by render/shader_compat.h.

#define GL_SILENCE_DEPRECATION 1
#import <Cocoa/Cocoa.h>

#include "config/ini.h"
#include "core/engine_context.h"
#include "log/logger.h"
#include "pack/pack_manager.h"
#include "render/compositor.h"
#include "render/gles2_headers.h"
#include "script/asb_parser.h"
#include "script/dialog_request.h"
#include "script/iet_interpreter.h"
#include "script/lua_engine.h"
#include "util/snapshot_image.h"

#include <algorithm>
#include <cerrno>
#include <charconv>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fcntl.h>
#include <memory>
#include <limits>
#include <mutex>
#include <set>
#include <string>
#include <vector>
#include <unistd.h>

using namespace artc;

namespace {

namespace fs = std::filesystem;

constexpr int kKeyTap = 1;

// Dev-only scripted taps: `artemis-mac <game> --tap x,y@frame ...` injects a
// stage-space click at the given 60 fps frame, mirroring `artc drive --tap`
// so save/load flows can be reproduced locally without a device.
struct ScriptedTap {
    float x = 0, y = 0;
    long long frame = 0;
    int button = 1;  // 1 = left click, 2 = right click (menu key)
};
std::vector<ScriptedTap> g_scripted_taps;
// Right-click taps open the framework menu on key down; releasing the key in
// the same tick closes it again, so the release is deferred a few frames.
std::vector<std::pair<long long, int>> g_pending_key_up;
long long g_frame_index = 0;
// Dev-only frame snapshot: --snapshot <out.png>@<frame> writes the composited
// stage at that frame (full resolution ground truth for local repro).
struct ScriptedSnapshot {
    std::string path;
    long long frame = 0;
};
std::vector<ScriptedSnapshot> g_snapshot_list;
std::vector<ScriptedSnapshot> g_snapshot_requests;
long long g_exit_at_frame = 0;  // zero retains the interactive host contract

bool ParseFrame(const std::string &text, long long &frame) {
    const auto result = std::from_chars(text.data(), text.data() + text.size(), frame);
    return result.ec == std::errc() && result.ptr == text.data() + text.size() && frame > 0;
}

bool ParseCoordinate(const std::string &text, float &value) {
    char *end = nullptr;
    errno = 0;
    value = std::strtof(text.c_str(), &end);
    return !text.empty() && text.find_first_of(" \t\r\n\f\v") == std::string::npos &&
           end == text.c_str() + text.size() && errno != ERANGE &&
           std::isfinite(value) &&
           static_cast<double>(value) >= std::numeric_limits<int>::min() &&
           static_cast<double>(value) <= std::numeric_limits<int>::max();
}

// Snapshot files are diagnostic artifacts, not saves. Never truncate an older
// capture (including when another process wins a race after argument parsing).
bool WriteSnapshot(const std::string &path, const std::vector<uint8_t> &png) {
    const int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return false;
    size_t offset = 0;
    while (offset < png.size()) {
        const ssize_t n = ::write(fd, png.data() + offset, png.size() - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { const int saved = errno; ::close(fd); errno = saved; return false; }
        offset += static_cast<size_t>(n);
    }
    return ::close(fd) == 0;
}

// Set while a native [dialog] input box is up so the frame timer does not
// re-enter the engine from inside the nested modal run loop.
BOOL g_dialog_open = NO;

struct Engine {
    struct RawInput {
        bool is_key = false;
        bool is_move = false;
        int key = 0;
        bool down = false;
        float x = 0, y = 0; // view point coordinates (top-left origin)
    };

    std::unique_ptr<artc::EngineContext> ctx;
    int stage_w = 1280, stage_h = 720;
    bool booted = false;
    uint64_t drawn_rev = ~0ull;   // redraw gate: last presented layer revision
    bool exit_requested = false;
    int exit_code = 0;
    std::vector<std::string> pending_snapshots;
    std::set<std::string> completed_snapshots;
    long long completed_frame = 0;
    bool acceptance_reported = false;

    void FinishAcceptance() {
        if (!g_exit_at_frame || acceptance_reported) return;
        acceptance_reported = true;
        size_t unfinished = 0;
        for (const auto &request : g_snapshot_requests) {
            if (completed_snapshots.count(request.path)) continue;
            ++unfinished;
            Log(kLogError, "mac host: unfinished snapshot " + request.path + " @" +
                           std::to_string(request.frame));
        }
        if (completed_frame < g_exit_at_frame || unfinished) exit_code = 1;
        Log(exit_code ? kLogError : kLogInfo,
            "mac host: acceptance completed_frame=" + std::to_string(completed_frame) +
            " target_frame=" + std::to_string(g_exit_at_frame) +
            " unfinished_snapshots=" + std::to_string(unfinished) +
            " exit_code=" + std::to_string(exit_code));
    }

    // view metrics: points for input mapping, backing pixels for glViewport
    float pt_w = 1280, pt_h = 720;
    float fb_w = 1280, fb_h = 720;

    std::mutex mutex;
    std::deque<RawInput> events;

    bool Open(const std::string &game_path, const std::string &os,
              const std::string &save_dir) {
        ctx = std::make_unique<artc::EngineContext>();
        if (!ctx->Open(game_path, os, {}, save_dir)) {
            ctx.reset();
            return false;
        }
        stage_w = ctx->stageW();
        stage_h = ctx->stageH();
        artc::Log(kLogInfo, "mac host: stage=" + std::to_string(stage_w) + "x" +
                                std::to_string(stage_h));
        return true;
    }

    bool Boot() {
        if (!ctx || !ctx->Start()) return false;

        // Native [dialog] host box: message-only alert, yes/no confirm, or
        // text input depending on the tag attributes set by the framework.
        ctx->lua().SetDialogHandler([](artc::DialogRequest &req) -> bool {
            g_dialog_open = YES;
            bool accepted = false;
            @autoreleasepool {
                NSAlert *alert = [[NSAlert alloc] init];
                alert.messageText = [NSString
                    stringWithUTF8String:req.title.empty() ? "Notice" : req.title.c_str()];
                if (!req.message.empty())
                    alert.informativeText = [NSString stringWithUTF8String:req.message.c_str()];
                if (req.has_input) {
                    [alert addButtonWithTitle:@"OK"];
                    [alert addButtonWithTitle:@"Cancel"];
                    NSTextField *field = [[NSTextField alloc]
                        initWithFrame:NSMakeRect(0, 0, 280, 24)];
                    [alert setAccessoryView:field];
                    [alert.window setInitialFirstResponder:field];
                    const NSModalResponse r = [alert runModal];
                    if (r == NSAlertFirstButtonReturn) {
                        accepted = true;
                        std::string s = field.stringValue ? [field.stringValue UTF8String] : "";
                        if (req.textfieldsize > 0 && s.size() > (size_t)req.textfieldsize)
                            s.resize(req.textfieldsize);
                        req.text = s;
                    }
                } else if (req.has_result) {
                    [alert addButtonWithTitle:@"OK"];
                    [alert addButtonWithTitle:@"Cancel"];
                    accepted = ([alert runModal] == NSAlertFirstButtonReturn);
                } else {
                    [alert addButtonWithTitle:@"OK"];
                    [alert runModal];
                    accepted = true;  // message-only: dismissed
                }
            }
            req.accepted = accepted;
            g_dialog_open = NO;
            return accepted;
        });
        if (!ctx->BootFramework()) return false;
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

    void MapPoint(float px, float py, float *sx, float *sy) const {
        const float s = std::min(pt_w / stage_w, pt_h / stage_h);
        const float vw = stage_w * s, vh = stage_h * s;
        const float vx = (pt_w - vw) * 0.5f, vy = (pt_h - vh) * 0.5f;
        *sx = (px - vx) / vw * stage_w;
        *sy = (py - vy) / vh * stage_h;
    }

    void DrainInput() {
        std::deque<RawInput> batch;
        {
            std::lock_guard<std::mutex> lk(mutex);
            batch.swap(events);
        }
        if (!ctx || !ctx->Started()) return;
        artc::LuaEngine *lua = &ctx->lua();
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
                if (!dragging) { tapped = true; tap_x = sx; tap_y = sy; }
            }
            lua->SetTouchCount(touch);
        }
        if (tapped && lua) lua->ClickAt(tap_x, tap_y);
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
            for (int i = 0; i < 4 && runner.Loaded() && !runner.Halted(); ++i) {
                runner.ExecuteLine(lua);
                DrainQueued();
                if (lua.IsWaiting()) break;
            }
        } else if (!lua.IsWaiting() && lua.HasQueuedTag()) {
            DrainQueued();
        }
    }

    void Present() {
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_DEPTH_TEST);
        glDisable(GL_CULL_FACE);
        glViewport(0, 0, (GLsizei)fb_w, (GLsizei)fb_h);
        glClearColor(0.f, 0.f, 0.f, 1.f);
        glClear(GL_COLOR_BUFFER_BIT);
        const float s = std::min(fb_w / stage_w, fb_h / stage_h);
        const int vw = (int)(stage_w * s), vh = (int)(stage_h * s);
        const int vx = ((int)fb_w - vw) / 2, vy = ((int)fb_h - vh) / 2;
        glViewport(vx, vy, vw, vh);
        ctx->compositor().Draw();
    }

    void Tick(float backing_w, float backing_h, float points_w, float points_h) {
        fb_w = backing_w;
        fb_h = backing_h;
        pt_w = points_w;
        pt_h = points_h;

        if (ctx && ctx->Started() && ctx->lua().ConsumeResetRequest()) {
            artc::Log(kLogInfo, "mac host: reset requested; re-running boot chain");
            ctx->ResetSession();
            booted = false;
            drawn_rev = ~0ull;
        }
        if (ctx && ctx->Started() && ctx->lua().ConsumeExitRequest()) {
            artc::Log(kLogInfo, "mac host: exit requested");
            exit_requested = true;
            return;
        }
        if (!booted && !Boot()) {
            exit_code = 1;
            exit_requested = true;
            return;
        }
        DrainInput();
        if (ctx && ctx->Started()) {
            ++g_frame_index;
            for (auto it = g_pending_key_up.begin(); it != g_pending_key_up.end();) {
                if (it->first == g_frame_index) {
                    ctx->lua().PushKeyUp(it->second);
                    it = g_pending_key_up.erase(it);
                } else {
                    ++it;
                }
            }
            // Dev-only scripted taps (--tap x,y@frame): stage pixels, one-shot.
            for (auto it = g_scripted_taps.begin(); it != g_scripted_taps.end();) {
                if (it->frame == g_frame_index) {
                    Log(kLogInfo, "mac host: scripted tap " + std::to_string(int(it->x)) + "," +
                                      std::to_string(int(it->y)) + " @" + std::to_string(g_frame_index));
                    // Mirror a real tap: move + press + release, then ClickAt.
                    // Nudge the pointer first so the hover/rollover pass always
                    // runs (HoverMove only reacts to position changes).
                    ctx->lua().SetMousePoint(1, 1);
                    ctx->lua().SetMousePoint(it->x, it->y);
                    if (it->button == 2) {
                        // Same path as -rightMouseDown: the framework opens its
                        // save/load menu on menu key 2.
                        ctx->lua().PushKeyDown(2);
                        g_pending_key_up.push_back({g_frame_index + 3, 2});
                    } else {
                        ctx->lua().PushKeyDown(kKeyTap);
                        ctx->lua().BeginDrag(it->x, it->y);
                        ctx->lua().PushKeyUp(kKeyTap);
                        ctx->lua().EndDrag();
                        ctx->lua().SetTouchCount(0);
                        ctx->lua().ClickAt(it->x, it->y);
                    }
                    it = g_scripted_taps.erase(it);
                } else {
                    ++it;
                }
            }
            // Dev-only full-resolution frame snapshots (--snapshot out.png@frame).
            for (auto it = g_snapshot_list.begin(); it != g_snapshot_list.end();) {
                if (it->frame == g_frame_index) {
                    pending_snapshots.push_back(it->path);
                    it = g_snapshot_list.erase(it);
                } else {
                    ++it;
                }
            }
        }
        if (ctx && ctx->Started()) {
            ctx->lua().RunEnterFrame();
            DrainQueued();
        }
        Step();
        if (ctx && ctx->Started()) {
            ctx->compositor().Update(ctx->lua().NowMs());
            // Redraw gate (T2-2): a fully static scene skips clear+draw.
            const double now = ctx->lua().NowMs();
            const bool animating =
                ctx->compositor().PendingAnimationMs(now) > 0 ||
                ctx->compositor().TransitionActive() ||
                ctx->compositor().PendingTextMs(now) > 0;
            if (drawn_rev != ctx->compositor().Revision() || animating) {
                Present();
                drawn_rev = ctx->compositor().Revision();
            }
            if (!pending_snapshots.empty()) {
                SnapshotImage image;
                std::vector<uint8_t> png;
                if (!ctx->compositor().Snapshot(image) ||
                    !image.EncodePng(image.width, image.height, png)) {
                    Log(kLogError, "mac host: snapshot capture/encode failed");
                    exit_code = 1;
                    exit_requested = true;
                } else {
                    for (const auto &path : pending_snapshots) {
                        if (!WriteSnapshot(path, png)) {
                            Log(kLogError, "mac host: snapshot write failed: " + path +
                                           ": " + std::strerror(errno));
                            exit_code = 1;
                            exit_requested = true;
                        } else {
                            completed_snapshots.insert(path);
                            Log(kLogInfo, "mac host: snapshot -> " + path);
                        }
                    }
                }
                pending_snapshots.clear();
            }
            ctx->lua().EndFrame();
            completed_frame = g_frame_index;
            if (g_exit_at_frame && g_frame_index >= g_exit_at_frame)
                exit_requested = true;  // capture and EndFrame happen before exit
        }
    }
};

Engine *g_engine = nullptr;

int KeyCodeForEvent(NSEvent *event) {
    switch (event.keyCode) {
        case 53: return 8;   // Escape -> BS/MWOFF
        case 51: return 8;   // Delete (backspace)
        case 36:             // Return
        case 76: return 13;  // keypad Enter
        case 123: return 37; // left
        case 124: return 39; // right
        case 125: return 40; // down
        case 126: return 38; // up
        case 49: return 32;  // space
        default: return 0;
    }
}

} // namespace

// ---------------------------------------------------------------------------

@interface ArctView : NSOpenGLView
@end

@implementation ArctView

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)becomeFirstResponder { return YES; }

- (void)prepareOpenGL {
    [super prepareOpenGL];
    GLint one = 1;
    [[self openGLContext] setValues:&one
                       forParameter:NSOpenGLContextParameterSwapInterval];
}

- (void)tick:(NSTimer *)timer {
    if (!g_engine) return;
    if (g_dialog_open) return;  // modal input box owns the run loop
    [[self openGLContext] makeCurrentContext];
    const NSRect bounds = [self bounds];
    const NSRect backing = [self convertRectToBacking:bounds];
    g_engine->Tick((float)backing.size.width, (float)backing.size.height,
                   (float)bounds.size.width, (float)bounds.size.height);
    [[self openGLContext] flushBuffer];
    if (g_engine->exit_requested) {
        g_engine->FinishAcceptance();
        if (g_exit_at_frame || g_engine->exit_code) {
            [timer invalidate];
            [NSApp stop:nil];
            // stop: can wait for the next event before run returns. Wake it
            // even when a scripted run has no mouse/keyboard traffic.
            [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
                context:nil subtype:0 data1:0 data2:0] atStart:NO];
        } else [NSApp terminate:nil];
    }
}

- (void)sendPointer:(NSEvent *)event down:(BOOL)down move:(BOOL)move {
    if (!g_engine) return;
    const NSPoint p = [self convertPoint:[event locationInWindow] fromView:nil];
    g_engine->Pointer((float)p.x, (float)p.y, move, down);
}

- (void)mouseDown:(NSEvent *)event { [self sendPointer:event down:YES move:NO]; }
- (void)mouseUp:(NSEvent *)event { [self sendPointer:event down:NO move:NO]; }
- (void)mouseDragged:(NSEvent *)event { [self sendPointer:event down:YES move:YES]; }
- (void)mouseMoved:(NSEvent *)event { [self sendPointer:event down:NO move:YES]; }

// Right button = the framework's "back/return" key (id 2, MWOFF/RCLICK),
// which returns from the settings/manual/backlog/save screens.
- (void)rightMouseDown:(NSEvent *)event { if (g_engine) g_engine->Key(2, true); }
- (void)rightMouseUp:(NSEvent *)event { if (g_engine) g_engine->Key(2, false); }
// Middle button = key 4.
- (void)otherMouseDown:(NSEvent *)event { if (g_engine) g_engine->Key(4, true); }
- (void)otherMouseUp:(NSEvent *)event { if (g_engine) g_engine->Key(4, false); }

- (void)keyDown:(NSEvent *)event {
    const int key = KeyCodeForEvent(event);
    if (key > 0 && g_engine) g_engine->Key(key, true);
}
- (void)keyUp:(NSEvent *)event {
    const int key = KeyCodeForEvent(event);
    if (key > 0 && g_engine) g_engine->Key(key, false);
}

@end

// ---------------------------------------------------------------------------

@interface ArctAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@end
@implementation ArctAppDelegate
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    if (g_engine && g_exit_at_frame) {
        g_engine->FinishAcceptance();
        [app stop:nil];
        [app postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
            location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
            context:nil subtype:0 data1:0 data2:0] atStart:NO];
        return NSTerminateCancel;  // bounded runs return their acceptance code from main
    }
    return NSTerminateNow;
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app {
    return YES;
}
@end

// A bundle launched without a nib has no menu bar at all: no Quit shortcut and
// no Edit menu, which makes ⌘V dead in any text field. Build the standard
// Chinese menu set here so the host behaves like a regular AppKit app.
static void ArctAddMenuItem(NSMenu *menu, NSString *title, SEL action, NSString *key,
                            NSEventModifierFlags mods) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
    if (mods != 0) [item setKeyEquivalentModifierMask:mods];
    [menu addItem:item];
}

static void ArctInstallMainMenu(NSString *app_name) {
    NSMenu *bar = [[NSMenu alloc] initWithTitle:@"MainMenu"];
    [NSApp setMainMenu:bar];

    NSMenuItem *app_item = [[NSMenuItem alloc] init];
    [bar addItem:app_item];
    NSMenu *app_menu = [[NSMenu alloc] initWithTitle:app_name];
    app_item.submenu = app_menu;
    ArctAddMenuItem(app_menu, [@"关于 " stringByAppendingString:app_name],
                    @selector(orderFrontStandardAboutPanel:), @"", 0);
    [app_menu addItem:[NSMenuItem separatorItem]];
    ArctAddMenuItem(app_menu, [@"隐藏 " stringByAppendingString:app_name], @selector(hide:),
                    @"h", NSEventModifierFlagCommand);
    ArctAddMenuItem(app_menu, @"隐藏其他", @selector(hideOtherApplications:), @"h",
                    NSEventModifierFlagCommand | NSEventModifierFlagOption);
    ArctAddMenuItem(app_menu, @"全部显示", @selector(unhideAllApplications:), @"", 0);
    [app_menu addItem:[NSMenuItem separatorItem]];
    ArctAddMenuItem(app_menu, [@"退出 " stringByAppendingString:app_name], @selector(terminate:),
                    @"q", NSEventModifierFlagCommand);

    NSMenuItem *edit_item = [[NSMenuItem alloc] init];
    [bar addItem:edit_item];
    NSMenu *edit_menu = [[NSMenu alloc] initWithTitle:@"编辑"];
    edit_item.submenu = edit_menu;
    ArctAddMenuItem(edit_menu, @"撤销", @selector(undo:), @"z", NSEventModifierFlagCommand);
    ArctAddMenuItem(edit_menu, @"重做", @selector(redo:), @"Z", NSEventModifierFlagCommand);
    [edit_menu addItem:[NSMenuItem separatorItem]];
    ArctAddMenuItem(edit_menu, @"剪切", @selector(cut:), @"x", NSEventModifierFlagCommand);
    ArctAddMenuItem(edit_menu, @"拷贝", @selector(copy:), @"c", NSEventModifierFlagCommand);
    ArctAddMenuItem(edit_menu, @"粘贴", @selector(paste:), @"v", NSEventModifierFlagCommand);
    ArctAddMenuItem(edit_menu, @"全选", @selector(selectAll:), @"a", NSEventModifierFlagCommand);

    NSMenuItem *window_item = [[NSMenuItem alloc] init];
    [bar addItem:window_item];
    NSMenu *window_menu = [[NSMenu alloc] initWithTitle:@"窗口"];
    window_item.submenu = window_menu;
    [NSApp setWindowsMenu:window_menu];
    ArctAddMenuItem(window_menu, @"最小化", @selector(performMiniaturize:), @"m",
                    NSEventModifierFlagCommand);
    ArctAddMenuItem(window_menu, @"缩放", @selector(performZoom:), @"", 0);
    [window_menu addItem:[NSMenuItem separatorItem]];
    ArctAddMenuItem(window_menu, @"进入全屏", @selector(toggleFullScreen:), @"f",
                    NSEventModifierFlagCommand | NSEventModifierFlagControl);
    ArctAddMenuItem(window_menu, @"关闭窗口", @selector(performClose:), @"w",
                    NSEventModifierFlagCommand);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc >= 2 && std::strcmp(argv[1], "--help") == 0) {
            std::fprintf(stderr,
                         "usage: artemis-mac <game-dir|pack.pfs> [--os windows|android]\n"
                         "  [--save-dir path] [--frames N | --exit-at-frame N]\n"
                         "  [--tap x,y@frame]... [--snapshot out.png@frame]...\n"
                         "Frames are positive, 1-based; exit follows snapshots at frame N.\n"
                         "Bounded runs fail if they exit before N or leave requested snapshots unfinished.\n"
                         "Tap coordinates must be finite and within signed int range.\n"
                         "Snapshots must be new files; use a unique private output directory.\n");
            return 0;
        }
        // Packaged .app launches carry no game argument: fall back to
        // <bundle>/Contents/Resources/game so a double-click boots the game.
        auto bundled_game_dir = []() -> std::string {
            NSString *resources = [[NSBundle mainBundle] resourcePath];
            if (resources == nil) return {};
            NSString *game = [resources stringByAppendingPathComponent:@"game"];
            const char *utf8 = game ? [game fileSystemRepresentation] : nullptr;
            return utf8 ? std::string(utf8) : std::string();
        };
        std::string game_path;
        int first_option = 1;
        if (argc >= 2 && argv[1][0] != '-') {
            game_path = argv[1];
            first_option = 2;
        } else {
            game_path = bundled_game_dir();
            if (game_path.empty() || !fs::exists(game_path)) {
                std::fprintf(stderr, "artemis-mac: no game path and no bundled Resources/game\n");
                return 2;
            }
        }
        std::string os = "windows";
        std::string save_dir;
        auto bad = [](const std::string &message) {
            std::fprintf(stderr, "artemis-mac: %s\n", message.c_str());
            return 2;
        };
        if (game_path.rfind("--", 0) == 0) return bad("expected game path, got option: " + game_path);
        for (int i = first_option; i < argc; ++i) {
            const std::string option = argv[i];
            if (option != "--os" && option != "--save-dir" && option != "--tap" &&
                option != "--rtap" &&
                option != "--snapshot" && option != "--frames" && option != "--exit-at-frame")
                return bad("unknown option: " + option);
            if (i + 1 >= argc || !*argv[i + 1] || std::strncmp(argv[i + 1], "--", 2) == 0)
                return bad("missing value for " + option);
            const std::string value = argv[++i];
            if (option == "--os") {
                if (value != "windows" && value != "android") return bad("invalid --os: " + value);
                os = value;
            } else if (option == "--save-dir") {
                if (!save_dir.empty()) return bad("--save-dir may only be specified once");
                save_dir = value;
            } else if (option == "--frames" || option == "--exit-at-frame") {
                if (g_exit_at_frame || !ParseFrame(value, g_exit_at_frame))
                    return bad("specify one positive integer frame limit");
            } else if (option == "--tap" || option == "--rtap") {
                float x = 0, y = 0;
                long long frame = 0;
                const auto comma = value.find(','), at = value.rfind('@');
                if (comma == std::string::npos || at == std::string::npos || comma >= at ||
                    !ParseCoordinate(value.substr(0, comma), x) ||
                    !ParseCoordinate(value.substr(comma + 1, at - comma - 1), y) ||
                    !ParseFrame(value.substr(at + 1), frame)) return bad("invalid " + option + ": " + value);
                g_scripted_taps.push_back({x, y, frame, option == "--rtap" ? 2 : 1});
            } else if (option == "--snapshot") {
                long long frame = 0;
                const auto at = value.rfind('@');
                if (at == std::string::npos || at == 0 || !ParseFrame(value.substr(at + 1), frame))
                    return bad("invalid --snapshot: " + value);
                const std::string path = value.substr(0, at);
                std::error_code ec;
                const auto absolute = fs::absolute(path, ec).lexically_normal();
                if (ec) return bad("invalid snapshot path: " + path);
                const auto status = fs::symlink_status(absolute, ec);
                if (fs::exists(status) || (ec && ec != std::errc::no_such_file_or_directory))
                    return bad("snapshot path exists or is inaccessible: " + path);
                for (const auto &snapshot : g_snapshot_list)
                    if (snapshot.path == absolute.string()) return bad("duplicate snapshot path: " + path);
                g_snapshot_list.push_back({absolute.string(), frame});
                g_snapshot_requests.push_back(g_snapshot_list.back());
            }
        }
        for (const auto &tap : g_scripted_taps)
            if (g_exit_at_frame && tap.frame > g_exit_at_frame) return bad("tap is after exit frame");
        for (const auto &snapshot : g_snapshot_list)
            if (g_exit_at_frame && snapshot.frame > g_exit_at_frame) return bad("snapshot is after exit frame");

        // Packaged launches keep saves outside the app bundle so moving or
        // replacing the app never touches user progress. The engine writes
        // files without creating parents, so create the directory here.
        if (save_dir.empty() && first_option == 1) {
            NSString *support = [@"~/Library/Application Support" stringByExpandingTildeInPath];
            NSString *name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"];
            if (name.length == 0) name = @"artemis-compat";
            NSString *dir = [[support stringByAppendingPathComponent:name]
                stringByAppendingPathComponent:@"savedata"];
            const char *utf8 = [dir fileSystemRepresentation];
            if (utf8) save_dir = utf8;
        }
        if (!save_dir.empty()) {
            std::error_code dir_ec;
            fs::create_directories(save_dir, dir_ec);
            if (dir_ec) std::fprintf(stderr, "artemis-mac: save dir not writable: %s\n",
                                     dir_ec.message().c_str());
        }

        auto engine = std::make_unique<Engine>();
        if (!engine->Open(game_path, os, save_dir)) {
            engine->exit_code = 1;
            engine->FinishAcceptance();
            return 1;
        }
        g_engine = engine.get();

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSString *host_name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"];
        if (host_name == nil) host_name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"];
        if (host_name == nil) host_name = @"artemis-compat";
        ArctInstallMainMenu(host_name);
        ArctAppDelegate *delegate = [[ArctAppDelegate alloc] init];
        [NSApp setDelegate:delegate];

        // Fit the fixed stage into the usable area of the screen: clamp by both
        // width and height so small or logically-scaled displays (where the
        // 1600x900 stage cannot fit) shrink instead of overflowing under the
        // menu bar, the Dock or the notch bezel.
        NSRect usable = NSMakeRect(0, 0, 0, 0);
        if (NSScreen *screen = [NSScreen mainScreen]) usable = [screen visibleFrame];
        double scale = 1.0;
        if (usable.size.width > 0 && usable.size.height > 0) {
            const double title_bar = 28.0;
            scale = std::min({1.0, usable.size.width / double(engine->stage_w),
                              (usable.size.height - title_bar) / double(engine->stage_h)});
            if (!(scale > 0.25)) scale = 0.25;
        }
        const NSRect frame = NSMakeRect(0, 0, std::floor(engine->stage_w * scale),
                                       std::floor(engine->stage_h * scale));
        NSWindow *window = [[NSWindow alloc]
            initWithContentRect:frame
                      styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                 NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable)
                        backing:NSBackingStoreBuffered
                          defer:NO];
        [window setTitle:host_name];
        [window setCollectionBehavior:NSWindowCollectionBehaviorFullScreenPrimary];
        [window setDelegate:delegate];

        NSOpenGLPixelFormatAttribute attrs[] = {
            NSOpenGLPFADoubleBuffer,
            NSOpenGLPFAAccelerated,
            NSOpenGLPFAColorSize, 24,
            NSOpenGLPFAAlphaSize, 8,
            NSOpenGLPFAOpenGLProfile, NSOpenGLProfileVersionLegacy,
            0};
        NSOpenGLPixelFormat *pixel_format =
            [[NSOpenGLPixelFormat alloc] initWithAttributes:attrs];
        ArctView *view = [[ArctView alloc] initWithFrame:frame pixelFormat:pixel_format];
        [window setContentView:view];
        [window makeFirstResponder:view];
        [window center];
        [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        [window setAcceptsMouseMovedEvents:YES];

        NSTimer *timer = [NSTimer timerWithTimeInterval:1.0 / 60.0
                                                 target:view
                                               selector:@selector(tick:)
                                               userInfo:nil
                                                repeats:YES];
        [[NSRunLoop currentRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        [NSApp run];
        [timer invalidate];
        [[view openGLContext] makeCurrentContext];
        engine->FinishAcceptance();
        const int exit_code = engine->exit_code;
        g_engine = nullptr;
        engine.reset();
        return exit_code;
    }
    return 0;
}
