import 'dart:math' as math;

/// Internal service pacing captures beside the target rate: memory and native-rejection backoff, the retry of a dropped
/// capture, and the limit on the processor time that captures take.
///
/// The last two follow Android (`RetrecRecorderTimelineUiCaptureDelayManager` and the capture maker's retry), with the
/// same values.
final class RetrecCaptureBackoffService {
  RetrecCaptureBackoffService({required int processorCount})
    : _workFraction = math.min(processorCount * _maxTotalFraction, _maxCoreFraction);

  /// Shortest wait after a dropped capture.
  static const Duration retryDelay = Duration(milliseconds: 200);

  static const double _maxCoreFraction = 0.25;
  static const double _maxTotalFraction = 0.075;
  static const double _averageWeight = 0.2;

  /// The part of the time that captures may take.
  final double _workFraction;
  double? _averageWorkUs;
  Duration? _workReadyAt;
  Duration? _retryAt;

  /// Counts the work of an attempt that ended at [now], whatever became of it: a capture dropped at the end costs as much
  /// as a sent one. The next attempt waits until the average stays within the limit.
  void recordWork(Duration work, Duration now) {
    final us = work.inMicroseconds.toDouble();
    final average = _averageWorkUs;
    _averageWorkUs = average == null ? us : average + _averageWeight * (us - average);
    _workReadyAt = now + _workDelay;
  }

  Duration get _workDelay {
    final average = _averageWorkUs ?? 0;
    return Duration(microseconds: (average / _workFraction - average).round());
  }

  /// Lets a dropped capture be taken again after [retryDelay], or later if captures are slow, instead of a capture
  /// interval after it started. It started an interval after the last send, so sent frames stay an interval apart.
  /// Returns the wait.
  Duration scheduleRetry(Duration now) {
    final workDelay = _workDelay;
    final delay = workDelay > retryDelay ? workDelay : retryDelay;
    _retryAt = now + delay;
    return delay;
  }

  void clearRetry() => _retryAt = null;

  /// Whether the next capture must still wait. [lastStartedAt] is the start of the last one, if any.
  bool isThrottled(Duration now, {required Duration? lastStartedAt, required Duration interval}) {
    final workReadyAt = _workReadyAt;
    if (workReadyAt != null && now < workReadyAt) return true;
    final retryAt = _retryAt;
    if (retryAt != null) return now < retryAt;
    return lastStartedAt != null && now - lastStartedAt < interval;
  }

  int? _retryAtUs;
  int _retrySeconds = 2;
  int _nativeRejections = 0;
  int? _retryNativeAtUs;

  bool isBackedOff(int nowUs) {
    final retryAt = _retryAtUs;
    if (retryAt != null && nowUs < retryAt) return true;
    final retryNativeAt = _retryNativeAtUs;
    return retryNativeAt != null && nowUs < retryNativeAt;
  }

  void recordMemoryBackoff(int nowUs) {
    _retryAtUs = nowUs + _retrySeconds * Duration.microsecondsPerSecond;
    _retrySeconds = math.min(30, _retrySeconds * 2);
  }

  void resetMemoryBackoff() {
    _retryAtUs = null;
    _retrySeconds = 2;
  }

  // The Android bridge reports bitmap allocation failure with the same code as a stale
  // frame. Allow two normal retries, then slow down repeated full-size allocations.
  void recordNativeRejection(int nowUs) {
    if (++_nativeRejections < 3) return;
    final seconds = math.min(30, 2 << math.min(4, _nativeRejections - 3));
    _retryNativeAtUs = nowUs + seconds * Duration.microsecondsPerSecond;
  }

  void resetNativeRejections() {
    _nativeRejections = 0;
    _retryNativeAtUs = null;
  }
}
