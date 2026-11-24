import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/canvas/canvas.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';

void main() {
  group('CanvasType', () {
    test('parses exact Spotify wire values case-insensitively', () {
      expect(CanvasType.parse('IMAGE'), CanvasType.image);
      expect(CanvasType.parse('VIDEO'), CanvasType.video);
      expect(CanvasType.parse('VIDEO_LOOPING'), CanvasType.videoLooping);
      expect(
        CanvasType.parse('VIDEO_LOOPING_RANDOM'),
        CanvasType.videoLoopingRandom,
      );
      expect(CanvasType.parse('  gif  '), CanvasType.gif);
      expect(CanvasType.parse('video_looping_random'), CanvasType.videoLoopingRandom);
      expect(CanvasType.parse('SOMETHING_ELSE'), CanvasType.unknown);
    });

    test('exposes exact video, looping, and random-start classification', () {
      expect(CanvasType.image.isVideo, isFalse);
      expect(CanvasType.gif.isVideo, isFalse);
      expect(CanvasType.unknown.isVideo, isFalse);

      expect(CanvasType.video.isVideo, isTrue);
      expect(CanvasType.video.isLoopingVideo, isFalse);
      expect(CanvasType.video.usesRandomStartOffset, isFalse);

      expect(CanvasType.videoLooping.isVideo, isTrue);
      expect(CanvasType.videoLooping.isLoopingVideo, isTrue);
      expect(CanvasType.videoLooping.usesRandomStartOffset, isFalse);

      expect(CanvasType.videoLoopingRandom.isVideo, isTrue);
      expect(CanvasType.videoLoopingRandom.isLoopingVideo, isTrue);
      expect(CanvasType.videoLoopingRandom.usesRandomStartOffset, isTrue);
    });
  });

  group('CanvasMetadata.fromContextTrack', () {
    test('parses all verbatim Spotify canvas metadata keys', () {
      const track = ContextTrack(
        uri: 'spotify:track:12345',
        metadata: <String, String>{
          'canvas.type': 'VIDEO_LOOPING_RANDOM',
          'canvas.url': 'https://canvaz.scdn.co/upload/artist/clip.mp4',
          'canvas.fileId': 'abcdef0123456789',
          'canvas.id': 'canvas-id-42',
          'canvas.artist.name': 'Daft Punk',
          'canvas.artist.uri': 'spotify:artist:4tZwfgrHOc3mvqYlEYSvVi',
          'canvas.artist.avatar': 'https://i.scdn.co/image/avatar123',
          'canvas.explicit': 'true',
        },
      );

      final parsed = CanvasMetadata.fromContextTrack(track);
      expect(parsed, isNotNull);
      expect(
        parsed,
        equals(
          const CanvasMetadata(
            trackUri: 'spotify:track:12345',
            id: 'canvas-id-42',
            url: 'https://canvaz.scdn.co/upload/artist/clip.mp4',
            fileId: 'abcdef0123456789',
            type: CanvasType.videoLoopingRandom,
            artist: CanvasArtist(
              name: 'Daft Punk',
              uri: 'spotify:artist:4tZwfgrHOc3mvqYlEYSvVi',
              avatarUrl: 'https://i.scdn.co/image/avatar123',
            ),
            isExplicit: true,
          ),
        ),
      );
      if (parsed case final meta?) {
        expect(meta.isVideo, isTrue);
        expect(meta.usesRandomStartOffset, isTrue);
        expect(meta.betamaxUri, equals('spotify-video://abcdef0123456789'));
      }
    });

    test('falls back to canvas.url for betamaxUri when fileId is absent', () {
      const track = ContextTrack(
        uri: 'spotify:track:99',
        metadata: <String, String>{
          'canvas.type': 'VIDEO_LOOPING',
          'canvas.url': 'https://canvaz.scdn.co/clip.mp4',
          'canvas.artist.avatar': '   ',
        },
      );

      final parsed = CanvasMetadata.fromContextTrack(track);
      expect(parsed, isNotNull);
      if (parsed case final meta?) {
        expect(meta.id, equals(''));
        expect(meta.fileId, isNull);
        expect(meta.artist, isNull);
        expect(meta.isExplicit, isFalse);
        expect(meta.betamaxUri, equals('https://canvaz.scdn.co/clip.mp4'));
      }
    });

    test('returns null when canvas.url or canvas.type is missing or invalid', () {
      const missingUrl = ContextTrack(
        uri: 'spotify:track:1',
        metadata: <String, String>{'canvas.type': 'VIDEO_LOOPING'},
      );
      const blankUrl = ContextTrack(
        uri: 'spotify:track:2',
        metadata: <String, String>{
          'canvas.type': 'VIDEO_LOOPING',
          'canvas.url': '   ',
        },
      );
      const missingType = ContextTrack(
        uri: 'spotify:track:3',
        metadata: <String, String>{
          'canvas.url': 'https://canvaz.scdn.co/clip.mp4',
        },
      );
      const unknownType = ContextTrack(
        uri: 'spotify:track:4',
        metadata: <String, String>{
          'canvas.type': 'UNKNOWN_TYPE',
          'canvas.url': 'https://canvaz.scdn.co/clip.mp4',
        },
      );

      expect(CanvasMetadata.fromContextTrack(missingUrl), isNull);
      expect(CanvasMetadata.fromContextTrack(blankUrl), isNull);
      expect(CanvasMetadata.fromContextTrack(missingType), isNull);
      expect(CanvasMetadata.fromContextTrack(unknownType), isNull);
    });

    test('returns null when track is vault-masked (musify_vault_masked == true)', () {
      const maskedTrack = ContextTrack(
        uri: 'spotify:track:vault',
        metadata: <String, String>{
          'canvas.type': 'VIDEO_LOOPING_RANDOM',
          'canvas.url': 'https://canvaz.scdn.co/clip.mp4',
          'musify_vault_masked': 'true',
        },
      );

      expect(CanvasMetadata.fromContextTrack(maskedTrack), isNull);
    });
  });
}
