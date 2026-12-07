#pragma once

#include <cstdint>

#include "Types.h"

namespace spotify::crypto::keymachine {

/// Applies operator `op` in place to `block` and returns the folded result word.
std::uint32_t applyOp(OpIndex op, Block16& block) noexcept;

/// Selects the operator for `seed`, runs it on a copy of `block`, and returns its result word.
[[nodiscard]] std::uint32_t dispatchSeed(std::uint32_t seed, Block16 block) noexcept;

/// Applies operator `op` to a copy of `block` and returns the mutated block.
[[nodiscard]] Block16 evalBlock(OpIndex op, Block16 block) noexcept;

}  // namespace spotify::crypto::keymachine
