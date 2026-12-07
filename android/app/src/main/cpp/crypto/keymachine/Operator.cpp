#include "Operator.h"

#include "DispatchOperators.h"
#include "LeafOperators.h"
#include "Mixer.h"
#include "NamedOperators.h"
#include "StageOperators.h"

namespace spotify::crypto::keymachine {
namespace {

using OpFn = std::uint32_t (*)(Block16&) noexcept;

[[nodiscard]] OpFn namedOpFor(OpIndex op) noexcept {
    switch (op) {
        case 8: return &mix8;
        case 80: return &mix80;
        case 160: return &roundMix;
        case 161: return &mix161;
        default: return nullptr;
    }
}

[[nodiscard]] OpFn chainOpFor(OpIndex op) noexcept {
    switch (op) {
        case 0: return &dispatchOp000;
        case 1: return &dispatchOp001;
        case 7: return &stageOp007;
        case 18: return &dispatchOp018;
        case 23: return &dispatchOp023;
        case 25: return &dispatchOp025;
        case 26: return &dispatchOp026;
        case 27: return &dispatchOp027;
        case 29: return &dispatchOp029;
        case 31: return &stageOp031;
        case 38: return &dispatchOp038;
        case 50: return &dispatchOp050;
        case 52: return &stageOp052;
        case 54: return &dispatchOp054;
        case 55: return &dispatchOp055;
        case 56: return &dispatchOp056;
        case 57: return &dispatchOp057;
        case 65: return &dispatchOp065;
        case 68: return &dispatchOp068;
        case 69: return &dispatchOp069;
        case 78: return &dispatchOp078;
        case 84: return &dispatchOp084;
        case 90: return &dispatchOp090;
        case 97: return &dispatchOp097;
        case 103: return &stageOp103;
        case 107: return &dispatchOp107;
        case 112: return &dispatchOp112;
        case 117: return &dispatchOp117;
        case 122: return &dispatchOp122;
        case 123: return &dispatchOp123;
        case 126: return &stageOp126;
        case 129: return &dispatchOp129;
        case 131: return &dispatchOp131;
        case 133: return &dispatchOp133;
        case 134: return &dispatchOp134;
        case 135: return &dispatchOp135;
        case 136: return &stageOp136;
        case 140: return &dispatchOp140;
        case 150: return &dispatchOp150;
        case 163: return &dispatchOp163;
        case 165: return &stageOp165;
        case 169: return &stageOp169;
        case 172: return &dispatchOp172;
        case 173: return &dispatchOp173;
        case 177: return &dispatchOp177;
        case 178: return &dispatchOp178;
        case 179: return &dispatchOp179;
        case 180: return &stageOp180;
        case 184: return &dispatchOp184;
        case 186: return &dispatchOp186;
        case 188: return &dispatchOp188;
        case 190: return &dispatchOp190;
        case 191: return &dispatchOp191;
        case 193: return &dispatchOp193;
        case 194: return &dispatchOp194;
        case 196: return &dispatchOp196;
        case 198: return &dispatchOp198;
        case 204: return &stageOp204;
        case 207: return &dispatchOp207;
        case 208: return &dispatchOp208;
        case 218: return &dispatchOp218;
        case 219: return &dispatchOp219;
        case 224: return &dispatchOp224;
        case 225: return &dispatchOp225;
        case 233: return &dispatchOp233;
        case 235: return &dispatchOp235;
        case 238: return &stageOp238;
        case 243: return &stageOp243;
        case 247: return &dispatchOp247;
        case 249: return &dispatchOp249;
        case 250: return &dispatchOp250;
        case 252: return &dispatchOp252;
        case 254: return &dispatchOp254;
        case 255: return &dispatchOp255;
        case 256: return &dispatchOp256;
        case 261: return &dispatchOp261;
        case 262: return &stageOp262;
        case 266: return &stageOp266;
        case 268: return &dispatchOp268;
        case 270: return &dispatchOp270;
        case 272: return &dispatchOp272;
        case 273: return &dispatchOp273;
        case 277: return &stageOp277;
        case 278: return &dispatchOp278;
        default: return nullptr;
    }
}

}  // namespace

std::uint32_t applyOp(OpIndex op, Block16& block) noexcept {
    if (const OpFn chain = chainOpFor(op)) {
        return chain(block);
    }
    if (const OpFn named = namedOpFor(op)) {
        return named(block);
    }
    if (const LeafOpFn leaf = leafOperatorFor(op)) {
        return leaf(block);
    }
    return 0;
}

std::uint32_t dispatchSeed(std::uint32_t seed, Block16 block) noexcept {
    return applyOp(selectOp(seed), block);
}

Block16 evalBlock(OpIndex op, Block16 block) noexcept {
    (void)applyOp(op, block);
    return block;
}

}  // namespace spotify::crypto::keymachine
