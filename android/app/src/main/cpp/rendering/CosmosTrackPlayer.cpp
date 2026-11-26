// ============================================================================
// 1:1 Replicated Spotify Native CosmosTrackPlayer (`sp://videoplayer/v1`)
// ============================================================================

#include "CosmosTrackPlayer.h"

#include "../player/ContextResolveClient.h"

#include <algorithm>
#include <atomic>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <utility>

#ifdef __ANDROID__
#include <android/log.h>
#define CTP_LOG_TAG "MusifyCosmosTrackPlayer"
#define CTP_LOGI(...) __android_log_print(ANDROID_LOG_INFO, CTP_LOG_TAG, __VA_ARGS__)
#define CTP_LOGW(...) __android_log_print(ANDROID_LOG_WARN, CTP_LOG_TAG, __VA_ARGS__)
#else
#define CTP_LOGI(...) do {} while (false)
#define CTP_LOGW(...) do {} while (false)
#endif

namespace spotify::player::rendering {

namespace {

std::string formatJsonDouble(double value) {
    if (!std::isfinite(value)) {
        return "1.0";
    }
    char buf[64];
    const int n = std::snprintf(buf, sizeof(buf), "%.6f", value);
    if (n <= 0 || static_cast<size_t>(n) >= sizeof(buf)) {
        return "1.0";
    }
    std::string out(buf, static_cast<size_t>(n));
    const size_t dot = out.find('.');
    if (dot != std::string::npos) {
        while (out.size() > dot + 2 && out.back() == '0') {
            out.pop_back();
        }
    }
    return out;
}

void appendJsonBool(std::string& out, bool value) {
    out.append(value ? "true" : "false");
}

void appendJsonInt64(std::string& out, int64_t value) {
    char buf[32];
    const auto [ptr, ec] = std::to_chars(buf, buf + sizeof(buf), value);
    if (ec == std::errc{}) {
        out.append(buf, static_cast<size_t>(ptr - buf));
    } else {
        out.push_back('0');
    }
}

void appendPlayOriginJson(std::string& out, const PlayOriginData& po) {
    out.push_back('{');
    out.append("\"feature_identifier\":");
    json::append_json_quoted(out, po.feature_identifier);
    out.append(",\"feature_version\":");
    json::append_json_quoted(out, po.feature_version);
    out.append(",\"view_uri\":");
    json::append_json_quoted(out, po.view_uri);
    out.append(",\"external_referrer\":");
    json::append_json_quoted(out, po.external_referrer);
    out.append(",\"referrer_identifier\":");
    json::append_json_quoted(out, po.referrer_identifier);
    out.append(",\"device_identifier\":");
    json::append_json_quoted(out, po.device_identifier);
    out.append(",\"feature_classes\":[");
    for (size_t i = 0; i < po.feature_classes.size(); ++i) {
        if (i > 0) out.push_back(',');
        json::append_json_quoted(out, po.feature_classes[i]);
    }
    out.append("],\"restriction_identifier\":");
    json::append_json_quoted(out, po.restriction_identifier);
    out.push_back('}');
}

void appendContextTrackJson(std::string& out, const context_view::Entry& entry) {
    out.push_back('{');
    out.append("\"uri\":");
    json::append_json_quoted(out, entry.uri);
    out.append(",\"uid\":");
    json::append_json_quoted(out, entry.uid);
    out.append(",\"metadata\":{");
    bool first = true;
    for (const auto& [k, v] : entry.metadata) {
        if (!first) out.push_back(',');
        first = false;
        json::append_json_quoted(out, k);
        out.push_back(':');
        json::append_json_quoted(out, v);
    }
    out.append("}}");
}

void appendTrackWithPlayOriginJson(std::string& out,
                                   const PlayOriginData& play_origin,
                                   std::string_view playback_id,
                                   std::string_view context_uri,
                                   const context_view::Entry& entry) {
    out.push_back('{');
    out.append("\"play_origin\":");
    appendPlayOriginJson(out, play_origin);
    out.append(",\"playback_id\":");
    json::append_json_quoted(out, playback_id);
    out.append(",\"context_uri\":");
    json::append_json_quoted(out, context_uri);
    out.append(",\"track\":");
    appendContextTrackJson(out, entry);
    out.push_back('}');
}

void appendConfigObjectJson(std::string& out, const VideoPlayerConfig& cfg) {
    out.push_back('{');
    out.append("\"video.subtitles\":");
    if (cfg.subtitle_language.empty()) {
        out.append("null");
    } else {
        json::append_json_quoted(out, cfg.subtitle_language);
    }
    out.append(",\"video.subtitles_cc\":");
    appendJsonBool(out, cfg.closed_captions);
    out.append(",\"audio.episode.speed\":");
    out.append(formatJsonDouble(cfg.playback_speed > 0.0 ? cfg.playback_speed : 1.0));
    out.push_back('}');
}

}  // namespace

void CosmosTrackPlayer::setCommandSink(CommandSink sink) {
    std::lock_guard<std::mutex> lock(mutex_);
    command_sink_ = std::move(sink);
}

void CosmosTrackPlayer::subscribe() {
    CommandSink sink;
    std::string subscribed_json;
    std::string replay_start_json;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        subscribed_ = true;
        sink = command_sink_;
        subscribed_json = buildSubscribedJsonLocked();
        if (!pending_start_json_.empty() && current_track_.has_value()) {
            replay_start_json = std::move(pending_start_json_);
            pending_start_json_.clear();
        } else {
            pending_start_json_.clear();
        }
    }
    CTP_LOGI("CosmosTrackPlayer - sp://videoplayer/v1/commands subscribed");
    emitCommandJson(subscribed_json, sink);
    if (!replay_start_json.empty()) {
        emitCommandJson(replay_start_json, sink);
    }
}

