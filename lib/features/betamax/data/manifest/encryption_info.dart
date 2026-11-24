import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'json_parsing_utils.dart';

/// Manifest encryption descriptor mirroring `p199p.b1x`.
@immutable
final class EncryptionInfo extends Equatable {
  static const String defaultEncryptionScheme = 'cenc';
  static const String defaultLicenseServerEndpoint =
      '/widevine-license/v1/video/license';
  static const String widevineKeySystem = 'widevine';
  static const String schemeCencCtr = 'cenc/ctr';
  static const String schemeCencCbcs = 'cenc/cbcs';

  const EncryptionInfo({
    required this.keySystem,
    this.encryptionScheme = defaultEncryptionScheme,
    this.licenseServerEndpoint = defaultLicenseServerEndpoint,
    this.encryptionData,
  });

  factory EncryptionInfo.fromJson(Map<String, Object?> json) {
    final keySystem = JsonParsingUtils.requireString(json, 'key_system');
    final rawScheme = JsonParsingUtils.optionalString(
      json,
      'encryption_scheme',
    );
    final rawEndpoint = JsonParsingUtils.optionalString(
      json,
      'license_server_endpoint',
    );
    final encryptionData = JsonParsingUtils.optionalString(
      json,
      'encryption_data',
    );

    return EncryptionInfo(
      keySystem: keySystem,
      encryptionScheme: rawScheme ?? defaultEncryptionScheme,
      licenseServerEndpoint: rawEndpoint ?? defaultLicenseServerEndpoint,
      encryptionData: encryptionData,
    );
  }

  final String keySystem;
  final String encryptionScheme;
  final String licenseServerEndpoint;

  /// Base64-encoded DRM init/PSSH data when present (`encryption_data`).
  final String? encryptionData;

  Map<String, Object?> toJson() => <String, Object?>{
    'key_system': keySystem,
    'encryption_scheme': encryptionScheme,
    'license_server_endpoint': licenseServerEndpoint,
    if (encryptionData != null) 'encryption_data': encryptionData,
  };

  @override
  List<Object?> get props => <Object?>[
    keySystem,
    encryptionScheme,
    licenseServerEndpoint,
    encryptionData,
  ];
}
