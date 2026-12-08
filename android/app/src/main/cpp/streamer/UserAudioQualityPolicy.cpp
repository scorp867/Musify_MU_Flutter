#include "UserAudioQualityPolicy.h"

#include <algorithm>
#include <array>
#include <cctype>

namespace spotify::streamer {
namespace {

bool equalsIgnoreCaseAscii(std::string_view a, std::string_view b) noexcept {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); ++i) {
        if (std::tolower(static_cast<unsigned char>(a[i])) !=
            std::tolower(static_cast<unsigned char>(b[i]))) {
            return false;
        }
    }
    return true;
}

bool startsWithIgnoreCaseAscii(std::string_view str, std::string_view prefix) noexcept {
    if (str.size() < prefix.size()) return false;
    return equalsIgnoreCaseAscii(str.substr(0, prefix.size()), prefix);
}

std::vector<int32_t> buildFormatPriorityOrder(StreamQualityTier effective_tier,
                                              bool premium_entitled,
                                              NetworkTransportKind transport,
                                              network::NetworkQuality net_quality,
                                              bool allow_auto_adjust) {
    // Only include 320 kbps when account is entitled (or as last-resort if nothing else exists).
    switch (effective_tier) {
        case StreamQualityTier::VeryHigh:
            if (premium_entitled) {
                if (allow_auto_adjust && net_quality == network::NetworkQuality::Slow) {
                    return {kOggVorbis160, kOggVorbis96, kOggVorbis320};
                }
                return {kOggVorbis320, kOggVorbis160, kOggVorbis96};
            }
            return {kOggVorbis160, kOggVorbis96};

        case StreamQualityTier::High:
            if (allow_auto_adjust && net_quality == network::NetworkQuality::Slow) {
                return {kOggVorbis96, kOggVorbis160};
            }
            return {kOggVorbis160, kOggVorbis96};

        case StreamQualityTier::Normal:
            return {kOggVorbis96, kOggVorbis160};

        case StreamQualityTier::Low:
            // Native PlayPlay Ogg decoder supports 96/160/320; prefer lowest bandwidth first.
            return {kOggVorbis96, kOggVorbis160};

        case StreamQualityTier::Auto: {
            if (net_quality == network::NetworkQuality::Slow) {
                return {kOggVorbis96, kOggVorbis160};
            }
            if (transport == NetworkTransportKind::Cellular) {
                if (net_quality == network::NetworkQuality::Fast) {
                    return {kOggVorbis160, kOggVorbis96};
                }
                return {kOggVorbis96, kOggVorbis160};
            }
            if (premium_entitled && net_quality == network::NetworkQuality::Fast) {
                return {kOggVorbis320, kOggVorbis160, kOggVorbis96};
            }
            return {kOggVorbis160, kOggVorbis96};
        }
    }
    return {kOggVorbis160, kOggVorbis96};
}

}  // namespace

UserAudioQualityPolicy::UserAudioQualityPolicy(AudioQualitySettings initial_settings)
    : settings_(initial_settings) {}

bool UserAudioQualityPolicy::isPremiumCatalogue(std::string_view catalogue) noexcept {
    if (catalogue.empty()) {
        return false;
    }
    return startsWithIgnoreCaseAscii(catalogue, "premium") ||
           equalsIgnoreCaseAscii(catalogue, "duo") ||
           equalsIgnoreCaseAscii(catalogue, "family") ||
           equalsIgnoreCaseAscii(catalogue, "student");
}

StreamQualityTier UserAudioQualityPolicy::formatCodeToQualityTier(int32_t format_code) noexcept {
    switch (format_code) {
        case kOggVorbis96:
            return StreamQualityTier::Normal;
        case kOggVorbis160:
            return StreamQualityTier::High;
        case kOggVorbis320:
            return StreamQualityTier::VeryHigh;
        default:
            return StreamQualityTier::Normal;
    }
}

