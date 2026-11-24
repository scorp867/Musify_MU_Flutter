import 'dart:async';
import 'dart:collection';
import 'dart:developer' as dev;
import 'dart:math';
import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/network/priority/network_priority.dart';
import 'package:musify_mu/core/network/result/network_result.dart';
import 'package:musify_mu/core/network/spotify/transport/spotify_transport.dart';
import 'package:musify_mu/core/profile/data/parsers/spotify_user_profile_wire_parser.dart';
import 'package:musify_mu/core/profile/domain/entities/resolved_user_profile.dart';
import 'package:musify_mu/core/protocol/generated/spotify/extended_metadata.pb.dart';
import 'package:musify_mu/core/protocol/generated/spotify/extension_kind.pbenum.dart';
import 'package:musify_mu/core/utils/concurrency_limiter.dart';

/// Exhaustive sealed outcome of a batched remote user profile fetch.
@immutable
sealed class UserProfileBatchFetchResult extends Equatable {
  const UserProfileBatchFetchResult();

  @override
  List<Object?> get props => const <Object?>[];
}

/// Remote fetch succeeded (may contain a subset if some users do not exist).
@immutable
final class UserProfileBatchFetchSuccess extends UserProfileBatchFetchResult {
  final Map<String, ParsedUserProfileEntry> _entries;

  const UserProfileBatchFetchSuccess._(this._entries);

  factory UserProfileBatchFetchSuccess(
    Map<String, ParsedUserProfileEntry> entries,
  ) =>
      UserProfileBatchFetchSuccess._(
        Map<String, ParsedUserProfileEntry>.unmodifiable(entries),
      );

  UnmodifiableMapView<String, ParsedUserProfileEntry> get entries =>
      UnmodifiableMapView<String, ParsedUserProfileEntry>(_entries);

  @override
  List<Object?> get props => <Object?>[_entries];
}

/// Remote fetch failed with a typed transport, timeout, or schema error.
@immutable
final class UserProfileBatchFetchFailure extends UserProfileBatchFetchResult {
  final NetworkException error;
  final int? statusCode;

  const UserProfileBatchFetchFailure(this.error, {this.statusCode});

  @override
  List<Object?> get props => <Object?>[error, statusCode];
}

/// Remote data source implementing Spotify Android's live user profile
/// resolution protocol (`#45 §2–§3`):
///
/// 1. Primary multi-user batch: `POST /extended-metadata/v0/extended-metadata`
///    querying `ExtensionKind.USER_PROFILE_V2 (215)` for
///    `spotify:user:<encodedUsername>`.
/// 2. Secondary batch fallback: for unresolved usernames only, queries
///    `ExtensionKind.USER_PROFILE (15)` on the same endpoint.
/// 3. Tertiary per-user fallback (`oj60.java:46-49`, `rj60.java:10-13`): for
///    any remaining unresolved usernames, queries
///    `GET /identity/v3/user/username/<encodedUsername>`.
class SpotifyUserProfileRemoteSource {
  static const String extendedMetadataPath =
      '/extended-metadata/v0/extended-metadata';
  static const String identityV3UsernamePrefix =
      '/identity/v3/user/username/';
  static const int defaultMaxBatchSize = 50;
  static const Duration defaultRequestTimeout = Duration(seconds: 15);

  final SpotifyTransport _transport;
  final RuntimeContext _ctx;
  final int _maxBatchSize;
  final Duration _requestTimeout;

  SpotifyUserProfileRemoteSource({
    required SpotifyTransport transport,
    required RuntimeContext ctx,
    int maxBatchSize = defaultMaxBatchSize,
    Duration requestTimeout = defaultRequestTimeout,
  })  : _transport = transport,
        _ctx = ctx,
        _maxBatchSize = maxBatchSize,
        _requestTimeout = requestTimeout {
    if (maxBatchSize < 1) {
      throw ArgumentError.value(
        maxBatchSize,
        'maxBatchSize',
        'Must be at least 1',
      );
    }
  }

