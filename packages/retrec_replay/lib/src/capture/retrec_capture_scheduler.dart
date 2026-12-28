import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;

import '../errors/retrec_failure_reporter.dart';
import '../platform/retrec_platform.dart' show RetrecCaptureFailureNotifier, RetrecFrameResult;
import '../platform/transport/retrec_capture_transport.dart';
import 'model/retrec_capture_outcome.dart';
import 'model/retrec_capture_stage.dart';
import 'model/retrec_frame_key.dart';
import 'retrec_capture_stats.dart';
import 'retrec_frame_message.dart';
import 'retrec_hidden_layers.dart';
import 'retrec_hide.dart' show hideMaskRevision;
import 'retrec_layer_geometry.dart';
import 'retrec_live_texture_guard.dart';
import 'retrec_processor_count.dart';
import 'retrec_root.dart';
import 'retrec_scene_masker.dart';
import 'service/comparison/retrec_frame_comparison_service.dart';
import 'service/pacing/retrec_capture_backoff_service.dart';
import 'service/wait/retrec_native_reply_wait.dart';

/// Produces masked UI captures of the attached [RenderRetrecRoot].
///
/// Captures are taken only in a persistent frame callback, right after the frame was composited and before post-frame
/// callbacks, timers and channel messages can change the state that decides masking while the layer tree still holds
/// the old pixels. Code that runs earlier in the frame (persistent callbacks registered before Retrec's, disposals) may
/// still change it: explicit hides cover both the painted and current settings,
/// and snapshot images are recognised from the painted layer tree (`collectHiddenLayers`), not from their controller.
/// The image is fixed then, with everything hidden in that frame already black, so later changes of a hide do not
/// matter: it shows what was public in its frame. Live textures are the exception ([RetrecLiveTextureGuard]): a hide
/// that turns on over one before the image is sent drops it.
///
/// Nothing is captured before the engine rasterized its first frame: Impeller's OpenGL ES backend can fault on an image
/// snapshot taken that early (a new engine attaching to a running capture after an in-process relaunch).
///
/// Pacing mirrors the native capture loop, whose target rate comes from the backend feature flags. A capture happens
/// when a frame was produced since the last *accepted* capture, an unhidden live texture may have changed without a
/// Dart frame, or native asked for one. Native must be ready (it signals readiness after compressing the previous frame
/// and the encoder's pause), and a capture happens at most once per native frame interval (1 / target rate). Busy,
/// rejected and failed captures keep the frame dirty. When a capture is due and no frame is coming (native asked, a
/// ready signal arrived after the last frame, the last change came inside the interval), the scheduler asks for a
/// frame. A capture dropped for privacy is taken again 200 ms later, or later if captures are slow. Every attempt, also a
/// dropped one, counts towards the processor time that captures may take, and the next one waits for it
/// ([RetrecCaptureBackoffService]).
///
/// A capture whose pixels (byte for byte) and header (every field except `timePassedMs`) equal the last frame native
/// accepted is not sent: it goes out as an "unchanged" health message and, while the capture remains valid, counts as
/// accepted, with native still ready, if native answers that it does not need that frame again; otherwise (or if that
/// message fails promptly) the same pixels are sent in the same capture slot. A probe timeout discards those pixels.
/// Native also reports that no resend is needed when it accepted and intentionally dropped a frame (for example
/// while a native window covers Flutter), so an equal redraw is then skipped as well.
/// An invalidation while the answer is pending (a native run change, a pause, surface loss, a root or revision change)
/// discards the capture before either answer is used; the frame stays dirty for the next paced capture. Anything after
/// which native may not hold that frame (a send that was not accepted, a "not recorded" answer while native is ready, a
/// new native run, a geometry, pause, surface or root change) makes the next capture a real one. Native may also have
/// dropped a frame it acknowledged, so there is a deadline [unchangedRefreshInterval] after the start of the last
/// capture that was really sent and accepted (its start, not native's reply): an equal frame is never skipped by a
/// decision made at or after it (pixels compared, the health message about to be sent, or a positive answer to it
/// received, at or after the deadline: the pixels in hand are sent). Captures keep their normal pacing: the throttle
/// opens within one capture interval of the deadline and the first eligible composited frame then sends its pixels, and
/// a native reply still outstanding (a frame or a health message) delays the next capture as usual. With draws aligned
/// to the capture interval and immediate replies, equal frames are really sent every 5.0 to 5.5 s at 2 fps and every
/// 6 s at 0.5 fps. After a skip the deadline also makes a capture due, so a screen that stops drawing gets one real
/// send; after a successful send, the deadline stops forcing captures until another skip. Whether native stores it is
/// native's side. Only a read-back buffer of at most 768 x 1024 x 4 bytes is retained for the comparison (a larger root
/// is always sent), until it is forgotten, the capture stops, the app pauses, the surface is lost, the root is
/// or detached or replaced.
///
/// Between captures (nothing changed, a change waiting for the interval, the app paused) a cheap "unchanged" health
/// message goes out every [healthInterval]: native counts the producer healthy for 4 s plus one capture interval after
/// its last success (a recorded frame, or such a message answered for a frame it recorded in its current run and
/// windows or received while it selects no Activity, also when it asks for a resend), also in the background, and
/// answers whether it needs its last frame again. The message vouches for the last capture, so it is sent only while
/// that capture was accepted (also while native compresses it or cools down the encoder, when native itself decides)
/// and never while captures are [isBlocked]; after a busy, rejected or failed capture, or while the root is not painted
/// or has no physical size with the app visible, native health lapses until a capture of the painted root is accepted.
/// Nothing vouches before the first capture of a native capture start, so native gives that one 4 s. A wait for
/// native's reply (a frame, a probe or a health message) therefore ends at once when its run is retired (a new native
/// run, a stop or a new start): the retired capture or message then finishes before the next run's first paced capture
/// and changes neither stats, failures, retention nor readiness. Within a run the wait still ends 4 s after sending.
/// A GPU read-back in flight is never cut short; it completes before the next capture starts.
///
/// Besides the SDK failure report (each different one once per isolate), each capture that actually fails while it is
/// still current tells a platform that can ([RetrecCaptureFailureNotifier]) why, with its own run and geometry
/// revision, for native's timeline: also the same failure again after captures recovered. Nothing is notified for a
/// capture dropped on purpose (an invalidation, a privacy retry, a block, a pause, a retired run), for a busy or
/// rejected native result, or for an allocation failure. The notice is synchronous and changes nothing in the capture.
final class RetrecCaptureScheduler {
  RetrecCaptureScheduler(this._transport, this._failures);

