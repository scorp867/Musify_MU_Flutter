#include "CoreAudioTrackPlayer.h"

#include "../content_delivery/HeadFileManager.h"
#include "../network/NativeTrafficController.h"

#ifdef __ANDROID__
#include <android/log.h>
#define CATP_LOGI(...) __android_log_print(ANDROID_LOG_INFO, "MusifyCoreAudioPlayer", __VA_ARGS__)
#define CATP_LOGW(...) __android_log_print(ANDROID_LOG_WARN, "MusifyCoreAudioPlayer", __VA_ARGS__)
#define CATP_LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "MusifyCoreAudioPlayer", __VA_ARGS__)
#else
#define CATP_LOGI(...) ((void)0)
#define CATP_LOGW(...) ((void)0)
#define CATP_LOGE(...) ((void)0)
#endif

#include <chrono>
#include <cmath>
#include <cstdlib>

namespace spotify::player::rendering {

namespace {

constexpr auto kDriftSyncInterval = std::chrono::seconds(2);

TrackPlayerPhase mapEngineStateToPhase(EngineState eng_state) noexcept {
    switch (eng_state) {
        case EngineState::Uninitialized:
        case EngineState::Idle:
            return TrackPlayerPhase::Idle;
        case EngineState::Loading:
        case EngineState::Prebuffering:
            return TrackPlayerPhase::Buffering;
        case EngineState::Playing:
            return TrackPlayerPhase::Playing;
        case EngineState::Paused:
            return TrackPlayerPhase::Paused;
        case EngineState::Stopped:
            return TrackPlayerPhase::Stopped;
        case EngineState::Faulted:
            return TrackPlayerPhase::Faulted;
    }
    return TrackPlayerPhase::Idle;
}

double normalizePlaybackSpeed(double speed) noexcept {
    if (!std::isfinite(speed) || speed <= 0.0) {
        return 1.0;
    }
    if (speed < 0.25) return 0.25;
    if (speed > 4.0) return 4.0;
    return speed;
}

} // namespace

CoreAudioTrackPlayer::CoreAudioTrackPlayer(
    AudioEngine* engine,
    streamer::FileStreamerImpl& file_streamer,
    metadata::TrackInfoProvider& track_info_provider)
    : engine_(engine),
      file_streamer_(file_streamer),
      track_info_provider_(track_info_provider) {
    if (engine_) {
        attachEngineCallbacks();
    }
    prefetch_thread_ = std::thread([this]() { prefetchWorkerLoop(); });
    drift_thread_ = std::thread([this]() { driftSyncWorkerLoop(); });
}

CoreAudioTrackPlayer::~CoreAudioTrackPlayer() {
    alive_flag_->store(false, std::memory_order_release);
    detachEngineCallbacks();

    {
        std::lock_guard<std::mutex> lock(prefetch_mutex_);
        prefetch_stop_ = true;
    }
    prefetch_cv_.notify_all();

    {
        std::lock_guard<std::mutex> lock(drift_mutex_);
        drift_stop_ = true;
    }
    drift_cv_.notify_all();

    stop();

    if (prefetch_thread_.joinable()) {
        prefetch_thread_.join();
    }
    if (drift_thread_.joinable()) {
        drift_thread_.join();
    }
}

void CoreAudioTrackPlayer::attachEngineCallbacks() {
    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;

    engine_->setEosCallback([this, alive_guard]() {
        handleEngineEos(alive_guard);
    });

    engine_->setTrackTransitionCallback(
        [this, alive_guard](uint64_t track_token, int64_t duration_ms) {
            handleEngineTrackTransition(alive_guard, track_token, duration_ms);
        });

    engine_->setDetailedStreamFailureCallback(
        [this, alive_guard](EngineStatus status, const std::string& reason) {
            handleEngineStreamFailure(alive_guard, status, reason);
        });

    engine_->setStateCallback([this, alive_guard](EngineState eng_state) {
        handleEngineStateChanged(alive_guard, eng_state);
    });

    engine_->setSeekLandedCallback([this, alive_guard](int64_t landed_ms) {
        handleEngineSeekLanded(alive_guard, landed_ms);
    });

    engine_->setBodyAuthorizedCallback([this, alive_guard](uint64_t track_token) {
        handleEngineBodyAuthorized(alive_guard, track_token);
    });
}

void CoreAudioTrackPlayer::detachEngineCallbacks() {
    if (!engine_) return;
    engine_->setStateCallback(nullptr);
    engine_->setEosCallback(nullptr);
    engine_->setTrackTransitionCallback(nullptr);
    engine_->setDetailedStreamFailureCallback(nullptr);
    engine_->setStreamFailureCallback(nullptr);
    engine_->setSeekLandedCallback(nullptr);
    engine_->setBodyAuthorizedCallback(nullptr);
}

void CoreAudioTrackPlayer::handleEngineEos(
    const std::shared_ptr<std::atomic<bool>>& alive_guard) {
    if (!alive_guard->load(std::memory_order_acquire)) return;

    const uint64_t expected_gen = session_gen_.load(std::memory_order_acquire);
    const uint64_t cmd_seq = active_command_seq_.load(std::memory_order_acquire);
    if (eos_state_.exchange(EosTriggerState::Disarmed, std::memory_order_acq_rel) !=
        EosTriggerState::Armed) {
        return;
    }
    if (session_gen_.load(std::memory_order_acquire) != expected_gen) {
        return;
    }

    phase_.store(TrackPlayerPhase::Stopped, std::memory_order_release);
    drift_cv_.notify_all();

    EosHandler cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cb = on_eos_;
    }
    if (cb) {
        cb(cmd_seq);
    } else {
        notifyStateChanged(TrackPlayerPhase::Stopped, TrackPlayerEventReason::Lifecycle);
    }
}

void CoreAudioTrackPlayer::handleEngineTrackTransition(
    const std::shared_ptr<std::atomic<bool>>& alive_guard,
    uint64_t track_token,
    int64_t duration_ms) {
    if (!alive_guard->load(std::memory_order_acquire)) return;

    const uint64_t expected_gen = session_gen_.load(std::memory_order_acquire);
    EosHandler eos_cb;
    uint64_t cmd_seq = 0;
    bool promoted = false;
    std::optional<TrackDescriptor> promoted_desc;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (prepared_slot_.has_value() && prepared_slot_->engine_token == track_token) {
            active_track_ = std::move(prepared_slot_);
            prepared_slot_.reset();
            promoted_engine_token_ = track_token;
            if (duration_ms > 0) {
                active_track_->duration_hint_ms = duration_ms;
                duration_hint_ms_.store(duration_ms, std::memory_order_release);
            } else {
                duration_hint_ms_.store(
                    active_track_->duration_hint_ms > 0 ? active_track_->duration_hint_ms : 0,
                    std::memory_order_release);
            }
            promoted_desc = active_track_;
            promoted = true;
            cmd_seq = active_command_seq_.load(std::memory_order_acquire);
        }
        eos_cb = on_eos_;
    }

    if (!promoted || session_gen_.load(std::memory_order_acquire) != expected_gen) {
        return;
    }

    if (promoted_desc.has_value()) {
        file_streamer_.recordActiveStreamQuality(
            promoted_desc->format_code,
            promoted_desc->from_disk_cache,
            promoted_desc->is_local);
    }

    eos_state_.store(EosTriggerState::Armed, std::memory_order_release);
    phase_.store(TrackPlayerPhase::Playing, std::memory_order_release);
    drift_cv_.notify_all();

    if (eos_cb) {
        eos_cb(cmd_seq);
    } else {
        notifyStateChanged(TrackPlayerPhase::Playing,
                           TrackPlayerEventReason::TrackTransition,
                           std::nullopt,
                           duration_ms > 0 ? std::optional<int64_t>(duration_ms) : std::nullopt);
    }
}

void CoreAudioTrackPlayer::handleEngineBodyAuthorized(
    const std::shared_ptr<std::atomic<bool>>& alive_guard,
    uint64_t track_token) {
    if (!alive_guard->load(std::memory_order_acquire) || track_token == 0) return;

    authorized_engine_token_.store(track_token, std::memory_order_release);
    bool matches_active = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        matches_active =
            active_track_.has_value() && active_track_->engine_token == track_token;
    }
    if (matches_active) {
        const uint64_t gen = session_gen_.load(std::memory_order_acquire);
        schedulePrefetch(gen);
    }
}