void CosmosTrackPlayer::setNextStartContext(VideoStartContext context) {
    std::lock_guard<std::mutex> lock(mutex_);
    next_start_context_ = std::move(context);
}

void CosmosTrackPlayer::setConfig(const VideoPlayerConfig& config) {
    CommandSink sink;
    std::string cfg_json;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        const double next_speed = config.playback_speed > 0.0 ? config.playback_speed : 1.0;
        if (telemetry_.playback_speed != next_speed) {
            const int64_t now_ms = nowEpochMs();
            telemetry_.position_ms = extrapolatedPositionLocked(now_ms);
            telemetry_.timestamp_ms = now_ms;
        }
        config_.playback_speed = next_speed;
        config_.subtitle_language = config.subtitle_language;
        config_.closed_captions = config.closed_captions;
        telemetry_.playback_speed = config_.playback_speed;
        sink = command_sink_;
        cfg_json = buildConfigJsonLocked();
    }
    emitCommandJson(cfg_json, sink);
}

VideoPlayerConfig CosmosTrackPlayer::getConfig() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return config_;
}

void CosmosTrackPlayer::setStopPosition(std::optional<int64_t> stop_position_ms) {
    CommandSink sink;
    std::string cmd_json;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        sink = command_sink_;
        cmd_json = buildSetStopPositionJsonLocked(stop_position_ms);
    }
    emitCommandJson(cmd_json, sink);
}

void CosmosTrackPlayer::setMarkers(std::optional<int64_t> boundary_start_ms,
                                   std::optional<int64_t> boundary_end_ms,
                                   const std::vector<VideoMarker>& markers) {
    CommandSink sink;
    std::string cmd_json;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        sink = command_sink_;
        cmd_json = buildSetMarkersJsonLocked(boundary_start_ms, boundary_end_ms, markers);
    }
    emitCommandJson(cmd_json, sink);
}

void CosmosTrackPlayer::prefetchTracks(const std::vector<context_view::Entry>& tracks) {
    CommandSink sink;
    std::string cmd_json;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        sink = command_sink_;
        cmd_json = buildPrefetchTracksJsonLocked(tracks);
    }
    emitCommandJson(cmd_json, sink);
}

void CosmosTrackPlayer::setCallbacks(TrackPlayerCallbacks callbacks) {
    std::lock_guard<std::mutex> lock(mutex_);
    callbacks_ = std::move(callbacks);
}

bool CosmosTrackPlayer::canPlay(const context_view::Entry& track) const {
    if (track.is_delimiter() || track.is_placeholder() || track.uri.empty()) {
        return false;
    }
    // 1:1 with liborbit-jni-spotify.so CosmosTrackPlayer::canPlay (`0x0f4e018`):
    // returns true strictly when track.metadata["track_player"] == "video".
    const auto it = track.metadata.find("track_player");
    return it != track.metadata.end() && it->second == "video";
}

