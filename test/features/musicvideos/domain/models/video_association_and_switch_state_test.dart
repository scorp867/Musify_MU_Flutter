import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/musicvideos/musicvideos.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/player_options.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';
import 'package:musify_mu/features/player/domain/models/restrictions.dart';

void main() {
  group('VideoAssociation', () {
    test('parses all Spotify video/audio association metadata keys', () {
      const track = ContextTrack(
        uri: 'spotify:track:abc',
        metadata: <String, String>{
          'associated_video_id': 'manifest-video-99',
          'video_association': 'spotify:track:video-xyz',
          'audio_association': 'spotify:track:audio-abc',
          'audio_association_image_small': 'https://i.scdn.co/image/small',
          'media.manifest_id': 'fallback-manifest',
          'media.type': 'audio',
        },
      );

      final assoc = VideoAssociation.fromContextTrack(track);
      expect(
        assoc,
        equals(
          const VideoAssociation(
            trackUri: 'spotify:track:abc',
            videoUri: 'spotify:track:video-xyz',
            manifestId: 'manifest-video-99',
            audioAssociationUri: 'spotify:track:audio-abc',
            audioAssociationImageSmall: 'https://i.scdn.co/image/small',
            mediaType: 'audio',
          ),
        ),
      );
      if (assoc case final parsed?) {
        expect(parsed.hasVideoTarget, isTrue);
        expect(parsed.hasAudioTarget, isTrue);
      }
    });

    test('uses media.manifest_id for mixed/video tracks when associated_video_id absent', () {
      const mixedEpisode = ContextTrack(
        uri: 'spotify:episode:ep1',
        metadata: <String, String>{
          'media.manifest_id': 'ep-manifest-123',
          'media.type': 'mixed',
        },
      );

      final assoc = VideoAssociation.fromContextTrack(mixedEpisode);
      expect(assoc, isNotNull);
      if (assoc case final parsed?) {
        expect(parsed.manifestId, equals('ep-manifest-123'));
        expect(parsed.hasVideoTarget, isTrue);
      }
    });

    test('returns null for plain audio track and for vault-masked tracks', () {
      const plainAudio = ContextTrack(
        uri: 'spotify:track:plain',
        metadata: <String, String>{
          'media.type': 'audio',
          'media.manifest_id': 'should-not-count-as-video',
        },
      );
      const maskedTrack = ContextTrack(
        uri: 'spotify:track:secret',
        metadata: <String, String>{
          'associated_video_id': 'manifest-1',
          'video_association': 'spotify:track:vid1',
          'musify_vault_masked': 'true',
        },
      );

      expect(VideoAssociation.fromContextTrack(plainAudio), isNull);
      expect(VideoAssociation.fromContextTrack(maskedTrack), isNull);
    });
  });

  group('VideoSwitchAvailabilityResolver', () {
    test('returns VideoSwitchUnavailable when track is null, empty, or delimiter', () {
      expect(
        VideoSwitchAvailabilityResolver.resolve(PlayerState.empty),
        equals(const VideoSwitchUnavailable()),
      );

      final delimiterState = PlayerState(
        track: const ContextTrack(uri: 'spotify:meta:delimiter'),
        signals: const <String>['switch-to-video'],
      );
      expect(
        VideoSwitchAvailabilityResolver.resolve(delimiterState),
        equals(const VideoSwitchUnavailable()),
      );
    });

    test('returns VideoSwitchUnavailable when track is vault-masked even with active signals', () {
      final state = PlayerState(
        track: const ContextTrack(
          uri: 'spotify:track:vault-item',
          metadata: <String, String>{
            'musify_vault_masked': 'true',
            'associated_video_id': 'vid-1',
          },
        ),
        signals: const <String>['switch-to-video'],
      );

      expect(
        VideoSwitchAvailabilityResolver.resolve(state),
        equals(const VideoSwitchUnavailable()),
      );
    });

    test('returns VideoSwitchUnavailable inside Spotify room / listening party contexts', () {
      final roomState = PlayerState(
        contextUri: 'spotify:room:abc123',
        track: const ContextTrack(uri: 'spotify:track:t1'),
        signals: const <String>['switch-to-video'],
      );
      final partyState = PlayerState(
        track: const ContextTrack(
          uri: 'spotify:track:t2',
          metadata: <String, String>{
            'context_uri': 'spotify:list:listening-party:xyz',
          },
        ),
        signals: const <String>['switch-to-audio'],
      );

      expect(
        VideoSwitchAvailabilityResolver.resolve(roomState),
        equals(const VideoSwitchUnavailable()),
      );
      expect(
        VideoSwitchAvailabilityResolver.resolve(partyState),
        equals(const VideoSwitchUnavailable()),
      );
    });

    test('resolves CanSwitchToVideo from switch-to-video signal', () {
      const track = ContextTrack(
        uri: 'spotify:track:mv1',
        metadata: <String, String>{
          'associated_video_id': 'manifest-mv1',
          'video_association': 'spotify:track:mv1-video',
        },
      );
      final state = PlayerState(
        track: track,
        signals: const <String>['switch-to-video'],
      );

      final resolved = VideoSwitchAvailabilityResolver.resolve(state);
      expect(
        resolved,
        equals(
          CanSwitchToVideo(
            trackUri: 'spotify:track:mv1',
            association: VideoAssociation.fromContextTrack(track),
          ),
        ),
      );
    });

    test('resolves CanSwitchToAudio from switch-to-audio signal', () {
      const track = ContextTrack(
        uri: 'spotify:track:mv1-video',
        metadata: <String, String>{
          'track_player': 'video',
          'audio_association': 'spotify:track:mv1',
        },
      );
      final state = PlayerState(
        track: track,
        options: const PlayerOptions(modes: <String, String>{'media': 'video'}),
        signals: const <String>['switch-to-audio'],
      );

      final resolved = VideoSwitchAvailabilityResolver.resolve(state);
      expect(
        resolved,
        equals(
          CanSwitchToAudio(
            trackUri: 'spotify:track:mv1-video',
            association: VideoAssociation.fromContextTrack(track),
          ),
        ),
      );
    });

    test('resolves all exact Spotify disallowSignals restriction reasons', () {
      const allReasons = <String>[
        VideoSwitchRestrictionReasons.disallowedByAccountManager,
        VideoSwitchRestrictionReasons.musicVideoDisabledByUserSetting,
        VideoSwitchRestrictionReasons.otherVideoDisabledByUserSetting,
        VideoSwitchRestrictionReasons.notSupportedByDevice,
        VideoSwitchRestrictionReasons.ageAssuranceRequired,
        VideoSwitchRestrictionReasons.unavailable,
      ];

      for (final reason in allReasons) {
        final state = PlayerState(
          track: const ContextTrack(uri: 'spotify:track:restricted'),
          restrictions: Restrictions(
            disallowSignals: <String, RestrictionReasons>{
              'switch-to-video': RestrictionReasons(reasons: <String>{reason}),
            },
          ),
        );

        final resolved = VideoSwitchAvailabilityResolver.resolve(state);
        expect(
          resolved,
          equals(
            VideoSwitchRestricted(
              targetDirection: VideoSwitchDirection.toVideo,
              reasons: <String>{reason},
            ),
          ),
        );
      }

      // Comma-prefixed native age_assurance_required token normalizes cleanly.
      final nativeCommaState = PlayerState(
        track: const ContextTrack(uri: 'spotify:track:age-gated'),
        signals: const <String>['switch-to-video'],
        restrictions: const Restrictions(
          disallowSignals: <String, RestrictionReasons>{
            'switch-to-video': RestrictionReasons(
              reasons: <String>{',age_assurance_required'},
            ),
          },
        ),
      );
      final ageResolved = VideoSwitchAvailabilityResolver.resolve(nativeCommaState);
      expect(ageResolved, isA<VideoSwitchRestricted>());
      if (ageResolved case VideoSwitchRestricted() && final restricted) {
        expect(restricted.requiresAgeAssurance, isTrue);
        expect(restricted.shouldHideButton, isFalse);
        expect(
          restricted.reasons,
          equals(<String>{VideoSwitchRestrictionReasons.ageAssuranceRequired}),
        );
      }

      // switch-to-audio restriction when currently playing video.
      final audioRestricted = PlayerState(
        track: const ContextTrack(
          uri: 'spotify:track:vid-locked',
          metadata: <String, String>{'track_player': 'video'},
        ),
        options: const PlayerOptions(modes: <String, String>{'media': 'video'}),
        restrictions: const Restrictions(
          disallowSignals: <String, RestrictionReasons>{
            'switch-to-audio': RestrictionReasons(
              reasons: <String>{VideoSwitchRestrictionReasons.unavailable},
            ),
          },
        ),
      );
      final audioResolved = VideoSwitchAvailabilityResolver.resolve(audioRestricted);
      expect(audioResolved, isA<VideoSwitchRestricted>());
      if (audioResolved case VideoSwitchRestricted() && final restricted) {
        expect(restricted.targetDirection, VideoSwitchDirection.toAudio);
        expect(restricted.shouldHideButton, isTrue);
      }
    });

    test('resolves from media mode and track metadata fallback when signals are absent', () {
      const audioWithAssoc = ContextTrack(
        uri: 'spotify:track:song-1',
        metadata: <String, String>{
          'associated_video_id': 'mv-manifest-1',
        },
      );
      expect(
        VideoSwitchAvailabilityResolver.resolve(
          const PlayerState(track: audioWithAssoc),
        ),
        isA<CanSwitchToVideo>(),
      );

      const videoWithAudioAssoc = ContextTrack(
        uri: 'spotify:track:vid-1',
        metadata: <String, String>{
          'track_player': 'video',
          'audio_association': 'spotify:track:song-1',
        },
      );
      expect(
        VideoSwitchAvailabilityResolver.resolve(
          const PlayerState(
            track: videoWithAudioAssoc,
            options: PlayerOptions(modes: <String, String>{'media': 'video'}),
          ),
        ),
        isA<CanSwitchToAudio>(),
      );

      // Standalone video clip with no audio association or media mode toggle.
      const standaloneClip = ContextTrack(
        uri: 'spotify:track:standalone-clip',
        metadata: <String, String>{
          'media.type': 'video',
          'track_player': 'video',
        },
      );
      expect(
        VideoSwitchAvailabilityResolver.resolve(
          const PlayerState(track: standaloneClip),
        ),
        equals(const VideoSwitchUnavailable()),
      );
    });
  });
}
