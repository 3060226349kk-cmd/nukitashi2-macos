#include "render/glyph_atlas.h"
// Single TU instantiating the stb_truetype implementation: glyph_atlas is
// compiled for every target (the cache itself is GL-free and regression-
// tested without a context), so the rasterizer follows it here.
#define STB_TRUETYPE_IMPLEMENTATION
#include "render/stb_truetype.h"

#include <algorithm>
#include <cmath>

namespace artc {

void GlyphAtlas::Invalidate() {
    cache_.clear();
    pages_.clear();
}

void GlyphAtlas::NewPage() {
    pages_.emplace_back();
    pages_.back().pixels.assign(
        static_cast<size_t>(Page::kWidth) * Page::kHeight * 4, 0);
}

const GlyphAtlas::Entry *GlyphAtlas::Lookup(const stbtt_fontinfo *info,
                                             const Key &key) {
    const auto cached = cache_.find(key);
    if (cached != cache_.end()) {
        ++hits_;
        return &cached->second;
    }

    // ---- rasterize + composite (behavior-identical to the former per-SetText
    // cell build; each glyph occupies its own padded cell so overlapping
    // outlines and kerning never reveal neighbouring letters) ----
    int gw = 0, gh = 0, xoff = 0, yoff = 0;
    uint8_t *bmp = stbtt_GetGlyphBitmap(info, key.scale, key.scale, key.glyph,
                                        &gw, &gh, &xoff, &yoff);
    const Entry *entry = LookupBitmap(key, bmp, gw, gh, xoff, yoff, false);
    stbtt_FreeBitmap(bmp, nullptr);
    return entry;
}

const GlyphAtlas::Entry *GlyphAtlas::LookupBitmap(const Key &key,
                                                   const uint8_t *bitmap,
                                                   int gw, int gh, int xoff,
                                                   int yoff, bool is_rgba) {
    const auto cached = cache_.find(key);
    if (cached != cache_.end()) {
        ++hits_;
        return &cached->second;
    }
    ++misses_;

    const int pad = is_rgba ? 0 : std::clamp(key.outline, 0, 16);
    const int shadow = is_rgba ? 0 : std::clamp(key.shadow, 0, 16);
    const int mw = gw + 2 * pad, mh = gh + 2 * pad;
    const int cw = mw + shadow, ch = mh + shadow;
    if (cw + 2 > Page::kWidth || ch + 2 > Page::kHeight) {
        return nullptr; // legacy degenerate-width failure
    }
    std::vector<uint8_t> pixels(static_cast<size_t>(cw) * ch * 4, 0);
    if (is_rgba) {
        if (bitmap && gw > 0 && gh > 0) {
            std::copy_n(bitmap, static_cast<size_t>(gw) * gh * 4, pixels.data());
        }
    } else {
        std::vector<uint8_t> cov(static_cast<size_t>(cw) * ch, 0);
        if (bitmap && gw > 0 && gh > 0) {
            for (int y = 0; y < gh; ++y)
                for (int x = 0; x < gw; ++x)
                    cov[static_cast<size_t>(y + pad) * cw + (x + pad)] =
                        bitmap[y * gw + x];
        }
        std::vector<uint8_t> dilated;
        if (pad > 0) {
            dilated.assign(static_cast<size_t>(cw) * ch, 0);
            for (int y = 0; y < mh; ++y) {
                for (int x = 0; x < mw; ++x) {
                    uint8_t border = 0;
                    for (int oy = -pad; oy <= pad; ++oy) {
                        const int yy = y + oy;
                        if (yy < 0 || yy >= mh) continue;
                        for (int ox = -pad; ox <= pad; ++ox) {
                            const int xx = x + ox;
                            if (xx >= 0 && xx < mw && ox * ox + oy * oy <= pad * pad) {
                                border = std::max(
                                    border, cov[static_cast<size_t>(yy) * cw + xx]);
                            }
                        }
                    }
                    dilated[static_cast<size_t>(y) * cw + x] = border;
                }
            }
        }
        if (shadow > 0) {
            const uint8_t sr = static_cast<uint8_t>((key.shadow_color >> 16) & 255);
            const uint8_t sg = static_cast<uint8_t>((key.shadow_color >> 8) & 255);
            const uint8_t sb = static_cast<uint8_t>(key.shadow_color & 255);
            const auto &src_cov = (pad > 0) ? dilated : cov;
            for (int y = 0; y < mh; ++y) {
                for (int x = 0; x < mw; ++x) {
                    const uint8_t sc = src_cov[static_cast<size_t>(y) * cw + x];
                    if (sc == 0) continue;
                    const size_t dst =
                        (static_cast<size_t>(y + shadow) * cw + (x + shadow)) * 4;
                    pixels[dst + 0] = sr;
                    pixels[dst + 1] = sg;
                    pixels[dst + 2] = sb;
                    pixels[dst + 3] = sc;
                }
            }
        }
        const float fr = static_cast<float>((key.color >> 16) & 255);
        const float fg = static_cast<float>((key.color >> 8) & 255);
        const float fb = static_cast<float>(key.color & 255);
        const float or_c = static_cast<float>((key.outline_color >> 16) & 255);
        const float og_c = static_cast<float>((key.outline_color >> 8) & 255);
        const float ob_c = static_cast<float>(key.outline_color & 255);
        for (int y = 0; y < mh; ++y) {
            for (int x = 0; x < mw; ++x) {
                const size_t off = static_cast<size_t>(y) * cw + x;
                const float fill = cov[off] / 255.0f;
                const uint8_t border = (pad > 0) ? dilated[off] : 0;
                const float edge = (border / 255.0f) * (1.0f - fill);
                const float src_a = fill + edge;
                if (src_a <= 0.0f) continue;
                const float src_pm_r = fr * fill + or_c * edge;
                const float src_pm_g = fg * fill + og_c * edge;
                const float src_pm_b = fb * fill + ob_c * edge;

                const size_t px_off = off * 4;
                const float dst_a = pixels[px_off + 3] / 255.0f;
                const float inv_src_a = 1.0f - src_a;
                const float out_a = src_a + dst_a * inv_src_a;
                if (out_a <= 0.0f) continue;
                const float out_pm_r = src_pm_r + pixels[px_off + 0] * dst_a * inv_src_a;
                const float out_pm_g = src_pm_g + pixels[px_off + 1] * dst_a * inv_src_a;
                const float out_pm_b = src_pm_b + pixels[px_off + 2] * dst_a * inv_src_a;
                pixels[px_off + 0] = static_cast<uint8_t>(
                    std::clamp<long>(std::lround(out_pm_r / out_a), 0, 255));
                pixels[px_off + 1] = static_cast<uint8_t>(
                    std::clamp<long>(std::lround(out_pm_g / out_a), 0, 255));
                pixels[px_off + 2] = static_cast<uint8_t>(
                    std::clamp<long>(std::lround(out_pm_b / out_a), 0, 255));
                pixels[px_off + 3] = static_cast<uint8_t>(
                    std::clamp<long>(std::lround(out_a * 255.0f), 0, 255));
            }
        }
    }

    // ---- pack into the last page (row wrap → next page → watermark eviction)
    if (pages_.empty()) NewPage();
    if (pages_.back().cursor_x + cw + 1 > Page::kWidth) { // wrap to a new row
        pages_.back().cursor_x = 1;
        pages_.back().cursor_y += pages_.back().row_h + 2;
        pages_.back().row_h = 0;
    }
    if (pages_.back().cursor_y + ch + 1 > Page::kHeight) { // page full
        if (pages_.size() >= kMaxPages) {
            Invalidate(); // watermark: drop everything, rebuild from here
            reset_ = true;
            NewPage();
        } else {
            NewPage();
        }
    }
    Page &page = pages_.back();
    const int x = page.cursor_x, y = page.cursor_y;
    for (int row = 0; row < ch; ++row)
        std::copy_n(pixels.data() + static_cast<size_t>(row) * cw * 4,
                    static_cast<size_t>(cw) * 4,
                    page.pixels.data() +
                        (static_cast<size_t>(y + row) * Page::kWidth + x) * 4);
    page.cursor_x = x + cw + 2;
    page.row_h = std::max(page.row_h, ch);
    ++page.generation;

    Entry e;
    e.page = pages_.size() - 1;
    e.u0 = float(x) / Page::kWidth;
    e.u1 = float(x + cw) / Page::kWidth;
    e.v0 = float(y) / Page::kHeight;
    e.v1 = float(y + ch) / Page::kHeight;
    e.w = cw;
    e.h = ch;
    e.xoff = xoff;
    e.yoff = yoff;
    return &cache_.emplace(key, e).first->second;
}

} // namespace artc
