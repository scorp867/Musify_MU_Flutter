import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/audio/android_media_session_bridge.dart';
import 'package:musify_mu/features/connect/application/mobius/connect_mobius_controller.dart';
import 'package:musify_mu/features/connect/application/sorting/device_picker_sorting_database.dart';
import 'package:musify_mu/features/connect/application/volume/remote_volume_controller.dart';
import 'package:musify_mu/features/connect/data/esperanto/connect_service_client.dart';
import 'package:musify_mu/features/connect/data/esperanto/connect_volume_service_client.dart';
import 'package:musify_mu/features/connect/data/esperanto/dodo_service_client.dart';
import 'package:musify_mu/features/connect/data/proto/es_connect_messages.pb.dart'
    as connect_pb;
import 'package:musify_mu/features/player/application/queue/mobius/player_queue_mobius_controller.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/esperanto/esperanto_transport.dart';
import 'package:musify_mu/features/player/domain/commands/pause_command.dart';
import 'package:musify_mu/features/player/domain/commands/resume_command.dart';
import 'package:musify_mu/features/player/domain/commands/seek_to_command.dart';
import 'package:musify_mu/features/player/domain/commands/skip_to_next_track_command.dart';
import 'package:musify_mu/features/player/domain/commands/skip_to_prev_track_command.dart';
import 'package:musify_mu/features/player/domain/commands/stop_command.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/player_response.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';
import 'package:musify_mu/features/player/domain/models/restrictions.dart';
import 'package:musify_mu/features/vault/data/services/playback_privacy_proxy.dart';
import 'package:musify_mu/features/vault/domain/entities/gesture_template.dart';
import 'package:musify_mu/features/vault/domain/entities/private_playlist.dart';
import 'package:musify_mu/features/vault/domain/entities/private_track_ref.dart';
import 'package:musify_mu/features/vault/domain/entities/vault_config.dart';
import 'package:musify_mu/features/vault/domain/entities/vault_result.dart';
import 'package:musify_mu/features/vault/domain/interfaces/i_vault_storage_repository.dart';
import 'package:musify_mu/features/vault/domain/policies/lock_playback_behavior.dart';
import 'package:musify_mu/features/vault/domain/policies/metadata_visibility_policy.dart';
import 'package:musify_mu/features/vault/domain/states/vault_session_state.dart';

final class _FakeControlClient extends ContextPlayerControlClient {
  _FakeControlClient() : super(InMemoryEsperantoTransport());

  final List<PauseCommand> pauseCommands = <PauseCommand>[];
  final List<ResumeCommand> resumeCommands = <ResumeCommand>[];
  final List<SkipToNextTrackCommand> skipNextCommands =
      <SkipToNextTrackCommand>[];
  final List<SkipToPrevTrackCommand> skipPrevCommands =
      <SkipToPrevTrackCommand>[];
  final List<SeekToCommand> seekCommands = <SeekToCommand>[];
  final List<StopCommand> stopCommands = <StopCommand>[];

  @override
  Future<PlayerResponse> pause(PauseCommand command) async {
    pauseCommands.add(command);
    return PlayerResponse.success;
  }

  @override
  Future<PlayerResponse> resume(ResumeCommand command) async {
    resumeCommands.add(command);
    return PlayerResponse.success;
  }

  @override
  Future<PlayerResponse> skipToNext(SkipToNextTrackCommand command) async {
    skipNextCommands.add(command);
    return PlayerResponse.success;
  }

  @override
  Future<PlayerResponse> skipToPrev(SkipToPrevTrackCommand command) async {
    skipPrevCommands.add(command);
    return PlayerResponse.success;
  }

  @override
  Future<PlayerResponse> seekTo(SeekToCommand command) async {
    seekCommands.add(command);
    return PlayerResponse.success;
  }

  @override
  Future<PlayerResponse> stop(StopCommand command) async {
    stopCommands.add(command);
    return PlayerResponse.success;
  }
}

