#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

namespace spotify::crypto {

inline constexpr std::size_t kAesKeySize = 16;
inline constexpr std::size_t kCipherBlockSize = 16;

using AesKey = std::array<std::uint8_t, kAesKeySize>;
using CipherBlock = std::array<std::uint8_t, kCipherBlockSize>;

/// Fixed initial 128-bit AES-CTR counter fused into the track cipher.
inline constexpr CipherBlock kInitialCounter = {
    0x72, 0xe0, 0x67, 0xfb, 0xdd, 0xcb, 0xcf, 0x77,
    0xeb, 0xe8, 0xbc, 0x64, 0x3f, 0x63, 0x0d, 0x93,
};

/// Standard AES-128-CTR stream cipher seeded with `kInitialCounter`.
class Aes128Ctr {
public:
    explicit Aes128Ctr(const AesKey& key) noexcept;
    ~Aes128Ctr() noexcept;

    void wipe() noexcept;

    void reset() noexcept;
    void seekBlock(std::uint64_t block_index) noexcept;
    void seekByte(std::uint64_t byte_offset) noexcept;

    [[nodiscard]] CipherBlock keystreamBlock() const noexcept;
    [[nodiscard]] CipherBlock keystreamBlockAt(std::uint64_t block_index) const noexcept;
    void advanceCounter() noexcept;
    [[nodiscard]] CipherBlock nextKeystreamBlock() noexcept;

    void decrypt(const std::uint8_t* input,
                 std::size_t size,
                 std::uint8_t* output) noexcept;

    void decryptAt(std::uint64_t raw_byte_offset,
                   const std::uint8_t* input,
                   std::size_t size,
                   std::uint8_t* output) const noexcept;

    static void decryptBuffer(const AesKey& key,
                              const std::uint8_t* input,
                              std::size_t size,
                              std::uint8_t* output) noexcept;

private:
    std::array<std::uint32_t, 44> round_keys_{};
    CipherBlock counter_{kInitialCounter};
    CipherBlock keystream_{};
    std::size_t keystream_offset_{kCipherBlockSize};
};

}  // namespace spotify::crypto
