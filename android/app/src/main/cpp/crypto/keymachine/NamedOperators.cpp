#include "NamedOperators.h"

#include "StaticTables.h"

namespace spotify::crypto::keymachine {

std::uint32_t roundMix(Block16& b) noexcept {
    const std::uint32_t c = b[0];
    std::uint32_t a = b[1] + b[2];
    std::uint32_t s = b[3] ^ c;
    std::uint32_t d = s + b[2];

    s ^= a;
    std::uint32_t f = rotl32(s, 5) ^ d;
    d = rotl32(d, 14);
    a -= d;

    std::uint32_t e = rotl32(f, 16) + s + rotl32(a, 18);
    std::uint32_t x = e ^ f;
    f = rotl32(f, 17);

    s = rotl32(e, 9) + f;
    s ^= a;
    e += s;
    s ^= wordAt(0x4c4u, static_cast<std::uint8_t>(x & 0xffu));

    x -= e;
    x -= s;
    e -= s;
    s ^= x;
    const std::uint32_t folded = rotl32(e, 28);
    x -= folded;
    e -= s;

    b[0] = c;
    b[1] = s;
    b[2] = x;
    b[3] = e;
    return folded;
}

std::uint32_t mix161(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    std::uint32_t c = b[3] ^ w0;
    std::uint32_t d = b[1] - b[2] - c;
    std::uint32_t s = b[2] ^ c;

    c ^= wordAt(0x044u, static_cast<std::uint8_t>(d & 0xffu));
    d -= s;
    const std::uint32_t folded = rotl32(c, 28);
    s -= folded;
    c += d;

    b[0] = w0;
    b[1] = d;
    b[2] = s;
    b[3] = c;
    return folded;
}

std::uint32_t mix80(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    std::uint32_t w2 = b[2];

    const std::uint32_t aperture = b[3] ^ w0;
    std::uint32_t a = b[1] ^ b[2];
    std::uint32_t s = rotl32(a, 29) + aperture;

    w2 += wordAt(0x64cu, static_cast<std::uint8_t>(aperture & 0xffu));
    a ^= wordAt(0x5b0u, static_cast<std::uint8_t>(w2 & 0xffu));

    const std::uint32_t d0 = s * 0x832a59a6u + w2;
    s ^= a;
    const std::uint32_t d = d0 ^ wordAt(0x60cu, static_cast<std::uint8_t>(s & 0xffu));

    const std::uint32_t round = rotl32(d0, 9) + 0x78au;
    const std::uint32_t carry = (s + 0x738eu) ^ round;
    a -= carry;
    s -= a;
    a ^= d;
    const std::uint32_t folded = a;
    const std::uint32_t d1 = d + s;
    const std::uint32_t f = a + s;
    s += a;
    s += 0xa14a19b2u;

    std::uint32_t c3 = rotl32(d1, 3);
    const std::uint32_t d2 = d1 ^ s;
    s = rotr32(s, 1);
    c3 += a;
    c3 += s;

    b[0] = w0;
    b[1] = c3;
    b[2] = d2;
    b[3] = rotl32(d2, 13) + f + 0xa14a19b2u + rotl32(c3, 10);
    return folded;
}

std::uint32_t mix8(Block16& b) noexcept {
    const std::uint32_t w1 = b[1];
    const std::uint32_t w2 = b[2];
    std::uint32_t w3 = b[3];

    std::uint32_t a = rotl32(w1, 2) ^ b[0];
    std::uint32_t c = w1 - w2;
    std::uint32_t e = rotl32(w3, 4) ^ w2;

    w3 -= wordAt(0x428u, static_cast<std::uint8_t>(a & 0xffu));

    a += c;
    c -= e;
    c -= w3;
    e ^= w3;
    w3 -= a;
    a += c;

    const std::uint32_t seed = w3 + a + 0x76bfbb28u;
    w3 += 0x76bfbb28u;

    std::uint32_t key = (e + c + 0x7f1bu) ^ w3;
    key ^= rotl32(a, 11) - 0x17ccu;
    a -= rotl32(c + e, 21);

    const std::uint32_t carrier = seed + e;
    c -= seed;
    const std::uint32_t pivot = rotl32(a, 24) + key;
    std::uint32_t trail = rotr32(key, 1) + carrier;

    a -= c;
    c += pivot + trail;
    trail ^= wordAt(0x594u, static_cast<std::uint8_t>(pivot & 0xffu));

    b[0] = a;
    b[1] = c;
    b[2] = trail;
    b[3] = rotl32(a, 1) ^ pivot;
    return pivot & 0xffu;
}

}  // namespace spotify::crypto::keymachine
