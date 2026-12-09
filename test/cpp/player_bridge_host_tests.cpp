#include <cassert>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <future>
#include <iostream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "mock_hooks.h"

#include "ProtobufWireHelper.h"
#include "cache/DiskCache.h"
#include "content_delivery/HeadFileManager.h"
#include "content_delivery/StorageResolveClient.h"
#include "drm/AndroidPlayPlayAuthProvider.h"
#include "drm/PlayPlayLicenseClient.h"
#include "metadata/TrackInfoProvider.h"
#include "streamer/UserAudioQualityPolicy.h"
#include "network/NativeTrafficController.h"
#include "network/AuthSessionStore.h"
#include "network/NativeHttpClient.h"
#if defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)
#include "offline/OfflineDownloadManager.h"
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#else
#include "player/ContextPlayerImpl.h"
#include "rendering/AudioTrackPlayer.h"
#include "rendering/CoreAudioTrackPlayer.h"
#include "rendering/RoutingTrackPlayer.h"
#include "rendering/TrackPlayer.h"
#endif
#include "streamer/FileStreamerImpl.h"

using namespace spotify::player;
#if !defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)
using namespace spotify::player::rendering;
#endif
using namespace spotify::player::test;

namespace {

#define TEST_CHECK(cond)                                                       \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::cerr << "CHECK FAILED at line " << __LINE__ << ": " << #cond  \
                      << "\n";                                                 \
            std::abort();                                                      \
        }                                                                      \
    } while (false)

#if !defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)

void write_varint(std::vector<uint8_t>& out, uint64_t val) {
    while (val >= 0x80) {
        out.push_back(static_cast<uint8_t>((val & 0x7FU) | 0x80U));
        val >>= 7U;
    }
    out.push_back(static_cast<uint8_t>(val));
}

void write_len_delimited(std::vector<uint8_t>& out, uint32_t field, const std::vector<uint8_t>& sub) {
    write_varint(out, (static_cast<uint64_t>(field) << 3U) | 2U);
    write_varint(out, sub.size());
    out.insert(out.end(), sub.begin(), sub.end());
}

void write_str(std::vector<uint8_t>& out, uint32_t field, const std::string& s) {
    write_varint(out, (static_cast<uint64_t>(field) << 3U) | 2U);
    write_varint(out, s.size());
    out.insert(out.end(), s.begin(), s.end());
}

void write_double(std::vector<uint8_t>& out, uint32_t field, double v) {
    write_varint(out, (static_cast<uint64_t>(field) << 3U) | 1U);
    uint64_t bits = 0;
    std::memcpy(&bits, &v, sizeof(bits));
    for (int i = 0; i < 8; ++i) {
        out.push_back(static_cast<uint8_t>((bits >> (i * 8)) & 0xFFU));
    }
}

void write_varint_field(std::vector<uint8_t>& out, uint32_t field, uint64_t v) {
    write_varint(out, (static_cast<uint64_t>(field) << 3U) | 0U);
    write_varint(out, v);
}

std::vector<uint8_t> make_context_track(const std::string& uri, const std::string& uid) {
    std::vector<uint8_t> b;
    write_str(b, 1, uri);
    write_str(b, 2, uid);
    return b;
}

std::vector<uint8_t> make_provided_track(const std::string& uri,
                                         const std::string& uid,
                                         const std::string& provider = "context") {
    std::vector<uint8_t> b;
    write_str(b, 1, uri);
    write_str(b, 2, uid);
    write_str(b, 4, provider);
    return b;
}

std::vector<uint8_t> make_prepare_play_payload(const std::string& context_uri,
                                               const std::vector<std::pair<std::string, std::string>>& tracks,
                                               bool initially_paused = false) {
    std::vector<uint8_t> page;
    for (const auto& [uri, uid] : tracks) {
        write_len_delimited(page, 1, make_context_track(uri, uid));
    }
    write_str(page, 3, context_uri + "/page0");

    std::vector<uint8_t> ctx;
    write_len_delimited(ctx, 1, page);
    write_str(ctx, 3, context_uri);

    std::vector<uint8_t> prep_opts;
    if (initially_paused) {
        write_varint_field(prep_opts, 5, 1);
    }

    std::vector<uint8_t> origin;
    write_str(origin, 1, "host_test");

    std::vector<uint8_t> prep_req;
    write_len_delimited(prep_req, 1, ctx);
    if (!prep_opts.empty()) {
        write_len_delimited(prep_req, 2, prep_opts);
    }
    write_len_delimited(prep_req, 3, origin);

    std::vector<uint8_t> play_req;
    write_len_delimited(play_req, 1, prep_req);
    return play_req;
}

std::vector<uint8_t> make_play_prepared_payload(const std::string& session_id, double speed = 0.0) {
    std::vector<uint8_t> b;
    write_str(b, 1, session_id);
    if (speed > 0.0) {
        std::vector<uint8_t> opts;
        write_double(opts, 4, speed);
        write_len_delimited(b, 2, opts);
    }
    return b;
}

std::vector<uint8_t> make_set_queue_payload(uint64_t revision,
                                            const std::vector<std::pair<std::string, std::string>>& next_tracks) {
    std::vector<uint8_t> b;
    for (const auto& [uri, uid] : next_tracks) {
        write_len_delimited(b, 1, make_provided_track(uri, uid));
    }
    write_varint_field(b, 3, revision);
    return b;
}

struct DecodedResponse {
    int32_t error{0};
    std::string reasons;
};

[[maybe_unused]] DecodedResponse decode_response_with_reasons(const std::vector<uint8_t>& bytes) {
    DecodedResponse r;
    const uint8_t* ptr = bytes.data();
    const uint8_t* end = bytes.data() + bytes.size();
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 0) {
            uint64_t v = 0;
            if (!decode_varint(ptr, end, v)) break;
            r.error = static_cast<int32_t>(v);
        } else if (f == 2 && w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
            r.reasons.assign(reinterpret_cast<const char*>(ptr), static_cast<size_t>(len));
            ptr += static_cast<size_t>(len);
        } else {
            break;
        }
    }
    return r;
}

std::string decode_session_response(const std::vector<uint8_t>& bytes) {
    std::string sid;
    const uint8_t* ptr = bytes.data();
    const uint8_t* end = bytes.data() + bytes.size();
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
            sid.assign(reinterpret_cast<const char*>(ptr), static_cast<size_t>(len));
            ptr += static_cast<size_t>(len);
        } else {
            break;
        }
    }
    return sid;
}

uint64_t decode_queue_revision(const std::vector<uint8_t>& bytes) {
    const uint8_t* ptr = bytes.data();
    const uint8_t* end = bytes.data() + bytes.size();
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 0) {
            uint64_t v = 0;
            if (!decode_varint(ptr, end, v)) break;
            return v;
        } else if (w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
            ptr += static_cast<size_t>(len);
        } else if (w == 0) {
            uint64_t v = 0;
            if (!decode_varint(ptr, end, v)) break;
        } else {
            break;
        }
    }
    return 0;
}

uint64_t encode_zigzag32(int32_t value) {
    const uint32_t u = static_cast<uint32_t>(value);
    return static_cast<uint64_t>((u << 1) ^ static_cast<uint32_t>(value >> 31));
}

void seed_playable_ogg_track(spotify::metadata::TrackInfoProvider& tip,
                             const std::string& uri,
                             const std::string& file_id_hex_40,
                             uint32_t duration_ms = 180000) {
    // Wire Metadata$Track: 1=gid(16B), 2=name, 7=sint32 duration(ms), 12=AudioFile{1=file_id(20B), 2=OGG_VORBIS_320(2)}
    std::vector<uint8_t> audio_file;
    std::vector<uint8_t> fid_bytes;
    for (size_t i = 0; i + 1 < file_id_hex_40.size(); i += 2) {
        auto hex_nibble = [](char ch) -> uint8_t {
            if (ch >= '0' && ch <= '9') return static_cast<uint8_t>(ch - '0');
            if (ch >= 'a' && ch <= 'f') return static_cast<uint8_t>(ch - 'a' + 10);
            return static_cast<uint8_t>(ch - 'A' + 10);
        };
        fid_bytes.push_back(static_cast<uint8_t>((hex_nibble(file_id_hex_40[i]) << 4) | hex_nibble(file_id_hex_40[i + 1])));
    }
    write_len_delimited(audio_file, 1, fid_bytes);
    write_varint_field(audio_file, 2, 2);  // OGG_VORBIS_320

    std::vector<uint8_t> track_pb;
    write_str(track_pb, 2, "Track " + uri);
    write_varint_field(track_pb, 7, encode_zigzag32(static_cast<int32_t>(duration_ms)));
    write_len_delimited(track_pb, 12, audio_file);

    // TrackV4 extension kind = 10
    tip.seedExtensionPayload(10, uri, track_pb.data(), track_pb.size());
}

void seed_unplayable_track(spotify::metadata::TrackInfoProvider& tip, const std::string& uri) {
    std::vector<uint8_t> track_pb;
    write_str(track_pb, 2, "Unplayable " + uri);
    write_varint_field(track_pb, 7, encode_zigzag32(120000));
    tip.seedExtensionPayload(10, uri, track_pb.data(), track_pb.size());
}

struct TestEnv {
    spotify::cache::DiskCache disk_cache;
    spotify::network::AuthSessionStore auth_store;
    spotify::network::NativeHttpClient http_client{auth_store};
    spotify::content_delivery::HeadFileManager head_mgr{disk_cache, auth_store, http_client};
    spotify::content_delivery::StorageResolveClient storage_resolve{http_client};
    spotify::drm::AndroidPlayPlayAuthProvider auth_provider{http_client, auth_store};
    spotify::drm::PlayPlayLicenseClient playplay{http_client, disk_cache, auth_provider};
    spotify::streamer::FileStreamerImpl streamer{head_mgr, storage_resolve, playplay, auth_store};
    AudioEngine engine;
    spotify::metadata::TrackInfoProvider tip{
        auth_store,
        [](const std::string&,
           const std::vector<uint8_t>&,
           const std::string&,
           const std::vector<std::pair<std::string, std::string>>&) {
            return spotify::network::HttpResponse{};
        }};
};

class MockChildPlayer final : public TrackPlayer {
public:
    explicit MockChildPlayer(std::string prefix) : prefix_(std::move(prefix)) {}

    void setCallbacks(TrackPlayerCallbacks callbacks) override {
        std::lock_guard<std::mutex> lock(mu_);
        cbs_ = std::move(callbacks);
    }

    bool start(const context_view::Entry& track, StartReason reason, int64_t pos_ms, bool start_paused) override {
        std::lock_guard<std::mutex> lock(mu_);
        current_ = track;
        last_reason_ = reason;
        state_.track_uri = track.uri;
        state_.track_uid = track.uid;
        state_.position_ms = pos_ms;
        state_.duration_ms = 100000;
        state_.phase = start_paused ? TrackPlayerPhase::Paused : TrackPlayerPhase::Playing;
        state_.reason = TrackPlayerEventReason::Lifecycle;
        state_.command_seq = cmd_seq_;
        return true;
    }

    bool advance(const context_view::Entry& next_track, int64_t pos_ms) override {
        return start(next_track, StartReason::TrackAdvance, pos_ms, false);
    }

    void stop(StopReason) override {
        std::lock_guard<std::mutex> lock(mu_);
        state_.phase = TrackPlayerPhase::Stopped;
        current_.reset();
    }

    bool pause() override {
        std::lock_guard<std::mutex> lock(mu_);
        state_.phase = TrackPlayerPhase::Paused;
        return true;
    }
    bool canPause() const override { return true; }
    bool resume() override {
        std::lock_guard<std::mutex> lock(mu_);
        state_.phase = TrackPlayerPhase::Playing;
        return true;
    }
    bool seek(int64_t pos_ms, SeekOrigin) override {
        std::lock_guard<std::mutex> lock(mu_);
        state_.position_ms = pos_ms;
        state_.reason = TrackPlayerEventReason::SeekLanded;
        return true;
    }
    void setPlaybackSpeed(double) override {}
    int64_t getPosition() const override {
        std::lock_guard<std::mutex> lock(mu_);
        return state_.position_ms;
    }
    int64_t getDuration() const override { return 100000; }
    bool canPlay(const context_view::Entry& track) const override {
        return track.uri.rfind(prefix_, 0) == 0;
    }
    TrackPlayerState getState() const override {
        std::lock_guard<std::mutex> lock(mu_);
        return state_;
    }
    std::optional<context_view::Entry> getCurrentTrack() const override {
        std::lock_guard<std::mutex> lock(mu_);
        return current_;
    }
    bool isPlaying() const override {
        std::lock_guard<std::mutex> lock(mu_);
        return state_.phase == TrackPlayerPhase::Playing;
    }
    StartReason getLastStartReason() const override { return last_reason_; }
    void injectLastStartReason(StartReason reason) override { last_reason_ = reason; }
    void setCommandSequence(uint64_t command_seq) override { cmd_seq_ = command_seq; }

    void fireStaleState(int64_t pos) {
        TrackPlayerCallbacks copy;
        TrackPlayerState st;
        {
            std::lock_guard<std::mutex> lock(mu_);
            copy = cbs_;
            st = state_;
            st.position_ms = pos;
        }
        if (copy.on_state_changed) copy.on_state_changed(st);
    }
    void fireStaleAdvance() {
        TrackPlayerCallbacks copy;
        {
            std::lock_guard<std::mutex> lock(mu_);
            copy = cbs_;
        }
        if (copy.advance_track) copy.advance_track(AdvanceReason::EndOfTrack);
    }
    void fireStaleSeek(int64_t pos) {
        TrackPlayerCallbacks copy;
        TrackPlayerState st;
        {
            std::lock_guard<std::mutex> lock(mu_);
            copy = cbs_;
            st = state_;
            st.position_ms = pos;
            st.reason = TrackPlayerEventReason::SeekLanded;
        }
        if (copy.on_state_changed) copy.on_state_changed(st);
    }
    void fireStaleError() {
        TrackPlayerCallbacks copy;
        {
            std::lock_guard<std::mutex> lock(mu_);
            copy = cbs_;
        }
        if (copy.on_error) copy.on_error(-1, "stale");
    }

private:
    std::string prefix_;
    mutable std::mutex mu_;
    TrackPlayerCallbacks cbs_;
    std::optional<context_view::Entry> current_;
    TrackPlayerState state_;
    StartReason last_reason_{StartReason::PlayCommand};
    uint64_t cmd_seq_{0};
};

