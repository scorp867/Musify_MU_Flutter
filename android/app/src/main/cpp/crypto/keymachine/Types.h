#pragma once

#include <array>
#include <cstdint>
#include <string_view>

namespace spotify::crypto::keymachine {

/// 16-byte input payload (`f1` record) handed to the key-derivation pipeline.
using Payload16 = std::array<std::uint8_t, 16>;

/// Derived 16-byte AES-128 key.
using AesKey16 = std::array<std::uint8_t, 16>;

using OpIndex = std::uint16_t;

[[nodiscard]] inline std::uint32_t loadLe32(const std::uint8_t* p) noexcept {
    return static_cast<std::uint32_t>(p[0]) |
           (static_cast<std::uint32_t>(p[1]) << 8) |
           (static_cast<std::uint32_t>(p[2]) << 16) |
           (static_cast<std::uint32_t>(p[3]) << 24);
}

inline void storeLe64(std::uint8_t* p, std::uint64_t v) noexcept {
    for (unsigned i = 0; i < 8; ++i) {
        p[i] = static_cast<std::uint8_t>(v >> (8u * i));
    }
}

[[nodiscard]] constexpr std::uint32_t rotl32(std::uint32_t v, unsigned n) noexcept {
    n &= 31u;
    return n == 0 ? v : static_cast<std::uint32_t>((v << n) | (v >> (32u - n)));
}

[[nodiscard]] constexpr std::uint32_t rotr32(std::uint32_t v, unsigned n) noexcept {
    n &= 31u;
    return n == 0 ? v : static_cast<std::uint32_t>((v >> n) | (v << (32u - n)));
}

[[nodiscard]] constexpr std::uint64_t rotl64(std::uint64_t v, unsigned n) noexcept {
    n &= 63u;
    return n == 0 ? v : ((v << n) | (v >> (64u - n)));
}

[[nodiscard]] constexpr std::uint64_t rotr64(std::uint64_t v, unsigned n) noexcept {
    n &= 63u;
    return n == 0 ? v : ((v >> n) | (v << (64u - n)));
}

/// 128-bit state block operated on by key-derivation operators.
struct Block16 {
    std::array<std::uint32_t, 4> words{};

    std::uint32_t& operator[](std::size_t i) noexcept { return words[i]; }
    const std::uint32_t& operator[](std::size_t i) const noexcept { return words[i]; }
};

namespace detail {
[[nodiscard]] inline int hexDigit(char c) noexcept {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}
}  // namespace detail

[[nodiscard]] inline bool parsePayload(std::string_view hex, Payload16& out) noexcept {
    if (hex.size() != 2 * out.size()) return false;
    for (std::size_t i = 0; i < out.size(); ++i) {
        const int hi = detail::hexDigit(hex[2 * i]);
        const int lo = detail::hexDigit(hex[2 * i + 1]);
        if (hi < 0 || lo < 0) return false;
        out[i] = static_cast<std::uint8_t>((hi << 4) | lo);
    }
    return true;
}

}  // namespace spotify::crypto::keymachine
