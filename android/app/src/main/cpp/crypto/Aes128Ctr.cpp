#include "Aes128Ctr.h"

#include <algorithm>

namespace spotify::crypto {
namespace {

inline constexpr std::array<std::uint8_t, 256> kSbox = {
    0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
    0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
    0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
    0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
    0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
    0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
    0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
    0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
    0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
    0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
    0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
    0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
    0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
    0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
    0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
    0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16,
};

inline constexpr std::array<std::uint8_t, 10> kRcon = {
    0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36,
};

constexpr std::uint8_t xtime(std::uint8_t x) noexcept {
    return static_cast<std::uint8_t>((x << 1) ^ (((x >> 7) & 1u) * 0x1bu));
}

constexpr std::array<std::uint32_t, 256> buildTe0() noexcept {
    std::array<std::uint32_t, 256> table{};
    for (std::size_t i = 0; i < 256; ++i) {
        const std::uint8_t s = kSbox[i];
        const std::uint8_t s2 = xtime(s);
        const std::uint8_t s3 = static_cast<std::uint8_t>(s2 ^ s);
        table[i] = (static_cast<std::uint32_t>(s2) << 24) |
                   (static_cast<std::uint32_t>(s) << 16) |
                   (static_cast<std::uint32_t>(s) << 8) |
                   static_cast<std::uint32_t>(s3);
    }
    return table;
}

inline constexpr std::array<std::uint32_t, 256> kTe0 = buildTe0();

constexpr std::uint32_t rotr32(std::uint32_t value, unsigned shift) noexcept {
    return (value >> shift) | (value << (32u - shift));
}

constexpr std::uint32_t loadBe32(const std::uint8_t* p) noexcept {
    return (static_cast<std::uint32_t>(p[0]) << 24) |
           (static_cast<std::uint32_t>(p[1]) << 16) |
           (static_cast<std::uint32_t>(p[2]) << 8) |
           static_cast<std::uint32_t>(p[3]);
}

constexpr void storeBe32(std::uint8_t* p, std::uint32_t v) noexcept {
    p[0] = static_cast<std::uint8_t>(v >> 24);
    p[1] = static_cast<std::uint8_t>(v >> 16);
    p[2] = static_cast<std::uint8_t>(v >> 8);
    p[3] = static_cast<std::uint8_t>(v);
}

constexpr std::uint32_t subWord(std::uint32_t w) noexcept {
    return (static_cast<std::uint32_t>(kSbox[(w >> 24) & 0xffu]) << 24) |
           (static_cast<std::uint32_t>(kSbox[(w >> 16) & 0xffu]) << 16) |
           (static_cast<std::uint32_t>(kSbox[(w >> 8) & 0xffu]) << 8) |
           static_cast<std::uint32_t>(kSbox[w & 0xffu]);
}

void expandKey(const AesKey& key, std::array<std::uint32_t, 44>& rk) noexcept {
    for (std::size_t i = 0; i < 4; ++i) {
        rk[i] = loadBe32(key.data() + (i * 4));
    }
    for (std::size_t round = 0; round < 10; ++round) {
        const std::uint32_t prev = rk[round * 4 + 3];
        const std::uint32_t rot = (prev << 8) | (prev >> 24);
        const std::uint32_t temp =
            subWord(rot) ^ (static_cast<std::uint32_t>(kRcon[round]) << 24);
        const std::size_t base = (round + 1) * 4;
        rk[base + 0] = rk[round * 4 + 0] ^ temp;
        rk[base + 1] = rk[round * 4 + 1] ^ rk[base + 0];
        rk[base + 2] = rk[round * 4 + 2] ^ rk[base + 1];
        rk[base + 3] = rk[round * 4 + 3] ^ rk[base + 2];
    }
}

std::uint32_t aesRoundWord(std::uint32_t c0,
                           std::uint32_t c1,
                           std::uint32_t c2,
                           std::uint32_t c3,
                           std::uint32_t rk) noexcept {
    return kTe0[(c0 >> 24) & 0xffu] ^
           rotr32(kTe0[(c1 >> 16) & 0xffu], 8) ^
           rotr32(kTe0[(c2 >> 8) & 0xffu], 16) ^
           rotr32(kTe0[c3 & 0xffu], 24) ^
           rk;
}

std::uint32_t aesLastRoundWord(std::uint32_t c0,
                               std::uint32_t c1,
                               std::uint32_t c2,
                               std::uint32_t c3,
                               std::uint32_t rk) noexcept {
    return ((static_cast<std::uint32_t>(kSbox[(c0 >> 24) & 0xffu]) << 24) |
            (static_cast<std::uint32_t>(kSbox[(c1 >> 16) & 0xffu]) << 16) |
            (static_cast<std::uint32_t>(kSbox[(c2 >> 8) & 0xffu]) << 8) |
            static_cast<std::uint32_t>(kSbox[c3 & 0xffu])) ^
           rk;
}

CipherBlock encryptBlock(const std::array<std::uint32_t, 44>& rk,
                         const CipherBlock& in) noexcept {
    std::uint32_t s0 = loadBe32(in.data() + 0) ^ rk[0];
    std::uint32_t s1 = loadBe32(in.data() + 4) ^ rk[1];
    std::uint32_t s2 = loadBe32(in.data() + 8) ^ rk[2];
    std::uint32_t s3 = loadBe32(in.data() + 12) ^ rk[3];

    for (std::size_t round = 1; round <= 9; ++round) {
        const std::size_t k = round * 4;
        const std::uint32_t t0 = aesRoundWord(s0, s1, s2, s3, rk[k + 0]);
        const std::uint32_t t1 = aesRoundWord(s1, s2, s3, s0, rk[k + 1]);
        const std::uint32_t t2 = aesRoundWord(s2, s3, s0, s1, rk[k + 2]);
        const std::uint32_t t3 = aesRoundWord(s3, s0, s1, s2, rk[k + 3]);
        s0 = t0;
        s1 = t1;
        s2 = t2;
        s3 = t3;
    }

    CipherBlock out{};
    storeBe32(out.data() + 0, aesLastRoundWord(s0, s1, s2, s3, rk[40]));
    storeBe32(out.data() + 4, aesLastRoundWord(s1, s2, s3, s0, rk[41]));
    storeBe32(out.data() + 8, aesLastRoundWord(s2, s3, s0, s1, rk[42]));
    storeBe32(out.data() + 12, aesLastRoundWord(s3, s0, s1, s2, rk[43]));
    return out;
}

CipherBlock counterAtBlock(std::uint64_t block_index) noexcept {
    CipherBlock ctr = kInitialCounter;
    std::uint64_t carry = block_index;
    for (std::size_t idx = kCipherBlockSize; idx > 0 && carry != 0; --idx) {
        const std::uint64_t sum =
            static_cast<std::uint64_t>(ctr[idx - 1]) + (carry & 0xffu);
        ctr[idx - 1] = static_cast<std::uint8_t>(sum & 0xffu);
        carry = (carry >> 8) + (sum >> 8);
    }
    return ctr;
}

void secureZero(void* ptr, std::size_t size) noexcept {
    volatile auto* p = static_cast<volatile std::uint8_t*>(ptr);
    for (std::size_t i = 0; i < size; ++i) {
        p[i] = 0;
    }
}

}  // namespace

Aes128Ctr::Aes128Ctr(const AesKey& key) noexcept {
    expandKey(key, round_keys_);
}

Aes128Ctr::~Aes128Ctr() noexcept {
    wipe();
}

void Aes128Ctr::wipe() noexcept {
    secureZero(round_keys_.data(), round_keys_.size() * sizeof(std::uint32_t));
    secureZero(counter_.data(), counter_.size());
    secureZero(keystream_.data(), keystream_.size());
    keystream_offset_ = kCipherBlockSize;
}

void Aes128Ctr::reset() noexcept {
    counter_ = kInitialCounter;
    keystream_offset_ = kCipherBlockSize;
}

void Aes128Ctr::seekBlock(std::uint64_t block_index) noexcept {
    counter_ = counterAtBlock(block_index);
    keystream_offset_ = kCipherBlockSize;
}

void Aes128Ctr::seekByte(std::uint64_t byte_offset) noexcept {
    seekBlock(byte_offset >> 4);
    const std::size_t sub_offset = static_cast<std::size_t>(byte_offset & 0x0fu);
    if (sub_offset != 0) {
        keystream_ = nextKeystreamBlock();
        keystream_offset_ = sub_offset;
    }
}

CipherBlock Aes128Ctr::keystreamBlock() const noexcept {
    return encryptBlock(round_keys_, counter_);
}

CipherBlock Aes128Ctr::keystreamBlockAt(std::uint64_t block_index) const noexcept {
    return encryptBlock(round_keys_, counterAtBlock(block_index));
}

void Aes128Ctr::advanceCounter() noexcept {
    keystream_offset_ = kCipherBlockSize;
    for (std::size_t idx = kCipherBlockSize; idx > 0; --idx) {
        if (++counter_[idx - 1] != 0) {
            break;
        }
    }
}

CipherBlock Aes128Ctr::nextKeystreamBlock() noexcept {
    const CipherBlock block = keystreamBlock();
    advanceCounter();
    return block;
}

void Aes128Ctr::decrypt(const std::uint8_t* input,
                        std::size_t size,
                        std::uint8_t* output) noexcept {
    for (std::size_t i = 0; i < size; ++i) {
        if (keystream_offset_ >= kCipherBlockSize) {
            keystream_ = nextKeystreamBlock();
            keystream_offset_ = 0;
        }
        output[i] = input[i] ^ keystream_[keystream_offset_++];
    }
}

void Aes128Ctr::decryptAt(std::uint64_t raw_byte_offset,
                          const std::uint8_t* input,
                          std::size_t size,
                          std::uint8_t* output) const noexcept {
    if (size == 0 || input == nullptr || output == nullptr) {
        return;
    }
    std::uint64_t block_index = raw_byte_offset >> 4;
    std::size_t in_block_offset = static_cast<std::size_t>(raw_byte_offset & 0x0fu);
    std::size_t pos = 0;
    while (pos < size) {
        const CipherBlock ks = keystreamBlockAt(block_index++);
        const std::size_t take = std::min(kCipherBlockSize - in_block_offset, size - pos);
        for (std::size_t j = 0; j < take; ++j) {
            output[pos + j] = input[pos + j] ^ ks[in_block_offset + j];
        }
        pos += take;
        in_block_offset = 0;
    }
}

void Aes128Ctr::decryptBuffer(const AesKey& key,
                              const std::uint8_t* input,
                              std::size_t size,
                              std::uint8_t* output) noexcept {
    Aes128Ctr cipher(key);
    cipher.decrypt(input, size, output);
}

}  // namespace spotify::crypto
