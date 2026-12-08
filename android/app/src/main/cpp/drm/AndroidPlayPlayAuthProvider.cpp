#include "AndroidPlayPlayAuthProvider.h"

#include "../ProtobufWireHelper.h"

#include <mbedtls/sha1.h>
#include <mbedtls/sha256.h>

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <future>
#include <unistd.h>
#include <vector>

#ifdef __ANDROID__
#include <android/log.h>
#include <sys/system_properties.h>
#define APPA_LOG_TAG "MusifyAndroidAuth"
#define APPA_LOGI(...) __android_log_print(ANDROID_LOG_INFO, APPA_LOG_TAG, __VA_ARGS__)
#define APPA_LOGW(...) __android_log_print(ANDROID_LOG_WARN, APPA_LOG_TAG, __VA_ARGS__)
#else
#define APPA_LOGI(...) ((void)0)
#define APPA_LOGW(...) ((void)0)
#endif

namespace spotify::drm {
namespace {

constexpr const char* kAndroidClientId = "9a8d2f0ce77a4e248bb71fefcb557637";
constexpr const char* kAndroidClientVersion = "9.1.92.3058";
constexpr const char* kAndroidUserAgent = "Spotify/9.1.92.3058 Android/29 (Pixel 4 XL)";
constexpr const char* kAndroidRedirectUri =
    "https://auth-callback.spotify.com/r/android/music/login";
constexpr const char* kOAuthAuthorizeUrl = "https://accounts.spotify.com/oauth2/v2/auth";
constexpr const char* kOAuthTokenUrl = "https://accounts.spotify.com/api/token";
constexpr const char* kClientTokenUrl = "https://clienttoken.spotify.com/v1/clienttoken";

constexpr int32_t kScreenWidthPx = 1080;
constexpr int32_t kScreenHeightPx = 2400;
constexpr int32_t kScreenDensityDpi = 440;
constexpr const char* kAndroidOsVersion = "10";
constexpr int32_t kAndroidApiLevel = 29;
constexpr const char* kAndroidDeviceModel = "Pixel 4 XL";
constexpr const char* kAndroidDeviceBrand = "Google";

constexpr int kClientTokenResponseGranted = 1;
constexpr int kClientTokenResponseChallenges = 2;
constexpr int kChallengeTypeHashCash = 3;
constexpr uint64_t kMaxHashCashIterations = 25000000ULL;

constexpr auto kAccessExpiryMargin = std::chrono::seconds(90);
constexpr auto kClientTokenExpiryMargin = std::chrono::seconds(300);
constexpr int64_t kDefaultAccessTtlSeconds = 3600;
constexpr int64_t kDefaultClientTokenTtlSeconds = 1209600;

void encodeVarintField(std::vector<uint8_t>& buf, uint32_t field_num, uint64_t val) {
    player::encode_varint(buf, (field_num << 3U) | 0U);
    player::encode_varint(buf, val);
}

bool readCsprngBytes(uint8_t* out, size_t len) {
    if (!out || len == 0) return false;
    const int fd = ::open("/dev/urandom", O_RDONLY);
    if (fd < 0) return false;

    size_t offset = 0;
    while (offset < len) {
        const ssize_t n = ::read(fd, out + offset, len - offset);
        if (n <= 0) {
            ::close(fd);
            return false;
        }
        offset += static_cast<size_t>(n);
    }
    ::close(fd);
    return true;
}

std::string generateHexDeviceId() {
    std::array<uint8_t, 20> raw{};
    if (!readCsprngBytes(raw.data(), raw.size())) {
        return {};
    }
    std::string hex;
    hex.reserve(40);
    for (const uint8_t b : raw) {
        char pair[3]{};
        std::snprintf(pair, sizeof(pair), "%02x", b);
        hex.append(pair, 2);
    }
    return hex;
}

std::string base64UrlNoPadEncode(const uint8_t* data, size_t len) {
    static constexpr char kAlphabet[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    std::string out;
    out.reserve(((len + 2U) / 3U) * 4U);
    for (size_t i = 0; i < len; i += 3U) {
        const uint32_t b0 = data[i];
        const bool has1 = (i + 1U) < len;
        const bool has2 = (i + 2U) < len;
        const uint32_t b1 = has1 ? data[i + 1U] : 0U;
        const uint32_t b2 = has2 ? data[i + 2U] : 0U;
        const uint32_t triple = (b0 << 16U) | (b1 << 8U) | b2;

        out.push_back(kAlphabet[(triple >> 18U) & 0x3FU]);
        out.push_back(kAlphabet[(triple >> 12U) & 0x3FU]);
        if (has1) out.push_back(kAlphabet[(triple >> 6U) & 0x3FU]);
        if (has2) out.push_back(kAlphabet[triple & 0x3FU]);
    }
    return out;
}

bool generatePkcePair(std::string& out_verifier, std::string& out_challenge) {
    std::array<uint8_t, 32> rng{};
    if (!readCsprngBytes(rng.data(), rng.size())) {
        return false;
    }
    out_verifier = base64UrlNoPadEncode(rng.data(), rng.size());

    std::array<uint8_t, 32> sha256{};
    if (mbedtls_sha256(reinterpret_cast<const unsigned char*>(out_verifier.data()),
                       out_verifier.size(),
                       sha256.data(),
                       0) != 0) {
        return false;
    }
    out_challenge = base64UrlNoPadEncode(sha256.data(), sha256.size());
    return !out_verifier.empty() && !out_challenge.empty();
}

std::string urlEncode(std::string_view value) {
    static constexpr char kHex[] = "0123456789ABCDEF";
    std::string out;
    out.reserve(value.size() * 2U);
    for (const unsigned char c : value) {
        const bool unreserved =
            (c >= 'A' && c <= 'Z') ||
            (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') ||
            c == '-' || c == '_' || c == '.' || c == '~';
        if (unreserved) {
            out.push_back(static_cast<char>(c));
        } else {
            out.push_back('%');
            out.push_back(kHex[(c >> 4U) & 0x0FU]);
            out.push_back(kHex[c & 0x0FU]);
        }
    }
    return out;
}

int hexVal(char c) noexcept {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

std::string urlDecode(std::string_view value) {
    std::string out;
    out.reserve(value.size());
    for (size_t i = 0; i < value.size(); ++i) {
        if (value[i] == '%' && i + 2 < value.size()) {
            const int hi = hexVal(value[i + 1]);
            const int lo = hexVal(value[i + 2]);
            if (hi >= 0 && lo >= 0) {
                out.push_back(static_cast<char>((hi << 4) | lo));
                i += 2;
                continue;
            }
        } else if (value[i] == '+') {
            out.push_back(' ');
            continue;
        }
        out.push_back(value[i]);
    }
    return out;
}

bool decodeHexBytes(std::string_view hex, std::vector<uint8_t>& out) {
    if (hex.empty() || (hex.size() % 2U) != 0) {
        return false;
    }
    out.clear();
    out.reserve(hex.size() / 2U);
    for (size_t i = 0; i < hex.size(); i += 2U) {
        const int hi = hexVal(hex[i]);
        const int lo = hexVal(hex[i + 1]);
        if (hi < 0 || lo < 0) return false;
        out.push_back(static_cast<uint8_t>((hi << 4) | lo));
    }
    return true;
}

std::string normalizeSpDcCookie(std::string_view raw) {
    size_t start = 0;
    while (start < raw.size() && std::isspace(static_cast<unsigned char>(raw[start]))) ++start;
    size_t end = raw.size();
    while (end > start && std::isspace(static_cast<unsigned char>(raw[end - 1]))) --end;
    std::string trimmed(raw.substr(start, end - start));

    const size_t eq_pos = trimmed.find("sp_dc=");
    if (eq_pos != std::string::npos) {
        std::string rest = trimmed.substr(eq_pos + 6);
        const size_t semi = rest.find(';');
        if (semi != std::string::npos) {
            rest.resize(semi);
        }
        return rest;
    }
    const size_t semi = trimmed.find(';');
    if (semi != std::string::npos) {
        trimmed.resize(semi);
    }
    return trimmed;
}

std::string extractQueryParam(std::string_view url, std::string_view target_key) {
    const size_t qm = url.find('?');
    if (qm == std::string_view::npos) return {};
    std::string_view query = url.substr(qm + 1);
    const size_t hash = query.find('#');
    if (hash != std::string_view::npos) {
        query = query.substr(0, hash);
    }

    size_t pos = 0;
    while (pos <= query.size()) {
        const size_t amp = query.find('&', pos);
        const std::string_view pair = (amp == std::string_view::npos)
            ? query.substr(pos)
            : query.substr(pos, amp - pos);
        const size_t eq = pair.find('=');
        if (eq != std::string_view::npos && pair.substr(0, eq) == target_key) {
            return urlDecode(pair.substr(eq + 1));
        }
        if (amp == std::string_view::npos) break;
        pos = amp + 1;
    }
    return {};
}

bool findJsonFieldValuePos(std::string_view json, std::string_view key, size_t& out_val_pos) {
    const std::string needle = "\"" + std::string(key) + "\"";
    size_t pos = 0;
    while (pos < json.size()) {
        const size_t found = json.find(needle, pos);
        if (found == std::string_view::npos) return false;
        size_t cur = found + needle.size();
        while (cur < json.size() && std::isspace(static_cast<unsigned char>(json[cur]))) ++cur;
        if (cur < json.size() && json[cur] == ':') {
            ++cur;
            while (cur < json.size() && std::isspace(static_cast<unsigned char>(json[cur]))) ++cur;
            out_val_pos = cur;
            return true;
        }
        pos = found + needle.size();
    }
    return false;
}

bool parseJsonStringField(std::string_view json, std::string_view key, std::string& out_value) {
    size_t cur = 0;
    if (!findJsonFieldValuePos(json, key, cur)) return false;
    if (cur >= json.size() || json[cur] != '"') return false;
    ++cur;

    std::string result;
    while (cur < json.size()) {
        const char ch = json[cur++];
        if (ch == '"') {
            out_value = std::move(result);
            return true;
        }
        if (ch == '\\') {
            if (cur >= json.size()) return false;
            const char esc = json[cur++];
            switch (esc) {
                case '"':
                case '\\':
                case '/':
                    result.push_back(esc);
                    break;
                case 'b': result.push_back('\b'); break;
                case 'f': result.push_back('\f'); break;
                case 'n': result.push_back('\n'); break;
                case 'r': result.push_back('\r'); break;
                case 't': result.push_back('\t'); break;
                default: result.push_back(esc); break;
            }
        } else {
            result.push_back(ch);
        }
    }
    return false;
}

bool parseJsonInt64Field(std::string_view json, std::string_view key, int64_t& out_value) {
    size_t cur = 0;
    if (!findJsonFieldValuePos(json, key, cur) || cur >= json.size()) return false;
    bool neg = false;
    if (json[cur] == '-') {
        neg = true;
        ++cur;
    }
    if (cur >= json.size() || !std::isdigit(static_cast<unsigned char>(json[cur]))) return false;
    int64_t acc = 0;
    while (cur < json.size() && std::isdigit(static_cast<unsigned char>(json[cur]))) {
        acc = (acc * 10) + (json[cur] - '0');
        ++cur;
    }
    out_value = neg ? -acc : acc;
    return true;
}

std::vector<uint8_t> buildInitialClientTokenRequest(const std::string& device_id) {
    std::vector<uint8_t> display_dims;
    encodeVarintField(display_dims, 1, static_cast<uint64_t>(kScreenWidthPx));
    encodeVarintField(display_dims, 2, static_cast<uint64_t>(kScreenHeightPx));
    encodeVarintField(display_dims, 3, static_cast<uint64_t>(kScreenDensityDpi));

    std::vector<uint8_t> android_data;
    player::encode_submessage_field(android_data, 1, display_dims);
    player::encode_string_field(android_data, 2, kAndroidOsVersion);
    encodeVarintField(android_data, 3, static_cast<uint64_t>(kAndroidApiLevel));
    player::encode_string_field(android_data, 4, kAndroidDeviceModel);
    player::encode_string_field(android_data, 5, kAndroidDeviceBrand);

    std::vector<uint8_t> platform_data;
    player::encode_submessage_field(platform_data, 1, android_data);

    std::vector<uint8_t> sdk_data;
    player::encode_submessage_field(sdk_data, 1, platform_data);
    player::encode_string_field(sdk_data, 2, device_id);

    std::vector<uint8_t> client_data;
    player::encode_string_field(client_data, 1, kAndroidClientVersion);
    player::encode_string_field(client_data, 2, kAndroidClientId);
    player::encode_submessage_field(client_data, 3, sdk_data);

    std::vector<uint8_t> req;
    encodeVarintField(req, 1, 1ULL);
    player::encode_submessage_field(req, 2, client_data);
    return req;
}

std::vector<uint8_t> buildChallengeAnswersRequest(const std::string& state,
                                                  const std::string& suffix_hex) {
    std::vector<uint8_t> hashcash_answer;
    player::encode_string_field(hashcash_answer, 1, suffix_hex);

    std::vector<uint8_t> challenge_answer;
    encodeVarintField(challenge_answer, 1, static_cast<uint64_t>(kChallengeTypeHashCash));
    player::encode_submessage_field(challenge_answer, 4, hashcash_answer);

    std::vector<uint8_t> answers_payload;
    player::encode_string_field(answers_payload, 1, state);
    player::encode_submessage_field(answers_payload, 2, challenge_answer);

    std::vector<uint8_t> req;
    encodeVarintField(req, 1, 2ULL);
    player::encode_submessage_field(req, 3, answers_payload);
    return req;
}

struct ParsedClientTokenResponse {
    uint64_t response_type{0};
    std::string granted_token;
    int64_t expires_after_seconds{0};
    std::string challenge_state;
    uint64_t hashcash_length{0};
    std::string hashcash_prefix;
};

bool parseGrantedTokenSubmsg(const uint8_t* ptr,
                             const uint8_t* end,
                             std::string& out_token,
                             int64_t& out_expires_sec) {
    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t fn = static_cast<uint32_t>(tag >> 3U);
        const uint32_t wt = static_cast<uint32_t>(tag & 0x07U);
        if (fn == 1 && wt == 2) {
            uint64_t len = 0;
            if (!player::decode_varint(ptr, end, len) || !player::has_bytes(ptr, end, len)) {
                return false;
            }
            out_token.assign(reinterpret_cast<const char*>(ptr), static_cast<size_t>(len));
            ptr += static_cast<size_t>(len);
        } else if (fn == 2 && wt == 0) {
            uint64_t v = 0;
            if (!player::decode_varint(ptr, end, v)) return false;
            out_expires_sec = static_cast<int64_t>(v);
        } else if (!player::skip_field(ptr, end, wt)) {
            return false;
        }
    }
    return !out_token.empty();
}

bool parseHashCashParamsSubmsg(const uint8_t* ptr,
                               const uint8_t* end,
                               uint64_t& out_length,
                               std::string& out_prefix) {
    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t fn = static_cast<uint32_t>(tag >> 3U);
        const uint32_t wt = static_cast<uint32_t>(tag & 0x07U);
        if (fn == 1 && wt == 0) {
            if (!player::decode_varint(ptr, end, out_length)) return false;
        } else if (fn == 2 && wt == 2) {
            uint64_t len = 0;
            if (!player::decode_varint(ptr, end, len) || !player::has_bytes(ptr, end, len)) {
                return false;
            }
            out_prefix.assign(reinterpret_cast<const char*>(ptr), static_cast<size_t>(len));
            ptr += static_cast<size_t>(len);
        } else if (!player::skip_field(ptr, end, wt)) {
            return false;
        }
    }
    return out_length > 0 && !out_prefix.empty();
}

bool parseChallengeSubmsg(const uint8_t* ptr,
                          const uint8_t* end,
                          uint64_t& out_length,
                          std::string& out_prefix) {
    uint64_t type = 0;
    bool got_hc = false;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t fn = static_cast<uint32_t>(tag >> 3U);
        const uint32_t wt = static_cast<uint32_t>(tag & 0x07U);
        if (fn == 1 && wt == 0) {
            if (!player::decode_varint(ptr, end, type)) return false;
        } else if (fn == 4 && wt == 2) {
            uint64_t len = 0;
            if (!player::decode_varint(ptr, end, len) || !player::has_bytes(ptr, end, len)) {
                return false;
            }
            const size_t slen = static_cast<size_t>(len);
            got_hc = parseHashCashParamsSubmsg(ptr, ptr + slen, out_length, out_prefix);
            ptr += slen;
        } else if (!player::skip_field(ptr, end, wt)) {
            return false;
        }
    }
    return type == static_cast<uint64_t>(kChallengeTypeHashCash) && got_hc;
}

bool parseChallengesResponseSubmsg(const uint8_t* ptr,
                                   const uint8_t* end,
                                   ParsedClientTokenResponse& out) {
    bool found_hashcash = false;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t fn = static_cast<uint32_t>(tag >> 3U);
        const uint32_t wt = static_cast<uint32_t>(tag & 0x07U);
        if (fn == 1 && wt == 2) {
            uint64_t len = 0;
            if (!player::decode_varint(ptr, end, len) || !player::has_bytes(ptr, end, len)) {
                return false;
            }
            out.challenge_state.assign(reinterpret_cast<const char*>(ptr), static_cast<size_t>(len));
            ptr += static_cast<size_t>(len);
        } else if (fn == 2 && wt == 2) {
            uint64_t len = 0;
            if (!player::decode_varint(ptr, end, len) || !player::has_bytes(ptr, end, len)) {
                return false;
            }
            const size_t slen = static_cast<size_t>(len);
            if (!found_hashcash) {
                uint64_t hc_len = 0;
                std::string hc_prefix;
                if (parseChallengeSubmsg(ptr, ptr + slen, hc_len, hc_prefix)) {
                    out.hashcash_length = hc_len;
                    out.hashcash_prefix = std::move(hc_prefix);
                    found_hashcash = true;
                }
            }
            ptr += slen;
        } else if (!player::skip_field(ptr, end, wt)) {
            return false;
        }
    }
    return !out.challenge_state.empty() && found_hashcash;
}

bool parseClientTokenResponse(const std::vector<uint8_t>& body, ParsedClientTokenResponse& out) {
    const uint8_t* ptr = body.data();
    const uint8_t* end = body.data() + body.size();
    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t fn = static_cast<uint32_t>(tag >> 3U);
        const uint32_t wt = static_cast<uint32_t>(tag & 0x07U);
        if (fn == 1 && wt == 0) {
            if (!player::decode_varint(ptr, end, out.response_type)) return false;
        } else if (fn == 2 && wt == 2) {
            uint64_t len = 0;
            if (!player::decode_varint(ptr, end, len) || !player::has_bytes(ptr, end, len)) {
                return false;
            }
            const size_t slen = static_cast<size_t>(len);
            if (!parseGrantedTokenSubmsg(ptr, ptr + slen, out.granted_token, out.expires_after_seconds)) {
                return false;
            }
            ptr += slen;
        } else if (fn == 3 && wt == 2) {
            uint64_t len = 0;
            if (!player::decode_varint(ptr, end, len) || !player::has_bytes(ptr, end, len)) {
                return false;
            }
            const size_t slen = static_cast<size_t>(len);
            if (!parseChallengesResponseSubmsg(ptr, ptr + slen, out)) {
                return false;
            }
            ptr += slen;
        } else if (!player::skip_field(ptr, end, wt)) {
            return false;
        }
    }
    return out.response_type != 0;
}

