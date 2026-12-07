#pragma once

#include <cstdint>

#include "Types.h"

namespace spotify::crypto::keymachine {

std::uint32_t roundMix(Block16& block) noexcept;
std::uint32_t mix161(Block16& block) noexcept;
std::uint32_t mix8(Block16& block) noexcept;
std::uint32_t mix80(Block16& block) noexcept;

}  // namespace spotify::crypto::keymachine
