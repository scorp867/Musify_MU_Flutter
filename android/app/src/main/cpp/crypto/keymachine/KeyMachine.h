#pragma once

#include "Types.h"

namespace spotify::crypto::keymachine {

/// Derives the version-specific 16-byte AES-128 key directly from the 16-byte `f1` payload.
[[nodiscard]] AesKey16 deriveAesKey(const Payload16& payload) noexcept;

}  // namespace spotify::crypto::keymachine