bool solveHashCashChallenge(std::string_view prefix_hex,
                            uint64_t bit_length,
                            const network::CancelPredicate& cancel_pred,
                            std::string& out_suffix_hex,
                            bool& out_canceled) {
    out_canceled = false;
    if (bit_length == 0 || bit_length > 40) {
        return false;
    }

    std::vector<uint8_t> input;
    if (!decodeHexBytes(prefix_hex, input) || input.empty() || input.size() > 128U) {
        return false;
    }
    const size_t prefix_len = input.size();
    input.resize(prefix_len + 16U, 0);

    const uint64_t mask = (1ULL << bit_length) - 1ULL;
    mbedtls_sha1_context ctx;
    mbedtls_sha1_init(&ctx);

    std::array<uint8_t, 20> digest{};
    bool solved = false;
    for (uint64_t counter = 0; counter < kMaxHashCashIterations; ++counter) {
        if ((counter & 0xFFFULL) == 0ULL && cancel_pred && cancel_pred()) {
            out_canceled = true;
            break;
        }
        uint8_t* ctr = input.data() + prefix_len + 8U;
        for (int b = 7; b >= 0; --b) {
            ctr[7 - b] = static_cast<uint8_t>((counter >> (b * 8)) & 0xFFU);
        }

        if (mbedtls_sha1_starts(&ctx) != 0 ||
            mbedtls_sha1_update(&ctx, input.data(), input.size()) != 0 ||
            mbedtls_sha1_finish(&ctx, digest.data()) != 0) {
            break;
        }

        const uint64_t tail =
            (static_cast<uint64_t>(digest[12]) << 56U) |
            (static_cast<uint64_t>(digest[13]) << 48U) |
            (static_cast<uint64_t>(digest[14]) << 40U) |
            (static_cast<uint64_t>(digest[15]) << 32U) |
            (static_cast<uint64_t>(digest[16]) << 24U) |
            (static_cast<uint64_t>(digest[17]) << 16U) |
            (static_cast<uint64_t>(digest[18]) << 8U) |
            static_cast<uint64_t>(digest[19]);

        if ((tail & mask) == 0ULL) {
            out_suffix_hex.reserve(32);
            for (size_t i = 0; i < 16U; ++i) {
                char hex_pair[3]{};
                std::snprintf(hex_pair, sizeof(hex_pair), "%02X", input[prefix_len + i]);
                out_suffix_hex.append(hex_pair, 2);
            }
            solved = true;
            break;
        }
    }

    mbedtls_sha1_free(&ctx);
    return solved;
}

}  // namespace

