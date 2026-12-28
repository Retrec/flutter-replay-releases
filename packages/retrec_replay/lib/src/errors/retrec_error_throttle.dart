import 'dart:collection';

/// Lets the same error through once per [interval]: an error thrown in every frame would fill the recording.
final class RetrecErrorThrottle {
  RetrecErrorThrottle({Duration Function()? now}) : _now = now ?? _elapsed();

  static const Duration interval = Duration(seconds: 5);
  static const int maxErrors = 32;

  final Duration Function() _now;
  final LinkedHashMap<String, _RecordedError> _recorded = LinkedHashMap<String, _RecordedError>();

  static Duration Function() _elapsed() {
    final clock = Stopwatch()..start();
    return () => clock.elapsed;
  }

  /// How many times the error [key] was left out since it was last recorded, or `null` to leave it out now too.
  int? take(String key) {
    final now = _now();
    final last = _recorded[key];
    if (last != null && now - last.at < interval) {
      last.skipped++;
      return null;
    }
    _recorded
      ..remove(key)
      ..[key] = _RecordedError(now);
    if (_recorded.length > maxErrors) _recorded.remove(_recorded.keys.first);
    return last?.skipped ?? 0;
  }
}

final class _RecordedError {
  _RecordedError(this.at);

  final Duration at;
  int skipped = 0;
}
