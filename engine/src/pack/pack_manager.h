// pack_manager.h — multi-pack resolution over a base .pfs, patch chain (.000..999),
// and optional XP3 localization overlays (*_chs.xp3, video.xp3, patch.xp3).
#pragma once
#include "pack/pf8_reader.h"
#include "pack/xp3_reader.h"

#include <memory>
#include <functional>
#include <string>
#include <vector>

namespace artc {

class PackManager {
public:
    struct FileProvider {
        // Return an owned, seekable read-only descriptor, or -1.
        std::function<int(const std::string &)> openRead;
        // Return direct child names for a logical directory.
        std::function<bool(const std::string &, std::vector<std::string> &)> list;
        // Read a loose sidecar file. Packed entries do not use this callback.
        std::function<bool(const std::string &, std::vector<uint8_t> &)> read;
    };
    // `base_path` is the main pack; patch packs `base_path.000`..`base_path.999`
    // and sibling XP3 overlays (`<stem>_chs.xp3`, `video.xp3`, `patch.xp3`) are
    // opened while they exist.
    bool OpenChain(const std::string &base_path, const std::vector<uint8_t> &key);
    bool OpenChain(const std::string &base_path, const std::vector<uint8_t> &key,
                   const FileProvider &provider);

    // Explicitly mount an additional XP3 overlay on top of the current chain.
    bool AddXp3Overlay(const std::string &xp3_path);

    // Resolve a name across the chain (XP3 overlays -> patch packs -> base -> loose).
    bool Read(const std::string &name, std::vector<uint8_t> &out) const;
    bool Exists(const std::string &name) const;

    // First TTF/OTF in the chain (prefers entries under font/); "" when none.
    std::string FindFont() const;

    const std::vector<std::unique_ptr<Pf8Reader>> &Packs() const { return packs_; }
    const std::vector<std::unique_ptr<Xp3Reader>> &Xp3Overlays() const { return xp3_overlays_; }
    // Base pack path passed to OpenChain (the primary .pfs / chain base).
    const std::string &PackPath() const { return base_path_; }

private:
    std::vector<std::unique_ptr<Pf8Reader>> packs_;
    std::vector<std::unique_ptr<Xp3Reader>> xp3_overlays_;
    std::string base_path_;
    FileProvider provider_;
};

} // namespace artc