bool CosmosTrackPlayer::start(const context_view::Entry& track,
                              StartReason reason,
                              int64_t start_position_ms,
                              bool start_paused) {
    const int64_t clamped_start_ms = start_position_ms > 0 ? start_position_ms : 0;

    CommandSink sink;
    std::string start_json;
    std::string log_playback_id;
    TrackPlayerState state_snap;
    std::function<void(const TrackPlayerState&)> state_cb;
    bool should_emit_now = false;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        VideoStartContext ctx;
        if (next_start_context_.has_value()) {
            ctx = std::move(*next_start_context_);
            next_start_context_.reset();
        }

        if (ctx.playback_id.empty()) {
            const auto pid_it = track.metadata.find("playback_id");
            if (pid_it != track.metadata.end() && !pid_it->second.empty()) {
                ctx.playback_id = pid_it->second;
            } else {
                ctx.playback_id = generateFallbackPlaybackId();
            }
        }
        if (ctx.context_uri.empty()) {
            const auto ctx_it = track.metadata.find("context_uri");
            if (ctx_it != track.metadata.end()) {
                ctx.context_uri = ctx_it->second;
            }
        }

        int64_t effective_start_ms = clamped_start_ms;
        if (effective_start_ms == 0) {
            if (const auto meta_start = extractInt64Metadata(track, "media.start_position");
                meta_start.has_value() && *meta_start > 0) {
                effective_start_ms = *meta_start;
            }
        }
        if (!ctx.stop_position_ms.has_value()) {
            if (const auto meta_stop = extractInt64Metadata(track, "media.stop_position");
                meta_stop.has_value() && *meta_stop > 0) {
                ctx.stop_position_ms = *meta_stop;
            }
        }

        current_track_ = track;
        last_start_reason_ = reason;
        active_playback_id_ = ctx.playback_id;
        log_playback_id = active_playback_id_;
        active_context_uri_ = ctx.context_uri;
        active_session_id_ = ctx.session_id;
        is_list_player_ = ctx.is_list_player;
        automatically_sync_to_live_head_ = ctx.automatically_sync_to_live_head;

        telemetry_ = VideoTelemetrySnapshot{};
        telemetry_.timestamp_ms = nowEpochMs();
        telemetry_.playback_id = active_playback_id_;
        telemetry_.session_id = active_session_id_;
        telemetry_.position_ms = effective_start_ms;
        telemetry_.duration_ms = extractDurationHintMs(track);
        telemetry_.playback_speed = config_.playback_speed > 0.0 ? config_.playback_speed : 1.0;
        telemetry_.is_paused = start_paused;
        telemetry_.is_buffering = !start_paused;
        telemetry_.is_video_on = true;

        phase_ = start_paused ? TrackPlayerPhase::Paused : TrackPlayerPhase::Buffering;

        start_json = buildStartJsonLocked(
            track, reason, effective_start_ms, start_paused, ctx);
        sink = command_sink_;
        if (subscribed_ || static_cast<bool>(sink)) {
            should_emit_now = true;
            if (!subscribed_) {
                pending_start_json_ = start_json;
            } else {
                pending_start_json_.clear();
            }
        } else {
            pending_start_json_ = start_json;
        }

        state_snap = buildStateLocked();
        state_cb = callbacks_.on_state_changed;
    }

    CTP_LOGI("CosmosTrackPlayer - start command recieved (uri=%s playback_id=%s pos=%lldms paused=%d)",
             track.uri.c_str(),
             log_playback_id.c_str(),
             static_cast<long long>(clamped_start_ms),
             start_paused ? 1 : 0);
    (void)log_playback_id;

    if (should_emit_now) {
        emitCommandJson(start_json, sink);
    }
    emitStateChanged(state_snap, state_cb);
    return true;
}

bool CosmosTrackPlayer::advance(const context_view::Entry& next_track,
                                int64_t start_position_ms) {
    return start(next_track, StartReason::TrackAdvance, start_position_ms, false);
}

void CosmosTrackPlayer::stop(StopReason /*reason*/) {
    CommandSink sink;
    std::string stop_json;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        current_track_.reset();
        active_playback_id_.clear();
        pending_start_json_.clear();
        next_start_context_.reset();
        phase_ = TrackPlayerPhase::Stopped;
        telemetry_.is_paused = false;
        telemetry_.is_buffering = false;
        telemetry_.is_video_on = false;
        sink = command_sink_;
        stop_json = buildSimpleCommandJsonLocked("STOP", false);
    }
    CTP_LOGI("CosmosTrackPlayer - stop command recieved");
    emitCommandJson(stop_json, sink);
}

bool CosmosTrackPlayer::pause() {
    CommandSink sink;
    std::string pause_json;
    TrackPlayerState state_snap;
    std::function<void(const TrackPlayerState&)> state_cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!current_track_.has_value()) {
            return false;
        }
        const int64_t now_ms = nowEpochMs();
        telemetry_.position_ms = extrapolatedPositionLocked(now_ms);
        telemetry_.timestamp_ms = now_ms;
        telemetry_.is_paused = true;
        telemetry_.is_buffering = false;
        phase_ = TrackPlayerPhase::Paused;
        sink = command_sink_;
        pause_json = buildSimpleCommandJsonLocked("PAUSE", false);
        state_snap = buildStateLocked();
        state_cb = callbacks_.on_state_changed;
    }
    emitCommandJson(pause_json, sink);
    emitStateChanged(state_snap, state_cb);
    return true;
}

bool CosmosTrackPlayer::canPause() const {
    return true;
}

bool CosmosTrackPlayer::resume() {
    CommandSink sink;
    std::string resume_json;
    TrackPlayerState state_snap;
    std::function<void(const TrackPlayerState&)> state_cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!current_track_.has_value()) {
            return false;
        }
        const int64_t now_ms = nowEpochMs();
        telemetry_.position_ms = extrapolatedPositionLocked(now_ms);
        telemetry_.timestamp_ms = now_ms;
        telemetry_.is_paused = false;
        phase_ = telemetry_.is_buffering ? TrackPlayerPhase::Buffering : TrackPlayerPhase::Playing;
        sink = command_sink_;
        resume_json = buildSimpleCommandJsonLocked("RESUME", false);
        state_snap = buildStateLocked();
        state_cb = callbacks_.on_state_changed;
    }
    emitCommandJson(resume_json, sink);
    emitStateChanged(state_snap, state_cb);
    return true;
}

