#pragma once

#include "../metadata/TrackInfoProvider.h"
#include "../network/NativeTrafficController.h"

#include <cstdint>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <unordered_set>
#include <vector>

namespace spotify::streamer {

constexpr int32_t kOggVorbis96 = 0;
constexpr int32_t kOggVorbis160 = 1;
constexpr int32_t kOggVorbis320 = 2;

enum class StreamQualityTier : uint8_t {
    Auto = 0,
    Low = 1,
    Normal = 2,
    High = 3,
    VeryHigh = 4,
};

enum class NetworkTransportKind : uint8_t {
    Unknown = 0,
    Wifi = 1,
    Cellular = 2,
    Ethernet = 3,
    Offline = 4,
};

struct AudioQualitySettings {
    StreamQualityTier wifi_quality{StreamQualityTier::Auto};
    StreamQualityTier cellular_quality{StreamQualityTier::Auto};
    bool allow_auto_adjust{true};
    bool background_complete_active_track{true};
    StreamQualityTier download_quality{StreamQualityTier::High};
    bool download_over_cellular{false};

    bool operator==(const AudioQualitySettings&) const noexcept = default;
};

struct QualityPolicyContext {
    std::string catalogue;
    NetworkTransportKind transport{NetworkTransportKind::Unknown};
    network::NetworkQuality network_quality{network::NetworkQuality::Fast};
    bool has_active_route{true};
    bool offline_mode_active{false};
    std::set<int32_t> restricted_formats;
    std::unordered_set<std::string> unavailable_file_ids;
};

struct ResolvedQualityPlan {
    std::vector<metadata::AudioFileDescriptor> ordered_candidates;
    StreamQualityTier requested_tier{StreamQualityTier::Auto};
    StreamQualityTier effective_target_tier{StreamQualityTier::High};
    bool target_available{true};
    bool is_auto{true};
};

[[nodiscard]] inline std::optional<StreamQualityTier> parseStreamQualityTier(int32_t raw) noexcept {
    switch (raw) {
        case 0: return StreamQualityTier::Auto;
        case 1: return StreamQualityTier::Low;
        case 2: return StreamQualityTier::Normal;
        case 3: return StreamQualityTier::High;
        case 4: return StreamQualityTier::VeryHigh;
        default: return std::nullopt;
    }
}

[[nodiscard]] inline std::optional<NetworkTransportKind> parseNetworkTransportKind(int32_t raw) noexcept {
    switch (raw) {
        case 0: return NetworkTransportKind::Unknown;
        case 1: return NetworkTransportKind::Wifi;
        case 2: return NetworkTransportKind::Cellular;
        case 3: return NetworkTransportKind::Ethernet;
        case 4: return NetworkTransportKind::Offline;
        default: return std::nullopt;
    }
}

class IAudioQualityPolicy {
public:
    virtual ~IAudioQualityPolicy() = default;

    [[nodiscard]] virtual ResolvedQualityPlan selectCandidates(
        const std::vector<metadata::AudioFileDescriptor>& files,
        const QualityPolicyContext& ctx) const = 0;

    [[nodiscard]] virtual ResolvedQualityPlan selectDownloadCandidates(
        const std::vector<metadata::AudioFileDescriptor>& files,
        std::string_view catalogue,
        std::optional<StreamQualityTier> override_tier = std::nullopt) const = 0;

    [[nodiscard]] virtual bool isTierAllowedForCatalogue(
        StreamQualityTier tier,
        std::string_view catalogue) const noexcept = 0;

    virtual void updateSettings(const AudioQualitySettings& settings) = 0;
    [[nodiscard]] virtual AudioQualitySettings settingsSnapshot() const = 0;

    virtual void updateTransport(NetworkTransportKind transport, bool offline_mode_active) = 0;
    [[nodiscard]] virtual NetworkTransportKind transportSnapshot() const noexcept = 0;
    [[nodiscard]] virtual bool offlineModeSnapshot() const noexcept = 0;
};

}  // namespace spotify::streamer