final class _FakeVaultStorageRepository implements IVaultStorageRepository {
  VaultConfig _config;

  _FakeVaultStorageRepository(this._config);

  @override
  Future<bool> hasEnrolledVault() async => true;

  @override
  Future<VaultResult<VaultConfig>> loadVaultConfig() async =>
      VaultResult.success(_config);

  @override
  Future<VaultResult<void>> saveVaultConfig(VaultConfig config) async {
    _config = config;
    return const VaultResult.success(null);
  }

  @override
  Future<VaultResult<List<PrivatePlaylist>>> getPlaylists() async =>
      const VaultResult.success(<PrivatePlaylist>[]);

  @override
  Future<VaultResult<PrivatePlaylist>> getPlaylistById(String id) async =>
      const VaultResult.failure(VaultStorageFailure('Not found'));

  @override
  Future<VaultResult<PrivatePlaylist>> createPlaylist({
    required String name,
    required String description,
    String? coverUri,
  }) async =>
      const VaultResult.failure(VaultStorageFailure('Unused'));

  @override
  Future<VaultResult<void>> updatePlaylist(PrivatePlaylist playlist) async =>
      const VaultResult.success(null);

  @override
  Future<VaultResult<void>> deletePlaylist(String playlistId) async =>
      const VaultResult.success(null);

  @override
  Future<VaultResult<void>> addTrackToPlaylist({
    required String playlistId,
    required PrivateTrackRef trackRef,
  }) async =>
      const VaultResult.success(null);

  @override
  Future<VaultResult<void>> removeTrackFromPlaylist({
    required String playlistId,
    required String trackId,
  }) async =>
      const VaultResult.success(null);

  @override
  Future<VaultResult<void>> reorderTracksInPlaylist({
    required String playlistId,
    required List<String> trackIdsInOrder,
  }) async =>
      const VaultResult.success(null);

  @override
  Future<VaultResult<GestureTemplate>> loadGestureTemplate() async =>
      const VaultResult.failure(VaultGestureFailure('Unused'));

  @override
  Future<VaultResult<void>> saveGestureTemplate(GestureTemplate template) async =>
      const VaultResult.success(null);

  @override
  Future<VaultResult<void>> purgeAllVaultData() async =>
      const VaultResult.success(null);

  @override
  Future<int?> getPersistedLockoutDeadlineMs() async => null;

  @override
  Future<void> persistLockoutDeadlineMs(int deadlineMonotonicMs) async {}

  @override
  Future<void> clearPersistedLockoutDeadline() async {}
}

final class _FakeConnectTransport implements EsperantoTransport {
  final StreamController<Uint8List> stateStreamController =
      StreamController<Uint8List>.broadcast();
  final StreamController<Uint8List> volumeStreamController =
      StreamController<Uint8List>.broadcast();
  final StreamController<Uint8List> localVolumeStreamController =
      StreamController<Uint8List>.broadcast();
  final StreamController<Uint8List> dodoStreamController =
      StreamController<Uint8List>.broadcast();

  @override
  Future<Uint8List> callSingle(
    String service,
    String method,
    Uint8List payload,
  ) async =>
      Uint8List(0);

  @override
  Stream<Uint8List> callStream(
    String service,
    String method,
    Uint8List payload,
  ) {
    if (service == ConnectServiceClient.serviceName && method == 'State') {
      return stateStreamController.stream;
    }
    if (service == ConnectVolumeServiceClient.serviceName &&
        method == 'Volume') {
      return volumeStreamController.stream;
    }
    if (service == ConnectVolumeServiceClient.serviceName &&
        method == 'LocalVolume') {
      return localVolumeStreamController.stream;
    }
    if (service == DodoServiceClient.serviceName && method == 'DodoSub') {
      return dodoStreamController.stream;
    }
    return const Stream<Uint8List>.empty();
  }

  @override
  Uint8List callSync(String service, String method, Uint8List payload) =>
      Uint8List(0);

  Future<void> close() async {
    await stateStreamController.close();
    await volumeStreamController.close();
    await localVolumeStreamController.close();
    await dodoStreamController.close();
  }
}

