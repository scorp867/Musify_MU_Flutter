import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_plugin_registry.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/kodiak_cell_mapper.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/plugins/builtin_plugins.dart';
import 'package:musify_mu/core/kodiak/table/cell_key.dart';
import 'package:musify_mu/core/kodiak/table/table_key.dart';
import 'package:musify_mu/core/protocol/generated/spotify/contentagnostic/v2/playback_trait.pb.dart'
    as pb;
import 'package:musify_mu/core/protocol/generated/spotify/extension_kind.pbenum.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';
import 'package:musify_mu/features/player/data/services/spotify_hex_utils.dart';

// Head URL building and bitrate classification live in native HeadFileManager
// (cpp/content_delivery) since the Dart SpotifyHeadResolver was removed; the
// plugin now emits one AudioPlayback per protobuf map entry.
void main() {
  group('PlaybackTraitPlugin (ExtensionKind 212 - 1:1 with Spotify aks0.java)', () {
    const plugin = PlaybackTraitPlugin();

    test('verifies extension kind and trait type contracts', () {
      expect(plugin.extensionKindValue, equals(212));
      expect(plugin.extensionKind, equals(ExtensionKind.PLAYBACK_TRAIT));
      expect(plugin.traitType, equals(PlaybackTrait));
    });

    test('parses PlaybackTrait with hosted audio_id and offsets', () {
      final dummyFileIdBytes = List<int>.generate(20, (i) => i + 1);
      final expectedHex = SpotifyHexUtils.formatFileId(dummyFileIdBytes);

      final proto = pb.PlaybackTrait()
        ..audio.add(
          pb.AudioMapEntry()
            ..key = 1 // OGG_VORBIS_160
            ..value = (pb.AudioPlayback()
              ..reportingUri = 'spotify:play:report:123'
              ..offsets = (pb.PlaybackOffsets()
                ..start = (pb.Duration()..seconds = Int64(10)..nanos = 500000000)
                ..end = (pb.Duration()..seconds = Int64(40)..nanos = 0))
              ..hosted = (pb.AudioHosted()..audioId = dummyFileIdBytes)),
        );

      final payload = proto.writeToBuffer();
      final trait = plugin.parse(payload);

      expect(trait.audio, hasLength(1));
      final playback = trait.audio.single;
      expect(playback.reportingUri, equals('spotify:play:report:123'));
      final source = playback.source as AudioHosted;
      expect(source.audioId, equals(expectedHex));
      expect(playback.offsets!.start, equals(const Duration(milliseconds: 10500)));
      expect(playback.offsets!.end, equals(const Duration(seconds: 40)));
    });

    test('parses one AudioPlayback per map entry keyed by format', () {
      final fileId96 = List<int>.filled(20, 0x09);
      final fileId320 = List<int>.filled(20, 0x32);
      final hex96 = SpotifyHexUtils.formatFileId(fileId96);
      final hex320 = SpotifyHexUtils.formatFileId(fileId320);

      final proto = pb.PlaybackTrait()
        ..audio.addAll([
          pb.AudioMapEntry()
            ..key = 0 // OGG_VORBIS_96
            ..value = (pb.AudioPlayback()
              ..hosted = (pb.AudioHosted()..audioId = fileId96)),
          pb.AudioMapEntry()
            ..key = 2 // OGG_VORBIS_320
            ..value = (pb.AudioPlayback()
              ..hosted = (pb.AudioHosted()..audioId = fileId320)),
        ]);

      final trait = plugin.parse(proto.writeToBuffer());

      expect(trait.audio, hasLength(2));
      final ids = trait.audio
          .map((a) => (a.source as AudioHosted).audioId)
          .toSet();
      expect(ids, equals({hex96, hex320}));
    });

    test('ignores nested hosted files; the hosted audio_id is the source of truth', () {
      // 16-byte HLS master audio ID
      final audioIdBytes = List<int>.generate(16, (i) => 0xaa);
      final mp4_256Bytes = List<int>.filled(20, 0x1c);
      final vorbis_320Bytes = List<int>.filled(20, 0x5f);

      final expectedMasterHex = SpotifyHexUtils.formatFileId(audioIdBytes);

      final proto = pb.PlaybackTrait()
        ..audio.add(
          pb.AudioMapEntry()
            ..key = 1 // layout: STEREO
            ..value = (pb.AudioPlayback()
              ..reportingUri = 'spotify:play:report:456'
              ..hosted = (pb.AudioHosted()
                ..audioId = audioIdBytes
                ..files.addAll([
                  pb.AudioFile()..fileId = mp4_256Bytes..averageBitrate = 257624,
                  pb.AudioFile()..fileId = vorbis_320Bytes..averageBitrate = 361431,
                ]))),
        );

      final trait = plugin.parse(proto.writeToBuffer());

      expect(trait.audio, hasLength(1));
      final source = trait.audio.single.source as AudioHosted;
      expect(source.audioId, equals(expectedMasterHex));
      expect(trait.audio.single.reportingUri, equals('spotify:play:report:456'));
    });

    test('parses pass-through CDN stream when hosted is absent', () {
      const cdnUrl = 'https://audio4-fa.scdn.co/stream/dummy.aac';

      final proto = pb.PlaybackTrait()
        ..audio.add(
          pb.AudioMapEntry()
            ..key = 10 // MP4_128
            ..value = (pb.AudioPlayback()
              ..passThrough = (pb.AudioPassThrough()
                ..flatFile = (pb.FlatFile()..cdnUrl = cdnUrl))),
        );

      final trait = plugin.parse(proto.writeToBuffer());

      expect(trait.audio, hasLength(1));
      final source = trait.audio.single.source as AudioPassThrough;
      expect(source.url, equals(cdnUrl));
    });

    test('registered in createDefaultExtendedMetadataPlugins and plugin registry', () {
      final registry = ExtendedMetadataPluginRegistry(
        createDefaultExtendedMetadataPlugins(),
      );

      final pluginByKind = registry.pluginForKind(212);
      expect(pluginByKind, isNotNull);
      expect(pluginByKind, isA<PlaybackTraitPlugin>());

      final pluginByType = registry.pluginForType(PlaybackTrait);
      expect(pluginByType, isNotNull);
      expect(pluginByType, isA<PlaybackTraitPlugin>());
    });

    test('KodiakCellMapper maps PlaybackTrait into typed CellKey', () {
      const trackUri = 'spotify:track:2YBt1Fy6ZLBCjxYjI8v2YW';
      final trait = PlaybackTrait(
        audio: [
          AudioPlayback(
            source: AudioHosted(
              audioId: '0102030405060708090a0b0c0d0e0f1011121314',
            ),
            reportingUri: '',
          ),
        ],
      );

      final input = {
        trackUri: {PlaybackTrait: trait},
      };

      final mapped = KodiakCellMapper.map(input);
      final expectedKey = CellKey(const TableKey<PlaybackTrait>(), trackUri);

      expect(mapped.containsKey(expectedKey), isTrue);
      expect(mapped[expectedKey], equals(trait));
    });
  });
}