void test_routing_player_callback_gating_and_teardown() {
    auto child_a = std::make_shared<MockChildPlayer>("spotify:a:");
    auto child_b = std::make_shared<MockChildPlayer>("spotify:b:");
    auto router = std::make_shared<RoutingTrackPlayer>(
        std::vector<std::shared_ptr<TrackPlayer>>{child_a, child_b},
        nullptr);

    std::atomic<int> state_events{0};
    std::atomic<int> advance_events{0};
    std::atomic<int> seek_events{0};
    std::atomic<int> error_events{0};
    TrackPlayerCallbacks parent_cbs;
    parent_cbs.on_state_changed = [&](const TrackPlayerState& st) {
        state_events++;
        if (st.reason == TrackPlayerEventReason::SeekLanded) {
            seek_events++;
        }
    };
    parent_cbs.advance_track = [&](AdvanceReason) { advance_events++; };
    parent_cbs.on_error = [&](int32_t, const std::string&) { error_events++; };
    router->setCallbacks(parent_cbs);

    context_view::Entry ta;
    ta.uri = "spotify:a:1";
    ta.uid = "a1";
    TEST_CHECK(router->start(ta, StartReason::PlayCommand, 0, false));

    // Switch to child B; child A is stopped.
    context_view::Entry tb;
    tb.uri = "spotify:b:1";
    tb.uid = "b1";
    TEST_CHECK(router->start(tb, StartReason::TrackAdvance, 0, false));

    const int s_before = state_events.load();
    child_a->fireStaleState(999);
    child_a->fireStaleAdvance();
    child_a->fireStaleSeek(777);
    child_a->fireStaleError();
    TEST_CHECK(state_events.load() == s_before);
    TEST_CHECK(advance_events.load() == 0);
    TEST_CHECK(seek_events.load() == 0);
    TEST_CHECK(error_events.load() == 0);

    // Active child B propagates properly.
    child_b->fireStaleSeek(1234);
    child_b->fireStaleAdvance();
    TEST_CHECK(seek_events.load() == 1);
    TEST_CHECK(advance_events.load() == 1);

    // Stop active player -> child B callbacks are now gated too.
    router->stop(StopReason::ExplicitStop);
    child_b->fireStaleAdvance();
    child_b->fireStaleSeek(555);
    TEST_CHECK(advance_events.load() == 1);
    TEST_CHECK(seek_events.load() == 1);
    std::cout << "[PASS] test_routing_player_callback_gating_and_teardown\n";
}

void test_core_player_auth_gated_chunk0_pause_and_403_fallback() {
    TestEnv env;
    auto& sc = streamerController(&env.streamer);
    auto& ec = engineController(&env.engine);

    sc.on_lookup_cached_head = [](const std::string&) { return std::string(); };
    sc.on_acquire_head = [](const std::string& fid, const spotify::network::CancelPredicate&) {
        return "/tmp/cached_head_" + fid + ".ogg";
    };

    // Candidate 1 fails with HTTP 403 Restricted, Candidate 2 succeeds.
    sc.on_resolve_ogg = [](int32_t fmt,
                           const std::string& fid,
                           const spotify::network::CancelPredicate&,
                           spotify::network::AcquisitionIntent) {
        spotify::streamer::ResolvedFullStream r;
        r.format_code = fmt;
        r.file_id_hex = fid;
        if (fmt == 2) {  // 320 kbps 403 restricted
            r.http_status = 403;
            r.restricted = true;
            r.status = spotify::streamer::StreamResolutionStatus::Restricted;
            return r;
        }
        r.cdn_urls = {"https://cdn.example/160_" + fid};
        r.cdn_url = r.cdn_urls.front();
        r.encryption_scheme = spotify::streamer::StreamEncryptionScheme::PlayPlayAesCtr;
        r.status = spotify::streamer::StreamResolutionStatus::Ok;
        return r;
    };

    auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
    std::mutex cb_mu;
    std::vector<TrackPlayerState> states;
    std::vector<std::string> errors;
    std::optional<context_view::Entry> peek_entry;
    core->setHandlers(
        [](uint64_t) {},
        [&](const TrackPlayerState& st) {
            std::lock_guard<std::mutex> lock(cb_mu);
            states.push_back(st);
        },
        [&](int32_t, const std::string& msg, uint64_t) {
            std::lock_guard<std::mutex> lock(cb_mu);
            errors.push_back(msg);
        },
        [&]() -> std::optional<context_view::Entry> {
            std::lock_guard<std::mutex> lock(cb_mu);
            return peek_entry;
        });

    spotify::metadata::TrackInfo info;
    info.uri = "spotify:track:authgate";
    info.duration_ms = 210000;
    info.files.push_back({std::string(40, 'a'), 2});  // 320 kbps
    info.files.push_back({std::string(40, 'b'), 1});  // 160 kbps

    TEST_CHECK(core->startRemoteTrack(info, 0, false, "u_auth"));
    // Wait briefly for start worker to call loadOggPlayPlayTrack
    for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.load_ogg_calls.load() == 1);
    AudioEngineController::LoadOggRecord load_rec;
    {
        std::lock_guard<std::mutex> lock(ec.mu);
        TEST_CHECK(!ec.ogg_loads.empty());
        load_rec = ec.ogg_loads.back();
    }
    // Instant Chunk 0 start: policy excludes restricted bitrates up front so audio begins <50ms.
    TEST_CHECK(load_rec.hold_play_until_authorized == false);
    TEST_CHECK(core->getPhase() != TrackPlayerPhase::Playing);

    // Pause while Prebuffering awaiting entitlement -> must honor pause intent cleanly!
    TEST_CHECK(core->pause());
    TEST_CHECK(!ec.auto_play.load());
    TEST_CHECK(core->getPhase() == TrackPlayerPhase::Paused);
    TEST_CHECK(core->resume());
    TEST_CHECK(ec.auto_play.load() == true);

    // Invoke resolve_cb for candidate 1 (320 kbps -> 403 Restricted); CoreAudioTrackPlayer should
    // fall back to candidate 2 (160 kbps) without surfacing a spurious error!
    OggPlayPlayBodyResult body1 = load_rec.resolve_cb([]() { return false; });
    TEST_CHECK(body1.ok == false);
    TEST_CHECK(body1.restricted == true);
    TEST_CHECK(body1.error_status == EngineStatus::ErrorAuth);

    for (int i = 0; i < 100 && ec.load_ogg_calls.load() < 2; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.load_ogg_calls.load() == 2);
    AudioEngineController::LoadOggRecord load_rec2;
    {
        std::lock_guard<std::mutex> lock(ec.mu);
        load_rec2 = ec.ogg_loads.back();
    }
    TEST_CHECK(load_rec2.hold_play_until_authorized == false);
    OggPlayPlayBodyResult body2 = load_rec2.resolve_cb([]() { return false; });
    TEST_CHECK(body2.ok == true);
    TEST_CHECK(body2.cdn_urls.size() == 1);
    TEST_CHECK(body2.url_refresh_cb != nullptr);
    auto refreshed = body2.url_refresh_cb();
    TEST_CHECK(!refreshed.empty());
    TEST_CHECK(sc.refresh_ogg_calls.load() >= 1);
    {
        std::lock_guard<std::mutex> lock(cb_mu);
        TEST_CHECK(errors.empty());
    }

    // Now test terminal auth failure check: if ALL candidates fail 403, both resolve ok=false + ErrorAuth.
    sc.on_resolve_ogg = [](int32_t fmt,
                           const std::string& fid,
                           const spotify::network::CancelPredicate&,
                           spotify::network::AcquisitionIntent) {
        spotify::streamer::ResolvedFullStream r;
        r.format_code = fmt;
        r.file_id_hex = fid;
        r.http_status = 403;
        r.restricted = true;
        r.status = spotify::streamer::StreamResolutionStatus::AuthError;
        return r;
    };
    TEST_CHECK(core->startRemoteTrack(info, 0, false, "u_auth"));
    for (int i = 0; i < 100 && ec.load_ogg_calls.load() < 3; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.load_ogg_calls.load() >= 3);
    {
        std::lock_guard<std::mutex> lock(ec.mu);
        load_rec = ec.ogg_loads.back();
    }
    OggPlayPlayBodyResult fail_body1 = load_rec.resolve_cb([]() { return false; });
    TEST_CHECK(fail_body1.ok == false);
    TEST_CHECK(fail_body1.error_status == EngineStatus::ErrorAuth);
    for (int i = 0; i < 100 && ec.load_ogg_calls.load() < 4; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.load_ogg_calls.load() >= 4);
    {
        std::lock_guard<std::mutex> lock(ec.mu);
        load_rec2 = ec.ogg_loads.back();
    }
    OggPlayPlayBodyResult fail_body2 = load_rec2.resolve_cb([]() { return false; });
    TEST_CHECK(fail_body2.ok == false);
    TEST_CHECK(fail_body2.error_status == EngineStatus::ErrorAuth);

    core->stop();
    std::cout << "[PASS] test_core_player_auth_gated_chunk0_pause_and_403_fallback\n";
}

void test_core_player_2slot_precue_advance_speed_and_seek_landed() {
    TestEnv env;
    auto& sc = streamerController(&env.streamer);
    auto& ec = engineController(&env.engine);
    sc.on_lookup_cached_head = [](const std::string& fid) { return "/tmp/head_" + fid + ".ogg"; };

    spotify::metadata::TrackInfo info2;
    info2.uri = "spotify:track:two";
    info2.duration_ms = 185000;
    info2.files.push_back({std::string(40, '2'), 2});
    seed_playable_ogg_track(env.tip, info2.uri, std::string(40, '2'), 185000);
    context_view::Entry e2;
    e2.uri = info2.uri;
    e2.uid = "u2";

    auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
    std::atomic<int> seek_landed_count{0};
    std::atomic<int> speed_changed_count{0};
    std::atomic<int64_t> last_seek_landed_pos{0};
    std::mutex peek_mu;
    std::optional<context_view::Entry> peek_next_entry = e2;
    core->setHandlers(
        [](uint64_t) {},
        [&](const TrackPlayerState& st) {
            if (st.reason == TrackPlayerEventReason::SpeedChanged) {
                speed_changed_count++;
            }
            if (st.reason == TrackPlayerEventReason::SeekLanded) {
                seek_landed_count++;
                last_seek_landed_pos.store(st.position_ms);
            }
        },
        [](int32_t, const std::string&, uint64_t) {},
        [&]() -> std::optional<context_view::Entry> {
            std::lock_guard<std::mutex> lock(peek_mu);
            return peek_next_entry;
        });

    spotify::metadata::TrackInfo info1;
    info1.uri = "spotify:track:one";
    info1.duration_ms = 120000;
    info1.files.push_back({std::string(40, '1'), 2});

    TEST_CHECK(core->startRemoteTrack(info1, 0, false, "u1"));
    for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.load_ogg_calls.load() == 1);
    // Track 2 pre-cue MUST NOT steal bandwidth before Track 1 auth resolves!
    TEST_CHECK(ec.prepare_next_ogg_calls.load() == 0);

    {
        AudioEngineController::LoadOggRecord rec;
        {
            std::lock_guard<std::mutex> lock(ec.mu);
            rec = ec.ogg_loads.back();
        }
        TEST_CHECK(rec.resolve_cb([]() { return false; }).ok == true);
    }
    simulateEngineState(&env.engine, EngineState::Playing);
    TEST_CHECK(core->getPhase() == TrackPlayerPhase::Playing);

    // Pre-cue Worker triggered automatically after Track 1 auth completed!
    for (int i = 0; i < 100 && ec.queue_next_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.prepare_next_ogg_calls.load() >= 1);
    TEST_CHECK(ec.queue_next_calls.load() >= 1);

    // Speed change propagates to AudioEngine and emits SpeedChanged
    core->setPlaybackSpeed(1.75);
    TEST_CHECK(ec.playback_speed.load() == 1.75);
    TEST_CHECK(speed_changed_count.load() >= 1);

    // Seek landed propagation
    TEST_CHECK(core->seek(42123));
    TEST_CHECK(seek_landed_count.load() >= 1);
    TEST_CHECK(last_seek_landed_pos.load() == 42123);

    // Advance without tearing down engine!
    const int stops_before = ec.stop_calls.load();
    TEST_CHECK(core->tryAdvanceToPreparedOrPromoted(e2.uri, e2.uid, 185000, 0));
    TEST_CHECK(ec.switch_next_calls.load() == 1);
    TEST_CHECK(ec.stop_calls.load() == stops_before);
    TEST_CHECK(core->getStateSnapshot().track_uid == "u2");

    // Invalidate next slot calls clearNext
    core->invalidateNext();
    TEST_CHECK(ec.clear_next_calls.load() >= 1);

    core->stop();
    std::cout << "[PASS] test_core_player_2slot_precue_advance_speed_and_seek_landed\n";
}

void test_audio_player_pending_start_generation_unplayable_and_advance() {
    TestEnv env;
    auto& sc = streamerController(&env.streamer);
    auto& ec = engineController(&env.engine);
    sc.on_lookup_cached_head = [](const std::string& fid) { return "/tmp/head_" + fid + ".ogg"; };

    auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
    auto atp = std::make_shared<AudioTrackPlayer>(core, env.tip);

    std::atomic<int> advance_unplayable_calls{0};
    std::string active_started_uri;
    std::mutex mu;
    TrackPlayerCallbacks cbs;
    cbs.advance_track = [&](AdvanceReason r) {
        if (r == AdvanceReason::Unplayable) {
            advance_unplayable_calls++;
        }
    };
    cbs.on_state_changed = [&](const TrackPlayerState& st) {
        std::lock_guard<std::mutex> lock(mu);
        if (!st.track_uri.empty()) {
            active_started_uri = st.track_uri;
        }
    };
    atp->setCallbacks(cbs);

    // 1) Generation TOCTOU: start U1 (uncached), immediately supersede with U2 (uncached),
    // then deliver U1 metadata -> U1 MUST NOT hijack playback!
    context_view::Entry u1;
    u1.uri = "spotify:track:race1";
    u1.uid = "r1";
    context_view::Entry u2;
    u2.uri = "spotify:track:race2";
    u2.uid = "r2";
    TEST_CHECK(atp->start(u1, StartReason::PlayCommand, 0, false));
    TEST_CHECK(atp->start(u2, StartReason::TrackAdvance, 0, false));
    seed_playable_ogg_track(env.tip, u1.uri, std::string(40, '3'));
    std::this_thread::sleep_for(std::chrono::milliseconds(30));
    TEST_CHECK(ec.load_ogg_calls.load() == 0);

    seed_playable_ogg_track(env.tip, u2.uri, std::string(40, '4'));
    for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.load_ogg_calls.load() == 1);
    TEST_CHECK(atp->getCurrentTrack()->uri == u2.uri);
    {
        AudioEngineController::LoadOggRecord rec;
        {
            std::lock_guard<std::mutex> lock(ec.mu);
            rec = ec.ogg_loads.back();
        }
        TEST_CHECK(rec.resolve_cb([]() { return false; }).ok == true);
    }

    // 2) Pre-cue U3 and advance() via Slot 2 without stopping!
    context_view::Entry u3;
    u3.uri = "spotify:track:next3";
    u3.uid = "r3";
    seed_playable_ogg_track(env.tip, u3.uri, std::string(40, '5'));
    auto u3_info = env.tip.getCached(u3.uri);
    TEST_CHECK(u3_info.has_value());
    TrackPlayerCallbacks cbs2 = cbs;
    cbs2.peek_track = [&](bool) -> std::optional<context_view::Entry> { return u3; };
    atp->setCallbacks(cbs2);
    simulateEngineState(&env.engine, EngineState::Playing);
    core->onNextTrackMetadataAvailable(u3.uri, *u3_info);
    for (int i = 0; i < 100 && ec.queue_next_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.queue_next_calls.load() >= 1);
    const int stops_before = ec.stop_calls.load();
    TEST_CHECK(atp->advance(u3, 0));
    TEST_CHECK(ec.stop_calls.load() == stops_before);

    // 3) Unplayable track metadata triggers AdvanceReason::Unplayable instead of hanging!
    context_view::Entry bad;
    bad.uri = "spotify:track:unplayable";
    bad.uid = "bad";
    TEST_CHECK(atp->start(bad, StartReason::TrackAdvance, 0, false));
    seed_unplayable_track(env.tip, bad.uri);
    for (int i = 0; i < 100 && advance_unplayable_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(advance_unplayable_calls.load() >= 1);

    atp->stop(StopReason::ExplicitStop);
    std::cout << "[PASS] test_audio_player_pending_start_generation_unplayable_and_advance\n";
}

