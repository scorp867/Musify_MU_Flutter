#pragma once

#include "../AudioEngine.h"
#include "../metadata/TrackInfoProvider.h"
#include "../streamer/FileStreamerImpl.h"
#include "TrackPlayer.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

namespace spotify::player::rendering {

/// Bridges `FileStreamerImpl` (Ogg Vorbis head + storage-resolve CDN + PlayPlay) to `AudioEngine`,
/// owning auth-gated Chunk 0 startup, 2-slot gapless pre-cue, playback speed, drift sync, and
/// seek-landed / error callbacks.
class CoreAudioTrackPlayer {
public:
    using EosHandler = std::function<void(uint64_t command_seq)>;
    using StateNotifyHandler = std::function<void(const TrackPlayerState& state)>;
    using ErrorHandler = std::function<void(int32_t code, const std::string& message, uint64_t command_seq)>;
    using PrefetchPeekHandler = std::function<std::optional<context_view::Entry>()>;

    enum class EosTriggerState : uint8_t {
        Disarmed = 0,
        Armed = 1,
    };

    enum class PlaybackIntent : uint8_t {
        AutoPlay = 0,
        HoldPaused = 1,
    };

    struct TrackDescriptor {
        std::string uri;
        std::string uid;
        int64_t duration_hint_ms{0};
        bool is_local{false};
        bool from_disk_cache{false};
        int32_t format_code{-1};
        std::string local_path;
        std::optional<metadata::TrackInfo> info;
        uint64_t engine_token{0};
    };

    CoreAudioTrackPlayer(AudioEngine* engine,
                         streamer::FileStreamerImpl& file_streamer,
                         metadata::TrackInfoProvider& track_info_provider);
    ~CoreAudioTrackPlayer();

    CoreAudioTrackPlayer(const CoreAudioTrackPlayer&) = delete;
    CoreAudioTrackPlayer& operator=(const CoreAudioTrackPlayer&) = delete;

    void setHandlers(EosHandler on_eos,
                     StateNotifyHandler on_state_changed,
                     ErrorHandler on_error,
                     PrefetchPeekHandler peek_next);

    void setCommandSequence(uint64_t command_seq);

    bool startLocalFile(const std::string& file_path,
                        int64_t duration_hint_ms,
                        int64_t start_position_ms,
                        bool start_paused,
                        const std::string& track_uri = {},
                        const std::string& track_uid = {});

    bool startRemoteTrack(const metadata::TrackInfo& info,
                          int64_t start_position_ms,
                          bool start_paused,
                          const std::string& track_uid = {});

    /// Adopts an engine-promoted or pre-cued Slot 2 track if its identity matches
    /// `(track_uri, track_uid)` and `start_position_ms <= 0`. Returns `false` when
    /// a full reload via `start*` is required.
    bool tryAdvanceToPreparedOrPromoted(const std::string& track_uri,
                                        const std::string& track_uid,
                                        int64_t duration_hint_ms,
                                        int64_t start_position_ms);

    /// Stops output while waiting for async TrackInfoProvider resolution without
    /// forgetting externally visible state outside CoreAudioTrackPlayer.
    void stop();
    bool pause();
    bool resume();
    bool seek(int64_t position_ms);
    void setPlaybackSpeed(double speed);
    void invalidateNext();
    void onNextTrackMetadataAvailable(const std::string& uri, const metadata::TrackInfo& info);

    [[nodiscard]] int64_t getPositionMs() const;
    [[nodiscard]] int64_t getDurationMs() const;
    [[nodiscard]] double getPlaybackSpeed() const;
    [[nodiscard]] TrackPlayerPhase getPhase() const;
    [[nodiscard]] TrackPlayerState getStateSnapshot() const;

private:
    struct TrackAttemptState {
        enum class Outcome : uint8_t {
            Pending = 0,
            Ready = 1,
            Restricted = 2,
            Failed = 3,
        };
        explicit TrackAttemptState(uint64_t gen, bool fallback)
            : session_gen(gen), fallback_available(fallback) {}

        std::mutex mutex;
        std::condition_variable cv;
        uint64_t session_gen{0};
        Outcome outcome{Outcome::Pending};
        bool fallback_available{false};
    };

    void attachEngineCallbacks();
    void detachEngineCallbacks();

    void handleEngineEos(const std::shared_ptr<std::atomic<bool>>& alive_guard);
    void handleEngineTrackTransition(const std::shared_ptr<std::atomic<bool>>& alive_guard,
                                     uint64_t track_token,
                                     int64_t duration_ms);
    void handleEngineBodyAuthorized(const std::shared_ptr<std::atomic<bool>>& alive_guard,
                                    uint64_t track_token);
    void handleEngineStreamFailure(const std::shared_ptr<std::atomic<bool>>& alive_guard,
                                   EngineStatus status,
                                   const std::string& reason);
    void handleEngineStateChanged(const std::shared_ptr<std::atomic<bool>>& alive_guard,
                                  EngineState eng_state);
    void handleEngineSeekLanded(const std::shared_ptr<std::atomic<bool>>& alive_guard,
                                int64_t landed_ms);