void CoreAudioTrackPlayer::handleEngineStreamFailure(
    const std::shared_ptr<std::atomic<bool>>& alive_guard,
    EngineStatus status,
    const std::string& reason) {
    if (!alive_guard->load(std::memory_order_acquire)) return;

    const uint64_t expected_gen = session_gen_.load(std::memory_order_acquire);
    const uint64_t captured_seq = active_command_seq_.load(std::memory_order_acquire);
    if (shouldSuppressFailureForFallback(expected_gen, status)) {
        CATP_LOGW("Candidate auth/restricted failure suppressed (%s); trying next bitrate",
                  reason.c_str());
        if (session_gen_.load(std::memory_order_acquire) == expected_gen && engine_) {
            engine_->pause();
        }
        return;
    }

    if (session_gen_.load(std::memory_order_acquire) != expected_gen) {
        return;
    }

    wakeAndClearActiveAttempt();
    if (session_gen_.load(std::memory_order_acquire) != expected_gen) {
        return;
    }

    eos_state_.store(EosTriggerState::Disarmed, std::memory_order_release);
    if (engine_) {
        engine_->pause();
    }
    phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
    drift_cv_.notify_all();

    notifyError(static_cast<int32_t>(status), reason, captured_seq);
    notifyStateChanged(TrackPlayerPhase::Faulted, TrackPlayerEventReason::Lifecycle);
}

void CoreAudioTrackPlayer::handleEngineStateChanged(
    const std::shared_ptr<std::atomic<bool>>& alive_guard,
    EngineState eng_state) {
    if (!alive_guard->load(std::memory_order_acquire)) return;

    const uint64_t expected_gen = session_gen_.load(std::memory_order_acquire);
    if (eng_state == EngineState::Faulted) {
        if (isAttemptRestrictedWithFallback(expected_gen)) {
            return;
        }
        if (session_gen_.load(std::memory_order_acquire) != expected_gen) {
            return;
        }
    }

    TrackPlayerPhase mapped = mapEngineStateToPhase(eng_state);
    if (eng_state == EngineState::Prebuffering &&
        playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused) {
        mapped = TrackPlayerPhase::Paused;
    }

    phase_.store(mapped, std::memory_order_release);
    drift_cv_.notify_all();
    notifyStateChanged(mapped, TrackPlayerEventReason::Lifecycle);
}

void CoreAudioTrackPlayer::handleEngineSeekLanded(
    const std::shared_ptr<std::atomic<bool>>& alive_guard,
    int64_t landed_ms) {
    if (!alive_guard->load(std::memory_order_acquire)) return;
    pending_position_ms_.store(0, std::memory_order_release);
    drift_cv_.notify_all();
    notifyStateChanged(getPhase(),
                       TrackPlayerEventReason::SeekLanded,
                       landed_ms >= 0 ? landed_ms : 0);
}

void CoreAudioTrackPlayer::setHandlers(EosHandler on_eos,
                                       StateNotifyHandler on_state_changed,
                                       ErrorHandler on_error,
                                       PrefetchPeekHandler peek_next) {
    std::lock_guard<std::mutex> lock(mutex_);
    on_eos_ = std::move(on_eos);
    on_state_changed_ = std::move(on_state_changed);
    on_error_ = std::move(on_error);
    peek_next_ = std::move(peek_next);
}

void CoreAudioTrackPlayer::setCommandSequence(uint64_t command_seq) {
    pending_command_seq_.store(command_seq, std::memory_order_release);
}

void CoreAudioTrackPlayer::notifyStateChanged(
    TrackPlayerPhase phase,
    TrackPlayerEventReason reason,
    std::optional<int64_t> position_override_ms,
    std::optional<int64_t> duration_override_ms) {
    StateNotifyHandler cb;
    TrackPlayerState snapshot = getStateSnapshot();
    snapshot.phase = phase;
    snapshot.reason = reason;
    if (position_override_ms.has_value()) {
        snapshot.position_ms = *position_override_ms >= 0 ? *position_override_ms : 0;
    }
    if (duration_override_ms.has_value() && *duration_override_ms > 0) {
        snapshot.duration_ms = *duration_override_ms;
    }
    if (snapshot.phase != TrackPlayerPhase::Playing) {
        snapshot.playback_speed = 0.0;
    }

    {
        std::lock_guard<std::mutex> lock(mutex_);
        cb = on_state_changed_;
    }
    if (cb) {
        cb(snapshot);
    }
}

void CoreAudioTrackPlayer::notifyError(int32_t code,
                                       const std::string& message,
                                       std::optional<uint64_t> command_seq_override) {
    ErrorHandler err_cb;
    const uint64_t cmd_seq = command_seq_override.has_value()
        ? *command_seq_override
        : active_command_seq_.load(std::memory_order_acquire);
    {
        std::lock_guard<std::mutex> lock(mutex_);
        err_cb = on_error_;
    }
    if (err_cb) {
        err_cb(code, message, cmd_seq);
    }
}

void CoreAudioTrackPlayer::wakeAndClearActiveAttempt() {
    std::shared_ptr<TrackAttemptState> attempt;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        attempt = std::move(active_attempt_);
    }
    if (attempt) {
        {
            std::lock_guard<std::mutex> alk(attempt->mutex);
            if (attempt->outcome == TrackAttemptState::Outcome::Pending) {
                attempt->outcome = TrackAttemptState::Outcome::Failed;
            }
        }
        attempt->cv.notify_all();
    }
}

std::shared_ptr<CoreAudioTrackPlayer::TrackAttemptState>
CoreAudioTrackPlayer::installAttempt(uint64_t gen, bool has_fallback) {
    auto attempt = std::make_shared<TrackAttemptState>(gen, has_fallback);
    std::lock_guard<std::mutex> lock(mutex_);
    if (alive_flag_->load(std::memory_order_acquire) &&
        session_gen_.load(std::memory_order_acquire) == gen) {
        active_attempt_ = attempt;
    }
    return attempt;
}

bool CoreAudioTrackPlayer::isAttemptRestrictedWithFallback(uint64_t expected_gen) const {
    std::shared_ptr<TrackAttemptState> attempt;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_attempt_ && active_attempt_->session_gen == expected_gen) {
            attempt = active_attempt_;
        }
    }
    if (!attempt) {
        return false;
    }
    std::lock_guard<std::mutex> alk(attempt->mutex);
    return attempt->fallback_available &&
           attempt->outcome == TrackAttemptState::Outcome::Restricted;
}

bool CoreAudioTrackPlayer::shouldSuppressFailureForFallback(
    uint64_t expected_gen, EngineStatus status) {
    std::shared_ptr<TrackAttemptState> attempt;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_attempt_ && active_attempt_->session_gen == expected_gen) {
            attempt = active_attempt_;
        }
    }
    if (!attempt) {
        return false;
    }
    bool suppressed = false;
    {
        std::lock_guard<std::mutex> alk(attempt->mutex);
        if (attempt->fallback_available &&
            (attempt->outcome == TrackAttemptState::Outcome::Restricted ||
             status == EngineStatus::ErrorAuth)) {
            if (attempt->outcome == TrackAttemptState::Outcome::Pending) {
                attempt->outcome = TrackAttemptState::Outcome::Restricted;
            }
            suppressed = true;
        }
    }
    if (suppressed) {
        attempt->cv.notify_all();
    }
    return suppressed;
}

uint64_t CoreAudioTrackPlayer::cancelWorker(std::optional<EngineState> quiesce_state) {
    const uint64_t next_gen = session_gen_.fetch_add(1, std::memory_order_acq_rel) + 1;
    next_gen_.fetch_add(1, std::memory_order_acq_rel);

    {
        std::lock_guard<std::mutex> slock(slot2_mutex_);
        if (engine_) {
            engine_->clearNext();
        }
        std::lock_guard<std::mutex> lock(mutex_);
        prepared_slot_.reset();
        promoted_engine_token_ = 0;
    }

    if (engine_) {
        if (quiesce_state.has_value()) {
            engine_->quiesceOutputForTransition(*quiesce_state);
        } else {
            engine_->cancelPendingLoads();
        }
    }

    wakeAndClearActiveAttempt();
    network::NativeTrafficController::instance().notifyAllWaiters();
    content_delivery::HeadFileManager::wakeAllWaiters();

    std::lock_guard<std::mutex> wlock(worker_mutex_);
    if (stream_worker_.joinable()) {
        stream_worker_.join();
    }
    return next_gen;
}

uint64_t CoreAudioTrackPlayer::beginTrackSession(TrackDescriptor descriptor,
                                                 int64_t start_position_ms,
                                                 PlaybackIntent intent) {
    eos_state_.store(EosTriggerState::Disarmed, std::memory_order_release);
    const uint64_t gen = cancelWorker(EngineState::Loading);
    active_command_seq_.store(
        pending_command_seq_.load(std::memory_order_acquire),
        std::memory_order_release);
    const int64_t dur = descriptor.duration_hint_ms > 0 ? descriptor.duration_hint_ms : 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        active_track_ = std::move(descriptor);
        promoted_engine_token_ = 0;
    }
    authorized_engine_token_.store(0, std::memory_order_release);
    playback_intent_.store(intent, std::memory_order_release);
    duration_hint_ms_.store(dur, std::memory_order_release);
    pending_position_ms_.store(start_position_ms > 0 ? start_position_ms : 0,
                               std::memory_order_release);
    eos_state_.store(EosTriggerState::Armed, std::memory_order_release);
    return gen;
}