uint32_t UserAudioQualityPolicy::formatCodeToBitrateLevelWire(int32_t format_code) noexcept {
    switch (format_code) {
        case kOggVorbis96:
            return 2U;  // BITRATE_LEVEL_NORMAL
        case kOggVorbis160:
            return 3U;  // BITRATE_LEVEL_HIGH
        case kOggVorbis320:
            return 4U;  // BITRATE_LEVEL_VERY_HIGH
        default:
            return 0U;  // BITRATE_LEVEL_UNKNOWN
    }
}

uint32_t UserAudioQualityPolicy::qualityTierToBitrateLevelWire(StreamQualityTier tier) noexcept {
    switch (tier) {
        case StreamQualityTier::Auto:
            return 3U;  // BITRATE_LEVEL_HIGH (nominal Auto baseline)
        case StreamQualityTier::Low:
            return 1U;  // BITRATE_LEVEL_LOW
        case StreamQualityTier::Normal:
            return 2U;  // BITRATE_LEVEL_NORMAL
        case StreamQualityTier::High:
            return 3U;  // BITRATE_LEVEL_HIGH
        case StreamQualityTier::VeryHigh:
            return 4U;  // BITRATE_LEVEL_VERY_HIGH
    }
    return 0U;
}

bool UserAudioQualityPolicy::isTierAllowedForCatalogue(
    StreamQualityTier tier,
    std::string_view catalogue) const noexcept {
    if (tier == StreamQualityTier::VeryHigh) {
        return isPremiumCatalogue(catalogue);
    }
    return true;
}

void UserAudioQualityPolicy::updateSettings(const AudioQualitySettings& settings) {
    std::lock_guard<std::mutex> lock(settings_mutex_);
    settings_ = settings;
}

AudioQualitySettings UserAudioQualityPolicy::settingsSnapshot() const {
    std::lock_guard<std::mutex> lock(settings_mutex_);
    return settings_;
}

void UserAudioQualityPolicy::updateTransport(NetworkTransportKind transport,
                                             bool offline_mode_active) {
    transport_.store(transport, std::memory_order_release);
    offline_mode_active_.store(offline_mode_active, std::memory_order_release);
}

NetworkTransportKind UserAudioQualityPolicy::transportSnapshot() const noexcept {
    return transport_.load(std::memory_order_acquire);
}

bool UserAudioQualityPolicy::offlineModeSnapshot() const noexcept {
    return offline_mode_active_.load(std::memory_order_acquire);
}

ResolvedQualityPlan UserAudioQualityPolicy::selectCandidates(
    const std::vector<metadata::AudioFileDescriptor>& files,
    const QualityPolicyContext& ctx) const {
    const AudioQualitySettings cfg = settingsSnapshot();
    const bool premium_entitled = isPremiumCatalogue(ctx.catalogue);

    const StreamQualityTier requested =
        (ctx.transport == NetworkTransportKind::Cellular)
            ? cfg.cellular_quality
            : cfg.wifi_quality;

    StreamQualityTier effective_target = requested;
    bool target_available = true;

    if (requested == StreamQualityTier::VeryHigh && !premium_entitled) {
        effective_target = StreamQualityTier::High;
        target_available = false;
    } else if (requested == StreamQualityTier::Auto) {
        if (ctx.network_quality == network::NetworkQuality::Slow) {
            effective_target = StreamQualityTier::Normal;
        } else if (ctx.transport == NetworkTransportKind::Cellular) {
            effective_target = (ctx.network_quality == network::NetworkQuality::Fast)
                                   ? StreamQualityTier::High
                                   : StreamQualityTier::Normal;
        } else {
            effective_target = (premium_entitled && ctx.network_quality == network::NetworkQuality::Fast)
                                   ? StreamQualityTier::VeryHigh
                                   : StreamQualityTier::High;
        }
    }

    std::vector<int32_t> priority_formats = buildFormatPriorityOrder(
        effective_target,
        premium_entitled,
        ctx.transport,
        ctx.network_quality,
        cfg.allow_auto_adjust);

    // Collect distinct Ogg Vorbis candidates matching priority order first.
    std::vector<metadata::AudioFileDescriptor> base;
    base.reserve(3);
    auto append_if_present = [&](int32_t fmt) {
        for (const auto& f : files) {
            if (f.format != fmt || f.file_id_hex.empty()) continue;
            const bool already_added = std::any_of(
                base.begin(), base.end(), [&](const metadata::AudioFileDescriptor& ex) {
                    return ex.format == f.format && ex.file_id_hex == f.file_id_hex;
                });
            if (!already_added) {
                base.push_back(f);
            }
        }
    };

    for (const int32_t fmt : priority_formats) {
        append_if_present(fmt);
    }

    // If a track lacks lower Ogg formats altogether, keep 320 kbps only as a fallback when no
    // non-restricted lower candidate was found.
    if (base.empty()) {
        constexpr std::array<int32_t, 3> kAnyOggFallback = {
            kOggVorbis160,
            kOggVorbis96,
            kOggVorbis320,
        };
        for (const int32_t fmt : kAnyOggFallback) {
            append_if_present(fmt);
        }
    }

    ResolvedQualityPlan plan;
    plan.requested_tier = requested;
    plan.effective_target_tier = effective_target;
    plan.target_available = target_available;
    plan.is_auto = (requested == StreamQualityTier::Auto);

    if (base.size() <= 1 ||
        (ctx.restricted_formats.empty() && ctx.unavailable_file_ids.empty())) {
        plan.ordered_candidates = std::move(base);
        return plan;
    }

    plan.ordered_candidates.reserve(base.size());
    for (const auto& cand : base) {
        if (ctx.restricted_formats.count(cand.format) == 0 &&
            ctx.unavailable_file_ids.count(cand.file_id_hex) == 0) {
            plan.ordered_candidates.push_back(cand);
        }
    }
    for (const auto& cand : base) {
        if (ctx.restricted_formats.count(cand.format) != 0 ||
            ctx.unavailable_file_ids.count(cand.file_id_hex) != 0) {
            plan.ordered_candidates.push_back(cand);
        }
    }
    return plan;
}

