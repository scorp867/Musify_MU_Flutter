#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <vector>

#include "AudioEngine.h"
#include "DataSource.h"
#include "content_delivery/StorageResolveClient.h"
#include "drm/PlayPlayLicenseClient.h"
#include "streamer/FileStreamerImpl.h"

namespace spotify::player::test {

struct AudioEngineController {
    struct LoadOggRecord {
        std::string file_id_hex;
        std::string head_path;
        int64_t duration_ms{0};
        bool hold_play_until_authorized{false};
        uint64_t token{0};
        OggBodyResolveCallback resolve_cb;
    };

    struct PrepareNextOggRecord {
        std::string file_id_hex;
        std::string head_path;
        int64_t duration_ms{0};
        uint64_t token{0};
        bool hold_play_until_authorized{true};
        OggBodyResolveCallback resolve_cb;
    };

    struct PrepareNextLocalRecord {
        std::string file_path;
        std::vector<std::string> fallback_urls;
        int64_t duration_ms{0};
        uint64_t token{0};
    };

    std::atomic<bool> block_next_resolve{false};
    std::atomic<int> load_local_calls{0};
    std::atomic<int> load_ogg_calls{0};
    std::atomic<int> prepare_next_local_calls{0};
    std::atomic<int> prepare_next_ogg_calls{0};
    std::atomic<int> queue_next_calls{0};
    std::atomic<int> switch_next_calls{0};
    std::atomic<int> clear_next_calls{0};
    std::atomic<int> play_calls{0};
    std::atomic<int> pause_calls{0};
    std::atomic<int> stop_calls{0};
    std::atomic<int> cancel_pending_calls{0};
    std::atomic<int> seek_calls{0};
    std::atomic<int> becoming_noisy_calls{0};
    std::atomic<bool> fail_next_switch{false};
    std::atomic<bool> auto_play{true};
    std::atomic<int64_t> position_ms{0};
    std::atomic<int64_t> duration_ms{0};
    std::atomic<bool> authoritative_duration{false};
    std::atomic<int32_t> state{1};  // Idle
    std::atomic<double> playback_speed{1.0};
    std::atomic<int32_t> crossfade_ms{0};
    std::atomic<float> duck_gain{1.0f};
    std::atomic<uint64_t> active_token{0};
    std::atomic<uint64_t> prepared_next_token{0};
    std::atomic<uint64_t> next_token_seq{100};

    std::mutex mu;
    std::vector<LoadOggRecord> ogg_loads;
    std::vector<PrepareNextOggRecord> next_ogg_prepares;
    std::vector<PrepareNextLocalRecord> next_local_prepares;
    std::vector<bool> auto_play_history;
    std::string last_local_path;

    AudioEngine::EosCallback eos_cb;
    AudioEngine::StreamFailureCallback failure_cb;
    AudioEngine::DetailedStreamFailureCallback detailed_failure_cb;
    AudioEngine::StateCallback state_cb;
    AudioEngine::SeekLandedCallback seek_landed_cb;
    AudioEngine::TrackTransitionCallback transition_cb;
    AudioEngine::BodyAuthorizedCallback body_authorized_cb;
};

struct FileStreamerController {
    std::atomic<int> lookup_cached_head_calls{0};
    std::atomic<int> acquire_head_calls{0};
    std::atomic<int> resolve_ogg_calls{0};
    std::atomic<int> refresh_ogg_calls{0};
    std::atomic<int> prefetch_head_calls{0};
    std::atomic<bool> is_online{true};
    std::atomic<bool> has_cached_full_stream{false};

    std::mutex mu;
    std::function<std::string(const std::string&)> on_lookup_cached_head;
    std::function<std::string(const std::string&, const network::CancelPredicate&)> on_acquire_head;
    std::function<streamer::ResolvedFullStream(int32_t, const std::string&, const network::CancelPredicate&, network::AcquisitionIntent)> on_resolve_ogg;
    std::function<streamer::ResolvedFullStream(int32_t, const std::string&, const network::CancelPredicate&)> on_refresh_ogg;
    std::vector<int32_t> resolved_formats;
    std::vector<std::string> refreshed_file_ids;
};

AudioEngineController& engineController(const AudioEngine* engine);
void unregisterEngineController(const AudioEngine* engine);

FileStreamerController& streamerController(const streamer::FileStreamerImpl* streamer);
void unregisterStreamerController(const streamer::FileStreamerImpl* streamer);

// Simulation drivers that invoke AudioEngine callbacks on background threads just like Oboe/EOS worker.
void simulateEngineState(AudioEngine* engine, EngineState st);
void simulateSeekLanded(AudioEngine* engine, int64_t landed_ms);
void simulateEos(AudioEngine* engine);
void simulateTrackTransition(AudioEngine* engine, uint64_t new_token, int64_t dur_ms);
void simulateDetailedFailure(AudioEngine* engine, EngineStatus status, const std::string& reason);

struct OfflineMockController {
    std::atomic<bool> online{true};
    std::mutex mu;
    std::function<drm::PlayPlayResult(const std::string&, network::AcquisitionIntent)> on_playplay;
    std::function<content_delivery::StorageResolveResult(
        int32_t, const std::string&, network::AcquisitionIntent, bool)>
        on_storage_resolve;
    std::function<std::string(const std::string&, const network::CancelPredicate&)>
        on_acquire_head;
    std::function<bool(const std::string&, const std::string&, const network::CancelPredicate&)>
        on_stream_head;
};

OfflineMockController& offlineMockController();
void resetOfflineMockController();
void setMockOnline(bool online);

}  // namespace spotify::player::test
