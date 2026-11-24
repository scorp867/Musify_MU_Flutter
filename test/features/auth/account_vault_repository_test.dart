import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/network/spotify/auth/spotify_token_store.dart';
import 'package:musify_mu/features/auth/data/account_vault_repository.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';

final class _InMemorySecureStorage extends Fake
    implements FlutterSecureStorage {
  final Map<String, String> data = <String, String>{};

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    return data[key];
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    data.remove(key);
  }
}

StoredAccountRecord _makeRecord({
  required String userId,
  required String displayName,
  required int lastAccessMs,
  String spDc = 'AQB_VALID_SP_DC_COOKIE_123456',
  String? accessToken,
  int? accessTokenExpiryMs,
  String? avatarUrl,
  String? country,
  String? product,
  int? lastProfileRefreshMs,
  int? avatarColor,
}) {
  return StoredAccountRecord.validated(
    account: SavedAccount.validated(
      userId: userId,
      displayName: displayName,
      avatarUrl: avatarUrl,
      country: country,
      product: product,
      lastAccessTimestampMs: lastAccessMs,
      lastProfileRefreshTimestampMs: lastProfileRefreshMs,
      avatarColor: avatarColor,
    ),
    spDc: spDc,
    accessToken: accessToken,
    accessTokenExpiryMs: accessTokenExpiryMs,
  );
}

