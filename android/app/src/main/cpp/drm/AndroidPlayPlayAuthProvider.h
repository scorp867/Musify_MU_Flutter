#pragma once

#include "../network/AuthSessionStore.h"
#include "../network/NativeHttpClient.h"

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <string>

namespace spotify::drm {

struct AndroidPlayPlayCredentials {
    std::string access_token;
    std::string client_token;
    std::string timezone;
    std::string accept_language;
    uint64_t generation{0};

    [[nodiscard]] bool isComplete() const noexcept {
        return !access_token.empty() && !client_token.empty();
    }
};

enum class AndroidAuthAcquireStatus : uint8_t {
    Ok = 0,
    Canceled = 1,
    Unavailable = 2,
    AuthRejected = 3,
    NetworkError = 4,
};

struct AndroidAuthAcquireResult {
    AndroidAuthAcquireStatus status{AndroidAuthAcquireStatus::Unavailable};
    AndroidPlayPlayCredentials credentials{};

    [[nodiscard]] bool isOk() const noexcept {
        return status == AndroidAuthAcquireStatus::Ok && credentials.isComplete();
    }
};

/// Manages the native Spotify Android (`9a8d2f0ce77a4e248bb71fefcb557637`)
/// OAuth PKCE token and protobuf HashCash `client-token` required by
/// `/playplay/v1/key/<fileId>`, strictly bound to the active `sp_dc` session.
class AndroidPlayPlayAuthProvider {
public:
    AndroidPlayPlayAuthProvider(network::NativeHttpClient& http_client,
                                network::AuthSessionStore& auth_store);
    ~AndroidPlayPlayAuthProvider();

    AndroidPlayPlayAuthProvider(const AndroidPlayPlayAuthProvider&) = delete;
    AndroidPlayPlayAuthProvider& operator=(const AndroidPlayPlayAuthProvider&) = delete;

    [[nodiscard]] static AndroidPlayPlayAuthProvider& defaultInstance();

    /// Ensures valid Android OAuth `access_token` and protobuf `client-token`
    /// for the active session, using single-flight serialization so concurrent
    /// callers coalesce cleanly without duplicate network or HashCash work.
    [[nodiscard]] AndroidAuthAcquireResult acquireCredentials(
        const network::CancelPredicate& cancel_pred = nullptr);

    /// Invalidates the cached Android OAuth access token when PlayPlay returns 401.
    void invalidateAccessToken(uint64_t expected_generation);

    /// Invalidates the cached Android `client-token` on `client-token-error`.
    void invalidateClientToken(uint64_t expected_generation);

    /// Clears all cached Android credentials on logout or account teardown.
    void clearUserState();

private:
    struct ClientTokenFetchOutcome {
        bool ok{false};
        bool canceled{false};
        std::string token;
        std::chrono::steady_clock::time_point expiry{};
    };

    struct OAuthFetchOutcome {
        bool ok{false};
        bool canceled{false};
        bool sp_dc_rejected{false};
        bool refresh_rejected{false};
        std::string access_token;
        std::string refresh_token;
        std::chrono::steady_clock::time_point expiry{};
    };

    [[nodiscard]] ClientTokenFetchOutcome fetchClientToken(
        const std::string& device_id,
        const network::CancelPredicate& cancel_pred) const;

    [[nodiscard]] OAuthFetchOutcome refreshOAuthToken(
        const std::string& refresh_token,
        const network::CancelPredicate& cancel_pred) const;

    [[nodiscard]] OAuthFetchOutcome fetchOAuthTokenViaSpDc(
        const std::string& normalized_sp_dc,
        const network::CancelPredicate& cancel_pred) const;

    [[nodiscard]] static std::string resolveEffectiveTimezone(
        const network::AuthCredentials& session);

    network::NativeHttpClient& http_client_;
    network::AuthSessionStore& auth_store_;
    uint64_t listener_id_{0};

    mutable std::mutex mutex_;
    std::condition_variable cv_;
    bool resolving_{false};
    uint64_t auth_epoch_{1};

    std::string bound_sp_dc_;
    std::string device_id_;
    std::string access_token_;
    std::string refresh_token_;
    std::chrono::steady_clock::time_point access_expiry_{};
    std::string client_token_;
    std::chrono::steady_clock::time_point client_token_expiry_{};
};

}  // namespace spotify::drm
