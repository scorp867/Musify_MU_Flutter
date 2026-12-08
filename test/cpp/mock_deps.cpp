#include "AudioEngine.h"
#include "mock_hooks.h"

#include "cache/DiskCache.h"
#include "content_delivery/HeadFileManager.h"
#include "content_delivery/StorageResolveClient.h"
#include "drm/AndroidPlayPlayAuthProvider.h"
#include "drm/PlayPlayLicenseClient.h"
#include "network/AuthSessionStore.h"
#include "network/CurlMultiReactor.h"
#include "network/HttpRangeStreamCache.h"
#include "network/NativeHttpClient.h"
#include "network/NativeTrafficController.h"
#include "streamer/FileStreamerImpl.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <fcntl.h>
#include <memory>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>

namespace spotify::player::test {

namespace {
std::mutex g_registry_mu;
std::unordered_map<const AudioEngine*, std::shared_ptr<AudioEngineController>> g_engine_map;
std::unordered_map<const streamer::FileStreamerImpl*, std::shared_ptr<FileStreamerController>> g_streamer_map;
}  // namespace

AudioEngineController& engineController(const AudioEngine* engine) {
    std::lock_guard<std::mutex> lock(g_registry_mu);
    auto& ptr = g_engine_map[engine];
    if (!ptr) {
        ptr = std::make_shared<AudioEngineController>();
    }
    return *ptr;
}

void unregisterEngineController(const AudioEngine* engine) {
    std::lock_guard<std::mutex> lock(g_registry_mu);
    g_engine_map.erase(engine);
}

FileStreamerController& streamerController(const streamer::FileStreamerImpl* streamer) {
    std::lock_guard<std::mutex> lock(g_registry_mu);
    auto& ptr = g_streamer_map[streamer];
    if (!ptr) {
        ptr = std::make_shared<FileStreamerController>();
    }
    return *ptr;
}

void unregisterStreamerController(const streamer::FileStreamerImpl* streamer) {
    std::lock_guard<std::mutex> lock(g_registry_mu);
    g_streamer_map.erase(streamer);
}

void simulateEngineState(AudioEngine* engine, EngineState st) {
    auto& c = engineController(engine);
    c.state.store(static_cast<int32_t>(st), std::memory_order_release);
    AudioEngine::StateCallback cb;
    {
        std::lock_guard<std::mutex> lock(c.mu);
        cb = c.state_cb;
    }
    if (cb) {
        cb(st);
    }
}

void simulateSeekLanded(AudioEngine* engine, int64_t landed_ms) {
    auto& c = engineController(engine);
    c.position_ms.store(landed_ms, std::memory_order_release);
    AudioEngine::SeekLandedCallback cb;
    {
        std::lock_guard<std::mutex> lock(c.mu);
        cb = c.seek_landed_cb;
    }
    if (cb) {
        cb(landed_ms);
    }
}

void simulateEos(AudioEngine* engine) {
    auto& c = engineController(engine);
    AudioEngine::EosCallback cb;
    {
        std::lock_guard<std::mutex> lock(c.mu);
        cb = c.eos_cb;
    }
    if (cb) {
        cb();
    }
}

void simulateTrackTransition(AudioEngine* engine, uint64_t new_token, int64_t dur_ms) {
    auto& c = engineController(engine);
    c.active_token.store(new_token, std::memory_order_release);
    c.duration_ms.store(dur_ms, std::memory_order_release);
    c.authoritative_duration.store(dur_ms > 0, std::memory_order_release);
    c.position_ms.store(0, std::memory_order_release);
    c.state.store(static_cast<int32_t>(EngineState::Playing), std::memory_order_release);
    AudioEngine::TrackTransitionCallback cb;
    {
        std::lock_guard<std::mutex> lock(c.mu);
        cb = c.transition_cb;
    }
    if (cb) {
        cb(new_token, dur_ms);
    }
}

void simulateDetailedFailure(AudioEngine* engine, EngineStatus status, const std::string& reason) {
    auto& c = engineController(engine);
    c.state.store(static_cast<int32_t>(EngineState::Faulted), std::memory_order_release);
    AudioEngine::DetailedStreamFailureCallback cb;
    AudioEngine::StreamFailureCallback fallback_cb;
    {
        std::lock_guard<std::mutex> lock(c.mu);
        cb = c.detailed_failure_cb;
        fallback_cb = c.failure_cb;
    }
    if (cb) {
        cb(status, reason);
    } else if (fallback_cb) {
        fallback_cb(reason);
    }
}

OfflineMockController& offlineMockController() {
    static OfflineMockController inst;
    return inst;
}

void resetOfflineMockController() {
    auto& c = offlineMockController();
    c.online.store(true, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(c.mu);
        c.on_playplay = nullptr;
        c.on_storage_resolve = nullptr;
        c.on_acquire_head = nullptr;
        c.on_stream_head = nullptr;
    }
    network::NativeTrafficController::instance().refreshRouteState();
}

void setMockOnline(bool online) {
    offlineMockController().online.store(online, std::memory_order_release);
    network::NativeTrafficController::instance().refreshRouteState();
}

}  // namespace spotify::player::test

using namespace spotify::player::test;

AudioEngine::AudioEngine() {
    (void)engineController(this);
}

AudioEngine::~AudioEngine() {
    unregisterEngineController(this);
}

void AudioEngine::setEosCallback(EosCallback cb) {
    auto& c = engineController(this);
    std::lock_guard<std::mutex> lock(c.mu);
    c.eos_cb = std::move(cb);
}

void AudioEngine::setStreamFailureCallback(StreamFailureCallback cb) {
    auto& c = engineController(this);
    std::lock_guard<std::mutex> lock(c.mu);
    c.failure_cb = std::move(cb);
}

