#include "AudioTrackPlayer.h"

#ifdef __ANDROID__
#include <android/log.h>
#define ATP_LOGI(...) __android_log_print(ANDROID_LOG_INFO, "MusifyAudioTrackPlayer", __VA_ARGS__)
#define ATP_LOGW(...) __android_log_print(ANDROID_LOG_WARN, "MusifyAudioTrackPlayer", __VA_ARGS__)
#else
#define ATP_LOGI(...) ((void)0)
#define ATP_LOGW(...) ((void)0)
#endif

#include <cstdlib>

namespace spotify::player::rendering {

AudioTrackPlayer::AudioTrackPlayer(
    std::shared_ptr<CoreAudioTrackPlayer> core_player,
    metadata::TrackInfoProvider& track_info_provider)
    : core_player_(std::move(core_player)),
      track_info_provider_(track_info_provider) {
    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;

    metadata_listener_id_ = track_info_provider_.addListener(
        [this, alive_guard](const std::string& uri, const metadata::TrackInfo& info) {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            onMetadataUpdated(uri, info);
        });

    metadata_failure_listener_id_ = track_info_provider_.addFailureListener(
        [this, alive_guard](const std::string& uri,
                            int32_t error_code,
                            const std::string& message) {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            onMetadataResolutionFailed(uri, error_code, message);
        });

    if (core_player_) {
        core_player_->setHandlers(
            [this, alive_guard](uint64_t core_seq) {
                if (!alive_guard->load(std::memory_order_acquire)) return;
                std::function<void(AdvanceReason, uint64_t)> adv_seq;
                std::function<void(AdvanceReason)> adv;
                uint64_t seq = 0;
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    if (pending_start_.has_value()) {
                        return;
                    }
                    seq = core_seq != 0 ? core_seq : command_seq_;
                    adv_seq = callbacks_.advance_track_sequenced;
                    adv = callbacks_.advance_track;
                }
                if (adv_seq) {
                    adv_seq(AdvanceReason::EndOfTrack, seq);
                } else if (adv) {
                    adv(AdvanceReason::EndOfTrack);
                }
            },
            [this, alive_guard](const TrackPlayerState& core_state) {
                if (!alive_guard->load(std::memory_order_acquire)) return;
                handleCoreStateChanged(core_state);
            },
            [this, alive_guard](int32_t code, const std::string& msg, uint64_t core_seq) {
                if (!alive_guard->load(std::memory_order_acquire)) return;
                std::function<void(int32_t, const std::string&, uint64_t)> err_seq;
                std::function<void(int32_t, const std::string&)> err_cb;
                uint64_t seq = 0;
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    if (pending_start_.has_value()) {
                        return;
                    }
                    seq = core_seq != 0 ? core_seq : command_seq_;
                    err_seq = callbacks_.on_error_sequenced;
                    err_cb = callbacks_.on_error;
                }
                if (err_seq) {
                    err_seq(code, msg, seq);
                } else if (err_cb) {
                    err_cb(code, msg);
                }
                emitStateChanged(TrackPlayerEventReason::Lifecycle);
            },
            [this, alive_guard]() -> std::optional<context_view::Entry> {
                if (!alive_guard->load(std::memory_order_acquire)) {
                    return std::nullopt;
                }
                std::function<std::optional<context_view::Entry>(bool)> peek_cb;
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    peek_cb = callbacks_.peek_track;
                }
                if (peek_cb) {
                    return peek_cb(true);
                }
                return std::nullopt;
            });
    }
}

AudioTrackPlayer::~AudioTrackPlayer() {
    alive_flag_->store(false, std::memory_order_release);
    if (metadata_listener_id_ != 0) {
        track_info_provider_.removeListener(metadata_listener_id_);
        metadata_listener_id_ = 0;
    }
    if (metadata_failure_listener_id_ != 0) {
        track_info_provider_.removeFailureListener(metadata_failure_listener_id_);
        metadata_failure_listener_id_ = 0;
    }
    if (core_player_) {
        core_player_->setHandlers(nullptr, nullptr, nullptr, nullptr);
        core_player_->stop();
    }
    std::lock_guard<std::mutex> lock(mutex_);
    callbacks_ = {};
    pending_start_.reset();
    current_track_.reset();
}

