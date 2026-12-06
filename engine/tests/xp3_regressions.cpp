// xp3_regressions.cpp — synthetic regression tests for Xp3Reader and
// PackManager (.000..999 patch chain + XP3 localization overlay precedence).

#include "pack/pack_manager.h"
#include "pack/pf8_reader.h"
#include "pack/sha1.h"
#include "pack/xp3_reader.h"

#include <zlib.h>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <utility>
#include <vector>

namespace fs = std::filesystem;

namespace {

int g_failures = 0;

void Check(bool ok, const std::string &msg) {
    if (!ok) {
        ++g_failures;
        std::cerr << "FAIL: " << msg << "\n";
    }
}

void Put16(std::vector<uint8_t> &b, uint16_t v) {
    b.push_back(static_cast<uint8_t>(v & 0xFF));
    b.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
}

void Put32(std::vector<uint8_t> &b, uint32_t v) {
    for (int i = 0; i < 4; ++i) b.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFF));
}

void Put64(std::vector<uint8_t> &b, uint64_t v) {
    for (int i = 0; i < 8; ++i) b.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFF));
}

void WritePf8(const fs::path &path,
              const std::vector<std::pair<std::string, std::string>> &files,
              char ver = '8') {
    std::vector<uint8_t> records;
    std::vector<size_t> patch_offsets;
    for (const auto &kv : files) {
        Put32(records, static_cast<uint32_t>(kv.first.size()));
        records.insert(records.end(), kv.first.begin(), kv.first.end());
        Put32(records, 0);
        patch_offsets.push_back(records.size());
        Put32(records, 0);
        Put32(records, static_cast<uint32_t>(kv.second.size()));
    }
    const uint32_t idx_size = static_cast<uint32_t>(4 + records.size());
    uint32_t cur_off = 7 + idx_size;
    for (size_t i = 0; i < files.size(); ++i) {
        const uint32_t off = files[i].second.empty() ? 0 : cur_off;
        for (int b = 0; b < 4; ++b)
            records[patch_offsets[i] + b] = static_cast<uint8_t>((off >> (b * 8)) & 0xFF);
        cur_off += static_cast<uint32_t>(files[i].second.size());
    }

    std::vector<uint8_t> hashed;
    Put32(hashed, static_cast<uint32_t>(files.size()));
    hashed.insert(hashed.end(), records.begin(), records.end());
    uint8_t key[20]{};
    if (ver == '8') artc::Sha1(hashed.data(), hashed.size(), key);

    std::vector<uint8_t> out = {'p', 'f', static_cast<uint8_t>(ver)};
    Put32(out, idx_size);
    out.insert(out.end(), hashed.begin(), hashed.end());
    for (const auto &kv : files) {
        for (size_t i = 0; i < kv.second.size(); ++i) {
            uint8_t byte = static_cast<uint8_t>(kv.second[i]);
            if (ver == '8') byte ^= key[i % 20];
            out.push_back(byte);
        }
    }
    std::ofstream f(path, std::ios::binary);
    f.write(reinterpret_cast<const char *>(out.data()), static_cast<std::streamsize>(out.size()));
}

struct Xp3Spec {
    std::string name;
    std::string content;
    bool compress = false;
};

void WriteXp3(const fs::path &path, const std::vector<Xp3Spec> &specs) {
    static constexpr uint8_t kSig[11] = {
        'X', 'P', '3', '\r', '\n', ' ', '\n', 0x1a, 0x8b, 0x67, 0x01
    };
    std::vector<uint8_t> archive(kSig, kSig + 11);
    Put64(archive, 0); // placeholder for index offset

    std::vector<uint8_t> index_raw;
    for (const auto &sp : specs) {
        const uint64_t data_off = archive.size();
        std::vector<uint8_t> stored;
        if (sp.compress) {
            uLongf bound = compressBound(static_cast<uLong>(sp.content.size()));
            stored.resize(bound);
            compress2(stored.data(), &bound,
                      reinterpret_cast<const Bytef *>(sp.content.data()),
                      static_cast<uLong>(sp.content.size()), Z_BEST_COMPRESSION);
            stored.resize(bound);
        } else {
            stored.assign(sp.content.begin(), sp.content.end());
        }
        archive.insert(archive.end(), stored.begin(), stored.end());

        // Build File chunk: info + segm + adlr
        std::vector<uint8_t> info_body;
        Put32(info_body, 0);
        Put64(info_body, sp.content.size());
        Put64(info_body, stored.size());
        Put16(info_body, static_cast<uint16_t>(sp.name.size()));
        for (unsigned char c : sp.name) Put16(info_body, c); // ASCII UTF-16LE

        std::vector<uint8_t> segm_body;
        Put32(segm_body, sp.compress ? 1u : 0u);
        Put64(segm_body, data_off);
        Put64(segm_body, sp.content.size());
        Put64(segm_body, stored.size());

        std::vector<uint8_t> adlr_body;
        const uint32_t ad = adler32(1L, reinterpret_cast<const Bytef *>(sp.content.data()),
                                    static_cast<uInt>(sp.content.size()));
        Put32(adlr_body, ad);

        std::vector<uint8_t> file_body;
        auto append_chunk = [](std::vector<uint8_t> &dst, const char tag[4],
                               const std::vector<uint8_t> &body) {
            dst.insert(dst.end(), tag, tag + 4);
            Put64(dst, body.size());
            dst.insert(dst.end(), body.begin(), body.end());
        };
        append_chunk(file_body, "info", info_body);
        append_chunk(file_body, "segm", segm_body);
        append_chunk(file_body, "adlr", adlr_body);
        append_chunk(index_raw, "File", file_body);
    }

    const uint64_t idx_off = archive.size();
    for (int i = 0; i < 8; ++i)
        archive[11 + i] = static_cast<uint8_t>((idx_off >> (i * 8)) & 0xFF);

    uLongf comp_idx_len = compressBound(static_cast<uLong>(index_raw.size()));
    std::vector<uint8_t> comp_idx(comp_idx_len);
    compress2(comp_idx.data(), &comp_idx_len, index_raw.data(),
              static_cast<uLong>(index_raw.size()), Z_BEST_COMPRESSION);
    comp_idx.resize(comp_idx_len);

    archive.push_back(1); // zlib-compressed index
    Put64(archive, comp_idx.size());
    Put64(archive, index_raw.size());
    archive.insert(archive.end(), comp_idx.begin(), comp_idx.end());

    std::ofstream f(path, std::ios::binary);
    f.write(reinterpret_cast<const char *>(archive.data()),
            static_cast<std::streamsize>(archive.size()));
}

} // namespace

