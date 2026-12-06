// lua_tags_nav.cpp — script-flow control and system save.
//
// jump/call/stop/return drive the native runner through the host hooks;
// reset/exit terminate the flow; wait/wt gate the runner on time, input,
// animation or a specific voice; save/load/takess/savess persist and
// restore the engine state.
#include "script/lua_engine.h"
#include "render/compositor.h"
#include "render/video_player.h"
#include "audio/audio_channels.h"
#include "util/save_storage.h"
#include "log/logger.h"
#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdlib>
#include <filesystem>
#include <string>

namespace artc {

bool LuaEngine::TagVideo(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    const bool fullscreen=m["id"].empty();
    const std::string id=fullscreen ? "2147483647.artc_movie" : m["id"];
    if(m["file"].empty()) { videos_.erase(id); return true; }
    auto bytes=std::make_shared<std::vector<uint8_t>>();
    const std::string file=ResolvePackPath(m["file"]);
    if(!packs_ || !packs_->Read(file,*bytes)) {
        Log(kLogError,"video: file not found: "+file); return true;
    }
    videos_.erase(id);
    // Artemis overlays pair `<stem>.ogv` with a grayscale alpha mask video
    // `<stem>_m.ogv` (e.g. image/anime/em_ap1.ogv + em_ap1_m.ogv).
    VideoDecoder::Bytes mask_bytes;
    if (!fullscreen && file.size() > 4) {
        std::string low = file;
        for (char &c : low) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        const bool is_ogv = low.compare(low.size() - 4, 4, ".ogv") == 0;
        const bool already_mask = low.size() > 6 && low.compare(low.size() - 6, 6, "_m.ogv") == 0;
        if (is_ogv && !already_mask) {
            const std::string mask_path = file.substr(0, file.size() - 4) + "_m" + file.substr(file.size() - 4);
            auto mb = std::make_shared<std::vector<uint8_t>>();
            if (packs_->Read(mask_path, *mb) && !mb->empty()) {
                mask_bytes = std::move(mb);
                Log(kLogInfo, "video: paired alpha mask " + mask_path);
            }
        }
    }
    auto player=std::make_unique<VideoPlayer>(*compositor_,*audio_);
    const auto volume=vars_.find("s.videovol");
    const int sys_vol = volume==vars_.end() ? 1000 : std::clamp(std::atoi(volume->second.c_str()), 0, 1000);
    int tag_vol = 1000;
    if (m.count("gain") && !m["gain"].empty()) tag_vol = std::atoi(m["gain"].c_str());
    else if (m.count("volume") && !m["volume"].empty()) tag_vol = std::atoi(m["volume"].c_str());
    else if (m.count("vol") && !m["vol"].empty()) tag_vol = std::atoi(m["vol"].c_str());
    const int gain = std::clamp((sys_vol * std::clamp(tag_vol, 0, 1000)) / 1000, 0, 1000);
    const std::string &loop_attr = m["loop"];
    const bool loop = loop_attr == "1" || loop_attr == "-1" || std::atoi(loop_attr.c_str()) != 0;
    if(!player->Start(bytes,id,loop,fullscreen,gain,NowMs(),std::move(mask_bytes))) {
        Log(kLogError,"video: decoder failed: "+file); return true;
    }
    videos_[id]=std::move(player);
    if(fullscreen) {
        video_wait_=id; video_skip_=std::atoi(m["skip"].c_str());
        SetWaiting(true);
    }
    Log(kLogInfo,"video: playing "+file+(fullscreen ? " fullscreen" : " layer="+id));
    return true;
}

// Official wait semantics (spec/tag/script/wait.md): suspend the script
// until a user input (input=1/2) and/or the time (ms) elapses. `scenario`
// and trans_flag wait for active animation. The story page's separate click
// barrier is established by the `@` tag.
bool LuaEngine::TagWait(const std::string &tag, TagAttrs &m) {
    const std::string sc = m["scenario"];
    const bool after_trans = transition_wait_;
    if (!sc.empty() && sc != "0") {
        // [wait scenario=1] waits ONLY for the scenario message layer's text
        // reveal (`textTween`), never for unrelated background CG pans
        // (`lytween`), and uses `text_wait_` rather than `timed_wait_` so
        // e:getScriptWaitReason() reports `{textTween}` without `time` —
        // keeping ADV dock/tablet buttons clickable during text reveal.
        transition_wait_ = false;
        const double pending = compositor_ ? compositor_->PendingTextMs(NowMs()) : 0;
        if (pending > 1) SetTextWait(m["input"] != "0");
        return true;
    }
    const bool has_explicit_wait =
        (m.count("time") && std::atoi(m["time"].c_str()) > 0) ||
        (m.count("0") && std::atoi(m["0"].c_str()) > 0) ||
        (m.count("se") && !m["se"].empty()) ||
        (m.count("video") && !m["video"].empty());
    if (after_trans && !has_explicit_wait) {
        // A wait that follows [trans] is the kernel's wt: it holds the
        // script for the TRANSITION's remaining time, not for every
        // pending tween. Slow decorative tweens started under the trans
        // (e.g. a 150s background pan at a route intro) are meant to keep
        // running beneath the dialogue — waiting on max pending animation
        // serialized the whole intro behind the pan and locked input.
        transition_wait_ = false;
        const double pending = compositor_ ? compositor_->TransitionRemainingMs(NowMs()) : 0;
        if (pending > 1)
            SetTimedWait(static_cast<int>(std::min(pending, 2147483647.0)), m["input"] != "0");
        return true;
    }
    transition_wait_ = false;
    int time = 0;
    const auto it = m.find("time");
    if (it != m.end()) time = std::atoi(it->second.c_str());
    const auto i0 = m.find("0");
    if (time == 0 && i0 != m.end()) time = std::atoi(i0->second.c_str());
    const bool has_time_attr = (it != m.end() && !it->second.empty()) ||
                               (i0 != m.end() && !i0->second.empty());
    const std::string in = m["input"];
    // KrKr2-Next: se=N waits for that voice to end (input may still skip).
    const std::string se = m["se"];
    if (!se.empty()) {
        if (sounds_ && sounds_->IsPlaying(se)) {
            wait_se_key_ = se;
            se_wait_ = true;
            SetWaiting(true);
            wait_accept_input_ = in == "1" || in == "2";
            if (time > 0) SetTimedWait(time, wait_accept_input_);
        } else if (time > 0) {
            SetTimedWait(time);
        }
        return true;
    }
    const std::string vid = m["video"];
    if (!vid.empty()) {
        if (videos_.count(vid)) {
            video_wait_ = vid;
            int skip = (in == "1" || in == "2") ? std::atoi(in.c_str()) : 0;
            if (skip == 2) {
                const auto r1 = key_roles_.find(1);
                if (r1 != key_roles_.end() && r1->second.empty()) skip = 1;
            }
            video_skip_ = skip;
            SetWaiting(true);
            wait_accept_input_ = (skip > 0);
            if (time > 0) SetTimedWait(time, wait_accept_input_);
        } else if (time > 0) {
            SetTimedWait(time, in == "1" || in == "2");
        }
        return true;
    }
    if (has_time_attr) {
        // Explicit `time=` (including `eqwait(0)` -> `time="0"`): only wait for
        // that timer duration; `time <= 0` yields 0ms without blocking on
        // unrelated 20-second background camera pans (`lytween`).
        if (time > 0) SetTimedWait(time, in == "1" || in == "2");
    } else {
        // Omitted `time` (framework `wt()` emitting `{wait, input="1"}`): hold
        // for any active crossfade transition only, never for long background
        // camera pans (`[wt]` handles explicit tween barriers separately).
        const double pending = compositor_
            ? compositor_->TransitionRemainingMs(NowMs()) : 0;
        if (pending > 1) SetTimedWait(static_cast<int>(std::min(pending, 2147483647.0)), in == "1" || in == "2");
    }
    return true;
}

// A [stop]/[return] arriving as a tag (e.g. estag_call's final stop) halts
// the native runner through the host hook. The tag name ("stop" or
// "return") is passed so the host can distinguish the real engine's
// "stop → 停机等待 eqtag 排水" (pause, don't pop while a wait is queued)
// from a [return] (always pops the frame).
bool LuaEngine::TagStopReturn(const std::string &tag, TagAttrs &m) {
    if (!stop_handler_) return false;
    if (tag == "stop") {
        if (auto_stop_stop_) SetAutoMode(false);
        SetSkipMode(false);
    }
    stop_handler_(tag);
    return true;
}

// estag chains are driven by `call system/script.asb label=estagNN` tags
// (estag("...") → e:tag{"call", ...}); nesting chains use the runner
// call-stack (estag_call chains start inside each other — e.g. uitrans
// starts its own mid-way).
bool LuaEngine::TagJump(const std::string &tag, TagAttrs &m) {
    if (!jump_handler_ || m["file"].empty()) return false;
    jump_handler_(ResolvePackPath(m["file"]), m["label"]);
    return true;
}

bool LuaEngine::TagCall(const std::string &tag, TagAttrs &m) {
    if (!call_handler_ || m["file"].empty()) return false;
    call_handler_(ResolvePackPath(m["file"]), m["label"]);
    return true;
}

// reset = engine reboot (official spec: 重启引擎). The language-selection
// flow ends with estag{uitrans, syssave, reset}: after the player picks a
// language the engine restarts so the boot chain re-runs with the new
// config. syssave() only *queues* the [save] tag (eqtag) — a reboot would
// drop that queue, so flush the variable bank to disk first.
bool LuaEngine::TagReset(const std::string &tag, TagAttrs &m) {
    SaveSystemData();
    RequestReset();
    return true;
}

// [exit] — title exit dialog YES → sv.go_exit → ui.asb *go_exit → engine
// terminates the process (host loop + Android activity finish).
bool LuaEngine::TagExit(const std::string &tag, TagAttrs &m) {
    RequestExit();
    return true;
}

// [save] — the framework's syssave() ends with eqtag{"save"}: persist the
// script variable bank (fsave_pluto values) to disk so a [reset] reboot
// can restore them (language config, system data, …).
bool LuaEngine::TagSave(const std::string &tag, TagAttrs &m) {
    if(m.count("file") && !m.at("file").empty())SaveSnapshot(m.at("file"));
    else SaveSystemData();
    return true;
}

bool LuaEngine::TagLoad(const std::string &tag, TagAttrs &m) {
    (void)tag;
    if (m.count("file") && !m.at("file").empty()) {
        (void)LoadSnapshot(m.at("file"));
    }
    // Always return true so l_tag never falls through to Stage 3 and invokes
    // Lua 5.1's standard library `_G.load(e, attrs_table)` on load failure.
    return true;
}

bool LuaEngine::TagTakeSs(const std::string &tag, TagAttrs &m) {
    save_image_={};
    if(!compositor_ || !compositor_->Snapshot(save_image_))
        Log(kLogWarn,"takess: no retained scene to capture");
    return true;
}

bool LuaEngine::TagSaveSs(const std::string &tag, TagAttrs &m) {
    auto file=m["file"];
    if(file.empty()) {Log(kLogError,"savess: missing file");return true;}
    if(file.size()<4 || file.substr(file.size()-4)!=".png")file+=".png";
    auto dimension=[&](const char* name,int fallback) {
        auto p=m.find(name);if(p==m.end())return fallback;
        char* end=nullptr;const double n=std::strtod(p->second.c_str(),&end);
        return end==p->second.c_str()+p->second.size() && std::isfinite(n) && n>=1 && n<=8192 && n==std::floor(n)?int(n):0;
    };
    const int width=dimension("width",save_image_.width),height=dimension("height",save_image_.height);
    const auto path=SavePath(save_dir_,file);std::vector<uint8_t> png;
    if(path.empty() || !save_image_.EncodePng(width,height,png) || !WriteSaveFile(path,png))
        Log(kLogError,"savess: cannot save scene thumbnail "+file);
    else Log(kLogInfo,"savess: wrote "+file+" "+std::to_string(width)+"x"+std::to_string(height));
    return true;
}

// [wt] waits for running tweens/transitions.
bool LuaEngine::TagWt(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    const double pending = compositor_->PendingBlockingAnimationMs(NowMs());
    if (pending > 1) SetTimedWait(static_cast<int>(std::min(pending, 2147483647.0)));
    return true;
}

// [file command="delete" target="..."] — strictly restricted to regular files
// inside save_dir_ (never touches the read-only game asset directory).
bool LuaEngine::TagFile(const std::string &tag, TagAttrs &m) {
    const std::string cmd = m["command"];
    if (cmd != "delete") return true;
    if (save_dir_.empty()) return true;
    std::string target = m["target"];
    if (target.empty()) return true;
    std::replace(target.begin(), target.end(), '\\', '/');
    auto strip_prefix = [&](std::string base) {
        if (base.empty()) return;
        std::replace(base.begin(), base.end(), '\\', '/');
        while (!base.empty() && base.back() == '/') base.pop_back();
        if (!base.empty() && target.size() > base.size() + 1 &&
            target.compare(0, base.size(), base) == 0 && target[base.size()] == '/') {
            target.erase(0, base.size() + 1);
        }
    };
    strip_prefix(save_dir_);
    if (const auto sp = sysvals_.find("savepath"); sp != sysvals_.end())
        strip_prefix(sp->second);
    const std::string resolved = SavePath(save_dir_, target);
    if (resolved.empty()) {
        Log(kLogWarn, "file delete: rejected path outside save_dir: " + m["target"]);
        return true;
    }
    std::error_code ec;
    if (std::filesystem::is_regular_file(resolved, ec)) {
        std::filesystem::remove(resolved, ec);
        if (ec) Log(kLogWarn, "file delete failed: " + resolved + " (" + ec.message() + ")");
        else Log(kLogInfo, "file delete: removed " + target);
    }
    return true;
}

// [callnative module="..." method="..." param="..." result="..."] — Windows
// helper DLL bridge (e.g. iarsys64.dll window sizing & desktop metrics).
bool LuaEngine::TagCallNative(const std::string &tag, TagAttrs &m) {
    (void)tag;
    const std::string result = m["result"];
    std::string mod = m["module"];
    std::string method = m["method"];
    for (char &c : mod) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    for (char &c : method) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));

    if (mod.find("iarsys") != std::string::npos ||
        mod.find("artemis_resolution") != std::string::npos) {
        if (method == "setwndsize" || method == "setwindowsize" || method == "setwindowposition") {
            int w = m.count("width") ? std::atoi(m["width"].c_str()) : 0;
            int h = m.count("height") ? std::atoi(m["height"].c_str()) : 0;
            const std::string &param = m["param"];
            if ((w <= 0 || h <= 0) && !param.empty()) {
                if (method == "setwindowposition") {
                    int px = 0, py = 0;
                    (void)std::sscanf(param.c_str(), "%d,%d,%d,%d", &px, &py, &w, &h);
                }
                size_t pos = 0;
                while ((w <= 0 || h <= 0) && pos < param.size()) {
                    const size_t comma = param.find(',', pos);
                    const std::string item = param.substr(
                        pos, comma == std::string::npos ? std::string::npos : comma - pos);
                    const size_t eq = item.find('=');
                    if (eq != std::string::npos) {
                        std::string k = item.substr(0, eq);
                        for (char &c : k) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
                        const int v = std::atoi(item.substr(eq + 1).c_str());
                        if (k == "width" || k == "w") w = v;
                        else if (k == "height" || k == "h") h = v;
                    }
                    if (comma == std::string::npos) break;
                    pos = comma + 1;
                }
                if (w <= 0 || h <= 0) (void)std::sscanf(param.c_str(), "%dx%d", &w, &h);
                if (w <= 0 || h <= 0) (void)std::sscanf(param.c_str(), "%d,%d", &w, &h);
            }
            const bool ok = (w > 0 && h > 0 && window_bridge_.set_window_size)
                ? window_bridge_.set_window_size(w, h)
                : false;
            if (!result.empty()) vars_[result] = ok ? "1" : "0";
            return true;
        }
        if (method == "getdllversion") {
            if (!result.empty()) vars_[result] = "1.0";
            return true;
        }
        if (method == "getdesktopsize") {
            int x = 0, y = 0;
            int w = sysvals_.count("screen_width") ? std::atoi(sysvals_["screen_width"].c_str()) : 1920;
            int h = sysvals_.count("screen_height") ? std::atoi(sysvals_["screen_height"].c_str()) : 1080;
            if (window_bridge_.get_desktop_size) {
                (void)window_bridge_.get_desktop_size(&x, &y, &w, &h);
            }
            if (!result.empty()) {
                vars_[result] = std::to_string(x) + "," + std::to_string(y) + "," +
                                std::to_string(w) + "," + std::to_string(h);
            }
            return true;
        }
        if (method == "getwindowrect" || method == "getwndrect" || method == "getwindowposition") {
            int x = 0, y = 0;
            int w = sysvals_.count("screen_width") ? std::atoi(sysvals_["screen_width"].c_str()) : 1280;
            int h = sysvals_.count("screen_height") ? std::atoi(sysvals_["screen_height"].c_str()) : 720;
            if (window_bridge_.get_window_rect) {
                (void)window_bridge_.get_window_rect(&x, &y, &w, &h);
            }
            if (!result.empty()) {
                vars_[result] = std::to_string(x) + "," + std::to_string(y) + "," +
                                std::to_string(w) + "," + std::to_string(h);
            }
            return true;
        }
    }
    if (!result.empty()) vars_[result] = "";
    return true;
}

// Recognized engine-informational / config tags: the framework owns their
// UI, so store nothing and let the script continue instead of dispatching
// them as unknown.
bool LuaEngine::TagNoOp(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    return true;
}

} // namespace artc