bool CoreAudioTrackPlayer::syncEnginePlaybackIntentLocked(
    const network::CancelPredicate& cancel_pred) {
    std::lock_guard<std::mutex> ilock(intent_mutex_);
    if (cancel_pred && cancel_pred()) {
        return false;
    }
    const bool paused_now =
        playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
    if (engine_) {
        engine_->setAutoPlay(!paused_now);
        const EngineState eng_state = static_cast<EngineState>(engine_->getState());
        if (paused_now) {
            if (eng_state == EngineState::Playing || eng_state == EngineState::Prebuffering) {
                engine_->pause();
            }
        } else if (eng_state == EngineState::Paused || eng_state == EngineState::Stopped) {
            engine_->play();
        }
    }
    return paused_now;
}

OggBodyResolveCallback CoreAudioTrackPlayer::makeBodyResolver(
    int32_t fmt,
    std::string fid,
    const network::CancelPredicate& cancel_pred,
    const std::shared_ptr<TrackAttemptState>& attempt,
    network::AcquisitionIntent intent) {
    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;
    const uint64_t expected_session_gen = session_gen_.load(std::memory_order_acquire);

    return [this,
            fmt,
            fid = std::move(fid),
            cancel_pred,
            attempt,
            intent,
            alive_guard,
            expected_session_gen](const network::CancelPredicate& source_cancel)
               -> OggPlayPlayBodyResult {
        const network::CancelPredicate merged_cancel = [cancel_pred, source_cancel]() -> bool {
            return (cancel_pred && cancel_pred()) || (source_cancel && source_cancel());
        };
        const network::CancelPredicate refresh_cancel = [this, alive_guard, expected_session_gen]() -> bool {
            return !alive_guard->load(std::memory_order_acquire) ||
                   session_gen_.load(std::memory_order_acquire) != expected_session_gen;
        };

        OggPlayPlayBodyResult res;
        if (merged_cancel()) {
            if (attempt) {
                {
                    std::lock_guard<std::mutex> alk(attempt->mutex);
                    attempt->outcome = TrackAttemptState::Outcome::Failed;
                }
                attempt->cv.notify_all();
            }
            res.canceled = true;
            return res;
        }

        const auto resolved = file_streamer_.resolveOggStreamForFile(
            fmt, fid, merged_cancel, intent);
        if (merged_cancel()) {
            if (attempt) {
                {
                    std::lock_guard<std::mutex> alk(attempt->mutex);
                    attempt->outcome = TrackAttemptState::Outcome::Failed;
                }
                attempt->cv.notify_all();
            }
            res.canceled = true;
            return res;
        }

        res.restricted = resolved.restricted;
        res.rate_limited = resolved.rate_limited;
        res.http_status = resolved.http_status;
        res.error_status = mapStreamResolutionStatus(resolved);
        if (resolved.hasPlayableUrls()) {
            res.ok = true;
            res.from_disk_cache =
                resolved.is_complete_offline || resolved.is_partial_offline;
            const auto policy = file_streamer_.qualityPolicy();
            res.background_complete_active =
                policy ? policy->settingsSnapshot().background_complete_active_track : true;
            res.cdn_urls = resolved.cdn_urls;
            res.obfuscated_key = resolved.obfuscated_key;
            file_streamer_.recordActiveStreamQuality(fmt, res.from_disk_cache, false);
            {
                std::lock_guard<std::mutex> lock(mutex_);
                if (session_gen_.load(std::memory_order_acquire) == expected_session_gen &&
                    active_track_.has_value()) {
                    active_track_->format_code = fmt;
                    active_track_->from_disk_cache = res.from_disk_cache;
                }
            }
            res.url_refresh_cb = [this, fmt, fid, refresh_cancel]() -> std::vector<std::string> {
                if (refresh_cancel()) {
                    return {};
                }
                const auto refreshed = file_streamer_.refreshOggStreamUrls(
                    fmt, fid, refresh_cancel);
                return refreshed.cdn_urls;
            };
        }

        if (attempt) {
            {
                std::lock_guard<std::mutex> alk(attempt->mutex);
                if (res.ok) {
                    attempt->outcome = TrackAttemptState::Outcome::Ready;
                } else if (res.restricted || res.error_status == EngineStatus::ErrorAuth) {
                    attempt->outcome = TrackAttemptState::Outcome::Restricted;
                } else {
                    attempt->outcome = TrackAttemptState::Outcome::Failed;
                }
            }
            attempt->cv.notify_all();
        }
        return res;
    };
}

bool CoreAudioTrackPlayer::startLocalFile(const std::string& file_path,
                                          int64_t duration_hint_ms,
                                          int64_t start_position_ms,
                                          bool start_paused,
                                          const std::string& track_uri,
                                          const std::string& track_uid) {
    if (!engine_ || file_path.empty()) return false;

    TrackDescriptor desc;
    desc.uri = !track_uri.empty() ? track_uri : file_path;
    desc.uid = track_uid;
    desc.duration_hint_ms = duration_hint_ms > 0 ? duration_hint_ms : 0;
    desc.is_local = true;
    desc.local_path = file_path;

    const PlaybackIntent intent =
        start_paused ? PlaybackIntent::HoldPaused : PlaybackIntent::AutoPlay;
    const uint64_t gen = beginTrackSession(std::move(desc), start_position_ms, intent);

    {
        std::lock_guard<std::mutex> ilock(intent_mutex_);
        engine_->setAutoPlay(!start_paused);
        engine_->setPlaybackSpeed(playback_speed_.load(std::memory_order_acquire));
    }

    const TrackPlayerPhase wait_phase =
        start_paused ? TrackPlayerPhase::Paused : TrackPlayerPhase::Buffering;
    phase_.store(wait_phase, std::memory_order_release);
    notifyStateChanged(wait_phase, TrackPlayerEventReason::Lifecycle);

    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;
    std::lock_guard<std::mutex> wlock(worker_mutex_);
    stream_worker_ = std::thread([this, gen, file_path, duration_hint_ms, alive_guard]() {
        const network::CancelPredicate cancel_pred = [this, gen, alive_guard]() -> bool {
            return !alive_guard->load(std::memory_order_acquire) ||
                   session_gen_.load(std::memory_order_acquire) != gen;
        };
        if (cancel_pred()) return;

        {
            std::lock_guard<std::mutex> ilock(intent_mutex_);
            if (cancel_pred()) return;
            const bool paused_now =
                playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
            engine_->setAutoPlay(!paused_now);
            engine_->setPlaybackSpeed(playback_speed_.load(std::memory_order_acquire));
        }

        uint64_t track_token = 0;
        const EngineStatus st = engine_->loadLocal(
            file_path.c_str(),
            {},
            nullptr,
            duration_hint_ms > 0 ? duration_hint_ms : -1,
            &track_token);
        if (cancel_pred()) return;

        if (st != EngineStatus::Ok) {
            CATP_LOGE("loadLocal failed (%d) for %s", static_cast<int>(st), file_path.c_str());
            if (engine_) {
                engine_->quiesceOutputForTransition(EngineState::Faulted);
            }
            phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
            notifyError(static_cast<int32_t>(st), "Failed to load local audio file: " + file_path);
            notifyStateChanged(TrackPlayerPhase::Faulted, TrackPlayerEventReason::Lifecycle);
            return;
        }

        const int64_t target_pos_ms = pending_position_ms_.exchange(0, std::memory_order_acq_rel);
        if (target_pos_ms > 0) {
            engine_->seekMs(target_pos_ms);
        }

        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (session_gen_.load(std::memory_order_acquire) == gen && active_track_.has_value()) {
                active_track_->engine_token = track_token;
                active_track_->is_local = true;
                active_track_->format_code = -1;
                active_track_->from_disk_cache = false;
            }
        }
        file_streamer_.recordActiveStreamQuality(-1, false, true);

        const bool paused_after = syncEnginePlaybackIntentLocked(cancel_pred);
        if (cancel_pred()) return;

        const TrackPlayerPhase next_phase = paused_after
            ? TrackPlayerPhase::Paused
            : mapEngineStateToPhase(static_cast<EngineState>(engine_->getState()));
        phase_.store(next_phase, std::memory_order_release);
        drift_cv_.notify_all();
        notifyStateChanged(next_phase, TrackPlayerEventReason::Lifecycle);

        schedulePrefetch(gen);
    });

    return true;
}

