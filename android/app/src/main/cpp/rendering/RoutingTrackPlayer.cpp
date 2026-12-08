#include "RoutingTrackPlayer.h"

namespace spotify::player::rendering {

RoutingTrackPlayer::RoutingTrackPlayer(
    std::vector<std::shared_ptr<TrackPlayer>> players,
    std::shared_ptr<TrackPlayer> fallback_player)
    : players_(std::move(players)),
      fallback_player_(std::move(fallback_player)),
      dispatcher_(std::make_shared<CallbackDispatcher>()) {}

RoutingTrackPlayer::~RoutingTrackPlayer() {
    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        dispatcher_->alive = false;
        dispatcher_->callbacks = {};
        dispatcher_->active_player = nullptr;
        dispatcher_->stopping_player = nullptr;
    }
    for (const auto& player : players_) {
        if (player) {
            player->setCallbacks({});
        }
    }
    if (fallback_player_) {
        fallback_player_->setCallbacks({});
    }
}

TrackPlayerCallbacks RoutingTrackPlayer::makeChildCallbacks(
    const TrackPlayer* child) const {
    TrackPlayerCallbacks wrapped;
    auto disp = dispatcher_;

    wrapped.peek_track = [disp, child](bool playable_only)
        -> std::optional<context_view::Entry> {
        std::function<std::optional<context_view::Entry>(bool)> fn;
        {
            std::lock_guard<std::mutex> lock(disp->mutex);
            if (!disp->alive || disp->active_player != child) {
                return std::nullopt;
            }
            fn = disp->callbacks.peek_track;
        }
        return fn ? fn(playable_only) : std::nullopt;
    };

    wrapped.advance_track = [disp, child](AdvanceReason reason) {
        std::function<void(AdvanceReason, uint64_t)> fn_seq;
        std::function<void(AdvanceReason)> fn;
        uint64_t seq = 0;
        {
            std::lock_guard<std::mutex> lock(disp->mutex);
            if (!disp->alive || disp->active_player != child) {
                return;
            }
            seq = disp->command_seq;
            fn_seq = disp->callbacks.advance_track_sequenced;
            fn = disp->callbacks.advance_track;
        }
        if (fn_seq) {
            fn_seq(reason, seq);
        } else if (fn) {
            fn(reason);
        }
    };

    wrapped.advance_track_sequenced = [disp, child](AdvanceReason reason, uint64_t child_seq) {
        std::function<void(AdvanceReason, uint64_t)> fn_seq;
        std::function<void(AdvanceReason)> fn;
        uint64_t seq = 0;
        {
            std::lock_guard<std::mutex> lock(disp->mutex);
            if (!disp->alive || disp->active_player != child) {
                return;
            }
            seq = child_seq != 0 ? child_seq : disp->command_seq;
            fn_seq = disp->callbacks.advance_track_sequenced;
            fn = disp->callbacks.advance_track;
        }
        if (fn_seq) {
            fn_seq(reason, seq);
        } else if (fn) {
            fn(reason);
        }
    };

    wrapped.on_state_changed = [disp, child](const TrackPlayerState& state) {
        std::function<void(const TrackPlayerState&)> fn;
        {
            std::lock_guard<std::mutex> lock(disp->mutex);
            if (!disp->alive) {
                return;
            }
            const bool is_active = (disp->active_player == child);
            const bool is_explicit_stop =
                (disp->stopping_player == child &&
                 state.phase == TrackPlayerPhase::Stopped);
            if (!is_active && !is_explicit_stop) {
                return;
            }
            fn = disp->callbacks.on_state_changed;
        }
        if (fn) {
            fn(state);
        }
    };

    wrapped.on_track_metadata_resolved =
        [disp, child](const std::string& uri, const metadata::TrackInfo& info) {
            std::function<void(const std::string&, const metadata::TrackInfo&)> fn;
            {
                std::lock_guard<std::mutex> lock(disp->mutex);
                if (!disp->alive || disp->active_player != child) {
                    return;
                }
                fn = disp->callbacks.on_track_metadata_resolved;
            }
            if (fn) {
                fn(uri, info);
            }
        };

    wrapped.on_error = [disp, child](int32_t code, const std::string& message) {
        std::function<void(int32_t, const std::string&, uint64_t)> fn_seq;
        std::function<void(int32_t, const std::string&)> fn;
        uint64_t seq = 0;
        {
            std::lock_guard<std::mutex> lock(disp->mutex);
            if (!disp->alive || disp->active_player != child) {
                return;
            }
            seq = disp->command_seq;
            fn_seq = disp->callbacks.on_error_sequenced;
            fn = disp->callbacks.on_error;
        }
        if (fn_seq) {
            fn_seq(code, message, seq);
        } else if (fn) {
            fn(code, message);
        }
    };

    wrapped.on_error_sequenced = [disp, child](int32_t code, const std::string& message, uint64_t child_seq) {
        std::function<void(int32_t, const std::string&, uint64_t)> fn_seq;
        std::function<void(int32_t, const std::string&)> fn;
        uint64_t seq = 0;
        {
            std::lock_guard<std::mutex> lock(disp->mutex);
            if (!disp->alive || disp->active_player != child) {
                return;
            }
            seq = child_seq != 0 ? child_seq : disp->command_seq;
            fn_seq = disp->callbacks.on_error_sequenced;
            fn = disp->callbacks.on_error;
        }
        if (fn_seq) {
            fn_seq(code, message, seq);
        } else if (fn) {
            fn(code, message);
        }
    };

    return wrapped;
}

