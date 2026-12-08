#pragma once

#include "AndroidPlayPlayAuthProvider.h"
#include "../cache/DiskCache.h"
#include "../crypto/keymachine/Types.h"
#include "../network/NativeHttpClient.h"
#include "../network/NativeTrafficController.h"

#include <atomic>
#include <cstdint>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

namespace spotify::drm {

enum class PlayPlayStatus {
    Failed = 0,
    Resolved = 1,
    Restricted = 2,
    RateLimited = 3,
    Canceled = 4,
};

struct PlayPlayResult {
    PlayPlayStatus status{PlayPlayStatus::Failed};
    crypto::keymachine::Payload16 obfuscated_key{};
    int32_t http_status{0};

    [[nodiscard]] bool isResolved() const noexcept {
        return status == PlayPlayStatus::Resolved;
    }

    [[nodiscard]] bool isRestricted() const noexcept {
        return status == PlayPlayStatus::Restricted;
    }

    [[nodiscard]] bool isRateLimited() const noexcept {
        return status == PlayPlayStatus::RateLimited;
    }
};

/// Native PlayPlay key client (`POST /playplay/v1/key/<fileId>`).
///
/// Security & caching contract:
/// - Fetches the 16-byte obfuscated `f1` payload from Spotify spclient.
/// - Persists ONLY the obfuscated `f1` payload in RAM LRU and `DiskCache` (`keys/<fileId>.ppk`).
/// - Derived AES-128 track keys are never persisted to disk or shared outside the active cipher.
class PlayPlayLicenseClient {
public:
    PlayPlayLicenseClient(network::NativeHttpClient& http_client,
                          cache::DiskCache& disk_cache,
                          AndroidPlayPlayAuthProvider& android_auth);
    ~PlayPlayLicenseClient() = default;

    PlayPlayLicenseClient(const PlayPlayLicenseClient&) = delete;
    PlayPlayLicenseClient& operator=(const PlayPlayLicenseClient&) = delete;

    [[nodiscard]] static PlayPlayLicenseClient& defaultInstance();

    /// Serializes the PlayPlay protobuf request payload matching the fused keymachine version.
    [[nodiscard]] static std::vector<uint8_t> buildKeyRequestProtobuf(uint64_t timestamp_sec);

    /// Parses `PlayPlayLicenseResponse` protobuf (field 1 = 16-byte obfuscated key).
    [[nodiscard]] static bool parseKeyResponseProtobuf(
        const std::vector<uint8_t>& body,
        crypto::keymachine::Payload16& out_f1);

    /// Fast cache lookup checking RAM LRU then `DiskCache` Tier 3 (`*.ppk`).
    [[nodiscard]] std::optional<crypto::keymachine::Payload16> tryGetCachedPayload(
        const std::string& file_id_hex);

    /// Resolves the 16-byte obfuscated `f1` payload for `file_id_hex`, hitting network on cache miss.
    [[nodiscard]] PlayPlayResult acquireObfuscatedKey(
        const std::string& file_id_hex,
        network::AcquisitionIntent intent = network::AcquisitionIntent::InteractivePlayback,
        const network::CancelPredicate& cancel_pred = nullptr);

    /// Clears RAM key cache, invalidates in-flight generation, and cancels queued PlayPlay requests.
    void clearUserState();

private:
    static constexpr size_t kMaxRamEntries = 512;

    [[nodiscard]] static std::string normalizeHexFileId(const std::string& raw);
    void putRamCacheLocked(const std::string& canonical_id,
                           const crypto::keymachine::Payload16& f1);

    network::NativeHttpClient& http_client_;
    cache::DiskCache& disk_cache_;
    AndroidPlayPlayAuthProvider& android_auth_;

    mutable std::mutex mutex_;
    std::unordered_map<std::string, crypto::keymachine::Payload16> ram_cache_;
    std::atomic<uint64_t> generation_{1};
};

}  // namespace spotify::drm
