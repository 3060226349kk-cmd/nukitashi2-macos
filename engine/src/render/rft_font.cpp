#include "render/rft_font.h"
#include "pack/pack_manager.h"
#include "render/stb_image.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <sstream>

namespace artc {
namespace {

uint32_t ReadU32LE(const uint8_t *p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

std::string LowerSlash(std::string s) {
    for (char &c : s) {
        if (c == '\\') c = '/';
        else c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return s;
}

bool EndsWith(const std::string &s, const std::string &suffix) {
    return s.size() >= suffix.size() &&
           s.compare(s.size() - suffix.size(), suffix.size(), suffix) == 0;
}

} // namespace

bool RftFont::Load(std::vector<uint8_t> bytes, int nominal_size) {
    valid_ = false;
    color32_ = false;
    table_entries_ = 0;
    nominal_size_ = nominal_size;
    data_.clear();

    if (bytes.size() < 12 || std::memcmp(bytes.data(), "rft3", 4) != 0)
        return false;

    const uint32_t meta_off = ReadU32LE(bytes.data() + 4);
    const uint32_t meta_sz = ReadU32LE(bytes.data() + 8);
    if (meta_off < 12 || meta_off > bytes.size() ||
        meta_sz > bytes.size() - meta_off)
        return false;

    table_entries_ = (meta_off - 12) / 8;
    if (table_entries_ == 0) return false;

    const std::string meta(reinterpret_cast<const char *>(bytes.data() + meta_off),
                           meta_sz);
    std::istringstream iss(meta);
    std::string line;
    while (std::getline(iss, line)) {
        const auto eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string key = line.substr(0, eq);
        std::string val = line.substr(eq + 1);
        auto trim = [](std::string &s) {
            while (!s.empty() && std::isspace(static_cast<unsigned char>(s.front())))
                s.erase(s.begin());
            while (!s.empty() && std::isspace(static_cast<unsigned char>(s.back())))
                s.pop_back();
        };
        trim(key);
        trim(val);
        if (key == "COLOR_32") color32_ = (std::atoi(val.c_str()) != 0);
    }

    data_ = std::move(bytes);
    valid_ = true;
    return true;
}

bool RftFont::LookupEntry(uint32_t cp, uint32_t &offset, uint32_t &size) const {
    if (!valid_) return false;
    uint32_t idx = 0;
    if (cp >= 0x0021 && cp < 0xD800) {
        idx = cp - 0x0021;
    } else if (cp >= 0xE000 && cp < 0xFFFF) {
        idx = (cp - 0x0021) - 0x0800;
    } else {
        return false;
    }
    if (idx >= table_entries_) return false;
    const size_t pos = 12 + static_cast<size_t>(idx) * 8;
    offset = ReadU32LE(data_.data() + pos);
    size = ReadU32LE(data_.data() + pos + 4);
    if (offset == 0 || size == 0 || offset > data_.size() ||
        size > data_.size() - offset)
        return false;
    return true;
}

bool RftFont::HasGlyph(uint32_t cp) const {
    uint32_t off = 0, sz = 0;
    return LookupEntry(cp, off, sz);
}

bool RftFont::DecodeGlyph(uint32_t cp, std::vector<uint8_t> &out_pixels,
                          int &w, int &h, bool &is_rgba) const {
    uint32_t off = 0, sz = 0;
    if (!LookupEntry(cp, off, sz)) return false;

    int gw = 0, gh = 0, comp = 0;
    const int req_comp = color32_ ? 4 : 0;
    uint8_t *decoded = stbi_load_from_memory(
        data_.data() + off, static_cast<int>(sz), &gw, &gh, &comp, req_comp);
    if (!decoded || gw <= 0 || gh <= 0) {
        if (decoded) stbi_image_free(decoded);
        return false;
    }

    w = gw;
    h = gh;
    if (color32_ || comp >= 3) {
        if (req_comp == 4) {
            out_pixels.assign(decoded, decoded + static_cast<size_t>(gw) * gh * 4);
            stbi_image_free(decoded);
        } else {
            stbi_image_free(decoded);
            decoded = stbi_load_from_memory(
                data_.data() + off, static_cast<int>(sz), &gw, &gh, &comp, 4);
            if (!decoded) return false;
            out_pixels.assign(decoded, decoded + static_cast<size_t>(gw) * gh * 4);
            stbi_image_free(decoded);
        }
        is_rgba = true;
    } else if (comp == 1) {
        out_pixels.assign(decoded, decoded + static_cast<size_t>(gw) * gh);
        stbi_image_free(decoded);
        is_rgba = false;
    } else { // comp == 2 (gray + alpha)
        out_pixels.resize(static_cast<size_t>(gw) * gh);
        for (size_t i = 0; i < out_pixels.size(); ++i)
            out_pixels[i] = static_cast<uint8_t>(
                (static_cast<unsigned>(decoded[i * 2]) * decoded[i * 2 + 1]) / 255u);
        stbi_image_free(decoded);
        is_rgba = false;
    }
    return true;
}

std::string RftFont::ResolvePackPath(const PackManager &packs,
                                     const std::string &face,
                                     int requested_size,
                                     int *matched_size) {
    if (face.empty()) return {};
    const std::string low = LowerSlash(face);
    if (EndsWith(low, ".rft")) {
        if (packs.Exists(face)) {
            if (matched_size) *matched_size = requested_size;
            return face;
        }
        return {};
    }
    if (EndsWith(low, ".ttf") || EndsWith(low, ".otf") || EndsWith(low, ".ttc"))
        return {};

    if (requested_size > 0) {
        const std::string exact = face + "_" + std::to_string(requested_size) + ".rft";
        if (packs.Exists(exact)) {
            if (matched_size) *matched_size = requested_size;
            return exact;
        }
    }

    const std::string prefix = low + "_";
    std::string best_path;
    int best_size = 0;
    int best_diff = std::numeric_limits<int>::max();

    auto consider = [&](const std::string &name) {
        const std::string ln = LowerSlash(name);
        if (ln.size() <= prefix.size() + 4) return;
        if (ln.compare(0, prefix.size(), prefix) != 0) return;
        if (!EndsWith(ln, ".rft")) return;
        const std::string num = ln.substr(prefix.size(), ln.size() - prefix.size() - 4);
        if (num.empty()) return;
        for (char c : num)
            if (!std::isdigit(static_cast<unsigned char>(c))) return;
        const int sz = std::atoi(num.c_str());
        if (sz <= 0) return;
        const int diff = requested_size > 0 ? std::abs(sz - requested_size) : sz;
        if (best_path.empty() || diff < best_diff ||
            (diff == best_diff && sz > best_size)) {
            best_diff = diff;
            best_size = sz;
            best_path = name;
        }
    };

    for (const auto &xp3 : packs.Xp3Overlays())
        for (const auto &e : xp3->Entries()) consider(e.name);
    for (const auto &pack : packs.Packs())
        for (const auto &e : pack->Entries()) consider(e.name);

    if (!best_path.empty() && matched_size) *matched_size = best_size;
    return best_path;
}

} // namespace artc
