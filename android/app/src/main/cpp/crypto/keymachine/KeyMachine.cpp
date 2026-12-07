#include "KeyMachine.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <utility>

#include "Mixer.h"
#include "Operator.h"
#include "StageOperators.h"
#include "StaticTables.h"

namespace spotify::crypto::keymachine {
namespace {

constexpr std::size_t kSpeckRounds = 32;

constexpr Payload16 kSpeckSalt = {
    0x3b, 0x85, 0xa4, 0x7b, 0xf6, 0xa2, 0x84, 0xbd,
    0xba, 0x77, 0x26, 0x66, 0x7a, 0x06, 0x54, 0x45,
};

constexpr std::uint64_t kFeistelConstantA = 0x1619802f9e1cd801ull;
constexpr std::uint64_t kFeistelConstantB = 0xe1b1640b9bc2e8acull;

struct FeistelRoundConstants {
    std::uint64_t add_c;
    std::uint64_t add_b;
    std::uint64_t xor_k;
};

constexpr FeistelRoundConstants kFeistelRounds[4] = {
    {0x79198fe1208ed46eull, 0x945bc71e412db98cull, 0x96dcc64a2de38f20ull},
    {0x88ae6fdea890b30full, 0xf859169ea59028ceull, 0xc814677c2c8b4f52ull},
    {0x7b59f020a98eac6full, 0x9d7ce3afab4bf12eull, 0xa5f8974ebe71d7d5ull},
    {0x7761d01f2d914c11ull, 0xb01905cb29c21ac7ull, 0xe10d63d80c82e594ull},
};

struct SpeckPlaintext {
    std::uint64_t x = 0;
    std::uint64_t y = 0;
};

[[nodiscard]] constexpr std::uint8_t lowByte(std::uint32_t value) noexcept {
    return static_cast<std::uint8_t>(value & 0xffu);
}

[[nodiscard]] constexpr std::uint64_t readLe64Const(const Payload16& src,
                                                     std::size_t offset) noexcept {
    std::uint64_t out = 0;
    for (std::size_t i = 0; i < 8; ++i) {
        out |= static_cast<std::uint64_t>(src[offset + i]) << (8u * i);
    }
    return out;
}

constexpr std::array<std::uint64_t, kSpeckRounds> buildSpeckRoundKeys() noexcept {
    std::array<std::uint64_t, kSpeckRounds> round_keys{};
    std::uint64_t k = readLe64Const(kSpeckSalt, 0);
    std::uint64_t l = readLe64Const(kSpeckSalt, 8);
    round_keys[0] = k;
    for (std::size_t i = 0; i < kSpeckRounds - 1; ++i) {
        l = (rotr64(l, 8) + k) ^ static_cast<std::uint64_t>(i);
        k = rotl64(k, 3) ^ l;
        round_keys[i + 1] = k;
    }
    return round_keys;
}

inline constexpr std::array<std::uint64_t, kSpeckRounds> kSpeckRoundKeys =
    buildSpeckRoundKeys();

[[nodiscard]] Block16 swapOuterWords(Block16 b) noexcept {
    std::swap(b[0], b[1]);
    return b;
}

void repeatPasses(Block16& b, OpIndex slot, unsigned shift, Block16 seed) noexcept {
    unsigned pass = 0;
    do {
        (void)applyOp(slot, seed);
        b = seed;
    } while (pass++ < ((b[0] >> shift) & 7u));
}

[[nodiscard]] SpeckPlaintext runPreCipherMix(const Block16& intermediate) noexcept {
    const std::uint32_t w0 = intermediate[0];
    std::uint32_t r7 = intermediate[1];
    std::uint32_t r14 = intermediate[2];
    std::uint32_t r13 = intermediate[3];
    const unsigned rounds = ((w0 >> 20) & 7u) + 1u;

    for (unsigned i = 0; i < rounds; ++i) {
        const std::uint32_t v1 = r13 ^ r7;
        const std::uint32_t v2 = v1 * 0x14c6d849u + r14;
        const std::uint32_t d1 =
            dispatchSeed(v2 + 0x602f46d0u, Block16{{v2, v1, w0, 0xb5262ac5u}});

        const std::uint32_t p1 = d1 ^ r7;
        const std::uint32_t p2 = (p1 + 0x536c7c95u) ^ v1;
        const std::uint32_t p3 = (p2 * 0x3f048239u) ^ v2;
        const std::uint32_t p7 = (rotl32(p3, 6) + rotl32(p2, 31)) ^ p1;
        const std::uint32_t d2 =
            dispatchSeed(p7 + 0x28d19a97u, Block16{{p7, p3, w0, 0xae8cfba3u}});

        const std::uint32_t q1 = p2 + d2;
        const std::uint32_t q4 = rotl32(q1, 18) + rotl32(p7, 9);
        const std::uint32_t q5 = p3 - q4;
        const std::uint32_t q6 = q5 + p7;
        const std::uint32_t q8 = rotl32(q6, 6) + q1;
        const std::uint32_t q9 = q5 - q8;
        const std::uint32_t d3 =
            dispatchSeed(q9 + 0x525ad5feu, Block16{{q9, q8, w0, 0x361d1dc0u}});

        const std::uint32_t s1 = q6 - d3;
        const std::uint32_t s3 = (q9 + 0x6a0au) ^ (rotl32(s1, 1) + 0x2182u);
        const std::uint32_t s4 = s3 + q8;
        const std::uint32_t s6 = rotl32(s4, 31) ^ q9;
        const std::uint32_t d4 =
            dispatchSeed(s6 + 0xcbeebd33u, Block16{{s6, s4, w0, 0xbb87217au}});

        const std::uint32_t t1 = s1 + d4;
        const std::uint32_t t6 = s4 ^ wordAt(0x74u, lowByte(t1));
        const std::uint32_t t9 = rotl32(t6, 2) + rotl32(t1, 18);
        const std::uint32_t t10 = s6 - t9;
        const std::uint32_t d5 =
            dispatchSeed(t10 + 0xac7fa8e3u, Block16{{t10, t6, w0, 0xadb38b47u}});

        r7 = t1 ^ d5;
        r13 = t6 ^ w0;
        r14 = t10;
    }

    const std::uint32_t v1 = rotl32(r7, 8);
    const std::uint32_t v3 = r7 + w0 + r13;
    const std::uint32_t v6 = r14 - (v1 + rotl32(v3, 6));
    const std::uint32_t v10 = (rotl32(v6, 27) + rotl32(v3, 2)) ^ w0;
    const std::uint32_t v11 = r7 - v10;
    const std::uint32_t v13 = rotl32(v11, 7) ^ v3;
    const std::uint32_t v15 = rotl32(v13, 19) + v6;
    const std::uint32_t v16 = (v15 * 0x379a79a5u) ^ v10;
    const std::uint32_t v17 = (v16 + 0xb72b693au) ^ v11;
    const std::uint32_t v18 = v17 ^ v13;
    const std::uint32_t v20 = (v18 + v17) ^ v15;
    const std::uint32_t v22 = v20 + (v18 + v16);
    const std::uint32_t v23 = (v22 + 0xe4fc0c77u) ^ v17;
    const std::uint32_t v25 = rotl32(v23, 18) + v18;
    const std::uint32_t d6 =
        dispatchSeed(v25 + 0xafc24913u, Block16{{v25, v23, v22, 0x32af03a6u}});

    const std::uint32_t u1 = v20 - d6;
    const std::uint32_t d7 =
        dispatchSeed(u1 + 0x92a48ae7u, Block16{{u1, v25, v23, 0xbccc6f47u}});

    const std::uint32_t m1 = d7 ^ v22;
    const std::uint32_t m6 = wordAt(0x430u, lowByte(m1)) ^ v23;

    const std::uint32_t n1 = (m6 + 0x4bfb3f17u) ^ v25;
    const std::uint32_t n2 = u1 - n1;
    const std::uint32_t n4 = m1 - rotl32(n2, 8);
    const std::uint32_t n9 = m6 ^ wordAt(0x72cu, lowByte(n4));
    const std::uint32_t n10 = n1 + n9;
    const std::uint32_t n11 = n2 ^ n10;
    const std::uint32_t n12 = n4 ^ (n11 + 0x20d8f813u);
    const std::uint32_t n13 = n12 ^ n9;

    const std::uint64_t x = (static_cast<std::uint64_t>(n10) << 32) | n11;
    const std::uint64_t y = (static_cast<std::uint64_t>(n12) << 32) | n13;
    return SpeckPlaintext{x, y};
}

[[nodiscard]] SpeckPlaintext encryptSpeck128(SpeckPlaintext pt) noexcept {
    std::uint64_t x = pt.x;
    std::uint64_t y = pt.y;
    for (std::size_t r = 0; r < kSpeckRounds; ++r) {
        x = (rotr64(x, 8) + y) ^ kSpeckRoundKeys[r];
        y = rotl64(y, 3) ^ x;
    }
    return SpeckPlaintext{x, y};
}

[[nodiscard]] std::uint64_t feistelMix(std::uint64_t half,
                                       const FeistelRoundConstants& rc) noexcept {
    const std::uint64_t a = half ^ kFeistelConstantA;
    const std::uint64_t b = (half ^ kFeistelConstantB) + a;
    const std::uint64_t c = rotl64(a, 57) ^ b;
    const std::uint64_t cc = c + rc.add_c;
    const std::uint64_t d = rotl64(c, 33) ^ cc;
    const std::uint64_t bd = b + rc.add_b;
    const std::uint64_t t = d + rotl64(bd, 8);
    const std::uint64_t e = rotl64(d, 57) ^ t;
    const std::uint64_t v = bd ^ rc.xor_k;
    const std::uint64_t u = cc + v;
    const std::uint64_t w = rotl64(v, 19) ^ u;
    const std::uint64_t tw = t + w;
    const std::uint64_t p = rotl64(w, 39) ^ tw;
    return p ^ rotl64(tw, 8) ^ rotl64(e, 33);
}

}  // namespace

AesKey16 deriveAesKey(const Payload16& payload) noexcept {
    const Seed seed = deriveSeed(payload);
    Block16 opened = seed.block;
    const std::uint32_t first_word = applyOp(seed.first_op, opened);

    std::uint32_t acc = seed.accumulator ^ first_word;
    std::uint32_t lane_a = seed.block[2] ^ rotl32(acc, 31);
    std::uint32_t lane_b = seed.block[1] + lane_a;
    std::uint32_t lane_c = seed.block[0] - lane_b;
    acc += lane_c;
    lane_a -= wordAt(0x534u, static_cast<std::uint8_t>(acc & 0xffu));
    lane_b += lane_a;
    lane_c ^= lane_b;
    acc = acc - lane_c + 0x29d59678u;
    lane_a -= (lane_c + 0xffffb810u) ^ (rotl32(acc, 25) + 0x5b4du);
    lane_b += wordAt(0x780u, static_cast<std::uint8_t>(lane_a & 0xffu));
    lane_c -= rotl32(lane_a, 15) + rotl32(lane_b, 21);
    acc ^= lane_c;

    const std::uint32_t saved_lane_b = lane_b;
    const std::uint32_t mix_word_1 =
        dispatchSeed(acc - 0x3ab1578fu, Block16{{acc, lane_c, lane_b, 0xcd84f48fu}});
    const std::uint32_t shifted_lane_a = lane_a + mix_word_1;
    const std::uint32_t mix_word_2 =
        dispatchSeed(shifted_lane_a + 0x4a6db32au,
                     Block16{{shifted_lane_a, acc, lane_c, 0x872dfbd9u}});

    std::uint32_t out_a = mix_word_2 ^ saved_lane_b;
    const std::uint32_t mask_d = rotl32(out_a, 9) ^ lane_c;
    acc -= mask_d;
    const std::uint32_t out_c = rotl32(acc, 19) ^ shifted_lane_a;
    out_a -= out_c;
    const std::uint32_t out_b = rotl32(out_a, 11) + mask_d;
    acc -= rotl32(out_b, 1);

    Block16 live = evalBlock(192, Block16{{acc, out_b, out_a, out_c}});

    if ((live[0] & (1u << 9)) != 0) {
        (void)applyOp(277, live);
    }
    live = evalBlock(164, swapOuterWords(live));
    repeatPasses(live, 120, 7, live);
    repeatPasses(live, 214, 22, swapOuterWords(live));

    if ((live[1] & (1u << 9)) != 0) {
        live = swapOuterWords(evalBlock(266, swapOuterWords(live)));
    }
    (void)applyOp(126, live);
    (void)applyOp(88, live);
    repeatPasses(live, 46, 31, live);
    live = evalBlock(238, swapOuterWords(live));

    if ((live[0] & (1u << 8)) != 0) {
        (void)applyOp(204, live);
    }
    if ((live[1] & (1u << 11)) != 0) {
        live = swapOuterWords(evalBlock(52, swapOuterWords(live)));
    }

    (void)stageOp165(live);
    const std::uint32_t held0 = live[0];
    const unsigned limit0 = (held0 >> 23) & 7u;
    for (unsigned pass = 1; pass <= limit0; ++pass) {
        (void)stageOp165(live);
        live[0] = held0;
    }

    live = swapOuterWords(live);
    (void)stageOp031(live);
    const std::uint32_t held1 = live[0];
    const unsigned limit1 = (held1 >> 14) & 7u;
    for (unsigned pass = 1; pass <= limit1; ++pass) {
        (void)stageOp031(live);
        live[0] = held1;
    }

    const bool run_branch1 = (live[1] & 0x20u) != 0;
    live = swapOuterWords(live);
    if (run_branch1) {
        (void)stageOp262(live);
    }

    if ((live[1] & 0x10u) != 0) {
        live = swapOuterWords(live);
        (void)stageOp180(live);
        live = swapOuterWords(live);
    }
    (void)stageOp169(live);

    (void)stageOp007(live);
    (void)stageOp243(live);
    if ((live[0] & (1u << 19)) != 0) {
        (void)stageOp103(live);
    }

    if ((live[1] & (1u << 29)) != 0) {
        live = swapOuterWords(evalBlock(4, swapOuterWords(live)));
    }
    (void)applyOp(118, live);
    (void)applyOp(136, live);
    (void)applyOp(15, live);

    const SpeckPlaintext pt = runPreCipherMix(live);
    const SpeckPlaintext ct = encryptSpeck128(pt);

    std::uint64_t left = ct.y;
    std::uint64_t right = ct.x;
    right ^= feistelMix(left, kFeistelRounds[0]);
    left ^= feistelMix(right, kFeistelRounds[1]);
    right ^= feistelMix(left, kFeistelRounds[2]);
    left ^= feistelMix(right, kFeistelRounds[3]);

    AesKey16 aes_key{};
    storeLe64(aes_key.data(), left);
    storeLe64(aes_key.data() + 8, right);
    return aes_key;
}

}  // namespace spotify::crypto::keymachine