void AudioTrackPlayer::setCallbacks(TrackPlayerCallbacks callbacks) {
    std::lock_guard<std::mutex> lock(mutex_);
    callbacks_ = std::move(callbacks);
}

void AudioTrackPlayer::setCommandSequence(uint64_t command_seq) {
    {
        std::lock_guard<std::mutex> lock(mutex_);
        pending_command_seq_ = command_seq;
    }
    if (core_player_) {
        core_player_->setCommandSequence(command_seq);
    }
}

void AudioTrackPlayer::invalidateNext() {
    if (core_player_) {
        core_player_->invalidateNext();
    }
}

bool AudioTrackPlayer::isTerminalUnplayable(const metadata::TrackInfo& info) noexcept {
    if (info.hasPlayableSource() || info.hasVideoSource()) {
        return false;
    }
    if (info.uri.rfind("spotify:episode:", 0) == 0) {
        return info.episode_v4_resolved && info.playback_trait_resolved;
    }
    return info.track_v4_resolved;
}

bool AudioTrackPlayer::isLocalEntry(const context_view::Entry& track) {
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

std::string AudioTrackPlayer::extractLocalPath(const context_view::Entry& track) {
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

int64_t AudioTrackPlayer::extractDurationHintMs(const context_view::Entry& track) {
    const auto it = track.metadata.find("duration");
    if (it == track.metadata.end() || it->second.empty()) return 0;
    char* end_ptr = nullptr;
    const long long val = std::strtoll(it->second.c_str(), &end_ptr, 10);
    if (end_ptr == it->second.c_str() || val <= 0) return 0;
    return static_cast<int64_t>(val);
}

bool AudioTrackPlayer::canPlay(const context_view::Entry& track) const {
    if (track.is_delimiter() || track.is_placeholder() || track.uri.empty()) {
        return false;
    }
    const auto tp_it = track.metadata.find("track_player");
    if (tp_it != track.metadata.end() && !tp_it->second.empty()) {
        if (tp_it->second == "video" || tp_it->second != "audio") {
            return false;
        }
    }
    if (isLocalEntry(track)) {
        return !extractLocalPath(track).empty();
    }
    return track.uri.rfind("spotify:track:", 0) == 0 ||
           track.uri.rfind("spotify:episode:", 0) == 0;
}

bool AudioTrackPlayer::start(const context_view::Entry& track,
                             StartReason reason,
                             int64_t start_position_ms,
                             bool start_paused) {
    if (!core_player_) return false;

    std::function<void(const std::string&, const metadata::TrackInfo&)> meta_cb;
    std::string superseded_pending_uri;
    uint64_t my_gen = 0;
    uint64_t cmd_seq = 0;

    if (isLocalEntry(track)) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (pending_start_.has_value() && pending_start_->track.uri != track.uri) {
                superseded_pending_uri = pending_start_->track.uri;
            }
            ++pending_gen_;
            pending_start_.reset();
            current_track_ = track;
            last_start_reason_ = reason;
            cmd_seq = pending_command_seq_;
        }
        if (!superseded_pending_uri.empty()) {
            track_info_provider_.cancelResolution(superseded_pending_uri);
        }
        core_player_->setCommandSequence(cmd_seq);
        const std::string local_path = extractLocalPath(track);
        const int64_t dur_hint = extractDurationHintMs(track);
        const bool ok = core_player_->startLocalFile(
            local_path, dur_hint, start_position_ms, start_paused, track.uri, track.uid);
        {
            std::lock_guard<std::mutex> lock(mutex_);
            command_seq_ = cmd_seq;
        }
        emitStateChanged(TrackPlayerEventReason::Lifecycle);
        return ok;
    }

    // Install generation-tagged PendingStart BEFORE querying getCached() to eliminate
    // check-then-act misses when TrackInfoProvider resolves concurrently.
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (pending_start_.has_value() && pending_start_->track.uri != track.uri) {
            superseded_pending_uri = pending_start_->track.uri;
        }
        my_gen = ++pending_gen_;
        current_track_ = track;
        last_start_reason_ = reason;
        cmd_seq = pending_command_seq_;
        pending_start_ = PendingStart{
            my_gen,
            track,
            reason,
            start_position_ms > 0 ? start_position_ms : 0,
            start_paused ? PlaybackStartMode::StartPaused : PlaybackStartMode::AutoPlay,
            cmd_seq,
        };
        meta_cb = callbacks_.on_track_metadata_resolved;
    }

    if (!superseded_pending_uri.empty()) {
        track_info_provider_.cancelResolution(superseded_pending_uri);
    }
    core_player_->setCommandSequence(cmd_seq);

    const auto cached = track_info_provider_.getCached(track.uri);
    if (cached.has_value() && cached->hasPlayableSource()) {
        std::optional<PendingStart> consumed;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (pending_start_.has_value() && pending_start_->gen == my_gen) {
                consumed = std::move(pending_start_);
                pending_start_.reset();
            }
        }
        if (!consumed.has_value()) {
            // Either onMetadataUpdated already started my_gen or a newer command superseded it.
            return true;
        }
        core_player_->setCommandSequence(consumed->command_seq);
        const bool ok = core_player_->startRemoteTrack(
            *cached,
            consumed->position_ms,
            consumed->start_mode == PlaybackStartMode::StartPaused,
            consumed->track.uid);
        {
            std::lock_guard<std::mutex> lock(mutex_);
            command_seq_ = consumed->command_seq;
        }
        if (meta_cb) {
            meta_cb(track.uri, *cached);
        }
        emitStateChanged(TrackPlayerEventReason::Lifecycle);
        return ok;
    }

    if (cached.has_value() && isTerminalUnplayable(*cached)) {
        std::optional<PendingStart> consumed;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (pending_start_.has_value() && pending_start_->gen == my_gen) {
                consumed = std::move(pending_start_);
                pending_start_.reset();
            }
        }
        if (consumed.has_value()) {
            handleUnplayablePending(
                consumed->track, *cached, meta_cb, consumed->command_seq);
        }
        return false;
    }

    ATP_LOGI("AudioTrackPlayer: metadata pending for %s; requesting native resolution",
             track.uri.c_str());
    core_player_->stop();
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (pending_gen_ == my_gen) {
            command_seq_ = cmd_seq;
        }
    }
    if (cached.has_value() && meta_cb) {
        meta_cb(track.uri, *cached);
    }
    emitStateChanged(TrackPlayerEventReason::Lifecycle);
    track_info_provider_.requestResolution(track.uri);
    return true;
}