bool CosmosTrackPlayer::seek(int64_t position_ms, SeekOrigin origin) {
    const int64_t clamped_pos = position_ms > 0 ? position_ms : 0;
    CommandSink sink;
    std::string seek_json;
    TrackPlayerState state_snap;
    std::function<void(const TrackPlayerState&)> state_cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!current_track_.has_value()) {
            return false;
        }
        const int64_t now_ms = nowEpochMs();
        telemetry_.former_position_ms = extrapolatedPositionLocked(now_ms);
        telemetry_.position_ms = clamped_pos;
        telemetry_.timestamp_ms = now_ms;
        sink = command_sink_;
        seek_json = buildSeekToJsonLocked(clamped_pos, origin == SeekOrigin::Internal);
        state_snap = buildStateLocked();
        state_cb = callbacks_.on_state_changed;
    }
    emitCommandJson(seek_json, sink);
    emitStateChanged(state_snap, state_cb);
    return true;
}

void CosmosTrackPlayer::setPlaybackSpeed(double speed) {
    const double normalized = speed > 0.0 ? speed : 1.0;
    CommandSink sink;
    std::string cfg_json;
    bool should_emit = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (config_.playback_speed != normalized) {
            const int64_t now_ms = nowEpochMs();
            telemetry_.position_ms = extrapolatedPositionLocked(now_ms);
            telemetry_.timestamp_ms = now_ms;
            config_.playback_speed = normalized;
            telemetry_.playback_speed = normalized;
            should_emit = true;
            sink = command_sink_;
            cfg_json = buildConfigJsonLocked();
        }
    }
    if (should_emit) {
        emitCommandJson(cfg_json, sink);
    }
}

int64_t CosmosTrackPlayer::getPosition() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return extrapolatedPositionLocked(nowEpochMs());
}

int64_t CosmosTrackPlayer::getDuration() const {
    std::lock_guard<std::mutex> lock(mutex_);
    if (telemetry_.duration_ms > 0) {
        return telemetry_.duration_ms;
    }
    if (current_track_.has_value()) {
        return extractDurationHintMs(*current_track_);
    }
    return 0;
}

TrackPlayerState CosmosTrackPlayer::getState() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return buildStateLocked();
}

std::optional<context_view::Entry> CosmosTrackPlayer::getCurrentTrack() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return current_track_;
}

bool CosmosTrackPlayer::isPlaying() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return phase_ == TrackPlayerPhase::Playing || phase_ == TrackPlayerPhase::Buffering;
}

StartReason CosmosTrackPlayer::getLastStartReason() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return last_start_reason_;
}

void CosmosTrackPlayer::injectLastStartReason(StartReason reason) {
    std::lock_guard<std::mutex> lock(mutex_);
    last_start_reason_ = reason;
}

std::string CosmosTrackPlayer::getActivePlaybackId() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return active_playback_id_;
}

VideoTelemetrySnapshot CosmosTrackPlayer::getTelemetrySnapshot() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return telemetry_;
}

int32_t CosmosTrackPlayer::postState(std::string_view json_utf8) {
    const auto parsed = json::parse_json(json_utf8);
    if (!parsed.has_value() || !parsed->is_object()) {
        CTP_LOGW("CosmosTrackPlayer::postState: Could not parse JSON body.");
        return -1;
    }

    const auto incoming_pid = parsed->get_string("playback_id");

    TrackPlayerState state_snap;
    std::function<void(const TrackPlayerState&)> state_cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_playback_id_.empty() ||
            !incoming_pid.has_value() ||
            *incoming_pid != active_playback_id_) {
            CTP_LOGW("CosmosTrackPlayer::postState: Playback identifier does not match expected.");
            return -2;
        }

        const int64_t now_ms = nowEpochMs();
        const auto ts = parsed->get_int64("timestamp");
        const auto pos = parsed->get_int64("position_as_of_timestamp");
        const int64_t effective_ts = (ts.has_value() && *ts > 0) ? *ts : now_ms;
        if (pos.has_value() && *pos >= 0) {
            telemetry_.position_ms = *pos;
            telemetry_.timestamp_ms = effective_ts;
        } else {
            telemetry_.position_ms = extrapolatedPositionLocked(effective_ts);
            telemetry_.timestamp_ms = effective_ts;
        }
        if (const auto dur = parsed->get_int64("duration");
            dur.has_value() && *dur > 0) {
            telemetry_.duration_ms = *dur;
        }
        if (const auto buf = parsed->get_bool("is_buffering"); buf.has_value()) {
            telemetry_.is_buffering = *buf;
        }
        if (const auto paused = parsed->get_bool("is_paused"); paused.has_value()) {
            telemetry_.is_paused = *paused;
        }
        if (const auto spd = parsed->get_double("playback_speed");
            spd.has_value() && std::isfinite(*spd) && *spd >= 0.0) {
            telemetry_.playback_speed = *spd;
        }
        if (const auto br = parsed->get_int64("audio_bitrate"); br.has_value()) {
            telemetry_.audio_bitrate = static_cast<int32_t>(*br);
        }
        if (const auto* bitrates = parsed->find("available_audio_bitrates");
            bitrates != nullptr && bitrates->is_array()) {
            telemetry_.available_audio_bitrates.clear();
            telemetry_.available_audio_bitrates.reserve(bitrates->array_value.size());
            for (const auto& item : bitrates->array_value) {
                if (item.is_int()) {
                    telemetry_.available_audio_bitrates.push_back(
                        static_cast<int32_t>(item.int_value));
                }
            }
        }
        if (const auto* marker_obj = parsed->find("marker");
            marker_obj != nullptr && marker_obj->is_object()) {
            if (const auto mname = marker_obj->get_string("name"); mname.has_value()) {
                telemetry_.marker_name = *mname;
            }
        }
        if (const auto surf = parsed->get_string("video_surface"); surf.has_value()) {
            telemetry_.video_surface = *surf;
            telemetry_.is_picture_in_picture =
                (*surf == "picture-in-picture" || *surf == "picture_in_picture");
        } else if (const auto* surf_val = parsed->find("video_surface");
                   surf_val != nullptr && surf_val->is_null()) {
            telemetry_.video_surface.clear();
            telemetry_.is_picture_in_picture = false;
        }
        if (const auto stype = parsed->get_string("streaming_type"); stype.has_value()) {
            telemetry_.streaming_type = *stype;
        }
        if (const auto pstack = parsed->get_string("playback_stack"); pstack.has_value()) {
            telemetry_.playback_stack = *pstack;
        }
        if (const auto sid = parsed->get_string("session_id"); sid.has_value()) {
            telemetry_.session_id = *sid;
        }
        if (const auto von = parsed->get_bool("is_video_on"); von.has_value()) {
            telemetry_.is_video_on = *von;
        }
        if (const auto bg = parsed->get_bool("is_background"); bg.has_value()) {
            telemetry_.is_background = *bg;
        }
        if (const auto fpos = parsed->get_int64("former_position"); fpos.has_value()) {
            telemetry_.former_position_ms = *fpos;
        }

        if (telemetry_.is_paused) {
            phase_ = TrackPlayerPhase::Paused;
        } else if (telemetry_.is_buffering) {
            phase_ = TrackPlayerPhase::Buffering;
        } else {
            phase_ = TrackPlayerPhase::Playing;
        }

        state_snap = buildStateLocked();
        state_cb = callbacks_.on_state_changed;
    }

    emitStateChanged(state_snap, state_cb);
    return 0;
}

