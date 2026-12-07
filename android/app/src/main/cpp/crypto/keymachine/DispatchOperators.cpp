#include "DispatchOperators.h"

#include <initializer_list>
#include <utility>

#include "Operator.h"
#include "StaticTables.h"

namespace spotify::crypto::keymachine {

namespace {

// Every dispatcher ends the same way: two xor folds of the outer words added
// together.
std::uint32_t fold(const Block16& b) noexcept { return (b[1] ^ b[0]) + (b[3] ^ b[2]); }

// Runs the slots in order, feeding each result into the next, and folds the
// final block down to one word.
std::uint32_t runChain(Block16& b, std::initializer_list<std::uint16_t> slots) noexcept {
    for (const std::uint16_t slot : slots) {
        b = evalBlock(slot, b);
    }
    return fold(b);
}

// The block with its two outer words exchanged.
Block16 swapOuterWords(const Block16& b) noexcept {
    Block16 out = b;
    std::swap(out[0], out[1]);
    return out;
}

// Repeat-loop shape: `seed` is what the first pass is handed, every later pass
// gets the previous result as-is, and the low three bits of a shifted word of
// that fresh result say whether another pass is due.
void repeatPasses(Block16& b, std::uint16_t slot, unsigned shift, Block16 seed) noexcept {
    unsigned pass = 0;
    do {
        b = evalBlock(slot, seed);
        seed = b;
    } while (pass++ < ((b[0] >> shift) & 7u));
}

}


std::uint32_t dispatchOp000(Block16& b) noexcept {
    // The long leaf: one ARX pass over all four words with four byte-indexed
    // table lookups. Nothing here calls another slot.

    std::uint32_t d = b[1];
    std::uint32_t s = b[2];
    std::uint32_t a = b[3];
    std::uint32_t c = s ^ d;
    d += b[0];
    d += s;
    s ^= a;
    const std::uint32_t spin = rotl32(s, 8) + 0x00001a3cu;
    s += a;
    a -= d;
    std::uint32_t f = (a - 0x00003eabu) ^ spin;
    f += c;
    c = wordAt(0x7c8u, static_cast<std::uint8_t>(c & 0xffu));
    d += c;
    s += c;
    c = f ^ d;
    d &= 0xffu;
    a -= wordAt(0x5d8u, static_cast<std::uint8_t>(d));

    d = (c - 0x0a31a494u) ^ a;
    const std::uint32_t saved = d;
    a = rotl32(a, 5);
    f -= s;
    a ^= s;
    c ^= f;
    d = rotl32(a, 31) + f;          // ror 1
    f = saved ^ a;
    const std::uint32_t scaled = c * 0x6dbe09a0u;
    c += d;
    f &= 0xffu;
    d ^= wordAt(0x318u, static_cast<std::uint8_t>(f));
    a ^= scaled;
    std::uint32_t mixed = d * 0xce7811adu;
    d -= wordAt(0x7e0u, static_cast<std::uint8_t>(a & 0xffu));
    f = (saved ^ scaled) + c;

    const std::uint32_t folded = rotl32(f, 12);
    mixed += c;
    const std::uint32_t first = mixed;
    const std::uint32_t last = rotl32(mixed, 6) ^ f;
    a -= rotl32(first, 31) + folded;   // ror 1 of the first word

    b.words = {first, d, a, last};
    return fold(b);
}

std::uint32_t dispatchOp001(Block16& b) noexcept {
    // One bit of the original second word gates the first mixer.
    const bool gated = (b[1] & 0x400u) != 0;

    std::swap(b[0], b[1]);
    if (gated) {
        applyOp(127, b);
    }

    // Three slots in a row, each replacing the block with its result.
    b = evalBlock(17, b);
    b = evalBlock(111, b);
    b = evalBlock(237, b);
    return fold(b);
}

std::uint32_t dispatchOp018(Block16& b) noexcept {
    const bool gate = (b[1] & 0x10000u) != 0;

    std::swap(b[0], b[1]);
    if (gate) {
        applyOp(19, b);
    }
    b = evalBlock(125, b);
    return fold(b);
}

std::uint32_t dispatchOp029(Block16& b) noexcept {
    applyOp(37, b);
    b = evalBlock(221, b);
    return fold(b);
}

std::uint32_t dispatchOp055(Block16& b) noexcept {
    applyOp(62, b);
    b = evalBlock(101, b);
    return fold(b);
}

std::uint32_t dispatchOp050(Block16& b) noexcept {
    // One gated slot, then a repeat loop over 106 whose first pass is handed
    // the fresh block outer-words-first, then one closing slot. The closed
    // block is the next state's input.
    const bool gated = (b[1] & (1u << 25)) != 0;
    if (gated) {
        b = evalBlock(95, swapOuterWords(b));
    }
    repeatPasses(b, 106, 20, gated ? swapOuterWords(b) : b);
    b = evalBlock(41, b);
    return fold(b);
}

std::uint32_t dispatchOp054(Block16& b) noexcept {
    // A leaf, not a dispatcher: all four words are mixed in one ARX pass with
    // two byte-addressed table lookups.

    std::uint32_t d = b[0] - b[1];
    std::uint32_t c = b[1] ^ b[2];
    std::uint32_t s = b[2] + b[3];
    std::uint32_t a = b[3] + d;

    std::uint32_t e = rotl32(c, 2) + d;
    const std::uint32_t product = a * 0x090b990bu;
    a ^= wordAt(0x5a0u, static_cast<std::uint8_t>(e & 0xffu));
    const std::uint32_t carry = product + s;

    s = (s + c) & 0xffu;
    e += wordAt(0x1b0u, static_cast<std::uint8_t>(s));
    c -= product;

    std::uint32_t x = e ^ a;
    a = rotl32(a, 6) + carry;
    const std::uint32_t kept = e + c;   // saved before the mixing below
    std::uint32_t y = kept;
    y += x;
    y ^= a;
    a = rotl32(a, 25) + 0xffffa374u;
    std::uint32_t z = x + 0x00002cabu;
    z ^= a;
    x -= rotl32(kept, 23);

    c -= y;
    c -= x;
    e -= z;
    c += z;
    y ^= x;
    x ^= e;

    b.words = {e, c, y, x};
    return fold(b);
}

std::uint32_t dispatchOp068(Block16& b) noexcept {
    std::swap(b[0], b[1]);

    // The block's top three bits say how many extra passes the mixer gets; the
    // count is re-read from the fresh block after every pass.
    for (std::uint32_t pass = 0;; ++pass) {
        applyOp(211, b);
        if (pass >= ((b[0] >> 27) & 7u)) {
            break;
        }
    }

    b = evalBlock(105, b);
    return fold(b);
}

std::uint32_t dispatchOp065(Block16& b) noexcept {
    // A repeat loop entered on a swapped copy of the block, then one slot on the
    // result.
    repeatPasses(b, 61, 11, swapOuterWords(b));
    b = evalBlock(158, b);
    return fold(b);
}

std::uint32_t dispatchOp078(Block16& b) noexcept {
    applyOp(171, b);
    std::swap(b[0], b[1]);

    // The pass count lives in bits 22..24 of the first word and is re-read
    // after every pass.
    for (std::uint32_t pass = 0;; ++pass) {
        applyOp(63, b);
        if (pass >= ((b[0] >> 22) & 7u)) {
            break;
        }
    }

    b = evalBlock(216, b);
    b = evalBlock(72, b);
    return fold(b);
}

std::uint32_t dispatchOp084(Block16& b) noexcept {
    return runChain(b, {213, 274});
}

std::uint32_t dispatchOp190(Block16& b) noexcept {
    return runChain(b, {36, 145});
}

std::uint32_t dispatchOp191(Block16& b) noexcept {
    return runChain(b, {40, 59, 239});
}

std::uint32_t dispatchOp194(Block16& b) noexcept {
    return runChain(b, {201, 242});
}

std::uint32_t dispatchOp218(Block16& b) noexcept {
    return runChain(b, {110, 130});
}

std::uint32_t dispatchOp256(Block16& b) noexcept {
    // Two passes; the second one is slot zero, the first entry of the table.
    return runChain(b, {141, 0});
}

std::uint32_t dispatchOp272(Block16& b) noexcept {
    return runChain(b, {71, 9, 236});
}

std::uint32_t dispatchOp252(Block16& b) noexcept {
    return runChain(b, {54, 195, 85});
}

std::uint32_t dispatchOp235(Block16& b) noexcept {
    return runChain(b, {109, 81});
}

std::uint32_t dispatchOp233(Block16& b) noexcept {
    return runChain(b, {47, 94, 176});
}

std::uint32_t dispatchOp186(Block16& b) noexcept {
    // The third slot only runs when bit 26 of the second word is set, and it is
    // handed the swapped block.
    b = evalBlock(273, b);
    b = evalBlock(57, b);
    if ((b[1] & (1u << 26)) != 0) {
        b = evalBlock(117, swapOuterWords(b));
    }
    return fold(b);
}

// Symbolically reduced forms of slots 57, 117, and 273 (originally VM programs).
std::uint32_t dispatchOp057(Block16& b) noexcept {
    const std::uint32_t s0 = b[1] + b[0];
    const std::uint32_t s1 = (b[3] + b[2]) ^ b[1];
    const std::uint32_t t2 = (b[3] - s0) + 0x91b1929au;
    const std::uint32_t t3 = (rotl32(b[3], 25) + rotl32(s0, 12)) ^ b[2];
    const std::uint32_t t4 = (t3 * 0x2db581c0u) + s1;
    const std::uint32_t t3b = t3 - rotl32(t2, 14);
    const std::uint32_t t5 = (t4 - t3b) + 0x5c3315cfu;
    const std::uint32_t u0 = s1 + s0;
    const std::uint32_t u1 = u0 - wordAt(0x5fcu, static_cast<std::uint8_t>(t4 & 0xffu));
    const std::uint32_t u2 = wordAt(0x0d8u, static_cast<std::uint8_t>(u0 & 0xffu)) ^ t2;
    const std::uint32_t u3 = (u1 + 0x2629u) ^ t3b ^ (rotl32(u2, 18) + 0xffffa3e5u);
    const std::uint32_t u4 = t5 + wordAt(0x768u, static_cast<std::uint8_t>(u3 & 0xffu));
    const std::uint32_t u1b = (u1 - t5) + 0xffffdca9u;
    const std::uint32_t v = (rotl32(u1, 3) + u2) + rotl32(t5, 8);
    const std::uint32_t u5 = u1b ^ u3 ^ (rotl32(v, 4) + 0x6516u);
    b = Block16{{
        rotl32(u4, 19) + (u1 - t5),
        u4 - u5,
        u5 ^ (v - (u1 - t5)),
        v + rotl32(u4, 19),
    }};
    return fold(b);
}

std::uint32_t dispatchOp117(Block16& b) noexcept {
    const std::uint32_t x0 = b[0] ^ b[3];
    const std::uint32_t x1 = (b[2] * 0x6bf5fb55u) + b[1];
    const std::uint32_t x2 = x0 ^ x1;
    const std::uint32_t x3 = x0 + b[2];
    const std::uint32_t y0 = rotl32(x2, 23) + x3;
    const std::uint32_t y1 = rotl32(x3, 18) ^ x1;
    const std::uint32_t y2 = y1 - y0;
    const std::uint32_t z0 = x2 - ((rotl32(y1, 5) + 0xffff8f9du) ^ (y0 + 0xffffa49fu));
    const std::uint32_t z1 = y0 - rotl32(z0, 26);
    const std::uint32_t z2 = z0 - y2;
    const std::uint32_t w1 = ((rotl32(z1, 15) + 0x50ebu) ^ (z2 + 0xffff8a09u)) + y2;
    const std::uint32_t w2 = z1 + z2;
    const std::uint32_t w3 = ((rotl32(w1, 16) + 0x5be5u) ^ (w2 + 0x62c2u)) + z2;
    b = Block16{{b[0], w1, w2, w3}};
    return fold(b);
}

std::uint32_t dispatchOp273(Block16& b) noexcept {
    const std::uint32_t w0 = (b[2] + b[1]) ^ b[0];
    const std::uint32_t w1 = b[1] - rotl32(b[2], 14);
    const std::uint32_t w2 = b[2] + wordAt(0x6c4u, static_cast<std::uint8_t>(b[3] & 0xffu));
    const std::uint32_t w3 = b[3] ^ wordAt(0x72cu, static_cast<std::uint8_t>(w0 & 0xffu));
    b = Block16{{w0, w1, w2, w3}};
    return fold(b);
}

std::uint32_t dispatchOp219(Block16& b) noexcept {
    std::uint32_t gateWord = b[0];
    if ((b[1] & 0x10u) != 0) {
        // The gate exchanges the first two words going in, and the handler
        // re-reads them in that exchanged order afterwards.
        std::swap(b[0], b[1]);
        applyOp(161, b);
        std::swap(b[0], b[1]);
        gateWord = b[0];
    }

    if ((gateWord & (1u << 26)) != 0) {
        b = evalBlock(80, b);
    }

    b = evalBlock(8, b);
    return fold(b);
}

std::uint32_t dispatchOp133(Block16& b) noexcept {
    applyOp(79, b);

    // The first gate works on a copy with its first two words exchanged; the
    // exchange only ever lives in registers, never in the block itself.
    std::uint32_t gate = b[0];
    Block16 args = b;
    if ((b[1] & (1u << 20)) != 0) {
        Block16 in = b;
        std::swap(in[0], in[1]);
        b = evalBlock(269, in);
        gate = b[1];
        args = b;
        std::swap(args[0], args[1]);
    }

    if ((gate & (1u << 19)) != 0) {
        b = evalBlock(260, args);
    }
    return fold(b);
}

std::uint32_t dispatchOp261(Block16& b) noexcept {
    // The exchange happens on every path; only the first pass is gated.
    const bool gated = (b[1] & 0x10u) != 0;
    std::swap(b[0], b[1]);

    if (gated) {
        applyOp(13, b);
    }
    b = evalBlock(154, b);
    b = evalBlock(253, b);
    return fold(b);
}

std::uint32_t dispatchOp193(Block16& b) noexcept {
    const bool gated = (b[1] & (1u << 26)) != 0;
    std::swap(b[0], b[1]);

    if (gated) {
        applyOp(230, b);
    }
    b = evalBlock(222, b);
    return fold(b);
}

std::uint32_t dispatchOp224(Block16& b) noexcept {
    std::uint32_t gate = b[0];
    Block16 args = b;

    if ((b[1] & (1u << 11)) != 0) {
        Block16 in = b;
        std::swap(in[0], in[1]);
        b = evalBlock(155, in);
        gate = b[1];
        args = b;
        std::swap(args[0], args[1]);
    }

    if ((gate & (1u << 8)) != 0) {
        b = evalBlock(182, args);
    }
    return fold(b);
}

std::uint32_t dispatchOp023(Block16& b) noexcept {
    Block16 in = swapOuterWords(b);
    if ((b[1] & 0x10u) != 0) {
        in = evalBlock(16, in);
    }
    b = evalBlock(271, in);
    repeatPasses(b, 234, 25, swapOuterWords(b));

    // The last gate decides whether the closing slot sees the block raw (when
    // the slot before it ran) or still swapped.
    if ((b[1] & 0x40u) != 0) {
        b = evalBlock(265, swapOuterWords(b));
        b = evalBlock(5, b);
    } else {
        b = evalBlock(5, swapOuterWords(b));
    }
    return fold(b);
}

std::uint32_t dispatchOp135(Block16& b) noexcept {
    b = evalBlock(167, b);
    Block16 seed = b;
    if ((b[1] & 2u) != 0) {
        b = evalBlock(170, swapOuterWords(b));
        seed = swapOuterWords(b);
    }
    repeatPasses(b, 43, 1, seed);
    return fold(b);
}

std::uint32_t dispatchOp173(Block16& b) noexcept {
    // Two gated slots (bit 27 of w1, then bit 17 of the fresh w1), a repeat loop
    // over 75 with the count in bits 12..14, and one closing slot. Slot 162
    // takes its words outer-first and hands them back the same way, so the
    // exchange has to be undone before the loop.
    // Slot 153 is optional, but the exchange it is handed is what slot 99 reads
    // either way: the gated call only ever replaces the already-swapped block.
    const Block16 swapped = swapOuterWords(b);
    b = ((b[1] & (1u << 27)) != 0) ? evalBlock(153, swapped) : swapped;
    b = evalBlock(99, b);
    if ((b[1] & (1u << 17)) != 0) {
        b = evalBlock(162, swapOuterWords(b));
        b = swapOuterWords(b);
    }
    repeatPasses(b, 75, 12, b);
    b = evalBlock(174, b);
    return fold(b);
}

std::uint32_t dispatchOp178(Block16& b) noexcept {
    b = evalBlock(212, b);
    Block16 seed = b;
    if ((b[1] & (1u << 17)) != 0) {
        b = evalBlock(6, swapOuterWords(b));
        seed = swapOuterWords(b);
    }
    repeatPasses(b, 49, 24, seed);
    b = evalBlock(64, b);
    return fold(b);
}

std::uint32_t dispatchOp255(Block16& b) noexcept {
    b = evalBlock(240, b);
    repeatPasses(b, 132, 29, swapOuterWords(b));
    repeatPasses(b, 58, 13, swapOuterWords(b));
    return fold(b);
}

std::uint32_t dispatchOp196(Block16& b) noexcept {
    Block16 seed = b;
    if ((b[1] & (1u << 27)) != 0) {
        b = evalBlock(114, swapOuterWords(b));
        seed = swapOuterWords(b);
    }
    repeatPasses(b, 143, 18, seed);
    if ((b[1] & (1u << 28)) != 0) {
        b = evalBlock(115, swapOuterWords(b));
    }
    return fold(b);
}

std::uint32_t dispatchOp207(Block16& b) noexcept {
    b = evalBlock(276, b);
    b = evalBlock(77, b);

    // One gate turns on the middle slot, and its swapped argument is what the
    // next slot sees when the gate stays shut.
    Block16 in = swapOuterWords(b);
    if ((b[1] & (1u << 22)) != 0) {
        b = evalBlock(2, in);
        in = b;
    }
    b = evalBlock(83, in);
    b = evalBlock(70, b);
    return fold(b);
}

std::uint32_t dispatchOp208(Block16& b) noexcept {
    Block16 seed = b;
    if ((b[1] & 0x40u) != 0) {
        b = evalBlock(206, swapOuterWords(b));
        seed = swapOuterWords(b);
    }
    repeatPasses(b, 152, 27, seed);
    if ((b[1] & (1u << 26)) != 0) {
        b = evalBlock(21, swapOuterWords(b));
    }
    return fold(b);
}

std::uint32_t dispatchOp172(Block16& b) noexcept {
    b = evalBlock(185, b);
    Block16 in = b;
    std::uint32_t gateWord = b[0];
    bool swapped = false;
    if ((b[1] & 2u) != 0) {
        b = evalBlock(86, swapOuterWords(b));
        in = swapOuterWords(b);
        gateWord = b[1];
        swapped = true;
    }
    // The closing slot keeps the swapped order the first gate left behind,
    // unless the middle slot ran and handed back a plain block.
    if ((gateWord & (1u << 16)) != 0) {
        b = evalBlock(209, in);
        in = b;
    } else if (swapped) {
        in = swapOuterWords(b);
    }
    b = evalBlock(82, in);
    return fold(b);
}

std::uint32_t dispatchOp179(Block16& b) noexcept {
    b = evalBlock(202, b);
    b = evalBlock(156, b);
    repeatPasses(b, 275, 26, swapOuterWords(b));
    return fold(b);
}

std::uint32_t dispatchOp250(Block16& b) noexcept {
    b = evalBlock(96, b);
    Block16 seed = b;
    if ((b[1] & (1u << 16)) != 0) {
        b = evalBlock(14, swapOuterWords(b));
        seed = swapOuterWords(b);
    }
    repeatPasses(b, 138, 0, seed);
    return fold(b);
}

std::uint32_t dispatchOp123(Block16& b) noexcept {
    b = evalBlock(147, b);
    b = evalBlock(146, b);
    repeatPasses(b, 128, 27, swapOuterWords(b));
    return fold(b);
}

std::uint32_t dispatchOp131(Block16& b) noexcept {
    repeatPasses(b, 223, 10, swapOuterWords(b));
    b = evalBlock(51, b);
    if ((b[1] & (1u << 22)) != 0) {
        b = evalBlock(203, swapOuterWords(b));
    }
    return fold(b);
}

std::uint32_t dispatchOp163(Block16& b) noexcept {
    // The first gate hands its callee the outer words swapped, and the rest of
    // the body keeps reading the block in that same swapped order. The second
    // gate then tests a different word depending on whether that first slot ran.
    Block16 in = b;
    std::uint32_t gateWord = b[0];
    if ((b[1] & 0x8000u) != 0) {
        b = evalBlock(144, swapOuterWords(b));
        in = swapOuterWords(b);
        gateWord = b[1];
    }
    if ((gateWord & 2u) != 0) {
        b = evalBlock(168, in);
        in = b;
    }
    b = evalBlock(73, in);
    return fold(b);
}

std::uint32_t dispatchOp107(Block16& b) noexcept {
    // A bit of the second word decides whether the first slot runs at all; it
    // sees the swapped copy, and its result is what the rest of the chain eats.
    Block16 in = swapOuterWords(b);
    if ((b[1] & (1u << 24)) != 0) {
        in = evalBlock(228, in);
    }
    b = in;
    return runChain(b, {121, 100, 187});
}

std::uint32_t dispatchOp112(Block16& b) noexcept {
    // Two repeat loops back to back, each entered on a swapped copy of the block
    // and each re-reading its pass count from the fresh result.
    repeatPasses(b, 160, 19, swapOuterWords(b));
    repeatPasses(b, 244, 20, swapOuterWords(b));
    return fold(b);
}

std::uint32_t dispatchOp134(Block16& b) noexcept {
    // One repeat loop entered on a swapped copy of the block, then a single slot
    // on the result.
    repeatPasses(b, 263, 20, swapOuterWords(b));
    b = evalBlock(264, b);
    return fold(b);
}

std::uint32_t dispatchOp140(Block16& b) noexcept {
    // Two repeat loops, each entered on a swapped copy of the block and each
    // handing the next pass the previous result.
    repeatPasses(b, 113, 2, swapOuterWords(b));
    repeatPasses(b, 22, 4, swapOuterWords(b));

    // A last slot runs only when bit 26 of the second word is set, on the
    // swapped block.
    if ((b[1] & (1u << 26)) != 0) {
        b = evalBlock(232, swapOuterWords(b));
    }
    return fold(b);
}

std::uint32_t dispatchOp150(Block16& b) noexcept {
    repeatPasses(b, 227, 10, swapOuterWords(b));
    b = evalBlock(259, b);
    return fold(b);
}

std::uint32_t dispatchOp268(Block16& b) noexcept {
    applyOp(231, b);

    // The gate swaps the outer words of the block before handing it on, and the
    // result of that slot is itself swapped back for the repeat loop.
    Block16 in = b;
    if ((b[1] & (1u << 16)) != 0) {
        b = evalBlock(258, swapOuterWords(b));
        in = swapOuterWords(b);
    }

    unsigned pass = 0;
    do {
        b = evalBlock(92, in);
        in = b;
    } while (pass++ < (b[0] >> 31));
    return fold(b);
}

std::uint32_t dispatchOp270(Block16& b) noexcept {
    repeatPasses(b, 91, 4, swapOuterWords(b));
    b = evalBlock(139, b);
    return fold(b);
}

std::uint32_t dispatchOp090(Block16& b) noexcept {
    applyOp(39, b);
    applyOp(229, b);
    return fold(b);
}

std::uint32_t dispatchOp177(Block16& b) noexcept {
    // Two unconditional slots, then a slot that only runs when bit 14 of the
    // fresh w1 is set; that one is handed the outer words exchanged.
    b = evalBlock(116, b);
    b = evalBlock(28, b);
    if ((b[1] & (1u << 14)) != 0) {
        b = evalBlock(157, swapOuterWords(b));
    }
    return fold(b);
}

std::uint32_t dispatchOp184(Block16& b) noexcept {
    b = evalBlock(137, b);
    b = evalBlock(142, b);
    return fold(b);
}

std::uint32_t dispatchOp025(Block16& b) noexcept {
    // Slot 42 hands its words back exchanged and the code reloads them, so the
    // whole rest of this run works on exchanged words: bit 28 of w1 gates the
    // guard slot, and slot 44 reads them exchanged too. Without slot 42 the run
    // stays in reading order and bit 28 of w0 does the gating.
    b = evalBlock(267, b);
    if ((b[1] & (1u << 23)) != 0) {
        b = evalBlock(42, swapOuterWords(b));
        if ((b[1] & (1u << 28)) != 0) {
            b = evalBlock(181, swapOuterWords(b));
        } else {
            b = swapOuterWords(b);
        }
    } else if ((b[0] & (1u << 28)) != 0) {
        b = evalBlock(181, b);
    }
    b = evalBlock(44, b);
    return fold(b);
}

std::uint32_t dispatchOp026(Block16& b) noexcept {
    // Three repeat loops in a row, each entered on a fresh exchange of the block
    // and each with its own count field: bits 18..20, 25..27, then 21..23.
    repeatPasses(b, 183, 18, swapOuterWords(b));
    repeatPasses(b, 3, 25, swapOuterWords(b));
    repeatPasses(b, 93, 21, swapOuterWords(b));
    return fold(b);
}

std::uint32_t dispatchOp247(Block16& b) noexcept {
    b = evalBlock(248, b);
    b = evalBlock(11, b);
    b = evalBlock(200, b);
    return fold(b);
}

std::uint32_t dispatchOp027(Block16& b) noexcept {
    b = evalBlock(257, b);
    repeatPasses(b, 32, 20, swapOuterWords(b));
    return fold(b);
}

std::uint32_t dispatchOp129(Block16& b) noexcept {
    // A leaf in place, then a gate read from its result: when the gate bit is
    // set the gated slot runs on the exchanged block and its result continues;
    // when it is clear, that exchanged block is what continues.
    applyOp(24, b);
    const Block16 exchanged = swapOuterWords(b);
    b = ((b[1] >> 22) & 1u) != 0 ? evalBlock(189, exchanged) : exchanged;
    b = evalBlock(159, b);
    return fold(b);
}

std::uint32_t dispatchOp254(Block16& b) noexcept {
    // An exchanged block into one gate, a closing leaf, then two more gates. The
    // third gate loads its words in a different order depending on whether the
    // second one fired, so both its test word and the block it hands on follow
    // that branch.
    const Block16 exchanged = swapOuterWords(b);
    b = ((b[1] >> 8) & 1u) != 0 ? evalBlock(60, exchanged) : exchanged;
    b = evalBlock(102, b);
    const bool second = ((b[1] >> 17) & 1u) != 0;
    if (second) {
        b = evalBlock(108, swapOuterWords(b));
    }
    const Block16 third = second ? swapOuterWords(b) : b;
    if (((third[0] >> 19) & 1u) != 0) {
        b = evalBlock(53, third);
    }
    return fold(b);
}

std::uint32_t dispatchOp225(Block16& b) noexcept {
    // Two repeat loops in a row: the first entered on an exchanged block and
    // counted by bits 16..18 of word 0, the second entered on an exchange of
    // that result and counted by bits 0..2 of word 0.
    repeatPasses(b, 151, 16, swapOuterWords(b));
    repeatPasses(b, 104, 0, swapOuterWords(b));
    return fold(b);
}

std::uint32_t dispatchOp038(Block16& b) noexcept {
    b = evalBlock(66, b);
    bool swapped = false;
    if ((b[1] & (1u << 29)) != 0) {
        b = evalBlock(148, swapOuterWords(b));
        swapped = true;
    }
    const Block16 second = swapped ? swapOuterWords(b) : b;
    if ((second[0] & (1u << 26)) != 0) {
        b = evalBlock(119, second);
    }
    return fold(b);
}

std::uint32_t dispatchOp056(Block16& b) noexcept {
    const Block16 exchanged = swapOuterWords(b);
    b = (b[1] & 0x80u) != 0 ? evalBlock(217, exchanged) : exchanged;
    return runChain(b, {67, 215, 12});
}

std::uint32_t dispatchOp069(Block16& b) noexcept {
    b = evalBlock(20, b);
    b = evalBlock(197, b);
    b = evalBlock(210, b);
    if ((b[1] & (1u << 22)) != 0) {
        b = evalBlock(205, swapOuterWords(b));
    }
    return fold(b);
}

std::uint32_t dispatchOp097(Block16& b) noexcept {
    b = evalBlock(87, b);
    b = evalBlock(246, b);
    repeatPasses(b, 199, 4, swapOuterWords(b));
    return runChain(b, {245, 226});
}

std::uint32_t dispatchOp122(Block16& b) noexcept {
    return runChain(b, {98, 220});
}

std::uint32_t dispatchOp188(Block16& b) noexcept {
    b = evalBlock(149, b);
    b = evalBlock(124, b);
    if ((b[1] & (1u << 23)) != 0) {
        b = evalBlock(45, swapOuterWords(b));
    }
    return fold(b);
}

std::uint32_t dispatchOp198(Block16& b) noexcept {
    repeatPasses(b, 251, 31, swapOuterWords(b));
    repeatPasses(b, 48, 8, swapOuterWords(b));
    repeatPasses(b, 10, 18, swapOuterWords(b));
    return fold(b);
}

std::uint32_t dispatchOp249(Block16& b) noexcept {
    b = evalBlock(175, b);
    b = evalBlock(30, b);
    repeatPasses(b, 241, 10, swapOuterWords(b));
    return fold(b);
}

std::uint32_t dispatchOp278(Block16& b) noexcept {
    Block16 in = b;
    if ((b[1] & 1u) != 0) {
        b = evalBlock(76, swapOuterWords(b));
        in = swapOuterWords(b);
    }
    if ((in[0] & (1u << 24)) != 0) {
        in = evalBlock(89, in);
    }
    b = evalBlock(166, in);
    repeatPasses(b, 74, 28, swapOuterWords(b));
    return fold(b);
}

}  // namespace spotify::crypto::keymachine
