import '../platform/retrec_platform.dart';

/// Timing and outcome counters of Dart UI captures, for tests and benchmarks. Counts, totals and maxima are never
/// reset: they accumulate over every native capture run, stop and restart in this isolate.
final class RetrecCaptureStats {
  int accepted = 0;
  int busy = 0;
  int rejected = 0;
  int rejectedCaptures = 0;
  int outOfMemoryErrors = 0;
  int unchangedTicks = 0;

  /// Captures not sent because their pixels and header (every field except `timePassedMs`) equal the last accepted
  /// frame; native got a health message.
  int skippedUnchanged = 0;

  /// Attempts dropped because the masks of the frame do not cover what its image can show: a hide turned on over a live
  /// texture during the read-back, or the painted layers still held those of a removed hide or a moved follower. Counts
  /// every run so far. The scheduler takes a fresh capture without reporting a failure.
  int privacyDiscards = 0;

  int lastHiddenLayers = 0;
  int lastBytes = 0;

  /// UI-thread time to collect hidden layers, rebuild the scene and start rasterization, for sent and skipped captures.
  Duration totalWalk = Duration.zero;
  Duration maxWalk = Duration.zero;

  /// Rasterization and GPU-to-CPU read-back (asynchronous, off the UI thread), for sent and skipped captures.
  Duration totalReadback = Duration.zero;

  /// UI-thread time to build the frame header.
  Duration totalEncode = Duration.zero;

  /// UI-thread time to compare the pixels with the last accepted frame, for sent and skipped captures.
  Duration totalCompare = Duration.zero;
  Duration maxCompare = Duration.zero;

  /// Channel round trip until native's reply, which for an accepted frame usually includes its copy and composition.
  Duration totalSend = Duration.zero;
  Duration totalCapture = Duration.zero;
  Duration maxCapture = Duration.zero;

  int get frames => accepted + busy + rejected;

  void record({
    required RetrecFrameResult result,
    required int hiddenLayers,
    required int bytes,
    required Duration walk,
    required Duration readback,
    required Duration encode,
    Duration compare = Duration.zero,
    required Duration send,
    required Duration total,
  }) {
    switch (result) {
      case RetrecFrameResult.accepted:
        accepted++;
      case RetrecFrameResult.busy:
        busy++;
      case RetrecFrameResult.rejected:
        rejected++;
    }
    lastHiddenLayers = hiddenLayers;
    lastBytes = bytes;
    _recordRendered(walk, readback, compare);
    totalEncode += encode;
    totalSend += send;
    totalCapture += total;
    if (total > maxCapture) maxCapture = total;
  }

  void recordSkipped({required Duration walk, required Duration readback, required Duration compare}) {
    skippedUnchanged++;
    _recordRendered(walk, readback, compare);
  }

  void _recordRendered(Duration walk, Duration readback, Duration compare) {
    totalWalk += walk;
    if (walk > maxWalk) maxWalk = walk;
    totalReadback += readback;
    totalCompare += compare;
    if (compare > maxCompare) maxCompare = compare;
  }

  Map<String, Object> toMap() {
    final rendered = frames + skippedUnchanged;
    double average(Duration total, int count) => count == 0 ? 0 : total.inMicroseconds / count / 1000;
    return <String, Object>{
      'frames': frames,
      'accepted': accepted,
      'busy': busy,
      'rejected': rejected,
      'rejectedCaptures': rejectedCaptures,
      'outOfMemoryErrors': outOfMemoryErrors,
      'unchangedTicks': unchangedTicks,
      'lastHiddenLayers': lastHiddenLayers,
      'lastBytes': lastBytes,
      'avgWalkMs': average(totalWalk, rendered),
      'maxWalkMs': maxWalk.inMicroseconds / 1000,
      'avgReadbackMs': average(totalReadback, rendered),
      'avgEncodeMs': average(totalEncode, frames),
      'avgSendMs': average(totalSend, frames),
      'avgCaptureMs': average(totalCapture, frames),
      'maxCaptureMs': maxCapture.inMicroseconds / 1000,
      'skippedUnchanged': skippedUnchanged,
      'avgCompareMs': average(totalCompare, rendered),
      'maxCompareMs': maxCompare.inMicroseconds / 1000,
      'privacyDiscards': privacyDiscards,
    };
  }
}