bool CosmosTrackPlayer::isValidUnplayableReason(std::string_view token) noexcept {
    // Exact 13 Spotify `koe1` literals verified in `ytd1.java:160-200` & `master_video_contract.md` §1.2 C.
    return token == "not_available" ||
           token == "not_available_offline" ||
           token == "not_available_in_current_region" ||
           token == "nt_available_in_non_premium" ||
           token == "not_available_by_artist_ban" ||
           token == "local_file_not_found" ||
           token == "local_file_bad_format" ||
           token == "local_file_drm_protected" ||
           token == "user_streaming_disallowed" ||
           token == "user_capping_reached" ||
           token == "background" ||
           token == "driver_distracted" ||
           token == "missing_manifest_id";
}

int32_t CosmosTrackPlayer::postAdvance(std::string_view json_utf8) {
    const auto parsed = json::parse_json(json_utf8);
    if (!parsed.has_value() || !parsed->is_object()) {
        CTP_LOGW("CosmosTrackPlayer::postAdvance: Could not parse JSON body.");
        return -1;
    }

    const auto reason_opt = parsed->get_string("reason");
    if (!reason_opt.has_value() || reason_opt->empty()) {
        CTP_LOGW("CosmosTrackPlayer::postAdvance: Missing advance reason.");
        return -1;
    }

    AdvanceReason mapped_reason = AdvanceReason::EndOfTrack;
    if (*reason_opt == "finished") {
        mapped_reason = AdvanceReason::EndOfTrack;
    } else if (*reason_opt == "unplayable") {
        const auto unplayable_opt = parsed->get_string("unplayable_reason");
        if (!unplayable_opt.has_value() || !isValidUnplayableReason(*unplayable_opt)) {
            CTP_LOGW("CosmosTrackPlayer::postAdvance: Unplayable reason not specified or invalid.");
            return -1;
        }
        mapped_reason = AdvanceReason::Unplayable;
    } else {
        CTP_LOGW("CosmosTrackPlayer::postAdvance: Unknown advance reason: '%s'",
                 reason_opt->c_str());
        return -1;
    }

    const auto* pid_val = parsed->find("playback_id");
    std::optional<std::string> incoming_pid;
    if (pid_val != nullptr && !pid_val->is_null()) {
        if (!pid_val->is_string()) {
            return -1;
        }
        if (!pid_val->string_value.empty()) {
            incoming_pid = pid_val->string_value;
        }
    }

    std::function<void(AdvanceReason)> adv_cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (incoming_pid.has_value() && *incoming_pid != active_playback_id_) {
            CTP_LOGW("CosmosTrackPlayer::postAdvance: Playback identifier does not match expected.");
            return -2;
        }
        if (const auto stop_pos = parsed->get_int64("stop_position");
            stop_pos.has_value() && *stop_pos >= 0) {
            telemetry_.position_ms = *stop_pos;
        }
        adv_cb = callbacks_.advance_track;
    }

    if (adv_cb) {
        adv_cb(mapped_reason);
    }
    return 0;
}