bool CoreAudioTrackPlayer::startRemoteTrack(const metadata::TrackInfo& info,
                                            int64_t start_position_ms,
                                            bool start_paused,
                                            const std::string& track_uid) {
    if (!engine_) return false;

    TrackDescriptor desc;
    desc.uri = info.uri;
    desc.uid = track_uid;
    desc.duration_hint_ms = info.duration_ms > 0 ? info.duration_ms : 0;
    desc.is_local = false;
    desc.info = info;

    const PlaybackIntent intent =
        start_paused ? PlaybackIntent::HoldPaused : PlaybackIntent::AutoPlay;
    const uint64_t gen = beginTrackSession(std::move(desc), start_position_ms, intent);

    {
        std::lock_guard<std::mutex> ilock(intent_mutex_);
        engine_->setAutoPlay(!start_paused);
        engine_->setPlaybackSpeed(playback_speed_.load(std::memory_order_acquire));
    }

    const TrackPlayerPhase wait_phase =
        start_paused ? TrackPlayerPhase::Paused : TrackPlayerPhase::Buffering;
    phase_.store(wait_phase, std::memory_order_release);
    notifyStateChanged(wait_phase, TrackPlayerEventReason::Lifecycle);

    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;
    std::lock_guard<std::mutex> wlock(worker_mutex_);
    stream_worker_ = std::thread([this, gen, info, start_position_ms, alive_guard]() {
        const network::CancelPredicate cancel_pred = [this, gen, alive_guard]() -> bool {
            return !alive_guard->load(std::memory_order_acquire) ||
                   session_gen_.load(std::memory_order_acquire) != gen;
        };
        if (cancel_pred()) return;

        auto wait_attempt_outcome = [cancel_pred](
            const std::shared_ptr<TrackAttemptState>& attempt) -> TrackAttemptState::Outcome {
            std::unique_lock<std::mutex> alk(attempt->mutex);
            attempt->cv.wait(alk, [&]() {
                return attempt->outcome != TrackAttemptState::Outcome::Pending || cancel_pred();
            });
            return attempt->outcome;
        };

        const auto ogg_candidates = file_streamer_.orderOggCandidatesForSession(info.files);
        bool loaded = false;
        bool used_async_body_stream = false;
        uint64_t async_track_token = 0;
        bool all_head_candidates_restricted = false;

        // Clear pass_through_url episodes without Ogg candidates.
        if (ogg_candidates.empty() && !info.pass_through_url.empty()) {
            {
                std::lock_guard<std::mutex> ilock(intent_mutex_);
                if (cancel_pred()) return;
                engine_->setAutoPlay(
                    playback_intent_.load(std::memory_order_acquire) != PlaybackIntent::HoldPaused);
                engine_->setPlaybackSpeed(playback_speed_.load(std::memory_order_acquire));
            }
            uint64_t track_token = 0;
            const EngineStatus load_st = engine_->loadLocal(
                info.pass_through_url.c_str(),
                {info.pass_through_url},
                nullptr,
                info.duration_ms > 0 ? info.duration_ms : -1,
                &track_token);
            if (cancel_pred()) return;
            if (load_st != EngineStatus::Ok) {
                if (engine_) {
                    engine_->quiesceOutputForTransition(EngineState::Faulted);
                }
                phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
                notifyError(static_cast<int32_t>(load_st),
                            "Audio decoder failed for " + info.uri);
                notifyStateChanged(TrackPlayerPhase::Faulted, TrackPlayerEventReason::Lifecycle);
                return;
            }
            {
                std::lock_guard<std::mutex> lock(mutex_);
                if (session_gen_.load(std::memory_order_acquire) == gen && active_track_.has_value()) {
                    active_track_->engine_token = track_token;
                    active_track_->format_code = -1;
                    active_track_->from_disk_cache = false;
                }
            }
            file_streamer_.recordActiveStreamQuality(-1, false, false);
            loaded = true;
        } else if (start_position_ms <= 0 &&
                   pending_position_ms_.load(std::memory_order_acquire) <= 0 &&
                   network::NativeTrafficController::instance().isOnline() &&
                   !file_streamer_.hasCachedFullTrackStream(info) &&
                   !ogg_candidates.empty()) {
            // Online Chunk 0 Ogg + PlayPlay path: start Chunk 0 immediately (`holdPlayUntilAuthorized=false`)
            // because `IAudioQualityPolicy` already excludes restricted tiers for the session entitlement,
            // and defer Slot 2 prefetch until the active body open finishes (`onBodyAuthorized`).
            bool had_restricted_only = true;
            for (size_t idx = 0; idx < ogg_candidates.size() && !cancel_pred(); ++idx) {
                const auto& cand = ogg_candidates[idx];
                if (idx > 0) {
                    const bool paused_fb =
                        playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
                    const TrackPlayerPhase fb_phase =
                        paused_fb ? TrackPlayerPhase::Paused : TrackPlayerPhase::Buffering;
                    phase_.store(fb_phase, std::memory_order_release);
                    notifyStateChanged(fb_phase, TrackPlayerEventReason::Lifecycle);
                }

                std::string hp = file_streamer_.lookupCachedHeadFile(cand.file_id_hex);
                if (hp.empty()) {
                    hp = file_streamer_.acquireHeadFile(cand.file_id_hex, cancel_pred);
                }
                if (hp.empty() || cancel_pred()) {
                    had_restricted_only = false;
                    continue;
                }

                auto attempt = installAttempt(gen, (idx + 1) < ogg_candidates.size());
                {
                    std::lock_guard<std::mutex> ilock(intent_mutex_);
                    if (cancel_pred()) return;
                    engine_->setAutoPlay(
                        playback_intent_.load(std::memory_order_acquire) != PlaybackIntent::HoldPaused);
                    engine_->setPlaybackSpeed(playback_speed_.load(std::memory_order_acquire));
                }

                uint64_t track_token = 0;
                const EngineStatus head_st = engine_->loadOggPlayPlayTrack(
                    cand.file_id_hex,
                    hp,
                    info.duration_ms > 0 ? info.duration_ms : -1,
                    makeBodyResolver(
                        cand.format,
                        cand.file_id_hex,
                        cancel_pred,
                        attempt,
                        network::AcquisitionIntent::InteractivePlayback),
                    /*holdPlayUntilAuthorized=*/false,
                    &track_token);
                if (cancel_pred()) return;

                if (head_st == EngineStatus::Ok) {
                    const auto out_async = wait_attempt_outcome(attempt);
                    if (cancel_pred()) return;

                    if (out_async == TrackAttemptState::Outcome::Ready) {
                        {
                            std::lock_guard<std::mutex> lock(mutex_);
                            if (session_gen_.load(std::memory_order_acquire) == gen &&
                                active_track_.has_value()) {
                                active_track_->engine_token = track_token;
                                active_track_->format_code = cand.format;
                            }
                        }
                        used_async_body_stream = true;
                        async_track_token = track_token;
                        loaded = true;
                        break;
                    }
                    if (out_async == TrackAttemptState::Outcome::Restricted) {
                        if ((idx + 1) < ogg_candidates.size()) {
                            CATP_LOGW("Ogg candidate fmt=%d restricted for %s; falling back to next bitrate",
                                      static_cast<int>(cand.format),
                                      info.uri.c_str());
                            continue;
                        }
                        return;
                    }
                    // Fatal body error already surfaced via handleEngineStreamFailure.
                    return;
                }

                TrackAttemptState::Outcome sync_out = TrackAttemptState::Outcome::Pending;
                {
                    std::lock_guard<std::mutex> alk(attempt->mutex);
                    sync_out = attempt->outcome;
                }
                if (sync_out == TrackAttemptState::Outcome::Restricted) {
                    CATP_LOGW("Ogg candidate fmt=%d restricted during open for %s; trying next bitrate",
                              static_cast<int>(cand.format),
                              info.uri.c_str());
                    continue;
                }
                had_restricted_only = false;
                break;
            }
            all_head_candidates_restricted = had_restricted_only && !loaded;
        }

        // Offline / cached full stream / initial seek > 0 fallback path.
        if (!loaded && !all_head_candidates_restricted && !cancel_pred()) {
            const auto resolved = file_streamer_.resolveFullTrackStream(
                info, cancel_pred, network::AcquisitionIntent::InteractivePlayback);
            if (cancel_pred()) return;

            if (!resolved.has_value() || !resolved->hasPlayableUrls()) {
                if (!resolved.has_value() && !info.pass_through_url.empty()) {
                    {
                        std::lock_guard<std::mutex> ilock(intent_mutex_);
                        if (cancel_pred()) return;
                        engine_->setAutoPlay(
                            playback_intent_.load(std::memory_order_acquire) != PlaybackIntent::HoldPaused);
                        engine_->setPlaybackSpeed(playback_speed_.load(std::memory_order_acquire));
                    }
                    uint64_t track_token = 0;
                    if (engine_->loadLocal(
                            info.pass_through_url.c_str(),
                            {info.pass_through_url},
                            nullptr,
                            info.duration_ms > 0 ? info.duration_ms : -1,
                            &track_token) == EngineStatus::Ok) {
                        {
                            std::lock_guard<std::mutex> lock(mutex_);
                            if (session_gen_.load(std::memory_order_acquire) == gen &&
                                active_track_.has_value()) {
                                active_track_->engine_token = track_token;
                                active_track_->format_code = -1;
                                active_track_->from_disk_cache = false;
                            }
                        }
                        file_streamer_.recordActiveStreamQuality(-1, false, false);
                        loaded = true;
                    }
                }
                if (!loaded && !cancel_pred()) {
                    const EngineStatus err_status = resolved.has_value()
                        ? mapStreamResolutionStatus(*resolved)
                        : EngineStatus::ErrorIO;
                    const std::string err_msg = (resolved.has_value() && !resolved->error_message.empty())
                        ? resolved->error_message
                        : ("Failed to resolve audio stream for " + info.uri);
                    CATP_LOGE("Stream resolution failed (%d) for %s: %s",
                              static_cast<int>(err_status), info.uri.c_str(), err_msg.c_str());
                    if (engine_) {
                        engine_->quiesceOutputForTransition(EngineState::Faulted);
                    }
                    phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
                    notifyError(static_cast<int32_t>(err_status), err_msg);
                    notifyStateChanged(TrackPlayerPhase::Faulted, TrackPlayerEventReason::Lifecycle);
                    return;
                }
            } else if (!resolved->usesPlayPlay()) {
                const int32_t fmt = resolved->format_code;
                const std::string fid = resolved->file_id_hex;
                const network::CancelPredicate refresh_cancel = [this, alive_guard, gen]() -> bool {
                    return !alive_guard->load(std::memory_order_acquire) ||
                           session_gen_.load(std::memory_order_acquire) != gen;
                };
                spotify::network::UrlRefreshCallback refresh_cb =
                    (!fid.empty() && fmt >= 0)
                        ? spotify::network::UrlRefreshCallback(
                              [this, fmt, fid, refresh_cancel]() -> std::vector<std::string> {
                                  if (refresh_cancel()) return {};
                                  return file_streamer_.refreshOggStreamUrls(
                                      fmt, fid, refresh_cancel).cdn_urls;
                              })
                        : nullptr;
                {
                    std::lock_guard<std::mutex> ilock(intent_mutex_);
                    if (cancel_pred()) return;
                    engine_->setAutoPlay(
                        playback_intent_.load(std::memory_order_acquire) != PlaybackIntent::HoldPaused);
                    engine_->setPlaybackSpeed(playback_speed_.load(std::memory_order_acquire));
                }
                uint64_t track_token = 0;
                const EngineStatus load_st = engine_->loadLocal(
                    resolved->cdn_url.c_str(),
                    resolved->cdn_urls,
                    std::move(refresh_cb),
                    info.duration_ms > 0 ? info.duration_ms : -1,
                    &track_token);
                if (cancel_pred()) return;
                if (load_st != EngineStatus::Ok) {
                    phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
                    notifyError(static_cast<int32_t>(load_st),
                                "Audio decoder failed for " + info.uri);
                    notifyStateChanged(TrackPlayerPhase::Faulted, TrackPlayerEventReason::Lifecycle);
                    return;
                }
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    if (session_gen_.load(std::memory_order_acquire) == gen &&
                        active_track_.has_value()) {
                        active_track_->engine_token = track_token;
                        active_track_->format_code = fmt;
                        active_track_->from_disk_cache = false;
                    }
                }
                file_streamer_.recordActiveStreamQuality(fmt, false, false);
                loaded = true;
            } else {
                const streamer::ResolvedFullStream initial_stream = *resolved;
                const int32_t fmt = initial_stream.format_code;
                const std::string fid = initial_stream.file_id_hex;
                auto attempt = installAttempt(gen, false);
                {
                    std::lock_guard<std::mutex> alk(attempt->mutex);
                    attempt->outcome = TrackAttemptState::Outcome::Ready;
                }
                const network::CancelPredicate refresh_cancel = [this, alive_guard, gen]() -> bool {
                    return !alive_guard->load(std::memory_order_acquire) ||
                           session_gen_.load(std::memory_order_acquire) != gen;
                };
                OggBodyResolveCallback preresolved_cb =
                    [this, initial_stream, fmt, fid, cancel_pred, refresh_cancel](
                        const network::CancelPredicate& source_cancel) -> OggPlayPlayBodyResult {
                        OggPlayPlayBodyResult out;
                        if (cancel_pred() || (source_cancel && source_cancel())) {
                            out.canceled = true;
                            return out;
                        }
                        out.ok = true;
                        out.from_disk_cache =
                            initial_stream.is_complete_offline || initial_stream.is_partial_offline;
                        out.cdn_urls = initial_stream.cdn_urls;
                        out.obfuscated_key = initial_stream.obfuscated_key;
                        out.http_status = initial_stream.http_status;
                        out.url_refresh_cb = [this, fmt, fid, refresh_cancel]() -> std::vector<std::string> {
                            if (refresh_cancel()) return {};
                            return file_streamer_.refreshOggStreamUrls(
                                fmt, fid, refresh_cancel).cdn_urls;
                        };
                        return out;
                    };
                {
                    std::lock_guard<std::mutex> ilock(intent_mutex_);
                    if (cancel_pred()) return;
                    engine_->setAutoPlay(
                        playback_intent_.load(std::memory_order_acquire) != PlaybackIntent::HoldPaused);
                    engine_->setPlaybackSpeed(playback_speed_.load(std::memory_order_acquire));
                }
                const bool from_disk =
                    initial_stream.is_complete_offline || initial_stream.is_partial_offline;
                uint64_t track_token = 0;
                const EngineStatus load_st = engine_->loadOggPlayPlayTrack(
                    fid,
                    initial_stream.head_file_path,
                    info.duration_ms > 0 ? info.duration_ms : -1,
                    std::move(preresolved_cb),
                    /*holdPlayUntilAuthorized=*/false,
                    &track_token);
                if (cancel_pred()) return;
                if (load_st != EngineStatus::Ok) {
                    if (engine_) {
                        engine_->quiesceOutputForTransition(EngineState::Faulted);
                    }
                    phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
                    notifyError(static_cast<int32_t>(load_st),
                                "Audio decoder failed for " + info.uri);
                    notifyStateChanged(TrackPlayerPhase::Faulted, TrackPlayerEventReason::Lifecycle);
                    return;
                }
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    if (session_gen_.load(std::memory_order_acquire) == gen &&
                        active_track_.has_value()) {
                        active_track_->engine_token = track_token;
                        active_track_->format_code = fmt;
                        active_track_->from_disk_cache = from_disk;
                    }
                }
                file_streamer_.recordActiveStreamQuality(fmt, from_disk, false);
                used_async_body_stream = true;
                async_track_token = track_token;
                loaded = true;
            }
        } else if (all_head_candidates_restricted && !cancel_pred()) {
            CATP_LOGE("All Ogg candidates restricted for %s", info.uri.c_str());
            if (engine_) {
                engine_->quiesceOutputForTransition(EngineState::Faulted);
            }
            phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
            notifyError(static_cast<int32_t>(EngineStatus::ErrorAuth),
                        "Spotify stream restricted across all bitrates for " + info.uri);
            notifyStateChanged(TrackPlayerPhase::Faulted, TrackPlayerEventReason::Lifecycle);
            return;
        }

        if (!loaded || cancel_pred()) {
            return;
        }

        const int64_t target_pos_ms =
            pending_position_ms_.exchange(0, std::memory_order_acq_rel);
        if (target_pos_ms > 0) {
            engine_->seekMs(target_pos_ms);
        }

        const bool paused_after = syncEnginePlaybackIntentLocked(cancel_pred);
        if (cancel_pred()) return;

        const TrackPlayerPhase ready_phase = paused_after
            ? TrackPlayerPhase::Paused
            : mapEngineStateToPhase(static_cast<EngineState>(engine_->getState()));
        phase_.store(ready_phase, std::memory_order_release);
        drift_cv_.notify_all();
        notifyStateChanged(ready_phase, TrackPlayerEventReason::Lifecycle);

        if (!used_async_body_stream ||
            (async_track_token != 0 &&
             authorized_engine_token_.load(std::memory_order_acquire) == async_track_token)) {
            schedulePrefetch(gen);
        }
    });

    return true;
}

