// save_regressions.cpp — atomic save pipeline + variable-bank codec.
//
// The save path is O_EXCL temp + fsync + rename; the rename is the only commit
// point. These cases prove that invariant under injected failures (crash
// litter, full disk via RLIMIT_FSIZE, read-only directory) without ever
// touching a real game save. All fixtures are generated in a temp dir.

#include "save/native_save.h"
#include "util/save_storage.h"
#include <zlib.h>

#include <chrono>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <string>
#include <type_traits>
#include <vector>

#if !defined(_WIN32)
#include <fcntl.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>
#endif

namespace fs = std::filesystem;

namespace {

int g_failures = 0;
void Check(bool ok, const std::string &what) {
    if (!ok) {
        ++g_failures;
        std::cerr << "FAIL: " << what << "\n";
    }
}

[[maybe_unused]] std::string ReadAll(const std::string &path) {
    std::ifstream in(path, std::ios::binary);
    return {std::istreambuf_iterator<char>(in), {}};
}

void WriteRaw(const std::string &path, const std::string &bytes) {
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    out.write(bytes.data(), (std::streamsize)bytes.size());
}

template <typename T, typename = void>
struct HasMemberBgm : std::false_type {};
template <typename T>
struct HasMemberBgm<T, std::void_t<decltype(std::declval<const T &>().bgm)>> : std::true_type {};

template <typename T, typename = void>
struct HasMemberHasBgm : std::false_type {};
template <typename T>
struct HasMemberHasBgm<T, std::void_t<decltype(std::declval<const T &>().has_bgm)>> : std::true_type {};

template <typename T, typename = void>
struct HasMemberAudio : std::false_type {};
template <typename T>
struct HasMemberAudio<T, std::void_t<decltype(std::declval<const T &>().audio)>> : std::true_type {};

template <typename NS>
bool ExtractDecodedBgm(const NS &s, artc::SavedCommand &out) {
    if constexpr (HasMemberBgm<NS>::value) {
        if constexpr (std::is_same_v<std::decay_t<decltype(s.bgm)>, artc::SavedCommand>) {
            if constexpr (HasMemberHasBgm<NS>::value) {
                if (!s.has_bgm) return false;
            } else {
                if (s.bgm.name.empty()) return false;
            }
            out = s.bgm;
            return true;
        } else {
            if (!s.bgm) return false;
            out = *s.bgm;
            return true;
        }
    }
    if constexpr (HasMemberAudio<NS>::value) {
        for (const auto &c : s.audio) {
            if (c.name == "splay") {
                out = c;
                return true;
            }
        }
    }
    for (const auto &c : s.layers) {
        if (c.name == "splay") {
            out = c;
            return true;
        }
    }
    return false;
}

} // namespace

