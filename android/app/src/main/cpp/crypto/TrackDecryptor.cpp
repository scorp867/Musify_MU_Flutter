#include "TrackDecryptor.h"

#include "keymachine/KeyMachine.h"

namespace spotify::crypto {

bool TrackDecryptor::parseHexPayload(std::string_view hex,
                                     keymachine::Payload16& out) noexcept {
    return keymachine::parsePayload(hex, out);
}

AesKey TrackDecryptor::deriveAesKey(const keymachine::Payload16& f1_payload) const noexcept {
    return keymachine::deriveAesKey(f1_payload);
}

Aes128Ctr TrackDecryptor::createCipher(const AesKey& key) const noexcept {
    return Aes128Ctr(key);
}

bool TrackDecryptor::decrypt(const keymachine::Payload16& f1_payload,
                             const std::uint8_t* input,
                             std::size_t size,
                             std::uint8_t* output) const noexcept {
    if (size > 0 && (input == nullptr || output == nullptr)) {
        return false;
    }
    if (size == 0) {
        return true;
    }
    const AesKey key = deriveAesKey(f1_payload);
    Aes128Ctr::decryptBuffer(key, input, size, output);
    return true;
}

bool TrackDecryptor::decrypt(const keymachine::Payload16& f1_payload,
                             const std::vector<std::uint8_t>& ciphertext,
                             std::vector<std::uint8_t>& plaintext) const {
    plaintext.resize(ciphertext.size());
    return decrypt(f1_payload, ciphertext.data(), ciphertext.size(), plaintext.data());
}

}  // namespace spotify::crypto