bool CoreAudioTrackPlayer::tryAdvanceToPreparedOrPromoted(
    const std::string& track_uri,
    const std::string& track_uid,
    int64_t duration_hint_ms,
    int64_t start_position_ms) {
    if (!engine_ || start_position_ms > 0 || track_uri.empty()) {
        return false;
    }

    const uint64_t gen = session_gen_.load(std::memory_order_acquire);
    bool advanced = false;

    // Case 1: AudioEngine already promoted Slot 2 at sample boundary (`TrackTransitionCallback`).
    std::optional<TrackDescriptor> active_desc_after_advance;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (promoted_engine_token_ != 0 &&
            active_track_.has_value() &&
            sameEntryIdentity(*active_track_, track_uri, track_uid)) {
            promoted_engine_token_ = 0;
            if (duration_hint_ms > 0 && active_track_->duration_hint_ms <= 0) {
                active_track_->duration_hint_ms = duration_hint_ms;
                duration_hint_ms_.store(duration_hint_ms, std::memory_order_release);
            }
            active_desc_after_advance = active_track_;
            advanced = true;
        }
    }

    // Case 2: Slot 2 is prepared/queued and not yet promoted (manual switchToPreparedNext).
    if (!advanced) {
        std::lock_guard<std::mutex> slock(slot2_mutex_);
        uint64_t target_token = 0;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (prepared_slot_.has_value() &&
                prepared_slot_->engine_token != 0 &&
                sameEntryIdentity(*prepared_slot_, track_uri, track_uid)) {
                target_token = prepared_slot_->engine_token;
            }
        }
        if (target_token != 0 &&
            engine_->switchToPreparedNext(target_token) == EngineStatus::Ok) {
            std::lock_guard<std::mutex> lock(mutex_);
            if (prepared_slot_.has_value()) {
                active_track_ = std::move(prepared_slot_);
                prepared_slot_.reset();
            }
            promoted_engine_token_ = 0;
            if (active_track_.has_value()) {
                if (duration_hint_ms > 0 && active_track_->duration_hint_ms <= 0) {
                    active_track_->duration_hint_ms = duration_hint_ms;
                }
                duration_hint_ms_.store(
                    active_track_->duration_hint_ms > 0 ? active_track_->duration_hint_ms : 0,
                    std::memory_order_release);
                active_desc_after_advance = active_track_;
            }
            advanced = true;
        }
    }

    if (!advanced) {
        // Case 3: Slot 2 did not match next_track (e.g. concurrent queue mutation).
        invalidateNext();
        return false;
    }

    if (active_desc_after_advance.has_value()) {
        file_streamer_.recordActiveStreamQuality(
            active_desc_after_advance->format_code,
            active_desc_after_advance->from_disk_cache,
            active_desc_after_advance->is_local);
    }

    active_command_seq_.store(
        pending_command_seq_.load(std::memory_order_acquire),
        std::memory_order_release);
    eos_state_.store(EosTriggerState::Armed, std::memory_order_release);
    bool hold_paused = false;
    {
        std::lock_guard<std::mutex> ilock(intent_mutex_);
        hold_paused =
            playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
        if (hold_paused) {
            engine_->setAutoPlay(false);
            engine_->pause();
        } else {
            engine_->setAutoPlay(true);
        }
    }
    const TrackPlayerPhase phase = hold_paused
        ? TrackPlayerPhase::Paused
        : mapEngineStateToPhase(static_cast<EngineState>(engine_->getState()));
    phase_.store(phase, std::memory_order_release);
    drift_cv_.notify_all();
    notifyStateChanged(phase, TrackPlayerEventReason::TrackTransition);
    schedulePrefetch(gen);
    return true;
}

