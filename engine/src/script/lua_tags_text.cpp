// lua_tags_text.cpp — message-layer text pipeline.
//
// Framework (msg/message.lua): chgmsg_adv selects the message text layer
// via e:tag{"chgmsg", id=...}; mw_textloop then emits print{data} rows
// (speaker name / line text) into that layer, rt ends a line, /chgmsg
// closes the selection. Official print rasterizes `data` into the selected
// layer (engine-side text). We accumulate the page, retaining explicit line
// breaks and layer style. The `font` tag records its height on the raw
// stage (TagFontHeightRaw) and runs the full restyle here.
#include "script/lua_engine.h"
#include "render/compositor.h"
#include "script/dialog_request.h"
#include "log/logger.h"
#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdlib>
#include <string>

namespace artc {
namespace {

bool IsTtfFontPath(const std::string &path) {
    if (path.size() < 4) return false;
    std::string ext = path.substr(path.size() - 4);
    for (char &c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return ext == ".ttf" || ext == ".otf" || ext == ".ttc";
}

} // namespace

bool LuaEngine::TagFontHeightRaw(lua_State *L) {
    // Message-layer font parameters; width/height feed fallback queries
    // get_message_layer_width / get_message_layer_height (see TagVarRaw).
    // The full `font` handling still runs through the common path (TagFont).
    lua_getfield(L, 2, "width");
    const int w = static_cast<int>(lua_tointeger(L, -1));
    if (w > 0) msg_layer_width_ = w;
    lua_pop(L, 1);
    lua_getfield(L, 2, "height");
    const int h = static_cast<int>(lua_tointeger(L, -1));
    if (h > 0) msg_layer_height_ = h;
    lua_pop(L, 1);
    return false;
}

bool LuaEngine::TagProhibitRaw(lua_State *L) {
    lua_getfield(L, 2, "head");
    const char *head = lua_tostring(L, -1);
    lua_getfield(L, 2, "foot");
    const char *foot = lua_tostring(L, -1);
    if (compositor_)
        compositor_->SetProhibitRules(head ? head : "", foot ? foot : "");
    lua_pop(L, 2);
    return true;
}

bool LuaEngine::TagWordpartsRaw(lua_State *L) {
    lua_getfield(L, 2, "parts");
    const char *parts = lua_tostring(L, -1);
    if (compositor_) compositor_->SetWordparts(parts ? parts : "");
    lua_pop(L, 1);
    return true;
}

bool LuaEngine::TagIndentRaw(lua_State *L) {
    lua_getfield(L, 2, "pair");
    const char *pair = lua_tostring(L, -1);
    lua_getfield(L, 2, "range");
    const int range = lua_isnil(L, -1) ? -1 : static_cast<int>(lua_tointeger(L, -1));
    lua_getfield(L, 2, "nest");
    const bool nest = lua_tointeger(L, -1) != 0;
    if (compositor_)
        compositor_->SetIndentRules(pair ? pair : "", range, nest);
    lua_pop(L, 3);
    return true;
}

bool LuaEngine::TagFont(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    // Detect inline `[font ...]` inside an active paragraph (text already
    // printed on this page) or switching to a non-TTF face (e.g. gaiji .rft).
    // Push the enclosing style onto font_stack_ so `[/font]` restores it and
    // TagPrint records a TextSpan without clobbering the base TTF font.
    // Note: persistent style updates before `[rp]` (such as `[font kerning=2][rp]`)
    // commit their updated `font_of_` when `[rp]` clears `font_stack_`.
    const bool has_rect_attrs = m.count("width") || m.count("height") ||
                                m.count("left") || m.count("top");
    const auto face_it = m.find("face");
    const bool non_ttf_face = face_it != m.end() && !face_it->second.empty() &&
                              !IsTtfFontPath(ResolvePackPath(face_it->second));
    const auto page_it = msg_text_.find(msg_layer_);
    const bool mid_page = page_it != msg_text_.end() && !page_it->second.text.empty();
    if (!msg_layer_.empty() && font_of_.count(msg_layer_) && !has_rect_attrs &&
        (mid_page || non_ttf_face)) {
        auto &stack = font_stack_[msg_layer_];
        if (stack.size() < 32) stack.push_back(font_of_[msg_layer_]);
        for (const auto &kv : m) font_of_[msg_layer_][kv.first] = kv.second;
        return true;
    }

    // [fontdefault] supplies fallbacks for any attribute the tag omits.
    std::map<std::string, std::string> merged = font_defaults_;
    for (const auto &kv : m) merged[kv.first] = kv.second;
    // Load the face once. The tag restyles the CURRENT chgmsg layer;
    // fonts with show=none belong to hidden/off-screen slots (e.g.
    // top=-5 measure slots) and must never become the visible layout.
    if (!font_loaded_) {
        auto face = merged.find("face");
        if (face != merged.end()) {
            const std::string resolved = ResolvePackPath(face->second);
            if (IsTtfFontPath(resolved)) {
                compositor_->SetPackManager(packs_);
                if (compositor_->LoadFont(resolved))
                    font_loaded_ = true;
            }
        }
    }
    if (!msg_layer_.empty()) {
        font_stack_.erase(msg_layer_);
        for (const auto& kv : merged) font_of_[msg_layer_][kv.first] = kv.second;
    }
    auto hidden = merged.find("show");
    if (hidden != merged.end() && hidden->second == "none") return true;
    auto &slot = [&]() -> std::map<std::string, std::string> & {
        const float stage_w = std::max(1280.0f, static_cast<float>(compositor_->StageWidth()));
        const float main_threshold = 700.0f * (stage_w / 1280.0f);
        auto w = merged.find("width");
        return (w != merged.end() && std::atof(w->second.c_str()) >= main_threshold)
                   ? font_main_
                   : font_name_;
    }();
    slot = merged;
    return true;
}

bool LuaEngine::TagFontEnd(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    if (!msg_layer_.empty()) {
        auto it = font_stack_.find(msg_layer_);
        if (it != font_stack_.end() && !it->second.empty()) {
            font_of_[msg_layer_] = std::move(it->second.back());
            it->second.pop_back();
            if (it->second.empty()) font_stack_.erase(it);
        }
    }
    return true;
}

bool LuaEngine::TagFontDefault(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    font_defaults_ = {m.begin(), m.end()};
    return true;
}

bool LuaEngine::TagFontInit(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    // Reset the current font state only. Per-layer rects registered by
    // earlier chgmsg+font pairs must survive, or every set_textfont
    // call would wipe the geometry of the layers before it. Declared
    // fontdefault values remain available after resetting current overrides.
    font_main_.clear();
    font_name_.clear();
    if (!msg_layer_.empty()) {
        font_of_.erase(msg_layer_);
        font_stack_.erase(msg_layer_);
    }
    return true;
}

bool LuaEngine::TagFontClose(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    if (!msg_layer_.empty()) {
        font_of_.erase(msg_layer_);
        font_stack_.erase(msg_layer_);
    }
    return true;
}

bool LuaEngine::TagGlyph(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    glyph_config_ = {m.begin(), m.end()};
    // The glyph follows the message layer selected when it is configured
    // (the framework chgmsg's to the scenario layer before [glyph]).
    glyph_message_layer_ = msg_layer_;
    HomeGlyph();
    return true;
}

// [glyph homing=1] — park the click-wait glyph layer at the end-of-text pen
// of its message layer. homing=0 (or no layer) keeps the scripted position.
void LuaEngine::HomeGlyph() {
    if (!compositor_ || glyph_message_layer_.empty()) return;
    const auto layer = glyph_config_.find("layer");
    if (layer == glyph_config_.end() || layer->second.empty()) return;
    const auto homing = glyph_config_.find("homing");
    if (homing == glyph_config_.end() || homing->second == "0") return;
    compositor_->HomeLayerToTextPen(glyph_message_layer_, layer->second);
}

bool LuaEngine::TagChgMsg(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    auto it = m.find("id");
    // Temporary selections (icons, names, UI text) nest inside the active
    // scenario message. /chgmsg must return to that caller's layer.
    msg_layer_stack_.push_back(msg_layer_);
    msg_layer_ = it == m.end() ? std::string() : it->second;
    vars_.erase("s.current_message_layer");
    sysvals_["current_message_layer"] = msg_layer_;
    if (const auto layered = m.find("layered"); layered != m.end())
        compositor_->SetMessageLayered(msg_layer_, layered->second != "0");
    return true;
}

bool LuaEngine::TagScetween(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    compositor_->SetTextTween(msg_layer_, m);
    return true;
}

bool LuaEngine::TagChgMsgEnd(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    msg_layer_ = msg_layer_stack_.empty() ? std::string() : msg_layer_stack_.back();
    if (!msg_layer_stack_.empty()) msg_layer_stack_.pop_back();
    vars_.erase("s.current_message_layer");
    sysvals_["current_message_layer"] = msg_layer_;
    return true;
}

bool LuaEngine::TagRp(const std::string &tag, TagAttrs &m) {
    if (!compositor_ || msg_layer_.empty()) return false;
    msg_text_.erase(msg_layer_);
    // Drop any unclosed inline stack without reverting `font_of_`, so
    // persistent updates like `[font kerning=2][rp]` take effect on the
    // new page while properly paired `[font]...[/font]` already popped.
    font_stack_.erase(msg_layer_);
    compositor_->SetText(msg_layer_, "", 40, 0xffffff);
    if (msg_layer_ == glyph_message_layer_) HomeGlyph();
    return true;
}

bool LuaEngine::TagRuby(const std::string &tag, TagAttrs &m) {
    if (!compositor_ || msg_layer_.empty()) return false;
    auto& page=msg_text_[msg_layer_];
    if (!page.ruby_active) {
        page.ruby_active=true; page.ruby_start=page.text.size(); page.ruby_text=m["text"];
    }
    return true;
}

bool LuaEngine::TagRubyEnd(const std::string &tag, TagAttrs &m) {
    if (!compositor_ || msg_layer_.empty()) return false;
    auto& page=msg_text_[msg_layer_];
    if (page.ruby_active) {
        page.ruby_active=false;
        page.ruby.push_back({page.ruby_start,page.text.size()-page.ruby_start,page.ruby_text});
        DispatchTag("print",{{"data",""}});
    }
    return true;
}

bool LuaEngine::TagPrint(const std::string &tag, TagAttrs &m) {
    if (!compositor_ || msg_layer_.empty()) return false;
    auto& page = msg_text_[msg_layer_];
    auto& text = page.text;
    const size_t span_start = text.size();
    text += m["data"];
    const auto st_it = font_stack_.find(msg_layer_);
    const bool has_inline = st_it != font_stack_.end() && !st_it->second.empty();
    if (has_inline && text.size() > span_start) {
        const auto &base = st_it->second.front();
        const auto &cur = font_of_[msg_layer_];
        TextSpan span;
        span.start = span_start;
        span.length = text.size() - span_start;
        const auto cur_face = cur.find("face");
        const auto base_face = base.find("face");
        if (cur_face != cur.end() &&
            (base_face == base.end() || cur_face->second != base_face->second)) {
            span.face = ResolvePackPath(cur_face->second);
        }
        if (const auto sz = cur.find("size"); sz != cur.end()) {
            const float v = static_cast<float>(std::atof(sz->second.c_str()));
            if (v > 0) span.size = v;
        }
        if (const auto ol = cur.find("outline"); ol != cur.end())
            span.outline = std::atoi(ol->second.c_str());
        if (const auto sh = cur.find("shadow"); sh != cur.end())
            span.shadow = std::atoi(sh->second.c_str());
        if (const auto col = cur.find("color"); col != cur.end()) {
            const auto bcol = base.find("color");
            if (bcol == base.end() || col->second != bcol->second) {
                span.has_color = true;
                span.color = static_cast<uint32_t>(
                    strtoul(col->second.c_str(), nullptr, 16));
            }
        }
        page.spans.push_back(std::move(span));
    }
    if (page.ruby_active) return true;
    // A layer's explicit style wins over declared game defaults. When an
    // inline `[font]` override is active, render the base layer with the
    // enclosing font while applying `page.spans` to the inline ranges.
    const auto fo = font_of_.find(msg_layer_);
    std::map<std::string, std::string> fr = font_defaults_;
    if (has_inline) {
        for (const auto& kv : st_it->second.front()) fr[kv.first] = kv.second;
    } else if (fo != font_of_.end()) {
        for (const auto& kv : fo->second) fr[kv.first] = kv.second;
    } else {
        const auto& visible = msg_layer_.find("name") != std::string::npos ? font_name_ : font_main_;
        for (const auto& kv : visible) fr.emplace(kv);
    }
    const float size =
        fr.count("size") ? std::atof(fr.at("size").c_str()) : 40.f;
    if (fr.count("face")) {
        const std::string resolved = ResolvePackPath(fr.at("face"));
        if (IsTtfFontPath(resolved))
            compositor_->LoadFont(resolved);
    }
    uint32_t color = 0xFFFFFF;
    if (fr.count("color"))
        color = static_cast<uint32_t>(
            strtoul(fr.at("color").c_str(), nullptr, 16));
    float wrap = 0;
    std::string wrap_src = "none";
    {
        const float stage_w = std::max(1280.0f, static_cast<float>(compositor_->StageWidth()));
        const float max_wrap = std::max(2000.0f, stage_w * 2.0f);
        const float default_wrap = std::floor(stage_w * (850.0f / 1280.0f));
        auto we = fr.find("width");
        if (we != fr.end()) { wrap = std::atof(we->second.c_str()); wrap_src = "rect"; }
        if (wrap <= 10 || wrap > std::max(max_wrap, 4096.0f)) {
            // The per-layer rect may be missing for the message body
            // layer; fall back to a stage-scaled message-window line width so
            // long lines wrap inside the window instead of spilling to
            // the right edge (~850 on 1280, ~2550 on 3840).
            wrap = default_wrap; wrap_src = "default";
        }
        Log(kLogInfo, "print: layer=" + msg_layer_ + " wrap=" +
                          std::to_string((int)wrap) + "(" + wrap_src + ") size=" +
                          std::to_string((int)size));
    }
    compositor_->SetText(
            msg_layer_, text, size, color, wrap, fr, page.ruby, page.spans);
    if (msg_layer_ == glyph_message_layer_) HomeGlyph();
    return true;
}

bool LuaEngine::TagRt(const std::string &tag, TagAttrs &m) {
    if (!compositor_ || msg_layer_.empty()) return false;
    auto& text = msg_text_[msg_layer_].text;
    if (m["omitblankline"] != "1" || (!text.empty() && text.back() != '\n')) text += '\n';
    return true;
}

bool LuaEngine::TagLink(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    link_active_ = true;
    link_enabled_ = true;
    link_file_ = m.count("file") ? m["file"] : std::string();
    link_label_ = m.count("label") ? m["label"] : std::string();
    return true;
}

bool LuaEngine::TagLinkEnd(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    link_active_ = false;
    return true;
}

bool LuaEngine::TagLinkDisable(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    link_enabled_ = false;
    return true;
}

bool LuaEngine::TagLinkEnable(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    link_enabled_ = true;
    return true;
}

// Native host dialog (framework tag_dialog): message-only alert, yes/no
// confirm (varname), or text input (textfield). The host fills
// text/accepted; we write the result variables back.
bool LuaEngine::TagDialog(const std::string &tag, TagAttrs &m) {
    if (!compositor_) return false;
    DialogRequest req;
    req.title = m.count("title") ? m["title"] : std::string();
    req.message = m.count("message") ? m["message"] : std::string();
    req.textfield = m.count("textfield") ? m["textfield"] : std::string();
    req.textfieldsize = m.count("textfieldsize")
                            ? std::atoi(m["textfieldsize"].c_str()) : 0;
    req.has_input = !req.textfield.empty();
    const std::string varname = m.count("varname") ? m["varname"] : std::string();
    req.has_result = !varname.empty();
    if (dialog_handler_) dialog_handler_(req);
    else Log(kLogWarn, "dialog: no host handler; treating as dismissed");
    if (!req.textfield.empty()) vars_[req.textfield] = req.text;
    if (!varname.empty()) vars_[varname] = req.accepted ? "1" : "0";
    Log(kLogInfo, "dialog: kind=" +
                      std::string(req.has_input ? "input"
                                                : (req.has_result ? "confirm" : "alert")) +
                      " accepted=" + (req.accepted ? "1" : "0") +
                      " len=" + std::to_string(req.text.size()));
    return true;
}

} // namespace artc