bool AudioTrackPlayer::advance(const context_view::Entry& next_track,
                               int64_t start_position_ms) {
    if (!core_player_) return false;

    const bool can_adopt_slot2 = (start_position_ms <= 0) && [&]() {
        if (isLocalEntry(next_track)) {
            return true;
        }
        const auto cached = track_info_provider_.getCached(next_track.uri);
        return cached.has_value() && cached->hasPlayableSource();
    }();

    if (can_adopt_slot2) {
        std::string superseded_pending_uri;
        uint64_t cmd_seq = 0;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (pending_start_.has_value() && pending_start_->track.uri != next_track.uri) {
                superseded_pending_uri = pending_start_->track.uri;
            }
            ++pending_gen_;
            pending_start_.reset();
            current_track_ = next_track;
            last_start_reason_ = StartReason::TrackAdvance;
            cmd_seq = pending_command_seq_;
        }
        if (!superseded_pending_uri.empty()) {
            track_info_provider_.cancelResolution(superseded_pending_uri);
        }
        core_player_->setCommandSequence(cmd_seq);

        const int64_t dur_hint = extractDurationHintMs(next_track);
        if (core_player_->tryAdvanceToPreparedOrPromoted(
                next_track.uri, next_track.uid, dur_hint, start_position_ms)) {
            {
                std::lock_guard<std::mutex> lock(mutex_);
                command_seq_ = cmd_seq;
            }
            if (!isLocalEntry(next_track)) {
                const auto cached = track_info_provider_.getCached(next_track.uri);
                std::function<void(const std::string&, const metadata::TrackInfo&)> meta_cb;
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    meta_cb = callbacks_.on_track_metadata_resolved;
                }
                if (cached.has_value() && meta_cb) {
                    meta_cb(next_track.uri, *cached);
                }
            }
            return true;
        }
    }

    return start(next_track, StartReason::TrackAdvance, start_position_ms, false);
}