void test_context_player_async_actor_restrictions_revision_repeat_noisy_and_shutdown() {
    TestEnv env;
    auto& sc = streamerController(&env.streamer);
    auto& ec = engineController(&env.engine);
    sc.on_lookup_cached_head = [](const std::string& fid) { return "/tmp/head_" + fid + ".ogg"; };

    auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
    auto atp = std::make_shared<AudioTrackPlayer>(core, env.tip);
    auto router = std::make_shared<RoutingTrackPlayer>(
        std::vector<std::shared_ptr<TrackPlayer>>{atp},
        nullptr);

    auto cpi = std::make_unique<ContextPlayerImpl>(router, &env.tip);
    std::atomic<int> state_emits{0};
    std::atomic<int> queue_emits{0};
    cpi->set_state_changed_callback([&](const uint8_t*, size_t) { state_emits++; });
    cpi->set_queue_changed_callback([&](const uint8_t*, size_t) { queue_emits++; });

    const std::string t1 = "spotify:track:ctx1";
    const std::string t2 = "spotify:track:ctx2";
    const std::string t3 = "spotify:track:ctx3";
    seed_playable_ogg_track(env.tip, t1, std::string(40, '6'), 150000);
    seed_playable_ogg_track(env.tip, t2, std::string(40, '7'), 160000);
    seed_playable_ogg_track(env.tip, t3, std::string(40, '8'), 170000);

    // 1) Async PreparePlay returns real SessionResponse session_id!
    std::promise<EsperantoCommandResult> prep_prom;
    auto prep_fut = prep_prom.get_future();
    cpi->submit_command_async(
        "PreparePlay",
        make_prepare_play_payload("spotify:playlist:test1", {{t1, "u1"}, {t2, "u2"}, {t3, "u3"}}),
        [&](EsperantoCommandResult res) { prep_prom.set_value(std::move(res)); });
    auto prep_res = prep_fut.get();
    TEST_CHECK(prep_res.ok == true);
    TEST_CHECK(prep_res.command_accepted == true);
    const std::string sid = decode_session_response(prep_res.payload);
    TEST_CHECK(!sid.empty());

    // 2) PlayPrepared rejects wrong session_id with ResponseWithReasons FAILED!
    const auto bad_prep_bytes = make_play_prepared_payload("wrong-session-id");
    auto bad_prep = cpi->handle_command_with_result(
        "PlayPrepared",
        bad_prep_bytes.data(),
        bad_prep_bytes.size());
    TEST_CHECK(bad_prep.command_accepted == false);
    TEST_CHECK(decode_response_with_reasons(bad_prep.payload).error == 3);  // FAILED

    // 3) Valid PlayPrepared with speed 1.25 succeeds and loads track 1!
    const auto ok_prep_bytes = make_play_prepared_payload(sid, 1.25);
    auto ok_prep = cpi->handle_command_with_result(
        "PlayPrepared",
        ok_prep_bytes.data(),
        ok_prep_bytes.size());
    TEST_CHECK(ok_prep.command_accepted == true);
    TEST_CHECK(decode_response_with_reasons(ok_prep.payload).error == 0);  // OK
    for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.load_ogg_calls.load() >= 1);
    TEST_CHECK(ec.playback_speed.load() == 1.25);
    {
        AudioEngineController::LoadOggRecord rec;
        {
            std::lock_guard<std::mutex> lock(ec.mu);
            rec = ec.ogg_loads.back();
        }
        TEST_CHECK(rec.resolve_cb([]() { return false; }).ok == true);
    }

    // 4) Stale queue revision on SetQueue MUST fail with QUEUE_REVISION_MISMATCH!
    const uint64_t rev = decode_queue_revision(cpi->get_queue());
    TEST_CHECK(rev > 0);
    const auto stale_q_bytes = make_set_queue_payload(rev + 999, {{t3, "u3"}});
    auto stale_q = cpi->handle_command_with_result(
        "SetQueue",
        stale_q_bytes.data(),
        stale_q_bytes.size());
    TEST_CHECK(stale_q.command_accepted == false);
    auto stale_resp = decode_response_with_reasons(stale_q.payload);
    TEST_CHECK(stale_resp.error == 3);
    TEST_CHECK(stale_resp.reasons == "QUEUE_REVISION_MISMATCH");

    // Current revision SetQueue succeeds cleanly
    const auto valid_q_bytes = make_set_queue_payload(rev, {{t3, "u3"}});
    auto valid_q = cpi->handle_command_with_result(
        "SetQueue",
        valid_q_bytes.data(),
        valid_q_bytes.size());
    TEST_CHECK(valid_q.command_accepted == true);
    TEST_CHECK(decode_response_with_reasons(valid_q.payload).error == 0);

    // 5) notify_becoming_noisy pauses local playback cleanly when Playing
    simulateEngineState(&env.engine, EngineState::Playing);
    for (int i = 0; i < 40 && !router->isPlaying(); ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(router->isPlaying());
    cpi->notify_becoming_noisy();
    for (int i = 0; i < 40 && ec.pause_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.pause_calls.load() >= 1);

    // 6) Concurrent shutdown under queued async commands leaves zero hangs/crashes
    std::atomic<int> completed{0};
    for (int i = 0; i < 8; ++i) {
        cpi->submit_command_async("Pause", {}, [&](EsperantoCommandResult) {
            completed.fetch_add(1, std::memory_order_relaxed);
        });
    }
    cpi->shutdown();
    TEST_CHECK(completed.load() == 8);
    cpi.reset();
    std::cout << "[PASS] test_context_player_async_actor_restrictions_revision_repeat_noisy_and_shutdown\n";
}