void AudioEngine::setDetailedStreamFailureCallback(DetailedStreamFailureCallback cb) {
    auto& c = engineController(this);
    std::lock_guard<std::mutex> lock(c.mu);
    c.detailed_failure_cb = std::move(cb);
}

void AudioEngine::setStateCallback(StateCallback cb) {
    auto& c = engineController(this);
    std::lock_guard<std::mutex> lock(c.mu);
    c.state_cb = std::move(cb);
}

void AudioEngine::setSeekLandedCallback(SeekLandedCallback cb) {
    auto& c = engineController(this);
    std::lock_guard<std::mutex> lock(c.mu);
    c.seek_landed_cb = std::move(cb);
}

void AudioEngine::setTrackTransitionCallback(TrackTransitionCallback cb) {
    auto& c = engineController(this);
    std::lock_guard<std::mutex> lock(c.mu);
    c.transition_cb = std::move(cb);
}

void AudioEngine::setBodyAuthorizedCallback(BodyAuthorizedCallback cb) {
    auto& c = engineController(this);
    std::lock_guard<std::mutex> lock(c.mu);
    c.body_authorized_cb = std::move(cb);
}

void AudioEngine::setAutoPlay(bool autoPlay) {
    auto& c = engineController(this);
    c.auto_play.store(autoPlay, std::memory_order_release);
    std::lock_guard<std::mutex> lock(c.mu);
    c.auto_play_history.push_back(autoPlay);
}

void AudioEngine::stop() {
    auto& c = engineController(this);
    c.stop_calls.fetch_add(1, std::memory_order_relaxed);
    c.active_token.store(0, std::memory_order_release);
    c.prepared_next_token.store(0, std::memory_order_release);
    simulateEngineState(this, EngineState::Idle);
}

void AudioEngine::quiesceOutputForTransition(EngineState nextState) {
    auto& c = engineController(this);
    c.state.store(static_cast<int32_t>(nextState), std::memory_order_release);
}

void AudioEngine::cancelPendingLoads() {
    auto& c = engineController(this);
    c.cancel_pending_calls.fetch_add(1, std::memory_order_relaxed);
}

