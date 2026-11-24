/// Strict, fail-fast JSON parsing helpers for Betamax DTO boundaries.
///
/// Every helper validates presence and runtime type explicitly and throws
/// [FormatException] rather than silently substituting fallback literals.
abstract final class JsonParsingUtils {
  static Map<String, Object?> requireMap(Object? raw, String context) {
    if (raw is Map<Object?, Object?>) {
      final result = <String, Object?>{};
      for (final entry in raw.entries) {
        final key = entry.key;
        if (key is! String) {
          throw FormatException(
            'Expected String key in $context map, got ${key.runtimeType}',
          );
        }
        result[key] = entry.value;
      }
      return result;
    }
    throw FormatException('Expected JSON object for $context, got ${raw.runtimeType}');
  }

  static Map<String, Object?>? optionalMap(
    Map<String, Object?> json,
    String key,
  ) {
    if (!json.containsKey(key)) {
      return null;
    }
    final raw = json[key];
    if (raw == null) {
      return null;
    }
    return requireMap(raw, key);
  }

  static String requireString(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      throw FormatException('Missing required String field "$key"');
    }
    final value = json[key];
    if (value is String) {
      return value;
    }
    throw FormatException(
      'Expected String for field "$key", got ${value.runtimeType}',
    );
  }

  static String? optionalString(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      return null;
    }
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is String) {
      return value;
    }
    throw FormatException(
      'Expected String or null for field "$key", got ${value.runtimeType}',
    );
  }

  static int requireInt(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      throw FormatException('Missing required int field "$key"');
    }
    final value = json[key];
    if (value is int) {
      return value;
    }
    throw FormatException(
      'Expected int for field "$key", got ${value.runtimeType}',
    );
  }

  static int? optionalInt(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      return null;
    }
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is int) {
      return value;
    }
    throw FormatException(
      'Expected int or null for field "$key", got ${value.runtimeType}',
    );
  }

  static double requireDouble(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      throw FormatException('Missing required double field "$key"');
    }
    final value = json[key];
    if (value is num) {
      return value.toDouble();
    }
    throw FormatException(
      'Expected number for field "$key", got ${value.runtimeType}',
    );
  }

  static double? optionalDouble(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      return null;
    }
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is num) {
      return value.toDouble();
    }
    throw FormatException(
      'Expected number or null for field "$key", got ${value.runtimeType}',
    );
  }

  static bool requireBool(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      throw FormatException('Missing required bool field "$key"');
    }
    final value = json[key];
    if (value is bool) {
      return value;
    }
    throw FormatException(
      'Expected bool for field "$key", got ${value.runtimeType}',
    );
  }

  static bool? optionalBool(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      return null;
    }
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is bool) {
      return value;
    }
    throw FormatException(
      'Expected bool or null for field "$key", got ${value.runtimeType}',
    );
  }

  static List<Object?> requireList(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      throw FormatException('Missing required List field "$key"');
    }
    final value = json[key];
    if (value is List<Object?>) {
      return value;
    }
    throw FormatException(
      'Expected List for field "$key", got ${value.runtimeType}',
    );
  }

  static List<Object?>? optionalList(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      return null;
    }
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is List<Object?>) {
      return value;
    }
    throw FormatException(
      'Expected List or null for field "$key", got ${value.runtimeType}',
    );
  }

  static List<String> requireStringList(Map<String, Object?> json, String key) {
    final list = requireList(json, key);
    return _parseStringList(list, key);
  }

  static List<String>? optionalStringList(
    Map<String, Object?> json,
    String key,
  ) {
    final list = optionalList(json, key);
    if (list == null) {
      return null;
    }
    return _parseStringList(list, key);
  }

  static List<int> requireIntList(Map<String, Object?> json, String key) {
    final list = requireList(json, key);
    return _parseIntList(list, key);
  }

  static List<int>? optionalIntList(Map<String, Object?> json, String key) {
    final list = optionalList(json, key);
    if (list == null) {
      return null;
    }
    return _parseIntList(list, key);
  }

  static Map<String, String>? optionalStringMap(
    Map<String, Object?> json,
    String key,
  ) {
    final map = optionalMap(json, key);
    if (map == null) {
      return null;
    }
    final result = <String, String>{};
    for (final entry in map.entries) {
      final value = entry.value;
      if (value is! String) {
        throw FormatException(
          'Expected String value for "$key.${entry.key}", got ${value.runtimeType}',
        );
      }
      result[entry.key] = value;
    }
    return result;
  }

  static List<String> _parseStringList(List<Object?> list, String key) {
    final result = <String>[];
    for (var i = 0; i < list.length; i++) {
      final item = list[i];
      if (item is! String) {
        throw FormatException(
          'Expected String at "$key[$i]", got ${item.runtimeType}',
        );
      }
      result.add(item);
    }
    return result;
  }

  static List<int> _parseIntList(List<Object?> list, String key) {
    final result = <int>[];
    for (var i = 0; i < list.length; i++) {
      final item = list[i];
      if (item is! int) {
        throw FormatException(
          'Expected int at "$key[$i]", got ${item.runtimeType}',
        );
      }
      result.add(item);
    }
    return result;
  }
}
