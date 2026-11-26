#pragma once

#include "../network/AuthSessionStore.h"
#include "../network/NativeHttpClient.h"
#include "../network/NativeTrafficController.h"

#include <media/NdkMediaDrm.h>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <list>
#include <mutex>
#include <string>
#include <vector>

namespace spotify::drm {

enum class MediaType : uint8_t {
    Audio = 0,
    Video = 1,
};

struct WidevineLicenseContext {
    std::string license_url;
    std::string auth_header;
};

/// Pure C++ Widevine DRM manager and license client powered by Android NDK `AMediaDrm`
/// (`libmediandk.so`), `NativeHttpClient`, and `NativeTrafficController` (`P1_PlaybackSetup`).
///
/// Responsibilities:
/// - Resolves and caches Spotify Widevine Keymaster URLs (`/melody/v1/license_url`).
/// - Manages the hardware `AMediaDrm` instance and a 6-session LRU pool across track switches.
/// - Serves warm cached `AMediaDrm` sessions in 0ms while offline without touching the network.
/// - Parks uncached license/provisioning POST requests in `NativeTrafficController` (`P1_PlaybackSetup`,
///   `WaitForOnline`) when offline, releasing `drm_mutex_` during network waits so concurrent
///   tracks never block on a stalled session.
class WidevineLicenseClient {
public:
    WidevineLicenseClient(network::AuthSessionStore& auth_store,
                          network::NativeHttpClient& http_client);
    ~WidevineLicenseClient();

    WidevineLicenseClient(const WidevineLicenseClient&) = delete;
    WidevineLicenseClient& operator=(const WidevineLicenseClient&) = delete;

    static WidevineLicenseClient& defaultInstance();

    [[nodiscard]] WidevineLicenseContext resolveLicenseContext(
        MediaType media_type = MediaType::Audio);

    /// Returns true in 0ms if a live `AMediaDrm` session for `pssh_bytes` is already warm in the LRU pool.
    [[nodiscard]] bool hasWarmSession(const std::vector<uint8_t>& pssh_bytes);

    /// Opens or reuses a hardware Widevine `AMediaDrm` session for the given PSSH box,
    /// performing provisioning and license key exchange over C++ `NativeHttpClient` if needed.
    /// When offline and not in the LRU cache, waits in `NativeTrafficController` (`P1_PlaybackSetup`,
    /// `WaitForOnline`) until connectivity returns or `cancel_pred` fires.
    [[nodiscard]] std::vector<uint8_t> acquireStreamingSession(
        const std::vector<uint8_t>& pssh_bytes,
        const std::string& license_url,
        const std::string& auth_header,
        int max_retries = 3,
        const network::CancelPredicate& cancel_pred = nullptr,
        MediaType media_type = MediaType::Audio,
        int32_t* out_http_status = nullptr);

    /// Explicitly closes a specific `AMediaDrm` session and removes it from the LRU cache.
    void closeSession(const std::vector<uint8_t>& session_id);

    /// Closes all cached `AMediaDrm` sessions.
    void closeAllSessions();

    /// Evicts all cached `AMediaDrm` sessions, clears cached license endpoint URL,
    /// and cancels pending DRM setup permits on logout or user switch without
    /// destroying the underlying `AMediaDrm` handle.
    void clearUserState();

    /// Executes a binary Widevine license challenge POST using the native C++ HTTP/2 client.
    [[nodiscard]] network::HttpResponse executeLicensePost(
        const std::string& license_url,
        const std::string& auth_header,
        const std::vector<uint8_t>& challenge,
        MediaType media_type = MediaType::Audio) const;

    /// Executes a Widevine CDM device provisioning POST using the native C++ HTTP client.
    [[nodiscard]] network::HttpResponse executeProvisioningPost(
        const std::string& provisioning_url,
        const std::vector<uint8_t>& request_data) const;

private:
    struct CachedSessionEntry {
        std::string cache_key;
        std::vector<uint8_t> session_id;
    };

    static constexpr size_t kMaxConcurrentSessions = 6;

    std::string resolveLicenseUrl(MediaType media_type = MediaType::Audio);
    bool ensureMediaDrmLocked();
    bool handleProvisioningLocked(const network::CancelPredicate& cancel_pred = nullptr);
    void evictAllSessionsLocked();
    void putCachedSessionLocked(const std::string& key, const std::vector<uint8_t>& session_id);
    static void closeRawSessionLocked(AMediaDrm* drm, const std::vector<uint8_t>& session_id) noexcept;

    network::AuthSessionStore& auth_store_;
    network::NativeHttpClient& http_client_;

    std::mutex mutex_;
    std::string cached_audio_url_;
    std::chrono::steady_clock::time_point audio_expires_at_{};
    std::string cached_video_url_;
    std::chrono::steady_clock::time_point video_expires_at_{};
    std::atomic<uint64_t> url_generation_{0};

    std::mutex drm_mutex_;
    AMediaDrm* media_drm_{nullptr};
    std::list<CachedSessionEntry> session_lru_;
    std::atomic<uint64_t> drm_generation_{0};
};

} // namespace spotify::drm
