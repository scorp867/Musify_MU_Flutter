import 'dart:collection';
import 'dart:developer' as dev;
import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';
import 'package:musify_mu/core/profile/domain/entities/resolved_user_profile.dart';
import 'package:musify_mu/core/protocol/generated/spotify/extended_metadata.pb.dart';
import 'package:musify_mu/core/protocol/generated/spotify/extension_kind.pbenum.dart';
import 'package:protobuf/protobuf.dart';

/// Parsed profile payload paired with optional server-supplied cache TTL from
/// `EntityExtensionDataHeader.cacheTtlInSeconds` (`#45 §2`).
@immutable
final class ParsedUserProfileEntry extends Equatable {
  final ResolvedUserProfile profile;
  final int? cacheTtlSeconds;

  const ParsedUserProfileEntry({
    required this.profile,
    this.cacheTtlSeconds,
  });

  @override
  List<Object?> get props => <Object?>[profile, cacheTtlSeconds];
}

final class _WireImage {
  final int maxWidth;
  final int maxHeight;
  final String url;

  const _WireImage({
    required this.maxWidth,
    required this.maxHeight,
    required this.url,
  });

  int get area => maxWidth > 0 && maxHeight > 0 ? maxWidth * maxHeight : 0;
}

/// Pure fail-fast Protobuf wire parser for Spotify Android's live user profile
/// schemas (`#45 §2–§3`):
/// - `USER_PROFILE_V2 (215)` (`UserProfileV2OuterClass$UserProfileV2`)
/// - `USER_PROFILE (15)` (`IdentityV3$UserProfile`)
/// - `GET /identity/v3/user/username/{username}` (`Identity$UserProfile`)
///
/// All three messages share identical wire field numbers:
/// - `field 1`: `google.protobuf.StringValue username` (`{1: string}`)
/// - `field 2`: `google.protobuf.StringValue name` (`{1: string}`)
/// - `field 3`: `repeated Image images` (`{1: int32 max_width, 2: int32 max_height, 3: string url}`)
/// - `field 11`: `google.protobuf.Int32Value color` (`{1: int32}`)
/// - `field 22`: `google.protobuf.StringValue social_handle` (`{1: string}`)
/// - `field 24`: `google.protobuf.StringValue account_id` (`{1: string}`)
final class SpotifyUserProfileWireParser {
  static const int _wireTypeVarint = 0;
  static const int _wireTypeLengthDelimited = 2;

  const SpotifyUserProfileWireParser._();

  /// Decodes a raw `UserProfileV2` / `Identity$UserProfile` protobuf payload.
  ///
  /// Throws [FormatException] immediately on empty bytes, corrupted protobuf
  /// framing, invalid field wire types, or missing canonical username (when
  /// neither field 1 nor [fallbackUsername] provides a non-empty username).
  static ResolvedUserProfile parseUserProfile(
    Uint8List bytes, {
    String? fallbackUsername,
  }) {
    if (bytes.isEmpty) {
      throw const FormatException(
        'Spotify UserProfile protobuf payload must not be empty',
      );
    }

    String? wireUsername;
    String? wireDisplayName;
    final images = <_WireImage>[];
    int? wireColor;
    String? wireSocialHandle;
    String? wireAccountId;

    try {
      final reader = CodedBufferReader(bytes);
      while (!reader.isAtEnd()) {
        final tag = reader.readTag();
        if (tag == 0) {
          break;
        }
        final fieldNumber = tag >>> 3;
        final wireType = tag & 0x7;

        switch (fieldNumber) {
          case 1:
            _requireWireType(fieldNumber, wireType, _wireTypeLengthDelimited);
            wireUsername = _readStringValue(reader.readBytes());
          case 2:
            _requireWireType(fieldNumber, wireType, _wireTypeLengthDelimited);
            wireDisplayName = _readStringValue(reader.readBytes());
          case 3:
            _requireWireType(fieldNumber, wireType, _wireTypeLengthDelimited);
            final image = _readImage(reader.readBytes());
            if (image != null) {
              images.add(image);
            }
          case 11:
            _requireWireType(fieldNumber, wireType, _wireTypeLengthDelimited);
            wireColor = _readInt32Value(reader.readBytes());
          case 22:
            _requireWireType(fieldNumber, wireType, _wireTypeLengthDelimited);
            wireSocialHandle = _readStringValue(reader.readBytes());
          case 24:
            _requireWireType(fieldNumber, wireType, _wireTypeLengthDelimited);
            wireAccountId = _readStringValue(reader.readBytes());
          default:
            reader.skipField(tag);
        }
      }
    } on InvalidProtocolBufferException catch (error) {
      throw FormatException(
        'Malformed Spotify UserProfile protobuf payload: ${error.message}',
      );
    }

    final canonicalUsername = switch (wireUsername) {
      final String u when u.trim().isNotEmpty =>
        ResolvedUserProfile.normalizeUsername(u),
      _ => switch (fallbackUsername) {
          final String fb when fb.trim().isNotEmpty =>
            ResolvedUserProfile.normalizeUsername(fb),
          _ => '',
        },
    };

    if (canonicalUsername.isEmpty) {
      throw const FormatException(
        'Spotify UserProfile protobuf missing canonical username',
      );
    }

    final bestAvatarUrl = _selectBestAvatarUrl(images);

    return ResolvedUserProfile.validated(
      username: canonicalUsername,
      displayName: wireDisplayName,
      avatarUrl: bestAvatarUrl,
      color: wireColor,
      socialHandle: wireSocialHandle,
      accountId: wireAccountId,
    );
  }

