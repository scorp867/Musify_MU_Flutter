library;

import 'dart:async';
import 'dart:developer' as dev;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;

import 'package:musify_mu/core/navigation/spotify_uri_navigator.dart';
import 'package:musify_mu/core/offline/domain/repositories/offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/core/profile/domain/entities/resolved_user_profile.dart';
import 'package:musify_mu/core/profile/domain/repositories/user_profile_resolver.dart';
import 'package:musify_mu/features/library/data/cache/library_cache.dart';
import 'package:musify_mu/features/library/data/cache/playlist_detail_cache.dart';
import 'package:musify_mu/features/library/data/sources/playlist_remote_source.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_play_client.dart';
import 'package:musify_mu/features/player/domain/commands/options/logging_params.dart';
import 'package:musify_mu/features/player/domain/commands/options/play_operation.dart';
import 'package:musify_mu/features/player/domain/commands/options/play_options.dart';
import 'package:musify_mu/features/player/domain/commands/options/play_trigger.dart';
import 'package:musify_mu/features/player/domain/commands/options/player_option_overrides.dart';
import 'package:musify_mu/features/player/domain/commands/options/prepare_play_options.dart';
import 'package:musify_mu/features/player/domain/commands/options/skip_to_track.dart';
import 'package:musify_mu/features/player/domain/commands/play_command.dart';
import 'package:musify_mu/features/player/domain/models/context.dart';
import 'package:musify_mu/features/player/domain/models/context_page.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/play_origin.dart';
import 'package:musify_mu/features/player/domain/models/player_response.dart';
import 'package:musify_mu/features/playlist/data/client/playlist_data_client.dart';
import 'package:musify_mu/features/playlist/data/client/playlist_modification_client.dart';
import 'package:musify_mu/features/playlist/data/client/playlist_play_client.dart';
import 'package:musify_mu/features/playlist/data/decorator/playlist_kodiak_decorator.dart';
import 'package:musify_mu/features/playlist/data/mappers/playlist_proto_mappers.dart';
import 'package:musify_mu/features/playlist/data/proto/playlist_esperanto_proto.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_entity.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_metadata.dart';
import 'package:musify_mu/features/playlist/domain/models/sort_order.dart';
import 'package:musify_mu/features/playlist/domain/repositories/playlist_repository.dart';
import 'package:musify_mu/features/playlist/presentation/extensions/track_item_metadata_presentation.dart';

/// 1:1 Implementation of Spotify PlaylistRepository.
/// Interconnects Esperanto transport, ContextPlayer, remote sources, cache, and Kodiak decoration.
///
/// 1:1 replica of decompiled Spotify Android classes:
/// - `p199p/gml.java#L350` & `L532`: Resolves Liked Songs to canonical playlist ID `37i9dQZF1F5p3rmiWPIYgZ`
/// - `p199p/d8l1.java#m37036x`: Canonical collection tracks identifier
/// - `p199p/jox.java#L34` & `p199p/wmb0.java#L256`: Overrides title to Liked Songs
class PlaylistRepositoryImpl implements PlaylistRepository {
  final PlaylistDataClient _dataClient;
  final PlaylistModificationClient _modificationClient;
  final PlaylistPlayClient _playClient;
  final ContextPlayerPlayClient _contextPlayerPlayClient;
  final PlaylistRemoteSource? _remoteSource;
  final PlaylistDetailCache? _cache;
  final LibraryCache? _libraryCache;
  final PlaylistKodiakDecorator? _kodiakDecorator;
  final UserProfileResolver? _userProfileResolver;
  final OfflineAvailabilityRepository? _offlineRepository;
  final OfflineDownloadManager? _offlineDownloadManager;
  final String _staticUsername;
  final String Function()? _currentUsernameProvider;

  /// High-performance memory cache for instant, zero-latency playback startup
  final Map<String, PlaylistEntity> _memoryCache = {};

  PlaylistRepositoryImpl({
    required PlaylistDataClient dataClient,
    required PlaylistModificationClient modificationClient,
    required PlaylistPlayClient playClient,
    required ContextPlayerPlayClient contextPlayerPlayClient,
    PlaylistRemoteSource? remoteSource,
    PlaylistDetailCache? cache,
    LibraryCache? libraryCache,
    PlaylistKodiakDecorator? kodiakDecorator,
    UserProfileResolver? userProfileResolver,
    OfflineAvailabilityRepository? offlineRepository,
    OfflineDownloadManager? offlineDownloadManager,
    String currentUsername = '',
    String Function()? currentUsernameProvider,
  })  : _dataClient = dataClient,
        _modificationClient = modificationClient,
        _playClient = playClient,
        _contextPlayerPlayClient = contextPlayerPlayClient,
        _remoteSource = remoteSource,
        _cache = cache,
        _libraryCache = libraryCache,
        _kodiakDecorator = kodiakDecorator,
        _userProfileResolver = userProfileResolver,
        _offlineRepository = offlineRepository,
        _offlineDownloadManager = offlineDownloadManager,
        _staticUsername = currentUsername,
        _currentUsernameProvider = currentUsernameProvider;

