#pragma once

#include "IAudioQualityPolicy.h"

#include <atomic>
#include <mutex>

namespace spotify::streamer {

/// Default production implementation of `IAudioQualityPolicy` driven by user settings
/// (Wi-Fi vs Cellular vs Download tiers), Spotify account entitlement (`premium` gate for Very High 320 kbps),
/// live `NetworkQuality` RTT state, and per-session HTTP 403/404 restrictions.
class UserAudioQualityPolicy final : public IAudioQualityPolicy {
public:
    explicit UserAudioQualityPolicy(AudioQualitySettings initial_settings = {});
    ~UserAudioQualityPolicy() override = default;

    UserAudioQualityPolicy(const UserAudioQualityPolicy&) = delete;
    UserAudioQualityPolicy& operator=(const UserAudioQualityPolicy&) = delete;

    [[nodiscard]] ResolvedQualityPlan selectCandidates(
        const std::vector<metadata::AudioFileDescriptor>& files,
        const QualityPolicyContext& ctx) const override;

    [[nodiscard]] ResolvedQualityPlan selectDownloadCandidates(
        const std::vector<metadata::AudioFileDescriptor>& files,
        std::string_view catalogue,
        std::optional<StreamQualityTier> override_tier = std::nullopt) const override;

    [[nodiscard]] bool isTierAllowedForCatalogue(
        StreamQualityTier tier,
        std::string_view catalogue) const noexcept override;

    void updateSettings(const AudioQualitySettings& settings) override;
    [[nodiscard]] AudioQualitySettings settingsSnapshot() const override;

    void updateTransport(NetworkTransportKind transport, bool offline_mode_active) override;
    [[nodiscard]] NetworkTransportKind transportSnapshot() const noexcept override;
    [[nodiscard]] bool offlineModeSnapshot() const noexcept override;

    /// Returns true if `catalogue` represents a Spotify Premium entitlement tier.
    [[nodiscard]] static bool isPremiumCatalogue(std::string_view catalogue) noexcept;

    /// Maps an Ogg container format code (`0/1/2`) to a canonical `StreamQualityTier`.
    [[nodiscard]] static StreamQualityTier formatCodeToQualityTier(int32_t format_code) noexcept;

    /// Maps an Ogg container format code (`0/1/2`) to a canonical Connect `BitrateLevel` wire int
    /// (`2=NORMAL`, `3=HIGH`, `4=VERY_HIGH`, `0=UNKNOWN`).
    [[nodiscard]] static uint32_t formatCodeToBitrateLevelWire(int32_t format_code) noexcept;

    /// Maps a `StreamQualityTier` to a canonical Connect `BitrateLevel` wire int.
    [[nodiscard]] static uint32_t qualityTierToBitrateLevelWire(StreamQualityTier tier) noexcept;

private:
    mutable std::mutex settings_mutex_;
    AudioQualitySettings settings_;
    std::atomic<NetworkTransportKind> transport_{NetworkTransportKind::Unknown};
    std::atomic<bool> offline_mode_active_{false};
};

}  // namespace spotify::streamer