void CoreAudioTrackPlayer::schedulePrefetch(uint64_t expected_session_gen) {
    const uint64_t next_gen = next_gen_.fetch_add(1, std::memory_order_acq_rel) + 1;
    {
        std::lock_guard<std::mutex> lock(prefetch_mutex_);
        prefetch_target_session_gen_ = expected_session_gen;
        prefetch_target_next_gen_ = next_gen;
        prefetch_requested_ = true;
    }
    prefetch_cv_.notify_one();
}

void CoreAudioTrackPlayer::onNextTrackMetadataAvailable(
    const std::string& uri, const metadata::TrackInfo& info) {
    if (!info.hasPlayableSource() || uri.empty()) return;

    PrefetchPeekHandler peek_cb;
    uint64_t gen = session_gen_.load(std::memory_order_acquire);
    bool already_prepared = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!active_track_.has_value()) {
            return;
        }
        if (prepared_slot_.has_value() && prepared_slot_->uri == uri) {
            already_prepared = true;
        }
        peek_cb = peek_next_;
    }
    if (already_prepared || !peek_cb) return;

    const auto next_entry = peek_cb();
    if (next_entry.has_value() && next_entry->uri == uri &&
        session_gen_.load(std::memory_order_acquire) == gen) {
        schedulePrefetch(gen);
    }
}

void CoreAudioTrackPlayer::prefetchWorkerLoop() {
    while (true) {
        uint64_t expected_session_gen = 0;
        uint64_t expected_next_gen = 0;
        {
            std::unique_lock<std::mutex> lock(prefetch_mutex_);
            prefetch_cv_.wait(lock, [this]() {
                return prefetch_stop_ || prefetch_requested_;
            });
            if (prefetch_stop_) {
                return;
            }
            prefetch_requested_ = false;
            expected_session_gen = prefetch_target_session_gen_;
            expected_next_gen = prefetch_target_next_gen_;
        }
        prepareUpcomingTrack(expected_session_gen, expected_next_gen);
    }
}

void CoreAudioTrackPlayer::prepareUpcomingTrack(uint64_t expected_session_gen,
                                                uint64_t expected_next_gen) {
    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;
    const network::CancelPredicate active_session_cancel =
        [this, alive_guard, expected_session_gen]() -> bool {
        return !alive_guard->load(std::memory_order_acquire) ||
               session_gen_.load(std::memory_order_acquire) != expected_session_gen;
    };
    const network::CancelPredicate slot2_cancel =
        [this, alive_guard, expected_session_gen, expected_next_gen]() -> bool {
        return !alive_guard->load(std::memory_order_acquire) ||
               session_gen_.load(std::memory_order_acquire) != expected_session_gen ||
               next_gen_.load(std::memory_order_acquire) != expected_next_gen;
    };
    if (slot2_cancel()) return;

    PrefetchPeekHandler peek_cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        peek_cb = peek_next_;
    }
    if (!peek_cb) return;

    const auto next_entry = peek_cb();
    if (!next_entry.has_value() || next_entry->uri.empty()) {
        // Clear stale Slot 2 when no next track is eligible (e.g. Repeat::Track / EndOfTrack).
        std::lock_guard<std::mutex> slock(slot2_mutex_);
        if (next_gen_.load(std::memory_order_acquire) == expected_next_gen) {
            if (engine_) {
                engine_->clearNext();
            }
            std::lock_guard<std::mutex> lock(mutex_);
            prepared_slot_.reset();
        }
        return;
    }

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (prepared_slot_.has_value() &&
            sameEntryIdentity(*prepared_slot_, next_entry->uri, next_entry->uid)) {
            return;
        }
    }

    if (isLocalEntry(*next_entry)) {
        const std::string local_path = extractLocalPath(*next_entry);
        if (!local_path.empty()) {
            prepareLocalUpcoming(*next_entry,
                                 local_path,
                                 extractDurationHintMs(*next_entry),
                                 expected_session_gen,
                                 expected_next_gen,
                                 slot2_cancel);
        }
        return;
    }

    const bool is_prefetchable =
        next_entry->uri.rfind("spotify:track:", 0) == 0 ||
        next_entry->uri.rfind("spotify:episode:", 0) == 0;
    if (!is_prefetchable) return;

    const auto cached = track_info_provider_.getCached(next_entry->uri);
    if (cached.has_value() && cached->hasPlayableSource()) {
        prepareRemoteUpcoming(*next_entry,
                              *cached,
                              expected_session_gen,
                              expected_next_gen,
                              slot2_cancel,
                              active_session_cancel);
    } else if (!cached.has_value() ||
               (!cached->track_v4_resolved && !cached->episode_v4_resolved)) {
        track_info_provider_.requestResolution(
            next_entry->uri,
            network::AcquisitionIntent::BackgroundPrefetch);
    }
}

void CoreAudioTrackPlayer::prepareLocalUpcoming(
    const context_view::Entry& next_entry,
    const std::string& local_path,
    int64_t duration_hint_ms,
    uint64_t expected_session_gen,
    uint64_t expected_next_gen,
    const network::CancelPredicate& slot2_cancel_pred) {
    if (!engine_ || slot2_cancel_pred()) return;

    std::lock_guard<std::mutex> slock(slot2_mutex_);
    if (slot2_cancel_pred()) return;

    uint64_t next_token = 0;
    const EngineStatus st = engine_->prepareNextLocal(
        local_path.c_str(),
        {},
        nullptr,
        &next_token,
        duration_hint_ms > 0 ? duration_hint_ms : -1);
    if (st != EngineStatus::Ok || next_token == 0 || slot2_cancel_pred()) {
        engine_->clearNext();
        return;
    }

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (session_gen_.load(std::memory_order_acquire) != expected_session_gen ||
            next_gen_.load(std::memory_order_acquire) != expected_next_gen) {
            engine_->clearNext();
            return;
        }
        TrackDescriptor desc;
        desc.uri = next_entry.uri;
        desc.uid = next_entry.uid;
        desc.duration_hint_ms = duration_hint_ms > 0 ? duration_hint_ms : 0;
        desc.is_local = true;
        desc.local_path = local_path;
        desc.engine_token = next_token;
        prepared_slot_ = std::move(desc);
    }
    engine_->queueNext(next_token);
}