  String get _currentUsername {
    if (_currentUsernameProvider case final provider?) {
      return provider();
    }
    return _staticUsername;
  }

  /// Clears all in-memory cached playlists on logout or account switch so
  /// outgoing user playlists are never returned to the incoming user.
  void clearMemoryCache() {
    _memoryCache.clear();
  }

  Set<String> _collectProfileUsernames(PlaylistEntity entity) {
    final usernames = <String>{};
    final ownerUsername = entity.metadata.ownerUsername.trim();
    if (ownerUsername.isNotEmpty) {
      usernames.add(ownerUsername);
    } else if (SpotifyUriNavigator.isLikedSongsUri(entity.metadata.uri) &&
        _currentUsername.trim().isNotEmpty) {
      usernames.add(_currentUsername.trim());
    }
    for (final item in entity.items) {
      final addedBy = item.addedBy.trim();
      if (addedBy.isNotEmpty) {
        usernames.add(addedBy);
      }
    }
    return usernames;
  }

  PlaylistEntity _enrichProfilesSync(PlaylistEntity entity) {
    final resolver = _userProfileResolver;
    if (resolver == null) return entity;

    final usernames = _collectProfileUsernames(entity);
    if (usernames.isEmpty) return entity;

    final cachedProfiles = <String, ResolvedUserProfile>{};
    for (final username in usernames) {
      if (resolver.getCachedSync(username) case final profile?) {
        cachedProfiles[profile.username] = profile;
        final canonical = ResolvedUserProfile.normalizeUsername(username);
        if (canonical.isNotEmpty) {
          cachedProfiles[canonical] = profile;
        }
      }
    }
    if (cachedProfiles.isEmpty) return entity;

    return PlaylistProtoMappers.applyResolvedProfiles(
      entity,
      cachedProfiles,
      currentUsername: _currentUsername,
    );
  }

  Future<PlaylistEntity> _enrichProfilesAsync(
    PlaylistEntity entity, {
    bool allowNetwork = true,
  }) async {
    final resolver = _userProfileResolver;
    if (resolver == null) return entity;

    final usernames = _collectProfileUsernames(entity);
    if (usernames.isEmpty) return entity;

    final resolved = await resolver.resolveBatch(
      usernames,
      allowNetwork: allowNetwork,
    );
    if (resolved.isEmpty) return entity;

    return PlaylistProtoMappers.applyResolvedProfiles(
      entity,
      resolved,
      currentUsername: _currentUsername,
    );
  }

  PlaylistEntity _withCurrentOfflineState(PlaylistEntity entity) {
    final offlineRepo = _offlineRepository;
    if (offlineRepo == null) return entity;
    return PlaylistKodiakDecorator.applyOfflineSnapshot(
      entity,
      offlineRepo.currentSnapshot,
    );
  }

  static bool _isContextDownloadActive(OfflineContextState state) {
    return switch (state) {
      OfflineContextRequested() ||
      OfflineContextWaiting() ||
      OfflineContextDownloading() ||
      OfflineContextDownloaded() =>
        true,
      OfflineContextNotDownloaded() || OfflineContextError() => false,
    };
  }

