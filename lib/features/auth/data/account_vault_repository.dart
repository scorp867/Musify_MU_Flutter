import 'dart:collection';
import 'dart:convert';
import 'dart:developer' as dev;

import 'package:equatable/equatable.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:meta/meta.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';

/// Encrypted credential-bearing record stored inside [AccountVaultRepository].
///
/// Never exposed directly to presentation states; UI receives only the
/// non-secret [account] projection ([SavedAccount]).
@immutable
final class StoredAccountRecord extends Equatable {
  final SavedAccount account;
  final String spDc;
  final String? accessToken;
  final int? accessTokenExpiryMs;
  final String? activeClientId;

  const StoredAccountRecord({
    required this.account,
    required this.spDc,
    this.accessToken,
    this.accessTokenExpiryMs,
    this.activeClientId,
  }) : assert(spDc != '', 'StoredAccountRecord.spDc must not be empty');

  /// Validated constructor normalizing `sp_dc` and enforcing required fields.
  factory StoredAccountRecord.validated({
    required SavedAccount account,
    required String spDc,
    String? accessToken,
    int? accessTokenExpiryMs,
    String? activeClientId,
  }) {
    final normalizedSpDc = SpotifyTokenStore.normalizeSpDcValue(spDc);
    if (normalizedSpDc.isEmpty) {
      throw ArgumentError.value(spDc, 'spDc', 'Must not be empty');
    }
    final normalizedToken = switch (accessToken?.trim()) {
      final String value when value.isNotEmpty => value,
      _ => null,
    };
    final normalizedClientId = switch (activeClientId?.trim()) {
      final String value when value.isNotEmpty => value,
      _ => null,
    };
    return StoredAccountRecord(
      account: account,
      spDc: normalizedSpDc,
      accessToken: normalizedToken,
      accessTokenExpiryMs: normalizedToken != null ? accessTokenExpiryMs : null,
      activeClientId: normalizedClientId,
    );
  }

