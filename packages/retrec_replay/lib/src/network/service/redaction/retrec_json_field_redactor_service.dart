import 'dart:convert';

import 'retrec_default_redaction_rules.dart';

/// Replaces the values of named fields in JSON text, at any depth. It scans the text instead of parsing it, because a
/// body preview can be cut anywhere: a private value that the cut ends is replaced too.
final class RetrecJsonFieldRedactorService {
  /// [_names] are folded by [RetrecDefaultRedactionRules.foldName].
  const RetrecJsonFieldRedactorService(this._names);

  static const String _redactedJsonValue = '"${RetrecDefaultRedactionRules.redactedValue}"';

  final Set<String> _names;

  String redact(String body) {
    if (_names.isEmpty) return body;
    final output = StringBuffer();
    var copiedUntil = 0;
    var index = body.indexOf('"');
    while (index != -1) {
      final stringEnd = _stringEnd(body, index);
      final valueStart = _valueStart(body, stringEnd);
      if (valueStart == null || !_isRedacted(body.substring(index + 1, stringEnd - 1))) {
        index = body.indexOf('"', stringEnd);
        continue;
      }
      output
        ..write(body.substring(copiedUntil, valueStart))
        ..write(_redactedJsonValue);
      copiedUntil = _valueEnd(body, valueStart);
      index = body.indexOf('"', copiedUntil);
    }
    return copiedUntil == 0 ? body : '$output${body.substring(copiedUntil)}';
  }

  bool _isRedacted(String rawName) => _names.contains(RetrecDefaultRedactionRules.foldName(_unescaped(rawName)));

  static String _unescaped(String rawName) {
    if (!rawName.contains(r'\')) return rawName;
    try {
      return jsonDecode('"$rawName"') as String;
    } on FormatException {
      return rawName;
    }
  }

  /// The index after the closing quote of the string that starts at [start], or the end of a cut [body].
  static int _stringEnd(String body, int start) {
    for (var index = start + 1; index < body.length; index++) {
      final unit = body.codeUnitAt(index);
      if (unit == 0x5C) {
        index++;
      } else if (unit == 0x22) {
        return index + 1;
      }
    }
    return body.length;
  }

  /// Where the value of a field starts whose name ends before [nameEnd], or `null` when no `:` follows.
  static int? _valueStart(String body, int nameEnd) {
    final colon = _skipWhitespace(body, nameEnd);
    if (colon == body.length || body.codeUnitAt(colon) != 0x3A) return null;
    return _skipWhitespace(body, colon + 1);
  }

  static int _skipWhitespace(String body, int start) {
    var index = start;
    while (index < body.length && ' \t\r\n'.contains(body[index])) {
      index++;
    }
    return index;
  }

  static int _valueEnd(String body, int start) {
    var depth = 0;
    var index = start;
    while (index < body.length) {
      switch (body[index]) {
        case '"':
          index = _stringEnd(body, index);
          if (depth == 0) return index;
          continue;
        case '{' || '[':
          depth++;
        case '}' || ']':
          if (depth == 0) return index;
          depth--;
          if (depth == 0) return index + 1;
        case ',' when depth == 0:
          return index;
      }
      index++;
    }
    return body.length;
  }
}
