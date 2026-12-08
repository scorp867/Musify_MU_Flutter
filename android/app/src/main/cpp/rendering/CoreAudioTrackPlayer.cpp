#include "CoreAudioTrackPlayer.h"

#include "../content_delivery/HeadFileManager.h"
#include "../network/NativeTrafficController.h"

#include <android/log.h>
#include <future>
#include <sys/stat.h>

#define CATP_LOG_TAG "MusifyCoreAudioPlayer"
#define CATP_LOGI(...) __android_log_print(ANDROID_LOG_INFO, CATP_LOG_TAG, __VA_ARGS__)
#define CATP_LOGW(...) __android_log_print(ANDROID_LOG_WARN, CATP_LOG_TAG, __VA_ARGS__)
#define CATP_LOGE(...) __android_log_print(ANDROID_LOG_ERROR, CATP_LOG_TAG, __VA_ARGS__)

namespace spotify::player::rendering {

namespace {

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

} // namespace

CoreAudioTrackPlayer::CoreAudioTrackPlayer(
    AudioEngine* engine,
    streamer::FileStreamerImpl& file_streamer,
    metadata::TrackInfoProvider& track_info_provider)
    : engine_(engine),
      file_streamer_(file_streamer),
      track_info_provider_(track_info_provider) {
    if (engine_) {
        engine_->setEosCallback([this, alive_guard = alive_flag_]() {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            // Gate EOS on a session-scoped latch rather than phase_ == Stopped,
            // because EngineState::Stopped state callbacks run independently and
            // must not silence EndOfTrack advancement.
            if (eos_state_.exchange(EosTriggerState::Disarmed, std::memory_order_acq_rel) !=
                EosTriggerState::Armed) {
                return;
            }
            phase_.store(TrackPlayerPhase::Stopped, std::memory_order_release);
            EosHandler cb;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                cb = on_eos_;
            }
            if (cb) {
                cb();
            } else {
                notifyPhaseChanged(TrackPlayerPhase::Stopped);
            }
        });
        engine_->setStreamFailureCallback([this, alive_guard = alive_flag_](const std::string& reason) {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            std::shared_ptr<TrackAttemptState> attempt;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                attempt = active_attempt_;
            }
            if (attempt) {
                std::lock_guard<std::mutex> alk(attempt->mutex);
                if (attempt->outcome == TrackAttemptState::Outcome::Restricted &&
                    attempt->fallback_available) {
                    CATP_LOGW("Async candidate restricted (%s); pausing for bitrate fallback",
                              reason.c_str());
                    engine_->pause();
                    return;
                }
            }
            eos_state_.store(EosTriggerState::Disarmed, std::memory_order_release);
            engine_->pause();
            phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
            ErrorHandler err_cb;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                err_cb = on_error_;
            }
            if (err_cb) {
                err_cb(-2, reason);
            }
            notifyPhaseChanged(TrackPlayerPhase::Faulted);
        });
        engine_->setStateCallback([this](EngineState eng_state) {
            if (!alive_flag_->load(std::memory_order_acquire)) return;
            const TrackPlayerPhase mapped = mapEngineStateToPhase(eng_state);
            phase_.store(mapped, std::memory_order_release);
            notifyPhaseChanged(mapped);
        });
    }
}

CoreAudioTrackPlayer::~CoreAudioTrackPlayer() {
    alive_flag_->store(false, std::memory_order_release);
    if (engine_) {
        engine_->setStateCallback(nullptr);
        engine_->setEosCallback(nullptr);
        engine_->setStreamFailureCallback(nullptr);
    }
    stop();
}

void CoreAudioTrackPlayer::setHandlers(EosHandler on_eos,
                                       StateNotifyHandler on_phase_changed,
                                       ErrorHandler on_error,
                                       PrefetchPeekHandler peek_next) {
    std::lock_guard<std::mutex> lock(mutex_);
    on_eos_ = std::move(on_eos);
    on_phase_changed_ = std::move(on_phase_changed);
    on_error_ = std::move(on_error);
    peek_next_ = std::move(peek_next);
}

