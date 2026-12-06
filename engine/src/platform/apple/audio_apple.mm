// audio_apple.mm — Apple (iOS / macOS) AudioUnit backend for the Artemis
// compat engine.
//
// Structure mirrors the OHAudio backend (src/platform/ohos/audio_ohos.cpp):
// one output AudioUnit per voice; Vorbis decoding and intro/loop sequencing
// stay in shared engine code, and the render callback only pulls the requested
// stereo block from the PcmStream (padding the tail with silence) plus pan and
// volume. Retired voices are queued to a releaser thread that stops the unit
// and waits for any in-flight render callback before disposing it, so no
// callback outlives its voice. Voices are never released on the render thread.
//
// PlaybackMs follows the OHAudio presentation-clock contract: the render
// callback publishes the sample time of the buffer it is rendering, and the
// unit keeps rendering (silence) after the stream ends, so the clock keeps
// advancing past the submitted frame count exactly like
// OH_AudioRenderer_GetTimestamp. A voice created while paused is never started
// and therefore reports no presentation clock (-1).
#include "audio/audio.h"
#include "audio/vorbis_stream.h"

#import <TargetConditionals.h>
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#if TARGET_OS_IOS
#import <AVFoundation/AVFoundation.h>
#endif

#include <algorithm>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

#include "log/logger.h"
#include "pack/pack_manager.h"