void RoutingTrackPlayer::setCallbacks(TrackPlayerCallbacks callbacks) {
    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        dispatcher_->callbacks = std::move(callbacks);
    }
    for (const auto& player : players_) {
        if (player) {
            player->setCallbacks(makeChildCallbacks(player.get()));
        }
    }
    if (fallback_player_) {
        fallback_player_->setCallbacks(makeChildCallbacks(fallback_player_.get()));
    }
}

std::shared_ptr<TrackPlayer> RoutingTrackPlayer::selectPlayer(
    const context_view::Entry& track) const {
    for (const auto& player : players_) {
        if (player && player->canPlay(track)) {
            return player;
        }
    }
    return fallback_player_;
}

std::shared_ptr<TrackPlayer> RoutingTrackPlayer::activePlayer() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return active_player_;
}

bool RoutingTrackPlayer::start(const context_view::Entry& track,
                               StartReason reason,
                               int64_t start_position_ms,
                               bool start_paused) {
    auto selected = selectPlayer(track);
    std::shared_ptr<TrackPlayer> previous;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        last_start_reason_ = reason;
        cmd_seq = pending_command_seq_;
        if (active_player_ && active_player_ != selected) {
            previous = active_player_;
        }
        active_player_ = selected;
    }
    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        dispatcher_->active_player = selected.get();
        dispatcher_->stopping_player = nullptr;
    }

    if (previous) {
        previous->invalidateNext();
        previous->stop(StopReason::ReplacedTrack);
    }

    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        if (dispatcher_->active_player == selected.get()) {
            dispatcher_->command_seq = cmd_seq;
        }
    }

    if (!selected) {
        return false;
    }
    selected->setCommandSequence(cmd_seq);
    return selected->start(track, reason, start_position_ms, start_paused);
}

bool RoutingTrackPlayer::advance(const context_view::Entry& next_track,
                                 int64_t start_position_ms) {
    auto selected = selectPlayer(next_track);
    std::shared_ptr<TrackPlayer> previous;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        last_start_reason_ = StartReason::TrackAdvance;
        cmd_seq = pending_command_seq_;
        if (active_player_ && active_player_ != selected) {
            previous = active_player_;
        }
        active_player_ = selected;
    }
    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        dispatcher_->active_player = selected.get();
        dispatcher_->stopping_player = nullptr;
    }

    if (previous) {
        previous->invalidateNext();
        previous->stop(StopReason::ReplacedTrack);
    }

    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        if (dispatcher_->active_player == selected.get()) {
            dispatcher_->command_seq = cmd_seq;
        }
    }

    if (!selected) {
        return false;
    }
    selected->setCommandSequence(cmd_seq);
    return selected->advance(next_track, start_position_ms);
}

void RoutingTrackPlayer::stop(StopReason reason) {
    std::shared_ptr<TrackPlayer> cur;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cur = std::move(active_player_);
        cmd_seq = pending_command_seq_;
    }
    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        dispatcher_->active_player = nullptr;
        dispatcher_->stopping_player =
            (reason != StopReason::ReplacedTrack) ? cur.get() : nullptr;
    }
    if (cur) {
        cur->setCommandSequence(cmd_seq);
        cur->invalidateNext();
        cur->stop(reason);
    }
    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        if (dispatcher_->active_player == nullptr) {
            dispatcher_->command_seq = cmd_seq;
        }
        if (cur && dispatcher_->stopping_player == cur.get()) {
            dispatcher_->stopping_player = nullptr;
        }
    }
}