VideoContextPlayerErrorCode CosmosTrackPlayer::mapErrorTypeToCode(
    std::string_view error_type) noexcept {
    if (error_type == "video_georestricted") {
        return VideoContextPlayerErrorCode::VideoGeographicallyRestricted;
    }
    if (error_type == "video_unsupported_platform_version") {
        return VideoContextPlayerErrorCode::VideoUnsupportedPlatformVersion;
    }
    if (error_type == "video_unsupported_client_version") {
        return VideoContextPlayerErrorCode::VideoUnsupportedClientVersion;
    }
    if (error_type == "video_unsupported_key_version") {
        return VideoContextPlayerErrorCode::VideoUnsupportedKeySystem;
    }
    if (error_type == "track_unavailable_offline") {
        return VideoContextPlayerErrorCode::OneTrackUnplayable;
    }
    if (error_type == "video_manifest_deleted") {
        return VideoContextPlayerErrorCode::VideoManifestDeleted;
    }
    if (error_type == "video_country_restricted") {
        return VideoContextPlayerErrorCode::VideoCountryRestricted;
    }
    if (error_type == "video_unavailable") {
        return VideoContextPlayerErrorCode::VideoUnavailable;
    }
    if (error_type == "video_catalogue_restricted") {
        return VideoContextPlayerErrorCode::VideoCatalogueRestricted;
    }
    if (error_type == "playback_stuck") {
        return VideoContextPlayerErrorCode::PlaybackStuck;
    }
    if (error_type == "timeout") {
        return VideoContextPlayerErrorCode::Timeout;
    }
    return VideoContextPlayerErrorCode::VideoPlaybackError;
}

int32_t CosmosTrackPlayer::postError(std::string_view json_utf8) {
    const auto parsed = json::parse_json(json_utf8);
    if (!parsed.has_value() || !parsed->is_object()) {
        CTP_LOGW("CosmosTrackPlayer::postError: Could not parse JSON body.");
        return -1;
    }

    const auto err_type = parsed->get_string("type");
    if (!err_type.has_value() || err_type->empty()) {
        CTP_LOGW("CosmosTrackPlayer::postError: Missing error type.");
        return -1;
    }

    std::string track_uri;
    if (const auto* data_obj = parsed->find("data");
        data_obj != nullptr && data_obj->is_object()) {
        if (const auto uri_opt = data_obj->get_string("track_uri"); uri_opt.has_value()) {
            track_uri = *uri_opt;
        }
    }

    const VideoContextPlayerErrorCode mapped_code = mapErrorTypeToCode(*err_type);

    std::string message = *err_type;
    if (!track_uri.empty()) {
        message += " (track_uri=" + track_uri + ")";
    }

    std::function<void(int32_t, const std::string&)> err_cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        phase_ = TrackPlayerPhase::Faulted;
        telemetry_.is_buffering = false;
        err_cb = callbacks_.on_error;
    }

    if (err_cb) {
        err_cb(static_cast<int32_t>(mapped_code), message);
    }
    return 0;
}

int32_t CosmosTrackPlayer::postEvent(std::string_view /*json_utf8*/) const noexcept {
    // 1:1 with liborbit-jni-spotify.so `sp://videoplayer/v1/event` handler (`ret` @ `0x0f4b4c4`).
    return 0;
}

void CosmosTrackPlayer::emitCommandJson(const std::string& json_payload,
                                        const CommandSink& sink) const {
    if (sink && !json_payload.empty()) {
        sink(json_payload);
    }
}

void CosmosTrackPlayer::emitStateChanged(
    const TrackPlayerState& snapshot,
    const std::function<void(const TrackPlayerState&)>& cb) const {
    if (cb) {
        cb(snapshot);
    }
}

int64_t CosmosTrackPlayer::nowEpochMs() noexcept {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               std::chrono::system_clock::now().time_since_epoch())
        .count();
}

int64_t CosmosTrackPlayer::extrapolatedPositionLocked(int64_t now_ms) const noexcept {
    const int64_t base = std::max<int64_t>(0, telemetry_.position_ms);
    int64_t dur = telemetry_.duration_ms;
    if (dur <= 0 && current_track_.has_value()) {
        dur = extractDurationHintMs(*current_track_);
    }
    const bool actively_playing =
        phase_ == TrackPlayerPhase::Playing &&
        !telemetry_.is_paused &&
        !telemetry_.is_buffering;
    if (!actively_playing || telemetry_.timestamp_ms <= 0 || now_ms <= telemetry_.timestamp_ms) {
        return (dur > 0 && base > dur) ? dur : base;
    }
    const double speed =
        (std::isfinite(telemetry_.playback_speed) && telemetry_.playback_speed > 0.0)
            ? telemetry_.playback_speed
            : 1.0;
    const int64_t elapsed_ms = now_ms - telemetry_.timestamp_ms;
    const int64_t extrapolated =
        base + static_cast<int64_t>(std::llround(static_cast<double>(elapsed_ms) * speed));
    const int64_t non_negative = std::max<int64_t>(0, extrapolated);
    return (dur > 0 && non_negative > dur) ? dur : non_negative;
}

TrackPlayerState CosmosTrackPlayer::buildStateLocked() const noexcept {
    TrackPlayerState st;
    st.phase = phase_;
    st.position_ms = extrapolatedPositionLocked(nowEpochMs());
    st.duration_ms = telemetry_.duration_ms;
    if (st.duration_ms <= 0 && current_track_.has_value()) {
        st.duration_ms = extractDurationHintMs(*current_track_);
    }
    st.playback_speed =
        (phase_ == TrackPlayerPhase::Playing)
            ? (telemetry_.playback_speed > 0.0 ? telemetry_.playback_speed : 1.0)
            : 0.0;
    return st;
}