AndroidPlayPlayAuthProvider::AndroidPlayPlayAuthProvider(
    network::NativeHttpClient& http_client,
    network::AuthSessionStore& auth_store)
    : http_client_(http_client),
      auth_store_(auth_store) {
    listener_id_ = auth_store_.add_listener([this](const network::AuthCredentials& creds) {
        const std::string normalized = normalizeSpDcCookie(creds.sp_dc);
        std::lock_guard<std::mutex> lock(mutex_);
        if (normalized.empty()) {
            bound_sp_dc_.clear();
            access_token_.clear();
            refresh_token_.clear();
            access_expiry_ = {};
            client_token_.clear();
            client_token_expiry_ = {};
            auth_epoch_ += 1;
        } else if (normalized != bound_sp_dc_) {
            bound_sp_dc_ = normalized;
            access_token_.clear();
            refresh_token_.clear();
            access_expiry_ = {};
            auth_epoch_ += 1;
        }
        cv_.notify_all();
    });
}

AndroidPlayPlayAuthProvider::~AndroidPlayPlayAuthProvider() {
    auth_store_.remove_listener(listener_id_);
}

AndroidPlayPlayAuthProvider& AndroidPlayPlayAuthProvider::defaultInstance() {
    static AndroidPlayPlayAuthProvider s_instance(
        network::NativeHttpClient::defaultInstance(),
        network::AuthSessionStore::instance());
    return s_instance;
}