  /// Native captures fit the screen into 768 x 1024 (`RetrecUICaptureConstants`).
  static const double targetWidth = 768;
  static const double targetHeight = 1024;

  final RetrecCaptureTransport _transport;
  final RetrecFailureReporter _failures;
  final RetrecCaptureStats stats = RetrecCaptureStats();
  final RetrecCaptureBackoffService _backoff = RetrecCaptureBackoffService(processorCount: retrecProcessorCount);
  final RetrecFrameComparisonService _comparison = RetrecFrameComparisonService();
  final Stopwatch _clock = Stopwatch()..start();

  /// Current time for pacing; tests replace it.
  @visibleForTesting
  late Duration Function() now = () => _clock.elapsed;

  /// Whether the engine rasterized its first frame; tests replace it (the test binding never rasterizes).
  @visibleForTesting
  bool Function() isFirstFrameRasterized = () => WidgetsBinding.instance.firstFrameRasterized;

  @visibleForTesting
  Future<ByteData?> Function(ui.Image) readPixels = (image) => image.toByteData(format: ui.ImageByteFormat.rawRgba);

  /// Interval of "unchanged" health messages; native's deadline is 4 s plus one capture interval.
  @visibleForTesting
  Duration healthInterval = const Duration(milliseconds: 500);

  /// Longest time a frame equal to the last accepted one is skipped, counted from the start of the last capture that
  /// was really sent and accepted.
  @visibleForTesting
  Duration unchangedRefreshInterval = const Duration(seconds: 5);

  /// The periodic timer only sends health messages and asks for trailing frames, so it never runs faster than this.
  static const Duration minTimerInterval = Duration(milliseconds: 100);

  // Native replies on receipt, before compression. Within a run, bound the wait to its health grace period so a lost
  // reply cannot hold captures for longer; a retired run ends it at once (`_retireRun`). GPU read-back still owns its
  // image until completion.
  static const _nativeReplyTimeout = Duration(seconds: 4);

  RenderRetrecRoot? _root;
  Timer? _timer;
  double? _targetFps;

  /// Native capture run of the current start; written into every frame. A new run number keeps pacing and
  /// health, but must not wait on a retired encoder or skip against its pixels.
  int get captureRun => _captureRun;
  int _captureRun = 0;
  set captureRun(int value) {
    if (value == _captureRun) return;
    _captureRun = value;
    _retireRun();
    _backoff.resetNativeRejections();
    _isNativeReady = true;
    _needsCapture = true;
    _comparison.clearRun();
  }

  int _frameCount = 0;
  int _capturedFrame = -1;
  bool _needsCapture = true;
  bool _hasLiveTextures = false;
  bool _isNativeReady = true;
  bool _isLastCaptureAccepted = false;

  /// Frame in which a hidden root last revoked health; a capture of this frame or an earlier one shows what it hid.
  int _revokedAtFrame = -1;

  /// Counts native ready signals; one after a frame's handoff belongs to that frame, one before it released an earlier
  /// frame (Android's rejectFrame releases on the control channel before it replies REJECTED).
  int _readySignals = 0;

  /// Changes on every start/stop or native run change, so completions of a previous capture run are ignored.
  int _runId = 0;

  /// Invalidates pending read-back even when a pause or surface loss has already ended.
  int _captureRevision = 0;

  /// The revision only grows, so the capture in flight can no longer be sent or retained.
  void _retireCaptureRevision() {
    _captureRevision++;
    _pendingTextures = null;
    _workStartedAt = null;
  }

  /// Native view geometry revision; after it changes, only a frame produced afterwards may be captured.
  int _geometryRevision = 0;
  int? _invalidatedAtFrame;
  bool _isInFlight = false;

  /// The wait for native's reply to the capture or health message in flight; [_retireRun] ends it.
  RetrecNativeReplyWait<Object>? _nativeWait;

  /// Watches the live textures of the capture in flight until it is sent.
  RetrecLiveTextureGuard? _pendingTextures;

  /// Asks for a frame when a dropped capture may be taken again: a static screen produces none.
  Timer? _retryTimer;