void test_track_transition_case1_repeat_and_tsan_stress() {
    TestEnv env;
    auto& sc = streamerController(&env.streamer);
    auto& ec = engineController(&env.engine);
    sc.on_lookup_cached_head = [](const std::string& fid) { return "/tmp/head_" + fid + ".ogg"; };

    auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
    auto atp = std::make_shared<AudioTrackPlayer>(core, env.tip);
    auto router = std::make_shared<RoutingTrackPlayer>(
        std::vector<std::shared_ptr<TrackPlayer>>{atp}, nullptr);
    auto cpi = std::make_unique<ContextPlayerImpl>(router, &env.tip);
    cpi->set_state_changed_callback([](const uint8_t*, size_t) {});
    cpi->set_queue_changed_callback([](const uint8_t*, size_t) {});

    const std::string t1 = "spotify:track:s1";
    const std::string t2 = "spotify:track:s2";
    seed_playable_ogg_track(env.tip, t1, std::string(40, '9'), 120000);
    seed_playable_ogg_track(env.tip, t2, std::string(40, 'a'), 140000);

    const auto prep_bytes = make_prepare_play_payload("spotify:playlist:stress", {{t1, "u1"}, {t2, "u2"}});
    auto prep_res = cpi->handle_command_with_result("PreparePlay", prep_bytes.data(), prep_bytes.size());
    TEST_CHECK(prep_res.command_accepted);
    const std::string sid = decode_session_response(prep_res.payload);
    const auto pp_bytes = make_play_prepared_payload(sid, 1.0);
    TEST_CHECK(cpi->handle_command_with_result("PlayPrepared", pp_bytes.data(), pp_bytes.size()).command_accepted);

    for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.load_ogg_calls.load() >= 1);
    {
        AudioEngineController::LoadOggRecord rec;
        {
            std::lock_guard<std::mutex> lock(ec.mu);
            rec = ec.ogg_loads.back();
        }
        TEST_CHECK(rec.resolve_cb([]() { return false; }).ok);
    }
    simulateEngineState(&env.engine, EngineState::Playing);
    for (int i = 0; i < 100 && ec.queue_next_calls.load() == 0; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    TEST_CHECK(ec.queue_next_calls.load() >= 1);

    // Case 1 natural engine TrackTransition promotion of Slot 2
    const uint64_t next_tok = ec.prepared_next_token.load();
    TEST_CHECK(next_tok != 0);
    simulateTrackTransition(&env.engine, next_tok, 140000);

    // Concurrent commands + engine state/seek/transition callbacks to stress lock-free invariants under TSan
    std::atomic<bool> stop_stress{false};
    std::thread cb_thread([&]() {
        for (int i = 0; i < 20 && !stop_stress.load(); ++i) {
            simulateEngineState(&env.engine, (i % 2 == 0) ? EngineState::Playing : EngineState::Paused);
            simulateSeekLanded(&env.engine, 1000LL * i);
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    });
    std::thread cmd_thread([&]() {
        for (int i = 0; i < 20; ++i) {
            cpi->submit_command_async((i % 2 == 0) ? "Pause" : "Resume", {}, [](EsperantoCommandResult) {});
            cpi->notify_becoming_noisy();
        }
    });
    cmd_thread.join();
    stop_stress.store(true);
    cb_thread.join();

    cpi->shutdown();
    cpi.reset();
    std::cout << "[PASS] test_track_transition_case1_repeat_and_tsan_stress\n";
}

void test_cpp_verifier_regression_fixes() {
    // (a) CoreAudioTrackPlayer: Faulted state callback followed by ErrorIO surfaces ErrorIO (NOT Restricted)
    {
        TestEnv env;
        auto& sc = streamerController(&env.streamer);
        auto& ec = engineController(&env.engine);
        sc.on_lookup_cached_head = [](const std::string& fid) { return "/tmp/head_" + fid + ".ogg"; };

        auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
        std::mutex err_mu;
        std::vector<int32_t> error_codes;
        core->setHandlers(
            [](uint64_t) {},
            [](const TrackPlayerState&) {},
            [&](int32_t code, const std::string&, uint64_t) {
                std::lock_guard<std::mutex> lock(err_mu);
                error_codes.push_back(code);
            },
            []() { return std::optional<context_view::Entry>{}; });

        spotify::metadata::TrackInfo info;
        info.uri = "spotify:track:fault_io";
        info.duration_ms = 180000;
        info.files.push_back({std::string(40, 'c'), 2});
        info.files.push_back({std::string(40, 'd'), 1});
        TEST_CHECK(core->startRemoteTrack(info, 0, false, "u_fault"));
        for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(ec.load_ogg_calls.load() == 1);

        // StateCallback(Faulted) arrives BEFORE DetailedStreamFailureCallback(ErrorIO)
        simulateEngineState(&env.engine, EngineState::Faulted);
        simulateDetailedFailure(&env.engine, EngineStatus::ErrorIO, "io_boom");

        {
            std::lock_guard<std::mutex> lock(err_mu);
            TEST_CHECK(!error_codes.empty());
            TEST_CHECK(error_codes.back() == static_cast<int32_t>(EngineStatus::ErrorIO));
        }
        TEST_CHECK(core->getPhase() == TrackPlayerPhase::Faulted);
        core->stop();
    }

    // (b) Sequenced advance_track / on_error stale rejection + DeleteSession mismatch guard + Connect sleep_timer serialization
    {
        class SequencedSpyPlayer final : public TrackPlayer {
        public:
            void setCallbacks(TrackPlayerCallbacks cbs) override {
                std::lock_guard<std::mutex> lock(mu_);
                cbs_ = std::move(cbs);
            }
            bool start(const context_view::Entry& track, StartReason reason, int64_t pos, bool paused) override {
                std::lock_guard<std::mutex> lock(mu_);
                starts_++;
                current_ = track;
                last_reason_ = reason;
                state_.track_uri = track.uri;
                state_.track_uid = track.uid;
                state_.position_ms = pos;
                state_.duration_ms = 180000;
                state_.phase = paused ? TrackPlayerPhase::Paused : TrackPlayerPhase::Playing;
                state_.command_seq = seq_;
                return true;
            }
            bool advance(const context_view::Entry& next_track, int64_t pos) override {
                return start(next_track, StartReason::TrackAdvance, pos, false);
            }
            void stop(StopReason) override {
                std::lock_guard<std::mutex> lock(mu_);
                state_.phase = TrackPlayerPhase::Stopped;
                current_.reset();
            }
            bool pause() override { return true; }
            bool canPause() const override { return true; }
            bool resume() override { return true; }
            bool seek(int64_t pos, SeekOrigin) override {
                std::lock_guard<std::mutex> lock(mu_);
                state_.position_ms = pos;
                return true;
            }
            void setPlaybackSpeed(double) override {}
            int64_t getPosition() const override {
                std::lock_guard<std::mutex> lock(mu_);
                return state_.position_ms;
            }
            int64_t getDuration() const override { return 180000; }
            bool canPlay(const context_view::Entry&) const override { return true; }
            TrackPlayerState getState() const override {
                std::lock_guard<std::mutex> lock(mu_);
                return state_;
            }
            std::optional<context_view::Entry> getCurrentTrack() const override {
                std::lock_guard<std::mutex> lock(mu_);
                return current_;
            }
            bool isPlaying() const override {
                std::lock_guard<std::mutex> lock(mu_);
                return state_.phase == TrackPlayerPhase::Playing;
            }
            StartReason getLastStartReason() const override { return last_reason_; }
            void injectLastStartReason(StartReason r) override { last_reason_ = r; }
            void setCommandSequence(uint64_t command_seq) override {
                std::lock_guard<std::mutex> lock(mu_);
                seq_ = command_seq;
            }
            uint64_t currentSeq() const {
                std::lock_guard<std::mutex> lock(mu_);
                return seq_;
            }
            void emitAdvanceWithSeq(uint64_t seq) {
                TrackPlayerCallbacks c;
                {
                    std::lock_guard<std::mutex> lock(mu_);
                    c = cbs_;
                }
                if (c.advance_track_sequenced) c.advance_track_sequenced(AdvanceReason::EndOfTrack, seq);
            }
            void emitErrorWithSeq(int32_t code, const std::string& msg, uint64_t seq) {
                TrackPlayerCallbacks c;
                {
                    std::lock_guard<std::mutex> lock(mu_);
                    c = cbs_;
                }
                if (c.on_error_sequenced) c.on_error_sequenced(code, msg, seq);
            }
            int startsCount() const {
                std::lock_guard<std::mutex> lock(mu_);
                return starts_;
            }

        private:
            mutable std::mutex mu_;
            TrackPlayerCallbacks cbs_;
            std::optional<context_view::Entry> current_;
            TrackPlayerState state_;
            StartReason last_reason_{StartReason::PlayCommand};
            uint64_t seq_{0};
            int starts_{0};
        };

        auto spy = std::make_shared<SequencedSpyPlayer>();
        auto router = std::make_shared<RoutingTrackPlayer>(
            std::vector<std::shared_ptr<TrackPlayer>>{spy}, nullptr);
        auto cpi = std::make_unique<ContextPlayerImpl>(router, nullptr);
        std::atomic<int> error_cb_calls{0};
        cpi->set_error_callback([&](const std::string&, const std::string&) {
            error_cb_calls.fetch_add(1, std::memory_order_relaxed);
        });

        const std::string t1 = "spotify:track:seq1";
        const std::string t2 = "spotify:track:seq2";
        const std::string t3 = "spotify:track:seq3";
        const auto prep = make_prepare_play_payload("spotify:playlist:seq", {{t1, "u1"}, {t2, "u2"}, {t3, "u3"}});
        auto prep_res = cpi->handle_command_with_result("PreparePlay", prep.data(), prep.size());
        TEST_CHECK(prep_res.command_accepted);
        const std::string sid = decode_session_response(prep_res.payload);
        const auto pp = make_play_prepared_payload(sid);
        TEST_CHECK(cpi->handle_command_with_result("PlayPrepared", pp.data(), pp.size()).command_accepted);

        const uint64_t seq_t1 = spy->currentSeq();
        TEST_CHECK(seq_t1 > 0);
        TEST_CHECK(spy->getCurrentTrack()->uri == t1);

        // User skips to t2; command_seq advances!
        TEST_CHECK(cpi->handle_command_with_result("SkipNext", nullptr, 0).command_accepted);
        TEST_CHECK(spy->getCurrentTrack()->uri == t2);
        const uint64_t seq_t2 = spy->currentSeq();
        TEST_CHECK(seq_t2 > seq_t1);
        const int starts_after_skip = spy->startsCount();

        // Stale EOS & stale Error from t1 (seq_t1 < seq_t2) must BOTH be ignored!
        spy->emitAdvanceWithSeq(seq_t1);
        spy->emitErrorWithSeq(-4, "stale_io", seq_t1);
        TEST_CHECK(cpi->handle_command_with_result("Resume", nullptr, 0).command_accepted);
        TEST_CHECK(spy->getCurrentTrack()->uri == t2);
        TEST_CHECK(spy->startsCount() == starts_after_skip);
        TEST_CHECK(error_cb_calls.load() == 0);

        // Connect set_sleep_timer & relative seek_to serialize cleanly via actor alongside Pause/Resume
        std::thread connect_thread([&]() {
            TEST_CHECK(cpi->apply_connect_remote_command("set_sleep_timer", "{\"duration_seconds\":120}", "dev-a", 1, 0));
            TEST_CHECK(cpi->apply_connect_remote_command("seek_to", "{\"value\":5000,\"relative\":\"current\"}", "dev-a", 2, 0));
        });
        std::thread actor_thread([&]() {
            cpi->submit_command_async("Pause", {}, [](EsperantoCommandResult) {});
            cpi->submit_command_async("Resume", {}, [](EsperantoCommandResult) {});
        });
        connect_thread.join();
        actor_thread.join();
        TEST_CHECK(cpi->sleep_timer_state().mode == ContextPlayerImpl::SleepTimerMode::kDuration);

        // DeleteSession(stale_sid) preserves active session
        std::vector<uint8_t> stale_del;
        write_str(stale_del, 1, "old-session-id-999");
        TEST_CHECK(cpi->handle_command_with_result("DeleteSession", stale_del.data(), stale_del.size()).command_accepted);
        TEST_CHECK(cpi->snapshot_for_connect().session_id == sid);
        TEST_CHECK(cpi->snapshot_for_connect().has_player_state == true);

        // DeleteSession(active_sid) tears down cleanly
        std::vector<uint8_t> real_del;
        write_str(real_del, 1, sid);
        TEST_CHECK(cpi->handle_command_with_result("DeleteSession", real_del.data(), real_del.size()).command_accepted);
        TEST_CHECK(cpi->snapshot_for_connect().session_id.empty());

        cpi->shutdown();
        cpi.reset();
    }

    // (c) Real CoreAudioTrackPlayer: setCommandSequence(2) BEFORE stop/startLocalFile must NOT clobber seq==1 EOS or ErrorIO
    {
        TestEnv env;
        auto& ec = engineController(&env.engine);
        auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
        std::mutex cb_mu;
        std::vector<uint64_t> eos_seqs;
        std::vector<std::pair<int32_t, uint64_t>> err_events;
        core->setHandlers(
            [&](uint64_t seq) {
                std::lock_guard<std::mutex> lock(cb_mu);
                eos_seqs.push_back(seq);
            },
            [](const TrackPlayerState&) {},
            [&](int32_t code, const std::string&, uint64_t seq) {
                std::lock_guard<std::mutex> lock(cb_mu);
                err_events.emplace_back(code, seq);
            },
            []() { return std::optional<context_view::Entry>{}; });

        // First track session with seq==1: overwrite pending_command_seq_=2 BEFORE startLocalFile/stop -> EOS emits 1
        core->setCommandSequence(1);
        TEST_CHECK(core->startLocalFile("/tmp/seq1_a.mp3", 120000, 0, false, "spotify:local:a", "ua"));
        for (int i = 0; i < 100 && ec.load_local_calls.load() < 1; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(ec.load_local_calls.load() == 1);
        simulateEngineState(&env.engine, EngineState::Playing);
        core->setCommandSequence(2);
        TEST_CHECK(core->getStateSnapshot().command_seq == 1);
        simulateEos(&env.engine);
        {
            std::lock_guard<std::mutex> lock(cb_mu);
            TEST_CHECK(eos_seqs.size() == 1);
            TEST_CHECK(eos_seqs.back() == 1);
        }

        // Second track session with seq==1: overwrite pending_command_seq_=2 -> DetailedFailure(ErrorIO) emits seq==1
        core->setCommandSequence(1);
        TEST_CHECK(core->startLocalFile("/tmp/seq1_b.mp3", 120000, 0, false, "spotify:local:b", "ub"));
        for (int i = 0; i < 100 && ec.load_local_calls.load() < 2; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(ec.load_local_calls.load() == 2);
        simulateEngineState(&env.engine, EngineState::Playing);
        core->setCommandSequence(2);
        simulateDetailedFailure(&env.engine, EngineStatus::ErrorIO, "io_before_swap");
        {
            std::lock_guard<std::mutex> lock(cb_mu);
            TEST_CHECK(err_events.size() == 1);
            TEST_CHECK(err_events.back().first == static_cast<int32_t>(EngineStatus::ErrorIO));
            TEST_CHECK(err_events.back().second == 1);
        }

        // Now startLocalFile swaps/arms seq==2 -> EOS emits seq==2
        TEST_CHECK(core->startLocalFile("/tmp/seq2_c.mp3", 120000, 0, false, "spotify:local:c", "uc"));
        for (int i = 0; i < 100 && ec.load_local_calls.load() < 3; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(ec.load_local_calls.load() == 3);
        TEST_CHECK(core->getStateSnapshot().command_seq == 2);
        simulateEngineState(&env.engine, EngineState::Playing);
        simulateEos(&env.engine);
        {
            std::lock_guard<std::mutex> lock(cb_mu);
            TEST_CHECK(eos_seqs.size() == 2);
            TEST_CHECK(eos_seqs.back() == 2);
        }
        core->stop();
    }

    // (d) Real RoutingTrackPlayer: unsequenced Child A emitting advance/error after setCommandSequence(2)
    // before Child B start() MUST emit seq==1; Child B emits seq==2 after start() and seq==3 after pause()
    {
        class UnsequencedChildPlayer final : public TrackPlayer {
        public:
            explicit UnsequencedChildPlayer(std::string prefix) : prefix_(std::move(prefix)) {}
            void setCallbacks(TrackPlayerCallbacks cbs) override {
                std::lock_guard<std::mutex> lock(mu_);
                cbs_ = std::move(cbs);
            }
            bool start(const context_view::Entry& track, StartReason r, int64_t pos, bool p) override {
                std::lock_guard<std::mutex> lock(mu_);
                current_ = track;
                last_reason_ = r;
                state_.track_uri = track.uri;
                state_.position_ms = pos;
                state_.phase = p ? TrackPlayerPhase::Paused : TrackPlayerPhase::Playing;
                return true;
            }
            bool advance(const context_view::Entry& next, int64_t pos) override {
                return start(next, StartReason::TrackAdvance, pos, false);
            }
            void stop(StopReason) override {
                std::lock_guard<std::mutex> lock(mu_);
                stopped_count_++;
                state_.phase = TrackPlayerPhase::Stopped;
                current_.reset();
            }
            bool pause() override { return true; }
            bool canPause() const override { return true; }
            bool resume() override { return true; }
            bool seek(int64_t, SeekOrigin) override { return true; }
            void setPlaybackSpeed(double) override {}
            int64_t getPosition() const override { return 0; }
            int64_t getDuration() const override { return 180000; }
            bool canPlay(const context_view::Entry& track) const override {
                return track.uri.rfind(prefix_, 0) == 0;
            }
            TrackPlayerState getState() const override {
                std::lock_guard<std::mutex> lock(mu_);
                return state_;
            }
            std::optional<context_view::Entry> getCurrentTrack() const override {
                std::lock_guard<std::mutex> lock(mu_);
                return current_;
            }
            bool isPlaying() const override { return true; }
            StartReason getLastStartReason() const override { return last_reason_; }
            void injectLastStartReason(StartReason r) override { last_reason_ = r; }

            void emitUnsequencedAdvance() {
                std::function<void(AdvanceReason)> fn;
                {
                    std::lock_guard<std::mutex> lock(mu_);
                    fn = cbs_.advance_track;
                }
                if (fn) fn(AdvanceReason::EndOfTrack);
            }
            void emitUnsequencedError(int32_t code, const std::string& msg) {
                std::function<void(int32_t, const std::string&)> fn;
                {
                    std::lock_guard<std::mutex> lock(mu_);
                    fn = cbs_.on_error;
                }
                if (fn) fn(code, msg);
            }
            int stoppedCount() const {
                std::lock_guard<std::mutex> lock(mu_);
                return stopped_count_;
            }

        private:
            std::string prefix_;
            mutable std::mutex mu_;
            TrackPlayerCallbacks cbs_;
            std::optional<context_view::Entry> current_;
            TrackPlayerState state_;
            StartReason last_reason_{StartReason::PlayCommand};
            int stopped_count_{0};
        };

        auto child_a = std::make_shared<UnsequencedChildPlayer>("spotify:track:a");
        auto child_b = std::make_shared<UnsequencedChildPlayer>("spotify:track:b");
        RoutingTrackPlayer router({child_a, child_b}, nullptr);

        std::mutex mu;
        std::vector<uint64_t> adv_seqs;
        std::vector<uint64_t> err_seqs;
        TrackPlayerCallbacks rcbs;
        rcbs.advance_track_sequenced = [&](AdvanceReason, uint64_t seq) {
            std::lock_guard<std::mutex> lock(mu);
            adv_seqs.push_back(seq);
        };
        rcbs.on_error_sequenced = [&](int32_t, const std::string&, uint64_t seq) {
            std::lock_guard<std::mutex> lock(mu);
            err_seqs.push_back(seq);
        };
        router.setCallbacks(std::move(rcbs));

        context_view::Entry track_a;
        track_a.uri = "spotify:track:a1";
        track_a.uid = "ua1";
        context_view::Entry track_b;
        track_b.uri = "spotify:track:b1";
        track_b.uid = "ub1";

        router.setCommandSequence(1);
        TEST_CHECK(router.start(track_a, StartReason::PlayCommand, 0, false));
        router.setCommandSequence(2);

        // Child A emits unsequenced advance/error AFTER setCommandSequence(2) BEFORE start(track_b) -> seq==1
        child_a->emitUnsequencedAdvance();
        child_a->emitUnsequencedError(-4, "a_io");
        {
            std::lock_guard<std::mutex> lock(mu);
            TEST_CHECK(adv_seqs.size() == 1 && adv_seqs.back() == 1);
            TEST_CHECK(err_seqs.size() == 1 && err_seqs.back() == 1);
        }

        // Now start Child B: Child A stopped/gated, Child B unsequenced emit carries seq==2
        TEST_CHECK(router.start(track_b, StartReason::SkipNext, 0, false));
        TEST_CHECK(child_a->stoppedCount() == 1);
        child_a->emitUnsequencedAdvance();
        child_a->emitUnsequencedError(-4, "stale_a_after_b");
        child_b->emitUnsequencedAdvance();
        {
            std::lock_guard<std::mutex> lock(mu);
            TEST_CHECK(adv_seqs.size() == 2 && adv_seqs.back() == 2);
            TEST_CHECK(err_seqs.size() == 1);
        }

        // pause() commits seq==3 on active child
        router.setCommandSequence(3);
        TEST_CHECK(router.pause());
        child_b->emitUnsequencedError(-2, "paused_b_err");
        {
            std::lock_guard<std::mutex> lock(mu);
            TEST_CHECK(err_seqs.size() == 2 && err_seqs.back() == 3);
        }
    }
    std::cout << "[PASS] test_cpp_verifier_regression_fixes\n";
}

void test_audio_quality_policy_and_offline_track_info_persistence() {
    using namespace spotify::streamer;
    using namespace spotify::metadata;

    // 1. UserAudioQualityPolicy entitlement + Wi-Fi / Cellular split
    UserAudioQualityPolicy policy(AudioQualitySettings{
        StreamQualityTier::VeryHigh,
        StreamQualityTier::Normal,
        /*allow_auto_adjust=*/true,
        /*background_complete_active_track=*/true,
    });

    std::vector<AudioFileDescriptor> files{
        {std::string(40, '9'), kOggVorbis96},
        {std::string(40, '6'), kOggVorbis160},
        {std::string(40, '3'), kOggVorbis320},
    };

    // Free user on Wi-Fi requesting VeryHigh: 320 kbps excluded, 160 kbps prioritized, target_available == false.
    QualityPolicyContext free_wifi;
    free_wifi.catalogue = "free";
    free_wifi.transport = NetworkTransportKind::Wifi;
    const auto free_plan = policy.selectCandidates(files, free_wifi);
    TEST_CHECK(!free_plan.target_available);
    TEST_CHECK(free_plan.ordered_candidates.size() == 2);
    TEST_CHECK(free_plan.ordered_candidates[0].format == kOggVorbis160);
    TEST_CHECK(free_plan.ordered_candidates[1].format == kOggVorbis96);

    // Premium user on Wi-Fi requesting VeryHigh: 320 kbps first, target_available == true.
    QualityPolicyContext prem_wifi;
    prem_wifi.catalogue = "premium";
    prem_wifi.transport = NetworkTransportKind::Wifi;
    const auto prem_wifi_plan = policy.selectCandidates(files, prem_wifi);
    TEST_CHECK(prem_wifi_plan.target_available);
    TEST_CHECK(prem_wifi_plan.ordered_candidates.size() == 3);
    TEST_CHECK(prem_wifi_plan.ordered_candidates[0].format == kOggVorbis320);

    // Premium user on Cellular configured Normal: 96 kbps first.
    QualityPolicyContext prem_cell;
    prem_cell.catalogue = "premium";
    prem_cell.transport = NetworkTransportKind::Cellular;
    const auto prem_cell_plan = policy.selectCandidates(files, prem_cell);
    TEST_CHECK(prem_cell_plan.target_available);
    TEST_CHECK(prem_cell_plan.ordered_candidates[0].format == kOggVorbis96);

    // 2. TrackInfoProvider durable DiskCache persistence across cold restarts
    TestEnv env;
    const std::string uri = "spotify:track:offlinepersisted";
    {
        TrackInfoProvider writer(
            env.auth_store,
            [](const std::string&,
               const std::vector<uint8_t>&,
               const std::string&,
               const std::vector<std::pair<std::string, std::string>>&) {
                return spotify::network::HttpResponse{};
            },
            &env.disk_cache);
        seed_playable_ogg_track(writer, uri, std::string(40, 'e'), 195000);
    }
    {
        TrackInfoProvider reader(
            env.auth_store,
            [](const std::string&,
               const std::vector<uint8_t>&,
               const std::string&,
               const std::vector<std::pair<std::string, std::string>>&) {
                return spotify::network::HttpResponse{};
            },
            &env.disk_cache);
        const auto restored = reader.getCached(uri);
        TEST_CHECK(restored.has_value());
        TEST_CHECK(restored->hasPlayableSource());
        TEST_CHECK(restored->files.size() == 1);
        TEST_CHECK(restored->files[0].file_id_hex == std::string(40, 'e'));
        TEST_CHECK(restored->duration_ms == 195000);
    }

    // 3. ContextPlayerImpl stamps PlaybackQualityData field 9 into emitted state and Connect snapshot
    {
        auto pq_spy = std::make_shared<MockChildPlayer>("pq:");
        auto pq_router = std::make_shared<RoutingTrackPlayer>(
            std::vector<std::shared_ptr<TrackPlayer>>{pq_spy}, nullptr);
        ContextPlayerImpl cpi(pq_router, nullptr);
        cpi.set_playback_quality_provider([]() {
            PlaybackQualityData pq;
            pq.bitrate_level = 3;  // HIGH
            pq.strategy = 1;       // BEST_MATCHING
            pq.target_bitrate_level = 3;
            pq.target_bitrate_available = true;
            pq.highest_available_quality = 4;
            pq.file_origin = 1;
            pq.present = true;
            return pq;
        });
        const auto prep = make_prepare_play_payload(
            "spotify:playlist:pq_test", {{"spotify:track:pq_t1", "pq_u1"}});
        const auto prep_res =
            cpi.handle_command_with_result("PreparePlay", prep.data(), prep.size());
        TEST_CHECK(prep_res.command_accepted);
        const std::string sid = decode_session_response(prep_res.payload);
        const auto pp = make_play_prepared_payload(sid);
        TEST_CHECK(cpi.handle_command_with_result("PlayPrepared", pp.data(), pp.size())
                       .command_accepted);

        const auto state_bytes = cpi.get_state();
        TEST_CHECK(!state_bytes.empty());

        auto has_top_level_field = [](const std::vector<uint8_t>& buf, uint32_t target_field) {
            const uint8_t* ptr = buf.data();
            const uint8_t* end = buf.data() + buf.size();
            while (ptr < end) {
                uint64_t tag = 0;
                if (!decode_varint(ptr, end, tag)) break;
                const uint32_t f = static_cast<uint32_t>(tag >> 3);
                const uint32_t w = static_cast<uint32_t>(tag & 0x07);
                if (f == target_field) return true;
                if (w == 0) {
                    uint64_t v = 0;
                    if (!decode_varint(ptr, end, v)) break;
                } else if (w == 1) {
                    if (!has_bytes(ptr, end, 8)) break;
                    ptr += 8;
                } else if (w == 2) {
                    uint64_t len = 0;
                    if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
                    ptr += static_cast<size_t>(len);
                } else if (w == 5) {
                    if (!has_bytes(ptr, end, 4)) break;
                    ptr += 4;
                } else {
                    break;
                }
            }
            return false;
        };
        TEST_CHECK(has_top_level_field(state_bytes, 9));

        const auto connect_snap = cpi.snapshot_for_connect();
        TEST_CHECK(connect_snap.playback_quality.present);
        TEST_CHECK(connect_snap.playback_quality.bitrate_level == 3);
        TEST_CHECK(connect_snap.playback_quality.highest_available_quality == 4);
        cpi.shutdown();
    }

    // 4. AudioTrackPlayer metadata resolution failure clears PendingStart cleanly out of Buffering
    {
        auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
        auto atp = std::make_shared<AudioTrackPlayer>(core, env.tip);
        TrackPlayerCallbacks err_cbs;
        std::atomic<int> err_count{0};
        err_cbs.on_error = [&](int32_t, const std::string&) { err_count.fetch_add(1); };
        atp->setCallbacks(err_cbs);
        context_view::Entry missing_entry;
        missing_entry.uri = "spotify:track:missing_offline";
        missing_entry.uid = "m1";
        TEST_CHECK(atp->start(missing_entry, StartReason::PlayCommand, 0, false));
        TEST_CHECK(atp->getState().phase == TrackPlayerPhase::Buffering);
        // Wait up to 800ms for workerLoop bounded 2-attempt failure -> clears PendingStart cleanly.
        for (int i = 0; i < 80 && err_count.load() == 0; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        TEST_CHECK(err_count.load() >= 1);
        TEST_CHECK(atp->getState().phase != TrackPlayerPhase::Buffering);
        atp->stop(StopReason::ExplicitStop);
    }
    std::cout << "[PASS] test_audio_quality_policy_and_offline_track_info_persistence\n";
}

void test_offline_reconnect_and_resume_regressions() {
    // 1. Complete cached offline playback starts cleanly with zero network wait or fault
    {
        TestEnv env;
        const std::string uri = "spotify:track:offlinecached1";
        const std::string fid(40, 'f');
        {
            spotify::metadata::TrackInfoProvider writer(
                env.auth_store,
                [](const std::string&,
                   const std::vector<uint8_t>&,
                   const std::string&,
                   const std::vector<std::pair<std::string, std::string>>&) {
                    return spotify::network::HttpResponse{};
                },
                &env.disk_cache);
            seed_playable_ogg_track(writer, uri, fid, 200000);
        }

        auto& sc = streamerController(&env.streamer);
        sc.is_online.store(false);
        sc.on_lookup_cached_head = [](const std::string& f) {
            return "/tmp/cached_head_" + f + ".ogg";
        };
        sc.on_resolve_ogg = [&](int32_t fmt,
                                const std::string& f,
                                const spotify::network::CancelPredicate&,
                                spotify::network::AcquisitionIntent) {
            spotify::streamer::ResolvedFullStream r;
            r.status = spotify::streamer::StreamResolutionStatus::Ok;
            r.encryption_scheme = spotify::streamer::StreamEncryptionScheme::PlayPlayAesCtr;
            r.format_code = fmt;
            r.file_id_hex = f;
            r.is_complete_offline = true;
            r.cdn_urls = {
                "https://offline-cache.spotify.local/audio/" + f,
            };
            r.cdn_url = r.cdn_urls.front();
            return r;
        };

        spotify::metadata::TrackInfoProvider offline_tip(
            env.auth_store,
            [](const std::string&,
               const std::vector<uint8_t>&,
               const std::string&,
               const std::vector<std::pair<std::string, std::string>>&) {
                return spotify::network::HttpResponse{};
            },
            &env.disk_cache);

        auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, offline_tip);
        auto atp = std::make_shared<AudioTrackPlayer>(core, offline_tip);
        TrackPlayerCallbacks cbs;
        std::atomic<int> errs{0};
        cbs.on_error = [&](int32_t, const std::string&) { errs.fetch_add(1); };
        atp->setCallbacks(cbs);

        context_view::Entry e;
        e.uri = uri;
        e.uid = "u_cached_off";
        TEST_CHECK(atp->start(e, StartReason::PlayCommand, 0, false));

        auto& ec = engineController(&env.engine);
        for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(ec.load_ogg_calls.load() >= 1);
        TEST_CHECK(sc.acquire_head_calls.load() == 0);
        AudioEngineController::LoadOggRecord rec;
        {
            std::lock_guard<std::mutex> lock(ec.mu);
            rec = ec.ogg_loads.back();
        }
        const auto body = rec.resolve_cb([]() { return false; });
        TEST_CHECK(body.ok);
        TEST_CHECK(body.from_disk_cache);
        TEST_CHECK(errs.load() == 0);
        atp->stop(StopReason::ExplicitStop);
    }

    // 2. Uncached interactive playback holds cleanly in Buffering while offline and auto-resumes when Online
    {
        TestEnv env;
        const std::string uri = "spotify:track:waitonline1";
        const std::string fid(40, 'd');
        seed_playable_ogg_track(env.tip, uri, fid, 180000);

        auto& sc = streamerController(&env.streamer);
        sc.is_online.store(false);
        sc.on_acquire_head = [](const std::string& f, const spotify::network::CancelPredicate&) {
            return "/tmp/acquired_head_" + f + ".ogg";
        };
        std::mutex net_mu;
        std::condition_variable net_cv;
        std::atomic<bool> route_online{false};
        sc.on_lookup_cached_head = [](const std::string&) { return std::string{}; };
        sc.on_resolve_ogg = [&](int32_t fmt,
                                const std::string& f,
                                const spotify::network::CancelPredicate& cancel_pred,
                                spotify::network::AcquisitionIntent) {
            std::unique_lock<std::mutex> lock(net_mu);
            net_cv.wait(lock, [&]() {
                return route_online.load(std::memory_order_acquire) ||
                       (cancel_pred && cancel_pred());
            });
            spotify::streamer::ResolvedFullStream r;
            if (!route_online.load(std::memory_order_acquire)) {
                r.status = spotify::streamer::StreamResolutionStatus::Canceled;
                return r;
            }
            r.status = spotify::streamer::StreamResolutionStatus::Ok;
            r.encryption_scheme = spotify::streamer::StreamEncryptionScheme::PlayPlayAesCtr;
            r.format_code = fmt;
            r.file_id_hex = f;
            r.cdn_urls = {"https://cdn.example/restored/" + f};
            r.cdn_url = r.cdn_urls.front();
            return r;
        };

        auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
        auto atp = std::make_shared<AudioTrackPlayer>(core, env.tip);
        TrackPlayerCallbacks cbs;
        std::atomic<int> errs{0};
        cbs.on_error = [&](int32_t, const std::string&) { errs.fetch_add(1); };
        atp->setCallbacks(cbs);

        context_view::Entry e;
        e.uri = uri;
        e.uid = "u_wait_online";
        TEST_CHECK(atp->start(e, StartReason::PlayCommand, 0, false));
        auto& ec = engineController(&env.engine);
        for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(ec.load_ogg_calls.load() == 1);
        TEST_CHECK(atp->getState().phase == TrackPlayerPhase::Buffering);

        AudioEngineController::LoadOggRecord rec;
        {
            std::lock_guard<std::mutex> lock(ec.mu);
            rec = ec.ogg_loads.back();
        }

        // Run resolve_cb on a background reader thread just as AudioEngine does while parked offline
        OggPlayPlayBodyResult async_body;
        std::atomic<bool> resolved_done{false};
        std::thread body_thread([&]() {
            async_body = rec.resolve_cb([]() { return false; });
            resolved_done.store(true, std::memory_order_release);
        });
        std::this_thread::sleep_for(std::chrono::milliseconds(40));
        TEST_CHECK(!resolved_done.load(std::memory_order_acquire));
        TEST_CHECK(atp->getState().phase == TrackPlayerPhase::Buffering);
        TEST_CHECK(errs.load() == 0);

        // Route transitions Online -> auto-resumes without manual retry or Faulted state
        sc.is_online.store(true);
        route_online.store(true, std::memory_order_release);
        net_cv.notify_all();
        body_thread.join();
        TEST_CHECK(resolved_done.load());
        TEST_CHECK(async_body.ok);
        TEST_CHECK(errs.load() == 0);
        simulateEngineState(&env.engine, EngineState::Playing);
        TEST_CHECK(atp->getState().phase == TrackPlayerPhase::Playing);
        atp->stop(StopReason::ExplicitStop);
    }

    // 3. CoreAudioTrackPlayer & AudioTrackPlayer & ContextPlayerImpl resume() from Idle / Faulted
    {
        TestEnv env;
        auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
        // 3a. Idle with no active track must NOT emit Buffering and must return false
        {
            std::vector<TrackPlayerPhase> phases;
            std::mutex p_mu;
            core->setHandlers(
                [](uint64_t) {},
                [&](const TrackPlayerState& st) {
                    std::lock_guard<std::mutex> lock(p_mu);
                    phases.push_back(st.phase);
                },
                [](int32_t, const std::string&, uint64_t) {},
                []() -> std::optional<context_view::Entry> { return std::nullopt; });
            TEST_CHECK(!core->resume());
            TEST_CHECK(core->getPhase() == TrackPlayerPhase::Idle);
            std::lock_guard<std::mutex> lock(p_mu);
            TEST_CHECK(phases.empty());
        }

        // 3b. Faulted remote track recovers cleanly on resume()
        auto& sc = streamerController(&env.streamer);
        sc.on_lookup_cached_head = [](const std::string& f) {
            return "/tmp/cached_head_" + f + ".ogg";
        };
        std::atomic<bool> fail_resolve{true};
        sc.on_resolve_ogg = [&](int32_t fmt,
                                const std::string& f,
                                const spotify::network::CancelPredicate&,
                                spotify::network::AcquisitionIntent) {
            spotify::streamer::ResolvedFullStream r;
            r.format_code = fmt;
            r.file_id_hex = f;
            if (fail_resolve.load(std::memory_order_acquire)) {
                r.status = spotify::streamer::StreamResolutionStatus::NetworkError;
                r.error_message = "Simulated error";
                return r;
            }
            r.status = spotify::streamer::StreamResolutionStatus::Ok;
            r.encryption_scheme = spotify::streamer::StreamEncryptionScheme::PlayPlayAesCtr;
            r.cdn_urls = {"https://cdn.example/recovered/" + f};
            r.cdn_url = r.cdn_urls.front();
            return r;
        };

        auto atp = std::make_shared<AudioTrackPlayer>(core, env.tip);
        auto router = std::make_shared<RoutingTrackPlayer>(
            std::vector<std::shared_ptr<TrackPlayer>>{atp}, nullptr);
        ContextPlayerImpl cpi(router, nullptr);

        const std::string uri = "spotify:track:resumerecovery";
        seed_playable_ogg_track(env.tip, uri, std::string(40, 'c'), 175000);
        const auto prep = make_prepare_play_payload(
            "spotify:playlist:res_rec", {{uri, "u_rec"}});
        const auto prep_res =
            cpi.handle_command_with_result("PreparePlay", prep.data(), prep.size());
        TEST_CHECK(prep_res.command_accepted);
        const std::string sid = decode_session_response(prep_res.payload);
        const auto pp = make_play_prepared_payload(sid);
        TEST_CHECK(cpi.handle_command_with_result("PlayPrepared", pp.data(), pp.size())
                       .command_accepted);

        auto& ec = engineController(&env.engine);
        for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(ec.load_ogg_calls.load() == 1);
        {
            AudioEngineController::LoadOggRecord rec;
            {
                std::lock_guard<std::mutex> lock(ec.mu);
                rec = ec.ogg_loads.back();
            }
            const auto failed = rec.resolve_cb([]() { return false; });
            TEST_CHECK(!failed.ok);
            simulateEngineState(&env.engine, EngineState::Faulted);
        }
        for (int i = 0; i < 100 && core->getPhase() != TrackPlayerPhase::Faulted; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(core->getPhase() == TrackPlayerPhase::Faulted);
        TEST_CHECK(static_cast<EngineState>(env.engine.getState()) == EngineState::Faulted);

        // Now resolve works and ContextPlayerImpl::resume() restarts cleanly instead of hanging
        fail_resolve.store(false, std::memory_order_release);
        TEST_CHECK(cpi.resume());
        for (int i = 0; i < 100 && ec.load_ogg_calls.load() < 2; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(ec.load_ogg_calls.load() == 2);
        {
            AudioEngineController::LoadOggRecord rec2;
            {
                std::lock_guard<std::mutex> lock(ec.mu);
                rec2 = ec.ogg_loads.back();
            }
            const auto ok_body = rec2.resolve_cb([]() { return false; });
            TEST_CHECK(ok_body.ok);
        }
        simulateEngineState(&env.engine, EngineState::Playing);
        TEST_CHECK(atp->getState().phase == TrackPlayerPhase::Playing);
        cpi.shutdown();
    }

    // 4. AudioTrackPlayer::resume() after onMetadataResolutionFailed (core Idle, current_track_ set)
    {
        TestEnv env;
        auto& sc = streamerController(&env.streamer);
        sc.on_lookup_cached_head = [](const std::string& f) {
            return "/tmp/cached_head_" + f + ".ogg";
        };
        auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
        auto atp = std::make_shared<AudioTrackPlayer>(core, env.tip);
        TEST_CHECK(!atp->resume());

        context_view::Entry entry;
        entry.uri = "spotify:track:meta_retry_resume";
        entry.uid = "u_meta_retry";
        TEST_CHECK(atp->start(entry, StartReason::PlayCommand, 0, false));
        TEST_CHECK(atp->getState().phase == TrackPlayerPhase::Buffering);

        // Wait for workerLoop failure to clear pending_start_ and leave core Idle
        for (int i = 0; i < 80 && atp->getState().phase == TrackPlayerPhase::Buffering; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        TEST_CHECK(core->getPhase() == TrackPlayerPhase::Idle);

        // Seed metadata now and call atp->resume() -> must restart playback instead of stuck Buffering
        seed_playable_ogg_track(env.tip, entry.uri, std::string(40, '1'), 160000);
        TEST_CHECK(atp->resume());
        auto& ec = engineController(&env.engine);
        for (int i = 0; i < 100 && ec.load_ogg_calls.load() == 0; ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        TEST_CHECK(ec.load_ogg_calls.load() >= 1);
        atp->stop(StopReason::ExplicitStop);
    }

    std::cout << "[PASS] test_offline_reconnect_and_resume_regressions\n";
}

void test_context_player_mirrored_state_async_clear_and_stop_ordering() {
    TestEnv env;
    auto core = std::make_shared<CoreAudioTrackPlayer>(&env.engine, env.streamer, env.tip);
    auto atp = std::make_shared<AudioTrackPlayer>(core, env.tip);
    auto router = std::make_shared<RoutingTrackPlayer>(
        std::vector<std::shared_ptr<TrackPlayer>>{atp},
        nullptr);

    auto cpi = std::make_unique<ContextPlayerImpl>(router, &env.tip);
    std::atomic<int> state_emits{0};
    cpi->set_state_changed_callback([&](const uint8_t*, size_t) { state_emits++; });

    MirroredRemotePlaybackState remote;
    remote.active_device_id = "remote_speaker_1";
    remote.context_uri = "spotify:playlist:remote1";
    remote.playback_id = "pb_remote_1";
    remote.is_playing = true;
    remote.is_paused = false;
    cpi->apply_remote_mirrored_state(remote);
    TEST_CHECK(cpi->playback_origin() == PlaybackOrigin::kRemoteMirrored);

    const int before_clear = state_emits.load();
    cpi->clear_remote_mirrored_state_async();
    // Queueing stop() on the FIFO actor right after clear_remote_mirrored_state_async()
    // must transition back to kLocal and complete cleanly without blocking.
    TEST_CHECK(cpi->stop() == true);
    TEST_CHECK(cpi->playback_origin() == PlaybackOrigin::kLocal);
    TEST_CHECK(state_emits.load() > before_clear);

    cpi.reset();
    std::cout << "[PASS] test_context_player_mirrored_state_async_clear_and_stop_ordering\n";
}

}  // namespace

int main() {
    test_routing_player_callback_gating_and_teardown();
    test_core_player_auth_gated_chunk0_pause_and_403_fallback();
    test_core_player_2slot_precue_advance_speed_and_seek_landed();
    test_audio_player_pending_start_generation_unplayable_and_advance();
    test_context_player_async_actor_restrictions_revision_repeat_noisy_and_shutdown();
    test_track_transition_case1_repeat_and_tsan_stress();
    test_cpp_verifier_regression_fixes();
    test_audio_quality_policy_and_offline_track_info_persistence();
    test_offline_reconnect_and_resume_regressions();
    test_context_player_mirrored_state_async_clear_and_stop_ordering();
    std::cout << "[ALL_HOST_TESTS_PASSED]\n";
    return 0;
}

#else  // MUSIFY_OFFLINE_ENGINE_HOST_TEST

struct TempDirGuard {
    std::string path;
    explicit TempDirGuard(const char* prefix) {
        std::string tmpl = std::string("/tmp/") + prefix + ".XXXXXX";
        std::vector<char> buf(tmpl.begin(), tmpl.end());
        buf.push_back('\0');
        char* created = ::mkdtemp(buf.data());
        TEST_CHECK(created != nullptr);
        path = created;
    }
    ~TempDirGuard() {
        removeRecursive(path);
    }
    static void removeRecursive(const std::string& p) {
        DIR* dir = ::opendir(p.c_str());
        if (!dir) {
            ::unlink(p.c_str());
            return;
        }
        struct dirent* ent = nullptr;
        while ((ent = ::readdir(dir)) != nullptr) {
            if (std::strcmp(ent->d_name, ".") == 0 ||
                std::strcmp(ent->d_name, "..") == 0) {
                continue;
            }
            const std::string child = p + "/" + ent->d_name;
            struct stat st{};
            if (::lstat(child.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
                removeRecursive(child);
            } else {
                ::unlink(child.c_str());
            }
        }
        ::closedir(dir);
        ::rmdir(p.c_str());
    }
};

void off_write_varint(std::vector<uint8_t>& out, uint64_t val) {
    while (val >= 0x80) {
        out.push_back(static_cast<uint8_t>((val & 0x7FU) | 0x80U));
        val >>= 7U;
    }
    out.push_back(static_cast<uint8_t>(val));
}

void off_write_len(std::vector<uint8_t>& out,
                   uint32_t field,
                   const std::vector<uint8_t>& sub) {
    off_write_varint(out, (static_cast<uint64_t>(field) << 3U) | 2U);
    off_write_varint(out, sub.size());
    out.insert(out.end(), sub.begin(), sub.end());
}

void off_write_str(std::vector<uint8_t>& out,
                   uint32_t field,
                   const std::string& s) {
    off_write_varint(out, (static_cast<uint64_t>(field) << 3U) | 2U);
    off_write_varint(out, s.size());
    out.insert(out.end(), s.begin(), s.end());
}

void off_write_varint_field(std::vector<uint8_t>& out,
                            uint32_t field,
                            uint64_t v) {
    off_write_varint(out, (static_cast<uint64_t>(field) << 3U) | 0U);
    off_write_varint(out, v);
}

std::vector<uint8_t> hex_to_bytes_20(const std::string& hex40) {
    std::vector<uint8_t> out;
    for (size_t i = 0; i + 1 < hex40.size(); i += 2) {
        auto nibble = [](char ch) -> uint8_t {
            if (ch >= '0' && ch <= '9') return static_cast<uint8_t>(ch - '0');
            if (ch >= 'a' && ch <= 'f') return static_cast<uint8_t>(ch - 'a' + 10);
            return static_cast<uint8_t>(ch - 'A' + 10);
        };
        out.push_back(static_cast<uint8_t>((nibble(hex40[i]) << 4) |
                                           nibble(hex40[i + 1])));
    }
    return out;
}

void seed_multi_ogg_track(
    spotify::metadata::TrackInfoProvider& tip,
    const std::string& uri,
    const std::vector<std::pair<int32_t, std::string>>& format_and_fids,
    uint32_t duration_ms = 180000) {
    std::vector<uint8_t> track_pb;
    off_write_str(track_pb, 2, "Title " + uri);
    const uint32_t u = static_cast<uint32_t>(static_cast<int32_t>(duration_ms));
    const uint64_t zz = static_cast<uint64_t>((u << 1) ^ static_cast<uint32_t>(static_cast<int32_t>(duration_ms) >> 31));
    off_write_varint_field(track_pb, 7, zz);
    for (const auto& entry : format_and_fids) {
        std::vector<uint8_t> audio_file;
        off_write_len(audio_file, 1, hex_to_bytes_20(entry.second));
        off_write_varint_field(audio_file, 2, static_cast<uint64_t>(entry.first));
        off_write_len(track_pb, 12, audio_file);
    }
    tip.seedExtensionPayload(10, uri, track_pb.data(), track_pb.size());
}

void populate_complete_stream(spotify::cache::DiskCache& dc,
                              const std::string& fid,
                              size_t num_blocks = 3,
                              size_t last_block_bytes = 12345,
                              bool with_head = true,
                              bool with_key = true) {
    constexpr size_t kBlk = spotify::cache::DiskCache::kDefaultStreamBlockSize;
    const int64_t total_bytes = static_cast<int64_t>((num_blocks - 1) * kBlk + last_block_bytes);
    dc.writeStreamTotalSize(fid, total_bytes, kBlk);
    for (size_t i = 0; i < num_blocks; ++i) {
        const size_t sz = (i + 1 == num_blocks) ? last_block_bytes : kBlk;
        std::vector<uint8_t> blk(sz, static_cast<uint8_t>(0x30 + (i % 13)));
        dc.writeStreamBlock(fid, i, blk.data(), blk.size());
    }
    if (with_key) {
        std::array<uint8_t, spotify::cache::DiskCache::kPlayPlayKeySize> f1{};
        for (size_t i = 0; i < f1.size(); ++i) {
            f1[i] = static_cast<uint8_t>(0xA0 + i);
        }
        dc.writePlayPlayKey(fid, f1);
    }
    if (with_head) {
        const std::string hp = dc.resolveHeadPath(fid);
        const int fd = ::open(hp.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        TEST_CHECK(fd >= 0);
        std::vector<uint8_t> head(1024, 0x4F);
        TEST_CHECK(::write(fd, head.data(), head.size()) == static_cast<ssize_t>(head.size()));
        ::close(fd);
        dc.onHeadStored(fid);
    }
}

void test_disk_cache_pins_eviction_clear_and_user_isolation() {
    using namespace spotify::cache;
    TempDirGuard tmp("musify_dc_test");

    const std::string fid_pin(40, 'a');
    const std::string fid_vol(40, 'b');
    const std::string fid_vol2(40, 'c');

    {
        // Tight volatile budget (256 KiB stream, 2 KiB tinfo) so LRU pressure triggers reliably.
        DiskCache dc(12ULL * 1024ULL, 256ULL * 1024ULL, 1024ULL, 2048ULL);
        dc.setBaseCacheDir(tmp.path);
        dc.setActiveUser("userA");

        // Complete pinned track: 4 blocks (~256 KiB) + key + head + tinfo
        populate_complete_stream(dc, fid_pin, 4, DiskCache::kDefaultStreamBlockSize, true, true);
        std::vector<uint8_t> tinfo_pin(1500, 0x11);
        dc.writeTrackInfoBlob("spotify:track:pin1", tinfo_pin.data(), tinfo_pin.size());
        TEST_CHECK(dc.pinTrackForContext(
            "userA",
            PinnedTrackEntry{
                "spotify:playlist:A",
                "spotify:track:pin1",
                fid_pin,
                "pin1",
                3,
            }));

        TEST_CHECK(dc.isLockedStream(fid_pin));
        TEST_CHECK(dc.isLockedKey(fid_pin));
        TEST_CHECK(dc.isLockedTrackInfo("pin1"));
        TEST_CHECK(!dc.isLockedStream(fid_vol));

        // Write oversized volatile stream (5 blocks = 320 KiB > 256 KiB budget) + volatile tinfo (1500B -> >2048B total).
        populate_complete_stream(dc, fid_vol, 5, DiskCache::kDefaultStreamBlockSize, true, true);
        std::vector<uint8_t> tinfo_vol(1500, 0x22);
        dc.writeTrackInfoBlob("spotify:track:vol1", tinfo_vol.data(), tinfo_vol.size());
        dc.pruneVolatileCache();

        // Locked entries MUST survive volatile LRU eviction & stay excluded from volatile budget!
        TEST_CHECK(dc.isStreamComplete(fid_pin));
        std::array<uint8_t, DiskCache::kPlayPlayKeySize> k{};
        TEST_CHECK(dc.readPlayPlayKey(fid_pin, k));
        std::vector<uint8_t> tinfo_out;
        TEST_CHECK(dc.readTrackInfoBlob("spotify:track:pin1", tinfo_out));
        // Volatile oversized stream should have been pruned down below 256 KiB (not complete anymore).
        TEST_CHECK(!dc.isStreamComplete(fid_vol));

        // Switch user -> MUST NOT delete userA's downloads, but active user manifest flips cleanly.
        dc.setActiveUser("userB");
        TEST_CHECK(dc.isLockedStream(fid_pin));
        TEST_CHECK(!dc.isTrackPinnedForActiveUser("spotify:track:pin1"));
        TEST_CHECK(dc.isStreamComplete(fid_pin));

        dc.setActiveUser("userA");
        TEST_CHECK(dc.isTrackPinnedForActiveUser("spotify:track:pin1"));

        // Verify volatile cache + clearUnlockedCache(): wipes volatile heads/streams/keys/tracks ONLY!
        populate_complete_stream(dc, fid_vol2, 2, 32768, true, true);
        dc.writeTrackInfoBlob("spotify:track:vol2", tinfo_vol.data(), tinfo_vol.size());
        TEST_CHECK(dc.isStreamComplete(fid_vol2));

        const StorageStats before_clear = dc.getStorageStats();
        TEST_CHECK(before_clear.locked_bytes >= 4ULL * DiskCache::kDefaultStreamBlockSize);
        TEST_CHECK(before_clear.volatile_bytes >= 2ULL * DiskCache::kDefaultStreamBlockSize);
        TEST_CHECK(before_clear.free_bytes > 0);

        dc.clearUnlockedCache();

        // Volatile streams/keys/tracks/heads (including pinned track's volatile head!) are wiped.
        TEST_CHECK(!dc.isStreamComplete(fid_vol2));
        TEST_CHECK(!dc.readPlayPlayKey(fid_vol2, k));
        TEST_CHECK(!dc.readTrackInfoBlob("spotify:track:vol2", tinfo_out));
        TEST_CHECK(dc.lookupValidHead(fid_pin).empty());

        // All locked stream/key/trackInfo for fid_pin survive clearUnlockedCache() and clearSessionCache()!
        dc.clearSessionCache();
        TEST_CHECK(dc.isStreamComplete(fid_pin));
        TEST_CHECK(dc.readPlayPlayKey(fid_pin, k));
        TEST_CHECK(dc.readTrackInfoBlob("spotify:track:pin1", tinfo_out));

        const StorageStats after_clear = dc.getStorageStats();
        TEST_CHECK(after_clear.volatile_bytes == 0);
        TEST_CHECK(after_clear.locked_bytes >= 4ULL * DiskCache::kDefaultStreamBlockSize);
    }

    // Reopen fresh DiskCache against same directory -> pins.bin reloads cleanly across restarts!
    {
        DiskCache dc2;
        dc2.setBaseCacheDir(tmp.path);
        dc2.setActiveUser("userA");
        TEST_CHECK(dc2.isLockedStream(fid_pin));
        TEST_CHECK(dc2.isTrackPinnedForActiveUser("spotify:track:pin1"));
        TEST_CHECK(dc2.isStreamComplete(fid_pin));

        // Unpin context -> demotes to volatile without deleting; purgeUserDownloads deletes when unreferenced.
        TEST_CHECK(dc2.unpinContext("userA", "spotify:playlist:A"));
        TEST_CHECK(!dc2.isLockedStream(fid_pin));
        TEST_CHECK(dc2.isStreamComplete(fid_pin));

        // Re-pin under userB, purge userA -> userB's pin keeps files intact!
        TEST_CHECK(dc2.pinTrackForContext(
            "userB",
            PinnedTrackEntry{"spotify:playlist:B", "spotify:track:pin1", fid_pin, "pin1", 3}));
        dc2.purgeUserDownloads("userA");
        TEST_CHECK(dc2.isLockedStream(fid_pin));
        TEST_CHECK(dc2.isStreamComplete(fid_pin));

        // Purge userB -> files removed because refcount hits 0.
        dc2.purgeUserDownloads("userB");
        TEST_CHECK(!dc2.isLockedStream(fid_pin));
        TEST_CHECK(!dc2.isStreamComplete(fid_pin));
    }

    std::cout << "[PASS] test_disk_cache_pins_eviction_clear_and_user_isolation\n";
}

void test_strict_offline_completeness_and_playability_012() {
    using namespace spotify::cache;
    using namespace spotify::content_delivery;
    using namespace spotify::drm;
    using namespace spotify::metadata;
    using namespace spotify::network;
    using namespace spotify::streamer;

    TempDirGuard tmp("musify_strict_off");
    resetOfflineMockController();

    DiskCache dc;
    dc.setBaseCacheDir(tmp.path);
    dc.setActiveUser("u_strict");

    AuthSessionStore auth;
    auth.updateSession("tok", "ctok", "spdc", "US", "premium", "en", tmp.path.c_str());
    NativeHttpClient http(auth);
    HeadFileManager head_mgr(dc, auth, http);
    StorageResolveClient storage_res(http);
    AndroidPlayPlayAuthProvider pp_auth(http, auth);
    PlayPlayLicenseClient pp_client(http, dc, pp_auth);
    TrackInfoProvider tip(auth, http, &dc);
    auto policy = std::make_shared<UserAudioQualityPolicy>();
    FileStreamerImpl streamer(head_mgr, storage_res, pp_client, auth, policy);

    const std::string fid_head(40, '1');
    const std::string fid_part(40, '2');
    const std::string fid_full(40, '3');
    const std::string fid_dl(40, '4');

    seed_multi_ogg_track(tip, "spotify:track:headonly", {{kOggVorbis320, fid_head}});
    seed_multi_ogg_track(tip, "spotify:track:partial", {{kOggVorbis320, fid_part}});
    seed_multi_ogg_track(tip, "spotify:track:cachedfull", {{kOggVorbis320, fid_full}});
    seed_multi_ogg_track(tip, "spotify:track:downloaded", {{kOggVorbis320, fid_dl}});

    // 1. Head-only -> NOT offline playable
    {
        const std::string hp = dc.resolveHeadPath(fid_head);
        const int fd = ::open(hp.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        TEST_CHECK(fd >= 0);
        std::vector<uint8_t> hb(1024, 0x4E);
        TEST_CHECK(::write(fd, hb.data(), hb.size()) == static_cast<ssize_t>(hb.size()));
        ::close(fd);
        dc.onHeadStored(fid_head);
    }

    // 2. Partial-prefix (blocks 0 and 1 written, block 2 MISSING) + valid key + head -> STILL NOT offline playable!
    {
        dc.writeStreamTotalSize(fid_part, 3 * DiskCache::kDefaultStreamBlockSize, DiskCache::kDefaultStreamBlockSize);
        std::vector<uint8_t> blk(DiskCache::kDefaultStreamBlockSize, 0x55);
        dc.writeStreamBlock(fid_part, 0, blk.data(), blk.size());
        dc.writeStreamBlock(fid_part, 1, blk.data(), blk.size());
        std::array<uint8_t, DiskCache::kPlayPlayKeySize> f1{};
        f1.fill(0x77);
        dc.writePlayPlayKey(fid_part, f1);
        const std::string hp = dc.resolveHeadPath(fid_part);
        const int fd = ::open(hp.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        TEST_CHECK(fd >= 0);
        std::vector<uint8_t> hb(1024, 0x4E);
        TEST_CHECK(::write(fd, hb.data(), hb.size()) == static_cast<ssize_t>(hb.size()));
        ::close(fd);
        dc.onHeadStored(fid_part);
    }

    // 3. Complete volatile cache (all 2 blocks + key)
    populate_complete_stream(dc, fid_full, 2, 16384, false, true);

    // 4. Complete + pinned download
    populate_complete_stream(dc, fid_dl, 2, 16384, false, true);
    TEST_CHECK(dc.pinTrackForContext(
        "u_strict",
        PinnedTrackEntry{"spotify:playlist:dl", "spotify:track:downloaded", fid_dl, "downloaded", 4}));

    // Verify playability states 0 / 1 / 2 both online and offline!
    setMockOnline(false);

    const auto ti_head = tip.getCached("spotify:track:headonly");
    const auto ti_part = tip.getCached("spotify:track:partial");
    const auto ti_full = tip.getCached("spotify:track:cachedfull");
    const auto ti_dl = tip.getCached("spotify:track:downloaded");
    TEST_CHECK(ti_head && ti_part && ti_full && ti_dl);

    TEST_CHECK(!streamer.hasCachedFullTrackStream(*ti_head));
    TEST_CHECK(!streamer.hasCachedOfflinePlayableStream(*ti_head));
    TEST_CHECK(streamer.getTrackPlayability(tip, "spotify:track:headonly") == 0);

    TEST_CHECK(!streamer.hasCachedFullTrackStream(*ti_part));
    TEST_CHECK(!streamer.hasCachedOfflinePlayableStream(*ti_part));
    TEST_CHECK(streamer.getTrackPlayability(tip, "spotify:track:partial") == 0);

    TEST_CHECK(streamer.hasCachedFullTrackStream(*ti_full));
    TEST_CHECK(streamer.hasCachedOfflinePlayableStream(*ti_full));
    TEST_CHECK(streamer.getTrackPlayability(tip, "spotify:track:cachedfull") == 1);

    TEST_CHECK(streamer.hasCachedFullTrackStream(*ti_dl));
    TEST_CHECK(streamer.hasCachedOfflinePlayableStream(*ti_dl));
    TEST_CHECK(streamer.getTrackPlayability(tip, "spotify:track:downloaded") == 2);

    // Partial track fails BackgroundPrefetch while offline (no partial-prefix offline fallback!)
    const auto part_res = streamer.resolveFullTrackStream(
        *ti_part, nullptr, AcquisitionIntent::BackgroundPrefetch);
    TEST_CHECK(!part_res.has_value() || part_res->status != StreamResolutionStatus::Ok);

    // Complete tracks resolve cleanly from DiskCache while offline!
    const auto full_res = streamer.resolveFullTrackStream(
        *ti_full, nullptr, AcquisitionIntent::InteractivePlayback);
    TEST_CHECK(full_res.has_value());
    TEST_CHECK(full_res->status == StreamResolutionStatus::Ok);
    TEST_CHECK(full_res->is_complete_offline);

    // Uncached InteractivePlayback parks cleanly in WaitForOnline while offline & resumes on reconnect!
    std::atomic<bool> canceled{false};
    std::optional<ResolvedFullStream> resume_res;
    std::thread wait_thr([&]() {
        resume_res = streamer.resolveFullTrackStream(
            *ti_part, [&]() { return canceled.load(); }, AcquisitionIntent::InteractivePlayback);
    });
    std::this_thread::sleep_for(std::chrono::milliseconds(40));
    setMockOnline(true);
    wait_thr.join();
    TEST_CHECK(resume_res.has_value());
    TEST_CHECK(resume_res->status == StreamResolutionStatus::Ok);

    resetOfflineMockController();
    std::cout << "[PASS] test_strict_offline_completeness_and_playability_012\n";
}

void test_offline_download_manager_queue_policy_pause_resume_reconcile_errors_and_bulk() {
    using namespace spotify::cache;
    using namespace spotify::content_delivery;
    using namespace spotify::drm;
    using namespace spotify::metadata;
    using namespace spotify::network;
    using namespace spotify::offline;
    using namespace spotify::streamer;

    TempDirGuard tmp("musify_offline_mgr");
    resetOfflineMockController();

    DiskCache dc;
    dc.setBaseCacheDir(tmp.path);

    AuthSessionStore auth;
    auth.updateSession("tok", "ctok", "spdc", "US", "premium", "en", tmp.path.c_str());
    NativeHttpClient http(auth);
    HeadFileManager head_mgr(dc, auth, http);
    StorageResolveClient storage_res(http);
    AndroidPlayPlayAuthProvider pp_auth(http, auth);
    PlayPlayLicenseClient pp_client(http, dc, pp_auth);
    TrackInfoProvider tip(auth, http, &dc);
    auto policy = std::make_shared<UserAudioQualityPolicy>();
    AudioQualitySettings q_settings;
    q_settings.download_quality = StreamQualityTier::High;  // 160 kbps
    q_settings.download_over_cellular = false;
    policy->updateSettings(q_settings);
    policy->updateTransport(NetworkTransportKind::Wifi, false);
    FileStreamerImpl streamer(head_mgr, storage_res, pp_client, auth, policy);

    constexpr size_t kBlk = DiskCache::kDefaultStreamBlockSize;
    constexpr int64_t kTrackTotalSize = static_cast<int64_t>(2 * kBlk + 8192);
    std::atomic<int> range_fetches{0};
    std::atomic<bool> slow_bulk_block{false};

    auto range_fn = [&](const std::string&,
                        int64_t offset,
                        size_t length,
                        const CancelPredicate& cancel_pred) -> HttpRangeResult {
        if (cancel_pred && cancel_pred()) {
            HttpRangeResult r;
            r.status = RangeFetchStatus::Canceled;
            return r;
        }
        if (slow_bulk_block.load(std::memory_order_acquire)) {
            for (int i = 0; i < 60; ++i) {
                if (cancel_pred && cancel_pred()) {
                    HttpRangeResult r;
                    r.status = RangeFetchStatus::Canceled;
                    return r;
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(5));
            }
        }
        if (!NativeTrafficController::instance().isOnline()) {
            HttpRangeResult r;
            r.status = RangeFetchStatus::Offline;
            return r;
        }
        range_fetches.fetch_add(1, std::memory_order_relaxed);
        HttpRangeResult r;
        r.status = RangeFetchStatus::Ok;
        r.http_status = 206;
        r.total_size = kTrackTotalSize;
        const int64_t end = std::min<int64_t>(offset + static_cast<int64_t>(length), kTrackTotalSize);
        if (end > offset) {
            r.data.assign(static_cast<size_t>(end - offset), static_cast<uint8_t>((offset / kBlk) + 0x20));
        }
        return r;
    };

    auto head_fn = [&](const std::string& fid,
                       const std::string& target_path,
                       const CancelPredicate&) -> bool {
        const size_t slash = target_path.find_last_of('/');
        if (slash != std::string::npos) {
            ::mkdir(target_path.substr(0, slash).c_str(), 0755);
        }
        const int fd = ::open(target_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) return false;
        std::vector<uint8_t> hb(1024, static_cast<uint8_t>(fid.empty() ? 0x4F : fid[0]));
        const ssize_t n = ::write(fd, hb.data(), hb.size());
        ::close(fd);
        return n == static_cast<ssize_t>(hb.size());
    };

    OfflineDownloadManager mgr(
        dc, tip, head_mgr, storage_res, pp_client, auth, http, policy, streamer, range_fn, head_fn);
    mgr.setMinFreeBytesReserveForTest(16ULL * 1024ULL * 1024ULL);
    mgr.setFreeBytesOverrideForTest(1024ULL * 1024ULL * 1024ULL);  // 1 GiB free

    std::mutex ev_mu;
    std::vector<std::string> events;
    mgr.setEventCallback([&](const std::string& json) {
        std::lock_guard<std::mutex> lock(ev_mu);
        events.push_back(json);
    });

    mgr.setUser("user1");

    // Tracks with multi-format candidates (96, 160, 320)
    const std::string fid_cached(40, 'a');
    const std::string fid_net1_96(40, '1');
    const std::string fid_net1_160(40, '2');
    const std::string fid_net1_320(40, '3');
    const std::string fid_added_160(40, '4');
    const std::string fid_cell_160(40, '5');
    const std::string fid_off_160(40, '6');
    const std::string fid_df_160(40, '7');
    const std::string fid_restr_160(40, '8');

    const std::string uri_cached = "spotify:track:dl_cached";
    const std::string uri_net1 = "spotify:track:dl_net1";
    const std::string uri_added = "spotify:track:dl_added";
    const std::string uri_cell = "spotify:track:dl_cell";
    const std::string uri_off = "spotify:track:dl_off";
    const std::string uri_df = "spotify:track:dl_diskfull";
    const std::string uri_restr = "spotify:track:dl_restricted";

    seed_multi_ogg_track(tip, uri_cached, {{kOggVorbis160, fid_cached}});
    populate_complete_stream(dc, fid_cached, 2, 16384, false, true);
    seed_multi_ogg_track(tip, uri_net1, {
        {kOggVorbis96, fid_net1_96},
        {kOggVorbis160, fid_net1_160},
        {kOggVorbis320, fid_net1_320},
    });
    seed_multi_ogg_track(tip, uri_added, {
        {kOggVorbis160, fid_added_160},
        {kOggVorbis320, std::string(40, '9')},
    });
    seed_multi_ogg_track(tip, uri_cell, {{kOggVorbis160, fid_cell_160}});
    seed_multi_ogg_track(tip, uri_off, {{kOggVorbis160, fid_off_160}});
    seed_multi_ogg_track(tip, uri_df, {{kOggVorbis160, fid_df_160}});
    seed_multi_ogg_track(tip, uri_restr, {{kOggVorbis160, fid_restr_160}});

    // 1. Add playlist1 with cached track + uncached multi-format track -> chooses High (160)
    TEST_CHECK(mgr.addContext("spotify:playlist:1", {uri_cached, uri_net1}) == 0);
    for (int i = 0; i < 200; ++i) {
        auto ctx = mgr.getContextSnapshotForTest("spotify:playlist:1");
        if (ctx && ctx->state == ContextState::Downloaded && ctx->downloaded_tracks == 2) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    {
        auto ctx = mgr.getContextSnapshotForTest("spotify:playlist:1");
        TEST_CHECK(ctx.has_value());
        TEST_CHECK(ctx->state == ContextState::Downloaded);
        TEST_CHECK(ctx->downloaded_tracks == 2);
        TEST_CHECK(mgr.getTrackPlayability(uri_cached) == 2);
        TEST_CHECK(mgr.getTrackPlayability(uri_net1) == 2);
        TEST_CHECK(dc.isStreamComplete(fid_net1_160));
        TEST_CHECK(!dc.isStreamComplete(fid_net1_320));
        const auto snap_json = mgr.getSnapshotJson();
        TEST_CHECK(snap_json.find("\"userId\":\"user1\"") != std::string::npos);
        TEST_CHECK(snap_json.find("\"type\":\"snapshot\"") != std::string::npos);
    }

    // 2. Cellular disallowed pauses queued track cleanly -> setPolicy(allow_cellular=true) resumes automatically!
    {
        AudioQualitySettings cell_cfg = policy->settingsSnapshot();
        cell_cfg.download_over_cellular = false;
        policy->updateSettings(cell_cfg);
        policy->updateTransport(NetworkTransportKind::Cellular, false);
        mgr.onEnvironmentChanged();

        TEST_CHECK(mgr.addContext("spotify:playlist:cell", {uri_cell}) == 0);
        for (int i = 0; i < 60; ++i) {
            auto ctx = mgr.getContextSnapshotForTest("spotify:playlist:cell");
            if (ctx && ctx->state == ContextState::Waiting &&
                ctx->waiting_reason == WaitingReason::SyncNotAllowed) {
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        auto ctx = mgr.getContextSnapshotForTest("spotify:playlist:cell");
        TEST_CHECK(ctx.has_value());
        TEST_CHECK(ctx->state == ContextState::Waiting);
        TEST_CHECK(ctx->waiting_reason == WaitingReason::SyncNotAllowed);
        TEST_CHECK(mgr.getTrackPlayability(uri_cell) == 0);

        mgr.setPolicy(StreamQualityTier::High, true);
        for (int i = 0; i < 200; ++i) {
            auto c2 = mgr.getContextSnapshotForTest("spotify:playlist:cell");
            if (c2 && c2->state == ContextState::Downloaded) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        auto c2 = mgr.getContextSnapshotForTest("spotify:playlist:cell");
        TEST_CHECK(c2 && c2->state == ContextState::Downloaded);
        TEST_CHECK(mgr.getTrackPlayability(uri_cell) == 2);
    }

    // 3. Offline pause (WaitingReason::NoConnection) -> setMockOnline(true) auto-resumes!
    {
        setMockOnline(false);
        mgr.onEnvironmentChanged();
        TEST_CHECK(mgr.addContext("spotify:playlist:off", {uri_off}) == 0);
        for (int i = 0; i < 60; ++i) {
            auto ctx = mgr.getContextSnapshotForTest("spotify:playlist:off");
            if (ctx && ctx->state == ContextState::Waiting &&
                ctx->waiting_reason == WaitingReason::NoConnection) {
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        auto ctx = mgr.getContextSnapshotForTest("spotify:playlist:off");
        TEST_CHECK(ctx && ctx->state == ContextState::Waiting);
        TEST_CHECK(ctx->waiting_reason == WaitingReason::NoConnection);

        setMockOnline(true);
        for (int i = 0; i < 200; ++i) {
            auto c2 = mgr.getContextSnapshotForTest("spotify:playlist:off");
            if (c2 && c2->state == ContextState::Downloaded) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        TEST_CHECK(mgr.getTrackPlayability(uri_off) == 2);
    }

    // 4. Playlist reconciliation: re-add playlist:1 without uri_net1 + with uri_added
    {
        TEST_CHECK(mgr.addContext("spotify:playlist:1", {uri_cached, uri_added}) == 0);
        for (int i = 0; i < 200; ++i) {
            auto ctx = mgr.getContextSnapshotForTest("spotify:playlist:1");
            if (ctx && ctx->total_tracks == 2 && ctx->downloaded_tracks == 2 &&
                mgr.getTrackPlayability(uri_added) == 2) {
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        // Removed track dropped from Downloaded (2) -> CachedComplete (1)!
        TEST_CHECK(mgr.getTrackPlayability(uri_net1) == 1);
        TEST_CHECK(mgr.getTrackPlayability(uri_added) == 2);
    }

    // 5. User scoping & restoration across user switch + clearUnlockedCache preserves pins
    {
        mgr.setUser("user2");
        TEST_CHECK(mgr.getTrackPlayability(uri_added) == 1);  // cached complete on disk, NOT pinned for user2!
        mgr.purgeUser("user2");

        mgr.setUser("user1");
        TEST_CHECK(mgr.getTrackPlayability(uri_added) == 2);

        dc.clearUnlockedCache();
        // Volatile unpinned uri_net1 wiped -> 0; pinned uri_added preserved -> 2!
        TEST_CHECK(mgr.getTrackPlayability(uri_net1) == 0);
        TEST_CHECK(mgr.getTrackPlayability(uri_added) == 2);
    }

    // 6. Bulk redownload preflight + upgrade High -> VeryHigh (320) + cancel test
    {
        const auto pre = mgr.preflightBulkRedownload(static_cast<int32_t>(StreamQualityTier::VeryHigh));
        TEST_CHECK(pre.has_sufficient_storage);
        TEST_CHECK(pre.total_tracks >= 1);
        TEST_CHECK(pre.total_download_bytes > 0);
        const std::string pre_json =
            mgr.getBulkRedownloadPreflightJson(static_cast<int32_t>(StreamQualityTier::VeryHigh));
        TEST_CHECK(pre_json.find("\"hasSufficientStorage\":true") != std::string::npos);

        TEST_CHECK(mgr.startBulkRedownload(static_cast<int32_t>(StreamQualityTier::VeryHigh)) == 0);
        for (int i = 0; i < 250; ++i) {
            auto item = mgr.getItemSnapshotForTest(uri_added);
            if (item && item->state == ItemState::Downloaded &&
                item->tier == static_cast<int32_t>(StreamQualityTier::VeryHigh)) {
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        auto item = mgr.getItemSnapshotForTest(uri_added);
        TEST_CHECK(item && item->state == ItemState::Downloaded);
        TEST_CHECK(item->tier == static_cast<int32_t>(StreamQualityTier::VeryHigh));
        TEST_CHECK(dc.isStreamComplete(std::string(40, '9')));

        // Slow bulk cancel path check
        slow_bulk_block.store(true, std::memory_order_release);
        TEST_CHECK(mgr.startBulkRedownload(static_cast<int32_t>(StreamQualityTier::Low)) == 0);
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
        mgr.cancelBulkRedownload();
        slow_bulk_block.store(false, std::memory_order_release);
    }

    // 7. Error mapping: DiskFull & NotAllowed
    {
        mgr.setPolicy(StreamQualityTier::High, true);
        mgr.setFreeBytesOverrideForTest(4ULL * 1024ULL * 1024ULL);  // < 16 MiB reserve
        TEST_CHECK(mgr.addContext("spotify:playlist:err_df", {uri_df}) == 0);
        for (int i = 0; i < 150; ++i) {
            auto item = mgr.getItemSnapshotForTest(uri_df);
            if (item && item->state == ItemState::Error) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        auto df_item = mgr.getItemSnapshotForTest(uri_df);
        TEST_CHECK(df_item && df_item->state == ItemState::Error);
        TEST_CHECK(df_item->error_code == ErrorCode::DiskFull);
        mgr.setFreeBytesOverrideForTest(1024ULL * 1024ULL * 1024ULL);
        TEST_CHECK(mgr.removeContext("spotify:playlist:err_df") == 0);

        {
            auto& mock_ctrl = offlineMockController();
            std::lock_guard<std::mutex> lock(mock_ctrl.mu);
            mock_ctrl.on_playplay = [&](const std::string& fid, AcquisitionIntent) {
                PlayPlayResult res;
                if (fid == fid_restr_160) {
                    res.status = PlayPlayStatus::Restricted;
                    res.http_status = 403;
                    return res;
                }
                res.status = PlayPlayStatus::Resolved;
                res.obfuscated_key.fill(0x5A);
                return res;
            };
        }
        TEST_CHECK(mgr.addContext("spotify:playlist:err_restr", {uri_restr}) == 0);
        for (int i = 0; i < 150; ++i) {
            auto item = mgr.getItemSnapshotForTest(uri_restr);
            if (item && item->state == ItemState::Error) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        auto r_item = mgr.getItemSnapshotForTest(uri_restr);
        TEST_CHECK(r_item && r_item->state == ItemState::Error);
        TEST_CHECK(r_item->error_code == ErrorCode::NotAllowed);
    }

    // 8. Verified JSON delta event emission + removeAll cleanup
    {
        std::lock_guard<std::mutex> lock(ev_mu);
        bool saw_item = false;
        bool saw_context = false;
        bool saw_total = false;
        bool saw_storage = false;
        for (const auto& j : events) {
            if (j.find("\"type\":\"item\"") != std::string::npos) saw_item = true;
            if (j.find("\"type\":\"context\"") != std::string::npos) saw_context = true;
            if (j.find("\"type\":\"total\"") != std::string::npos) saw_total = true;
            if (j.find("\"type\":\"storage\"") != std::string::npos) saw_storage = true;
        }
        TEST_CHECK(saw_item && saw_context && saw_total && saw_storage);
    }
    mgr.removeAll();
    TEST_CHECK(mgr.getTrackPlayability(uri_added) != 2);

    resetOfflineMockController();
    std::cout << "[PASS] test_offline_download_manager_queue_policy_pause_resume_reconcile_errors_and_bulk\n";
}

}  // namespace

int main() {
    test_disk_cache_pins_eviction_clear_and_user_isolation();
    test_strict_offline_completeness_and_playability_012();
    test_offline_download_manager_queue_policy_pause_resume_reconcile_errors_and_bulk();
    std::cout << "[ALL_OFFLINE_ENGINE_HOST_TESTS_PASSED]\n";
    return 0;
}

#endif  // MUSIFY_OFFLINE_ENGINE_HOST_TEST