std::string AndroidPlayPlayAuthProvider::resolveEffectiveTimezone(
    const network::AuthCredentials& session) {
    if (!session.timezone.empty()) {
        return session.timezone;
    }
#ifdef __ANDROID__
    char prop[PROP_VALUE_MAX]{};
    const int len = __system_property_get("persist.sys.timezone", prop);
    if (len > 0) {
        std::string sys_tz(prop, static_cast<size_t>(len));
        if (sys_tz == "Asia/Calcutta") {
            return "Asia/Kolkata";
        }
        return sys_tz;
    }
#endif
    return {};
}

void AndroidPlayPlayAuthProvider::invalidateAccessToken(uint64_t expected_generation) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (expected_generation == 0 || auth_epoch_ == expected_generation) {
        access_token_.clear();
        access_expiry_ = {};
    }
    cv_.notify_all();
}

void AndroidPlayPlayAuthProvider::invalidateClientToken(uint64_t expected_generation) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (expected_generation == 0 || auth_epoch_ == expected_generation) {
        client_token_.clear();
        client_token_expiry_ = {};
    }
    cv_.notify_all();
}

void AndroidPlayPlayAuthProvider::clearUserState() {
    {
        std::lock_guard<std::mutex> lock(mutex_);
        bound_sp_dc_.clear();
        access_token_.clear();
        refresh_token_.clear();
        access_expiry_ = {};
        client_token_.clear();
        client_token_expiry_ = {};
        auth_epoch_ += 1;
    }
    cv_.notify_all();
}

