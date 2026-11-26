import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/canvas/canvas.dart';
import 'package:musify_mu/features/musicvideos/musicvideos.dart';
import 'package:musify_mu/features/player/application/queue/player_queue_state.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/now_playing_view_model.dart';
import 'package:musify_mu/features/player/domain/models/player_options.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';
import 'package:musify_mu/features/player/domain/models/restrictions.dart';

void main() {
  group('NowPlayingViewModel video, Canvas, switch & vault derivation', () {
    test('derives video-first fields when track_player is video and video_rendering_enabled is true', () {
      const track = ContextTrack(
        uri: 'spotify:track:videoTrack1234567890ab',
        metadata: <String, String>{
          'title': 'Blinding Lights (Music Video)',
          'artist_name': 'The Weeknd',
          'album_title': 'After Hours',
          'image_url': 'https://i.scdn.co/image/cover',
          'track_player': 'video',
          'media.type': 'video',
          'media.manifest_id': 'manifest-abc-123',
          'video_rendering_enabled': 'true',
          'audio_association': 'spotify:track:audioTrack1234567890ab',
        },
      );
      final playerState = PlayerState(
        track: track,
        isPlaying: true,
        duration: 210000,
        positionAsOfTimestamp: 45000,
        signals: const <String>['switch-to-audio'],
      );
      final queueState = QueueModel(
        currentTrack: track,
        playerState: playerState,
      );

      final vm = NowPlayingViewModel.fromPlayerQueueState(queueState);

      expect(vm.isVaultMasked, isFalse);
      expect(vm.isVideo, isTrue);
      expect(vm.isVideoRenderingEnabled, isTrue);
      expect(vm.isVideoFirstMode, isTrue);
      expect(vm.mediaType, equals(ContextTrackMediaType.video));
      expect(vm.videoManifestId, equals('manifest-abc-123'));
      expect(vm.pipDisallowed, isFalse);
      expect(vm.isAdvertisement, isFalse);
      expect(vm.canSeek, isTrue);
      expect(vm.videoSwitchAvailability, isA<CanSwitchToAudio>());
      expect(vm.canvasMetadata, isNull);
    });

    test('derives isVideoFirstMode from playerState.options.modes["media"] == "video" for mixed tracks', () {
      const track = ContextTrack(
        uri: 'spotify:episode:epVideo12345678901234',
        metadata: <String, String>{
          'title': 'Video Podcast Episode',
          'artist_name': 'Host Name',
          'media.type': 'mixed',
          'media.manifest_id': 'ep-manifest-42',
          'video_rendering_enabled': 'false',
        },
      );
      final playerState = PlayerState(
        track: track,
        isPlaying: true,
        options: const PlayerOptions(
          modes: <String, String>{'media': 'video'},
        ),
        signals: const <String>['switch-to-audio'],
      );

      final vm = NowPlayingViewModel.fromPlayerQueueState(
        QueueModel(currentTrack: track, playerState: playerState),
      );

      expect(vm.isVideo, isFalse);
      expect(vm.isVideoRenderingEnabled, isFalse);
      expect(vm.isVideoFirstMode, isTrue);
      expect(vm.mediaType, equals(ContextTrackMediaType.mixed));
      expect(vm.videoManifestId, equals('ep-manifest-42'));
      expect(vm.videoSwitchAvailability, isA<CanSwitchToAudio>());
    });

    test('derives CanvasMetadata and CanSwitchToVideo for audio tracks with Canvas & video association', () {
      const track = ContextTrack(
        uri: 'spotify:track:audioCanvas12345678901',
        metadata: <String, String>{
          'title': 'Starboy',
          'artist_name': 'The Weeknd',
          'track_player': 'audio',
          'media.type': 'audio',
          'canvas.type': 'VIDEO_LOOPING_RANDOM',
          'canvas.url': 'https://canvaz.scdn.co/upload/artist/video.mp4',
          'canvas.id': 'canvas-99',
          'canvas.fileId': 'file-77',
          'canvas.artist.name': 'The Weeknd',
          'video_association': 'spotify:track:mv12345678901234567890',
        },
      );
      final playerState = PlayerState(
        track: track,
        isPlaying: true,
        signals: const <String>['switch-to-video'],
      );

      final vm = NowPlayingViewModel.fromPlayerQueueState(
        QueueModel(currentTrack: track, playerState: playerState),
      );

      expect(vm.isVideo, isFalse);
      expect(vm.isVideoFirstMode, isFalse);
      expect(vm.mediaType, equals(ContextTrackMediaType.audio));
      expect(vm.videoSwitchAvailability, isA<CanSwitchToVideo>());
      expect(vm.canvasMetadata, isNotNull);
      expect(vm.canvasMetadata?.type, equals(CanvasType.videoLoopingRandom));
      expect(
        vm.canvasMetadata?.url,
        equals('https://canvaz.scdn.co/upload/artist/video.mp4'),
      );
      expect(vm.canvasMetadata?.id, equals('canvas-99'));
    });

    test('derives pipDisallowed, isAdvertisement, and canSeek from track metadata & restrictions', () {
      const adTrack = ContextTrack(
        uri: 'spotify:ad:promo-1',
        metadata: <String, String>{
          'title': 'Sponsored Video',
          'track_player': 'video',
          'media.type': 'video',
          'video_rendering_enabled': 'true',
          'is_advertisement': 'true',
          'pip_disallowed': 'true',
        },
      );
      final playerState = PlayerState(
        track: adTrack,
        isPlaying: true,
        restrictions: const Restrictions(
          disallowSeekingReasons: <String>{'not_allowed_for_ads'},
        ),
      );

      final vm = NowPlayingViewModel.fromPlayerQueueState(
        QueueModel(
          currentTrack: adTrack,
          playerState: playerState,
          restrictions: playerState.restrictions,
        ),
      );

      expect(vm.isAdvertisement, isTrue);
      expect(vm.pipDisallowed, isTrue);
      expect(vm.canSeek, isFalse);
      expect(vm.isVideo, isTrue);
      expect(vm.isVideoFirstMode, isTrue);
    });

    test('strictly suppresses ALL video, Canvas, switch, artwork, and PiP fields when musify_vault_masked is true', () {
      const maskedTrack = ContextTrack(
        uri: 'spotify:track:vaultSecret12345678901',
        metadata: <String, String>{
          'title': 'Decoy Title',
          'artist_name': 'Decoy Artist',
          'image_url': 'https://i.scdn.co/image/secret',
          'musify_vault_masked': 'true',
          'track_player': 'video',
          'media.type': 'video',
          'media.manifest_id': 'secret-manifest-id',
          'video_rendering_enabled': 'true',
          'is_advertisement': 'true',
          'pip_disallowed': 'false',
          'canvas.type': 'VIDEO_LOOPING',
          'canvas.url': 'https://canvaz.scdn.co/secret.mp4',
          'video_association': 'spotify:track:mvSecret12345678901234',
        },
      );
      final playerState = PlayerState(
        track: maskedTrack,
        isPlaying: true,
        options: const PlayerOptions(
          modes: <String, String>{'media': 'video'},
        ),
        signals: const <String>['switch-to-video', 'switch-to-audio'],
      );

      final vm = NowPlayingViewModel.fromPlayerQueueState(
        QueueModel(currentTrack: maskedTrack, playerState: playerState),
      );

      expect(vm.isVaultMasked, isTrue);
      expect(vm.imageUrl, isNull);
      expect(vm.isVideo, isFalse);
      expect(vm.isVideoFirstMode, isFalse);
      expect(vm.mediaType, equals(ContextTrackMediaType.audio));
      expect(vm.videoManifestId, isNull);
      expect(vm.isVideoRenderingEnabled, isFalse);
      expect(vm.pipDisallowed, isTrue);
      expect(vm.isAdvertisement, isFalse);
      expect(vm.videoSwitchAvailability, isA<VideoSwitchUnavailable>());
      expect(vm.canvasMetadata, isNull);
    });

    test('const constructor defaults preserve backwards compatibility and copyWith updates video fields', () {
      const base = NowPlayingViewModel(
        trackUri: 'spotify:track:1',
        trackId: '1',
        title: 'Base',
        artist: 'Artist',
        album: 'Album',
        duration: Duration(seconds: 180),
        position: Duration.zero,
        isPlaying: false,
      );

      expect(base.isVideo, isFalse);
      expect(base.isVideoFirstMode, isFalse);
      expect(base.mediaType, equals(ContextTrackMediaType.audio));
      expect(base.videoManifestId, isNull);
      expect(base.isVideoRenderingEnabled, isFalse);
      expect(base.pipDisallowed, isFalse);
      expect(base.isAdvertisement, isFalse);
      expect(base.videoSwitchAvailability, isA<VideoSwitchUnavailable>());
      expect(base.canvasMetadata, isNull);

      final updated = base.copyWith(
        isVideo: true,
        isVideoFirstMode: true,
        mediaType: ContextTrackMediaType.video,
        videoManifestId: 'm-1',
        isVideoRenderingEnabled: true,
        pipDisallowed: true,
        isAdvertisement: true,
        videoSwitchAvailability: const CanSwitchToAudio(
          trackUri: 'spotify:track:1',
        ),
      );

      expect(updated.isVideo, isTrue);
      expect(updated.isVideoFirstMode, isTrue);
      expect(updated.mediaType, equals(ContextTrackMediaType.video));
      expect(updated.videoManifestId, equals('m-1'));
      expect(updated.isVideoRenderingEnabled, isTrue);
      expect(updated.pipDisallowed, isTrue);
      expect(updated.isAdvertisement, isTrue);
      expect(updated.videoSwitchAvailability, isA<CanSwitchToAudio>());
    });
  });
}
