#pragma once

#include <cstdint>

#include "Types.h"

namespace spotify::crypto::keymachine {

using LeafOpFn = std::uint32_t (*)(Block16&) noexcept;

[[nodiscard]] LeafOpFn leafOperatorFor(OpIndex op) noexcept;

}  // namespace spotify::crypto::keymachine