AndroidAuthAcquireResult AndroidPlayPlayAuthProvider::acquireCredentials(
    const network::CancelPredicate& cancel_pred) {
    AndroidAuthAcquireResult out;

    while (true) {
        if (cancel_pred && cancel_pred()) {
            out.status = AndroidAuthAcquireStatus::Canceled;
            return out;
        }

        const network::AuthCredentials session = auth_store_.snapshot();
        const std::string normalized_sp_dc = normalizeSpDcCookie(session.sp_dc);
        if (normalized_sp_dc.empty()) {
            out.status = AndroidAuthAcquireStatus::Unavailable;
            return out;
        }

        bool need_access = false;
        bool need_client = false;
        uint64_t start_epoch = 0;
        std::string refresh_token_copy;
        std::string device_id_copy;

        {
            std::unique_lock<std::mutex> lock(mutex_);
            cv_.wait(lock, [this, &cancel_pred]() {
                return !resolving_ || (cancel_pred && cancel_pred());
            });
            if (cancel_pred && cancel_pred()) {
                out.status = AndroidAuthAcquireStatus::Canceled;
                return out;
            }

            if (bound_sp_dc_ != normalized_sp_dc) {
                bound_sp_dc_ = normalized_sp_dc;
                access_token_.clear();
                refresh_token_.clear();
                access_expiry_ = {};
                auth_epoch_ += 1;
            }
            if (device_id_.empty()) {
                device_id_ = generateHexDeviceId();
                if (device_id_.empty()) {
                    out.status = AndroidAuthAcquireStatus::Unavailable;
                    return out;
                }
            }

            const auto now = std::chrono::steady_clock::now();
            const bool access_valid =
                !access_token_.empty() && (now + kAccessExpiryMargin < access_expiry_);
            const bool client_valid =
                !client_token_.empty() && (now + kClientTokenExpiryMargin < client_token_expiry_);

            if (access_valid && client_valid) {
                out.status = AndroidAuthAcquireStatus::Ok;
                out.credentials.access_token = access_token_;
                out.credentials.client_token = client_token_;
                out.credentials.timezone = resolveEffectiveTimezone(session);
                out.credentials.accept_language = session.accept_language;
                out.credentials.generation = auth_epoch_;
                return out;
            }

            need_access = !access_valid;
            need_client = !client_valid;
            start_epoch = auth_epoch_;
            refresh_token_copy = refresh_token_;
            device_id_copy = device_id_;
            resolving_ = true;
        }

        // Perform missing Android token acquisitions unlocked and concurrently when both are needed.
        ClientTokenFetchOutcome ct_outcome;
        OAuthFetchOutcome oauth_outcome;

        auto acquire_oauth = [&]() -> OAuthFetchOutcome {
            if (!refresh_token_copy.empty()) {
                OAuthFetchOutcome ref = refreshOAuthToken(refresh_token_copy, cancel_pred);
                if (ref.ok || ref.canceled) {
                    return ref;
                }
            }
            OAuthFetchOutcome pkce = fetchOAuthTokenViaSpDc(normalized_sp_dc, cancel_pred);
            if (!pkce.ok && !pkce.canceled && pkce.sp_dc_rejected) {
                APPA_LOGW("sp_dc rejected by accounts.spotify.com/oauth2/v2/auth; requesting session refresh");
                if (auth_store_.requestTokenRefreshAndWait(
                        session.generation,
                        network::AuthRefreshReason::kAccessToken401,
                        8000)) {
                    const std::string refreshed_sp_dc =
                        normalizeSpDcCookie(auth_store_.snapshot().sp_dc);
                    if (!refreshed_sp_dc.empty()) {
                        pkce = fetchOAuthTokenViaSpDc(refreshed_sp_dc, cancel_pred);
                    }
                }
            }
            return pkce;
        };

        if (need_access && need_client) {
            std::future<ClientTokenFetchOutcome> ct_fut = std::async(
                std::launch::async,
                &AndroidPlayPlayAuthProvider::fetchClientToken,
                this,
                device_id_copy,
                cancel_pred);
            oauth_outcome = acquire_oauth();
            ct_outcome = ct_fut.get();
        } else if (need_client) {
            ct_outcome = fetchClientToken(device_id_copy, cancel_pred);
        } else if (need_access) {
            oauth_outcome = acquire_oauth();
        }

        bool committed_complete = false;
        bool session_rotated_mid_flight = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            resolving_ = false;
            if (auth_epoch_ != start_epoch) {
                session_rotated_mid_flight = true;
            } else {
                if (need_client && ct_outcome.ok) {
                    client_token_ = ct_outcome.token;
                    client_token_expiry_ = ct_outcome.expiry;
                }
                if (need_access) {
                    if (oauth_outcome.refresh_rejected) {
                        refresh_token_.clear();
                    }
                    if (oauth_outcome.ok) {
                        access_token_ = oauth_outcome.access_token;
                        access_expiry_ = oauth_outcome.expiry;
                        if (!oauth_outcome.refresh_token.empty()) {
                            refresh_token_ = oauth_outcome.refresh_token;
                        }
                    }
                }
                const auto now = std::chrono::steady_clock::now();
                committed_complete =
                    !access_token_.empty() &&
                    (now < access_expiry_) &&
                    !client_token_.empty() &&
                    (now < client_token_expiry_);
                if (committed_complete) {
                    const network::AuthCredentials latest_session = auth_store_.snapshot();
                    out.status = AndroidAuthAcquireStatus::Ok;
                    out.credentials.access_token = access_token_;
                    out.credentials.client_token = client_token_;
                    out.credentials.timezone = resolveEffectiveTimezone(latest_session);
                    out.credentials.accept_language = latest_session.accept_language;
                    out.credentials.generation = auth_epoch_;
                }
            }
            cv_.notify_all();
        }

        if (session_rotated_mid_flight) {
            continue;
        }
        if (committed_complete) {
            return out;
        }
        if ((need_access && oauth_outcome.canceled) ||
            (need_client && ct_outcome.canceled) ||
            (cancel_pred && cancel_pred())) {
            out.status = AndroidAuthAcquireStatus::Canceled;
        } else if (need_access && oauth_outcome.sp_dc_rejected) {
            out.status = AndroidAuthAcquireStatus::AuthRejected;
        } else {
            out.status = AndroidAuthAcquireStatus::NetworkError;
        }
        return out;
    }
}