std::string CosmosTrackPlayer::buildSubscribedJsonLocked() const {
    std::string out;
    out.reserve(192);
    out.append("{\"type\":\"SUBSCRIBED\",\"config\":");
    appendConfigObjectJson(out, config_);
    out.append(",\"is_list_player\":");
    appendJsonBool(out, is_list_player_);
    out.append(",\"automatically_sync_to_live_head\":");
    appendJsonBool(out, automatically_sync_to_live_head_);
    out.push_back('}');
    return out;
}

std::string CosmosTrackPlayer::buildConfigJsonLocked() const {
    std::string out;
    out.reserve(192);
    out.append("{\"type\":\"CONFIG\",\"config\":");
    appendConfigObjectJson(out, config_);
    out.append(",\"is_list_player\":");
    appendJsonBool(out, is_list_player_);
    out.append(",\"automatically_sync_to_live_head\":");
    appendJsonBool(out, automatically_sync_to_live_head_);
    out.push_back('}');
    return out;
}

std::string CosmosTrackPlayer::buildStartJsonLocked(const context_view::Entry& track,
                                                    StartReason reason,
                                                    int64_t start_position_ms,
                                                    bool start_paused,
                                                    const VideoStartContext& ctx) const {
    std::string out;
    out.reserve(1024);
    out.append("{\"type\":\"START\",\"seek_to\":");
    appendJsonInt64(out, start_position_ms);
    out.append(",\"position\":");
    appendJsonInt64(out, start_position_ms);

    if (ctx.end_position_ms.has_value()) {
        out.append(",\"end_position\":");
        appendJsonInt64(out, *ctx.end_position_ms);
    }
    if (ctx.stop_position_ms.has_value()) {
        out.append(",\"stop_position\":");
        appendJsonInt64(out, *ctx.stop_position_ms);
    }

    out.append(",\"track\":");
    appendTrackWithPlayOriginJson(out, ctx.play_origin, ctx.playback_id, ctx.context_uri, track);

    out.append(",\"future\":[");
    for (size_t i = 0; i < ctx.future_tracks.size(); ++i) {
        if (i > 0) out.push_back(',');
        appendTrackWithPlayOriginJson(out, ctx.play_origin, "", ctx.context_uri, ctx.future_tracks[i]);
    }
    out.append("],\"player_options\":{\"shuffling_context\":");
    appendJsonBool(out, ctx.player_options.shuffling_context);
    out.append(",\"repeating_context\":");
    appendJsonBool(out, ctx.player_options.repeating_context);
    out.append(",\"repeating_track\":");
    appendJsonBool(out, ctx.player_options.repeating_track);
    out.append("},\"initially_paused\":");
    appendJsonBool(out, start_paused);
    out.append(",\"system_initiated\":");
    appendJsonBool(out, ctx.system_initiated);
    out.append(",\"client_offline\":");
    appendJsonBool(out, ctx.client_offline);
    out.append(",\"start_reason\":");
    const std::string_view start_reason_str =
        !ctx.start_reason_override.empty()
            ? std::string_view(ctx.start_reason_override)
            : std::string_view(mapStartReasonToWireString(reason));
    json::append_json_quoted(out, start_reason_str);

    if (!ctx.session_id.empty()) {
        out.append(",\"session_id\":");
        json::append_json_quoted(out, ctx.session_id);
    }

    out.append(",\"config\":");
    appendConfigObjectJson(out, config_);
    out.append(",\"is_list_player\":");
    appendJsonBool(out, ctx.is_list_player);
    out.append(",\"automatically_sync_to_live_head\":");
    appendJsonBool(out, ctx.automatically_sync_to_live_head);
    out.push_back('}');
    return out;
}

std::string CosmosTrackPlayer::buildSimpleCommandJsonLocked(const char* type,
                                                            bool system_initiated) const {
    std::string out;
    out.reserve(160);
    out.append("{\"type\":");
    json::append_json_quoted(out, type);
    out.append(",\"system_initiated\":");
    appendJsonBool(out, system_initiated);
    out.append(",\"is_list_player\":");
    appendJsonBool(out, is_list_player_);
    out.append(",\"automatically_sync_to_live_head\":");
    appendJsonBool(out, automatically_sync_to_live_head_);
    out.push_back('}');
    return out;
}

std::string CosmosTrackPlayer::buildSeekToJsonLocked(int64_t position_ms,
                                                     bool system_initiated) const {
    std::string out;
    out.reserve(192);
    out.append("{\"type\":\"SEEK_TO\",\"seek_to\":");
    appendJsonInt64(out, position_ms);
    out.append(",\"position\":");
    appendJsonInt64(out, position_ms);
    out.append(",\"system_initiated\":");
    appendJsonBool(out, system_initiated);
    out.append(",\"is_list_player\":");
    appendJsonBool(out, is_list_player_);
    out.append(",\"automatically_sync_to_live_head\":");
    appendJsonBool(out, automatically_sync_to_live_head_);
    out.push_back('}');
    return out;
}

