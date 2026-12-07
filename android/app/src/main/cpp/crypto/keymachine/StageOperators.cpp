#include "StageOperators.h"

#include "Operator.h"
#include "StaticTables.h"

namespace spotify::crypto::keymachine {
namespace {

[[nodiscard]] inline std::uint8_t lowByte(std::uint32_t value) noexcept {
    return static_cast<std::uint8_t>(value & 0xffu);
}

}  // namespace

std::uint32_t stageOp007(Block16& b) noexcept {
    std::uint32_t lane0 = b[0];
    const std::uint32_t w1 = b[1];
    std::uint32_t lane2 = b[2];
    std::uint32_t lane3 = b[3] + lane0;

    const std::uint32_t r1 =
        dispatchSeed(lane0 + 0x27a43141u, Block16{{lane0, w1, lane2, 0x39f99b11u}});
    const std::uint32_t mix_a = r1 + lane3;
    lane2 += mix_a;
    const std::uint32_t mix_b = w1 ^ lane2;
    lane0 -= mix_b;

    lane3 = rotl32(mix_a, 23) + lane2;
    const std::uint32_t rot2 = rotl32(lane3, 2);
    std::uint32_t state_c = mix_b - rot2;

    const std::uint32_t r2 =
        dispatchSeed(state_c + 0x14dda4a4u, Block16{{state_c, lane3, mix_a, 0x9a1a5d34u}});
    std::uint32_t state_a = r2 ^ lane0;
    std::uint32_t state_b = mix_a - state_a;
    lane3 += state_b;
    state_c -= rotl32(lane3, 27);
    state_a -= state_c;

    state_b -= (state_c + 0x58e2u) ^ (rotl32(state_a, 11) + 0xffff8372u);
    lane3 -= (state_a - 0x6420u) ^ (rotl32(state_b, 27) + 0x386cu);
    state_c -= lane3;

    const std::uint32_t sum = state_c + state_a + 0x7049af8cu;
    const std::uint32_t out3 = state_b ^ sum;
    const std::uint32_t out2 = (out3 * 0x21a3c5u) ^ lane3;
    const std::uint32_t out1 = state_c + rotl32(out2, 6) + 0x7049af8cu;
    const std::uint32_t out0 = sum - rotl32(out1, 27);

    b = Block16{{out0, out1, out2, out3}};
    return 0;
}

std::uint32_t stageOp031(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    std::uint32_t lane1 = b[1];
    std::uint32_t lane2 = b[2];
    std::uint32_t lane3 = b[3] + lane1;

    lane2 = lane2 - lane1 - lane3;
    lane1 -= rotl32(lane2, 10);
    lane3 = lane3 + lane2 + lane1;
    const std::uint32_t sum = lane3 + lane2;

    const std::uint32_t r1 =
        dispatchSeed(sum + 0x4bbfe1bu, Block16{{sum, lane3, w0, 0xf216621cu}});
    lane1 -= r1;
    const std::uint32_t mix_a = rotl32(lane1, 14) ^ lane3;
    std::uint32_t state_b = sum - mix_a;
    lane1 -= wordAt(0x350u, lowByte(state_b));
    lane3 = rotl32(lane1, 21) ^ mix_a;
    state_b -= lane3;
    lane1 += state_b;
    lane3 -= lane1;

    const std::uint32_t out2 = rotl32(lane3, 26) + state_b;
    const std::uint32_t out1 = lane1 ^ out2;
    const std::uint32_t out3 = lane3 ^ w0;

    b = Block16{{w0, out1, out2, out3}};
    return 0;
}

std::uint32_t stageOp052(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    const std::uint32_t w1 = b[1];
    std::uint32_t lane2 = b[2];
    std::uint32_t lane3 = wordAt(0x528u, lowByte(w1)) + b[3];

    lane2 -= lane3;
    const std::uint32_t key_seed = w1 - rotl32(lane2, 12);

    const std::uint32_t r1 =
        dispatchSeed(key_seed + 0xfed2969cu, Block16{{key_seed, lane2, w0, 0x61c2a9c9u}});
    lane3 -= r1;
    lane2 ^= wordAt(0x6ecu, lowByte(lane3));
    const std::uint32_t mixed = rotl32(lane2, 26) + key_seed;
    lane3 ^= mixed;

    const std::uint32_t out2 = lane2 + lane3 + 0xc21950f7u;
    const std::uint32_t seed2 = lane2 + lane3 - 0x70360f87u;
    const std::uint32_t r2 = dispatchSeed(seed2, Block16{{out2, lane3, w0, 0x5c60dd9bu}});

    b = Block16{{w0, r2 + mixed, out2, lane3 ^ w0}};
    return 0;
}

std::uint32_t stageOp103(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    const std::uint32_t w1 = b[1];
    const std::uint32_t mask = (w1 - 0x4574e9a8u) ^ b[3];
    const std::uint32_t acc_a = ((w1 + 0x5693u) ^ (rotl32(mask, 1) + 0xffffe0bau)) + b[2];
    const std::uint32_t acc_b = (w1 + acc_a + 0x22aba647u) ^ mask;
    const std::uint32_t out2 = acc_b * 0x477bd4dcu + acc_a;
    const std::uint32_t out1 = w1 + acc_a + rotl32(out2, 3) + 0x22aba647u;

    b = Block16{{w0, out1, out2, acc_b ^ w0}};
    return 0;
}

std::uint32_t stageOp126(Block16& b) noexcept {
    std::uint32_t lane0 = b[0];
    std::uint32_t lane2 = (lane0 * 0xdfe1e42eu) ^ b[3];
    std::uint32_t lane3 = b[2] + lane2;
    std::uint32_t lane1 = b[1] ^ lane3;
    lane0 ^= lane1;

    const std::uint32_t mix_a = (rotl32(lane1, 16) + rotl32(lane0, 2)) ^ lane2;
    lane3 -= mix_a;
    lane1 += lane3;

    const std::uint32_t mix_b = lane1 * 0x7dff72cfu + lane0;
    lane2 = (rotl32(lane1, 4) + rotl32(mix_b, 25)) ^ mix_a;
    lane3 -= lane2;
    lane1 ^= lane3;

    std::uint32_t state_d = lane1 * 0x427b40f5u + mix_b;
    lane2 ^= wordAt(0x70u, lowByte(state_d));
    lane3 ^= lane2;
    std::uint32_t state_c = rotl32(lane3, 5) ^ lane1;
    state_d -= wordAt(0x18u, lowByte(state_c));
    lane2 += state_d;
    lane3 -= lane2;

    const std::uint32_t r1 =
        dispatchSeed(lane3 - 0x4111f1fau, Block16{{lane3, lane2, state_d, 0x25ba88d9u}});
    state_c -= r1;

    const std::uint32_t r2 =
        dispatchSeed(state_c - 0x2eacf52u, Block16{{state_c, lane3, lane2, 0x6f832dc6u}});

    b = Block16{{r2 + state_d, state_c, lane3, lane2}};
    return 0;
}

std::uint32_t stageOp136(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    const std::uint32_t w1 = b[1];
    const std::uint32_t w2 = b[2];
    std::uint32_t lane3 = b[3] + w0;

    const std::uint32_t r1 =
        dispatchSeed(lane3 + 0xcefd61ceu, Block16{{lane3, w0, w1, 0x97a9babdu}});
    const std::uint32_t mix_a = r1 ^ w2;
    const std::uint32_t mix_b = w1 - wordAt(0x640u, lowByte(mix_a));
    std::uint32_t acc = (mix_b * 0x11979752u) ^ w0;
    lane3 ^= acc;
    const std::uint32_t state_a = mix_a ^ lane3;
    const std::uint32_t state_b = mix_b - state_a;
    acc ^= state_b;

    const std::uint32_t mix_c = (state_b - 0x5eabu) ^ (rotl32(acc, 15) + 0xffff9a41u);
    const std::uint32_t state_d = lane3 - mix_c;

    const std::uint32_t r2 =
        dispatchSeed(state_d + 0x3d7e593bu, Block16{{state_d, acc, state_b, 0x848d111du}});
    const std::uint32_t mix_d = state_a - r2;
    const std::uint32_t base = state_b ^ mix_d;
    std::uint32_t word_b = rotl32(base, 7) + acc;
    std::uint32_t word_c = rotl32(base, 10) + state_d + rotl32(word_b, 3);
    std::uint32_t word_d = rotl32(word_c, 22) ^ mix_d;
    std::uint32_t word_s = rotl32(word_d, 2) + base;
    word_b -= (word_d - 0x6b63u) ^ (rotl32(word_s, 11) + 0x4e55u);
    word_c ^= word_b;
    word_d -= word_c;
    word_s -= rotl32(word_c, 29) + rotl32(word_d, 9);
    const std::uint32_t out0 = rotl32(word_s, 12) + word_b;

    b = Block16{{out0, word_s, word_d, word_c}};
    return 0;
}

std::uint32_t stageOp165(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    const std::uint32_t w1 = b[1];
    std::uint32_t lane2 = rotl32(w1, 19) ^ b[3];
    std::uint32_t lane3 = b[2] - rotl32(lane2, 6);

    const std::uint32_t r1 =
        dispatchSeed(lane3 + 0x12a474b8u, Block16{{lane3, lane2, w0, 0xcb56b826u}});
    const std::uint32_t mix_a = r1 ^ w1;
    lane2 += mix_a;
    lane3 -= lane2;

    const std::uint32_t out1 = rotl32(lane3, 23) + mix_a;
    const std::uint32_t out3 = lane2 ^ w0;

    b = Block16{{w0, out1, lane3, out3}};
    return 0;
}

std::uint32_t stageOp169(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    std::uint32_t lane2 = b[2];
    std::uint32_t lane3 = b[3] + w0;

    lane2 -= lane3;
    std::uint32_t lane1 = (lane2 * 0x68e1399fu) ^ b[1];
    const std::uint32_t state_c = w0 ^ lane1;
    lane3 ^= state_c;
    lane2 = lane2 - lane3 + 0xeb0073c4u;
    lane1 -= wordAt(0x674u, lowByte(lane2));

    const std::uint32_t r1 =
        dispatchSeed(lane1 - 0x4bf3e5c5u, Block16{{lane1, lane2, lane3, 0xa53f2eaau}});

    b = Block16{{r1 + state_c, lane1, lane2, lane3}};
    return 0;
}

std::uint32_t stageOp180(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    std::uint32_t lane1 = b[1];
    std::uint32_t lane2 = b[2];

    std::uint32_t lane3 = (rotl32(lane2, 14) + rotl32(lane1, 10)) ^ b[3];
    lane2 += lane3;
    std::uint32_t scaled = lane2 * 0xfa7605a8u;
    std::uint32_t acc = scaled + lane1;
    lane1 = (lane1 + scaled + 0x54184e7bu) ^ lane3;
    lane3 = lane2 - lane1 + acc;
    lane1 -= lane3;
    scaled = lane2 - lane3;
    acc = rotl32(lane1, 2) + rotl32(scaled, 11);
    lane3 -= acc;
    lane1 -= (scaled + 0xffffd487u) ^ (rotl32(lane3, 3) + 0xffffaa68u);
    lane2 = lane2 - acc + lane1;
    lane3 -= wordAt(0x204u, lowByte(lane2));
    acc = rotl32(lane3, 31) ^ lane1;

    const std::uint32_t out2 = rotl32(acc, 1) ^ lane2;
    const std::uint32_t out1 = lane3 ^ out2;
    const std::uint32_t out3 = acc ^ w0;

    b = Block16{{w0, out1, out2, out3}};
    return 0;
}

std::uint32_t stageOp204(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    std::uint32_t lane1 = b[1];
    std::uint32_t lane2 = b[2];
    const std::uint32_t w3 = b[3];

    const std::uint32_t r1 =
        dispatchSeed(lane1 + 0x4dc3fe48u, Block16{{lane1, lane2, w0, 0x9cdeda2fu}});
    std::uint32_t lane3 = w3 - r1;
    lane2 += wordAt(0x548u, lowByte(lane3));
    lane1 = lane1 - lane2 + 0x362e00cbu;
    lane3 -= rotl32(lane1, 1);
    lane2 += lane3;
    lane3 ^= w0;
    lane1 -= lane2;

    b = Block16{{w0, lane1, lane2, lane3}};
    return 0;
}

std::uint32_t stageOp238(Block16& b) noexcept {
    std::uint32_t lane0 = b[0];
    const std::uint32_t w1 = b[1];
    std::uint32_t lane2 = b[2];
    std::uint32_t lane3 = b[3];

    lane3 -= rotl32(lane0, 20);
    lane2 = lane2 - lane3 + 0xe0c8f540u;
    const std::uint32_t state_c = w1 - rotl32(lane2, 1);
    lane0 -= wordAt(0x6f4u, lowByte(state_c));
    lane3 += lane0;
    const std::uint32_t state_d = lane0;
    std::uint32_t acc = rotl32(lane3, 26) ^ lane2;

    const std::uint32_t r1 =
        dispatchSeed(acc - 0x7e5321feu, Block16{{acc, lane3, state_d, 0x7c031b1bu}});
    const std::uint32_t mix_a = r1 ^ state_c;
    lane2 = (mix_a + acc) ^ state_d;
    lane3 ^= lane2;
    acc = acc + lane2 + lane3;
    const std::uint32_t saved_acc = acc;

    std::uint32_t mix_d = (rotl32(lane3, 1) + rotl32(acc, 19)) ^ mix_a;
    lane2 -= mix_d;
    acc = rotl32(lane2, 4) ^ lane3;
    lane0 = ((lane2 - 0x4d69u) ^ (rotl32(acc, 3) + 0xffffcb9du)) + saved_acc;
    mix_d = mix_d - acc - lane0;
    lane2 ^= mix_d;

    b = Block16{{lane2, mix_d, lane0, acc}};
    return 0;
}

std::uint32_t stageOp243(Block16& b) noexcept {
    std::uint32_t lane0 = b[0];
    const std::uint32_t mask = b[3] ^ lane0;
    std::uint32_t lane2 = b[2] + mask;
    const std::uint32_t acc = (rotl32(mask, 26) + rotl32(lane2, 21)) ^ b[1];
    lane0 -= rotl32(acc, 15);

    const std::uint32_t state_a = lane0 + mask;
    const std::uint32_t r1 =
        dispatchSeed(state_a - 0x724bb682u, Block16{{state_a, lane0, acc, 0x63ae1fa6u}});
    lane2 -= r1;

    const std::uint32_t saved_lane2 = lane2;
    std::uint32_t mix_d = lane2 * 0xe4753f74u + acc;
    std::uint32_t state_b = mask + lane0 + 0x54bf8e97u;
    std::uint32_t mix_c = mix_d + lane0;
    const std::uint32_t mix_a = (mix_c + state_b) ^ saved_lane2;
    mix_d += mix_a;
    mix_c += mix_d;
    state_b -= mix_d;

    std::uint32_t out1 = mix_a + state_a + 0xf46b406du;
    const std::uint32_t folded_d = rotl32(out1, 18) + mix_c;
    const std::uint32_t state_ab = mix_a + state_b + 0x9fabb1d6u;
    state_b -= wordAt(0x410u, lowByte(folded_d));
    const std::uint32_t out2 = rotl32(state_b, 2) ^ state_ab;
    out1 ^= out2;
    const std::uint32_t out0 = folded_d ^ out1;

    b = Block16{{out0, out1, out2, state_b}};
    return 0;
}

std::uint32_t stageOp262(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    std::uint32_t lane1 = b[1];
    std::uint32_t lane3 = b[3] - wordAt(0xacu, lowByte(lane1));
    std::uint32_t lane2 = b[2] - wordAt(0x7c0u, lowByte(lane3));

    lane1 -= lane2;
    const std::uint32_t step1 = (lane1 + 0xf9fu) ^ lane2;
    lane3 -= lane1;
    const std::uint32_t state_d = step1 ^ (rotl32(lane3, 28) + 0xffff9ab8u);
    const std::uint32_t step3 = rotl32(state_d, 19) + lane1;
    lane3 ^= wordAt(0x408u, lowByte(step3));

    const std::uint32_t r1 =
        dispatchSeed(lane3 + 0x428fac4fu, Block16{{lane3, step3, w0, 0xc3fb46cdu}});
    const std::uint32_t out2 = r1 ^ state_d;
    const std::uint32_t out1 = step3 ^ out2;
    const std::uint32_t out3 = lane3 ^ w0;

    b = Block16{{w0, out1, out2, out3}};
    return 0;
}

std::uint32_t stageOp266(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    std::uint32_t lane1 = b[1];
    std::uint32_t lane2 = b[2];
    std::uint32_t lane3 = lane1 + b[3] + 0xb4577e33u;
    lane2 -= lane3;
    const std::uint32_t saved_lane2 = lane2;

    const std::uint32_t r1 =
        dispatchSeed(lane2 + 0x2d8b69eeu, Block16{{lane2, lane3, w0, 0x79d3a536u}});
    lane1 -= r1;
    lane3 -= lane1;
    const std::uint32_t mult = lane3 * 0x82d1afcdu + saved_lane2;
    lane1 -= wordAt(0x7f4u, lowByte(mult));
    lane3 ^= lane1;
    const std::uint32_t mixed = rotl32(lane3, 13) ^ mult;
    lane3 ^= w0;
    lane1 ^= mixed;

    b = Block16{{w0, lane1, mixed, lane3}};
    return 0;
}

std::uint32_t stageOp277(Block16& b) noexcept {
    const std::uint32_t w0 = b[0];
    const std::uint32_t w1 = b[1];
    std::uint32_t lane2 = b[2];
    std::uint32_t lane3 = b[3] + w1;
    lane2 -= lane3;

    const std::uint32_t r1 =
        dispatchSeed(lane2 - 0xaa7d86cu, Block16{{lane2, lane3, w0, 0x375691afu}});
    const std::uint32_t out1 = w1 - r1;
    lane3 ^= w0;

    b = Block16{{w0, out1, lane2, lane3}};
    return 0;
}

}  // namespace spotify::crypto::keymachine