AndroidPlayPlayAuthProvider::ClientTokenFetchOutcome
AndroidPlayPlayAuthProvider::fetchClientToken(
    const std::string& device_id,
    const network::CancelPredicate& cancel_pred) const {
    ClientTokenFetchOutcome out;
    if (cancel_pred && cancel_pred()) {
        out.canceled = true;
        return out;
    }

    network::HttpRequestOptions opts;
    opts.connect_timeout_ms = 6000;
    opts.read_timeout_ms = 10000;
    opts.include_spotify_auth = false;
    opts.cancel_pred = cancel_pred;

    const std::vector<std::pair<std::string, std::string>> headers = {
        {"Accept", "application/x-protobuf"},
        {"User-Agent", kAndroidUserAgent},
    };

    for (int attempt = 0; attempt < 2; ++attempt) {
        const std::vector<uint8_t> init_req = buildInitialClientTokenRequest(device_id);
        const network::HttpResponse init_resp = http_client_.post(
            kClientTokenUrl, init_req, "application/x-protobuf", headers, opts);
        if (cancel_pred && cancel_pred()) {
            out.canceled = true;
            return out;
        }
        if (!init_resp.isSuccess() || init_resp.body.empty()) {
            APPA_LOGW("Android clienttoken initial POST failed status=%d", init_resp.status_code);
            return out;
        }

        ParsedClientTokenResponse parsed;
        if (!parseClientTokenResponse(init_resp.body, parsed)) {
            APPA_LOGW("Android clienttoken initial response malformed (%zu bytes)", init_resp.body.size());
            return out;
        }

        if (parsed.response_type == kClientTokenResponseGranted && !parsed.granted_token.empty()) {
            const int64_t ttl = parsed.expires_after_seconds > 0
                ? parsed.expires_after_seconds
                : kDefaultClientTokenTtlSeconds;
            out.ok = true;
            out.token = std::move(parsed.granted_token);
            out.expiry = std::chrono::steady_clock::now() + std::chrono::seconds(ttl);
            return out;
        }

        if (parsed.response_type != kClientTokenResponseChallenges ||
            parsed.challenge_state.empty() ||
            parsed.hashcash_prefix.empty()) {
            APPA_LOGW("Android clienttoken unexpected response_type=%llu",
                      static_cast<unsigned long long>(parsed.response_type));
            return out;
        }

        std::string suffix_hex;
        bool hc_canceled = false;
        const auto hc_start = std::chrono::steady_clock::now();
        if (!solveHashCashChallenge(
                parsed.hashcash_prefix,
                parsed.hashcash_length,
                cancel_pred,
                suffix_hex,
                hc_canceled)) {
            out.canceled = hc_canceled;
            APPA_LOGW("Android clienttoken HashCash solve %s (bits=%llu)",
                      hc_canceled ? "canceled" : "failed",
                      static_cast<unsigned long long>(parsed.hashcash_length));
            return out;
        }
        const auto hc_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - hc_start).count();

        const std::vector<uint8_t> ans_req =
            buildChallengeAnswersRequest(parsed.challenge_state, suffix_hex);
        const network::HttpResponse ans_resp = http_client_.post(
            kClientTokenUrl, ans_req, "application/x-protobuf", headers, opts);
        if (cancel_pred && cancel_pred()) {
            out.canceled = true;
            return out;
        }
        if (ans_resp.status_code == 400 && attempt == 0) {
            APPA_LOGW("Android clienttoken challenge answer HTTP 400; retrying with fresh challenge");
            continue;
        }
        if (!ans_resp.isSuccess() || ans_resp.body.empty()) {
            APPA_LOGW("Android clienttoken challenge answer failed status=%d", ans_resp.status_code);
            return out;
        }

        ParsedClientTokenResponse granted;
        if (!parseClientTokenResponse(ans_resp.body, granted) ||
            granted.response_type != kClientTokenResponseGranted ||
            granted.granted_token.empty()) {
            APPA_LOGW("Android clienttoken challenge answer not granted (type=%llu)",
                      static_cast<unsigned long long>(granted.response_type));
            return out;
        }

        const int64_t ttl = granted.expires_after_seconds > 0
            ? granted.expires_after_seconds
            : kDefaultClientTokenTtlSeconds;
        out.ok = true;
        out.token = std::move(granted.granted_token);
        out.expiry = std::chrono::steady_clock::now() + std::chrono::seconds(ttl);
        APPA_LOGI("Minted Android protobuf client-token (len=%zu, ttl=%llds, hashcash=%lldms)",
                  out.token.size(),
                  static_cast<long long>(ttl),
                  static_cast<long long>(hc_ms));
        return out;
    }
    return out;
}

