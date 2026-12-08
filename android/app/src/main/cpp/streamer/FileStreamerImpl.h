#pragma once

#include "../content_delivery/HeadFileManager.h"
#include "../content_delivery/StorageResolveClient.h"
#include "../crypto/keymachine/Types.h"
#include "../drm/PlayPlayLicenseClient.h"
#include "../metadata/TrackInfoProvider.h"
#include "../network/AuthSessionStore.h"
#include "../network/NativeTrafficController.h"

#include <cstdint>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <vector>

namespace spotify::streamer {

/// Encryption scheme of a resolved audio stream.
enum class StreamEncryptionScheme : uint8_t {
    Unencrypted = 0,
    PlayPlayAesCtr = 1,
};

struct ResolvedFullStream {
    std::string cdn_url;
    std::vector<std::string> cdn_urls;
    int32_t format_code{0};
    std::string file_id_hex;
    crypto::keymachine::Payload16 obfuscated_key{};
    StreamEncryptionScheme encryption_scheme{StreamEncryptionScheme::Unencrypted};
    bool restricted{false};
    bool rate_limited{false};

    [[nodiscard]] bool usesPlayPlay() const noexcept {
        return encryption_scheme == StreamEncryptionScheme::PlayPlayAesCtr;
    }

    [[nodiscard]] bool hasPlayableUrls() const noexcept {
        return !cdn_urls.empty();
    }
};

/// Coordinates Ogg Vorbis track selection, Chunk 0 head streaming, `/storage-resolve`,
/// and PlayPlay key resolution:
/// - Prefers Ogg Vorbis `320 -> 160 -> 96` uniformly for both Chunk 0 head and CDN body.
/// - Always resolves storage-resolve and PlayPlay using the exact same `(format, file_id_hex)`
///   selected for the head stream.
/// - Handles cleartext `pass_through_url` podcast episodes cleanly without PlayPlay.
class FileStreamerImpl {
public:
    FileStreamerImpl(content_delivery::HeadFileManager& head_manager,
                     content_delivery::StorageResolveClient& storage_resolve,
                     drm::PlayPlayLicenseClient& playplay_client,
                     network::AuthSessionStore& auth_store);
    ~FileStreamerImpl() = default;

    FileStreamerImpl(const FileStreamerImpl&) = delete;
    FileStreamerImpl& operator=(const FileStreamerImpl&) = delete;

    /// Returns all Ogg Vorbis files from `files` ordered strictly by `320 -> 160 -> 96`.
    [[nodiscard]] static std::vector<metadata::AudioFileDescriptor> orderOggCandidates(
        const std::vector<metadata::AudioFileDescriptor>& files);

    /// Returns Ogg candidates preferring non-restricted bitrates first (`320 -> 160 -> 96`)
    /// for the active `AuthSessionStore` generation while preserving restricted formats
    /// at the tail as fallback.
    [[nodiscard]] std::vector<metadata::AudioFileDescriptor> orderOggCandidatesForSession(
        const std::vector<metadata::AudioFileDescriptor>& files) const;

    /// Records that `format_code` was rejected as restricted by PlayPlay for the active session.
    void markFormatRestrictedForSession(int32_t format_code);

    /// Picks the highest-priority Ogg Vorbis descriptor (`320 -> 160 -> 96`), or `std::nullopt`.
    [[nodiscard]] static std::optional<metadata::AudioFileDescriptor> selectPrimaryOggFile(
        const std::vector<metadata::AudioFileDescriptor>& files);

    /// Picks the highest-priority Ogg Vorbis file ID (`320 -> 160 -> 96`), or empty string.
    [[nodiscard]] static std::string selectOggHeadFileId(
        const std::vector<metadata::AudioFileDescriptor>& files);

    /// Acquires (or streams first 4 KiB of) the Chunk 0 head file for `ogg_file_id_hex`.
    [[nodiscard]] std::string acquireHeadFile(const std::string& ogg_file_id_hex);

    /// Asynchronously prefetches the best Ogg Vorbis head file for an upcoming track.
    void prefetchTrackHead(const metadata::TrackInfo& info);

    /// Returns true if any Ogg candidate (or cached stream) has full-track blocks and
    /// its obfuscated PlayPlay key cached on disk for instant offline playback.
    [[nodiscard]] bool hasCachedFullTrackStream(const metadata::TrackInfo& info) const;

    /// Resolves signed CDN URLs and obfuscated PlayPlay `f1` payload IN PARALLEL for the exact
    /// `(format_code, file_id_hex)` used for the Ogg head.
    [[nodiscard]] ResolvedFullStream resolveOggStreamForFile(
        int32_t format_code,
        const std::string& file_id_hex,
        const network::CancelPredicate& cancel_pred = nullptr,
        network::AcquisitionIntent intent = network::AcquisitionIntent::InteractivePlayback);

    /// Resolves CDN URLs and PlayPlay key for the highest-available Ogg candidate (`320 -> 160 -> 96`),
    /// or `pass_through_url` for cleartext episodes.
    [[nodiscard]] std::optional<ResolvedFullStream> resolveFullTrackStream(
        const metadata::TrackInfo& info,
        const network::CancelPredicate& cancel_pred = nullptr,
        network::AcquisitionIntent intent = network::AcquisitionIntent::InteractivePlayback);

    [[nodiscard]] std::string currentCacheDir() const;

private:
    [[nodiscard]] std::optional<ResolvedFullStream> tryOfflineDiskCacheHit(
        int32_t format_code,
        const std::string& file_id_hex) const;

    content_delivery::HeadFileManager& head_manager_;
    content_delivery::StorageResolveClient& storage_resolve_;
    drm::PlayPlayLicenseClient& playplay_client_;
    network::AuthSessionStore& auth_store_;

    mutable std::mutex restricted_mutex_;
    uint64_t restricted_session_gen_{0};
    std::set<int32_t> restricted_formats_;
};

} // namespace spotify::streamer
