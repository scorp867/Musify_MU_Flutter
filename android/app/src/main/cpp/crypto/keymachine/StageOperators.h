#pragma once

#include <cstdint>

#include "Types.h"

namespace spotify::crypto::keymachine {

std::uint32_t stageOp007(Block16& block) noexcept;
std::uint32_t stageOp031(Block16& block) noexcept;
std::uint32_t stageOp052(Block16& block) noexcept;
std::uint32_t stageOp103(Block16& block) noexcept;
std::uint32_t stageOp126(Block16& block) noexcept;
std::uint32_t stageOp136(Block16& block) noexcept;
std::uint32_t stageOp165(Block16& block) noexcept;
std::uint32_t stageOp169(Block16& block) noexcept;
std::uint32_t stageOp180(Block16& block) noexcept;
std::uint32_t stageOp204(Block16& block) noexcept;
std::uint32_t stageOp238(Block16& block) noexcept;
std::uint32_t stageOp243(Block16& block) noexcept;
std::uint32_t stageOp262(Block16& block) noexcept;
std::uint32_t stageOp266(Block16& block) noexcept;
std::uint32_t stageOp277(Block16& block) noexcept;

}  // namespace spotify::crypto::keymachine