void main() {
  group('StoredAccountRecord fail-fast schema parsing', () {
    test('round-trips valid JSON preserving all fields', () {
      final original = _makeRecord(
        userId: 'alice_01',
        displayName: 'Alice',
        lastAccessMs: 1700000100000,
        spDc: 'sp_dc=AQB_ALICE_COOKIE_987654321',
        accessToken: 'BQD_TOKEN_ALICE',
        accessTokenExpiryMs: 1700003700000,
        avatarUrl: 'https://i.scdn.co/image/alice',
        country: 'US',
        product: 'premium',
        lastProfileRefreshMs: 1700000050000,
        avatarColor: 0xFF1DB954,
      );

      final parsed = StoredAccountRecord.fromJson(original.toJson());
      expect(parsed, equals(original));
      expect(parsed.spDc, equals('AQB_ALICE_COOKIE_987654321'));
    });

    test('throws FormatException when required fields are missing or empty', () {
      expect(
        () => StoredAccountRecord.fromJson(<String, Object?>{
          'spDc': 'AQB_COOKIE_1234567890',
          'displayName': 'No ID',
          'lastAccessTimestampMs': 1000,
        }),
        throwsA(isA<FormatException>()),
      );

      expect(
        () => StoredAccountRecord.fromJson(<String, Object?>{
          'userId': 'alice',
          'spDc': '   ',
          'displayName': 'Alice',
          'lastAccessTimestampMs': 1000,
        }),
        throwsA(isA<FormatException>()),
      );

      expect(
        () => StoredAccountRecord.fromJson(<String, Object?>{
          'userId': 'alice',
          'spDc': 'AQB_COOKIE_1234567890',
          'displayName': '',
          'lastAccessTimestampMs': 1000,
        }),
        throwsA(isA<FormatException>()),
      );

      expect(
        () => StoredAccountRecord.fromJson(<String, Object?>{
          'userId': 'alice',
          'spDc': 'AQB_COOKIE_1234567890',
          'displayName': 'Alice',
          'lastAccessTimestampMs': -5,
        }),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('AccountVaultRepository', () {
    test('deduplicates in-place by canonical userId and sorts descending by lastAccessTimestampMs', () async {
      final storage = _InMemorySecureStorage();
      final vault = AccountVaultRepository(storage: storage);

      await vault.upsertAccount(
        _makeRecord(userId: 'user_a', displayName: 'Alice', lastAccessMs: 1000),
      );
      await vault.upsertAccount(
        _makeRecord(userId: 'user_b', displayName: 'Bob', lastAccessMs: 3000),
      );
      await vault.upsertAccount(
        _makeRecord(userId: 'user_c', displayName: 'Cara', lastAccessMs: 2000),
      );

      final ordered = await vault.getAllAccounts();
      expect(
        ordered.map((a) => a.userId).toList(),
        equals(<String>['user_b', 'user_c', 'user_a']),
      );

      // Re-upsert user_a with newer timestamp -> overwrites in-place (zero duplicates)
      await vault.upsertAccount(
        _makeRecord(
          userId: 'user_a',
          displayName: 'Alice Updated',
          lastAccessMs: 5000,
        ),
      );
      final afterUpdate = await vault.getAllAccounts();
      expect(afterUpdate, hasLength(3));
      expect(
        afterUpdate.map((a) => a.userId).toList(),
        equals(<String>['user_a', 'user_b', 'user_c']),
      );
      expect(afterUpdate.first.displayName, equals('Alice Updated'));

      // getOtherAccounts excludes active user and preserves descending MRU order
      final others = await vault.getOtherAccounts('user_a');
      expect(
        others.map((a) => a.userId).toList(),
        equals(<String>['user_b', 'user_c']),
      );
    });

    test('enforces maxAccounts LRU eviction by smallest lastAccessTimestampMs', () async {
      final storage = _InMemorySecureStorage();
      final vault = AccountVaultRepository(storage: storage, maxAccounts: 3);

      await vault.upsertAccount(
        _makeRecord(userId: 'u1', displayName: 'U1', lastAccessMs: 500),
      );
      await vault.upsertAccount(
        _makeRecord(userId: 'u2', displayName: 'U2', lastAccessMs: 100),
      );
      await vault.upsertAccount(
        _makeRecord(userId: 'u3', displayName: 'U3', lastAccessMs: 900),
      );

      final evicted = await vault.upsertAccount(
        _makeRecord(userId: 'u4', displayName: 'U4', lastAccessMs: 1200),
      );

      expect(evicted, equals(<String>['u2']));
      final remaining = await vault.getAllAccounts();
      expect(
        remaining.map((a) => a.userId).toList(),
        equals(<String>['u4', 'u3', 'u1']),
      );
    });

    test('removes ONLY the specified account, preserving all others', () async {
      final storage = _InMemorySecureStorage();
      final vault = AccountVaultRepository(storage: storage);

      await vault.upsertAccount(
        _makeRecord(userId: 'alice', displayName: 'Alice', lastAccessMs: 2000),
      );
      await vault.upsertAccount(
        _makeRecord(userId: 'bob', displayName: 'Bob', lastAccessMs: 1000),
      );

      expect(await vault.removeAccount('alice'), isTrue);
      expect(await vault.removeAccount('alice'), isFalse);

      final remaining = await vault.getAllAccounts();
      expect(remaining.map((a) => a.userId).toList(), equals(<String>['bob']));
    });

    test('prunes individually corrupt JSON entries without losing valid accounts', () async {
      final storage = _InMemorySecureStorage();
      storage.data[AccountVaultRepository.storageKey] = jsonEncode(<String, Object?>{
        'version': 1,
        'accounts': <String, Object?>{
          'valid_user': _makeRecord(
            userId: 'valid_user',
            displayName: 'Valid User',
            lastAccessMs: 4200,
          ).toJson(),
          'corrupt_user': <String, Object?>{
            'userId': 'corrupt_user',
            'spDc': '',
            'displayName': 'Corrupt',
            'lastAccessTimestampMs': 100,
          },
        },
      });

      final vault = AccountVaultRepository(storage: storage);
      final accounts = await vault.getAllAccounts();
      expect(accounts.map((a) => a.userId).toList(), equals(<String>['valid_user']));

      // Persisted payload was cleaned of the corrupt entry.
      final cleanedRaw = storage.data[AccountVaultRepository.storageKey];
      expect(cleanedRaw, isNotNull);
      if (cleanedRaw case final rawJson?) {
        final decoded = jsonDecode(rawJson) as Map<String, Object?>;
        final savedMap = decoded['accounts'] as Map<String, Object?>;
        expect(savedMap.containsKey('corrupt_user'), isFalse);
        expect(savedMap.containsKey('valid_user'), isTrue);
      }
    });

    test('transparently migrates legacy single-account SpotifyTokenStore once', () async {
      final storage = _InMemorySecureStorage();
      final tokenStore = SpotifyTokenStore(storage: storage);
      await tokenStore.replaceActiveSession(
        spDc: 'sp_dc=AQB_LEGACY_SP_DC_COOKIE_999',
        accessToken: 'BQD_LEGACY_TOKEN',
        accessTokenExpiryMs: 1700005000000,
        activeClientId: AuthClientProfileConfig.webPlayerClientId,
        username: 'legacy_user',
        displayName: 'Legacy User',
        avatarUrl: 'https://i.scdn.co/image/legacy',
        country: 'GB',
        product: 'premium',
      );

      final vault = AccountVaultRepository(
        storage: storage,
        nowMsProvider: () => 1700000000000,
      );

      final migrated = await vault.migrateLegacySingleAccountIfNeeded(tokenStore);
      expect(migrated, isNotNull);
      expect(migrated?.account.userId, equals('legacy_user'));
      expect(migrated?.account.displayName, equals('Legacy User'));
      expect(migrated?.spDc, equals('AQB_LEGACY_SP_DC_COOKIE_999'));
      expect(migrated?.accessToken, equals('BQD_LEGACY_TOKEN'));
      expect(migrated?.accessTokenExpiryMs, equals(1700005000000));

      // Second call is idempotent no-op.
      final secondCall =
          await vault.migrateLegacySingleAccountIfNeeded(tokenStore);
      expect(secondCall, isNull);
    });

    test('isProfileStale enforces Spotify 8-hour TTL', () {
      const baseMs = 1700000000000;
      final neverRefreshed = SavedAccount.validated(
        userId: 'u1',
        displayName: 'U1',
        lastAccessTimestampMs: baseMs,
      );
      expect(AccountVaultRepository.isProfileStale(neverRefreshed, baseMs), isTrue);

      final fresh = neverRefreshed.copyWith(
        lastProfileRefreshTimestampMs: baseMs,
      );
      expect(
        AccountVaultRepository.isProfileStale(
          fresh,
          baseMs + AccountVaultRepository.profileRefreshTtlMs - 1,
        ),
        isFalse,
      );
      expect(
        AccountVaultRepository.isProfileStale(
          fresh,
          baseMs + AccountVaultRepository.profileRefreshTtlMs,
        ),
        isTrue,
      );
    });
  });
}