void AudioTrackPlayer::handleUnplayablePending(
    const context_view::Entry& track,
    const metadata::TrackInfo& info,
    const std::function<void(const std::string&, const metadata::TrackInfo&)>& meta_cb,
    uint64_t command_seq) {
    if (meta_cb) {
        meta_cb(track.uri, info);
    }
    std::function<void(int32_t, const std::string&, uint64_t)> err_seq;
    std::function<void(int32_t, const std::string&)> err_cb;
    std::function<void(AdvanceReason, uint64_t)> adv_seq;
    std::function<void(AdvanceReason)> adv_cb;
    uint64_t effective_seq = command_seq;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (effective_seq == 0) {
            effective_seq = command_seq_;
        }
        err_seq = callbacks_.on_error_sequenced;
        err_cb = callbacks_.on_error;
        adv_seq = callbacks_.advance_track_sequenced;
        adv_cb = callbacks_.advance_track;
    }
    const std::string msg = "Track has no playable audio files: " + track.uri;
    if (err_seq) {
        err_seq(-1, msg, effective_seq);
    } else if (err_cb) {
        err_cb(-1, msg);
    }
    if (adv_seq) {
        adv_seq(AdvanceReason::Unplayable, effective_seq);
    } else if (adv_cb) {
        adv_cb(AdvanceReason::Unplayable);
    }
}

void AudioTrackPlayer::onMetadataUpdated(const std::string& uri,
                                         const metadata::TrackInfo& info) {
    std::optional<PendingStart> ready_pending;
    std::optional<PendingStart> unplayable_pending;
    std::function<void(const std::string&, const metadata::TrackInfo&)> meta_cb;
    bool matches_current = false;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (current_track_.has_value() && current_track_->uri == uri) {
            matches_current = true;
            meta_cb = callbacks_.on_track_metadata_resolved;
        }
        if (pending_start_.has_value() && pending_start_->track.uri == uri) {
            if (info.hasPlayableSource()) {
                ready_pending = std::move(pending_start_);
                pending_start_.reset();
            } else if (info.hasVideoSource() || isTerminalUnplayable(info)) {
                unplayable_pending = std::move(pending_start_);
                pending_start_.reset();
            }
        }
    }

    if (ready_pending.has_value() && core_player_) {
        ATP_LOGI("AudioTrackPlayer: play pending track due to metadata changed (%s)",
                 uri.c_str());
        core_player_->setCommandSequence(ready_pending->command_seq);
        core_player_->startRemoteTrack(
            info,
            ready_pending->position_ms,
            ready_pending->start_mode == PlaybackStartMode::StartPaused,
            ready_pending->track.uid);
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (ready_pending->command_seq > command_seq_) {
                command_seq_ = ready_pending->command_seq;
            }
        }
        if (matches_current && meta_cb) {
            meta_cb(uri, info);
        }
        emitStateChanged(TrackPlayerEventReason::Lifecycle);
        return;
    }

    if (unplayable_pending.has_value()) {
        if (info.hasVideoSource()) {
            if (matches_current && meta_cb) {
                meta_cb(uri, info);
            }
            return;
        }
        ATP_LOGW("AudioTrackPlayer: track resolved unplayable (%s); advancing", uri.c_str());
        handleUnplayablePending(
            unplayable_pending->track, info, meta_cb, unplayable_pending->command_seq);
        return;
    }

    if (matches_current && meta_cb) {
        meta_cb(uri, info);
        return;
    }

    if (core_player_ && info.hasPlayableSource()) {
        core_player_->onNextTrackMetadataAvailable(uri, info);
    }
}