    uint64_t beginTrackSession(TrackDescriptor descriptor,
                               int64_t start_position_ms,
                               PlaybackIntent intent);
    void wakeAndClearActiveAttempt();
    uint64_t cancelWorker(std::optional<EngineState> quiesce_state = std::nullopt);
    void schedulePrefetch(uint64_t expected_session_gen);
    void prefetchWorkerLoop();
    void driftSyncWorkerLoop();
    void prepareUpcomingTrack(uint64_t expected_session_gen, uint64_t expected_next_gen);
    void prepareRemoteUpcoming(const context_view::Entry& next_entry,
                               const metadata::TrackInfo& info,
                               uint64_t expected_session_gen,
                               uint64_t expected_next_gen,
                               const network::CancelPredicate& slot2_cancel_pred,
                               const network::CancelPredicate& active_session_cancel_pred);
    void prepareLocalUpcoming(const context_view::Entry& next_entry,
                              const std::string& local_path,
                              int64_t duration_hint_ms,
                              uint64_t expected_session_gen,
                              uint64_t expected_next_gen,
                              const network::CancelPredicate& slot2_cancel_pred);

    void notifyStateChanged(TrackPlayerPhase phase,
                            TrackPlayerEventReason reason = TrackPlayerEventReason::Lifecycle,
                            std::optional<int64_t> position_override_ms = std::nullopt,
                            std::optional<int64_t> duration_override_ms = std::nullopt);
    void notifyError(int32_t code,
                     const std::string& message,
                     std::optional<uint64_t> command_seq_override = std::nullopt);

    [[nodiscard]] OggBodyResolveCallback makeBodyResolver(
        int32_t fmt,
        std::string fid,
        const network::CancelPredicate& cancel_pred,
        const std::shared_ptr<TrackAttemptState>& attempt,
        network::AcquisitionIntent intent);
    [[nodiscard]] std::shared_ptr<TrackAttemptState> installAttempt(
        uint64_t gen, bool has_fallback);
    [[nodiscard]] bool isAttemptRestrictedWithFallback(uint64_t expected_gen) const;
    [[nodiscard]] bool shouldSuppressFailureForFallback(
        uint64_t expected_gen, EngineStatus status);
    [[nodiscard]] bool syncEnginePlaybackIntentLocked(
        const network::CancelPredicate& cancel_pred);

    [[nodiscard]] static bool sameEntryIdentity(const TrackDescriptor& desc,
                                                const std::string& uri,
                                                const std::string& uid);
    [[nodiscard]] static EngineStatus mapStreamResolutionStatus(
        const streamer::ResolvedFullStream& resolved) noexcept;
    [[nodiscard]] static bool isLocalEntry(const context_view::Entry& track);
    [[nodiscard]] static std::string extractLocalPath(const context_view::Entry& track);
    [[nodiscard]] static int64_t extractDurationHintMs(const context_view::Entry& track);

    AudioEngine* engine_;
    streamer::FileStreamerImpl& file_streamer_;
    metadata::TrackInfoProvider& track_info_provider_;
    std::shared_ptr<std::atomic<bool>> alive_flag_{std::make_shared<std::atomic<bool>>(true)};

    mutable std::mutex mutex_;
    std::shared_ptr<TrackAttemptState> active_attempt_;
    std::optional<TrackDescriptor> active_track_;
    std::optional<TrackDescriptor> prepared_slot_;
    uint64_t promoted_engine_token_{0};

    // Serializes pause/resume/load auto-play synchronization with AudioEngine without blocking callbacks.
    std::mutex intent_mutex_;
    // Serializes Slot 2 engine mutations (prepareNext*/queueNext/clearNext/switchToPreparedNext).
    std::mutex slot2_mutex_;
    std::mutex worker_mutex_;
    std::thread stream_worker_;

    std::mutex prefetch_mutex_;
    std::condition_variable prefetch_cv_;
    bool prefetch_stop_{false};
    bool prefetch_requested_{false};
    uint64_t prefetch_target_session_gen_{0};
    uint64_t prefetch_target_next_gen_{0};
    std::thread prefetch_thread_;

    std::mutex drift_mutex_;
    std::condition_variable drift_cv_;
    bool drift_stop_{false};
    uint64_t drift_wake_seq_{0};
    std::thread drift_thread_;

    std::atomic<uint64_t> session_gen_{0};
    std::atomic<uint64_t> next_gen_{0};
    std::atomic<uint64_t> authorized_engine_token_{0};
    std::atomic<uint64_t> pending_command_seq_{0};
    std::atomic<uint64_t> active_command_seq_{0};
    std::atomic<EosTriggerState> eos_state_{EosTriggerState::Disarmed};
    std::atomic<TrackPlayerPhase> phase_{TrackPlayerPhase::Idle};
    std::atomic<int64_t> duration_hint_ms_{0};
    std::atomic<int64_t> pending_position_ms_{0};
    std::atomic<double> playback_speed_{1.0};
    std::atomic<PlaybackIntent> playback_intent_{PlaybackIntent::AutoPlay};

    EosHandler on_eos_;
    StateNotifyHandler on_state_changed_;
    ErrorHandler on_error_;
    PrefetchPeekHandler peek_next_;
};

} // namespace spotify::player::rendering