std::string CosmosTrackPlayer::buildSetStopPositionJsonLocked(
    std::optional<int64_t> stop_position_ms) const {
    std::string out;
    out.reserve(160);
    out.append("{\"type\":\"SET_STOP_POSITION\",\"stop_position\":");
    if (stop_position_ms.has_value()) {
        appendJsonInt64(out, *stop_position_ms);
    } else {
        out.append("null");
    }
    out.append(",\"is_list_player\":");
    appendJsonBool(out, is_list_player_);
    out.append(",\"automatically_sync_to_live_head\":");
    appendJsonBool(out, automatically_sync_to_live_head_);
    out.push_back('}');
    return out;
}

std::string CosmosTrackPlayer::buildSetMarkersJsonLocked(
    std::optional<int64_t> boundary_start_ms,
    std::optional<int64_t> boundary_end_ms,
    const std::vector<VideoMarker>& markers) const {
    std::string out;
    out.reserve(256);
    out.append("{\"type\":\"SET_MARKERS\"");
    if (boundary_start_ms.has_value()) {
        out.append(",\"marker_boundary_start\":");
        appendJsonInt64(out, *boundary_start_ms);
    }
    if (boundary_end_ms.has_value()) {
        out.append(",\"marker_boundary_end\":");
        appendJsonInt64(out, *boundary_end_ms);
    }
    out.append(",\"markers\":[");
    for (size_t i = 0; i < markers.size(); ++i) {
        if (i > 0) out.push_back(',');
        out.append("{\"name\":");
        json::append_json_quoted(out, markers[i].name);
        if (markers[i].alignment.has_value()) {
            out.append(",\"alignment\":");
            appendJsonInt64(out, *markers[i].alignment);
        }
        if (markers[i].offset.has_value()) {
            out.append(",\"offset\":");
            appendJsonInt64(out, *markers[i].offset);
        }
        if (markers[i].period.has_value()) {
            out.append(",\"period\":");
            appendJsonInt64(out, *markers[i].period);
        }
        out.push_back('}');
    }
    out.append("],\"is_list_player\":");
    appendJsonBool(out, is_list_player_);
    out.append(",\"automatically_sync_to_live_head\":");
    appendJsonBool(out, automatically_sync_to_live_head_);
    out.push_back('}');
    return out;
}

std::string CosmosTrackPlayer::buildPrefetchTracksJsonLocked(
    const std::vector<context_view::Entry>& tracks) const {
    std::string out;
    out.reserve(256 + tracks.size() * 128);
    out.append("{\"type\":\"PREFETCH_TRACKS\",\"tracks\":[");
    for (size_t i = 0; i < tracks.size(); ++i) {
        if (i > 0) out.push_back(',');
        appendContextTrackJson(out, tracks[i]);
    }
    out.append("],\"is_list_player\":");
    appendJsonBool(out, is_list_player_);
    out.append(",\"automatically_sync_to_live_head\":");
    appendJsonBool(out, automatically_sync_to_live_head_);
    out.push_back('}');
    return out;
}

int64_t CosmosTrackPlayer::extractDurationHintMs(const context_view::Entry& track) noexcept {
    const auto parsed = extractInt64Metadata(track, "duration");
    return (parsed.has_value() && *parsed > 0) ? *parsed : 0;
}

std::optional<int64_t> CosmosTrackPlayer::extractInt64Metadata(
    const context_view::Entry& track,
    const char* key) noexcept {
    const auto it = track.metadata.find(key);
    if (it == track.metadata.end() || it->second.empty()) {
        return std::nullopt;
    }
    int64_t val = 0;
    const auto [ptr, ec] = std::from_chars(
        it->second.data(),
        it->second.data() + it->second.size(),
        val);
    if (ec != std::errc{} || ptr != it->second.data() + it->second.size()) {
        return std::nullopt;
    }
    return val;
}

const char* CosmosTrackPlayer::mapStartReasonToWireString(StartReason reason) noexcept {
    switch (reason) {
        case StartReason::PlayCommand:
            return "play_context";
        case StartReason::TrackAdvance:
            return "track_advance";
        case StartReason::SkipNext:
            return "skip_next";
        case StartReason::SkipPrev:
            return "skip_prev";
        case StartReason::PreparePlay:
            return "appload";
    }
    return "unknown";
}

std::string CosmosTrackPlayer::generateFallbackPlaybackId() {
    static std::atomic<uint64_t> counter{1};
    const uint64_t seq = counter.fetch_add(1, std::memory_order_relaxed);
    const uint64_t now = static_cast<uint64_t>(
        std::chrono::steady_clock::now().time_since_epoch().count());
    const uint64_t hi = now ^ (seq * 0x9e3779b97f4a7c15ULL);
    const uint64_t lo = (now >> 17) ^ (seq * 0xbf58476d1ce4e5b9ULL);
    char buf[33];
    std::snprintf(buf,
                  sizeof(buf),
                  "%016llx%016llx",
                  static_cast<unsigned long long>(hi),
                  static_cast<unsigned long long>(lo));
    return std::string(buf, 32);
}

}  // namespace spotify::player::rendering
