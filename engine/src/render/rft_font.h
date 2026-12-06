// rft_font.h — Artemis Engine RFT3 bitmap/raster font reader (GL-free).
//
// Official Artemis gaiji fonts (e.g. font/gaiji_40.rft) use the "rft3" layout:
//   - 12-byte header: "rft3", uint32 meta_offset, uint32 meta_size
//   - BMP codepoint table at [12, meta_offset): 63,454 entries of {offset, size}
//     covering U+0021..U+D7FF (index = cp - 0x21) and U+E000..U+FFFE
//     (index = cp - 0x21 - 0x800).
//   - [FONT] INI metadata block at [meta_offset, meta_offset + meta_size)
//     declaring COLOR_32 = 0 (8-bit coverage PNG) or 1 (32-bit RGBA PNG).
//   - Embedded PNG payloads referenced by the table.
#pragma once
#include <cstdint>
#include <string>
#include <vector>

namespace artc {

class PackManager;

class RftFont {
public:
    bool Load(std::vector<uint8_t> bytes, int nominal_size = 0);
    bool Valid() const { return valid_; }
    bool IsColor32() const { return color32_; }
    int NominalSize() const { return nominal_size_; }

    bool HasGlyph(uint32_t cp) const;
    // Decode a codepoint's embedded PNG.
    // On success: if is_rgba is false, out_pixels holds w*h 8-bit coverage bytes;
    // if is_rgba is true, out_pixels holds w*h*4 RGBA bytes.
    bool DecodeGlyph(uint32_t cp, std::vector<uint8_t> &out_pixels,
                     int &w, int &h, bool &is_rgba) const;

    // Resolve a script font face like "font/gaiji" + size 40 to an actual
    // pack entry such as "font/gaiji_40.rft" (falling back to the closest
    // available "<face>_<N>.rft" when the exact size isn't present).
    static std::string ResolvePackPath(const PackManager &packs,
                                       const std::string &face,
                                       int requested_size,
                                       int *matched_size = nullptr);

private:
    bool LookupEntry(uint32_t cp, uint32_t &offset, uint32_t &size) const;

    std::vector<uint8_t> data_;
    uint32_t table_entries_ = 0;
    bool color32_ = false;
    int nominal_size_ = 0;
    bool valid_ = false;
};

} // namespace artc