namespace artc {

namespace {

struct Voice {
    AudioUnit unit = nullptr;
    std::unique_ptr<PcmStream> source;
    uint64_t total_frames = 0;
    std::string key;
    std::atomic<uint64_t> submitted_frames{0};
    std::atomic<int64_t> presented_frames{0};  // monotonic rendered-frame clock
    uint64_t rendered_frames = 0;              // render-thread accumulator (under mutex)
    double muted_frac_frames = 0.0;            // fractional frame accumulator in AdvanceMuted
    std::atomic<bool> finished{false};
    std::atomic<bool> started{false};
    std::atomic<bool> muted{false};
    std::atomic<bool> silenced{false};
    std::atomic<bool> zero_gain{false};
    std::mutex mutex;              // serializes the render callback vs disposal
    int sample_rate = 0;
    std::atomic<int> vol1000{1000};
    std::atomic<int> pan1000{0};
};

float VolumeToGain(int vol1000) {
    if (vol1000 <= 0) return 0.0f;
    if (vol1000 >= 1000) return 1.0f;
    return static_cast<float>(vol1000) / 1000.0f;
}

// Render callback: pull the requested stereo block from the stream, pad the
// tail with silence, then apply pan and volume. Once published, the voice's
// source is read only here (a single render thread per unit, like the OHAudio
// write-data callback).
OSStatus OnRender(void *inRefCon, AudioUnitRenderActionFlags *,
                  const AudioTimeStamp *, UInt32, UInt32,
                  AudioBufferList *ioData) {
    auto *v = static_cast<Voice *>(inRefCon);
    if (!v || !ioData || ioData->mNumberBuffers < 1) return noErr;
    AudioBuffer &buf = ioData->mBuffers[0];
    if (!buf.mData || buf.mDataByteSize == 0) return noErr;
    std::lock_guard<std::mutex> lk(v->mutex);
    if (v->muted.load(std::memory_order_relaxed) ||
        v->silenced.load(std::memory_order_relaxed)) {
        std::memset(buf.mData, 0, buf.mDataByteSize);
        return noErr;
    }
    auto *out = static_cast<int16_t *>(buf.mData);
    const size_t frames = buf.mDataByteSize / (sizeof(int16_t) * 2);
    // Track monotonic rendered frames rather than raw AudioTimeStamp::mSampleTime,
    // which can reset across pause/resume or output-device switches (AirPods/HDMI)
    // or arrive without kAudioTimeStampSampleTimeValid. Publishing rendered_frames
    // before adding the current block preserves the 1-buffer presentation-lag contract.
    v->presented_frames.store(static_cast<int64_t>(v->rendered_frames),
                              std::memory_order_relaxed);
    v->rendered_frames += frames;
    const size_t written = v->source->ReadStereo(out, frames);
    v->submitted_frames.fetch_add(written, std::memory_order_relaxed);
    const size_t bytes = written * sizeof(int16_t) * 2;
    if (bytes < buf.mDataByteSize)
        std::memset(static_cast<uint8_t *>(buf.mData) + bytes, 0,
                    buf.mDataByteSize - bytes);
    if (v->source->Ended()) v->finished = true;
    if (v->zero_gain.load(std::memory_order_relaxed)) {
        std::memset(buf.mData, 0, buf.mDataByteSize);
        return noErr;
    }
    ApplyStereoPan(out, written, v->pan1000.load(std::memory_order_relaxed));
    const float gain = VolumeToGain(v->vol1000.load(std::memory_order_relaxed));
    if (gain < 1.0f) {
        for (size_t i = 0; i < written * 2; ++i)
            out[i] = static_cast<int16_t>(std::lround(static_cast<float>(out[i]) * gain));
    }
    return noErr;
}

// One output unit per voice in the stream's own sample rate (the I/O unit
// converts to the hardware route, like one OHAudio renderer per voice).
// iOS uses AURemoteIO; macOS uses DefaultOutput so voices follow system
// default-device changes (Bluetooth/AirPods/headphones/HDMI) automatically.
AudioUnit CreateVoiceUnit(int sample_rate, Voice *voice) {
    AudioComponentDescription desc{};
    desc.componentType = kAudioUnitType_Output;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
#if TARGET_OS_IOS
    desc.componentSubType = kAudioUnitSubType_RemoteIO;
#else
    desc.componentSubType = kAudioUnitSubType_DefaultOutput;
#endif
    AudioComponent component = AudioComponentFindNext(nullptr, &desc);
    if (!component) {
        Log(kLogError, "audio: no output AudioUnit component found");
        return nullptr;
    }
    AudioUnit unit = nullptr;
    if (AudioComponentInstanceNew(component, &unit) != noErr || !unit) return nullptr;
    // Client format: interleaved stereo signed 16-bit (PcmStream contract).
    AudioStreamBasicDescription fmt{};
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    fmt.mSampleRate = static_cast<Float64>(sample_rate);
    fmt.mChannelsPerFrame = 2;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = fmt.mBytesPerPacket = sizeof(int16_t) * 2;
    fmt.mBitsPerChannel = 16;
    AURenderCallbackStruct cb{};
    cb.inputProc = OnRender;
    cb.inputProcRefCon = voice;
    if (AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Input, 0, &fmt, sizeof(fmt)) != noErr ||
        AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &cb, sizeof(cb)) != noErr ||
        AudioUnitInitialize(unit) != noErr) {
        AudioComponentInstanceDispose(unit);
        return nullptr;
    }
    return unit;
}

// Retire path: runs on the releaser thread. AudioOutputUnitStop only prevents
// *new* callbacks, so wait for an in-flight one to leave the source before the
// unit (and with it the source) is disposed.
void DestroyVoice(std::unique_ptr<Voice> &v) {
    if (!v) return;
    if (v->unit) {
        AudioOutputUnitStop(v->unit);
        {
            std::lock_guard<std::mutex> lk(v->mutex);
        }
        AudioUnitUninitialize(v->unit);
        AudioComponentInstanceDispose(v->unit);
        v->unit = nullptr;
    }
    v.reset();
}

} // namespace

struct Audio::Impl {
    PackManager *packs = nullptr;
    std::mutex mutex;
    std::map<std::string, std::unique_ptr<Voice>> voices;
    bool paused = false;
    bool muted = false;
    bool zero_output_gain = false;
    std::mutex retire_mutex;
    std::condition_variable retire_ready;
    std::deque<std::unique_ptr<Voice>> retired;
    bool closing = false;
    std::thread releaser;

    Impl() : releaser([this] {
        for (;;) {
            std::unique_ptr<Voice> voice;
            {
                std::unique_lock<std::mutex> lock(retire_mutex);
                retire_ready.wait(lock, [this] { return closing || !retired.empty(); });
                if (retired.empty()) return;
                voice = std::move(retired.front());
                retired.pop_front();
            }
            // Stop and dispose are synchronous but still wait on the render
            // thread; keep that off the engine's render/input thread.
            DestroyVoice(voice);
        }
    }) {}