  /// Fetches user profiles for [usernames] in bounded batches.
  Future<UserProfileBatchFetchResult> fetchBatch(
    Iterable<String> usernames,
  ) async {
    final normalized = <String>{};
    for (final raw in usernames) {
      final canonical = ResolvedUserProfile.normalizeUsername(raw);
      if (canonical.isNotEmpty) {
        normalized.add(canonical);
      }
    }
    if (normalized.isEmpty) {
      return UserProfileBatchFetchSuccess(
        const <String, ParsedUserProfileEntry>{},
      );
    }

    final uniqueList = normalized.toList(growable: false);
    final merged = <String, ParsedUserProfileEntry>{};
    NetworkException? lastError;
    int? lastStatusCode;

    for (var start = 0; start < uniqueList.length; start += _maxBatchSize) {
      final end = min(start + _maxBatchSize, uniqueList.length);
      final chunk = uniqueList.sublist(start, end);

      final chunkResult = await _fetchChunk(chunk);
      switch (chunkResult) {
        case UserProfileBatchFetchSuccess(:final entries):
          merged.addAll(entries);
        case UserProfileBatchFetchFailure(:final error, :final statusCode):
          lastError = error;
          lastStatusCode = statusCode;
          // Abort further chunks immediately on offline/auth errors.
          if (_isFatalTransportReason(error.reason)) {
            if (merged.isEmpty) {
              return chunkResult;
            }
            return UserProfileBatchFetchSuccess(merged);
          }
      }
    }

    if (merged.isEmpty && lastError != null) {
      return UserProfileBatchFetchFailure(
        lastError,
        statusCode: lastStatusCode,
      );
    }
    return UserProfileBatchFetchSuccess(merged);
  }

  Future<UserProfileBatchFetchResult> _fetchChunk(List<String> chunk) async {
    // 1. Primary batch: USER_PROFILE_V2 (215)
    final v2Result = await _postExtendedMetadata(
      chunk,
      ExtensionKind.USER_PROFILE_V2,
    );

    final resolved = <String, ParsedUserProfileEntry>{};
    switch (v2Result) {
      case UserProfileBatchFetchSuccess(:final entries):
        resolved.addAll(entries);
      case UserProfileBatchFetchFailure(:final error, :final statusCode):
        // Offline / timeout / auth failures cannot succeed on fallback endpoints.
        if (_isFatalTransportReason(error.reason)) {
          return v2Result;
        }
        dev.log(
          'UserProfileRemoteSource: USER_PROFILE_V2 batch failed '
          '(status=$statusCode: ${error.message}); attempting fallbacks',
          name: 'UserProfile',
        );
    }

    // 2. Secondary batch fallback: USER_PROFILE (15) for unresolved usernames only
    final missingAfterV2 =
        chunk.where((u) => !resolved.containsKey(u)).toList(growable: false);
    if (missingAfterV2.isNotEmpty) {
      final v1Result = await _postExtendedMetadata(
        missingAfterV2,
        ExtensionKind.USER_PROFILE,
      );
      switch (v1Result) {
        case UserProfileBatchFetchSuccess(:final entries):
          resolved.addAll(entries);
        case UserProfileBatchFetchFailure(:final error, :final statusCode):
          if (_isFatalTransportReason(error.reason)) {
            if (resolved.isNotEmpty) {
              return UserProfileBatchFetchSuccess(resolved);
            }
            return v1Result;
          }
          dev.log(
            'UserProfileRemoteSource: USER_PROFILE(15) batch failed '
            '(status=$statusCode: ${error.message})',
            name: 'UserProfile',
          );
      }
    }

    // 3. Tertiary single-user fallback: GET /identity/v3/user/username/{username}
    final missingAfterMdata =
        chunk.where((u) => !resolved.containsKey(u)).toList(growable: false);
    if (missingAfterMdata.isNotEmpty) {
      await ConcurrencyLimiter.runPooled<String, void>(
        missingAfterMdata,
        (username) async {
          final single = await _fetchIdentityV3Single(username);
          if (single != null) {
            resolved[username] = single;
            resolved[single.profile.username] = single;
          }
        },
        maxConcurrent: 4,
      );
    }

    if (resolved.isEmpty && v2Result is UserProfileBatchFetchFailure) {
      return v2Result;
    }

    return UserProfileBatchFetchSuccess(resolved);
  }