EngineStatus AudioEngine::loadLocal(const char* filePath,
                                    std::vector<std::string> /*fallbackUrls*/,
                                    spotify::network::UrlRefreshCallback /*urlRefreshCb*/,
                                    int64_t trackDurationMs,
                                    uint64_t* outTrackToken) {
    auto& c = engineController(this);
    c.load_local_calls.fetch_add(1, std::memory_order_relaxed);
    const uint64_t tok = c.next_token_seq.fetch_add(1, std::memory_order_relaxed);
    c.active_token.store(tok, std::memory_order_release);
    if (outTrackToken) *outTrackToken = tok;
    if (trackDurationMs > 0) {
        c.duration_ms.store(trackDurationMs, std::memory_order_release);
        c.authoritative_duration.store(true, std::memory_order_release);
    }
    c.position_ms.store(0, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(c.mu);
        c.last_local_path = filePath ? filePath : "";
    }
    const EngineState target = c.auto_play.load(std::memory_order_acquire)
                                   ? EngineState::Playing
                                   : EngineState::Paused;
    simulateEngineState(this, target);
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::loadOggPlayPlayTrack(std::string fileIdHex,
                                               std::string headPath,
                                               int64_t trackDurationMs,
                                               OggBodyResolveCallback resolveBodyCb,
                                               bool holdPlayUntilAuthorized,
                                               uint64_t* outTrackToken) {
    auto& c = engineController(this);
    c.load_ogg_calls.fetch_add(1, std::memory_order_relaxed);
    const uint64_t tok = c.next_token_seq.fetch_add(1, std::memory_order_relaxed);
    c.active_token.store(tok, std::memory_order_release);
    if (outTrackToken) *outTrackToken = tok;
    c.duration_ms.store(trackDurationMs, std::memory_order_release);
    c.authoritative_duration.store(trackDurationMs > 0, std::memory_order_release);
    c.position_ms.store(0, std::memory_order_release);
    OggBodyResolveCallback wrapped_cb;
    if (resolveBodyCb) {
        wrapped_cb = [this, tok, inner = std::move(resolveBodyCb)](
                         const spotify::network::CancelPredicate& cancel_pred) mutable {
            OggPlayPlayBodyResult res = inner(cancel_pred);
            if (res.ok) {
                auto& ctrl = engineController(this);
                AudioEngine::BodyAuthorizedCallback cb;
                {
                    std::lock_guard<std::mutex> lk(ctrl.mu);
                    cb = ctrl.body_authorized_cb;
                }
                if (cb) {
                    cb(tok);
                }
            }
            return res;
        };
    }
    {
        std::lock_guard<std::mutex> lock(c.mu);
        c.ogg_loads.push_back(AudioEngineController::LoadOggRecord{
            std::move(fileIdHex),
            std::move(headPath),
            trackDurationMs,
            holdPlayUntilAuthorized,
            tok,
            std::move(wrapped_cb),
        });
    }
    simulateEngineState(this, EngineState::Prebuffering);
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::prepareNextLocal(const char* filePath,
                                           std::vector<std::string> fallbackUrls,
                                           spotify::network::UrlRefreshCallback /*urlRefreshCb*/,
                                           uint64_t* outNextToken,
                                           int64_t trackDurationMs) {
    auto& c = engineController(this);
    c.prepare_next_local_calls.fetch_add(1, std::memory_order_relaxed);
    const uint64_t tok = c.next_token_seq.fetch_add(1, std::memory_order_relaxed);
    c.prepared_next_token.store(tok, std::memory_order_release);
    if (outNextToken) *outNextToken = tok;
    std::lock_guard<std::mutex> lock(c.mu);
    c.next_local_prepares.push_back(AudioEngineController::PrepareNextLocalRecord{
        filePath ? filePath : "",
        std::move(fallbackUrls),
        trackDurationMs,
        tok,
    });
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::prepareNextOggPlayPlayTrack(std::string fileIdHex,
                                                      std::string headPath,
                                                      int64_t trackDurationMs,
                                                      OggBodyResolveCallback resolveBodyCb,
                                                      uint64_t* outNextToken,
                                                      bool holdPlayUntilAuthorized) {
    auto& c = engineController(this);
    c.prepare_next_ogg_calls.fetch_add(1, std::memory_order_relaxed);
    const uint64_t tok = c.next_token_seq.fetch_add(1, std::memory_order_relaxed);
    c.prepared_next_token.store(tok, std::memory_order_release);
    if (outNextToken) *outNextToken = tok;
    std::lock_guard<std::mutex> lock(c.mu);
    c.next_ogg_prepares.push_back(AudioEngineController::PrepareNextOggRecord{
        std::move(fileIdHex),
        std::move(headPath),
        trackDurationMs,
        tok,
        holdPlayUntilAuthorized,
        std::move(resolveBodyCb),
    });
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::queueNext(uint64_t expectedNextToken) {
    auto& c = engineController(this);
    c.queue_next_calls.fetch_add(1, std::memory_order_relaxed);
    const uint64_t prepared = c.prepared_next_token.load(std::memory_order_acquire);
    if (prepared == 0 || (expectedNextToken != 0 && expectedNextToken != prepared)) {
        return EngineStatus::ErrorInvalidState;
    }
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::switchToPreparedNext(uint64_t expectedNextToken) {
    auto& c = engineController(this);
    c.switch_next_calls.fetch_add(1, std::memory_order_relaxed);
    if (c.fail_next_switch.exchange(false)) {
        return EngineStatus::ErrorInvalidState;
    }
    const uint64_t prepared = c.prepared_next_token.load(std::memory_order_acquire);
    if (prepared == 0 || (expectedNextToken != 0 && expectedNextToken != prepared)) {
        return EngineStatus::ErrorInvalidState;
    }
    c.prepared_next_token.store(0, std::memory_order_release);
    c.active_token.store(prepared, std::memory_order_release);
    c.position_ms.store(0, std::memory_order_release);
    simulateEngineState(this, EngineState::Playing);
    return EngineStatus::Ok;
}

void AudioEngine::clearNext() {
    auto& c = engineController(this);
    c.clear_next_calls.fetch_add(1, std::memory_order_relaxed);
    c.prepared_next_token.store(0, std::memory_order_release);
}

void AudioEngine::setCrossfadeDurationMs(int32_t durationMs) {
    auto& c = engineController(this);
    c.crossfade_ms.store(std::clamp<int32_t>(durationMs, 0, 12000), std::memory_order_release);
}

int32_t AudioEngine::getCrossfadeDurationMs() const noexcept {
    return engineController(this).crossfade_ms.load(std::memory_order_acquire);
}

EngineStatus AudioEngine::setPlaybackSpeed(double speed) {
    if (speed < 0.25 || speed > 4.0) {
        return EngineStatus::ErrorInvalidArg;
    }
    engineController(this).playback_speed.store(speed, std::memory_order_release);
    return EngineStatus::Ok;
}

double AudioEngine::getPlaybackSpeed() const noexcept {
    return engineController(this).playback_speed.load(std::memory_order_acquire);
}

void AudioEngine::setDuckGain(float gain) noexcept {
    engineController(this).duck_gain.store(std::clamp(gain, 0.0f, 1.0f), std::memory_order_release);
}

float AudioEngine::getDuckGain() const noexcept {
    return engineController(this).duck_gain.load(std::memory_order_acquire);
}

void AudioEngine::notifyAudioBecomingNoisy() {
    auto& c = engineController(this);
    c.becoming_noisy_calls.fetch_add(1, std::memory_order_relaxed);
    (void)pause();
}

EngineStatus AudioEngine::play() {
    auto& c = engineController(this);
    c.play_calls.fetch_add(1, std::memory_order_relaxed);
    c.auto_play.store(true, std::memory_order_release);
    const EngineState cur = static_cast<EngineState>(c.state.load(std::memory_order_acquire));
    if (cur == EngineState::Paused || cur == EngineState::Stopped) {
        simulateEngineState(this, EngineState::Playing);
    }
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::pause() {
    auto& c = engineController(this);
    c.pause_calls.fetch_add(1, std::memory_order_relaxed);
    c.auto_play.store(false, std::memory_order_release);
    const EngineState cur = static_cast<EngineState>(c.state.load(std::memory_order_acquire));
    if (cur == EngineState::Playing) {
        simulateEngineState(this, EngineState::Paused);
    }
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::seekMs(int64_t positionMs) {
    auto& c = engineController(this);
    c.seek_calls.fetch_add(1, std::memory_order_relaxed);
    c.position_ms.store(positionMs, std::memory_order_release);
    simulateSeekLanded(this, positionMs);
    return EngineStatus::Ok;
}

int64_t AudioEngine::getPositionMs() const {
    return engineController(this).position_ms.load(std::memory_order_acquire);
}

int64_t AudioEngine::getDurationMs() const {
    return engineController(this).duration_ms.load(std::memory_order_acquire);
}

bool AudioEngine::hasAuthoritativeDuration() const {
    return engineController(this).authoritative_duration.load(std::memory_order_acquire);
}

int32_t AudioEngine::getState() const {
    return engineController(this).state.load(std::memory_order_acquire);
}

int32_t AudioEngine::getUnderrunCount() const {
    return 0;
}

uint64_t AudioEngine::getActiveTrackToken() const noexcept {
    return engineController(this).active_token.load(std::memory_order_acquire);
}

oboe::DataCallbackResult AudioEngine::onAudioReady(oboe::AudioStream*, void*, int32_t) {
    return oboe::DataCallbackResult::Continue;
}

void AudioEngine::onErrorAfterClose(oboe::AudioStream*, oboe::Result) {}

namespace spotify {

#if !defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)
namespace cache {
namespace {
std::mutex g_mock_tinfo_mu;
std::unordered_map<std::string, std::vector<uint8_t>> g_mock_tinfo_blobs;
}  // namespace

DiskCache::DiskCache(uint64_t max_head_bytes,
                     uint64_t max_stream_bytes,
                     uint64_t max_key_bytes,
                     uint64_t max_track_bytes)
    : max_head_bytes_(max_head_bytes),
      max_stream_bytes_(max_stream_bytes),
      max_key_bytes_(max_key_bytes),
      max_track_bytes_(max_track_bytes) {}
DiskCache& DiskCache::defaultInstance() {
    static DiskCache inst;
    return inst;
}
bool DiskCache::readTrackInfoBlob(const std::string& entity_uri,
                                  std::vector<uint8_t>& out_bytes) {
    std::lock_guard<std::mutex> lock(g_mock_tinfo_mu);
    auto it = g_mock_tinfo_blobs.find(entity_uri);
    if (it == g_mock_tinfo_blobs.end()) {
        return false;
    }
    out_bytes = it->second;
    return true;
}
void DiskCache::writeTrackInfoBlob(const std::string& entity_uri,
                                   const uint8_t* data,
                                   size_t len) {
    if (!data || len == 0 || entity_uri.empty()) return;
    std::lock_guard<std::mutex> lock(g_mock_tinfo_mu);
    g_mock_tinfo_blobs[entity_uri].assign(data, data + len);
}
uint64_t DiskCache::computeTotalCacheBytes() const {
    return 0;
}
void DiskCache::clearSessionCache() {
    std::lock_guard<std::mutex> lock(g_mock_tinfo_mu);
    g_mock_tinfo_blobs.clear();
}
}  // namespace cache
#endif

namespace network {
AuthSessionStore& AuthSessionStore::instance() {
    static AuthSessionStore inst;
    return inst;
}
void AuthSessionStore::updateSession(const char* access_token,
                                     const char* client_token,
                                     const char* sp_dc,
                                     const char* country,
                                     const char* catalogue,
                                     const char* accept_language,
                                     const char* cache_dir) {
    AuthCredentials copy;
    std::vector<SessionListener> listeners_copy;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        creds_.access_token = access_token ? access_token : "";
        creds_.client_token = client_token ? client_token : "";
        creds_.sp_dc = sp_dc ? sp_dc : "";
        creds_.country = country ? country : "";
        creds_.catalogue = catalogue ? catalogue : "";
        creds_.accept_language = accept_language ? accept_language : "";
        creds_.cache_dir = cache_dir ? cache_dir : "";
        creds_.generation += 1;
        copy = creds_;
        for (const auto& kv : listeners_) {
            if (kv.second) listeners_copy.push_back(kv.second);
        }
    }
    cv_.notify_all();
    for (const auto& cb : listeners_copy) {
        cb(copy);
    }
}
void AuthSessionStore::clearSession() {
    AuthCredentials copy;
    std::vector<SessionListener> listeners_copy;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        creds_.access_token.clear();
        creds_.client_token.clear();
        creds_.sp_dc.clear();
        creds_.country.clear();
        creds_.catalogue.clear();
        creds_.accept_language.clear();
        creds_.generation += 1;
        copy = creds_;
        for (const auto& kv : listeners_) {
            if (kv.second) listeners_copy.push_back(kv.second);
        }
    }
    cv_.notify_all();
    for (const auto& cb : listeners_copy) {
        cb(copy);
    }
}
uint64_t AuthSessionStore::add_listener(SessionListener listener) {
    std::lock_guard<std::mutex> lock(mutex_);
    const uint64_t id = next_listener_id_++;
    listeners_.emplace_back(id, std::move(listener));
    return id;
}
uint64_t AuthSessionStore::add_listener(VoidSessionListener listener) {
    return add_listener([cb = std::move(listener)](const AuthCredentials&) {
        if (cb) cb();
    });
}
void AuthSessionStore::remove_listener(uint64_t listener_id) {
    std::lock_guard<std::mutex> lock(mutex_);
    listeners_.erase(
        std::remove_if(listeners_.begin(), listeners_.end(),
                       [listener_id](const auto& kv) { return kv.first == listener_id; }),
        listeners_.end());
}
AuthCredentials AuthSessionStore::snapshot() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return creds_;
}

SharedPriorityPool::SharedPriorityPool(size_t worker_count) {
    const size_t n = std::max<size_t>(1, worker_count);
    workers_.reserve(n);
    for (size_t i = 0; i < n; ++i) {
        workers_.emplace_back(&SharedPriorityPool::workerLoop, this);
    }
}
SharedPriorityPool::~SharedPriorityPool() {
    shutdown();
}
bool SharedPriorityPool::submit(CurlTransferPriority priority, std::function<void()> task) {
    if (!task) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    if (stopping_) return false;
    queue_.push_back(TaskItem{priority, next_seq_++, std::move(task)});
    cv_.notify_one();
    return true;
}
void SharedPriorityPool::shutdown() noexcept {
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (stopping_) return;
        stopping_ = true;
        queue_.clear();
    }
    cv_.notify_all();
    for (auto& w : workers_) {
        if (w.joinable()) w.join();
    }
    workers_.clear();
}
void SharedPriorityPool::workerLoop() {
    while (true) {
        std::function<void()> fn;
        {
            std::unique_lock<std::mutex> lock(mutex_);
            cv_.wait(lock, [this]() { return stopping_ || !queue_.empty(); });
            if (stopping_ && queue_.empty()) return;
            auto best_it = std::min_element(
                queue_.begin(), queue_.end(),
                [](const TaskItem& a, const TaskItem& b) {
                    if (a.priority != b.priority) {
                        return static_cast<uint8_t>(a.priority) <
                               static_cast<uint8_t>(b.priority);
                    }
                    return a.sequence < b.sequence;
                });
            fn = std::move(best_it->fn);
            queue_.erase(best_it);
        }
        if (fn) {
            fn();
        }
    }
}

NativeHttpClient::NativeHttpClient(AuthSessionStore& auth_store) : auth_store_(auth_store) {}
NativeHttpClient& NativeHttpClient::defaultInstance() {
    static NativeHttpClient inst(AuthSessionStore::instance());
    return inst;
}
SharedPriorityPool& NativeHttpClient::priorityPool() const {
    static SharedPriorityPool pool(2);
    return pool;
}
bool NativeHttpClient::hasActiveNetworkRoute() noexcept {
    return NativeTrafficController::instance().isOnline();
}
void NativeHttpClient::warmUpConnections() const {}
HttpResponse NativeHttpClient::get(const std::string&,
                                   const std::vector<std::pair<std::string, std::string>>&,
                                   int, int, bool, const CancelPredicate&, bool) const {
    return {};
}
HttpResponse NativeHttpClient::get(const std::string&,
                                   const std::vector<std::pair<std::string, std::string>>&,
                                   const HttpRequestOptions&) const {
    return {};
}
HttpResponse NativeHttpClient::post(const std::string&,
                                    const std::vector<uint8_t>&,
                                    const std::string&,
                                    const std::vector<std::pair<std::string, std::string>>&,
                                    int, int, bool, const CancelPredicate&, bool) const {
    return {};
}
HttpResponse NativeHttpClient::post(const std::string&,
                                    const std::vector<uint8_t>&,
                                    const std::string&,
                                    const std::vector<std::pair<std::string, std::string>>&,
                                    const HttpRequestOptions&) const {
    return {};
}
HttpRangeResult NativeHttpClient::streamByteRange(
    const std::string&,
    int64_t,
    size_t,
    const RangeChunkCallback&,
    const std::vector<std::pair<std::string, std::string>>&,
    const std::atomic<bool>*,
    const CancelPredicate&,
    int,
    int) const {
    HttpRangeResult res;
    res.status = NativeTrafficController::instance().isOnline()
        ? RangeFetchStatus::NetworkError
        : RangeFetchStatus::Offline;
    return res;
}

void TrafficPermit::complete(TransferOutcome) noexcept { release(); }
void TrafficPermit::release() noexcept {
    controller_ = nullptr;
    state_ = PermitLifecycleState::ReleasedSlot;
}

NativeTrafficController& NativeTrafficController::instance() {
    static NativeTrafficController inst([]() {
        return spotify::player::test::offlineMockController().online.load(
            std::memory_order_acquire);
    });
    return inst;
}
NativeTrafficController::NativeTrafficController() = default;
NativeTrafficController::NativeTrafficController(RouteProbeFn fn) : route_probe_fn_(std::move(fn)) {
    const bool online = route_probe_fn_ ? route_probe_fn_() : true;
    quality_.store(online ? NetworkQuality::Fast : NetworkQuality::Offline,
                   std::memory_order_release);
}
NativeTrafficController::~NativeTrafficController() {
    lifecycle_.store(ControllerLifecycle::ShuttingDown, std::memory_order_release);
    cv_.notify_all();
}
TrafficPermit NativeTrafficController::acquirePermit(RequestPriority prio,
                                                     OfflinePolicy offline_policy,
                                                     std::string,
                                                     const std::atomic<bool>* cancel_flag,
                                                     const CancelPredicate& cancel_pred) {
    auto is_canceled = [&]() {
        return (cancel_flag && cancel_flag->load(std::memory_order_acquire)) ||
               (cancel_pred && cancel_pred()) ||
               lifecycle_.load(std::memory_order_acquire) == ControllerLifecycle::ShuttingDown;
    };
    if (is_canceled()) {
        return {};
    }
    if (!isOnline()) {
        if (offline_policy == OfflinePolicy::FailFastOffline) {
            return {};
        }
        std::unique_lock<std::mutex> lock(mu_);
        while (!isOnline() && !is_canceled()) {
            cv_.wait_for(lock, std::chrono::milliseconds(15));
        }
    }
    if (is_canceled()) {
        return {};
    }
    return TrafficPermit(this, prio, std::chrono::steady_clock::now());
}
void NativeTrafficController::cancelByTagPrefix(std::string_view) noexcept {
    cv_.notify_all();
}
void NativeTrafficController::notifyAllWaiters() noexcept { cv_.notify_all(); }
int32_t NativeTrafficController::addEventListener(EventListener listener) {
    std::lock_guard<std::mutex> lock(mu_);
    const int32_t id = next_listener_id_++;
    event_listeners_.emplace_back(id, std::move(listener));
    return id;
}
void NativeTrafficController::removeEventListener(int32_t listener_id) {
    std::lock_guard<std::mutex> lock(mu_);
    event_listeners_.erase(
        std::remove_if(event_listeners_.begin(), event_listeners_.end(),
                       [listener_id](const auto& kv) { return kv.first == listener_id; }),
        event_listeners_.end());
}
RouteStatus NativeTrafficController::refreshRouteState() noexcept {
    const bool online = route_probe_fn_
        ? route_probe_fn_()
        : spotify::player::test::offlineMockController().online.load(std::memory_order_acquire);
    const NetworkQuality next_q = online ? NetworkQuality::Fast : NetworkQuality::Offline;
    std::vector<EventListener> listeners;
    {
        std::lock_guard<std::mutex> lock(mu_);
        quality_.store(next_q, std::memory_order_release);
        for (const auto& kv : event_listeners_) {
            if (kv.second) listeners.push_back(kv.second);
        }
    }
    cv_.notify_all();
    for (const auto& cb : listeners) {
        cb();
    }
    return online ? RouteStatus::Online : RouteStatus::Offline;
}
}  // namespace network

namespace content_delivery {
struct HeadFileManager::InstanceCore {};
HeadFileManager::HeadFileManager(cache::DiskCache& disk_cache,
                                 network::AuthSessionStore& auth_store,
                                 network::NativeHttpClient& http_client,
                                 std::string head_cdn_base)
    : disk_cache_(disk_cache),
      auth_store_(auth_store),
      http_client_(http_client),
      head_cdn_base_(std::move(head_cdn_base)),
      core_(std::make_shared<InstanceCore>()) {}
HeadFileManager::~HeadFileManager() = default;
void HeadFileManager::wakeAllWaiters() {}

bool HeadFileManager::streamHeadFile(network::NativeHttpClient&,
                                     const std::string& file_id_hex,
                                     const std::string& target_path,
                                     network::AcquisitionIntent,
                                     const network::CancelPredicate& cancel_pred,
                                     cache::DiskCache* disk_cache) {
    if (cancel_pred && cancel_pred()) {
        return false;
    }
    std::function<bool(const std::string&, const std::string&, const network::CancelPredicate&)> fn;
    {
        auto& c = spotify::player::test::offlineMockController();
        std::lock_guard<std::mutex> lock(c.mu);
        fn = c.on_stream_head;
    }
    bool ok = false;
    if (fn) {
        ok = fn(file_id_hex, target_path, cancel_pred);
    } else if (network::NativeTrafficController::instance().isOnline() && !target_path.empty()) {
        const size_t slash = target_path.find_last_of('/');
        if (slash != std::string::npos) {
            const std::string parent = target_path.substr(0, slash);
            if (!parent.empty()) {
                ::mkdir(parent.c_str(), 0755);
            }
        }
        const int fd = ::open(target_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) {
            std::vector<uint8_t> head_bytes(1024, 0x4F);
            const ssize_t n = ::write(fd, head_bytes.data(), head_bytes.size());
            ::close(fd);
            ok = (n == static_cast<ssize_t>(head_bytes.size()));
        }
    }
#if defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)
    if (ok && disk_cache != nullptr) {
        disk_cache->onHeadStored(file_id_hex);
    }
#else
    (void)disk_cache;
#endif
    return ok;
}

std::string HeadFileManager::lookupCachedHeadFile(const std::string& file_id_hex) const {
#if defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)
    return disk_cache_.lookupValidHead(file_id_hex);
#else
    (void)file_id_hex;
    return {};
#endif
}

std::string HeadFileManager::acquireHeadFile(const std::string& file_id_hex,
                                             const network::CancelPredicate& cancel_pred) {
    std::string cached = lookupCachedHeadFile(file_id_hex);
    if (!cached.empty()) {
        return cached;
    }
    std::function<std::string(const std::string&, const network::CancelPredicate&)> fn;
    {
        auto& c = spotify::player::test::offlineMockController();
        std::lock_guard<std::mutex> lock(c.mu);
        fn = c.on_acquire_head;
    }
    if (fn) {
        return fn(file_id_hex, cancel_pred);
    }
#if defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)
    const std::string path = disk_cache_.resolveHeadPath(file_id_hex);
    if (!path.empty() &&
        streamHeadFile(http_client_,
                       file_id_hex,
                       path,
                       network::AcquisitionIntent::InteractivePlayback,
                       cancel_pred,
                       &disk_cache_)) {
        return disk_cache_.lookupValidHead(file_id_hex);
    }
#endif
    return {};
}

void HeadFileManager::prefetchHeadAsync(const std::string&) {}

std::string HeadFileManager::currentCacheDir() const {
    return auth_store_.snapshot().cache_dir;
}
}  // namespace content_delivery

namespace drm {
namespace {
std::string makeKeyCacheKey(const std::string& raw) {
    std::string out;
    out.reserve(raw.size());
    for (char ch : raw) {
        const unsigned char u = static_cast<unsigned char>(ch);
        if (std::isxdigit(u)) {
            out.push_back(static_cast<char>(std::tolower(u)));
        }
    }
    return out;
}
}  // namespace

AndroidPlayPlayAuthProvider::AndroidPlayPlayAuthProvider(network::NativeHttpClient& http_client,
                                                         network::AuthSessionStore& auth_store)
    : http_client_(http_client), auth_store_(auth_store) {}
AndroidPlayPlayAuthProvider::~AndroidPlayPlayAuthProvider() = default;

PlayPlayLicenseClient::PlayPlayLicenseClient(network::NativeHttpClient& http_client,
                                             cache::DiskCache& disk_cache,
                                             AndroidPlayPlayAuthProvider& android_auth)
    : http_client_(http_client), disk_cache_(disk_cache), android_auth_(android_auth) {}

std::optional<crypto::keymachine::Payload16> PlayPlayLicenseClient::tryGetCachedPayload(
    const std::string& file_id_hex) {
    const std::string canonical = makeKeyCacheKey(file_id_hex);
    if (canonical.empty()) return std::nullopt;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = ram_cache_.find(canonical);
        if (it != ram_cache_.end()) {
            return it->second;
        }
    }
#if defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)
    crypto::keymachine::Payload16 f1{};
    if (disk_cache_.readPlayPlayKey(canonical, f1)) {
        std::lock_guard<std::mutex> lock(mutex_);
        ram_cache_[canonical] = f1;
        return f1;
    }
#endif
    return std::nullopt;
}

PlayPlayResult PlayPlayLicenseClient::acquireObfuscatedKey(
    const std::string& file_id_hex,
    network::AcquisitionIntent intent,
    const network::CancelPredicate& cancel_pred) {
    const std::string canonical = makeKeyCacheKey(file_id_hex);
    if (const auto cached = tryGetCachedPayload(canonical); cached.has_value()) {
        PlayPlayResult r;
        r.status = PlayPlayStatus::Resolved;
        r.obfuscated_key = *cached;
        r.http_status = 200;
        return r;
    }
    std::function<PlayPlayResult(const std::string&, network::AcquisitionIntent)> fn;
    {
        auto& c = spotify::player::test::offlineMockController();
        std::lock_guard<std::mutex> lock(c.mu);
        fn = c.on_playplay;
    }
    PlayPlayResult out;
    if (fn) {
        out = fn(canonical, intent);
    } else {
        auto permit = network::NativeTrafficController::instance().acquirePermit(
            network::RequestPriority::P1_PlaybackSetup,
            intent == network::AcquisitionIntent::BackgroundPrefetch
                ? network::OfflinePolicy::FailFastOffline
                : network::OfflinePolicy::WaitForOnline,
            "playplay:" + canonical,
            nullptr,
            cancel_pred);
        if (!permit) {
            out.status = (cancel_pred && cancel_pred())
                ? PlayPlayStatus::Canceled
                : PlayPlayStatus::Failed;
            return out;
        }
        out.status = PlayPlayStatus::Resolved;
        out.http_status = 200;
        for (size_t i = 0; i < out.obfuscated_key.size(); ++i) {
            out.obfuscated_key[i] = static_cast<uint8_t>((i + 1) * 7U);
        }
    }
    if (out.isResolved()) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            ram_cache_[canonical] = out.obfuscated_key;
        }
#if defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)
        disk_cache_.writePlayPlayKey(canonical, out.obfuscated_key);
#endif
    }
    return out;
}

void PlayPlayLicenseClient::clearUserState() {
    std::lock_guard<std::mutex> lock(mutex_);
    ram_cache_.clear();
}
}  // namespace drm

namespace content_delivery {
StorageResolveClient::StorageResolveClient(network::NativeHttpClient& http_client,
                                           std::vector<std::string> base_urls)
    : http_client_(http_client), base_urls_(std::move(base_urls)) {}

StorageResolveResult StorageResolveClient::tryGetCached(int32_t format_code,
                                                        const std::string& file_id_hex) {
    const std::string key = std::to_string(format_code) + ":" + file_id_hex;
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = cache_.find(key);
    if (it != cache_.end() && std::chrono::steady_clock::now() < it->second.expires_at) {
        StorageResolveResult res;
        res.status = StorageResolveStatus::Resolved;
        res.cdn_urls = it->second.cdn_urls;
        res.http_status = 200;
        return res;
    }
    return {};
}

void StorageResolveClient::invalidate(int32_t format_code, const std::string& file_id_hex) {
    const std::string key = std::to_string(format_code) + ":" + file_id_hex;
    std::lock_guard<std::mutex> lock(mutex_);
    cache_.erase(key);
}

StorageResolveResult StorageResolveClient::resolveAudioFile(int32_t format_code,
                                                            const std::string& file_id_hex,
                                                            network::AcquisitionIntent intent,
                                                            const network::CancelPredicate& cancel_pred,
                                                            bool force_refresh) {
    if (force_refresh) {
        invalidate(format_code, file_id_hex);
    } else {
        auto cached = tryGetCached(format_code, file_id_hex);
        if (cached.isResolved()) {
            return cached;
        }
    }
    std::function<StorageResolveResult(int32_t, const std::string&, network::AcquisitionIntent, bool)> fn;
    {
        auto& c = spotify::player::test::offlineMockController();
        std::lock_guard<std::mutex> lock(c.mu);
        fn = c.on_storage_resolve;
    }
    StorageResolveResult out;
    if (fn) {
        out = fn(format_code, file_id_hex, intent, force_refresh);
    } else {
        auto permit = network::NativeTrafficController::instance().acquirePermit(
            intent == network::AcquisitionIntent::BackgroundPrefetch
                ? network::RequestPriority::P3_BackgroundBatch
                : network::RequestPriority::P1_PlaybackSetup,
            intent == network::AcquisitionIntent::BackgroundPrefetch
                ? network::OfflinePolicy::FailFastOffline
                : network::OfflinePolicy::WaitForOnline,
            "storage:" + file_id_hex,
            nullptr,
            cancel_pred);
        if (!permit) {
            out.status = (cancel_pred && cancel_pred())
                ? StorageResolveStatus::Canceled
                : StorageResolveStatus::Offline;
            return out;
        }
        out.status = StorageResolveStatus::Resolved;
        out.http_status = 200;
        out.cdn_urls = {"https://mock-cdn.local/" + file_id_hex};
    }
    if (out.isResolved()) {
        const std::string key = std::to_string(format_code) + ":" + file_id_hex;
        std::lock_guard<std::mutex> lock(mutex_);
        cache_[key] = CachedEntry{
            out.cdn_urls,
            std::chrono::steady_clock::now() + std::chrono::minutes(10),
        };
    }
    return out;
}

void StorageResolveClient::clearCache() {
    std::lock_guard<std::mutex> lock(mutex_);
    cache_.clear();
}
}  // namespace content_delivery

#if !defined(MUSIFY_OFFLINE_ENGINE_HOST_TEST)
namespace streamer {
struct FileStreamerImpl::TaskTracker {};

FileStreamerImpl::FileStreamerImpl(content_delivery::HeadFileManager& head_manager,
                                   content_delivery::StorageResolveClient& storage_resolve,
                                   drm::PlayPlayLicenseClient& playplay_client,
                                   network::AuthSessionStore& auth_store,
                                   std::shared_ptr<IAudioQualityPolicy> quality_policy)
    : head_manager_(head_manager),
      storage_resolve_(storage_resolve),
      playplay_client_(playplay_client),
      auth_store_(auth_store),
      quality_policy_(std::move(quality_policy)),
      task_tracker_(std::make_shared<TaskTracker>()) {
    (void)streamerController(this);
}

FileStreamerImpl::~FileStreamerImpl() {
    unregisterStreamerController(this);
}

void FileStreamerImpl::setQualityPolicy(std::shared_ptr<IAudioQualityPolicy> policy) {
    std::lock_guard<std::mutex> lock(policy_mutex_);
    quality_policy_ = std::move(policy);
}

std::shared_ptr<IAudioQualityPolicy> FileStreamerImpl::qualityPolicy() const {
    std::lock_guard<std::mutex> lock(policy_mutex_);
    return quality_policy_;
}

ActiveQualityTelemetry FileStreamerImpl::activeQualityTelemetry() const {
    std::lock_guard<std::mutex> lock(telemetry_mutex_);
    return telemetry_;
}

void FileStreamerImpl::recordActiveStreamQuality(int32_t format_code,
                                                 bool from_disk_cache,
                                                 bool is_local_file) const {
    std::lock_guard<std::mutex> lock(telemetry_mutex_);
    telemetry_.active_format_code = format_code;
    telemetry_.from_disk_cache = from_disk_cache;
    telemetry_.is_local_file = is_local_file;
}

ResolvedQualityPlan FileStreamerImpl::planOggCandidatesForSession(
    const std::vector<metadata::AudioFileDescriptor>& files) const {
    ResolvedQualityPlan plan;
    plan.ordered_candidates = orderOggCandidatesForSession(files);
    return plan;
}

bool FileStreamerImpl::hasCachedOfflinePlayableStream(const metadata::TrackInfo& info) const {
    return hasCachedFullTrackStream(info);
}

std::vector<metadata::AudioFileDescriptor> FileStreamerImpl::orderOggCandidates(
    const std::vector<metadata::AudioFileDescriptor>& files) {
    return files;
}

std::vector<metadata::AudioFileDescriptor> FileStreamerImpl::orderOggCandidatesForSession(
    const std::vector<metadata::AudioFileDescriptor>& files) const {
    return files;
}

std::string FileStreamerImpl::lookupCachedHeadFile(const std::string& ogg_file_id_hex) const {
    auto& c = streamerController(this);
    c.lookup_cached_head_calls.fetch_add(1, std::memory_order_relaxed);
    std::function<std::string(const std::string&)> fn;
    {
        std::lock_guard<std::mutex> lock(c.mu);
        fn = c.on_lookup_cached_head;
    }
    return fn ? fn(ogg_file_id_hex) : std::string();
}

std::string FileStreamerImpl::acquireHeadFile(const std::string& ogg_file_id_hex,
                                              const network::CancelPredicate& cancel_pred) {
    auto& c = streamerController(this);
    c.acquire_head_calls.fetch_add(1, std::memory_order_relaxed);
    std::function<std::string(const std::string&, const network::CancelPredicate&)> fn;
    {
        std::lock_guard<std::mutex> lock(c.mu);
        fn = c.on_acquire_head;
    }
    return fn ? fn(ogg_file_id_hex, cancel_pred) : ("/tmp/head_" + ogg_file_id_hex + ".ogg");
}

void FileStreamerImpl::prefetchTrackHead(const metadata::TrackInfo&) {
    streamerController(this).prefetch_head_calls.fetch_add(1, std::memory_order_relaxed);
}

bool FileStreamerImpl::hasCachedFullTrackStream(const metadata::TrackInfo&) const {
    return streamerController(this).has_cached_full_stream.load(std::memory_order_acquire);
}

ResolvedFullStream FileStreamerImpl::resolveOggStreamForFile(int32_t format_code,
                                                             const std::string& file_id_hex,
                                                             const network::CancelPredicate& cancel_pred,
                                                             network::AcquisitionIntent intent) {
    auto& c = streamerController(this);
    c.resolve_ogg_calls.fetch_add(1, std::memory_order_relaxed);
    std::function<ResolvedFullStream(int32_t, const std::string&, const network::CancelPredicate&, network::AcquisitionIntent)> fn;
    {
        std::lock_guard<std::mutex> lock(c.mu);
        c.resolved_formats.push_back(format_code);
        fn = c.on_resolve_ogg;
    }
    if (fn) {
        return fn(format_code, file_id_hex, cancel_pred, intent);
    }
    ResolvedFullStream out;
    out.format_code = format_code;
    out.file_id_hex = file_id_hex;
    out.cdn_urls = {"https://cdn.example/" + file_id_hex};
    out.cdn_url = out.cdn_urls.front();
    out.encryption_scheme = StreamEncryptionScheme::PlayPlayAesCtr;
    out.status = StreamResolutionStatus::Ok;
    return out;
}

ResolvedFullStream FileStreamerImpl::refreshOggStreamUrls(int32_t format_code,
                                                          const std::string& file_id_hex,
                                                          const network::CancelPredicate& cancel_pred) {
    auto& c = streamerController(this);
    c.refresh_ogg_calls.fetch_add(1, std::memory_order_relaxed);
    std::function<ResolvedFullStream(int32_t, const std::string&, const network::CancelPredicate&)> fn;
    {
        std::lock_guard<std::mutex> lock(c.mu);
        c.refreshed_file_ids.push_back(file_id_hex);
        fn = c.on_refresh_ogg;
    }
    if (fn) {
        return fn(format_code, file_id_hex, cancel_pred);
    }
    ResolvedFullStream out;
    out.format_code = format_code;
    out.file_id_hex = file_id_hex;
    out.cdn_urls = {"https://cdn-refreshed.example/" + file_id_hex};
    out.cdn_url = out.cdn_urls.front();
    out.status = StreamResolutionStatus::Ok;
    return out;
}

std::optional<ResolvedFullStream> FileStreamerImpl::resolveFullTrackStream(
    const metadata::TrackInfo&, const network::CancelPredicate&, network::AcquisitionIntent) {
    return std::nullopt;
}

int32_t FileStreamerImpl::getTrackPlayability(
    const metadata::TrackInfoProvider&, const std::string&) const {
    return 0;
}
}  // namespace streamer
#endif

}  // namespace spotify
