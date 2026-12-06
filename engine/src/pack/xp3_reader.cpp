#include "pack/xp3_reader.h"
#include "util/byteutil.h"
#include "util/encoding.h"

#include <zlib.h>
#include <cstdio>
#include <cstring>
#if !defined(_WIN32)
#include <fcntl.h>
#include <unistd.h>
#endif

namespace artc {
namespace {

constexpr uint8_t kXp3Sig[11] = {
    'X', 'P', '3', '\r', '\n', ' ', '\n', 0x1a, 0x8b, 0x67, 0x01
};

uint16_t Rd16(const uint8_t *p) {
    return static_cast<uint16_t>(p[0]) |
           static_cast<uint16_t>(static_cast<uint16_t>(p[1]) << 8);
}

uint32_t Rd32(const uint8_t *p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

uint64_t Rd64(const uint8_t *p) {
    return static_cast<uint64_t>(Rd32(p)) |
           (static_cast<uint64_t>(Rd32(p + 4)) << 32);
}

std::string Utf16LeToUtf8(const uint8_t *bytes, size_t char_count) {
    std::string out;
    out.reserve(char_count * 3);
    size_t i = 0;
    while (i < char_count) {
        uint32_t cp = Rd16(bytes + i * 2);
        ++i;
        if (cp >= 0xD800 && cp <= 0xDBFF && i < char_count) {
            const uint32_t lo = Rd16(bytes + i * 2);
            if (lo >= 0xDC00 && lo <= 0xDFFF) {
                cp = 0x10000 + (((cp - 0xD800) << 10) | (lo - 0xDC00));
                ++i;
            }
        }
        if (cp < 0x80) {
            out.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }
    return out;
}

} // namespace

Xp3Reader::~Xp3Reader() { Close(); }

void Xp3Reader::Close() {
#if !defined(_WIN32)
    if (fd_ >= 0) {
        ::close(fd_);
        fd_ = -1;
    }
#endif
    entries_.clear();
    index_.clear();
}

bool Xp3Reader::ReadAt(uint64_t offset, void *buf, size_t len) const {
    if (len == 0) return true;
#if !defined(_WIN32)
    if (fd_ < 0) return false;
    auto *p = static_cast<uint8_t *>(buf);
    size_t done = 0;
    while (done < len) {
        const ssize_t n = ::pread(fd_, p + done, len - done,
                                  static_cast<off_t>(offset + done));
        if (n <= 0) return false;
        done += static_cast<size_t>(n);
    }
    return true;
#else
    FILE *fp = std::fopen(path_.c_str(), "rb");
    if (!fp) return false;
    if (_fseeki64(fp, static_cast<long long>(offset), SEEK_SET) != 0) {
        std::fclose(fp);
        return false;
    }
    const size_t got = std::fread(buf, 1, len, fp);
    std::fclose(fp);
    return got == len;
#endif
}

bool Xp3Reader::Open(const std::string &path) {
#if defined(_WIN32)
    return OpenFd(path, -1);
#else
    const int fd = ::open(path.c_str(), O_RDONLY);
    if (fd < 0) return false;
    return OpenFd(path, fd);
#endif
}

bool Xp3Reader::OpenFd(const std::string &path, int fd) {
    Close();
    path_ = path;
#if !defined(_WIN32)
    fd_ = fd;
#else
    (void)fd;
#endif

    uint8_t head[32]{};
    if (!ReadAt(0, head, 19) || std::memcmp(head, kXp3Sig, 11) != 0) {
        Close();
        return false;
    }

    uint64_t idx_off = Rd64(head + 11);
    // XP3 v2 header redirect: offset 11 == 0x17 followed by minor version (u32),
    // continue flag 0x80 (u8), info size (u64), real index offset (u64).
    if (idx_off == 0x17) {
        if (!ReadAt(19, head, 21)) {
            Close();
            return false;
        }
        if (head[4] != 0x80) {
            Close();
            return false;
        }
        idx_off = Rd64(head + 13);
    }

    // Index loop: an index table may also start with 0x80 redirect.
    for (int hop = 0; hop < 4; ++hop) {
        uint8_t flag = 0;
        if (!ReadAt(idx_off, &flag, 1)) {
            Close();
            return false;
        }
        if (flag != 0x80) break;
        uint8_t redir[16]{};
        if (!ReadAt(idx_off + 1, redir, 16)) {
            Close();
            return false;
        }
        idx_off = Rd64(redir + 8);
    }

    uint8_t idx_hdr[17]{};
    if (!ReadAt(idx_off, idx_hdr, 1)) {
        Close();
        return false;
    }
    const uint8_t idx_mode = idx_hdr[0] & 0x07;
    std::vector<uint8_t> table;
    if (idx_mode == 0) {
        if (!ReadAt(idx_off + 1, idx_hdr + 1, 8)) {
            Close();
            return false;
        }
        const uint64_t raw_sz = Rd64(idx_hdr + 1);
        if (raw_sz == 0 || raw_sz > 128ULL * 1024 * 1024) {
            Close();
            return false;
        }
        table.resize(static_cast<size_t>(raw_sz));
        if (!ReadAt(idx_off + 9, table.data(), table.size())) {
            Close();
            return false;
        }
    } else if (idx_mode == 1) {
        if (!ReadAt(idx_off + 1, idx_hdr + 1, 16)) {
            Close();
            return false;
        }
        const uint64_t comp_sz = Rd64(idx_hdr + 1);
        const uint64_t uncomp_sz = Rd64(idx_hdr + 9);
        if (comp_sz == 0 || uncomp_sz == 0 ||
            comp_sz > 64ULL * 1024 * 1024 || uncomp_sz > 256ULL * 1024 * 1024) {
            Close();
            return false;
        }
        std::vector<uint8_t> comp(static_cast<size_t>(comp_sz));
        if (!ReadAt(idx_off + 17, comp.data(), comp.size())) {
            Close();
            return false;
        }
        table.resize(static_cast<size_t>(uncomp_sz));
        uLongf dst_len = static_cast<uLongf>(table.size());
        if (uncompress(table.data(), &dst_len, comp.data(),
                       static_cast<uLong>(comp.size())) != Z_OK ||
            dst_len != table.size()) {
            Close();
            return false;
        }
    } else {
        Close();
        return false;
    }

    size_t pos = 0;
    while (pos + 12 <= table.size()) {
        const uint8_t *ck = table.data() + pos;
        const uint64_t csz = Rd64(ck + 4);
        pos += 12;
        if (csz > table.size() - pos) break;
        if (std::memcmp(ck, "File", 4) == 0) {
            Xp3Entry entry;
            bool has_info = false;
            size_t sp = 0;
            while (sp + 12 <= csz) {
                const uint8_t *sck = table.data() + pos + sp;
                const uint64_t ssz = Rd64(sck + 4);
                sp += 12;
                if (ssz > csz - sp) break;
                const uint8_t *sb = table.data() + pos + sp;
                if (std::memcmp(sck, "info", 4) == 0 && ssz >= 22) {
                    entry.flags = Rd32(sb);
                    entry.orig_size = Rd64(sb + 4);
                    entry.arc_size = Rd64(sb + 12);
                    const uint16_t nlen = Rd16(sb + 20);
                    if (22ULL + static_cast<uint64_t>(nlen) * 2 <= ssz) {
                        entry.name = Utf16LeToUtf8(sb + 22, nlen);
                        has_info = !entry.name.empty();
                    }
                } else if (std::memcmp(sck, "segm", 4) == 0) {
                    for (uint64_t off = 0; off + 28 <= ssz; off += 28) {
                        Xp3Segment seg;
                        seg.flags = Rd32(sb + off);
                        seg.offset = Rd64(sb + off + 4);
                        seg.orig_size = Rd64(sb + off + 12);
                        seg.arc_size = Rd64(sb + off + 20);
                        entry.segments.push_back(seg);
                    }
                } else if (std::memcmp(sck, "adlr", 4) == 0 && ssz >= 4) {
                    entry.adler32 = Rd32(sb);
                }
                sp += static_cast<size_t>(ssz);
            }
            if (has_info && !entry.segments.empty()) {
                // Later record in XP3 overrides an earlier record of the same name.
                index_[NormalizeLookupKey(entry.name)] = entries_.size();
                entries_.push_back(std::move(entry));
            }
        }
        pos += static_cast<size_t>(csz);
    }

    if (entries_.empty()) {
        Close();
        return false;
    }
    return true;
}

bool Xp3Reader::Find(const std::string &name, Xp3Entry &out) const {
    const std::string want = NormalizeLookupKey(name);
    const auto it = index_.find(want);
    if (it != index_.end()) {
        out = entries_[it->second];
        return true;
    }
    std::string utf8;
    if (ShiftJisToUtf8(name, utf8)) {
        const std::string want2 = NormalizeLookupKey(utf8);
        if (want2 != want) {
            const auto it2 = index_.find(want2);
            if (it2 != index_.end()) {
                out = entries_[it2->second];
                return true;
            }
        }
    }
    return false;
}

bool Xp3Reader::Read(const Xp3Entry &e, std::vector<uint8_t> &out) const {
    if (e.orig_size > 512ULL * 1024 * 1024) return false;
    out.resize(static_cast<size_t>(e.orig_size));
    size_t written = 0;
    for (const Xp3Segment &seg : e.segments) {
        if (seg.orig_size > e.orig_size - written) {
            out.clear();
            return false;
        }
        const uint32_t mode = seg.flags & 0x07;
        if (mode == 0) {
            if (seg.arc_size != seg.orig_size ||
                !ReadAt(seg.offset, out.data() + written,
                        static_cast<size_t>(seg.orig_size))) {
                out.clear();
                return false;
            }
        } else if (mode == 1) {
            if (seg.arc_size == 0 || seg.arc_size > 512ULL * 1024 * 1024) {
                out.clear();
                return false;
            }
            std::vector<uint8_t> comp(static_cast<size_t>(seg.arc_size));
            if (!ReadAt(seg.offset, comp.data(), comp.size())) {
                out.clear();
                return false;
            }
            uLongf dst_len = static_cast<uLongf>(seg.orig_size);
            if (uncompress(out.data() + written, &dst_len, comp.data(),
                           static_cast<uLong>(comp.size())) != Z_OK ||
                dst_len != seg.orig_size) {
                out.clear();
                return false;
            }
        } else {
            out.clear();
            return false;
        }
        written += static_cast<size_t>(seg.orig_size);
    }
    return written == out.size();
}

bool Xp3Reader::Read(const std::string &name, std::vector<uint8_t> &out) const {
    Xp3Entry e;
    if (!Find(name, e)) return false;
    return Read(e, out);
}

} // namespace artc