void AudioTrackPlayer::onMetadataResolutionFailed(const std::string& uri,
                                                  int32_t error_code,
                                                  const std::string& message) {
    std::optional<PendingStart> failed_pending;
    std::function<void(int32_t, const std::string&, uint64_t)> err_seq;
    std::function<void(int32_t, const std::string&)> err_cb;
    uint64_t effective_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!pending_start_.has_value() || pending_start_->track.uri != uri) {
            return;
        }
        failed_pending = std::move(pending_start_);
        pending_start_.reset();
        effective_seq = failed_pending->command_seq != 0 ? failed_pending->command_seq : command_seq_;
        err_seq = callbacks_.on_error_sequenced;
        err_cb = callbacks_.on_error;
    }

    ATP_LOGW("AudioTrackPlayer: metadata resolution failed for %s (%d): %s",
             uri.c_str(),
             error_code,
             message.c_str());

    if (err_seq) {
        err_seq(error_code, message, effective_seq);
    } else if (err_cb) {
        err_cb(error_code, message);
    }
    emitStateChanged(TrackPlayerEventReason::Lifecycle);
}

void AudioTrackPlayer::handleCoreStateChanged(const TrackPlayerState& core_state) {
    TrackPlayerState out = core_state;
    std::function<void(const TrackPlayerState&)> cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (pending_start_.has_value()) {
            return;
        }
        if (current_track_.has_value()) {
            if (!core_state.track_uri.empty() && core_state.track_uri != current_track_->uri) {
                return;
            }
            if (out.track_uri.empty()) {
                out.track_uri = current_track_->uri;
            }
            if (out.track_uid.empty()) {
                out.track_uid = current_track_->uid;
            }
            if (out.duration_ms <= 0) {
                out.duration_ms = extractDurationHintMs(*current_track_);
            }
        }
        if (out.command_seq == 0) {
            out.command_seq = command_seq_;
        }
        out.playback_speed = (out.phase == TrackPlayerPhase::Playing) ? playback_speed_ : 0.0;
        cb = callbacks_.on_state_changed;
    }
    if (cb) {
        cb(out);
    }
}

void AudioTrackPlayer::stop(StopReason /*reason*/) {
    std::string canceled_pending_uri;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (pending_start_.has_value()) {
            canceled_pending_uri = pending_start_->track.uri;
        }
        ++pending_gen_;
        pending_start_.reset();
        current_track_.reset();
        cmd_seq = pending_command_seq_;
    }
    if (!canceled_pending_uri.empty()) {
        track_info_provider_.cancelResolution(canceled_pending_uri);
    }
    if (core_player_) {
        core_player_->setCommandSequence(cmd_seq);
        core_player_->stop();
    }
    {
        std::lock_guard<std::mutex> lock(mutex_);
        command_seq_ = cmd_seq;
    }
}

bool AudioTrackPlayer::pause() {
    bool updated_pending = false;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cmd_seq = pending_command_seq_;
        if (pending_start_.has_value()) {
            pending_start_->start_mode = PlaybackStartMode::StartPaused;
            pending_start_->command_seq = cmd_seq;
            command_seq_ = cmd_seq;
            updated_pending = true;
        }
    }
    if (updated_pending) {
        emitStateChanged(TrackPlayerEventReason::Lifecycle);
        return true;
    }
    if (!core_player_) return false;
    core_player_->setCommandSequence(cmd_seq);
    const bool ok = core_player_->pause();
    {
        std::lock_guard<std::mutex> lock(mutex_);
        command_seq_ = cmd_seq;
    }
    return ok;
}

bool AudioTrackPlayer::canPause() const {
    return true;
}

bool AudioTrackPlayer::resume() {
    bool updated_pending = false;
    std::string pending_uri;
    std::optional<context_view::Entry> restart_track;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cmd_seq = pending_command_seq_;
        if (pending_start_.has_value()) {
            pending_start_->start_mode = PlaybackStartMode::AutoPlay;
            pending_start_->command_seq = cmd_seq;
            command_seq_ = cmd_seq;
            pending_uri = pending_start_->track.uri;
            updated_pending = true;
        } else {
            restart_track = current_track_;
        }
    }
    if (updated_pending) {
        emitStateChanged(TrackPlayerEventReason::Lifecycle);
        if (!pending_uri.empty()) {
            track_info_provider_.requestResolution(pending_uri);
        }
        return true;
    }
    if (!core_player_) return false;
    core_player_->setCommandSequence(cmd_seq);
    const TrackPlayerPhase core_phase = core_player_->getPhase();
    bool ok = false;
    if (core_phase != TrackPlayerPhase::Idle &&
        core_phase != TrackPlayerPhase::Faulted) {
        ok = core_player_->resume();
    }
    if (!ok && restart_track.has_value()) {
        const int64_t pos = std::max<int64_t>(0, core_player_->getPositionMs());
        return start(*restart_track, StartReason::PlayCommand, pos, false);
    }
    {
        std::lock_guard<std::mutex> lock(mutex_);
        command_seq_ = cmd_seq;
    }
    return ok;
}