  /// When the attempt in flight started, until its work is counted ([_recordWork]). Null once
  /// the attempt is retired: a pause can hold its pixels for minutes, which is no work.
  Duration? _workStartedAt;

  bool _isSurfaceLive = false;
  bool _isPaused = false;
  bool _isBlocked = false;
  Duration? _lastCaptureAt;
  Duration? _lastHealthAt;

  /// Starts a new scheduler run: completions of the previous one are ignored, and its wait for a native reply ends now
  /// without one. The capture or health message in flight then finishes, its finally blocks included, in the current
  /// microtasks, so before any frame or timer can start the next run's capture. A GPU read-back is not cut short.
  void _retireRun() {
    _runId++;
    _nativeWait?.retire();
    _nativeWait = null;
    _pendingTextures = null;
    _workStartedAt = null;
  }

  /// The platform's memory pressure hint. Flutter's Android embedding forwards every `onTrimMemory` level from
  /// TRIM_MEMORY_RUNNING_LOW up, so TRIM_MEMORY_UI_HIDDEN arrives as this hint on each backgrounding. While paused it
  /// only drops what could still be held: the pause already dropped the retained frame and retired pending work,
  /// nothing is captured until resume and the last capture, which health vouches for, still stands. So it neither
  /// revokes health nor starts, lengthens or clears a cooldown. In the foreground it backs off ([_backOff]); an
  /// allocation failure ([onOutOfMemory]) backs off also while paused.
  void onMemoryPressure() {
    if (_isPaused) {
      _comparison.dropAcceptedFrame();
      _retireCaptureRevision();
      return;
    }
    _backOff();
  }

  /// Drop the comparison buffer immediately. An outstanding GPU request must still be disposed
  /// by its owner. Invalidate its result without manufacturing a native ready signal.
  void _backOff() {
    _comparison.dropAcceptedFrame();
    _retireCaptureRevision();
    _needsCapture = true;
    _isLastCaptureAccepted = false;
    _revokedAtFrame = _frameCount;
    // Keep recovery viable even when allocating the clock's Duration was what failed.
    int currentUs;
    try {
      currentUs = now().inMicroseconds;
    } on OutOfMemoryError {
      currentUs = _clock.elapsedMicroseconds;
    }
    _backoff.recordMemoryBackoff(currentUs);
  }

  // Avoid formatting a stack trace or calling the platform error channel under memory pressure.
  void onOutOfMemory() {
    _backOff();
    stats.outOfMemoryErrors++;
    stats.rejectedCaptures++;
  }

  /// Tells native's timeline that a capture failed, when the platform can. Best effort and synchronous: it neither
  /// waits nor throws, and leaves pacing, readiness, retention and health as they are. A failing notice is not
  /// reported, so it cannot cause another one; an allocation failure only counts, as in [_isStillRetainable].
  void _notifyCaptureFailure(RetrecCaptureFailureReason reason, {required int geometryRevision, required int run}) {
    if (_transport case final RetrecCaptureFailureNotifier notifier) {
      try {
        notifier.notifyCaptureFailure(reason, geometryRevision: geometryRevision, run: run);
      } on OutOfMemoryError {
        stats.outOfMemoryErrors++;
      } catch (_) {
        // The capture's outcome stands.
      }
    }
  }

  /// Whether native currently asks for captures and they are not [isBlocked].
  bool get isCapturing => _targetFps != null && !_isBlocked;

  /// The captured root, if attached.
  RenderRetrecRoot? get root => _root;

  /// Frames produced so far; a new value means the screen may have changed.
  int get frameCount => _frameCount;

  /// Whether the last accepted frame's pixels are retained for the comparison.
  @visibleForTesting
  bool get isRetainingFrame => _comparison.isRetainingFrame;

  /// Whether a capture or a health message is in flight, for tests.
  @visibleForTesting
  bool get isCaptureInFlight => _isInFlight;

  /// The outermost root is captured: a `RetrecRoot` nested in the captured one (for example in a page or package) is
  /// ignored, so it neither crops the capture nor stops it when it leaves.
  void attachRoot(RenderRetrecRoot root) {
    final current = _root;
    final isNested = current != null && current.attached && _isAncestor(current, root);
    if (isNested) return;
    _root = root;
    _retireCaptureRevision();
    _comparison.dropAcceptedFrame();
    _needsCapture = true;
    _hasLiveTextures = false;
  }

  static bool _isAncestor(RenderObject ancestor, RenderObject node) {
    for (RenderObject? parent = node.parent; parent != null; parent = parent.parent) {
      if (identical(parent, ancestor)) return true;
    }
    return false;
  }

  void detachRoot(RenderRetrecRoot root) {
    if (!identical(_root, root)) return;
    _root = null;
    _comparison.dropAcceptedFrame();
  }

  /// Counts produced frames and captures the frame when due. Called from a persistent frame callback after the frame
  /// was composited; the capture's synchronous part (masking, scene, rasterization request) runs right here.
  void onFrame() {
    try {
      _frameCount++;
      _revokeHealthIfHidden();
      final root = _root;
      if (root != null) _pendingTextures?.check(root);
      if (root == null || !_isCaptureDue(root)) return;
      _invalidatedAtFrame = null;
      unawaited(_captureFrame(root, now()));
    } on OutOfMemoryError {
      onOutOfMemory();
    } catch (error, stack) {
      _failures.reportFailure('capture: frame callback', error, stack);
    }
  }