  /// Decodes a `BatchedExtensionResponse` from
  /// `POST /extended-metadata/v0/extended-metadata` containing
  /// `USER_PROFILE_V2 (215)` and/or `USER_PROFILE (15)` payloads.
  ///
  /// Throws [FormatException] if the outer response bytes are empty or
  /// malformed protobuf. Individual non-200 entity headers are skipped cleanly.
  static UnmodifiableMapView<String, ParsedUserProfileEntry>
      parseBatchedExtensionResponse(Uint8List bytes) {
    if (bytes.isEmpty) {
      throw const FormatException(
        'ExtendedMetadata BatchedExtensionResponse must not be empty',
      );
    }

    final BatchedExtensionResponse response;
    try {
      response = BatchedExtensionResponse.fromBuffer(bytes);
    } on InvalidProtocolBufferException catch (error) {
      throw FormatException(
        'Malformed BatchedExtensionResponse protobuf: ${error.message}',
      );
    }

    final results = <String, ParsedUserProfileEntry>{};
    // Process USER_PROFILE (15) first so USER_PROFILE_V2 (215) always wins if
    // both extension kinds are present in the same response.
    final orderedArrays = List<EntityExtensionDataArray>.of(
      response.extendedMetadata,
    )..sort((a, b) {
        final aPriority = a.extensionKind == ExtensionKind.USER_PROFILE_V2 ? 1 : 0;
        final bPriority = b.extensionKind == ExtensionKind.USER_PROFILE_V2 ? 1 : 0;
        return aPriority.compareTo(bPriority);
      });

    for (final array in orderedArrays) {
      final kind = array.extensionKind;
      if (kind != ExtensionKind.USER_PROFILE_V2 &&
          kind != ExtensionKind.USER_PROFILE) {
        continue;
      }

      final arrayTtl = array.hasHeader() && array.header.cacheTtlInSeconds > 0
          ? array.header.cacheTtlInSeconds.toInt()
          : null;

      for (final extData in array.extensionData) {
        final entityUri = extData.entityUri;
        if (entityUri.isEmpty) continue;

        if (extData.hasHeader() &&
            extData.header.hasStatusCode() &&
            extData.header.statusCode != 200) {
          continue;
        }

        if (!extData.hasExtensionData() ||
            extData.extensionData.value.isEmpty) {
          continue;
        }

        final fallbackUsername =
            ResolvedUserProfile.normalizeUsername(entityUri);
        final payloadBytes = Uint8List.fromList(extData.extensionData.value);

        try {
          final profile = parseUserProfile(
            payloadBytes,
            fallbackUsername: fallbackUsername.isNotEmpty
                ? fallbackUsername
                : null,
          );

          final entityTtl =
              extData.hasHeader() && extData.header.cacheTtlInSeconds > 0
                  ? extData.header.cacheTtlInSeconds.toInt()
                  : arrayTtl;

          results[profile.username] = ParsedUserProfileEntry(
            profile: profile,
            cacheTtlSeconds: entityTtl,
          );
          if (fallbackUsername.isNotEmpty &&
              fallbackUsername != profile.username) {
            results[fallbackUsername] = ParsedUserProfileEntry(
              profile: profile,
              cacheTtlSeconds: entityTtl,
            );
          }
        } on FormatException catch (error, stackTrace) {
          dev.log(
            'UserProfileWireParser: Skipping malformed profile entry for '
            '$entityUri: ${error.message}',
            name: 'UserProfile',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }

    return UnmodifiableMapView<String, ParsedUserProfileEntry>(
      Map<String, ParsedUserProfileEntry>.unmodifiable(results),
    );
  }

  static void _requireWireType(int fieldNumber, int actual, int expected) {
    if (actual != expected) {
      throw FormatException(
        'Unexpected wire type $actual for UserProfile field $fieldNumber '
        '(expected $expected)',
      );
    }
  }

  /// Decodes `google.protobuf.StringValue { 1: string value }`.
  static String? _readStringValue(List<int> bytes) {
    if (bytes.isEmpty) return null;
    final reader = CodedBufferReader(bytes);
    String? result;
    while (!reader.isAtEnd()) {
      final tag = reader.readTag();
      if (tag == 0) break;
      final fieldNumber = tag >>> 3;
      final wireType = tag & 0x7;
      if (fieldNumber == 1) {
        _requireWireType(fieldNumber, wireType, _wireTypeLengthDelimited);
        result = reader.readString();
      } else {
        reader.skipField(tag);
      }
    }
    return result;
  }

  /// Decodes `google.protobuf.Int32Value { 1: int32 value }`.
  static int? _readInt32Value(List<int> bytes) {
    if (bytes.isEmpty) return null;
    final reader = CodedBufferReader(bytes);
    int? result;
    while (!reader.isAtEnd()) {
      final tag = reader.readTag();
      if (tag == 0) break;
      final fieldNumber = tag >>> 3;
      final wireType = tag & 0x7;
      if (fieldNumber == 1) {
        _requireWireType(fieldNumber, wireType, _wireTypeVarint);
        result = reader.readInt32();
      } else {
        reader.skipField(tag);
      }
    }
    return result;
  }

  /// Decodes `Image { 1: int32 max_width, 2: int32 max_height, 3: string url }`.
  static _WireImage? _readImage(List<int> bytes) {
    if (bytes.isEmpty) return null;
    final reader = CodedBufferReader(bytes);
    var maxWidth = 0;
    var maxHeight = 0;
    var url = '';
    while (!reader.isAtEnd()) {
      final tag = reader.readTag();
      if (tag == 0) break;
      final fieldNumber = tag >>> 3;
      final wireType = tag & 0x7;
      switch (fieldNumber) {
        case 1:
          _requireWireType(fieldNumber, wireType, _wireTypeVarint);
          maxWidth = reader.readInt32();
        case 2:
          _requireWireType(fieldNumber, wireType, _wireTypeVarint);
          maxHeight = reader.readInt32();
        case 3:
          _requireWireType(fieldNumber, wireType, _wireTypeLengthDelimited);
          url = reader.readString().trim();
        default:
          reader.skipField(tag);
      }
    }
    if (url.isEmpty) return null;
    return _WireImage(maxWidth: maxWidth, maxHeight: maxHeight, url: url);
  }

  /// Mirrors Spotify `ihf1.java:32-58`, `dbm.java:46-68`, `yrt0.java:450-474`:
  /// picks the image with the largest area (`max_width * max_height`), falling
  /// back to the first valid image if dimensions are 0 or tied.
  static String? _selectBestAvatarUrl(List<_WireImage> images) {
    if (images.isEmpty) return null;
    var best = images.first;
    var bestArea = best.area;
    for (var i = 1; i < images.length; i++) {
      final candidate = images[i];
      final area = candidate.area;
      if (area > bestArea) {
        best = candidate;
        bestArea = area;
      }
    }
    return best.url;
  }
}
