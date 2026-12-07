#pragma once

#include <cstddef>
#include <cstdint>
#include <string_view>
#include <vector>

#include "Aes128Ctr.h"
#include "keymachine/Types.h"

namespace spotify::crypto {

/// End-to-end audio payload key derivation and AES-128-CTR track decryption.
class TrackDecryptor {
public:
    TrackDecryptor() = default;

    [[nodiscard]] static bool parseHexPayload(std::string_view hex,
                                              keymachine::Payload16& out) noexcept;

    [[nodiscard]] AesKey deriveAesKey(const keymachine::Payload16& f1_payload) const noexcept;
    [[nodiscard]] Aes128Ctr createCipher(const AesKey& key) const noexcept;

    bool decrypt(const keymachine::Payload16& f1_payload,
                 const std::uint8_t* input,
                 std::size_t size,
                 std::uint8_t* output) const noexcept;

    bool decrypt(const keymachine::Payload16& f1_payload,
                 const std::vector<std::uint8_t>& ciphertext,
                 std::vector<std::uint8_t>& plaintext) const;
};

}  // namespace spotify::crypto