  /// Whether the last composited frame may be captured now.
  bool _isCaptureDue(RenderRetrecRoot root) {
    final targetFps = _targetFps;
    if (_isInFlight || _isPaused || _isBlocked || targetFps == null || !_isNativeReady) return false;
    final time = now();
    if (_backoff.isBackedOff(time.inMicroseconds)) return false;
    if (!root.attached || !root.hasSize || !_isSurfaceLive || !isFirstFrameRasterized()) return false;
    if (!_isRootCapturable) return false;
    final isDirty =
        _needsCapture ||
        _hasLiveTextures ||
        _frameCount != _capturedFrame ||
        _comparison.isRefreshDue(time, unchangedRefreshInterval);
    if (!isDirty) return false;
    final isThrottled = _backoff.isThrottled(
      time,
      lastStartedAt: _lastCaptureAt,
      interval: _captureInterval(targetFps),
    );
    final invalidatedAtFrame = _invalidatedAtFrame;
    final isAwaitingFrame = invalidatedAtFrame != null && _frameCount <= invalidatedAtFrame;
    return !isThrottled && !isAwaitingFrame;
  }

  /// A root that is laid out but not painted (offstage, below an opaque route) or smaller than a physical pixel has
  /// nothing to capture and its last capture is not what is on screen; the frame that paints it again is dirty and
  /// captured then. The size is the one the frame header carries, which native requires to be positive.
  bool get _isRootCapturable {
    final root = _root;
    if (root == null || root.captureLayer?.attached != true) return false;
    final size = root.size * root.flutterView.devicePixelRatio;
    return size.isFinite &&
        size.width >= 0.5 &&
        size.height >= 0.5 &&
        size.width <= 0x7fffffff &&
        size.height <= 0x7fffffff;
  }

  /// A root hidden (or shrunk to nothing) while the app is visible revokes health like a failed capture; it resumes
  /// after a capture taken later is accepted. Checked in the frame that hides it (the app may pause before the next
  /// tick) and at each tick (the surface may come back without a frame after a frame that hid the root while it was
  /// gone).
  void _revokeHealthIfHidden() {
    if (_isPaused || !_isSurfaceLive || _isRootCapturable) return;
    _isLastCaptureAccepted = false;
    _revokedAtFrame = _frameCount;
  }

  /// Native asks for at most [targetFps] captures per second, the rate set by the backend.
  static Duration _captureInterval(double targetFps) {
    return Duration(microseconds: (Duration.microsecondsPerSecond / targetFps).round());
  }

  /// A capture is due but happens only in a frame: ask for one (nothing if a frame is already scheduled).
  void _requestFrameIfDue() {
    try {
      final root = _root;
      if (root != null && _isCaptureDue(root)) SchedulerBinding.instance.scheduleFrame();
    } on OutOfMemoryError {
      // Both native readiness and the finalizer of a discarded capture enter here
      // outside the normal frame/timer exception handlers.
      onOutOfMemory();
    }
  }