void CoreAudioTrackPlayer::prepareRemoteUpcoming(
    const context_view::Entry& next_entry,
    const metadata::TrackInfo& info,
    uint64_t expected_session_gen,
    uint64_t expected_next_gen,
    const network::CancelPredicate& slot2_cancel_pred,
    const network::CancelPredicate& active_session_cancel_pred) {
    if (!engine_ || slot2_cancel_pred()) return;

    const auto ogg_candidates = file_streamer_.orderOggCandidatesForSession(info.files);

    if (ogg_candidates.empty() && !info.pass_through_url.empty()) {
        std::lock_guard<std::mutex> slock(slot2_mutex_);
        if (slot2_cancel_pred()) return;
        uint64_t next_token = 0;
        if (engine_->prepareNextLocal(
                info.pass_through_url.c_str(),
                {info.pass_through_url},
                nullptr,
                &next_token,
                info.duration_ms > 0 ? info.duration_ms : -1) == EngineStatus::Ok &&
            next_token != 0 && !slot2_cancel_pred()) {
            TrackDescriptor desc;
            desc.uri = next_entry.uri;
            desc.uid = next_entry.uid;
            desc.duration_hint_ms = info.duration_ms > 0 ? info.duration_ms : 0;
            desc.info = info;
            desc.engine_token = next_token;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                prepared_slot_ = std::move(desc);
            }
            engine_->queueNext(next_token);
        } else {
            engine_->clearNext();
        }
        return;
    }

    // Pre-resolve Chunk 0 + /storage-resolve + /playplay BEFORE arming Slot 2.
    std::string chosen_head;
    std::optional<streamer::ResolvedFullStream> pre_resolved;

    if (!file_streamer_.hasCachedFullTrackStream(info) &&
        network::NativeTrafficController::instance().isOnline() &&
        !ogg_candidates.empty()) {
        for (const auto& cand : ogg_candidates) {
            if (slot2_cancel_pred()) return;
            std::string hp = file_streamer_.lookupCachedHeadFile(cand.file_id_hex);
            if (hp.empty()) {
                hp = file_streamer_.acquireHeadFile(cand.file_id_hex, slot2_cancel_pred);
            }
            if (hp.empty() || slot2_cancel_pred()) continue;

            const auto stream = file_streamer_.resolveOggStreamForFile(
                cand.format,
                cand.file_id_hex,
                slot2_cancel_pred,
                network::AcquisitionIntent::BackgroundPrefetch);
            if (slot2_cancel_pred()) return;
            if (stream.restricted) {
                continue;
            }
            if (stream.hasPlayableUrls()) {
                chosen_head = std::move(hp);
                pre_resolved = stream;
                break;
            }
            break;
        }
    }

    if (!pre_resolved.has_value() && !slot2_cancel_pred()) {
        pre_resolved = file_streamer_.resolveFullTrackStream(
            info, slot2_cancel_pred, network::AcquisitionIntent::BackgroundPrefetch);
    }

    if (slot2_cancel_pred() || !pre_resolved.has_value() || !pre_resolved->hasPlayableUrls()) {
        return;
    }

    const int32_t fmt = pre_resolved->format_code;
    const std::string fid = pre_resolved->file_id_hex;
    spotify::network::UrlRefreshCallback refresh_cb =
        (!fid.empty() && fmt >= 0)
            ? spotify::network::UrlRefreshCallback(
                  [this, fmt, fid, active_session_cancel_pred]() -> std::vector<std::string> {
                      if (active_session_cancel_pred()) return {};
                      return file_streamer_.refreshOggStreamUrls(
                          fmt, fid, active_session_cancel_pred).cdn_urls;
                  })
            : nullptr;

    std::lock_guard<std::mutex> slock(slot2_mutex_);
    if (slot2_cancel_pred()) return;

    uint64_t next_token = 0;
    EngineStatus st = EngineStatus::ErrorIO;
    if (!pre_resolved->usesPlayPlay()) {
        st = engine_->prepareNextLocal(
            pre_resolved->cdn_url.c_str(),
            pre_resolved->cdn_urls,
            std::move(refresh_cb),
            &next_token,
            info.duration_ms > 0 ? info.duration_ms : -1);
    } else {
        const streamer::ResolvedFullStream captured_stream = *pre_resolved;
        OggBodyResolveCallback slot2_body_cb =
            [captured_stream, refresh_cb = std::move(refresh_cb), active_session_cancel_pred](
                const network::CancelPredicate& source_cancel) -> OggPlayPlayBodyResult {
                OggPlayPlayBodyResult out;
                if (active_session_cancel_pred() || (source_cancel && source_cancel())) {
                    out.canceled = true;
                    return out;
                }
                out.ok = true;
                out.from_disk_cache =
                    captured_stream.is_complete_offline || captured_stream.is_partial_offline;
                out.cdn_urls = captured_stream.cdn_urls;
                out.obfuscated_key = captured_stream.obfuscated_key;
                out.http_status = captured_stream.http_status;
                out.url_refresh_cb = refresh_cb;
                return out;
            };
        st = engine_->prepareNextOggPlayPlayTrack(
            fid,
            chosen_head,
            info.duration_ms > 0 ? info.duration_ms : -1,
            std::move(slot2_body_cb),
            &next_token);
    }

    if (st != EngineStatus::Ok || next_token == 0 || slot2_cancel_pred()) {
        engine_->clearNext();
        return;
    }

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (session_gen_.load(std::memory_order_acquire) != expected_session_gen ||
            next_gen_.load(std::memory_order_acquire) != expected_next_gen) {
            engine_->clearNext();
            return;
        }
        TrackDescriptor desc;
        desc.uri = next_entry.uri;
        desc.uid = next_entry.uid;
        desc.duration_hint_ms = info.duration_ms > 0 ? info.duration_ms : 0;
        desc.format_code = fmt;
        desc.from_disk_cache =
            pre_resolved->is_complete_offline || pre_resolved->is_partial_offline;
        desc.info = info;
        desc.engine_token = next_token;
        prepared_slot_ = std::move(desc);
    }
    engine_->queueNext(next_token);
}

void CoreAudioTrackPlayer::driftSyncWorkerLoop() {
    while (true) {
        {
            std::unique_lock<std::mutex> lock(drift_mutex_);
            drift_cv_.wait(lock, [this]() {
                return drift_stop_ ||
                       phase_.load(std::memory_order_acquire) == TrackPlayerPhase::Playing;
            });
            if (drift_stop_) {
                return;
            }
            const uint64_t seq_before = drift_wake_seq_;
            const bool interrupted = drift_cv_.wait_for(
                lock, kDriftSyncInterval, [this, seq_before]() {
                    return drift_stop_ ||
                           drift_wake_seq_ != seq_before ||
                           phase_.load(std::memory_order_acquire) != TrackPlayerPhase::Playing;
                });
            if (drift_stop_) {
                return;
            }
            if (interrupted ||
                phase_.load(std::memory_order_acquire) != TrackPlayerPhase::Playing) {
                continue;
            }
        }
        notifyStateChanged(TrackPlayerPhase::Playing, TrackPlayerEventReason::DriftSync);
    }
}

void CoreAudioTrackPlayer::stop() {
    eos_state_.store(EosTriggerState::Disarmed, std::memory_order_release);
    (void)cancelWorker(EngineState::Idle);
    {
        std::lock_guard<std::mutex> ilock(intent_mutex_);
        if (engine_) {
            engine_->stop();
        }
    }
    active_command_seq_.store(
        pending_command_seq_.load(std::memory_order_acquire),
        std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(mutex_);
        active_track_.reset();
        prepared_slot_.reset();
        promoted_engine_token_ = 0;
    }
    duration_hint_ms_.store(0, std::memory_order_release);
    pending_position_ms_.store(0, std::memory_order_release);
    phase_.store(TrackPlayerPhase::Idle, std::memory_order_release);
    drift_cv_.notify_all();
}

bool CoreAudioTrackPlayer::pause() {
    {
        std::lock_guard<std::mutex> ilock(intent_mutex_);
        playback_intent_.store(PlaybackIntent::HoldPaused, std::memory_order_release);
        if (!engine_) return false;
        engine_->setAutoPlay(false);
        engine_->pause();
        active_command_seq_.store(
            pending_command_seq_.load(std::memory_order_acquire),
            std::memory_order_release);
        phase_.store(TrackPlayerPhase::Paused, std::memory_order_release);
    }
    {
        std::lock_guard<std::mutex> dlock(drift_mutex_);
        ++drift_wake_seq_;
    }
    drift_cv_.notify_all();
    notifyStateChanged(TrackPlayerPhase::Paused, TrackPlayerEventReason::Lifecycle);
    return true;
}