int main() {
    const fs::path tmp = fs::temp_directory_path() / "artc_xp3_regression_tmp";
    std::error_code ec;
    fs::remove_all(tmp, ec);
    fs::create_directories(tmp, ec);

    // 1. Standalone Xp3Reader: raw + zlib segments + case/slash lookup
    const fs::path xp3_file = tmp / "Game_chs.xp3";
    WriteXp3(xp3_file, {
        {"font/SourceHanSansSC-Medium.otf", "OTTO_FAKE_CHS_FONT", true},
        {"system/init.lua", "return 'chs_init_4k'", true},
        {"image/bg/bg01.jpg", "RAW_JPEG_4K", false},
    });

    {
        artc::Xp3Reader r;
        Check(r.Open(xp3_file.string()), "Xp3Reader::Open succeeds");
        Check(r.FileCount() == 3, "Xp3Reader entry count == 3");
        std::vector<uint8_t> buf;
        Check(r.Read("SYSTEM\\INIT.LUA", buf), "case & backslash insensitive XP3 lookup");
        Check(std::string(buf.begin(), buf.end()) == "return 'chs_init_4k'",
              "zlib XP3 segment decompressed");
        Check(r.Read("image/bg/bg01.jpg", buf) &&
                  std::string(buf.begin(), buf.end()) == "RAW_JPEG_4K",
              "raw XP3 segment read");
    }

    // 2. PackManager chain: base .pfs + .060 (pf6) + .095 (pf8 > 64!) + Game_chs.xp3 + patch.xp3
    WritePf8(tmp / "Game.pfs", {
        {"font\\orig.ttf", "ORIG_FONT"},
        {"system\\init.lua", "return 'jp_orig'"},
        {"image\\fg\\say_1.psb", "OLD_PSB"},
    }, '8');
    WritePf8(tmp / "Game.pfs.060", {
        {"sound\\vo\\v01.ogg", "PF6_CLEAR_OGG"},
    }, '6');
    WritePf8(tmp / "Game.pfs.095", {
        {"image\\fg\\say_1.psb", "NEW_PSB_095"},
    }, '8');
    WriteXp3(tmp / "patch.xp3", {
        {"system/hotfix.lua", "HOTFIX_OK", true},
    });

    {
        artc::PackManager pm;
        Check(pm.OpenChain((tmp / "Game.pfs").string(), {}), "PackManager::OpenChain");
        Check(pm.Packs().size() == 3, "loaded base + .060 + .095 (>63)");
        Check(pm.Xp3Overlays().size() == 2, "mounted Game_chs.xp3 + patch.xp3");

        std::vector<uint8_t> out;
        Check(pm.Read("image/fg/say_1.psb", out) &&
                  std::string(out.begin(), out.end()) == "NEW_PSB_095",
              ".095 volume overrides base .pfs");
        Check(pm.Read("sound/vo/v01.ogg", out) &&
                  std::string(out.begin(), out.end()) == "PF6_CLEAR_OGG",
              ".060 PF6 volume readable");
        Check(pm.Read("system/init.lua", out) &&
                  std::string(out.begin(), out.end()) == "return 'chs_init_4k'",
              "XP3 localization overlay overrides base .pfs");
        Check(pm.Read("system/hotfix.lua", out) &&
                  std::string(out.begin(), out.end()) == "HOTFIX_OK",
              "patch.xp3 mounted at top priority");
        Check(pm.FindFont() == "font/SourceHanSansSC-Medium.otf",
              "FindFont prefers XP3 overlay font");
    }

    fs::remove_all(tmp, ec);
    if (g_failures == 0) std::cout << "xp3_regressions: ok\n";
    return g_failures == 0 ? 0 : 1;
}