    ~Impl() {
        {
            std::lock_guard<std::mutex> lock(retire_mutex);
            closing = true;
        }
        retire_ready.notify_one();
        releaser.join();  // every callback has ended before unloading the backend
    }

    void Retire(std::unique_ptr<Voice> &voice) {
        if (!voice) return;
        // Silence output immediately via atomic flag; let the background
        // releaser thread execute AudioOutputUnitStop + disposal off the
        // main/render thread so rapid BGM/voice switches never stall.
        voice->silenced.store(true, std::memory_order_relaxed);
        {
            std::lock_guard<std::mutex> lock(retire_mutex);
            retired.push_back(std::move(voice));
        }
        retire_ready.notify_one();
    }
};

Audio::Audio() : impl_(new Impl) {
    auto env_on = [](const char *k) {
        const char *v = std::getenv(k);
        return v && v[0] != '\0' && std::strcmp(v, "0") != 0;
    };
    if (env_on("AMAKANO3_MUTE") || env_on("ARTC_MUTE") || env_on("ARTC_AUDIO_MUTE")) {
        impl_->zero_output_gain = true;
    }
}
Audio::~Audio() { Shutdown(); delete impl_; }

void Audio::Init(PackManager *packs) {
    {
        std::lock_guard<std::mutex> lk(impl_->mutex);
        impl_->packs = packs;
    }
#if TARGET_OS_IOS
    // Best effort: a session failure is logged, never silently swallowed by a
    // backend abort. Hosts that need stricter routing own the session before
    // opening the engine; the units below still render on the default route.
    @autoreleasepool {
        NSError *err = nil;
        AVAudioSession *session = [AVAudioSession sharedInstance];
        if (![session setCategory:AVAudioSessionCategoryPlayback
                             mode:AVAudioSessionModeDefault
                            options:0
                            error:&err] || err) {
            Log(kLogWarn, std::string("audio: AVAudioSession setCategory failed: ") +
                              (err ? err.localizedDescription.UTF8String : "unknown"));
        }
        err = nil;
        if (![session setActive:YES error:&err] || err) {
            Log(kLogWarn, std::string("audio: AVAudioSession setActive failed: ") +
                              (err ? err.localizedDescription.UTF8String : "unknown"));
        }
    }
#endif
    Log(kLogInfo, "audio: Apple AudioUnit backend ready");
}

void Audio::Shutdown() {
    StopAll();
    std::lock_guard<std::mutex> lk(impl_->mutex);
    impl_->packs = nullptr;
}

bool Audio::Play(const std::string &key, const std::string &file, bool loop, int vol) {
    PackManager *packs = nullptr;
    {
        std::lock_guard<std::mutex> lk(impl_->mutex);
        packs = impl_->packs;
    }
    auto source = std::make_unique<VorbisStream>();
    if (!packs || !source->Open(
            [packs](const std::string& name, std::vector<uint8_t>& bytes) {
                return packs->Read(name, bytes);
            }, file, loop)) {
        Log(kLogWarn, "audio: cannot open Vorbis stream: " + file);
        return false;
    }
    return PlayStream(key, std::move(source), vol);
}

