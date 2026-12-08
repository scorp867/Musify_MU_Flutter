#include "AudioEngine.h"
#include "mock_hooks.h"

#include "cache/DiskCache.h"
#include "content_delivery/HeadFileManager.h"
#include "content_delivery/StorageResolveClient.h"
#include "drm/AndroidPlayPlayAuthProvider.h"
#include "drm/PlayPlayLicenseClient.h"
#include "network/AuthSessionStore.h"
#include "network/HttpRangeStreamCache.h"
#include "network/NativeHttpClient.h"
#include "network/NativeTrafficController.h"
#include "streamer/FileStreamerImpl.h"

#include <algorithm>
#include <memory>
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

namespace network {
AuthSessionStore& AuthSessionStore::instance() {
    static AuthSessionStore inst;
    return inst;
}
AuthCredentials AuthSessionStore::snapshot() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return creds_;
}

NativeHttpClient::NativeHttpClient(AuthSessionStore& auth_store) : auth_store_(auth_store) {}
NativeHttpClient& NativeHttpClient::defaultInstance() {
    static NativeHttpClient inst(AuthSessionStore::instance());
    return inst;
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

void TrafficPermit::complete(TransferOutcome) noexcept { release(); }
void TrafficPermit::release() noexcept {
    controller_ = nullptr;
    state_ = PermitLifecycleState::ReleasedSlot;
}

NativeTrafficController& NativeTrafficController::instance() {
    static NativeTrafficController inst([]() { return true; });
    return inst;
}
NativeTrafficController::NativeTrafficController() = default;
NativeTrafficController::NativeTrafficController(RouteProbeFn fn) : route_probe_fn_(std::move(fn)) {
    quality_.store(NetworkQuality::Fast, std::memory_order_release);
}
NativeTrafficController::~NativeTrafficController() = default;
TrafficPermit NativeTrafficController::acquirePermit(RequestPriority prio,
                                                     OfflinePolicy,
                                                     std::string,
                                                     const std::atomic<bool>*,
                                                     const CancelPredicate&) {
    return TrafficPermit(this, prio, std::chrono::steady_clock::now());
}
void NativeTrafficController::cancelByTagPrefix(std::string_view) noexcept {}
void NativeTrafficController::notifyAllWaiters() noexcept { cv_.notify_all(); }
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
}  // namespace content_delivery

namespace drm {
AndroidPlayPlayAuthProvider::AndroidPlayPlayAuthProvider(network::NativeHttpClient& http_client,
                                                         network::AuthSessionStore& auth_store)
    : http_client_(http_client), auth_store_(auth_store) {}
AndroidPlayPlayAuthProvider::~AndroidPlayPlayAuthProvider() = default;

PlayPlayLicenseClient::PlayPlayLicenseClient(network::NativeHttpClient& http_client,
                                             cache::DiskCache& disk_cache,
                                             AndroidPlayPlayAuthProvider& android_auth)
    : http_client_(http_client), disk_cache_(disk_cache), android_auth_(android_auth) {}
}  // namespace drm

namespace content_delivery {
StorageResolveClient::StorageResolveClient(network::NativeHttpClient& http_client,
                                           std::vector<std::string> base_urls)
    : http_client_(http_client), base_urls_(std::move(base_urls)) {}
}  // namespace content_delivery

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
}  // namespace streamer

}  // namespace spotify
