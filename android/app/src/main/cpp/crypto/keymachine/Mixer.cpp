#include "Mixer.h"

#include "StaticTables.h"

namespace spotify::crypto::keymachine {
namespace {

constexpr std::uint32_t kSeedTail = 0xae134afcu;
constexpr OpIndex kOpFallback = 0x10e;
constexpr std::uint32_t kSelectorMask = 0x3fu;
constexpr std::uint32_t kSelectorSentinel = 0x3fu;

constexpr std::array<OpIndex, 63> kOpIndexTable = {
    186, 68,  194, 235, 252, 193, 177, 123, 133, 78,  207, 27,  134, 224, 150, 268,
    140, 225, 131, 172, 122, 178, 255, 25,  190, 233, 112, 208, 26,  250, 69,  65,
    1,   191, 198, 219, 256, 18,  135, 23,  56,  249, 90,  247, 218, 272, 184, 55,
    196, 188, 254, 278, 163, 261, 29,  97,  50,  129, 107, 38,  179, 173, 84,
};

}  // namespace

OpIndex selectOp(std::uint32_t selector) noexcept {
    const std::uint32_t index = selector & kSelectorMask;
    if (index == kSelectorSentinel) return kOpFallback;
    return kOpIndexTable[index];
}

Seed deriveSeed(const Payload16& payload) noexcept {
    std::uint32_t a = loadLe32(payload.data());
    std::uint32_t b = loadLe32(payload.data() + 4);
    std::uint32_t c = loadLe32(payload.data() + 8);
    std::uint32_t d = loadLe32(payload.data() + 12);

    std::uint32_t accumulator = a;

    if (a & 2u) {
        std::uint32_t x = (c - 0x78d9u) ^ d;
        std::uint32_t r = rotl32(b, 19) + 0xffffd2d5u;
        x ^= r;
        c += x;
        b ^= c;
        x -= b;
        c += x;
        b ^= c;
        x += b;
        c += b;
        c += x;
        r = c * 0xa2db04b4u;
        b += r;
        x ^= a;
        d = x;
    }

    std::uint32_t t0 = b * 0xdac40c8cu + d;
    c += wordAt(0x6f8u, static_cast<std::uint8_t>(t0 & 0xffu));
    a ^= wordAt(0x6ccu, static_cast<std::uint8_t>(c & 0xffu));
    b ^= a;

    std::uint32_t e = b + t0 + 0x5a71a35fu;
    t0 = t0 + b + b + 0x5a71a35fu;
    t0 ^= c;

    std::uint32_t s = rotl32(t0, 21) ^ a;
    b -= wordAt(0x38cu, static_cast<std::uint8_t>(s & 0xffu));

    e -= rotl32(b, 26);
    accumulator = e;
    a = (b + 0x663fu) ^ t0;
    e = rotl32(e, 29) + 0xfffff66au;
    a ^= e;

    const std::uint32_t f = wordAt(0x654u, static_cast<std::uint8_t>(a & 0xffu));
    std::uint32_t g = s + f;
    e = s + f + 0xcc717c9bu;
    e ^= b;

    const std::uint32_t h = accumulator + e + 0x9021b77fu;
    a ^= wordAt(0x530u, static_cast<std::uint8_t>(h & 0xffu));
    g ^= a;

    t0 = rotl32(g, 23);
    s = rotl32(a, 24) + t0;
    e -= s;
    const std::uint32_t h2 = h + e;
    a = a - h2 + 0x42757240u;

    t0 = rotl32(a, 1);
    s = rotl32(h2, 29) + t0;
    s ^= g;
    t0 = rotl32(s, 28) + h2;
    e ^= s;
    t0 += rotl32(e, 22);
    a -= t0;

    s -= wordAt(0x018u, static_cast<std::uint8_t>(a & 0xffu));
    e ^= s;
    accumulator = e;

    e = rotl32(e, 1);
    t0 -= e;
    g = t0 - 0x72a0855bu;
    g ^= a;
    s -= g;

    const std::uint32_t selector = (s + 0x2du) & kSelectorMask;

    Seed seed;
    seed.block = Block16{{s, g, t0, kSeedTail}};
    seed.accumulator = accumulator;
    seed.first_op = selectOp(selector);
    return seed;
}

}  // namespace spotify::crypto::keymachine