void CoreAudioTrackPlayer::notifyPhaseChanged(TrackPlayerPhase phase) {
    StateNotifyHandler phase_cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        phase_cb = on_phase_changed_;
    }
    if (phase_cb) {
        phase_cb(phase);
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

uint64_t CoreAudioTrackPlayer::cancelWorker(std::optional<EngineState> quiesce_state) {
    const uint64_t next_gen = session_gen_.fetch_add(1, std::memory_order_acq_rel) + 1;
    // Silence hardware output BEFORE waking/joining stream_worker_ so any active previous
    // track cannot keep playing during metadata/head-cache checks or worker teardown.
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

uint64_t CoreAudioTrackPlayer::beginTrackSession(std::optional<metadata::TrackInfo> info,
                                                 int64_t duration_hint_ms,
                                                 int64_t start_position_ms,
                                                 PlaybackIntent intent) {
    eos_state_.store(EosTriggerState::Disarmed, std::memory_order_release);
    const uint64_t gen = cancelWorker(EngineState::Loading);
    {
        std::lock_guard<std::mutex> lock(mutex_);
        current_info_ = std::move(info);
    }
    playback_intent_.store(intent, std::memory_order_release);
    duration_hint_ms_.store(duration_hint_ms > 0 ? duration_hint_ms : 0, std::memory_order_release);
    pending_position_ms_.store(start_position_ms > 0 ? start_position_ms : 0, std::memory_order_release);
    eos_state_.store(EosTriggerState::Armed, std::memory_order_release);
    return gen;
}

bool CoreAudioTrackPlayer::startLocalFile(const std::string& file_path,
                                          int64_t duration_hint_ms,
                                          int64_t start_position_ms,
                                          bool start_paused) {
    if (!engine_ || file_path.empty()) return false;

    const PlaybackIntent intent =
        start_paused ? PlaybackIntent::HoldPaused : PlaybackIntent::AutoPlay;
    const uint64_t gen = beginTrackSession(
        std::nullopt, duration_hint_ms, start_position_ms, intent);

    engine_->stop();
    const TrackPlayerPhase wait_phase =
        start_paused ? TrackPlayerPhase::Paused : TrackPlayerPhase::Buffering;
    phase_.store(wait_phase, std::memory_order_release);
    notifyPhaseChanged(wait_phase);

    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;
    std::lock_guard<std::mutex> wlock(worker_mutex_);
    stream_worker_ = std::thread([this, gen, file_path, alive_guard]() {
        const network::CancelPredicate cancel_pred = [this, gen, alive_guard]() -> bool {
            return !alive_guard->load(std::memory_order_acquire) ||
                   session_gen_.load(std::memory_order_acquire) != gen;
        };
        if (cancel_pred()) {
            return;
        }

        const bool paused_now =
            playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
        engine_->setAutoPlay(!paused_now);
        const EngineStatus st = engine_->loadLocal(file_path.c_str());

        if (session_gen_.load(std::memory_order_acquire) != gen) {
            return;
        }

        if (st != EngineStatus::Ok) {
            CATP_LOGE("loadLocal failed (%d) for %s", static_cast<int>(st), file_path.c_str());
            phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
            ErrorHandler err_cb;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                err_cb = on_error_;
            }
            if (err_cb) {
                err_cb(static_cast<int32_t>(st), "Failed to load local audio file: " + file_path);
            }
            return;
        }

        const int64_t target_pos_ms = pending_position_ms_.exchange(0, std::memory_order_acq_rel);
        if (target_pos_ms > 0) {
            engine_->seekMs(target_pos_ms);
        }

        const bool paused_after =
            playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
        const TrackPlayerPhase next_phase = paused_after
            ? TrackPlayerPhase::Paused
            : mapEngineStateToPhase(static_cast<EngineState>(engine_->getState()));
        phase_.store(next_phase, std::memory_order_release);
        notifyPhaseChanged(next_phase);

        if (!cancel_pred()) {
            prefetchUpcomingTrack(cancel_pred);
        }
    });

    return true;
}

bool CoreAudioTrackPlayer::startRemoteTrack(const metadata::TrackInfo& info,
                                            int64_t start_position_ms,
                                            bool start_paused) {
    if (!engine_) return false;

    const PlaybackIntent intent =
        start_paused ? PlaybackIntent::HoldPaused : PlaybackIntent::AutoPlay;
    const uint64_t gen = beginTrackSession(
        info, info.duration_ms, start_position_ms, intent);

    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;
    const network::CancelPredicate cancel_pred = [this, gen, alive_guard]() -> bool {
        return !alive_guard->load(std::memory_order_acquire) ||
               session_gen_.load(std::memory_order_acquire) != gen;
    };

    auto install_attempt = [this, cancel_pred](bool has_fallback)
        -> std::shared_ptr<TrackAttemptState> {
        auto attempt = std::make_shared<TrackAttemptState>();
        attempt->fallback_available = has_fallback;
        if (!cancel_pred()) {
            std::lock_guard<std::mutex> lock(mutex_);
            active_attempt_ = attempt;
        }
        return attempt;
    };

    auto make_body_resolver = [this, cancel_pred](
        int32_t fmt,
        std::string fid,
        const std::shared_ptr<TrackAttemptState>& attempt) -> OggBodyResolveCallback {
        return [this, fmt, fid = std::move(fid), cancel_pred, attempt](
                   const network::CancelPredicate& source_cancel) -> OggPlayPlayBodyResult {
            const network::CancelPredicate merged_cancel = [cancel_pred, source_cancel]() -> bool {
                return cancel_pred() || (source_cancel && source_cancel());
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
                fmt, fid, merged_cancel, network::AcquisitionIntent::InteractivePlayback);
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
            if (resolved.hasPlayableUrls()) {
                res.ok = true;
                res.cdn_urls = resolved.cdn_urls;
                res.obfuscated_key = resolved.obfuscated_key;
                res.url_refresh_cb = [this, fmt, fid, cancel_pred]() -> std::vector<std::string> {
                    if (cancel_pred()) {
                        return {};
                    }
                    const auto refreshed = file_streamer_.resolveOggStreamForFile(
                        fmt, fid, cancel_pred, network::AcquisitionIntent::InteractivePlayback);
                    return refreshed.cdn_urls;
                };
            }
            if (attempt) {
                {
                    std::lock_guard<std::mutex> alk(attempt->mutex);
                    if (res.ok) {
                        attempt->outcome = TrackAttemptState::Outcome::Ready;
                    } else if (res.restricted) {
                        attempt->outcome = TrackAttemptState::Outcome::Restricted;
                    } else {
                        attempt->outcome = TrackAttemptState::Outcome::Failed;
                    }
                }
                attempt->cv.notify_all();
            }
            return res;
        };
    };

    const auto ogg_candidates = file_streamer_.orderOggCandidatesForSession(info.files);
    const std::string cache_dir = file_streamer_.currentCacheDir();

    // Speculative cached head shortcut ONLY for the top preferred Ogg candidate
    // so an older cached lower-bitrate head never preempts a freshly available 320 kbps stream.
    bool head_started = false;
    size_t fallback_start_idx = 0;
    std::shared_ptr<TrackAttemptState> initial_attempt;
    if (start_position_ms <= 0 && !ogg_candidates.empty()) {
        const auto& top_cand = ogg_candidates.front();
        const std::string cached_head_path = cache_dir + "/heads/" + top_cand.file_id_hex + ".ogg";
        struct stat st{};
        if (::stat(cached_head_path.c_str(), &st) == 0 && st.st_size >= 512) {
            initial_attempt = install_attempt(ogg_candidates.size() > 1);
            engine_->setAutoPlay(!start_paused);
            const EngineStatus head_st = engine_->loadOggPlayPlayTrack(
                top_cand.file_id_hex,
                cached_head_path,
                info.duration_ms > 0 ? info.duration_ms : -1,
                make_body_resolver(top_cand.format, top_cand.file_id_hex, initial_attempt));
            if (head_st == EngineStatus::Ok) {
                head_started = true;
                const TrackPlayerPhase initial_phase = start_paused
                    ? TrackPlayerPhase::Paused
                    : mapEngineStateToPhase(static_cast<EngineState>(engine_->getState()));
                phase_.store(initial_phase, std::memory_order_release);
                notifyPhaseChanged(initial_phase);
                CATP_LOGI("Started cached Chunk 0 Ogg head immediately for %s (fmt=%d fileId=%s)",
                          info.uri.c_str(),
                          static_cast<int>(top_cand.format),
                          top_cand.file_id_hex.c_str());
            } else {
                CATP_LOGW("Cached head load failed (%d) for %s (fileId=%s)",
                          static_cast<int>(head_st),
                          info.uri.c_str(),
                          top_cand.file_id_hex.c_str());
                std::lock_guard<std::mutex> alk(initial_attempt->mutex);
                if (initial_attempt->outcome == TrackAttemptState::Outcome::Restricted) {
                    fallback_start_idx = 1;
                }
                initial_attempt.reset();
            }
        }
    }

    if (!head_started) {
        engine_->stop();
        const TrackPlayerPhase wait_phase =
            start_paused ? TrackPlayerPhase::Paused : TrackPlayerPhase::Buffering;
        phase_.store(wait_phase, std::memory_order_release);
        notifyPhaseChanged(wait_phase);
    }

    std::lock_guard<std::mutex> wlock(worker_mutex_);
    stream_worker_ = std::thread([this, info, ogg_candidates, head_started,
                                  fallback_start_idx, initial_attempt,
                                  alive_guard, cancel_pred,
                                  install_attempt, make_body_resolver]() {
        auto wait_attempt_outcome = [cancel_pred](
            const std::shared_ptr<TrackAttemptState>& attempt) -> TrackAttemptState::Outcome {
            std::unique_lock<std::mutex> alk(attempt->mutex);
            attempt->cv.wait(alk, [&]() {
                return attempt->outcome != TrackAttemptState::Outcome::Pending || cancel_pred();
            });
            return attempt->outcome;
        };

        size_t cand_start = fallback_start_idx;
        if (head_started && initial_attempt) {
            const auto out0 = wait_attempt_outcome(initial_attempt);
            if (cancel_pred()) {
                return;
            }
            if (out0 == TrackAttemptState::Outcome::Ready) {
                prefetchUpcomingTrack(cancel_pred);
                return;
            }
            if (out0 != TrackAttemptState::Outcome::Restricted ||
                ogg_candidates.size() <= 1) {
                return;
            }
            CATP_LOGW("Cached head Ogg candidate fmt=%d restricted for %s; falling back to next bitrate",
                      static_cast<int>(ogg_candidates.front().format),
                      info.uri.c_str());
            cand_start = 1;
        }

        {
            const bool is_online = network::NativeTrafficController::instance().isOnline();
            const int64_t pending_pos = pending_position_ms_.load(std::memory_order_acquire);

            // Case 1: Clear pass_through_url episode without Ogg candidates.
            if (ogg_candidates.empty() && !info.pass_through_url.empty()) {
                const bool paused_now =
                    playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
                engine_->setAutoPlay(!paused_now);
                const EngineStatus load_st = engine_->loadLocal(
                    info.pass_through_url.c_str(), {info.pass_through_url}, nullptr);
                if (cancel_pred()) return;
                if (load_st != EngineStatus::Ok) {
                    phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
                    ErrorHandler err_cb;
                    {
                        std::lock_guard<std::mutex> lock(mutex_);
                        err_cb = on_error_;
                    }
                    if (err_cb) {
                        err_cb(static_cast<int32_t>(load_st),
                               "Audio decoder failed for " + info.uri);
                    }
                    return;
                }
            } else {
                // Case 2: Ogg + PlayPlay track.
                // If online and starting near t=0 and not already cached in full on disk,
                // acquire Chunk 0 head first (`320 -> 160 -> 96` non-restricted priority) with ZERO wait on
                // `/storage-resolve` or `/playplay`; if body returns 403 Restricted, fall through cleanly
                // to the next bitrate candidate (`160 -> 96`).
                bool loaded = false;
                bool all_head_candidates_restricted = false;

                if (pending_pos <= 0 &&
                    is_online &&
                    !file_streamer_.hasCachedFullTrackStream(info) &&
                    cand_start < ogg_candidates.size()) {
                    bool had_restricted_only = true;
                    for (size_t idx = cand_start; idx < ogg_candidates.size() && !cancel_pred(); ++idx) {
                        const auto& cand = ogg_candidates[idx];
                        if (idx > cand_start) {
                            const bool paused_fallback =
                                playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
                            const TrackPlayerPhase fb_phase =
                                paused_fallback ? TrackPlayerPhase::Paused : TrackPlayerPhase::Buffering;
                            phase_.store(fb_phase, std::memory_order_release);
                            notifyPhaseChanged(fb_phase);
                        }

                        std::string hp = file_streamer_.acquireHeadFile(cand.file_id_hex);
                        if (hp.empty() || cancel_pred()) {
                            had_restricted_only = false;
                            continue;
                        }

                        auto attempt = install_attempt((idx + 1) < ogg_candidates.size());
                        const bool paused_now =
                            playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
                        engine_->setAutoPlay(!paused_now);
                        const EngineStatus head_st = engine_->loadOggPlayPlayTrack(
                            cand.file_id_hex,
                            hp,
                            info.duration_ms > 0 ? info.duration_ms : -1,
                            make_body_resolver(cand.format, cand.file_id_hex, attempt));
                        if (cancel_pred()) {
                            return;
                        }

                        if (head_st == EngineStatus::Ok) {
                            const int64_t target_pos_ms =
                                pending_position_ms_.exchange(0, std::memory_order_acq_rel);
                            if (target_pos_ms > 0) {
                                engine_->seekMs(target_pos_ms);
                            }
                            const bool paused_after =
                                playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
                            const TrackPlayerPhase ready_phase = paused_after
                                ? TrackPlayerPhase::Paused
                                : mapEngineStateToPhase(static_cast<EngineState>(engine_->getState()));
                            phase_.store(ready_phase, std::memory_order_release);
                            notifyPhaseChanged(ready_phase);
                            CATP_LOGI("Started streamed Chunk 0 Ogg head for %s (fmt=%d fileId=%s)",
                                      info.uri.c_str(),
                                      static_cast<int>(cand.format),
                                      cand.file_id_hex.c_str());

                            const auto out_async = wait_attempt_outcome(attempt);
                            if (cancel_pred()) {
                                return;
                            }
                            if (out_async == TrackAttemptState::Outcome::Ready) {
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
                                // Final candidate restricted: StreamFailureCallback already emitted Faulted/on_error_.
                                return;
                            }
                            // Non-restricted async body failure already surfaced via StreamFailureCallback.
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

                // Fallback / start_position_ms > 0 / offline cached body path (head_path empty):
                if (!loaded && !all_head_candidates_restricted && !cancel_pred()) {
                    const auto resolved = file_streamer_.resolveFullTrackStream(
                        info, cancel_pred, network::AcquisitionIntent::InteractivePlayback);
                    if (cancel_pred()) return;

                    if (!resolved.has_value() || !resolved->hasPlayableUrls()) {
                        if (!resolved.has_value() && !info.pass_through_url.empty()) {
                            const bool paused_now =
                                playback_intent_.load(std::memory_order_acquire) ==
                                PlaybackIntent::HoldPaused;
                            engine_->setAutoPlay(!paused_now);
                            if (engine_->loadLocal(
                                    info.pass_through_url.c_str(),
                                    {info.pass_through_url},
                                    nullptr) == EngineStatus::Ok) {
                                loaded = true;
                            }
                        }
                        if (!loaded) {
                            CATP_LOGE("Failed to resolve Ogg PlayPlay stream for %s", info.uri.c_str());
                            phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
                            ErrorHandler err_cb;
                            {
                                std::lock_guard<std::mutex> lock(mutex_);
                                err_cb = on_error_;
                            }
                            if (err_cb) {
                                err_cb(-1, "Failed to resolve audio stream for " + info.uri);
                            }
                            return;
                        }
                    } else if (!resolved->usesPlayPlay()) {
                        const bool paused_now =
                            playback_intent_.load(std::memory_order_acquire) ==
                            PlaybackIntent::HoldPaused;
                        engine_->setAutoPlay(!paused_now);
                        const EngineStatus load_st = engine_->loadLocal(
                            resolved->cdn_url.c_str(),
                            resolved->cdn_urls,
                            nullptr);
                        loaded = (load_st == EngineStatus::Ok);
                        if (!loaded && !cancel_pred()) {
                            phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
                            ErrorHandler err_cb;
                            {
                                std::lock_guard<std::mutex> lock(mutex_);
                                err_cb = on_error_;
                            }
                            if (err_cb) {
                                err_cb(static_cast<int32_t>(load_st),
                                       "Audio decoder failed for " + info.uri);
                            }
                            return;
                        }
                    } else {
                        const streamer::ResolvedFullStream initial_stream = *resolved;
                        const int32_t fmt = initial_stream.format_code;
                        const std::string fid = initial_stream.file_id_hex;
                        auto attempt = install_attempt(false);
                        {
                            std::lock_guard<std::mutex> alk(attempt->mutex);
                            attempt->outcome = TrackAttemptState::Outcome::Ready;
                        }
                        OggBodyResolveCallback preresolved_cb =
                            [this, initial_stream, fmt, fid, cancel_pred](
                                const network::CancelPredicate& source_cancel) -> OggPlayPlayBodyResult {
                                OggPlayPlayBodyResult out;
                                if (cancel_pred() || (source_cancel && source_cancel())) {
                                    out.canceled = true;
                                    return out;
                                }
                                out.ok = true;
                                out.cdn_urls = initial_stream.cdn_urls;
                                out.obfuscated_key = initial_stream.obfuscated_key;
                                out.url_refresh_cb = [this, fmt, fid, cancel_pred]() -> std::vector<std::string> {
                                    if (cancel_pred()) return {};
                                    const auto refreshed = file_streamer_.resolveOggStreamForFile(
                                        fmt, fid, cancel_pred,
                                        network::AcquisitionIntent::InteractivePlayback);
                                    return refreshed.cdn_urls;
                                };
                                return out;
                            };
                        const bool paused_now =
                            playback_intent_.load(std::memory_order_acquire) ==
                            PlaybackIntent::HoldPaused;
                        engine_->setAutoPlay(!paused_now);
                        const EngineStatus load_st = engine_->loadOggPlayPlayTrack(
                            fid,
                            "",
                            info.duration_ms > 0 ? info.duration_ms : -1,
                            std::move(preresolved_cb));
                        if (load_st != EngineStatus::Ok) {
                            if (!cancel_pred()) {
                                phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
                                ErrorHandler err_cb;
                                {
                                    std::lock_guard<std::mutex> lock(mutex_);
                                    err_cb = on_error_;
                                }
                                if (err_cb) {
                                    err_cb(static_cast<int32_t>(load_st),
                                           "Audio decoder failed for " + info.uri);
                                }
                            }
                            return;
                        }
                        loaded = true;
                    }
                } else if (all_head_candidates_restricted && !cancel_pred()) {
                    CATP_LOGE("All Ogg candidates restricted for %s", info.uri.c_str());
                    phase_.store(TrackPlayerPhase::Faulted, std::memory_order_release);
                    ErrorHandler err_cb;
                    {
                        std::lock_guard<std::mutex> lock(mutex_);
                        err_cb = on_error_;
                    }
                    if (err_cb) {
                        err_cb(-1, "Spotify stream restricted across all bitrates for " + info.uri);
                    }
                    return;
                }
            }

            if (cancel_pred()) {
                return;
            }

            const int64_t target_pos_ms =
                pending_position_ms_.exchange(0, std::memory_order_acq_rel);
            if (target_pos_ms > 0) {
                engine_->seekMs(target_pos_ms);
            }

            const bool paused_after =
                playback_intent_.load(std::memory_order_acquire) == PlaybackIntent::HoldPaused;
            const TrackPlayerPhase ready_phase = paused_after
                ? TrackPlayerPhase::Paused
                : mapEngineStateToPhase(static_cast<EngineState>(engine_->getState()));
            phase_.store(ready_phase, std::memory_order_release);
            notifyPhaseChanged(ready_phase);
        }

        if (!cancel_pred()) {
            prefetchUpcomingTrack(cancel_pred);
        }
    });

    return true;
}

void CoreAudioTrackPlayer::prefetchUpcomingTrack(
    const network::CancelPredicate& cancel_pred) {
    if (cancel_pred && cancel_pred()) return;

    PrefetchPeekHandler peek_cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        peek_cb = peek_next_;
    }
    if (!peek_cb) return;

    const auto next_entry = peek_cb();
    if (!next_entry.has_value() || next_entry->uri.empty()) return;
    const bool is_prefetchable =
        next_entry->uri.rfind("spotify:track:", 0) == 0 ||
        next_entry->uri.rfind("spotify:episode:", 0) == 0;
    if (!is_prefetchable) return;

    if (const auto cached = track_info_provider_.getCached(next_entry->uri);
        cached.has_value() && cached->hasPlayableSource()) {
        file_streamer_.prefetchTrackHead(*cached);
        // Pre-warm /storage-resolve CDN URLs on P3_BackgroundBatch (FailFastOffline).
        (void)file_streamer_.resolveFullTrackStream(
            *cached,
            cancel_pred,
            network::AcquisitionIntent::BackgroundPrefetch);
    } else {
        track_info_provider_.requestResolution(
            next_entry->uri,
            network::AcquisitionIntent::BackgroundPrefetch);
    }
}

void CoreAudioTrackPlayer::stop() {
    eos_state_.store(EosTriggerState::Disarmed, std::memory_order_release);
    (void)cancelWorker(EngineState::Idle);
    if (engine_) {
        engine_->stop();
    }
    {
        std::lock_guard<std::mutex> lock(mutex_);
        current_info_.reset();
    }
    duration_hint_ms_.store(0, std::memory_order_release);
    pending_position_ms_.store(0, std::memory_order_release);
    phase_.store(TrackPlayerPhase::Idle, std::memory_order_release);
}

bool CoreAudioTrackPlayer::pause() {
    playback_intent_.store(PlaybackIntent::HoldPaused, std::memory_order_release);
    if (!engine_) return false;
    engine_->pause();
    phase_.store(TrackPlayerPhase::Paused, std::memory_order_release);
    notifyPhaseChanged(TrackPlayerPhase::Paused);
    return true;
}

bool CoreAudioTrackPlayer::resume() {
    playback_intent_.store(PlaybackIntent::AutoPlay, std::memory_order_release);
    if (!engine_) return false;
    eos_state_.store(EosTriggerState::Armed, std::memory_order_release);
    const EngineState eng_state = static_cast<EngineState>(engine_->getState());
    if (eng_state == EngineState::Idle || eng_state == EngineState::Loading) {
        phase_.store(TrackPlayerPhase::Buffering, std::memory_order_release);
        notifyPhaseChanged(TrackPlayerPhase::Buffering);
        return true;
    }
    engine_->play();
    const auto mapped = mapEngineStateToPhase(static_cast<EngineState>(engine_->getState()));
    phase_.store(mapped, std::memory_order_release);
    notifyPhaseChanged(mapped);
    return true;
}

bool CoreAudioTrackPlayer::seek(int64_t position_ms) {
    if (!engine_) return false;
    const int64_t clamped_pos = position_ms >= 0 ? position_ms : 0;
    const EngineState eng_state = static_cast<EngineState>(engine_->getState());
    if (eng_state == EngineState::Idle || eng_state == EngineState::Loading) {
        pending_position_ms_.store(clamped_pos, std::memory_order_release);
        eos_state_.store(EosTriggerState::Armed, std::memory_order_release);
        return true;
    }
    const bool ok = engine_->seekMs(clamped_pos) == EngineStatus::Ok;
    if (ok) {
        pending_position_ms_.store(0, std::memory_order_release);
        eos_state_.store(EosTriggerState::Armed, std::memory_order_release);
    }
    return ok;
}

int64_t CoreAudioTrackPlayer::getPositionMs() const {
    if (!engine_) return 0;
    const auto ph = phase_.load(std::memory_order_acquire);
    if (ph == TrackPlayerPhase::Idle) {
        return 0;
    }
    const EngineState eng_state = static_cast<EngineState>(engine_->getState());
    if (eng_state == EngineState::Idle || eng_state == EngineState::Loading) {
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

TrackPlayerPhase CoreAudioTrackPlayer::getPhase() const {
    return phase_.load(std::memory_order_acquire);
}

} // namespace spotify::player::rendering
