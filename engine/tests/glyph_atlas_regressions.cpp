// glyph_atlas_regressions.cpp — persistent glyph raster cache behavior.
//
// Uses the synthetic rectangle-glyph font fixture (tests/data/rectangle.ttf,
// see generate_font.py): 'A' is a solid 600×700 box, so coverage and pixel
// placement are exactly predictable. No commercial font data.

#include "render/glyph_atlas.h"
#include "stb_truetype.h"

#include <cstdint>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

#ifndef ARTC_TEST_DATA
#define ARTC_TEST_DATA "data"
#endif

namespace {
int g_failures = 0;
void Check(bool ok, const std::string &what) {
    if (!ok) {
        ++g_failures;
        std::cerr << "FAIL: " << what << "\n";
    }
}
} // namespace

int main() {
    std::ifstream file(std::string(ARTC_TEST_DATA) + "/rectangle.ttf",
                       std::ios::binary);
    Check(bool(file), "open synthetic font");
    if (!file) return 1;
    std::vector<unsigned char> font{std::istreambuf_iterator<char>(file), {}};

    stbtt_fontinfo info;
    const int offset = stbtt_GetFontOffsetForIndex(font.data(), 0);
    Check(offset >= 0, "font offset");
    if (offset < 0 || !stbtt_InitFont(&info, font.data(), offset)) {
        std::cerr << "FAIL: stbtt_InitFont\n";
        return 1;
    }
    const int glyph_a = stbtt_FindGlyphIndex(&info, 'A');
    Check(glyph_a > 0, "glyph index for 'A'");

    // Key.scale is the stbtt font-unit → pixel scale (what SetText gets from
    // stbtt_ScaleForMappingEmToPixels), not the point size.
    const float s32 = stbtt_ScaleForMappingEmToPixels(&info, 32.0f);
    const float s48 = stbtt_ScaleForMappingEmToPixels(&info, 48.0f);

    artc::GlyphAtlas atlas;

    // ---- miss then hit: the same key resolves the same entry, no re-raster ----
    const size_t m0 = atlas.Misses(), h0 = atlas.Hits();
    const artc::GlyphAtlas::Entry *e1 =
        atlas.Lookup(&info, {glyph_a, s32, 0, 0xffffff, 0});
    Check(e1 != nullptr, "first lookup places a cell");
    if (!e1) return 1;
    Check(atlas.Misses() == m0 + 1, "first lookup is a miss");
    const artc::GlyphAtlas::Entry *e1b =
        atlas.Lookup(&info, {glyph_a, s32, 0, 0xffffff, 0});
    Check(e1b == e1, "repeat lookup returns the same entry");
    Check(atlas.Hits() == h0 + 1, "repeat lookup is a hit");
    Check(atlas.Misses() == m0 + 1, "repeat lookup adds no miss");
    Check(e1->w > 0 && e1->h > 0, "'A' cell has extent");

    // ---- the cell actually contains coverage: solid rectangle → an opaque
    // pixel near the cell interior ----
    {
        const auto &page = atlas.Pages()[e1->page];
        const int px = static_cast<int>(e1->u0 * artc::GlyphAtlas::Page::kWidth);
        const int py = static_cast<int>(e1->v0 * artc::GlyphAtlas::Page::kHeight);
        size_t opaque = 0;
        for (int y = 0; y < e1->h; ++y)
            for (int x = 0; x < e1->w; ++x) {
                const size_t off =
                    (static_cast<size_t>(py + y) * artc::GlyphAtlas::Page::kWidth +
                     px + x) * 4;
                if (page.pixels[off + 3] > 250) ++opaque;
            }
        Check(opaque > 0, "cell pixels carry coverage");
    }

    // ---- style variations are distinct cache keys ----
    const artc::GlyphAtlas::Entry *outline =
        atlas.Lookup(&info, {glyph_a, s32, 2, 0xffffff, 0x000000});
    Check(outline != nullptr && outline != e1, "outline variant is a new cell");
    Check(outline->w == e1->w + 4 && outline->h == e1->h + 4,
          "outline padding widens the cell");
    const artc::GlyphAtlas::Entry *bigger =
        atlas.Lookup(&info, {glyph_a, s48, 0, 0xffffff, 0});
    Check(bigger != e1 && bigger->w > e1->w, "scale variant is a new, larger cell");
    const artc::GlyphAtlas::Entry *recolor =
        atlas.Lookup(&info, {glyph_a, s32, 0, 0xff0000, 0});
    Check(recolor != e1, "color variant is a new cell");

    // ---- cells on the same page do not overlap ----
    auto disjoint = [](const artc::GlyphAtlas::Entry *a,
                      const artc::GlyphAtlas::Entry *b) {
        return a->u1 <= b->u0 || b->u1 <= a->u0 || a->v1 <= b->v0 ||
               b->v1 <= a->v0;
    };
    Check(disjoint(e1, outline) && disjoint(e1, recolor) && disjoint(outline, recolor),
          "packed cells are pairwise disjoint");

    // ---- page generation advances on placement only ----
    const uint64_t gen = atlas.Pages()[e1->page].generation;
    atlas.Lookup(&info, {glyph_a, s32, 0, 0xffffff, 0}); // hit
    Check(atlas.Pages()[e1->page].generation == gen, "hit does not touch the page");
    atlas.Lookup(&info, {glyph_a, s32, 1, 0xffffff, 0}); // new placement
    Check(atlas.Pages()[e1->page].generation == gen + 1,
          "placement bumps the page generation");

    // ---- invalidate drops everything; the next lookup re-rasterizes ----
    atlas.Invalidate();
    Check(atlas.Pages().empty(), "invalidate clears pages");
    Check(atlas.Lookup(&info, {glyph_a, s32, 0, 0xffffff, 0}) != nullptr,
          "lookup after invalidate re-places");
    Check(atlas.Misses() == m0 + 6, "post-invalidate lookup is a miss");
    Check(!atlas.WasReset(), "manual invalidate is not an eviction");

    // ---- shadow + shadow_color expand cell by +shadow and composite at (+shadow, +shadow) ----
    {
        artc::GlyphAtlas shadow_atlas;
        artc::GlyphAtlas::Key base_key;
        base_key.glyph = glyph_a;
        base_key.scale = s32;
        base_key.outline = 0;
        base_key.color = 0xffffff;
        base_key.outline_color = 0;
        base_key.shadow = 0;
        base_key.shadow_color = 0;

        artc::GlyphAtlas::Key shadow_key = base_key;
        shadow_key.shadow = 2;
        shadow_key.shadow_color = 0x112233;

        const artc::GlyphAtlas::Entry *plain = shadow_atlas.Lookup(&info, base_key);
        const artc::GlyphAtlas::Entry *shadowed = shadow_atlas.Lookup(&info, shadow_key);
        Check(plain != nullptr && shadowed != nullptr, "plain and shadowed glyph lookups succeed");
        if (plain && shadowed) {
            Check(shadowed != plain, "shadow=2 caches separately from shadow=0");
            Check(shadow_atlas.Lookup(&info, shadow_key) == shadowed,
                  "repeat shadow lookup hits cached cell");
            artc::GlyphAtlas::Key alt_color_key = shadow_key;
            alt_color_key.shadow_color = 0x445566;
            Check(shadow_atlas.Lookup(&info, alt_color_key) != shadowed,
                  "distinct shadow_color caches separately");
            Check(shadowed->w == plain->w + 2 && shadowed->h == plain->h + 2,
                  "shadow=2 expands glyph cell dimensions by +2");

            const auto &spage = shadow_atlas.Pages()[shadowed->page];
            const int spx = static_cast<int>(shadowed->u0 * artc::GlyphAtlas::Page::kWidth + 0.5f);
            const int spy = static_cast<int>(shadowed->v0 * artc::GlyphAtlas::Page::kHeight + 0.5f);
            const auto spixel = [&](int cx, int cy, int ch) -> uint8_t {
                const size_t off =
                    (static_cast<size_t>(spy + cy) * artc::GlyphAtlas::Page::kWidth + (spx + cx)) * 4;
                return spage.pixels[off + ch];
            };
            const int mid_x = plain->w / 2;
            const int mid_y = plain->h / 2;
            Check(spixel(mid_x, mid_y, 0) == 0xff &&
                  spixel(mid_x, mid_y, 1) == 0xff &&
                  spixel(mid_x, mid_y, 2) == 0xff &&
                  spixel(mid_x, mid_y, 3) > 250,
                  "shadowed glyph preserves main fill pixels");
            Check(spixel(plain->w, plain->h, 3) > 0 &&
                  spixel(plain->w, plain->h, 0) == 0x11 &&
                  spixel(plain->w, plain->h, 1) == 0x22 &&
                  spixel(plain->w, plain->h, 2) == 0x33,
                  "shadowed glyph writes shadow_color at (+shadow, +shadow) bottom-right offset");
        }

        const std::vector<uint8_t> bmp(16, 255);
        artc::GlyphAtlas::Key bmp_plain_key;
        bmp_plain_key.glyph = 9001;
        bmp_plain_key.scale = 4.0f;
        bmp_plain_key.color = 0xffffff;
        bmp_plain_key.face_id = 1;
        artc::GlyphAtlas::Key bmp_shadow_key = bmp_plain_key;
        bmp_shadow_key.shadow = 2;
        bmp_shadow_key.shadow_color = 0x112233;

        const artc::GlyphAtlas::Entry *bp =
            shadow_atlas.LookupBitmap(bmp_plain_key, bmp.data(), 4, 4, 0, 0, false);
        const artc::GlyphAtlas::Entry *bs =
            shadow_atlas.LookupBitmap(bmp_shadow_key, bmp.data(), 4, 4, 0, 0, false);
        Check(bp != nullptr && bs != nullptr && bs != bp,
              "bitmap shadow=2 caches separately from shadow=0");
        if (bp && bs) {
            Check(bp->w == 4 && bp->h == 4 && bs->w == 6 && bs->h == 6,
                  "bitmap shadow=2 expands 4x4 cell to 6x6");
            const auto &bpage = shadow_atlas.Pages()[bs->page];
            const int bpx = static_cast<int>(bs->u0 * artc::GlyphAtlas::Page::kWidth + 0.5f);
            const int bpy = static_cast<int>(bs->v0 * artc::GlyphAtlas::Page::kHeight + 0.5f);
            const auto bpixel = [&](int cx, int cy, int ch) -> uint8_t {
                const size_t off =
                    (static_cast<size_t>(bpy + cy) * artc::GlyphAtlas::Page::kWidth + (bpx + cx)) * 4;
                return bpage.pixels[off + ch];
            };
            Check(bpixel(2, 2, 0) == 0xff && bpixel(2, 2, 1) == 0xff &&
                  bpixel(2, 2, 2) == 0xff && bpixel(2, 2, 3) == 255,
                  "bitmap main fill stays opaque above overlapping shadow");
            Check(bpixel(5, 5, 0) == 0x11 && bpixel(5, 5, 1) == 0x22 &&
                  bpixel(5, 5, 2) == 0x33 && bpixel(5, 5, 3) == 255 &&
                  bpixel(5, 0, 3) == 0 && bpixel(0, 5, 3) == 0,
                  "bitmap shadow writes shadow_color only at (+shadow, +shadow) offset");
        }
    }

    if (g_failures == 0) std::cout << "glyph_atlas_regressions: ok\n";
    return g_failures == 0 ? 0 : 1;
}