  /// Ensures the playlist structure (protobuf bytes when fetchable, plus track
  /// URIs & cover URL) is persisted in [PlaylistDetailCache] before starting an
  /// explicit offline download so the playlist remains browseable offline.
  Future<List<String>> ensurePlaylistCachedForOffline(String playlistUri) async {
    final playlistId = _extractPlaylistId(playlistUri);
    final isLiked = SpotifyUriNavigator.isLikedSongsUri(playlistUri);

    if (_cache case final cache?) {
      final existingBytes = await cache.getRawBytes(playlistId);
      if (existingBytes != null && existingBytes.isNotEmpty) {
        final rawEntity = PlaylistProtoMappers.fromBytes(
          existingBytes,
          playlistUri: playlistUri,
          currentUsername: _currentUsername,
        );
        return rawEntity.items.map((i) => i.uri).toList(growable: false);
      }

      if (_remoteSource case final remote?) {
        try {
          final remoteBytes = await remote.fetchFull(playlistId);
          if (remoteBytes != null && remoteBytes.isNotEmpty) {
            final rawEntity = PlaylistProtoMappers.fromBytes(
              remoteBytes,
              playlistUri: playlistUri,
              currentUsername: _currentUsername,
            );
            final uris =
                rawEntity.items.map((i) => i.uri).toList(growable: false);
            await cache.put(
              playlistId: playlistId,
              revision: '',
              trackUris: uris,
              coverUrl: rawEntity.pictureUrl,
              rawBytes: remoteBytes,
            );
            final decorated = _kodiakDecorator != null
                ? await _kodiakDecorator.decorate(rawEntity)
                : rawEntity;
            final enriched = await _enrichProfilesAsync(decorated);
            _memoryCache[playlistId] = enriched;
            _memoryCache[playlistUri] = enriched;
            return uris;
          }
        } catch (e, stack) {
          dev.log(
            'PlaylistRepository: remote persist for offline skipped ($playlistUri): $e',
            name: 'PlaylistRepository',
            error: e,
            stackTrace: stack,
          );
        }
      }

      if (isLiked && _libraryCache != null) {
        final colBytes = await _libraryCache.getStructureBytes('col_collection');
        if (colBytes != null && colBytes.isNotEmpty) {
          final rawEntity = PlaylistProtoMappers.fromCollectionBytes(
            colBytes,
            playlistUri: playlistUri,
            currentUsername: _currentUsername,
          );
          final uris =
              rawEntity.items.map((i) => i.uri).toList(growable: false);
          await cache.put(
            playlistId: playlistId,
            revision: '',
            trackUris: uris,
            coverUrl: rawEntity.pictureUrl,
          );
          return uris;
        }
      }
    }

    final cachedInMem = switch (_memoryCache[playlistUri]) {
      final byUri? => byUri,
      null => _memoryCache[playlistId],
    };
    if (cachedInMem != null && cachedInMem.items.isNotEmpty) {
      final uris = cachedInMem.items.map((i) => i.uri).toList(growable: false);
      await _cache?.put(
        playlistId: playlistId,
        revision: '',
        trackUris: uris,
        coverUrl: cachedInMem.pictureUrl,
      );
      return uris;
    }

    final loaded = await getPlaylist(playlistUri);
    final uris = loaded.items.map((i) => i.uri).toList(growable: false);
    if (uris.isNotEmpty) {
      await _cache?.put(
        playlistId: playlistId,
        revision: '',
        trackUris: uris,
        coverUrl: loaded.pictureUrl,
      );
    }
    return uris;
  }

  /// Toggles explicit offline download for [playlistUri], persisting its
  /// structure in [PlaylistDetailCache] before queuing in [OfflineDownloadManager].
  Future<Result<void, OfflineErrorCode>> setDownloaded({
    required String playlistUri,
    required bool download,
    List<String> trackUris = const [],
  }) async {
    final manager = _offlineDownloadManager;
    if (manager == null) {
      return const Result<void, OfflineErrorCode>.failure(
        OfflineErrorCode.notAllowed,
      );
    }
    if (!download) {
      return manager.removeContextDownload(playlistUri);
    }
    final cachedUris = await ensurePlaylistCachedForOffline(playlistUri);
    final effectiveUris = trackUris.isNotEmpty ? trackUris : cachedUris;
    return manager.downloadContext(playlistUri, trackUris: effectiveUris);
  }