bool Audio::PlayStream(const std::string& key, std::unique_ptr<PcmStream> source, int vol) {
    if (!source) return false;
    auto voice = std::make_unique<Voice>();
    voice->source = std::move(source);
    const int sample_rate = voice->source->SampleRate();
    voice->total_frames = voice->source->FrameCount();
    voice->key = key;
    voice->sample_rate = sample_rate;
    voice->vol1000 = vol < 0 ? 0 : (vol > 1000 ? 1000 : vol);
    voice->zero_gain.store(impl_->zero_output_gain, std::memory_order_relaxed);

    const uint64_t voice_frames = voice->total_frames;
    {
        std::lock_guard<std::mutex> lk(impl_->mutex);
        auto it = impl_->voices.find(key);
        if (it != impl_->voices.end()) {
            impl_->Retire(it->second);
            impl_->voices.erase(it);
        }
        if (impl_->muted) {
            // Master-muted mode (--headless-qa): never create or start a
            // CoreAudio output unit; AdvanceMuted() drives presentation time.
            voice->muted.store(true, std::memory_order_relaxed);
            voice->started.store(!impl_->paused, std::memory_order_relaxed);
            impl_->voices[key] = std::move(voice);
        } else {
            voice->unit = CreateVoiceUnit(sample_rate, voice.get());
            if (!voice->unit) {
                Log(kLogError, "audio: AudioUnit create failed: " + key);
                return false;
            }
            if (!impl_->paused && AudioOutputUnitStart(voice->unit) != noErr) {
                Log(kLogError, "audio: AudioUnit start failed: " + key);
                impl_->Retire(voice);
                return false;
            }
            voice->started.store(!impl_->paused, std::memory_order_relaxed);
            impl_->voices[key] = std::move(voice);
        }
    }

    Log(kLogInfo, "audio: play " + key + " [2ch " + std::to_string(sample_rate) + "Hz " +
                      std::to_string(voice_frames) + " frames] vol=" +
                      std::to_string(vol));
    return true;
}

double Audio::PlaybackMs(const std::string& key) const {
    std::lock_guard<std::mutex> lock(impl_->mutex);
    const auto it = impl_->voices.find(key);
    if (it == impl_->voices.end() || !it->second) return -1;
    const Voice &v = *it->second;
    if (!v.started.load(std::memory_order_relaxed) || v.sample_rate <= 0) return -1;  // never rendered
    return 1000.0 * static_cast<double>(v.presented_frames.load(std::memory_order_relaxed)) /
           static_cast<double>(v.sample_rate);
}

void Audio::Stop(const std::string &key) {
    std::lock_guard<std::mutex> lk(impl_->mutex);
    auto it = impl_->voices.find(key);
    if (it == impl_->voices.end()) return;
    impl_->Retire(it->second);
    impl_->voices.erase(it);
}

bool Audio::IsPlaying(const std::string &key) const {
    std::lock_guard<std::mutex> lk(impl_->mutex);
    auto it = impl_->voices.find(key);
    if (it == impl_->voices.end() || !it->second) return false;
    const Voice &v = *it->second;
    if (!v.finished.load()) return true;
    // The callback queues PCM ahead of the speaker: keep reporting playing
    // until the rendered sample time passes the submitted frame count.
    return static_cast<double>(v.presented_frames.load()) <
           static_cast<double>(v.submitted_frames.load());
}

void Audio::StopAll() {
    std::lock_guard<std::mutex> lk(impl_->mutex);
    for (auto &kv : impl_->voices) impl_->Retire(kv.second);
    impl_->voices.clear();
}

void Audio::SetVolume(const std::string &key, int vol) {
    std::lock_guard<std::mutex> lk(impl_->mutex);
    auto it = impl_->voices.find(key);
    if (it == impl_->voices.end() || !it->second) return;
    it->second->vol1000 = vol < 0 ? 0 : (vol > 1000 ? 1000 : vol);
}

void Audio::SetPan(const std::string &key, int pan) {
    std::lock_guard<std::mutex> lk(impl_->mutex);
    const auto it = impl_->voices.find(key);
    if (it != impl_->voices.end() && it->second)
        it->second->pan1000.store(std::clamp(pan, -1000, 1000), std::memory_order_relaxed);
}

void Audio::PauseAll() {
    std::lock_guard<std::mutex> lk(impl_->mutex);
    impl_->paused = true;
    for (auto &kv : impl_->voices) {
        if (kv.second && kv.second->unit && kv.second->started.load())
            AudioOutputUnitStop(kv.second->unit);
    }
}