  /// Fail-fast parser enforcing strict schema integrity at the storage boundary.
  ///
  /// Throws [FormatException] immediately if any required field (`userId`,
  /// `spDc`, `displayName`, `lastAccessTimestampMs`) is missing, null, empty,
  /// or wrong type. Never constructs a corrupted entity with silent defaults.
  factory StoredAccountRecord.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) {
      throw const FormatException(
        'StoredAccountRecord payload must be a JSON object',
      );
    }

    final userId = _requireNonEmptyString(raw, 'userId');
    final rawSpDc = _requireNonEmptyString(raw, 'spDc');
    final normalizedSpDc = SpotifyTokenStore.normalizeSpDcValue(rawSpDc);
    if (normalizedSpDc.isEmpty) {
      throw const FormatException(
        'StoredAccountRecord.spDc must contain a non-empty cookie value',
      );
    }
    final displayName = _requireNonEmptyString(raw, 'displayName');
    final lastAccessTimestampMs = _requireNonNegativeInt(
      raw,
      'lastAccessTimestampMs',
    );

    final accessToken = _readOptionalString(raw, 'accessToken');
    final accessTokenExpiryMs = _readOptionalInt(raw, 'accessTokenExpiryMs');
    final activeClientId = _readOptionalString(raw, 'activeClientId');
    final avatarUrl = _readOptionalString(raw, 'avatarUrl');
    final country = _readOptionalString(raw, 'country');
    final product = _readOptionalString(raw, 'product');
    final lastProfileRefreshTimestampMs = _readOptionalInt(
      raw,
      'lastProfileRefreshTimestampMs',
    );
    final avatarColor = _readOptionalInt(raw, 'avatarColor');

    final account = SavedAccount.validated(
      userId: userId,
      displayName: displayName,
      avatarUrl: avatarUrl,
      country: country,
      product: product,
      lastAccessTimestampMs: lastAccessTimestampMs,
      lastProfileRefreshTimestampMs: lastProfileRefreshTimestampMs,
      avatarColor: avatarColor,
    );

    return StoredAccountRecord.validated(
      account: account,
      spDc: normalizedSpDc,
      accessToken: accessToken,
      accessTokenExpiryMs: accessTokenExpiryMs,
      activeClientId: activeClientId,
    );
  }

  static String _requireNonEmptyString(
    Map<Object?, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value is! String || value.trim().isEmpty) {
      throw FormatException(
        'StoredAccountRecord missing or invalid required string "$key"',
      );
    }
    return value.trim();
  }

  static int _requireNonNegativeInt(
    Map<Object?, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value is! int || value < 0) {
      throw FormatException(
        'StoredAccountRecord missing or invalid required non-negative int "$key"',
      );
    }
    return value;
  }

  static String? _readOptionalString(
    Map<Object?, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value == null) return null;
    if (value is! String) {
      throw FormatException(
        'StoredAccountRecord field "$key" must be a string or null',
      );
    }
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static int? _readOptionalInt(
    Map<Object?, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value == null) return null;
    if (value is! int) {
      throw FormatException(
        'StoredAccountRecord field "$key" must be an int or null',
      );
    }
    return value;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'userId': account.userId,
        'spDc': spDc,
        'accessToken': accessToken,
        'accessTokenExpiryMs': accessTokenExpiryMs,
        'activeClientId': activeClientId,
        'displayName': account.displayName,
        'avatarUrl': account.avatarUrl,
        'country': account.country,
        'product': account.product,
        'avatarColor': account.avatarColor,
        'lastAccessTimestampMs': account.lastAccessTimestampMs,
        'lastProfileRefreshTimestampMs': account.lastProfileRefreshTimestampMs,
      };

  /// Returns `true` when this record holds a cached access token with at least
  /// [safetyLeadMs] (default 30s, matching Spotify `C1694cr.java:51`) remaining.
  bool hasUsableAccessToken(
    int nowMs, {
    int safetyLeadMs = 30000,
  }) {
    final token = accessToken;
    final expiry = accessTokenExpiryMs;
    if (token == null || token.isEmpty || expiry == null) {
      return false;
    }
    return nowMs + safetyLeadMs <= expiry;
  }

  StoredAccountRecord copyWith({
    SavedAccount? account,
    String? spDc,
    String? accessToken,
    bool clearAccessToken = false,
    int? accessTokenExpiryMs,
    String? activeClientId,
    bool clearActiveClientId = false,
  }) {
    return StoredAccountRecord.validated(
      account: switch (account) {
        final SavedAccount next => next,
        null => this.account,
      },
      spDc: switch (spDc) {
        final String next => next,
        null => this.spDc,
      },
      accessToken: clearAccessToken
          ? null
          : switch (accessToken) {
              final String next => next,
              null => this.accessToken,
            },
      accessTokenExpiryMs: clearAccessToken
          ? null
          : switch (accessTokenExpiryMs) {
              final int next => next,
              null => this.accessTokenExpiryMs,
            },
      activeClientId: clearActiveClientId
          ? null
          : switch (activeClientId) {
              final String next => next,
              null => this.activeClientId,
            },
    );
  }

  @override
  List<Object?> get props => <Object?>[
        account,
        spDc,
        accessToken,
        accessTokenExpiryMs,
        activeClientId,
      ];
}

/// Encrypted multi-account persistence repository mirroring Spotify Android's
/// `accountswitching_encrypted_sharedprefs` (`C2063mr.java`, `C2284sp.java`,
/// `C2247rp.java`).
///
/// Guarantees:
/// - Keyed by canonical `userId` (overwrite-in-place deduplication).
/// - Sorted descending by `lastAccessTimestampMs` (MRU first).
/// - Enforces max-50 LRU eviction (`lastAccessTimestampMs` ascending).
/// - Prunes individually corrupted JSON records cleanly (`C2284sp.java:65-67`).
/// - Serializes all read-modify-write mutations through a FIFO queue.
/// - Transparent one-time migration from legacy single-account `SpotifyTokenStore`.
class AccountVaultRepository {
  static const String storageKey = 'spotify_account_vault_v1';
  static const int schemaVersion = 1;

  /// Mirrors Spotify remote config `max_accounts` default = 50 (`uy3.java`).
  static const int defaultMaxAccounts = 50;

  /// Mirrors Spotify 8-hour profile metadata refresh TTL (`C2544zq.java:53`).
  static const int profileRefreshTtlMs = 8 * 60 * 60 * 1000;

  final FlutterSecureStorage _storage;
  final int _maxAccounts;
  final int Function() _nowMsProvider;

  Future<void> _opTail = Future<void>.value();