  /// Captures follow the native frame interval at event time; the periodic timer runs at that interval for trailing
  /// frames, but at least every [healthInterval] and at most every [minTimerInterval]. Native also calls start to
  /// change the rate of a running capture (feature flags refreshed); the new rate paces the next capture and the timer,
  /// and such a call keeps the run, its in-flight capture and what native already recorded.
  void start(double targetFps) {
    if (!targetFps.isFinite || targetFps <= 0) {
      throw ArgumentError.value(targetFps, 'targetFps', 'Must be finite and positive');
    }
    var interval = _captureInterval(targetFps);
    final isRunning = _targetFps != null;
    _targetFps = targetFps;
    if (interval > healthInterval) interval = healthInterval;
    if (interval < minTimerInterval) interval = minTimerInterval;
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => tick());
    scheduleMicrotask(tick);
    if (isRunning) return;
    _retireRun();
    _backoff.resetNativeRejections();
    _lastCaptureAt = null;
    _backoff.clearRetry();
    _needsCapture = true;
    _isNativeReady = true;
    _isLastCaptureAccepted = false;
  }

  void stop() {
    _retireRun();
    _targetFps = null;
    _timer?.cancel();
    _timer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _comparison.clearRun();
  }

  /// Native geometry changed: frames captured for the old geometry are rejected, so wait for (and request) a new frame.
  void invalidate(int geometryRevision) {
    _backoff.resetNativeRejections();
    _geometryRevision = geometryRevision;
    _needsCapture = true;
    _comparison.dropAcceptedFrame();
    // While idle no frame is needed: the first capture after the gates reopen is taken in a frame produced after this.
    if (_targetFps == null || _isPaused || _isBlocked || !_isSurfaceLive || !_isRootCapturable) return;
    _invalidatedAtFrame = _frameCount;
    SchedulerBinding.instance.scheduleFrame();
  }

  /// Geometry revision reported by attach.
  set geometryRevision(int value) => _geometryRevision = value;

  /// Native finished the previous frame.
  void onNativeReady() {
    _readySignals++;
    _isNativeReady = true;
    _requestFrameIfDue();
  }

  set isPaused(bool value) {
    if (_isPaused == value) return;
    _retireCaptureRevision();
    _isPaused = value;
    if (value) _comparison.dropAcceptedFrame();
    if (!value) _needsCapture = true;
  }

  /// A capture guard blocks captures (a restricted route that holds no native screen registration is drawn): no capture
  /// is taken, also not the refresh, one being read back is discarded, and no health message is sent. The runtime tells
  /// native, which then stops the capture as for a registered screen without UI captures and reports that state; until
  /// native's stop arrives the capture only stays idle. The frame callback sets it before [onFrame], so the frame that
  /// starts a block is not captured; after the block the first frame eligible under the normal capture interval is (a
  /// timer tick asks for a frame when none comes), normally in the new capture native starts.
  bool get isBlocked => _isBlocked;
  set isBlocked(bool value) {
    if (_isBlocked == value) return;
    _retireCaptureRevision();
    _isBlocked = value;
    if (value) {
      _comparison.dropAcceptedFrame();
    } else {
      _needsCapture = true;
      scheduleMicrotask(tick);
    }
  }

  /// Gates snapshots on the renderer's reported display state; native closes it before the surface is destroyed. A late
  /// display callback can reopen it after a loss: strict readiness would need engine surface generations.
  set isSurfaceLive(bool value) {
    if (_isSurfaceLive == value) return;
    _retireCaptureRevision();
    _isSurfaceLive = value;
    if (!value) _comparison.dropAcceptedFrame();
    if (value) _needsCapture = true;
  }

  bool get isSurfaceLive => _isSurfaceLive;

  /// Periodic tick: asks for a frame when a capture is due (it is taken in that frame), otherwise sends a health
  /// message while the last capture was accepted, also while the app is paused (native's own capture reports "no
  /// views" in the background). Public for tests and benchmarks.
  Future<void> tick() async {
    try {
      if (_isInFlight || _isBlocked || _targetFps == null) return;
      final root = _root;
      if (root == null || !root.attached || !root.hasSize) return;
      if (_isCaptureDue(root)) {
        SchedulerBinding.instance.scheduleFrame();
        return;
      }
      _revokeHealthIfHidden();
      if (!_isLastCaptureAccepted) return;
      final time = now();
      final lastHealthAt = _lastHealthAt;
      final isHealthDue = lastHealthAt == null || time - lastHealthAt >= healthInterval;
      if (isHealthDue) await _reportUnchanged(time);
    } on OutOfMemoryError {
      onOutOfMemory();
    } catch (error, stack) {
      _failures.reportFailure('capture: tick', error, stack);
    }
  }

  /// Native readiness is consumed at the synchronous handoff in [_capture], not when the capture starts: a ready
  /// signal during read-back or the unchanged probe released an earlier frame. A signal after the handoff, also one
  /// that arrives (on another channel) before the frame reply, means this frame is already done, so it is kept.
  Future<void> _captureFrame(RenderRetrecRoot root, Duration now) async {
    _isInFlight = true;
    _backoff.clearRetry();
    _workStartedAt = now;
    _lastCaptureAt = now;
    _lastHealthAt = now;
    final runId = _runId;
    final captureRevision = _captureRevision;
    try {
      final frame = _frameCount;
      final outcome = await _capture(root, runId, now, frame);
      if (runId != _runId) return;
      // A capture dropped on purpose (pause, surface or geometry change) keeps the health of the last one; only a
      // capture that was taken and failed revokes it.
      if (outcome case RetrecCaptureOutcome.invalidated || RetrecCaptureOutcome.privacyDiscarded) {
        if (outcome == RetrecCaptureOutcome.privacyDiscarded) {
          stats.privacyDiscards++;
          _recordWork();
          _retryTimer?.cancel();
          _retryTimer = Timer(_backoff.scheduleRetry(this.now()), _requestFrameIfDue);
        }
        _needsCapture = true;
        _isNativeReady = true;
        return;
      }
      final isAccepted = outcome == RetrecCaptureOutcome.accepted || outcome == RetrecCaptureOutcome.unchanged;
      _isLastCaptureAccepted = isAccepted && frame > _revokedAtFrame;
      _comparison.recordOutcome(skipped: outcome == RetrecCaptureOutcome.unchanged);
      if (outcome == RetrecCaptureOutcome.rejected) {
        _backoff.recordNativeRejection(this.now().inMicroseconds);
      } else {
        _backoff.resetNativeRejections();
      }
      // Accepted and busy keep the live readiness: cleared at the handoff, set by a ready signal since then.
      switch (outcome) {
        case RetrecCaptureOutcome.accepted:
          if (captureRevision == _captureRevision) _backoff.resetMemoryBackoff();
          _capturedFrame = frame;
          _needsCapture = captureRevision != _captureRevision;
        case RetrecCaptureOutcome.unchanged:
          _capturedFrame = frame;
          _needsCapture = captureRevision != _captureRevision;
          _isNativeReady = true;
        case RetrecCaptureOutcome.busy:
          _needsCapture = true;
        case RetrecCaptureOutcome.rejected ||
            RetrecCaptureOutcome.failed ||
            RetrecCaptureOutcome.invalidated ||
            RetrecCaptureOutcome.privacyDiscarded:
          _needsCapture = true;
          _isNativeReady = true;
      }
    } on OutOfMemoryError {
      onOutOfMemory();
      if (runId == _runId) _isNativeReady = true;
    } catch (error, stack) {
      _failures.reportFailure('capture: completion', error, stack);
      if (runId != _runId) return;
      _needsCapture = true;
      _isNativeReady = true;
      _isLastCaptureAccepted = false;
    } finally {
      _pendingTextures = null;
      _isInFlight = false;
      _recordWork();
      if (runId != _runId) {
        // The retired run's capture ended early; a capture of the new run that is due need not wait for the timer.
        _requestFrameIfDue();
      } else if (captureRevision != _captureRevision) {
        // A submitted frame still consumes native readiness. Never reuse its pixels after a change.
        _comparison.dropAcceptedFrame();
        _needsCapture = true;
        _requestFrameIfDue();
      }
    }
  }

  /// Counts the attempt's work once, when its pixels are ready to send or it ended before that. Waiting for native is no
  /// work here: native paces its own ([onNativeReady]).
  void _recordWork() {
    final startedAt = _workStartedAt;
    if (startedAt == null) return;
    _workStartedAt = null;
    try {
      final time = now();
      _backoff.recordWork(time - startedAt, time);
    } on OutOfMemoryError {
      stats.outOfMemoryErrors++;
    } catch (_) {
      // Pacing only: a failing clock must not replace the capture's own outcome.
    }
  }

  /// Until native signals ready, the accepted frame may still be compressing (native answers "not recorded" then) or
  /// already recorded and cooling down the encoder; only an answer given while native is ready asks for a new capture.
  Future<void> _reportUnchanged(Duration now) async {
    _isInFlight = true;
    _lastHealthAt = now;
    final runId = _runId;
    final wasNativeReady = _isNativeReady;
    try {
      // A lost reply counts as "not recorded".
      final isRecorded = await _nativeReply(
        _transport.sendUiUnchanged(),
        runId,
      ).onError<TimeoutException>((_, _) => false);
      // The message of a retired run counts for nothing in the current one.
      if (isRecorded == null || runId != _runId) return;
      stats.unchangedTicks++;
      if (!isRecorded && wasNativeReady) {
        _needsCapture = true;
        _comparison.dropAcceptedFrame();
      }
    } on OutOfMemoryError {
      rethrow;
    } catch (error, stack) {
      _failures.reportFailure('capture: unchanged health', error, stack);
    } finally {
      _isInFlight = false;
      // The retired run's message ended early; a capture of the new run that is due need not wait for the timer.
      if (runId != _runId) _requestFrameIfDue();
    }
  }

  /// A failing stage (scene, read-back, mask validation, compare, encode, frame channel) is reported under its own
  /// reason and rejects the capture: the frame stays dirty and native ready. A failure or a frame
  /// reply timeout of a capture that is still current, or a probe timeout of one whose pixels are still usable, is
  /// also notified, at most once per capture.
  Future<RetrecCaptureOutcome> _capture(RenderRetrecRoot root, int runId, Duration startedAt, int frame) async {
    var stage = RetrecCaptureStage.scene;
    // The image belongs to the geometry of this moment; it is dropped if the geometry changes before it is sent.
    final geometryRevision = _geometryRevision;
    final captureRevision = _captureRevision;
    final hideRevision = hideMaskRevision;
    final run = captureRun;
    RetrecLiveTextureGuard? textures;
    // Whether nothing retired or changed this capture since it started: a new run or a stop, a pause, a block, a
    // surface, geometry or root change, or anything else that bumps the capture revision (memory pressure included).
    bool isCurrent() =>
        runId == _runId &&
        run == captureRun &&
        geometryRevision == _geometryRevision &&
        captureRevision == _captureRevision &&
        frame > _revokedAtFrame &&
        _targetFps != null &&
        !_isBlocked &&
        !_isPaused &&
        _isSurfaceLive &&
        root.attached &&
        identical(root, _root);
    var isFailureHandled = false;
    // Decided when the failure happens (before a backoff bumps the capture revision), with the original run and
    // geometry revision of the capture.
    void notifyFailure(RetrecCaptureFailureReason reason) {
      if (isFailureHandled) return;
      isFailureHandled = true;
      if (isCurrent()) _notifyCaptureFailure(reason, geometryRevision: geometryRevision, run: run);
    }

    // Record the cause at the check that drops the image. Timeouts and retirements return invalidated directly.
    RetrecCaptureOutcome discarded() =>
        (textures?.isExposed ?? false) ? RetrecCaptureOutcome.privacyDiscarded : RetrecCaptureOutcome.invalidated;

    try {
      final total = Stopwatch()..start();
      final view = root.flutterView;
      final devicePixelRatio = view.devicePixelRatio;
      final size = root.size;
      // An OverflowBox or an unbounded scroll axis can make a root much larger than its
      // display. Bound the allocation before asking the engine to create an image.
      final displayRatio = devicePixelRatio / _scaleFactor(view);
      // Compare rounded dimensions. At fractional DPR the two equivalent scale calculations
      // for a full screen can differ in the last bit, which must not disable unchanged-frame skips.
      final oversized =
          (size.width * displayRatio).round() > targetWidth || (size.height * displayRatio).round() > targetHeight;
      final pixelRatio = oversized ? math.min(targetWidth / size.width, targetHeight / size.height) : displayRatio;
      final imageWidth = math.max(1, (size.width * pixelRatio).round());
      final imageHeight = math.max(1, (size.height * pixelRatio).round());
      final origin = root.localToGlobal(Offset.zero);
      final rootOffset = origin * devicePixelRatio;
      final viewSize = view.physicalSize;

      final walk = Stopwatch()..start();
      final readback = Stopwatch();
      final hidden = collectHiddenLayers(root);
      if (hidden.isDetachedHidePainted) return RetrecCaptureOutcome.privacyDiscarded;
      final blackConditionals = resolveBlackConditionals(root, hidden);
      // App code run by the walk (a controller getter) may already have retired this capture for good: both only grow,
      // so it is dropped before its scene and read-back.
      if (runId != _runId || captureRevision != _captureRevision) return RetrecCaptureOutcome.invalidated;
      final hiddenCount = hidden.masks.length;
      final masked = RetrecSceneMasker(
        hidden,
        blackConditionals: blackConditionals,
      ).build(root.captureLayer, pixelRatio, imageWidth, imageHeight);
      switch (masked) {
        case RetrecMaskedSceneNotPainted():
          return RetrecCaptureOutcome.failed;
        case RetrecMaskedSceneRejected(:final reason):
          stats.rejectedCaptures++;
          _failures.reportFailure('capture: $reason', null, null);
          notifyFailure(RetrecCaptureFailureReason.sceneRejected);
          return RetrecCaptureOutcome.failed;
        case RetrecMaskedSceneStaleFollower(:final layer):
          // No failure: its follower repaints in the next frame, which the retry captures.
          hidden.repaintStaleFollower(layer);
          return RetrecCaptureOutcome.privacyDiscarded;
        case RetrecMaskedImage():
          final textureIds = masked.liveTextureIds;
          _hasLiveTextures = textureIds.isNotEmpty;
          if (_hasLiveTextures) {
            try {
              _pendingTextures = textures = RetrecLiveTextureGuard(textureIds, hidden, hideRevision, root);
            } catch (_) {
              masked.image.dispose();
              rethrow;
            }
          }
      }
      walk.stop();
      // A hide over a live texture, or anything that retired or changed this capture since it started (see isCurrent).
      bool isInvalidated() => (textures?.isExposed ?? false) || !isCurrent();

      stage = RetrecCaptureStage.readback;
      final image = masked.image;
      final ByteData? pixels;
      try {
        readback.start();
        pixels = await readPixels(image);
      } on OutOfMemoryError {
        rethrow;
      } catch (_) {
        // A retired surface can fail its outstanding request. Only an active read-back failure
        // suggests an allocation problem. Explicit OOM notifications always apply process-wide.
        if (isInvalidated()) return discarded();
        // Before the backoff, whose revision bump would make this capture look changed.
        notifyFailure(RetrecCaptureFailureReason.readback);
        _backOff();
        rethrow;
      } finally {
        image.dispose();
      }
      readback.stop();
      // The textures' content is fixed now. Include a hide that turned on without another frame.
      stage = RetrecCaptureStage.maskValidation;
      _pendingTextures = null;
      if (isCurrent()) textures?.check(root);
      if (isInvalidated()) return discarded();
      if (pixels == null || pixels.lengthInBytes != imageWidth * imageHeight * 4) {
        notifyFailure(RetrecCaptureFailureReason.incompleteReadback);
        _backOff();
        stats.rejectedCaptures++;
        _failures.reportFailure('capture: incomplete read-back', null, null);
        return RetrecCaptureOutcome.failed;
      }
      stage = RetrecCaptureStage.compare;
      final compare = Stopwatch()..start();
      final RetrecFrameKey frameKey = (
        imageWidth: imageWidth,
        imageHeight: imageHeight,
        rootLeft: rootOffset.dx.round(),
        rootTop: rootOffset.dy.round(),
        rootWidth: (size.width * devicePixelRatio).round(),
        rootHeight: (size.height * devicePixelRatio).round(),
        viewWidth: viewSize.width.round(),
        viewHeight: viewSize.height.round(),
        geometryRevision: geometryRevision,
        run: run,
        isOvermasked: masked.isOvermasked,
        runId: runId,
        captureRevision: captureRevision,
      );
      final refreshAt = _comparison.refreshAt(unchangedRefreshInterval);
      // The deadline is checked again after the comparison, which takes time, right before the probe.
      final isUnchanged =
          refreshAt != null &&
          now() < refreshAt &&
          _comparison.isEqualToAccepted(frameKey, pixels) &&
          now() < refreshAt;
      compare.stop();
      _recordWork();
      if (isUnchanged) {
        final isRecorded = await _isLastFrameRecorded(runId);
        // Checked before anything is reported: a retirement while native answered discards the pixels without a notice.
        if (isInvalidated()) {
          _comparison.dropAcceptedFrame();
          return discarded();
        }
        // Retired runs already failed the check above. A null reply here means the probe timed out.
        if (isRecorded == null) {
          notifyFailure(RetrecCaptureFailureReason.unchangedReplyTimeout);
          _comparison.dropAcceptedFrame();
          return RetrecCaptureOutcome.invalidated;
        }
        // The refresh deadline may pass while native answers; the pixels in hand are then sent in this slot.
        if (isRecorded && now() < refreshAt) {
          stats.recordSkipped(walk: walk.elapsed, readback: readback.elapsed, compare: compare.elapsed);
          return RetrecCaptureOutcome.unchanged;
        }
      }
      stage = RetrecCaptureStage.encode;
      _comparison.dropAcceptedFrame();
      final encode = Stopwatch()..start();
      // No await between the final check and queuing both frame messages.
      if (isInvalidated()) return discarded();
      final isRetainable = !oversized && pixels.buffer.lengthInBytes <= RetrecFrameComparisonService.maxRetainedBytes;
      final header = RetrecFrameMessage.header(
        imageWidth: frameKey.imageWidth,
        imageHeight: frameKey.imageHeight,
        rootLeft: frameKey.rootLeft,
        rootTop: frameKey.rootTop,
        rootWidth: frameKey.rootWidth,
        rootHeight: frameKey.rootHeight,
        viewWidth: frameKey.viewWidth,
        viewHeight: frameKey.viewHeight,
        timePassedMs: total.elapsedMilliseconds,
        geometryRevision: frameKey.geometryRevision,
        run: frameKey.run,
        isOvermasked: frameKey.isOvermasked,
      );
      encode.stop();
      stage = RetrecCaptureStage.frameChannel;
      final send = Stopwatch()..start();
      // The handoff consumes native readiness. A ready signal before it (read-back, unchanged probe) released an
      // earlier frame, for example Android's release of a rejected frame on the control channel; one after it, also
      // before the reply, belongs to this frame.
      _isNativeReady = false;
      final readySignalsAtHandoff = _readySignals;
      final reply = _transport.sendFrame(header, pixels);
      final RetrecFrameResult? result;
      try {
        result = await _nativeReply(reply, runId);
      } on TimeoutException catch (error, stack) {
        if (runId != _runId) return RetrecCaptureOutcome.invalidated;
        // Native may have accepted the pixels. Until a ready signal, only a definitive rejection can release them.
        _watchLateRejection(reply, runId, readySignalsAtHandoff);
        stats.rejectedCaptures++;
        _failures.reportFailure('capture: frame reply timeout', error, stack);
        notifyFailure(RetrecCaptureFailureReason.frameReplyTimeout);
        return RetrecCaptureOutcome.busy;
      }
      // Retired before native answered or before its answer was used: no stats, retention or late rejection.
      if (result == null || runId != _runId) return RetrecCaptureOutcome.invalidated;
      send.stop();
      total.stop();
      if (result == RetrecFrameResult.accepted && runId == _runId && run == captureRun) {
        _comparison.recordAccepted(startedAt);
      }
      if (result == RetrecFrameResult.accepted && isRetainable && isCurrent()) {
        _comparison.retain(frameKey, pixels);
      }
      stats.record(
        result: result,
        hiddenLayers: hiddenCount,
        bytes: header.length + pixels.lengthInBytes,
        walk: walk.elapsed,
        readback: readback.elapsed,
        encode: encode.elapsed,
        compare: compare.elapsed,
        send: send.elapsed,
        total: total.elapsed,
      );
      return switch (result) {
        RetrecFrameResult.accepted => RetrecCaptureOutcome.accepted,
        RetrecFrameResult.busy => RetrecCaptureOutcome.busy,
        RetrecFrameResult.rejected => RetrecCaptureOutcome.rejected,
      };
    } on OutOfMemoryError {
      rethrow;
    } catch (error, stack) {
      stats.rejectedCaptures++;
      _failures.reportFailure('capture: ${stage.diagnosticName}', error, stack);
      notifyFailure(stage.failure);
      return RetrecCaptureOutcome.failed;
    }
  }

  // Do not retain the capture's image or masks. A new run or any ready event since the handoff already released this
  // slot.
  void _watchLateRejection(Future<RetrecFrameResult> reply, int runId, int readySignalsAtHandoff) {
    reply.then((result) {
      if (result == RetrecFrameResult.rejected && runId == _runId && readySignalsAtHandoff == _readySignals) {
        onNativeReady();
      }
    }).ignore();
  }

  /// The health message for a capture equal to the retained frame: whether native needs no resend. A failure counts
  /// as a resend request. A lost reply or a retired run is `null`: the caller discards the old pixels and requests a
  /// fresh frame, reporting a lost reply only after it revalidated the capture.
  Future<bool?> _isLastFrameRecorded(int runId) async {
    try {
      return await _nativeReply(_transport.sendUiUnchanged(), runId);
    } on TimeoutException {
      return null;
    } on OutOfMemoryError {
      rethrow;
    } catch (error, stack) {
      _failures.reportFailure('capture: unchanged health', error, stack);
      return false;
    }
  }

  /// Native's [reply] to a message sent in scheduler run [runId]. Throws [TimeoutException] if it has not come
  /// [_nativeReplyTimeout] later. Once the run is retired it is `null`, also when the reply or its error came just
  /// before but was not used yet; a later reply or error is ignored.
  Future<T?> _nativeReply<T extends Object>(Future<T> reply, int runId) async {
    final wait = RetrecNativeReplyWait<T>(reply, _nativeReplyTimeout);
    _nativeWait = wait;
    try {
      final value = await wait.result;
      return runId == _runId ? value : null;
    } on OutOfMemoryError {
      rethrow;
    } catch (_) {
      if (runId != _runId) return null;
      rethrow;
    } finally {
      if (identical(_nativeWait, wait)) _nativeWait = null;
    }
  }

  /// Same fit as native captures: the display is scaled down to fit 768 x 1024.
  static double _scaleFactor(ui.FlutterView view) {
    final displaySize = view.display.size;
    final hasDisplaySize = displaySize.width > 0 && displaySize.height > 0;
    final size = hasDisplaySize ? displaySize : view.physicalSize;
    return math.max(1, math.max(size.width / targetWidth, size.height / targetHeight));
  }
}