AndroidPlayPlayAuthProvider::OAuthFetchOutcome
AndroidPlayPlayAuthProvider::refreshOAuthToken(
    const std::string& refresh_token,
    const network::CancelPredicate& cancel_pred) const {
    OAuthFetchOutcome out;
    if (cancel_pred && cancel_pred()) {
        out.canceled = true;
        return out;
    }

    const std::string form =
        "grant_type=refresh_token&refresh_token=" + urlEncode(refresh_token) +
        "&client_id=" + std::string(kAndroidClientId);
    const std::vector<uint8_t> body(form.begin(), form.end());

    network::HttpRequestOptions opts;
    opts.connect_timeout_ms = 6000;
    opts.read_timeout_ms = 10000;
    opts.include_spotify_auth = false;
    opts.cancel_pred = cancel_pred;

    const std::vector<std::pair<std::string, std::string>> headers = {
        {"Accept", "application/json"},
        {"User-Agent", kAndroidUserAgent},
    };

    const network::HttpResponse resp = http_client_.post(
        kOAuthTokenUrl, body, "application/x-www-form-urlencoded", headers, opts);
    if (cancel_pred && cancel_pred()) {
        out.canceled = true;
        return out;
    }
    if (resp.status_code == 400 || resp.status_code == 401) {
        out.refresh_rejected = true;
        APPA_LOGW("Android refresh_token rejected status=%d", resp.status_code);
        return out;
    }
    if (!resp.isSuccess() || resp.body.empty()) {
        APPA_LOGW("Android refresh_token POST failed status=%d", resp.status_code);
        return out;
    }

    const std::string_view json(
        reinterpret_cast<const char*>(resp.body.data()), resp.body.size());
    std::string access;
    if (!parseJsonStringField(json, "access_token", access) || access.empty()) {
        APPA_LOGW("Android refresh_token response missing access_token");
        return out;
    }
    std::string rotated_refresh;
    (void)parseJsonStringField(json, "refresh_token", rotated_refresh);
    int64_t expires_in = kDefaultAccessTtlSeconds;
    if (!parseJsonInt64Field(json, "expires_in", expires_in) || expires_in <= 0) {
        expires_in = kDefaultAccessTtlSeconds;
    }

    out.ok = true;
    out.access_token = std::move(access);
    out.refresh_token = std::move(rotated_refresh);
    out.expiry = std::chrono::steady_clock::now() + std::chrono::seconds(expires_in);
    APPA_LOGI("Refreshed Android OAuth access token via refresh_token (len=%zu, ttl=%llds)",
              out.access_token.size(),
              static_cast<long long>(expires_in));
    return out;
}

