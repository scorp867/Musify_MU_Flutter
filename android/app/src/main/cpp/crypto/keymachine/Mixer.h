#pragma once

#include <cstdint>

#include "Types.h"

namespace spotify::crypto::keymachine {

struct Seed {
    Block16 block{};
    std::uint32_t accumulator = 0;
    OpIndex first_op = 0;
};

[[nodiscard]] Seed deriveSeed(const Payload16& payload) noexcept;
[[nodiscard]] OpIndex selectOp(std::uint32_t selector) noexcept;

}  // namespace spotify::crypto::keymachine