  Future<UserProfileBatchFetchResult> _postExtendedMetadata(
    List<String> usernames,
    ExtensionKind extensionKind,
  ) async {
    final payload = _buildBatchedEntityRequest(usernames, extensionKind);
    try {
      final result = await _transport
          .postResult(
            extendedMetadataPath,
            payload,
            contentType: 'application/x-protobuf',
            extraHeaders: const <String, String>{
              'Accept': 'application/x-protobuf',
            },
            priority: NetworkPriority.interactive,
            ttl: const Duration(seconds: 30),
          )
          .timeout(_requestTimeout);

      switch (result) {
        case NetworkFailure<Uint8List>(:final error, :final statusCode):
          return UserProfileBatchFetchFailure(error, statusCode: statusCode);
        case NetworkSuccess<Uint8List>(:final data, :final statusCode):
          if (data.isEmpty) {
            return UserProfileBatchFetchFailure(
              const NetworkException(
                message: 'Empty extended-metadata user profile response',
                reason: NetworkFailureReason.parseError,
              ),
              statusCode: statusCode,
            );
          }
          try {
            final parsed =
                SpotifyUserProfileWireParser.parseBatchedExtensionResponse(
              data,
            );
            return UserProfileBatchFetchSuccess(parsed);
          } on FormatException catch (error) {
            return UserProfileBatchFetchFailure(
              NetworkException(
                message: error.message,
                reason: NetworkFailureReason.parseError,
                cause: error,
              ),
              statusCode: statusCode,
            );
          }
      }
    } on TimeoutException catch (error) {
      return UserProfileBatchFetchFailure(
        NetworkException(
          message: 'User profile batch request timed out: ${error.message}',
          reason: NetworkFailureReason.timeout,
          cause: error,
        ),
      );
    }
  }

  /// Single-user fallback matching Spotify `oj60.java:46-49` / `rj60.java:10-13`:
  /// `GET /identity/v3/user/username/{encodedUsername}` with protobuf headers.
  Future<ParsedUserProfileEntry?> _fetchIdentityV3Single(
    String username,
  ) async {
    final encoded = Uri.encodeComponent(username);
    try {
      final result = await _transport
          .getResult(
            '$identityV3UsernamePrefix$encoded',
            extraHeaders: const <String, String>{
              'Accept': 'application/x-protobuf',
              'Content-Type': 'application/x-protobuf',
            },
            priority: NetworkPriority.interactive,
            tag: 'identity_v3_$username',
            ttl: const Duration(seconds: 30),
          )
          .timeout(_requestTimeout);

      switch (result) {
        case NetworkFailure<Uint8List>(:final error, :final statusCode):
          dev.log(
            'UserProfileRemoteSource: identity/v3 failed for $username '
            '(status=$statusCode): ${error.message}',
            name: 'UserProfile',
          );
          return null;
        case NetworkSuccess<Uint8List>(:final data):
          if (data.isEmpty) return null;
          final profile = SpotifyUserProfileWireParser.parseUserProfile(
            data,
            fallbackUsername: username,
          );
          return ParsedUserProfileEntry(profile: profile);
      }
    } on TimeoutException catch (error) {
      dev.log(
        'UserProfileRemoteSource: identity/v3 timed out for $username: $error',
        name: 'UserProfile',
      );
      return null;
    } on FormatException catch (error, stackTrace) {
      dev.log(
        'UserProfileRemoteSource: malformed identity/v3 payload for '
        '$username: ${error.message}',
        name: 'UserProfile',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Uint8List _buildBatchedEntityRequest(
    List<String> usernames,
    ExtensionKind extensionKind,
  ) {
    final random = Random();
    final taskId = List<int>.generate(16, (_) => random.nextInt(256));

    final request = BatchedEntityRequest()
      ..header = (BatchedEntityRequestHeader()
        ..country = _ctx.country
        ..catalogue = _ctx.catalogue
        ..taskId = taskId);

    for (final username in usernames) {
      final entityReq = EntityRequest()
        ..entityUri = ResolvedUserProfile.toUserUri(username)
        ..query.add(ExtensionQuery()..extensionKind = extensionKind);
      request.entityRequest.add(entityReq);
    }

    return Uint8List.fromList(request.writeToBuffer());
  }

  static bool _isFatalTransportReason(NetworkFailureReason reason) {
    return switch (reason) {
      NetworkFailureReason.offline => true,
      NetworkFailureReason.timeout => true,
      NetworkFailureReason.cancelled => true,
      NetworkFailureReason.unauthorized => true,
      NetworkFailureReason.forbidden => true,
      NetworkFailureReason.rateLimited => true,
      NetworkFailureReason.badRequest => false,
      NetworkFailureReason.serverError => false,
      NetworkFailureReason.notFound => false,
      NetworkFailureReason.parseError => false,
      NetworkFailureReason.unknown => false,
    };
  }
}