AndroidPlayPlayAuthProvider::OAuthFetchOutcome
AndroidPlayPlayAuthProvider::fetchOAuthTokenViaSpDc(
    const std::string& normalized_sp_dc,
    const network::CancelPredicate& cancel_pred) const {
    OAuthFetchOutcome out;
    if (cancel_pred && cancel_pred()) {
        out.canceled = true;
        return out;
    }

    std::string verifier;
    std::string challenge;
    if (!generatePkcePair(verifier, challenge)) {
        APPA_LOGW("Failed to generate PKCE verifier/challenge");
        return out;
    }

    const std::string auth_url =
        std::string(kOAuthAuthorizeUrl) +
        "?client_id=" + urlEncode(kAndroidClientId) +
        "&response_type=code" +
        "&redirect_uri=" + urlEncode(kAndroidRedirectUri) +
        "&code_challenge_method=S256" +
        "&code_challenge=" + urlEncode(challenge) +
        "&scope=streaming";

    network::HttpRequestOptions auth_opts;
    auth_opts.connect_timeout_ms = 6000;
    auth_opts.read_timeout_ms = 10000;
    auth_opts.include_spotify_auth = false;
    auth_opts.follow_redirects = false;
    auth_opts.cancel_pred = cancel_pred;

    const std::vector<std::pair<std::string, std::string>> auth_headers = {
        {"Cookie", "sp_dc=" + normalized_sp_dc},
        {"User-Agent", kAndroidUserAgent},
    };

    const network::HttpResponse auth_resp = http_client_.get(
        auth_url, auth_headers, auth_opts);
    if (cancel_pred && cancel_pred()) {
        out.canceled = true;
        return out;
    }

    const std::string location = auth_resp.getHeader("location");
    if ((auth_resp.status_code != 302 && auth_resp.status_code != 303) || location.empty()) {
        APPA_LOGW("Android OAuth authorize unexpected status=%d loc_len=%zu",
                  auth_resp.status_code,
                  location.size());
        return out;
    }

    if (location.find("accounts.spotify.com/login") != std::string::npos) {
        out.sp_dc_rejected = true;
        return out;
    }

    if (location.rfind(kAndroidRedirectUri, 0) != 0) {
        APPA_LOGW("Android OAuth authorize redirected outside callback host");
        return out;
    }

    const std::string oauth_error = extractQueryParam(location, "error");
    if (!oauth_error.empty()) {
        APPA_LOGW("Android OAuth authorize returned error=%s", oauth_error.c_str());
        return out;
    }

    const std::string code = extractQueryParam(location, "code");
    if (code.empty()) {
        APPA_LOGW("Android OAuth authorize missing authorization code");
        return out;
    }

    const std::string form =
        "grant_type=authorization_code&code=" + urlEncode(code) +
        "&redirect_uri=" + urlEncode(kAndroidRedirectUri) +
        "&client_id=" + std::string(kAndroidClientId) +
        "&code_verifier=" + urlEncode(verifier);
    const std::vector<uint8_t> token_body(form.begin(), form.end());

    network::HttpRequestOptions token_opts;
    token_opts.connect_timeout_ms = 6000;
    token_opts.read_timeout_ms = 10000;
    token_opts.include_spotify_auth = false;
    token_opts.cancel_pred = cancel_pred;

    const std::vector<std::pair<std::string, std::string>> token_headers = {
        {"Accept", "application/json"},
        {"User-Agent", kAndroidUserAgent},
    };

    const network::HttpResponse token_resp = http_client_.post(
        kOAuthTokenUrl, token_body, "application/x-www-form-urlencoded", token_headers, token_opts);
    if (cancel_pred && cancel_pred()) {
        out.canceled = true;
        return out;
    }
    if (!token_resp.isSuccess() || token_resp.body.empty()) {
        APPA_LOGW("Android OAuth token exchange failed status=%d", token_resp.status_code);
        return out;
    }

    const std::string_view json(
        reinterpret_cast<const char*>(token_resp.body.data()), token_resp.body.size());
    std::string access;
    if (!parseJsonStringField(json, "access_token", access) || access.empty()) {
        APPA_LOGW("Android OAuth token response missing access_token");
        return out;
    }
    std::string refresh;
    (void)parseJsonStringField(json, "refresh_token", refresh);
    int64_t expires_in = kDefaultAccessTtlSeconds;
    if (!parseJsonInt64Field(json, "expires_in", expires_in) || expires_in <= 0) {
        expires_in = kDefaultAccessTtlSeconds;
    }

    out.ok = true;
    out.access_token = std::move(access);
    out.refresh_token = std::move(refresh);
    out.expiry = std::chrono::steady_clock::now() + std::chrono::seconds(expires_in);
    APPA_LOGI("Acquired Android OAuth access token via sp_dc PKCE (len=%zu, ttl=%llds)",
              out.access_token.size(),
              static_cast<long long>(expires_in));
    return out;
}

}  // namespace spotify::drm