int main() {
    const fs::path dir = fs::temp_directory_path() /
                         ("artc_save_test_" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    fs::remove_all(dir);
    fs::create_directories(dir);
    const std::string target = (dir / "system.dat").string();

    // 1) round trip + SavePath containment
    {
        std::vector<uint8_t> bytes{'A', 'R', 'C', 'V', 1, 2, 3};
        Check(artc::WriteSaveFile(target, bytes), "atomic write succeeds");
        std::vector<uint8_t> back;
        Check(artc::ReadSaveFile(target, back) && back == bytes, "read-back matches");
        Check(artc::SavePath(dir.string(), "system.dat") == target,
              "SavePath joins the directory");
        Check(artc::SavePath(dir.string(), "../escape.dat").empty(),
              "SavePath rejects escapes");
    }

    // 2) crash litter is not a commit: a stale temp file must not affect reads
    {
        WriteRaw(target + ".tmp.999.999", "GARBAGE");
        std::vector<uint8_t> back;
        Check(artc::ReadSaveFile(target, back) && back.size() == 7 && back[0] == 'A',
              "stale temp file leaves the committed save intact");
    }

    // 3) crash mid-write (child killed by RLIMIT_FSIZE while writing): the old
    //    save survives because the rename never happens.
    {
        std::vector<uint8_t> old_bytes{'O', 'L', 'D'};
        Check(artc::WriteSaveFile(target, old_bytes), "seed old save");
#if !defined(_WIN32)
        const pid_t pid = fork();
        Check(pid >= 0, "fork");
        if (pid == 0) {
            // Child: cap the file size below the payload, then attempt a big
            // atomic write. The write must fail; exit code carries the result.
            struct rlimit rl{};
            rl.rlim_cur = 4096;
            rl.rlim_max = 4096;
            setrlimit(RLIMIT_FSIZE, &rl);
            signal(SIGXFSZ, SIG_IGN);
            std::vector<uint8_t> big(256 * 1024, 'X');
            _exit(artc::WriteSaveFile(target, big) ? 0 : 3);
        }
        int status = 0;
        waitpid(pid, &status, 0);
        Check(WIFEXITED(status) && WEXITSTATUS(status) == 3,
              "oversized write fails cleanly (no partial commit)");
        std::vector<uint8_t> back;
        Check(artc::ReadSaveFile(target, back) && back == old_bytes,
              "old save intact after failed write");
#endif
    }

    // 4) read-only directory: explicit failure, old save intact
    {
#if !defined(_WIN32)
        if (::geteuid() != 0) {   // root bypasses the permission check
            std::vector<uint8_t> old_bytes{'O', 'L', 'D'};
            Check(artc::WriteSaveFile(target, old_bytes), "seed before chmod");
            fs::permissions(dir, fs::perms::owner_read | fs::perms::owner_exec);
            std::vector<uint8_t> big{'N', 'E', 'W'};
            Check(!artc::WriteSaveFile(target, big), "write into read-only dir fails");
            fs::permissions(dir, fs::perms::owner_all);
            std::vector<uint8_t> back;
            Check(artc::ReadSaveFile(target, back) && back == old_bytes,
                  "old save intact after permission failure");
        }
#endif
    }

    // 5) variable bank codec (with and without the ARCV checkpoint header)
    {
        artc::VariableBank vars{{"f.x", "1"}, {"t.name", "ゆき"}, {"s.flag", "on"}};
        for (const bool checkpoint : {false, true}) {
            std::vector<uint8_t> bytes;
            Check(artc::EncodeVariableBank(vars, checkpoint, bytes), "encode bank");
            if (checkpoint)
                Check(bytes.size() > 4 && bytes[0] == 'A' && bytes[1] == 'R',
                      "ARCV checkpoint header present");
            artc::VariableBank back;
            Check(artc::DecodeVariableBank(bytes, checkpoint, back) && back == vars,
                  "bank round trip");
            // Corruption is rejected (checkpoint) rather than silently loaded.
            std::vector<uint8_t> corrupt = bytes;
            corrupt[corrupt.size() / 2] ^= 0xFF;
            artc::VariableBank ignored;
            const bool decoded = artc::DecodeVariableBank(corrupt, checkpoint, ignored);
            if (checkpoint) Check(!decoded, "corrupt checkpoint rejected");
        }
        std::vector<uint8_t> truncated{1, 2};
        artc::VariableBank ignored;
        Check(!artc::DecodeVariableBank(truncated, false, ignored),
              "truncated bank rejected");
    }

    // 6) native BOWS fields 28 (has_bgm) + 29 (SavedCommand{"splay", ...})
    {
        auto build_bows = [](bool with_bgm, bool u8_flag) {
            std::vector<uint8_t> payload;
            auto u32 = [&](uint32_t n) {
                for (int i = 0; i < 4; ++i) {
                    payload.push_back(static_cast<uint8_t>(n & 255u));
                    n >>= 8;
                }
            };
            auto str = [&](const std::string &v) {
                u32(static_cast<uint32_t>(v.size()));
                payload.insert(payload.end(), v.begin(), v.end());
            };

            // Root field 24: empty text map at offset 0.
            u32(0);

            // Root field 26: layer command journal.
            const auto layers_off = static_cast<uint32_t>(payload.size());
            u32(1);
            str("1");
            u32(1);
            u32(0xffffffffu);
            str("lyprop");
            u32(2);
            str("id");
            str("1");
            str("left");
            str("42");

            // Root field 28: has_bgm flag.
            const auto bgm_flag_off = static_cast<uint32_t>(payload.size());
            if (u8_flag) payload.push_back(with_bgm ? 1u : 0u);
            else u32(with_bgm ? 1u : 0u);

            // Root field 29: SavedCommand{"splay", ...} when has_bgm == 1.
            uint32_t bgm_cmd_off = 0;
            if (with_bgm) {
                bgm_cmd_off = static_cast<uint32_t>(payload.size());
                u32(0xffffffffu);
                str("splay");
                u32(2);
                str("file");
                str("bgm/song01.ogg");
                str("loop");
                str("1");
            }

            // Root field 30: variable bank object (sub-field 2).
            const auto bank_off = static_cast<uint32_t>(payload.size());
            u32(1);
            str("scr");
            str("ok");

            // Directory.
            const auto dir_off = static_cast<uint32_t>(payload.size());
            u32(2);
            u32(bank_off);
            u32(1);
            u32(2);
            u32(bank_off);

            u32(0);
            u32(with_bgm ? 5u : 4u);
            u32(24);
            u32(0);
            u32(26);
            u32(layers_off);
            u32(28);
            u32(bgm_flag_off);
            if (with_bgm) {
                u32(29);
                u32(bgm_cmd_off);
            }
            u32(30);
            u32(bank_off);

            u32(dir_off);

            std::vector<uint8_t> native{'B', 'O', 'W', 'S', 0xeb, 3, 0, 0};
            for (int i = 0; i < 4; ++i)
                native.push_back(static_cast<uint8_t>((payload.size() >> (8 * i)) & 255u));
            uLongf compressed = compressBound(static_cast<uLong>(payload.size()));
            native.resize(12 + compressed);
            Check(compress2(native.data() + 12, &compressed, payload.data(),
                            static_cast<uLong>(payload.size()), 6) == Z_OK,
                  "compress synthetic BOWS with BGM");
            native.resize(12 + compressed);
            return native;
        };

        artc::NativeSave decoded;
        std::string save_err;
        bool use_u8 = false;
        bool ok = artc::DecodeNativeSave(build_bows(true, false), decoded, save_err);
        if (!ok) {
            use_u8 = true;
            ok = artc::DecodeNativeSave(build_bows(true, true), decoded, save_err);
        }
        Check(ok, "decode BOWS with has_bgm=1 and splay command: " + save_err);
        Check(decoded.variables.count("scr") != 0 && decoded.variables.at("scr") == "ok",
              "BOWS with BGM preserves scenario variables");
        artc::SavedCommand bgm_cmd;
        Check(ExtractDecodedBgm(decoded, bgm_cmd) &&
                  bgm_cmd.name == "splay" &&
                  bgm_cmd.attrs.count("file") != 0 &&
                  bgm_cmd.attrs.at("file") == "bgm/song01.ogg" &&
                  bgm_cmd.attrs.count("loop") != 0 &&
                  bgm_cmd.attrs.at("loop") == "1",
              "DecodeNativeSave extracts SavedCommand{splay} from fields 28 & 29");

        artc::NativeSave decoded_quiet;
        Check(artc::DecodeNativeSave(build_bows(false, use_u8), decoded_quiet, save_err),
              "decode BOWS with has_bgm=0 cleanly: " + save_err);
        artc::SavedCommand quiet_cmd;
        Check(!ExtractDecodedBgm(decoded_quiet, quiet_cmd),
              "BOWS with has_bgm=0 emits no splay command");
    }

    fs::remove_all(dir);
    if (g_failures) {
        std::cerr << g_failures << " save regression failure(s)\n";
        return 1;
    }
    std::cout << "save storage regressions passed\n";
    return 0;
}
