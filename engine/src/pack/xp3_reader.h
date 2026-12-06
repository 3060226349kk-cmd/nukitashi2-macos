// xp3_reader.h — read-only Kirikiri XP3 v1/v2 container reader.
//
// Supports unencrypted XP3 archives (raw segments flag=0 and zlib-compressed
// segments flag=1), including the 0x80 index-continue header redirect.
// Designed for zero-copy, thread-safe positional reads (`pread`) of Chinese
// localization overlay archives (such as Amakano3_chs.xp3 / video.xp3 / patch.xp3)
// without unpacking multi-gigabyte containers to disk.
#pragma once

#include <cstdint>
#include <string>
#include <unordered_map>
#include <vector>

namespace artc {

struct Xp3Segment {
    uint32_t flags = 0;        // bit 0..2: 0 = raw, 1 = zlib compressed
    uint64_t offset = 0;       // byte offset in archive
    uint64_t orig_size = 0;    // uncompressed segment size
    uint64_t arc_size = 0;     // stored segment size in archive
};

struct Xp3Entry {
    std::string name;          // UTF-8 path (converted from UTF-16LE info chunk)
    uint32_t flags = 0;        // info protection flags (0 = unencrypted)
    uint64_t orig_size = 0;
    uint64_t arc_size = 0;
    uint32_t adler32 = 0;
    std::vector<Xp3Segment> segments;
};

class Xp3Reader {
public:
    ~Xp3Reader();
    Xp3Reader() = default;
    Xp3Reader(const Xp3Reader &) = delete;
    Xp3Reader &operator=(const Xp3Reader &) = delete;

    bool Open(const std::string &path);
    bool OpenFd(const std::string &path, int fd);

    const std::vector<Xp3Entry> &Entries() const { return entries_; }
    uint32_t FileCount() const { return static_cast<uint32_t>(entries_.size()); }
    const std::string &Path() const { return path_; }

    bool Find(const std::string &name, Xp3Entry &out) const;
    bool Read(const Xp3Entry &e, std::vector<uint8_t> &out) const;
    bool Read(const std::string &name, std::vector<uint8_t> &out) const;

private:
    bool ReadAt(uint64_t offset, void *buf, size_t len) const;
    void Close();

    std::string path_;
    std::vector<Xp3Entry> entries_;
    std::unordered_map<std::string, size_t> index_;
#if !defined(_WIN32)
    int fd_ = -1;
#endif
};

} // namespace artc