ResolvedQualityPlan UserAudioQualityPolicy::selectDownloadCandidates(
    const std::vector<metadata::AudioFileDescriptor>& files,
    std::string_view catalogue,
    std::optional<StreamQualityTier> override_tier) const {
    const AudioQualitySettings cfg = settingsSnapshot();
    const bool premium_entitled = isPremiumCatalogue(catalogue);
    const StreamQualityTier requested = override_tier.value_or(cfg.download_quality);

    StreamQualityTier effective_target = requested;
    bool target_available = true;
    if (requested == StreamQualityTier::Auto) {
        effective_target = StreamQualityTier::High;
    } else if (requested == StreamQualityTier::VeryHigh && !premium_entitled) {
        effective_target = StreamQualityTier::High;
        target_available = false;
    }

    std::vector<int32_t> priority_formats = buildFormatPriorityOrder(
        effective_target,
        premium_entitled,
        NetworkTransportKind::Wifi,
        network::NetworkQuality::Fast,
        /*allow_auto_adjust=*/false);

    std::vector<metadata::AudioFileDescriptor> base;
    base.reserve(3);
    auto append_if_present = [&](int32_t fmt) {
        for (const auto& f : files) {
            if (f.format != fmt || f.file_id_hex.empty()) continue;
            const bool already_added = std::any_of(
                base.begin(), base.end(), [&](const metadata::AudioFileDescriptor& ex) {
                    return ex.format == f.format && ex.file_id_hex == f.file_id_hex;
                });
            if (!already_added) {
                base.push_back(f);
            }
        }
    };

    for (const int32_t fmt : priority_formats) {
        append_if_present(fmt);
    }

    if (base.empty()) {
        constexpr std::array<int32_t, 3> kAnyOggFallback = {
            kOggVorbis160,
            kOggVorbis96,
            kOggVorbis320,
        };
        for (const int32_t fmt : kAnyOggFallback) {
            append_if_present(fmt);
        }
    }

    ResolvedQualityPlan plan;
    plan.requested_tier = requested;
    plan.effective_target_tier = effective_target;
    plan.target_available = target_available;
    plan.is_auto = (requested == StreamQualityTier::Auto);
    plan.ordered_candidates = std::move(base);
    return plan;
}

}  // namespace spotify::streamer