bool CoreAudioTrackPlayer::resume() {
    bool needs_restart = false;
    TrackPlayerPhase next_phase = TrackPlayerPhase::Buffering;
    {
        std::lock_guard<std::mutex> ilock(intent_mutex_);
        if (!engine_) return false;
        playback_intent_.store(PlaybackIntent::AutoPlay, std::memory_order_release);
        eos_state_.store(EosTriggerState::Armed, std::memory_order_release);

        const TrackPlayerPhase cur_phase = phase_.load(std::memory_order_acquire);
        const EngineState eng_state = static_cast<EngineState>(engine_->getState());
        if (cur_phase == TrackPlayerPhase::Idle ||
            cur_phase == TrackPlayerPhase::Faulted ||
            eng_state == EngineState::Idle ||
            eng_state == EngineState::Faulted ||
            eng_state == EngineState::Uninitialized) {
            needs_restart = true;
        } else {
            engine_->setAutoPlay(true);
            if (eng_state == EngineState::Loading ||
                eng_state == EngineState::Prebuffering) {
                next_phase = TrackPlayerPhase::Buffering;
            } else {
                const EngineStatus play_st = engine_->play();
                const EngineState after_state =
                    static_cast<EngineState>(engine_->getState());
                if (play_st == EngineStatus::ErrorInvalidState ||
                    after_state == EngineState::Idle ||
                    after_state == EngineState::Faulted ||
                    after_state == EngineState::Uninitialized) {
                    needs_restart = true;
                } else {
                    next_phase = mapEngineStateToPhase(after_state);
                }
            }
            if (!needs_restart) {
                active_command_seq_.store(
                    pending_command_seq_.load(std::memory_order_acquire),
                    std::memory_order_release);
                phase_.store(next_phase, std::memory_order_release);
            }
        }
    }

    if (needs_restart) {
        std::optional<TrackDescriptor> track_snap;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            track_snap = active_track_;
        }
        if (!track_snap.has_value()) {
            return false;
        }
        const int64_t restart_pos_ms = std::max<int64_t>(
            0, std::max(pending_position_ms_.load(std::memory_order_acquire),
                        engine_->getPositionMs()));
        if (track_snap->is_local) {
            return startLocalFile(track_snap->local_path,
                                  track_snap->duration_hint_ms,
                                  restart_pos_ms,
                                  false,
                                  track_snap->uri,
                                  track_snap->uid);
        }
        if (!track_snap->info.has_value()) {
            return false;
        }
        return startRemoteTrack(*track_snap->info,
                                restart_pos_ms,
                                false,
                                track_snap->uid);
    }

    drift_cv_.notify_all();
    notifyStateChanged(next_phase, TrackPlayerEventReason::Lifecycle);
    return true;
}

bool CoreAudioTrackPlayer::seek(int64_t position_ms) {
    if (!engine_) return false;
    const int64_t clamped_pos = position_ms >= 0 ? position_ms : 0;

    std::lock_guard<std::mutex> ilock(intent_mutex_);
    active_command_seq_.store(
        pending_command_seq_.load(std::memory_order_acquire),
        std::memory_order_release);
    const EngineState eng_state = static_cast<EngineState>(engine_->getState());
    if (eng_state == EngineState::Idle ||
        eng_state == EngineState::Loading ||
        eng_state == EngineState::Uninitialized) {
        pending_position_ms_.store(clamped_pos, std::memory_order_release);
        eos_state_.store(EosTriggerState::Armed, std::memory_order_release);
        return true;
    }
    eos_state_.store(EosTriggerState::Armed, std::memory_order_release);
    const EngineStatus st = engine_->seekMs(clamped_pos);
    if (st == EngineStatus::Ok) {
        pending_position_ms_.store(0, std::memory_order_release);
        {
            std::lock_guard<std::mutex> dlock(drift_mutex_);
            ++drift_wake_seq_;
        }
        drift_cv_.notify_all();
    }
    return st == EngineStatus::Ok;
}

void CoreAudioTrackPlayer::setPlaybackSpeed(double speed) {
    const double clamped = normalizePlaybackSpeed(speed);
    playback_speed_.store(clamped, std::memory_order_release);
    if (engine_) {
        engine_->setPlaybackSpeed(clamped);
    }
    bool has_active = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        has_active = active_track_.has_value();
    }
    if (has_active && phase_.load(std::memory_order_acquire) != TrackPlayerPhase::Idle) {
        {
            std::lock_guard<std::mutex> dlock(drift_mutex_);
            ++drift_wake_seq_;
        }
        drift_cv_.notify_all();
        notifyStateChanged(getPhase(), TrackPlayerEventReason::SpeedChanged);
    }
}

void CoreAudioTrackPlayer::invalidateNext() {
    next_gen_.fetch_add(1, std::memory_order_acq_rel);
    {
        std::lock_guard<std::mutex> slock(slot2_mutex_);
        if (engine_) {
            engine_->clearNext();
        }
        std::lock_guard<std::mutex> lock(mutex_);
        prepared_slot_.reset();
    }
    network::NativeTrafficController::instance().notifyAllWaiters();
    content_delivery::HeadFileManager::wakeAllWaiters();
}

int64_t CoreAudioTrackPlayer::getPositionMs() const {
    if (!engine_) return 0;
    const auto ph = phase_.load(std::memory_order_acquire);
    if (ph == TrackPlayerPhase::Idle) {
        return 0;
    }
    const EngineState eng_state = static_cast<EngineState>(engine_->getState());
    if (eng_state == EngineState::Idle ||
        eng_state == EngineState::Loading ||
        eng_state == EngineState::Uninitialized) {
        return pending_position_ms_.load(std::memory_order_acquire);
    }
    return engine_->getPositionMs();
}

int64_t CoreAudioTrackPlayer::getDurationMs() const {
    if (engine_) {
        if (engine_->hasAuthoritativeDuration()) {
            const int64_t auth_dur = engine_->getDurationMs();
            if (auth_dur > 0) return auth_dur;
        }
        const int64_t hint_dur = duration_hint_ms_.load(std::memory_order_acquire);
        if (hint_dur > 0) return hint_dur;
        const int64_t eng_dur = engine_->getDurationMs();
        if (eng_dur > 0) return eng_dur;
    }
    return duration_hint_ms_.load(std::memory_order_acquire);
}

double CoreAudioTrackPlayer::getPlaybackSpeed() const {
    return playback_speed_.load(std::memory_order_acquire);
}

TrackPlayerPhase CoreAudioTrackPlayer::getPhase() const {
    return phase_.load(std::memory_order_acquire);
}

TrackPlayerState CoreAudioTrackPlayer::getStateSnapshot() const {
    TrackPlayerState st;
    st.phase = phase_.load(std::memory_order_acquire);
    st.position_ms = getPositionMs();
    st.duration_ms = getDurationMs();
    st.playback_speed =
        (st.phase == TrackPlayerPhase::Playing)
            ? playback_speed_.load(std::memory_order_acquire)
            : 0.0;
    st.command_seq = active_command_seq_.load(std::memory_order_acquire);
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_track_.has_value()) {
            st.track_uri = active_track_->uri;
            st.track_uid = active_track_->uid;
        }
    }
    return st;
}

bool CoreAudioTrackPlayer::sameEntryIdentity(const TrackDescriptor& desc,
                                             const std::string& uri,
                                             const std::string& uid) {
    if (desc.uri != uri) return false;
    if (!desc.uid.empty() && !uid.empty() && desc.uid != uid) {
        return false;
    }
    return true;
}

EngineStatus CoreAudioTrackPlayer::mapStreamResolutionStatus(
    const streamer::ResolvedFullStream& resolved) noexcept {
    if (resolved.isOffline()) return EngineStatus::ErrorOffline;
    if (resolved.isTimeout()) return EngineStatus::ErrorTimeout;
    if (resolved.isAuthOrRestricted() || resolved.restricted) return EngineStatus::ErrorAuth;
    if (resolved.status == streamer::StreamResolutionStatus::Canceled) {
        return EngineStatus::ErrorStream;
    }
    return EngineStatus::ErrorIO;
}

bool CoreAudioTrackPlayer::isLocalEntry(const context_view::Entry& track) {
    if (track.uri.rfind("spotify:local:", 0) == 0 ||
        track.uri.rfind("file://", 0) == 0 ||
        (!track.uri.empty() && track.uri[0] == '/')) {
        return true;
    }
    const auto it_local = track.metadata.find("is_local");
    if (it_local != track.metadata.end() &&
        (it_local->second == "true" || it_local->second == "True" || it_local->second == "1")) {
        return true;
    }
    const auto it_path = track.metadata.find("local_file_path");
    return it_path != track.metadata.end() && !it_path->second.empty();
}

std::string CoreAudioTrackPlayer::extractLocalPath(const context_view::Entry& track) {
    const auto it = track.metadata.find("local_file_path");
    if (it != track.metadata.end() && !it->second.empty()) {
        if (it->second.rfind("file://", 0) == 0) {
            return it->second.substr(7);
        }
        return it->second;
    }
    if (track.uri.rfind("file://", 0) == 0) {
        return track.uri.substr(7);
    }
    if (!track.uri.empty() && track.uri[0] == '/') {
        return track.uri;
    }
    return {};
}

int64_t CoreAudioTrackPlayer::extractDurationHintMs(const context_view::Entry& track) {
    const auto it = track.metadata.find("duration");
    if (it == track.metadata.end() || it->second.empty()) return 0;
    char* end_ptr = nullptr;
    const long long val = std::strtoll(it->second.c_str(), &end_ptr, 10);
    if (end_ptr == it->second.c_str() || val <= 0) return 0;
    return static_cast<int64_t>(val);
}

} // namespace spotify::player::rendering