void Audio::ResumeAll() {
    std::lock_guard<std::mutex> lk(impl_->mutex);
    impl_->paused = false;
    for (auto &kv : impl_->voices) {
        if (!kv.second) continue;
        Voice &v = *kv.second;
        if (impl_->muted) {
            v.started.store(true, std::memory_order_relaxed);
            continue;
        }
        if (!v.unit && v.sample_rate > 0) {
            v.unit = CreateVoiceUnit(v.sample_rate, &v);
        }
        if (!v.unit) continue;
        // Starting an already-running unit is a no-op; if deep-sleep wake or
        // Bluetooth route renegotiation invalidated the old unit, recreate it
        // seamlessly preserving the PcmStream cursor.
        if (AudioOutputUnitStart(v.unit) == noErr) {
            v.started.store(true, std::memory_order_relaxed);
        } else {
            Log(kLogWarn, "audio: AudioOutputUnitStart failed after resume for " +
                              kv.first + "; recreating AudioUnit");
            AudioOutputUnitStop(v.unit);
            {
                std::lock_guard<std::mutex> vlk(v.mutex);
            }
            AudioUnitUninitialize(v.unit);
            AudioComponentInstanceDispose(v.unit);
            v.unit = (v.sample_rate > 0) ? CreateVoiceUnit(v.sample_rate, &v) : nullptr;
            if (v.unit && AudioOutputUnitStart(v.unit) == noErr) {
                v.started.store(true, std::memory_order_relaxed);
            } else {
                Log(kLogError, "audio: AudioUnit recreate failed after resume for " + kv.first);
            }
        }
    }
}

void Audio::SetMasterMute(bool muted) {
    std::lock_guard<std::mutex> lk(impl_->mutex);
    impl_->muted = muted;
    for (auto &kv : impl_->voices) {
        if (!kv.second) continue;
        Voice &v = *kv.second;
        v.muted.store(muted, std::memory_order_relaxed);
        if (muted) {
            if (v.unit) AudioOutputUnitStop(v.unit);
        } else {
            if (!v.unit && v.sample_rate > 0)
                v.unit = CreateVoiceUnit(v.sample_rate, &v);
            if (!impl_->paused && v.unit && AudioOutputUnitStart(v.unit) == noErr)
                v.started.store(true, std::memory_order_relaxed);
        }
    }
}

bool Audio::IsMasterMuted() const {
    std::lock_guard<std::mutex> lk(impl_->mutex);
    return impl_->muted;
}

void Audio::AdvanceMuted(double dt_ms) {
    if (dt_ms <= 0.0 || !std::isfinite(dt_ms)) return;
    std::lock_guard<std::mutex> lk(impl_->mutex);
    if (!impl_->muted || impl_->paused) return;
    int16_t scratch[4096]; // 2048 stereo frames
    for (auto &kv : impl_->voices) {
        if (!kv.second) continue;
        Voice &v = *kv.second;
        if (!v.started.load(std::memory_order_relaxed)) continue;
        std::lock_guard<std::mutex> vlk(v.mutex);
        const double rate_khz = v.sample_rate > 0 ? (static_cast<double>(v.sample_rate) / 1000.0) : 48.0;
        const double exact = dt_ms * rate_khz + v.muted_frac_frames;
        const int64_t step_i = std::llround(exact);
        if (step_i <= 0) {
            v.muted_frac_frames = exact;
            continue;
        }
        v.muted_frac_frames = exact - static_cast<double>(step_i);
        size_t remaining = static_cast<size_t>(step_i);
        while (remaining > 0 && v.source && !v.source->Ended()) {
            const size_t chunk = std::min<size_t>(remaining, 2048);
            const size_t written = v.source->ReadStereo(scratch, chunk);
            v.submitted_frames.fetch_add(written, std::memory_order_relaxed);
            if (v.source->Ended() || written == 0) {
                v.finished.store(true, std::memory_order_relaxed);
                break;
            }
            remaining -= written;
        }
        if (v.source && v.source->Ended())
            v.finished.store(true, std::memory_order_relaxed);
        v.rendered_frames += static_cast<uint64_t>(step_i);
        v.presented_frames.store(static_cast<int64_t>(v.rendered_frames),
                                  std::memory_order_relaxed);
    }
}

} // namespace artc