bool RoutingTrackPlayer::pause() {
    std::shared_ptr<TrackPlayer> cur;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cur = active_player_;
        cmd_seq = pending_command_seq_;
    }
    if (!cur) return false;
    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        if (dispatcher_->active_player == cur.get()) {
            dispatcher_->command_seq = cmd_seq;
        }
    }
    cur->setCommandSequence(cmd_seq);
    return cur->pause();
}

bool RoutingTrackPlayer::canPause() const {
    auto cur = activePlayer();
    return cur ? cur->canPause() : false;
}

bool RoutingTrackPlayer::resume() {
    std::shared_ptr<TrackPlayer> cur;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cur = active_player_;
        cmd_seq = pending_command_seq_;
    }
    if (!cur) return false;
    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        if (dispatcher_->active_player == cur.get()) {
            dispatcher_->command_seq = cmd_seq;
        }
    }
    cur->setCommandSequence(cmd_seq);
    return cur->resume();
}

bool RoutingTrackPlayer::seek(int64_t position_ms, SeekOrigin origin) {
    std::shared_ptr<TrackPlayer> cur;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cur = active_player_;
        cmd_seq = pending_command_seq_;
    }
    if (!cur) return false;
    {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        if (dispatcher_->active_player == cur.get()) {
            dispatcher_->command_seq = cmd_seq;
        }
    }
    cur->setCommandSequence(cmd_seq);
    return cur->seek(position_ms, origin);
}

void RoutingTrackPlayer::setPlaybackSpeed(double speed) {
    for (const auto& player : players_) {
        if (player) {
            player->setPlaybackSpeed(speed);
        }
    }
    if (fallback_player_) {
        fallback_player_->setPlaybackSpeed(speed);
    }
}

int64_t RoutingTrackPlayer::getPosition() const {
    auto cur = activePlayer();
    return cur ? cur->getPosition() : 0;
}

int64_t RoutingTrackPlayer::getDuration() const {
    auto cur = activePlayer();
    return cur ? cur->getDuration() : 0;
}

bool RoutingTrackPlayer::canPlay(const context_view::Entry& track) const {
    for (const auto& player : players_) {
        if (player && player->canPlay(track)) {
            return true;
        }
    }
    return fallback_player_ ? fallback_player_->canPlay(track) : false;
}

TrackPlayerState RoutingTrackPlayer::getState() const {
    auto cur = activePlayer();
    if (!cur) return TrackPlayerState{};
    TrackPlayerState st = cur->getState();
    if (st.command_seq == 0) {
        std::lock_guard<std::mutex> lock(dispatcher_->mutex);
        st.command_seq = dispatcher_->command_seq;
    }
    return st;
}

std::optional<context_view::Entry> RoutingTrackPlayer::getCurrentTrack() const {
    auto cur = activePlayer();
    return cur ? cur->getCurrentTrack() : std::nullopt;
}

bool RoutingTrackPlayer::isPlaying() const {
    auto cur = activePlayer();
    return cur ? cur->isPlaying() : false;
}

StartReason RoutingTrackPlayer::getLastStartReason() const {
    auto cur = activePlayer();
    if (cur) {
        return cur->getLastStartReason();
    }
    std::lock_guard<std::mutex> lock(mutex_);
    return last_start_reason_;
}

void RoutingTrackPlayer::injectLastStartReason(StartReason reason) {
    {
        std::lock_guard<std::mutex> lock(mutex_);
        last_start_reason_ = reason;
    }
    auto cur = activePlayer();
    if (cur) {
        cur->injectLastStartReason(reason);
    }
}

void RoutingTrackPlayer::setCommandSequence(uint64_t command_seq) {
    std::lock_guard<std::mutex> lock(mutex_);
    pending_command_seq_ = command_seq;
}

void RoutingTrackPlayer::invalidateNext() {
    auto cur = activePlayer();
    if (cur) {
        cur->invalidateNext();
    }
}

} // namespace spotify::player::rendering
