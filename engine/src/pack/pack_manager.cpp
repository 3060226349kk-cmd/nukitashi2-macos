#include "pack/pack_manager.h"
#include "log/logger.h"

#include <cctype>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <algorithm>
#include <set>
#if !defined(_WIN32)
#include <unistd.h>
#endif

namespace artc {
namespace {

namespace fs = std::filesystem;

std::string LowerAscii(std::string s) {
    for (char &c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
}

fs::path LoosePath(const std::string& base, std::string name) {
    std::replace(name.begin(),name.end(),'\\','/');
    const auto relative=fs::path(name).lexically_normal();
    if(base.empty() || relative.empty() || relative.is_absolute()) return {};
    if(LowerAscii(relative.begin()->string())=="macos-port") return {};
    for(const auto& part:relative) if(part=="..") return {};
    return fs::path(base).parent_path()/relative;
}

bool EndsWithNoCase(const std::string &s, const std::string &suffix) {
    const std::string ls = LowerAscii(s), lsf = LowerAscii(suffix);
    return ls.size() >= lsf.size() &&
           ls.compare(ls.size() - lsf.size(), lsf.size(), lsf) == 0;
}

} // namespace

bool PackManager::OpenChain(const std::string &base_path,
                            const std::vector<uint8_t> &key) {
    return OpenChain(base_path, key, {});
}

bool PackManager::OpenChain(const std::string &base_path,
                            const std::vector<uint8_t> &key,
                            const FileProvider &provider) {
    packs_.clear();
    xp3_overlays_.clear();
    base_path_ = base_path;
    provider_ = provider;
    auto base = std::make_unique<Pf8Reader>();
    const int base_fd = provider_.openRead ? provider_.openRead(base_path) : -1;
    const bool opened = base_fd >= 0 ? base->OpenFd(base_path, base_fd, key)
                                     : (!provider_.openRead && base->Open(base_path, key));
    if (!opened) return false;
    packs_.push_back(std::move(base));

    // Patch volumes are `<base>.000`..`<base>.999`. Games such as Amakano 3 place
    // character E-mote volumes at `.090`..`.097` with large gaps (e.g. `.001`..`.059`
    // absent). Check existence first when using the local filesystem so missing
    // indices cost no open() syscalls unless the file exists.
    for (uint32_t idx = 0; idx < 1000; ++idx) {
        char suffix[16];
        std::snprintf(suffix, sizeof(suffix), ".%03u", idx);
        const std::string patch_path = base_path + suffix;
        if (!provider_.openRead) {
            std::error_code ec;
            if (!fs::is_regular_file(patch_path, ec)) continue;
        }
        auto patch = std::make_unique<Pf8Reader>();
        const int patch_fd = provider_.openRead ? provider_.openRead(patch_path) : -1;
        const bool ok = patch_fd >= 0 ? patch->OpenFd(patch_path, patch_fd, key)
                                      : (!provider_.openRead && patch->Open(patch_path, key));
        if (!ok) continue;
        packs_.push_back(std::move(patch));
    }

    // Discover sibling Kirikiri XP3 localization overlays in the exact mount
    // order used by Can/need localization DLLs: `<stem>_chs.xp3` (plus any other
    // `*_chs.xp3`), then `video.xp3`, then `patch.xp3` (highest priority last).
    const fs::path parent = fs::path(base_path).parent_path();
    const std::string stem = fs::path(base_path).stem().string();
    std::vector<std::string> xp3_candidates;
    std::set<std::string> seen;
    auto push_candidate = [&](const fs::path &p) {
        if (p.empty()) return;
        const std::string s = p.string();
        if (seen.insert(LowerAscii(s)).second) xp3_candidates.push_back(s);
    };

    if (!parent.empty()) {
        if (!stem.empty()) push_candidate(parent / (stem + "_chs.xp3"));
        if (!provider_.openRead) {
            std::error_code ec;
            std::vector<fs::path> extra_chs;
            for (const auto &entry : fs::directory_iterator(parent, ec)) {
                if (ec || !entry.is_regular_file(ec)) continue;
                const std::string fn = entry.path().filename().string();
                if (EndsWithNoCase(fn, "_chs.xp3")) extra_chs.push_back(entry.path());
            }
            std::sort(extra_chs.begin(), extra_chs.end());
            for (const auto &p : extra_chs) push_candidate(p);
        }
        push_candidate(parent / "video.xp3");
        push_candidate(parent / "patch.xp3");
    }

    for (const std::string &cand : xp3_candidates) {
        if (provider_.openRead) {
            const int fd = provider_.openRead(cand);
            if (fd < 0) continue;
            auto xp3 = std::make_unique<Xp3Reader>();
            if (xp3->OpenFd(cand, fd)) {
                Log(kLogInfo, "pack: mounted XP3 overlay " + cand + " (" +
                                  std::to_string(xp3->FileCount()) + " entries)");
                xp3_overlays_.push_back(std::move(xp3));
            }
        } else {
            std::error_code ec;
            if (!fs::is_regular_file(cand, ec)) continue;
            AddXp3Overlay(cand);
        }
    }

    return true;
}

bool PackManager::AddXp3Overlay(const std::string &xp3_path) {
    auto xp3 = std::make_unique<Xp3Reader>();
    if (!xp3->Open(xp3_path)) return false;
    Log(kLogInfo, "pack: mounted XP3 overlay " + xp3_path + " (" +
                      std::to_string(xp3->FileCount()) + " entries)");
    xp3_overlays_.push_back(std::move(xp3));
    return true;
}

bool PackManager::Read(const std::string &name, std::vector<uint8_t> &out) const {
    // Highest priority: XP3 localization/patch overlays (later overlay wins).
    for (auto it = xp3_overlays_.rbegin(); it != xp3_overlays_.rend(); ++it) {
        if ((*it)->Read(name, out)) return true;
    }
    // Next: PFS patch volumes (.999 .. .000 -> base .pfs).
    for (auto it = packs_.rbegin(); it != packs_.rend(); ++it) {
        if ((*it)->Read(name, out)) return true;
    }
    // Fallback: loose sidecar files beside the PFS (e.g. movie/*.wmv).
    const auto path = LoosePath(base_path_, name);
    if (path.empty()) return false;
    if (provider_.read) return provider_.read(path.string(), out);
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    if (!input) return false;
    const auto size = input.tellg();
    if (size < 0 || static_cast<uint64_t>(size) > 0x7fffffff) return false;
    std::vector<uint8_t> bytes(static_cast<size_t>(size));
    input.seekg(0);
    if (size && !input.read(reinterpret_cast<char *>(bytes.data()), size)) return false;
    out = std::move(bytes);
    return true;
}

bool PackManager::Exists(const std::string &name) const {
    Xp3Entry xe;
    for (auto it = xp3_overlays_.rbegin(); it != xp3_overlays_.rend(); ++it) {
        if ((*it)->Find(name, xe)) return true;
    }
    Pf8Entry e;
    for (auto it = packs_.rbegin(); it != packs_.rend(); ++it) {
        if ((*it)->Find(name, e)) return true;
    }
    const auto path = LoosePath(base_path_, name);
    std::error_code error;
    if (provider_.openRead) {
        const int fd = provider_.openRead(path.string());
        if (fd < 0) return false;
#if !defined(_WIN32)
        ::close(fd);
#endif
        return true;
    }
    return !path.empty() && fs::is_regular_file(path, error);
}

std::string PackManager::FindFont() const {
    std::string fallback;
    for (auto it = xp3_overlays_.rbegin(); it != xp3_overlays_.rend(); ++it) {
        for (const Xp3Entry &e : (*it)->Entries()) {
            const size_t dot = e.name.rfind('.');
            if (dot == std::string::npos) continue;
            const std::string ext = LowerAscii(e.name.substr(dot));
            if (ext != ".ttf" && ext != ".otf") continue;
            const std::string ln = LowerAscii(e.name);
            if (ln.find("font/") != std::string::npos ||
                ln.find("font\\") != std::string::npos) {
                return e.name;
            }
            if (fallback.empty()) fallback = e.name;
        }
    }
    for (auto it = packs_.rbegin(); it != packs_.rend(); ++it) {
        for (const Pf8Entry &e : (*it)->Entries()) {
            const size_t dot = e.name.rfind('.');
            if (dot == std::string::npos) continue;
            const std::string ext = LowerAscii(e.name.substr(dot));
            if (ext != ".ttf" && ext != ".otf") continue;
            const std::string ln = LowerAscii(e.name);
            if (ln.find("font/") != std::string::npos ||
                ln.find("font\\") != std::string::npos) {
                return e.name; // preferred: pack font directory
            }
            if (fallback.empty()) fallback = e.name;
        }
    }
    return fallback;
}

} // namespace artc