  AccountVaultRepository({
    FlutterSecureStorage? storage,
    int maxAccounts = defaultMaxAccounts,
    int Function()? nowMsProvider,
  })  : _storage = switch (storage) {
          final provided? => provided,
          null => const FlutterSecureStorage(),
        },
        _maxAccounts = maxAccounts,
        _nowMsProvider = switch (nowMsProvider) {
          final provider? => provider,
          null => _defaultNowMs,
        } {
    if (maxAccounts < 1) {
      throw ArgumentError.value(
        maxAccounts,
        'maxAccounts',
        'Must be at least 1',
      );
    }
  }

  static int _defaultNowMs() => DateTime.now().millisecondsSinceEpoch;

  /// Returns `true` when [account] has no recorded profile refresh timestamp
  /// or its 8-hour TTL has elapsed (`C2544zq.java:53`).
  static bool isProfileStale(SavedAccount account, int nowMs) {
    final lastRefresh = account.lastProfileRefreshTimestampMs;
    if (lastRefresh == null) {
      return true;
    }
    return (nowMs - lastRefresh) >= profileRefreshTtlMs;
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final previous = _opTail;
    final next = previous.then((_) => action());
    _opTail = next.then((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  /// Returns all saved account records sorted descending by
  /// `lastAccessTimestampMs` (most recently used first).
  Future<UnmodifiableListView<StoredAccountRecord>> getAllRecords() =>
      _enqueue(() async {
        final records = await _readRecordsMap();
        return _sortRecords(records.values);
      });

  /// Returns all non-secret [SavedAccount] projections sorted descending by
  /// `lastAccessTimestampMs`.
  Future<UnmodifiableListView<SavedAccount>> getAllAccounts() =>
      _enqueue(() async {
        final records = await _readRecordsMap();
        final sorted = _sortRecords(records.values);
        return UnmodifiableListView<SavedAccount>(
          List<SavedAccount>.unmodifiable(sorted.map((r) => r.account)),
        );
      });

  /// Returns all saved accounts EXCEPT [activeUserId], sorted descending by
  /// `lastAccessTimestampMs` (matching Spotify `C2139ot.java`).
  Future<UnmodifiableListView<SavedAccount>> getOtherAccounts(
    String activeUserId,
  ) =>
      _enqueue(() async {
        final records = await _readRecordsMap();
        final sorted = _sortRecords(
          records.values.where((r) => r.account.userId != activeUserId),
        );
        return UnmodifiableListView<SavedAccount>(
          List<SavedAccount>.unmodifiable(sorted.map((r) => r.account)),
        );
      });

  /// Looks up a single [StoredAccountRecord] by canonical [userId], or `null`.
  Future<StoredAccountRecord?> getRecord(String userId) => _enqueue(() async {
        final trimmed = userId.trim();
        if (trimmed.isEmpty) return null;
        final records = await _readRecordsMap();
        return records[trimmed];
      });

  /// Inserts or overwrites [record] in place keyed by canonical `userId`,
  /// enforcing [_maxAccounts] LRU eviction (smallest `lastAccessTimestampMs`
  /// evicted first).
  ///
  /// Returns the list of evicted `userId`s (empty if within limit).
  Future<UnmodifiableListView<String>> upsertAccount(
    StoredAccountRecord record,
  ) =>
      _enqueue(() async {
        final records = await _readRecordsMap();
        final key = record.account.userId;
        records[key] = record;

        final evictedUserIds = <String>[];
        while (records.length > _maxAccounts) {
          StoredAccountRecord? oldest;
          for (final entry in records.values) {
            if (entry.account.userId == key) continue;
            if (oldest == null ||
                entry.account.lastAccessTimestampMs <
                    oldest.account.lastAccessTimestampMs ||
                (entry.account.lastAccessTimestampMs ==
                        oldest.account.lastAccessTimestampMs &&
                    entry.account.userId.compareTo(oldest.account.userId) <
                        0)) {
              oldest = entry;
            }
          }
          if (oldest == null) {
            break;
          }
          records.remove(oldest.account.userId);
          evictedUserIds.add(oldest.account.userId);
        }

        await _writeRecordsMap(records);
        return UnmodifiableListView<String>(
          List<String>.unmodifiable(evictedUserIds),
        );
      });

  /// Updates `lastAccessTimestampMs` for [userId] if present in the vault.
  /// Returns the updated record, or `null` if [userId] is not saved.
  Future<StoredAccountRecord?> touchLastAccess(
    String userId, {
    int? timestampMs,
  }) =>
      _enqueue(() async {
        final trimmed = userId.trim();
        if (trimmed.isEmpty) return null;
        final records = await _readRecordsMap();
        final existing = records[trimmed];
        if (existing == null) return null;

        final nextTimestamp = switch (timestampMs) {
          final int provided => provided,
          null => _nowMsProvider(),
        };
        final updated = existing.copyWith(
          account: existing.account.copyWith(
            lastAccessTimestampMs: nextTimestamp,
          ),
        );
        records[trimmed] = updated;
        await _writeRecordsMap(records);
        return updated;
      });

  /// Updates the persisted access token / expiry / clientId for [userId] if
  /// present in the vault.
  Future<StoredAccountRecord?> updateTokens({
    required String userId,
    required String accessToken,
    required int accessTokenExpiryMs,
    String? activeClientId,
    String? spDc,
  }) =>
      _enqueue(() async {
        final trimmed = userId.trim();
        if (trimmed.isEmpty) return null;
        final records = await _readRecordsMap();
        final existing = records[trimmed];
        if (existing == null) return null;

        final updated = existing.copyWith(
          spDc: spDc,
          accessToken: accessToken,
          accessTokenExpiryMs: accessTokenExpiryMs,
          activeClientId: activeClientId,
        );
        records[trimmed] = updated;
        await _writeRecordsMap(records);
        return updated;
      });

  /// Updates cached profile metadata for [userId] if present in the vault.
  Future<StoredAccountRecord?> updateProfile({
    required String userId,
    required String displayName,
    String? avatarUrl,
    String? country,
    String? product,
    int? avatarColor,
    int? refreshedAtMs,
  }) =>
      _enqueue(() async {
        final trimmed = userId.trim();
        if (trimmed.isEmpty) return null;
        final records = await _readRecordsMap();
        final existing = records[trimmed];
        if (existing == null) return null;

        final refreshTs = switch (refreshedAtMs) {
          final int provided => provided,
          null => _nowMsProvider(),
        };
        final updated = existing.copyWith(
          account: SavedAccount.validated(
            userId: existing.account.userId,
            displayName: displayName,
            avatarUrl: avatarUrl,
            country: country,
            product: product,
            lastAccessTimestampMs: existing.account.lastAccessTimestampMs,
            lastProfileRefreshTimestampMs: refreshTs,
            avatarColor: switch (avatarColor) {
              final int c => c,
              null => existing.account.avatarColor,
            },
          ),
        );
        records[trimmed] = updated;
        await _writeRecordsMap(records);
        return updated;
      });

  /// Removes ONLY the account matching [userId] from encrypted vault storage,
  /// preserving all other saved accounts intact.
  ///
  /// Returns `true` if an entry was removed.
  Future<bool> removeAccount(String userId) => _enqueue(() async {
        final trimmed = userId.trim();
        if (trimmed.isEmpty) return false;
        final records = await _readRecordsMap();
        final removed = records.remove(trimmed) != null;
        if (removed) {
          await _writeRecordsMap(records);
        }
        return removed;
      });

  /// Transparent, idempotent one-time migration from legacy single-account
  /// keys in [SpotifyTokenStore] into [storageKey] so already-logged-in users
  /// upgrade seamlessly without being logged out.
  ///
  /// Returns the migrated [StoredAccountRecord] if migration wrote a new entry,
  /// or `null` if no migration was required.
  Future<StoredAccountRecord?> migrateLegacySingleAccountIfNeeded(
    SpotifyTokenStore tokenStore, {
    int? nowMs,
  }) =>
      _enqueue(() async {
        final spDc = await tokenStore.getSpDc();
        if (spDc == null || spDc.trim().isEmpty) {
          return null;
        }
        final cachedProfile = await tokenStore.getCachedProfile();
        if (cachedProfile == null) {
          return null;
        }

        final records = await _readRecordsMap();
        if (records.containsKey(cachedProfile.username)) {
          return null;
        }

        final accessToken = await tokenStore.getAccessToken();
        final accessTokenExpiryMs = await tokenStore.getAccessTokenExpiryMs();
        final activeClientId = await tokenStore.getActiveClientId();
        final timestamp = switch (nowMs) {
          final int provided => provided,
          null => _nowMsProvider(),
        };

        final account = SavedAccount.validated(
          userId: cachedProfile.username,
          displayName: cachedProfile.displayName,
          avatarUrl: cachedProfile.avatarUrl,
          country: cachedProfile.country,
          product: cachedProfile.product,
          lastAccessTimestampMs: timestamp,
        );
        final record = StoredAccountRecord.validated(
          account: account,
          spDc: spDc,
          accessToken: accessToken,
          accessTokenExpiryMs: accessTokenExpiryMs,
          activeClientId: activeClientId,
        );

        records[account.userId] = record;
        await _writeRecordsMap(records);
        dev.log(
          'AccountVault: Migrated legacy single-account session for ${account.userId}',
          name: 'Auth',
        );
        return record;
      });

  Future<Map<String, StoredAccountRecord>> _readRecordsMap() async {
    final rawPayload = await _storage.read(key: storageKey);
    if (rawPayload == null || rawPayload.trim().isEmpty) {
      return <String, StoredAccountRecord>{};
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(rawPayload);
    } on FormatException catch (error, stackTrace) {
      dev.log(
        'AccountVault: Corrupt vault JSON document, pruning corrupted payload: $error',
        name: 'Auth',
        error: error,
        stackTrace: stackTrace,
      );
      await _storage.delete(key: storageKey);
      return <String, StoredAccountRecord>{};
    }

    if (decoded is! Map<Object?, Object?>) {
      dev.log(
        'AccountVault: Vault root payload is not a JSON map, pruning corrupted payload',
        name: 'Auth',
      );
      await _storage.delete(key: storageKey);
      return <String, StoredAccountRecord>{};
    }

    final rawAccounts = decoded['accounts'];
    if (rawAccounts is! Map<Object?, Object?>) {
      dev.log(
        'AccountVault: Vault "accounts" field missing or invalid, pruning corrupted payload',
        name: 'Auth',
      );
      await _storage.delete(key: storageKey);
      return <String, StoredAccountRecord>{};
    }

    final parsed = <String, StoredAccountRecord>{};
    var prunedAnyCorruptEntry = false;

    for (final entry in rawAccounts.entries) {
      try {
        final record = StoredAccountRecord.fromJson(entry.value);
        parsed[record.account.userId] = record;
      } on FormatException catch (error, stackTrace) {
        // Mirrors Spotify C2284sp.java:65-67: prune corrupt entries without
        // losing other valid saved accounts.
        prunedAnyCorruptEntry = true;
        dev.log(
          'AccountVault: Pruning corrupt account entry "${entry.key}": $error',
          name: 'Auth',
          error: error,
          stackTrace: stackTrace,
        );
      } on ArgumentError catch (error, stackTrace) {
        prunedAnyCorruptEntry = true;
        dev.log(
          'AccountVault: Pruning invalid account entry "${entry.key}": $error',
          name: 'Auth',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    if (prunedAnyCorruptEntry) {
      await _writeRecordsMap(parsed);
    }

    return parsed;
  }

  Future<void> _writeRecordsMap(Map<String, StoredAccountRecord> records) async {
    if (records.isEmpty) {
      await _storage.delete(key: storageKey);
      return;
    }
    final accountsJson = <String, Object?>{};
    for (final entry in records.entries) {
      accountsJson[entry.key] = entry.value.toJson();
    }
    final envelope = <String, Object?>{
      'version': schemaVersion,
      'accounts': accountsJson,
    };
    await _storage.write(key: storageKey, value: jsonEncode(envelope));
  }

  static UnmodifiableListView<StoredAccountRecord> _sortRecords(
    Iterable<StoredAccountRecord> records,
  ) {
    final list = List<StoredAccountRecord>.of(records)
      ..sort((a, b) {
        final tsCmp = b.account.lastAccessTimestampMs
            .compareTo(a.account.lastAccessTimestampMs);
        if (tsCmp != 0) return tsCmp;
        return a.account.userId.compareTo(b.account.userId);
      });
    return UnmodifiableListView<StoredAccountRecord>(
      List<StoredAccountRecord>.unmodifiable(list),
    );
  }
}