Uint8List _encodeCluster({
  required List<connect_pb.StateResponse_Device> devices,
}) {
  return Uint8List.fromList(
    connect_pb.StateResponse(
      isActive: devices.any((d) => d.isActive),
      isSyncedWithBackend: true,
      devices: devices,
    ).writeToBuffer(),
  );
}

connect_pb.StateResponse_Device _protoDevice({
  required String id,
  required String name,
  required bool isSelf,
  required bool isActive,
}) {
  return connect_pb.StateResponse_Device(
    isSelf: isSelf,
    isActive: isActive,
    isLocal: isSelf,
    connectStateIdentifier: id,
    localIdentifier: 'local-$id',
    name: name,
    state: 'LOGGED_IN',
    type: isSelf ? 'SMARTPHONE' : 'SPEAKER',
    volume: 32768,
    volumeSteps: 64,
    supportsVolume: true,
    capabilities: '[]',
  );
}

Future<void> _emitMediaEvent(
  String channelName,
  Map<String, Object?> payload,
) async {
  final encoded = const StandardMethodCodec().encodeSuccessEnvelope(payload);
  final completer = Completer<void>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
    channelName,
    encoded,
    (_) {
      if (!completer.isCompleted) {
        completer.complete();
      }
    },
  );
  await completer.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const controlChannelName = AndroidMediaSessionBridge.controlChannelName;
  const eventChannelName = AndroidMediaSessionBridge.eventChannelName;

  late List<MethodCall> recordedCalls;
  late bool notificationPermissionGranted;
  late int requestPermissionCount;
  late _FakeControlClient controlClient;
  late PlayerQueueMobiusController queueController;

  setUp(() {
    recordedCalls = <MethodCall>[];
    notificationPermissionGranted = true;
    requestPermissionCount = 0;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel(controlChannelName),
      (MethodCall call) async {
        recordedCalls.add(call);
        switch (call.method) {
          case 'hasNotificationPermission':
            return notificationPermissionGranted;
          case 'requestNotificationPermission':
            requestPermissionCount++;
            return notificationPermissionGranted;
          default:
            return true;
        }
      },
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel(eventChannelName),
      (MethodCall call) async => null,
    );

    controlClient = _FakeControlClient();
    queueController = PlayerQueueMobiusController(
      controlClient: controlClient,
      initialModel: const QueueModel(isLoading: false),
    );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(controlChannelName), null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(eventChannelName), null);
    await queueController.close();
  });

  test('publishes playback state, metadata, restrictions, and normalizes spotify:image URI', () async {
    var nowMs = 10_000;
    final bridge = AndroidMediaSessionBridge(
      queueController: queueController,
      controlClient: controlClient,
      isAndroidOverride: true,
      autoRequestNotificationPermission: true,
      nowEpochMsProvider: () => nowMs,
    );
    addTearDown(bridge.dispose);

    bridge.start();
    await bridge.pendingSync;

    final track = ContextTrack(
      uri: 'spotify:track:abc123',
      uid: 'uid-1',
      metadata: <String, String>{
        ContextTrackMetadata.keyTitle: 'Midnight City',
        ContextTrackMetadata.keyArtistName: 'M83',
        ContextTrackMetadata.keyAlbumTitle: 'Hurry Up, We Are Dreaming',
        ContextTrackMetadata.keyDuration: '243000',
        ContextTrackMetadata.keyImageLargeUrl: 'spotify:image:deadbeef01',
      },
    );

    final state = PlayerState.builder()
        .timestamp(9_000)
        .positionAsOfTimestamp(5_000)
        .duration(243_000)
        .playbackSpeed(1.25)
        .track(track)
        .isPlaying(true)
        .isPaused(false)
        .isBuffering(false)
        .restrictions(
          Restrictions.builder()
              .disallowSeekingReasons(const {'ad'})
              .disallowSkippingPrevReasons(const {'start'})
              .build(),
        )
        .build();

    queueController.dispatch(PlayerStateChangedEvent(state));
    await pumpEventQueue();
    await bridge.pendingSync;

    final metadataCalls =
        recordedCalls.where((c) => c.method == 'updateMetadata').toList();
    expect(metadataCalls, isNotEmpty);
    final metaArgs =
        Map<String, Object?>.from(metadataCalls.last.arguments as Map);
    expect(metaArgs['trackId'], equals('spotify:track:abc123'));
    expect(metaArgs['title'], equals('Midnight City'));
    expect(metaArgs['artist'], equals('M83'));
    expect(metaArgs['album'], equals('Hurry Up, We Are Dreaming'));
    expect(metaArgs['durationMs'], equals(243000));
    expect(
      metaArgs['artworkUri'],
      equals('https://i.scdn.co/image/deadbeef01'),
    );
    expect(metaArgs['isVaultMasked'], isFalse);

    final stateCalls =
        recordedCalls.where((c) => c.method == 'updatePlaybackState').toList();
    expect(stateCalls, isNotEmpty);
    final stateArgs =
        Map<String, Object?>.from(stateCalls.last.arguments as Map);
    expect(stateArgs['playbackState'], equals('playing'));
    // 5000ms + 1.25 * (10000 - 9000)ms = 6250ms
    expect(stateArgs['positionMs'], equals(6250));
    expect(stateArgs['durationMs'], equals(243000));
    expect(stateArgs['playbackSpeed'], equals(1.25));
    expect(stateArgs['canSeek'], isFalse);
    expect(stateArgs['canSkipPrevious'], isFalse);
    expect(stateArgs['canSkipNext'], isTrue);
    expect(stateArgs['isRemoteSession'], isFalse);
    expect(requestPermissionCount, equals(1));

    // Re-emitting identical queue state does not spam duplicate MethodChannel calls.
    final priorCallCount = recordedCalls.length;
    queueController.dispatch(PlayerStateChangedEvent(state));
    await pumpEventQueue();
    await bridge.pendingSync;
    expect(recordedCalls.length, equals(priorCallCount));
  });

  test('enforces Vault decoy masking and strips all artwork/paths when Vault locks', () async {
    final vaultStorage = _FakeVaultStorageRepository(
      VaultConfig(
        metadataVisibility: MetadataVisibilityPolicyEnum.showActualMetadata,
        lockPlaybackBehavior: LockPlaybackBehaviorEnum.continueMaskedInBackground,
        decoyTitle: 'Focus Noise',
        decoyArtist: 'System Engine',
        decoyAlbum: 'Local Stream',
      ),
    );
    final privacyProxy = PlaybackPrivacyProxy(
      mobiusController: queueController,
      storageRepository: vaultStorage,
      controlClient: controlClient,
    );
    await privacyProxy.initialize();
    addTearDown(privacyProxy.dispose);

    final bridge = AndroidMediaSessionBridge(
      queueController: queueController,
      controlClient: controlClient,
      privacyProxy: privacyProxy,
      isAndroidOverride: true,
    );
    addTearDown(bridge.dispose);
    bridge.start();
    await bridge.pendingSync;

    final vaultTrack = ContextTrack(
      uri: 'file:///data/user/0/um.musify.mu/files/vault_media/.nomedia/secret_song.mp3',
      uid: 'vault_secret_1',
      provider: 'musify_vault',
      metadata: <String, String>{
        'is_vault_track': 'true',
        'vault_track_id': 'secret_1',
        ContextTrackMetadata.keyIsLocal: 'true',
        ContextTrackMetadata.keyLocalFilePath:
            '/data/user/0/um.musify.mu/files/vault_media/.nomedia/secret_song.mp3',
        ContextTrackMetadata.keyTitle: 'Secret Track Title',
        ContextTrackMetadata.keyArtistName: 'Secret Artist',
        ContextTrackMetadata.keyAlbumTitle: 'Secret Album',
        ContextTrackMetadata.keyImageUrl:
            'file:///data/user/0/um.musify.mu/files/vault_media/.nomedia/secret_song.mp3',
        ContextTrackMetadata.keyDuration: '180000',
      },
    );

    privacyProxy.registerOriginalVaultTracks([vaultTrack]);
    privacyProxy.notifyVaultTrackActivated(
      vaultTrackId: 'secret_1',
      track: vaultTrack,
    );
    queueController.dispatch(
      PlayerStateChangedEvent(
        PlayerState.builder()
            .contextUri('spotify:internal:vault-track:secret_1')
            .track(vaultTrack)
            .duration(180000)
            .isPlaying(true)
            .build(),
      ),
    );
    await pumpEventQueue();
    await bridge.pendingSync;

    // While unlocked with showActualMetadata, real title shows, but .nomedia path never leaks.
    final unmaskedMeta = Map<String, Object?>.from(
      recordedCalls.where((c) => c.method == 'updateMetadata').last.arguments
          as Map,
    );
    expect(unmaskedMeta['title'], equals('Secret Track Title'));
    expect(unmaskedMeta['isVaultMasked'], isFalse);
    expect(unmaskedMeta['artworkUri'], isNull);
    expect(unmaskedMeta['localFilePath'], isNull);

    // Lock the Vault -> PlaybackPrivacyProxy transitions to ExecutingLockStrategy (decoy active!)
    privacyProxy.handleSessionStateTransition(
      const VaultLockedState(lockedAtMonotonicMs: 1234),
    );
    await pumpEventQueue();
    await bridge.pendingSync;

    final maskedMeta = Map<String, Object?>.from(
      recordedCalls.where((c) => c.method == 'updateMetadata').last.arguments
          as Map,
    );
    expect(maskedMeta['trackId'], equals(AndroidMediaSessionBridge.maskedVaultTrackId));
    expect(maskedMeta['title'], equals('Focus Noise'));
    expect(maskedMeta['artist'], equals('System Engine'));
    expect(maskedMeta['album'], equals('Local Stream'));
    expect(maskedMeta['artworkUri'], isNull);
    expect(maskedMeta['localFilePath'], isNull);
    expect(maskedMeta['isVaultMasked'], isTrue);
  });

  test('yields local MediaSession when remote Connect speaker is active and restores on local handoff', () async {
    final connectTransport = _FakeConnectTransport();
    addTearDown(connectTransport.close);

    final sortingDb =
        DevicePickerSortingDatabase.forTesting(NativeDatabase.memory());
    addTearDown(sortingDb.close);

    final connectController = ConnectMobiusController(
      connectServiceClient: ConnectServiceClient(connectTransport),
      volumeServiceClient: ConnectVolumeServiceClient(connectTransport),
      dodoServiceClient: DodoServiceClient(connectTransport),
      sortingDatabase: sortingDb,
      remoteVolumeController: RemoteVolumeController(
        volumeClient: ConnectVolumeServiceClient(connectTransport),
        autoStart: false,
      ),
      autoStart: true,
    );
    addTearDown(connectController.close);

    final bridge = AndroidMediaSessionBridge(
      queueController: queueController,
      controlClient: controlClient,
      connectController: connectController,
      isAndroidOverride: true,
    );
    addTearDown(bridge.dispose);
    bridge.start();
    await bridge.pendingSync;

    queueController.dispatch(
      PlayerStateChangedEvent(
        PlayerState.builder()
            .track(
              const ContextTrack(
                uri: 'spotify:track:t1',
                metadata: <String, String>{
                  ContextTrackMetadata.keyTitle: 'Local Track',
                },
              ),
            )
            .isPlaying(true)
            .build(),
      ),
    );
    await pumpEventQueue();
    await bridge.pendingSync;

    // Transfer to remote speaker
    connectTransport.stateStreamController.add(
      _encodeCluster(
        devices: [
          _protoDevice(id: 'self-1', name: 'Pixel', isSelf: true, isActive: false),
          _protoDevice(
            id: 'spk-1',
            name: 'Living Room Speaker',
            isSelf: false,
            isActive: true,
          ),
        ],
      ),
    );
    await pumpEventQueue();
    await bridge.pendingSync;

    final remoteHintCalls = recordedCalls
        .where((c) => c.method == 'setRemoteSessionActive')
        .map((c) => (c.arguments as Map)['active'])
        .toList();
    expect(remoteHintCalls.last, isTrue);

    final remoteStateArgs = Map<String, Object?>.from(
      recordedCalls.where((c) => c.method == 'updatePlaybackState').last.arguments
          as Map,
    );
    expect(remoteStateArgs['isRemoteSession'], isTrue);

    // Local MediaSession transport events should be ignored while remote is active.
    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'pause',
      'source': 'media_session',
      'systemInitiated': false,
    });
    await pumpEventQueue();
    expect(controlClient.pauseCommands, isEmpty);

    // Transfer back to local phone
    connectTransport.stateStreamController.add(
      _encodeCluster(
        devices: [
          _protoDevice(id: 'self-1', name: 'Pixel', isSelf: true, isActive: true),
          _protoDevice(
            id: 'spk-1',
            name: 'Living Room Speaker',
            isSelf: false,
            isActive: false,
          ),
        ],
      ),
    );
    await pumpEventQueue();
    await bridge.pendingSync;

    final restoredHintCalls = recordedCalls
        .where((c) => c.method == 'setRemoteSessionActive')
        .map((c) => (c.arguments as Map)['active'])
        .toList();
    expect(restoredHintCalls.last, isFalse);

    final localStateArgs = Map<String, Object?>.from(
      recordedCalls.where((c) => c.method == 'updatePlaybackState').last.arguments
          as Map,
    );
    expect(localStateArgs['isRemoteSession'], isFalse);
  });

  test('routes OS MediaSession, AudioFocus, BecomingNoisy, and duckVolume events cleanly', () async {
    final duckUpdates = <(double, bool)>[];
    final bridge = AndroidMediaSessionBridge(
      queueController: queueController,
      controlClient: controlClient,
      onDuckVolumeChanged: (gain, isDucked) => duckUpdates.add((gain, isDucked)),
      isAndroidOverride: true,
    );
    bridge.start();
    await bridge.pendingSync;

    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'play',
      'source': 'media_session',
    });
    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'play',
      'source': 'audio_focus_gain',
      'systemInitiated': true,
    });
    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'pause',
      'source': 'becoming_noisy',
      'systemInitiated': true,
    });
    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'pause',
      'source': 'audio_focus_loss_transient',
      'systemInitiated': true,
    });
    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'skipToNext',
      'source': 'notification',
    });
    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'skipToPrevious',
      'source': 'media_session',
    });
    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'seekTo',
      'positionMs': 42000,
      'source': 'media_session',
    });
    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'duckVolume',
      'gain': 0.25,
      'isDucked': true,
    });
    await _emitMediaEvent(eventChannelName, <String, Object?>{
      'action': 'stop',
      'source': 'notification',
    });
    await pumpEventQueue();

    expect(controlClient.resumeCommands, hasLength(2));
    expect(
      controlClient.resumeCommands[0].resumeOrigin?.featureIdentifier,
      equals('media_session'),
    );
    expect(
      controlClient.resumeCommands[1].resumeOrigin?.featureIdentifier,
      equals('audio_focus'),
    );
    expect(
      controlClient.resumeCommands[1].options?.systemInitiated,
      isTrue,
    );

    expect(controlClient.pauseCommands, hasLength(2));
    expect(
      controlClient.pauseCommands[0].pauseOrigin?.featureIdentifier,
      equals('becoming_noisy'),
    );
    expect(
      controlClient.pauseCommands[0].options?.systemInitiated,
      isTrue,
    );
    expect(
      controlClient.pauseCommands[1].pauseOrigin?.featureIdentifier,
      equals('audio_focus_loss_transient'),
    );

    expect(controlClient.skipNextCommands, hasLength(1));
    expect(controlClient.skipPrevCommands, hasLength(1));
    expect(controlClient.seekCommands.single.value, equals(42000));
    expect(controlClient.stopCommands, hasLength(1));

    expect(duckUpdates, equals([(0.25, true)]));
    expect(bridge.isDucked, isTrue);

    // Disposing while ducked restores full gain and stops native service cleanly.
    await bridge.dispose();
    expect(duckUpdates.last, equals((1.0, false)));
    expect(recordedCalls.last.method, equals('stop'));
  });

  test('fails closed for Vault tracks when privacyProxy is null and blocks percent-encoded nomedia paths', () async {
    final bridge = AndroidMediaSessionBridge(
      queueController: queueController,
      controlClient: controlClient,
      privacyProxy: null,
      isAndroidOverride: true,
    );
    bridge.start();
    await bridge.pendingSync;

    queueController.dispatch(
      PlayerStateChangedEvent(
        PlayerState.builder()
            .contextUri('spotify:internal:vault-track:classified-7')
            .track(
              ContextTrack(
                uri: 'file:///data/user/0/app/files/vault_media/.nomedia/classified-7.enc',
                uid: 'vault-uid-7',
                provider: 'musify_vault',
                metadata: <String, String>{
                  'is_vault_track': 'true',
                  ContextTrackMetadata.keyTitle: 'Top Secret Audio',
                  ContextTrackMetadata.keyArtistName: 'Secret Artist',
                  ContextTrackMetadata.keyAlbumTitle: 'Hidden Vault',
                  ContextTrackMetadata.keyImageUrl: 'https://cdn.example/secret.jpg',
                  ContextTrackMetadata.keyLocalFilePath:
                      '/data/user/0/app/files/vault_media/.nomedia/classified-7.enc',
                },
              ),
            )
            .isPlaying(true)
            .build(),
      ),
    );
    await pumpEventQueue();
    await bridge.pendingSync;

    final vaultMeta = Map<String, Object?>.from(
      recordedCalls.where((c) => c.method == 'updateMetadata').last.arguments
          as Map,
    );
    expect(vaultMeta['trackId'], equals(AndroidMediaSessionBridge.maskedVaultTrackId));
    expect(vaultMeta['title'], equals('System Audio'));
    expect(vaultMeta['artist'], equals('Media Service'));
    expect(vaultMeta['album'], equals('Internal Playback'));
    expect(vaultMeta['artworkUri'], isNull);
    expect(vaultMeta['localFilePath'], isNull);
    expect(vaultMeta['isVaultMasked'], isTrue);
    expect(vaultMeta['isVaultTrack'], isTrue);

    // Percent-encoded vault_media%2F.nomedia in normal track metadata is still sanitized.
    queueController.dispatch(
      PlayerStateChangedEvent(
        PlayerState.builder()
            .track(
              ContextTrack(
                uri: 'spotify:track:regular-1',
                uid: 'regular-uid-1',
                metadata: <String, String>{
                  ContextTrackMetadata.keyTitle: 'Public Song',
                  ContextTrackMetadata.keyImageUrl:
                      'file:///data/user/0/app/files/vault_media%2F.nomedia/leaked.png',
                  ContextTrackMetadata.keyLocalFilePath:
                      '/data/user/0/app/files/vault_media%2F.nomedia/leaked.ogg',
                },
              ),
            )
            .isPlaying(true)
            .build(),
      ),
    );
    await pumpEventQueue();
    await bridge.pendingSync;

    final sanitizedMeta = Map<String, Object?>.from(
      recordedCalls.where((c) => c.method == 'updateMetadata').last.arguments
          as Map,
    );
    expect(sanitizedMeta['isVaultMasked'], isFalse);
    expect(sanitizedMeta['title'], equals('Public Song'));
    expect(sanitizedMeta['artworkUri'], isNull);
    expect(sanitizedMeta['localFilePath'], isNull);
    await bridge.dispose();
  });
}