bool AudioTrackPlayer::seek(int64_t position_ms, SeekOrigin /*origin*/) {
    const int64_t clamped = position_ms >= 0 ? position_ms : 0;
    bool updated_pending = false;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cmd_seq = pending_command_seq_;
        if (pending_start_.has_value()) {
            pending_start_->position_ms = clamped;
            pending_start_->command_seq = cmd_seq;
            command_seq_ = cmd_seq;
            updated_pending = true;
        }
    }
    if (updated_pending) {
        emitStateChanged(TrackPlayerEventReason::SeekLanded);
        return true;
    }
    if (!core_player_) return false;
    core_player_->setCommandSequence(cmd_seq);
    const bool ok = core_player_->seek(clamped);
    {
        std::lock_guard<std::mutex> lock(mutex_);
        command_seq_ = cmd_seq;
    }
    return ok;
}

void AudioTrackPlayer::setPlaybackSpeed(double speed) {
    const double normalized = speed > 0.0 ? speed : 1.0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        playback_speed_ = normalized;
    }
    if (core_player_) {
        core_player_->setPlaybackSpeed(normalized);
    }
}

int64_t AudioTrackPlayer::getPosition() const {
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (pending_start_.has_value()) {
            return pending_start_->position_ms;
        }
    }
    return core_player_ ? core_player_->getPositionMs() : 0;
}

int64_t AudioTrackPlayer::getDuration() const {
    if (core_player_) {
        const int64_t dur = core_player_->getDurationMs();
        if (dur > 0) return dur;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    if (current_track_.has_value()) {
        return extractDurationHintMs(*current_track_);
    }
    return 0;
}

TrackPlayerState AudioTrackPlayer::getState() const {
    TrackPlayerState st;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        st.playback_speed = playback_speed_;
        st.command_seq = command_seq_;
        if (current_track_.has_value()) {
            st.track_uri = current_track_->uri;
            st.track_uid = current_track_->uid;
        }
        if (pending_start_.has_value()) {
            const bool start_paused =
                pending_start_->start_mode == PlaybackStartMode::StartPaused;
            st.phase = start_paused ? TrackPlayerPhase::Paused : TrackPlayerPhase::Buffering;
            st.position_ms = pending_start_->position_ms;
            st.duration_ms = current_track_.has_value() ? extractDurationHintMs(*current_track_) : 0;
            st.playback_speed = 0.0;
            return st;
        }
    }

    if (core_player_) {
        st.phase = core_player_->getPhase();
        st.position_ms = core_player_->getPositionMs();
        st.duration_ms = core_player_->getDurationMs();
        if (st.duration_ms <= 0) {
            std::lock_guard<std::mutex> lock(mutex_);
            if (current_track_.has_value()) {
                st.duration_ms = extractDurationHintMs(*current_track_);
            }
        }
        if (st.phase != TrackPlayerPhase::Playing) {
            st.playback_speed = 0.0;
        }
    }
    return st;
}

std::optional<context_view::Entry> AudioTrackPlayer::getCurrentTrack() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return current_track_;
}

bool AudioTrackPlayer::isPlaying() const {
    const auto phase = getState().phase;
    return phase == TrackPlayerPhase::Playing || phase == TrackPlayerPhase::Buffering;
}

StartReason AudioTrackPlayer::getLastStartReason() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return last_start_reason_;
}

void AudioTrackPlayer::injectLastStartReason(StartReason reason) {
    std::lock_guard<std::mutex> lock(mutex_);
    last_start_reason_ = reason;
}

void AudioTrackPlayer::emitStateChanged(TrackPlayerEventReason reason) {
    TrackPlayerState st = getState();
    st.reason = reason;
    std::function<void(const TrackPlayerState&)> cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cb = callbacks_.on_state_changed;
    }
    if (cb) {
        cb(st);
    }
}

} // namespace spotify::player::rendering