  @override
  Stream<PlaylistEntity> subscribe(
    String playlistUri, {
    ProvidedSortOrder sortOrder = ProvidedSortOrder.custom,
  }) {
    final offlineRepo = _offlineRepository;
    if (offlineRepo == null) {
      return _subscribeStructure(playlistUri, sortOrder: sortOrder);
    }

    return Stream<PlaylistEntity>.multi((controller) {
      StreamSubscription<PlaylistEntity>? structureSub;
      StreamSubscription<OfflineAvailabilitySnapshot>? offlineSub;

      PlaylistEntity? latestStructure;
      PlaylistEntity? lastEmitted;
      List<String>? lastReconciledUris;
      var hasEmitted = false;

      void emitCombined(
        PlaylistEntity structure,
        OfflineAvailabilitySnapshot snapshot,
      ) {
        if (controller.isClosed) return;
        final combined = PlaylistKodiakDecorator.applyOfflineSnapshot(
          structure,
          snapshot,
        );
        if (hasEmitted && combined == lastEmitted) {
          return;
        }
        hasEmitted = true;
        lastEmitted = combined;
        final playlistId = _extractPlaylistId(playlistUri);
        _memoryCache[playlistId] = combined;
        _memoryCache[playlistUri] = combined;
        controller.add(combined);
      }

      structureSub = _subscribeStructure(
        playlistUri,
        sortOrder: sortOrder,
      ).listen(
        (entity) {
          latestStructure = entity;
          final snapshot = offlineRepo.currentSnapshot;
          final ctxState = snapshot.contextStateFor(playlistUri);
          if (_isContextDownloadActive(ctxState) && entity.items.isNotEmpty) {
            final nextUris =
                entity.items.map((i) => i.uri).toList(growable: false);
            if (lastReconciledUris == null) {
              lastReconciledUris = nextUris;
            } else if (!listEquals(lastReconciledUris, nextUris)) {
              lastReconciledUris = nextUris;
              if (_offlineDownloadManager case final mgr?) {
                unawaited(
                  mgr.downloadContext(playlistUri, trackUris: nextUris),
                );
              }
            }
          } else {
            lastReconciledUris = null;
          }
          emitCombined(entity, snapshot);
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!hasEmitted && !controller.isClosed) {
            controller.addError(error, stackTrace);
            unawaited(controller.close());
          } else {
            dev.log(
              'PlaylistRepository: structure stream error after data ($playlistUri): $error',
              name: 'PlaylistRepository',
              error: error,
              stackTrace: stackTrace,
            );
          }
        },
      );

      offlineSub = offlineRepo.watchSnapshot().listen((snapshot) {
        if (latestStructure case final structure?) {
          emitCombined(structure, snapshot);
        }
      });

      controller.onCancel = () async {
        await structureSub?.cancel();
        structureSub = null;
        await offlineSub?.cancel();
        offlineSub = null;
      };
    });
  }

  Stream<PlaylistEntity> _subscribeStructure(
    String playlistUri, {
    ProvidedSortOrder sortOrder = ProvidedSortOrder.custom,
  }) async* {
    final playlistId = _extractPlaylistId(playlistUri);
    final isLiked = SpotifyUriNavigator.isLikedSongsUri(playlistUri);
    bool hasEmittedData = false;

    // 1. Emit disk cache immediately (enriched from local DataPool + sync profile cache first)
    if (_cache != null) {
      try {
        final cachedBytes = await _cache.getRawBytes(playlistId);
        if (cachedBytes != null && cachedBytes.isNotEmpty) {
          final cachedEntity = PlaylistProtoMappers.fromBytes(
            cachedBytes,
            playlistUri: playlistUri,
            currentUsername: _currentUsername,
            sortOrder: sortOrder,
          );
          final cacheDecorated = _kodiakDecorator != null
              ? await _kodiakDecorator.decorateFromCache(cachedEntity)
              : cachedEntity;
          final locallyDecorated = _enrichProfilesSync(cacheDecorated);
          _memoryCache[playlistId] = locallyDecorated;
          _memoryCache[playlistUri] = locallyDecorated;
          yield locallyDecorated;
          hasEmittedData = true;

          final baseDecorated =
              _kodiakDecorator != null && cacheDecorated.items.isNotEmpty
                  ? await _kodiakDecorator.decorate(cachedEntity)
                  : cacheDecorated;
          final fullyEnriched = await _enrichProfilesAsync(baseDecorated);
          if (fullyEnriched != locallyDecorated) {
            _memoryCache[playlistId] = fullyEnriched;
            _memoryCache[playlistUri] = fullyEnriched;
            yield fullyEnriched;
          }
        } else if (isLiked && _libraryCache != null) {
          final colBytes = await _libraryCache.getStructureBytes(
            'col_collection',
          );
          if (colBytes != null && colBytes.isNotEmpty) {
            final cachedEntity = PlaylistProtoMappers.fromCollectionBytes(
              colBytes,
              playlistUri: playlistUri,
              currentUsername: _currentUsername,
              sortOrder: sortOrder,
            );
            final cacheDecorated = _kodiakDecorator != null
                ? await _kodiakDecorator.decorateFromCache(cachedEntity)
                : cachedEntity;
            final locallyDecorated = _enrichProfilesSync(cacheDecorated);
            _memoryCache[playlistId] = locallyDecorated;
            _memoryCache[playlistUri] = locallyDecorated;
            yield locallyDecorated;
            hasEmittedData = true;

            final baseDecorated =
                _kodiakDecorator != null && cacheDecorated.items.isNotEmpty
                    ? await _kodiakDecorator.decorate(cachedEntity)
                    : cacheDecorated;
            final fullyEnriched = await _enrichProfilesAsync(baseDecorated);
            if (fullyEnriched != locallyDecorated) {
              _memoryCache[playlistId] = fullyEnriched;
              _memoryCache[playlistUri] = fullyEnriched;
              yield fullyEnriched;
            }
          }
        }
      } on FormatException catch (e) {
        dev.log(
          'Corrupted playlist cache for $playlistUri: $e',
          name: 'PlaylistRepository',
        );
      }
    }

    // 2. Fetch fresh snapshot from remote source (critical for non-library playlists)
    if (_remoteSource != null) {
      try {
        final remoteBytes = await _remoteSource.fetchFull(playlistId);
        if (remoteBytes != null && remoteBytes.isNotEmpty) {
          final rawEntity = PlaylistProtoMappers.fromBytes(
            remoteBytes,
            playlistUri: playlistUri,
            currentUsername: _currentUsername,
            sortOrder: sortOrder,
          );
          _cache?.put(
            playlistId: playlistId,
            revision: '',
            trackUris: rawEntity.items.map((i) => i.uri).toList(),
            coverUrl: rawEntity.pictureUrl,
            rawBytes: remoteBytes,
          );

          final decoratedEntity = _kodiakDecorator != null
              ? await _kodiakDecorator.decorate(rawEntity)
              : rawEntity;
          final enrichedEntity = await _enrichProfilesAsync(decoratedEntity);

          _memoryCache[playlistId] = enrichedEntity;
          _memoryCache[playlistUri] = enrichedEntity;
          yield enrichedEntity;
          hasEmittedData = true;
        } else if (!hasEmittedData) {
          if (isLiked && _libraryCache != null) {
            final colBytes = await _libraryCache.getStructureBytes('col_collection');
            if (colBytes != null && colBytes.isNotEmpty) {
              final rawEntity = PlaylistProtoMappers.fromCollectionBytes(
                colBytes,
                playlistUri: playlistUri,
                currentUsername: _currentUsername,
                sortOrder: sortOrder,
              );
              final cacheDecorated = _kodiakDecorator != null
                  ? await _kodiakDecorator.decorateFromCache(rawEntity)
                  : rawEntity;
              final locallyDecorated = _enrichProfilesSync(cacheDecorated);
              _memoryCache[playlistId] = locallyDecorated;
              _memoryCache[playlistUri] = locallyDecorated;
              yield locallyDecorated;
              hasEmittedData = true;

              final baseDecorated = _kodiakDecorator != null
                  ? await _kodiakDecorator.decorate(rawEntity)
                  : cacheDecorated;
              final enrichedEntity = await _enrichProfilesAsync(baseDecorated);
              if (enrichedEntity != locallyDecorated) {
                _memoryCache[playlistId] = enrichedEntity;
                _memoryCache[playlistUri] = enrichedEntity;
                yield enrichedEntity;
              }
            }
          }
          if (!hasEmittedData) {
            throw StateError('Empty playlist response for $playlistUri');
          }
        }
      } catch (e, stack) {
        dev.log(
          'Failed to fetch remote playlist: $e',
          name: 'PlaylistRepository',
          error: e,
          stackTrace: stack,
        );
        if (!hasEmittedData) {
          if (isLiked && _libraryCache != null) {
            final colBytes = await _libraryCache.getStructureBytes('col_collection');
            if (colBytes != null && colBytes.isNotEmpty) {
              final rawEntity = PlaylistProtoMappers.fromCollectionBytes(
                colBytes,
                playlistUri: playlistUri,
                currentUsername: _currentUsername,
                sortOrder: sortOrder,
              );
              final locallyDecorated = await _enrichProfilesAsync(
                _kodiakDecorator != null
                    ? await _kodiakDecorator.decorateFromCache(rawEntity)
                    : rawEntity,
                allowNetwork: false,
              );

              _memoryCache[playlistId] = locallyDecorated;
              _memoryCache[playlistUri] = locallyDecorated;
              yield locallyDecorated;
              hasEmittedData = true;
            }
          }
          if (!hasEmittedData) {
            // If no cache was emitted, propagate the failure so the UI transitions out of loading
            rethrow;
          }
        }
      }
    } else if (!hasEmittedData) {
      if (isLiked && _libraryCache != null) {
        final colBytes = await _libraryCache.getStructureBytes('col_collection');
        if (colBytes != null && colBytes.isNotEmpty) {
          final rawEntity = PlaylistProtoMappers.fromCollectionBytes(
            colBytes,
            playlistUri: playlistUri,
            currentUsername: _currentUsername,
            sortOrder: sortOrder,
          );
          final locallyDecorated = await _enrichProfilesAsync(
            _kodiakDecorator != null
                ? await _kodiakDecorator.decorateFromCache(rawEntity)
                : rawEntity,
          );

          _memoryCache[playlistId] = locallyDecorated;
          _memoryCache[playlistUri] = locallyDecorated;
          yield locallyDecorated;
          hasEmittedData = true;
        }
      }
      if (!hasEmittedData) {
        throw StateError('No remote source or cache available for $playlistUri');
      }
    }

    // 3. Listen to live Esperanto updates if available
    final request = PlaylistGetRequest(
      uri: playlistUri,
      query: PlaylistQuery(
        providedSortInternalId: sortOrder.id,
      ),
    );

    try {
      final esperantoStream = _dataClient.subscribe(request);
      await for (final response in esperantoStream) {
        if (response.dataPayload.isNotEmpty) {
          final bytes = Uint8List.fromList(response.dataPayload);
          final rawEntity = PlaylistProtoMappers.fromBytes(
            bytes,
            playlistUri: playlistUri,
            currentUsername: _currentUsername,
            sortOrder: sortOrder,
          );
          _cache?.put(
            playlistId: playlistId,
            revision: '',
            trackUris: rawEntity.items.map((i) => i.uri).toList(),
            coverUrl: rawEntity.pictureUrl,
            rawBytes: bytes,
          );

          final decoratedEntity = _kodiakDecorator != null
              ? await _kodiakDecorator.decorate(rawEntity)
              : rawEntity;
          final enrichedEntity = await _enrichProfilesAsync(decoratedEntity);

          _memoryCache[playlistId] = enrichedEntity;
          _memoryCache[playlistUri] = enrichedEntity;
          yield enrichedEntity;
        }
      }
    } catch (e, stack) {
      dev.log(
        'Esperanto live stream ended for $playlistUri: $e',
        name: 'PlaylistRepository',
        error: e,
        stackTrace: stack,
      );
    }
  }

  @override
  Future<PlaylistEntity> getPlaylist(
    String playlistUri, {
    ProvidedSortOrder sortOrder = ProvidedSortOrder.custom,
  }) async {
    final playlistId = _extractPlaylistId(playlistUri);
    final isLiked = SpotifyUriNavigator.isLikedSongsUri(playlistUri);

    if (_remoteSource != null) {
      try {
        final remoteBytes = await _remoteSource.fetchFull(playlistId);
        if (remoteBytes != null && remoteBytes.isNotEmpty) {
          final rawEntity = PlaylistProtoMappers.fromBytes(
            remoteBytes,
            playlistUri: playlistUri,
            currentUsername: _currentUsername,
            sortOrder: sortOrder,
          );
          _cache?.put(
            playlistId: playlistId,
            revision: '',
            trackUris: rawEntity.items.map((i) => i.uri).toList(),
            coverUrl: rawEntity.pictureUrl,
            rawBytes: remoteBytes,
          );

          final decorated = _kodiakDecorator != null
              ? await _kodiakDecorator.decorate(rawEntity)
              : rawEntity;
          final result = _withCurrentOfflineState(
            await _enrichProfilesAsync(decorated),
          );
          _memoryCache[playlistId] = result;
          _memoryCache[playlistUri] = result;
          return result;
        }
      } catch (e, stack) {
        dev.log(
          'Failed remote getPlaylist: $e',
          name: 'PlaylistRepository',
          error: e,
          stackTrace: stack,
        );
      }
    }

    if (_cache != null) {
      final cachedBytes = await _cache.getRawBytes(playlistId);
      if (cachedBytes != null && cachedBytes.isNotEmpty) {
        final rawEntity = PlaylistProtoMappers.fromBytes(
          cachedBytes,
          playlistUri: playlistUri,
          currentUsername: _currentUsername,
          sortOrder: sortOrder,
        );

        final decorated = _kodiakDecorator != null
            ? await _kodiakDecorator.decorateFromCache(rawEntity)
            : rawEntity;
        final result = _withCurrentOfflineState(
          await _enrichProfilesAsync(decorated),
        );
        _memoryCache[playlistId] = result;
        _memoryCache[playlistUri] = result;
        return result;
      }
    }

    if (isLiked && _libraryCache != null) {
      final colBytes = await _libraryCache.getStructureBytes('col_collection');
      if (colBytes != null && colBytes.isNotEmpty) {
        final rawEntity = PlaylistProtoMappers.fromCollectionBytes(
          colBytes,
          playlistUri: playlistUri,
          currentUsername: _currentUsername,
          sortOrder: sortOrder,
        );

        final decorated = _kodiakDecorator != null
            ? await _kodiakDecorator.decorateFromCache(rawEntity)
            : rawEntity;
        final result = _withCurrentOfflineState(
          await _enrichProfilesAsync(decorated),
        );
        _memoryCache[playlistId] = result;
        _memoryCache[playlistUri] = result;
        return result;
      }
    }

    final fallback = _withCurrentOfflineState(
      await _enrichProfilesAsync(
        PlaylistEntity(
          metadata: PlaylistMetadata(
            uri: playlistUri,
            name: isLiked ? 'Liked Songs' : 'Playlist',
            ownerUsername: isLiked ? _currentUsername : '',
            picture: isLiked
                ? 'https://misc.scdn.co/liked-songs/liked-songs-300.png'
                : '',
          ),
          items: const [],
          isLoaded: false,
        ),
        allowNetwork: false,
      ),
    );
    _memoryCache[playlistId] = fallback;
    _memoryCache[playlistUri] = fallback;
    return fallback;
  }

  @override
  Future<void> modifyPlaylist({
    required String playlistUri,
    List<String> addUris = const [],
    List<String> removeUris = const [],
    int? insertPosition,
  }) async {
    final request = PlaylistModificationRequest(
      uri: playlistUri,
      addUris: addUris,
      removeUris: removeUris,
      insertPosition: insertPosition,
    );
    await _modificationClient.modify(request);

    final offlineRepo = _offlineRepository;
    final downloadMgr = _offlineDownloadManager;
    if (offlineRepo != null &&
        downloadMgr != null &&
        _isContextDownloadActive(
          offlineRepo.currentSnapshot.contextStateFor(playlistUri),
        )) {
      final refreshed = await getPlaylist(playlistUri);
      await downloadMgr.downloadContext(
        playlistUri,
        trackUris: refreshed.items.map((i) => i.uri).toList(growable: false),
      );
    }
  }

  @override
  Future<void> setFollowed({
    required String playlistUri,
    required bool follow,
  }) async {
    // Spotify sets follow flag by updating playlist metadata
    final request = PlaylistModificationRequest(
      uri: playlistUri,
    );
    await _modificationClient.modify(request);
  }

  @override
  Future<void> playPlaylist({
    required String playlistUri,
    String? skipToUri,
    bool shuffle = false,
    LoggingParams? loggingParams,
  }) async {
    final playlistId = _extractPlaylistId(playlistUri);
    final isLiked = SpotifyUriNavigator.isLikedSongsUri(playlistUri);
    PlaylistEntity? entity = switch (_memoryCache[playlistId]) {
      final byId? => byId,
      null => _memoryCache[playlistUri],
    };

    if (entity == null || entity.items.isEmpty) {
      if (_cache != null) {
        final cachedBytes = await _cache.getRawBytes(playlistId);
        if (cachedBytes != null && cachedBytes.isNotEmpty) {
          final rawEntity = PlaylistProtoMappers.fromBytes(
            cachedBytes,
            playlistUri: playlistUri,
            currentUsername: _currentUsername,
          );
          entity = _kodiakDecorator != null
              ? await _kodiakDecorator.decorateFromCache(rawEntity)
              : rawEntity;
          _memoryCache[playlistId] = entity;
          _memoryCache[playlistUri] = entity;
        }
      }
      if ((entity == null || entity.items.isEmpty) &&
          isLiked &&
          _libraryCache != null) {
        final colBytes =
            await _libraryCache.getStructureBytes('col_collection');
        if (colBytes != null && colBytes.isNotEmpty) {
          final rawEntity = PlaylistProtoMappers.fromCollectionBytes(
            colBytes,
            playlistUri: playlistUri,
            currentUsername: _currentUsername,
          );
          entity = _kodiakDecorator != null
              ? await _kodiakDecorator.decorateFromCache(rawEntity)
              : rawEntity;
          _memoryCache[playlistId] = entity;
          _memoryCache[playlistUri] = entity;
        }
      }
    } else if (_kodiakDecorator != null &&
        entity.items.any((item) => item.title.isEmpty)) {
      entity = await _kodiakDecorator.decorateFromCache(entity);
      _memoryCache[playlistId] = entity;
      _memoryCache[playlistUri] = entity;
    }

    if (entity == null || entity.items.isEmpty) {
      try {
        entity = await getPlaylist(playlistUri);
        _memoryCache[playlistId] = entity;
        _memoryCache[playlistUri] = entity;
      } catch (e, stack) {
        dev.log(
          'Failed getPlaylist in playPlaylist: $e',
          name: 'PlaylistRepository',
          error: e,
          stackTrace: stack,
        );
      }
    }

    List<ContextPage>? pages;
    if (entity != null && entity.items.isNotEmpty) {
      final contextTracks = entity.items.map((item) {
        final metadata = <String, String>{
          ContextTrackMetadata.keyTitle: item.title,
          ContextTrackMetadata.keyArtistName: item.subtitle,
          if (item.albumName.isNotEmpty)
            ContextTrackMetadata.keyAlbumTitle: item.albumName,
          if (item.imageXlargeUrl.isNotEmpty)
            ContextTrackMetadata.keyImageXlargeUrl: item.imageXlargeUrl,
          if (item.imageLargeUrl.isNotEmpty)
            ContextTrackMetadata.keyImageLargeUrl: item.imageLargeUrl,
          if (item.imageUrl.isNotEmpty)
            ContextTrackMetadata.keyImageUrl: item.imageUrl,
          if (item.imageSmallUrl.isNotEmpty)
            ContextTrackMetadata.keyImageSmallUrl: item.imageSmallUrl,
          if (item.durationMs > 0)
            ContextTrackMetadata.keyDuration: item.durationMs.toString(),
          ContextTrackMetadata.keyIsExplicit:
              item.isExplicit ? 'true' : 'false',
          ContextTrackMetadata.keyContextUri: playlistUri,
          ContextTrackMetadata.keyIsQueued: 'false',
        };
        final trackMeta = item.trackMetadata;
        if (trackMeta != null) {
          if (trackMeta.albumUri.isNotEmpty) {
            metadata[ContextTrackMetadata.keyAlbumUri] = trackMeta.albumUri;
          }
          if (trackMeta.artistUris.isNotEmpty) {
            metadata[ContextTrackMetadata.keyArtistUri] =
                trackMeta.artistUris.first;
          }
        }
        return ContextTrack.builder(item.uri)
            .uid(item.uid)
            .metadata(metadata)
            .build();
      }).toList(growable: false);

      // 1:1 Spotify Context resolution: Partition into 30-track ContextPage chunks
      const int pageSize = 30;
      final totalPages = (contextTracks.length / pageSize).ceil();
      pages = List.generate(totalPages, (pageIdx) {
        final start = pageIdx * pageSize;
        final end = math.min(start + pageSize, contextTracks.length);
        final isLast = pageIdx == totalPages - 1;
        final pageUrl = 'context://$playlistUri?page=$pageIdx';
        final nextPageUrl =
            isLast ? '' : 'context://$playlistUri?page=${pageIdx + 1}';
        return ContextPage.builder()
            .pageUrl(pageUrl)
            .nextPageUrl(nextPageUrl)
            .tracks(contextTracks.sublist(start, end))
            .build();
      });
    } else if (skipToUri != null && skipToUri.isNotEmpty) {
      // Offline fallback: if the playlist structure is not yet cached on disk,
      // still seed the tapped track so the backend switches to that song immediately.
      final fallbackTrack = ContextTrack.builder(skipToUri).build();
      pages = <ContextPage>[
        ContextPage.builder()
            .pageUrl('context://$playlistUri?page=0')
            .nextPageUrl('')
            .tracks(<ContextTrack>[fallbackTrack])
            .build(),
      ];
    }

    final command = PlayCommand(
      context: Context(
        uri: playlistUri,
        url: 'context://$playlistUri',
        metadata: {
          if (entity != null && entity.name.isNotEmpty)
            'context_description': entity.name,
          if (entity != null && entity.pictureUrl.isNotEmpty)
            'image_url': entity.pictureUrl,
        },
        pages: pages,
      ),
      playOrigin: PlayOrigin(
        featureIdentifier: 'playlist',
        viewUri: playlistUri,
        referrerIdentifier: 'playlist',
      ),
      options: PreparePlayOptions(
        skipTo: skipToUri != null ? SkipToTrack(trackUri: skipToUri) : null,
        playerOptionsOverride: shuffle
            ? PlayerOptionOverrides.builder().shufflingContext(true).build()
            : null,
      ),
      playOptions: const PlayOptions(
        operation: PlayOperation.replace,
        trigger: PlayTrigger.immediately,
      ),
      loggingParams: loggingParams,
    );

    // Route through ContextPlayerPlayClient, fallback to PlaylistPlayClient if rejected or failed
    try {
      final resp = await _contextPlayerPlayClient.play(command);
      if (resp is PlayerResponseFailure) {
        dev.log(
          'ContextPlayer play returned failure: ${resp.reasons}. Falling back to PlaylistPlayClient.',
          name: 'PlaylistRepository',
        );
        final playRequest = PlaylistPlayRequest(
          playlistQuery: PlaylistQuery(
            textFilter: playlistUri,
          ),
        );
        await _playClient.play(playRequest);
      }
    } catch (e, stack) {
      dev.log(
        'ContextPlayer play threw: $e. Falling back to PlaylistPlayClient.',
        name: 'PlaylistRepository',
        error: e,
        stackTrace: stack,
      );
      final playRequest = PlaylistPlayRequest(
        playlistQuery: PlaylistQuery(
          textFilter: playlistUri,
        ),
      );
      await _playClient.play(playRequest);
    }
  }

  String _extractPlaylistId(String rawUri) {
    var uri = rawUri.trim();
    if (uri.contains('?')) {
      uri = uri.split('?').first;
    }
    // 1:1 Spotify Android `p199p/gml.java#L350` & `p199p/gml.java#L532`:
    // Liked songs / collection tracks resolves to canonical playlist ID 37i9dQZF1F5p3rmiWPIYgZ
    if (SpotifyUriNavigator.isLikedSongsUri(uri)) {
      return '37i9dQZF1F5p3rmiWPIYgZ';
    }
    if (uri.startsWith('spotify:playlist:')) {
      return uri.substring('spotify:playlist:'.length);
    }
    if (uri.startsWith('spotify:user:') && uri.contains(':playlist:')) {
      return uri.split(':playlist:').last;
    }
    final parsed = Uri.tryParse(rawUri);
    if (parsed != null && parsed.pathSegments.contains('playlist')) {
      final idx = parsed.pathSegments.indexOf('playlist');
      if (idx + 1 < parsed.pathSegments.length) {
        return parsed.pathSegments[idx + 1];
      }
    }
    return uri;
  }
}
