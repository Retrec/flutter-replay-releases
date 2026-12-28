import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../state/retrec_state.dart';
import 'retrec_diagnostic_stack.dart';
import 'retrec_error_throttle.dart';
import 'store/retrec_error_reporter_store.dart';

/// Records uncaught Flutter framework and platform-dispatcher errors as Retrec events. `Retrec.init` installs it.
///
/// Dart errors do not crash the process, so the native crash reporting does not see them. Previous handlers keep
/// running; a handler assigned later without chaining replaces Retrec's.
///
/// The same error (type, library, handler and stack) is recorded at most once per [RetrecErrorThrottle.interval],
/// with the number of repeats left out before it.
///
/// Errors that Retrec's packages caught in app callbacks and present themselves are not recorded: they are handled, and
/// their stack can be app-supplied text.
abstract final class RetrecErrorReporter {
  /// Event id of recorded errors.
  static const String eventId = 'FlutterError';
  static const int maxStackLines = 40;
  static final _libraryName = RegExp(r'^[\w.-]{1,80}(?: (?:library|framework|dispatcher|resource service))?$');

  /// Installs the handlers once per isolate. Recorded errors hold the type, library and stack frames, never the message:
  /// it can carry user data, and the Android SDK leaves it out too.
  static void install({
    required bool Function() isRecordingStopped,
    required void Function(String eventId, RetrecState state) addEvent,
  }) {
    if (RetrecErrorReporterStore.isInstalled) return;
    RetrecErrorReporterStore.isInstalled = true;
    final previousFlutterHandler = RetrecErrorReporterStore.previousFlutterHandler = FlutterError.onError;
    FlutterError.onError = RetrecErrorReporterStore.flutterHandler = (FlutterErrorDetails details) {
      if (!_isPresentedByRetrec(details)) {
        _record(
          details.exception,
          details.stack,
          details.library,
          isFatal: false,
          isRecordingStopped: isRecordingStopped,
          addEvent: addEvent,
        );
      }
      previousFlutterHandler?.call(details);
    };
    final dispatcher = ui.PlatformDispatcher.instance;
    final previousDispatcherHandler = RetrecErrorReporterStore.previousDispatcherHandler = dispatcher.onError;
    dispatcher.onError = RetrecErrorReporterStore.dispatcherHandler = (Object error, StackTrace stack) {
      _record(
        error,
        stack,
        'platform dispatcher',
        isFatal: true,
        isRecordingStopped: isRecordingStopped,
        addEvent: addEvent,
      );
      return previousDispatcherHandler?.call(error, stack) ?? false;
    };
  }

  /// An error from before the session must not keep the same one out of it.
  static void onRecordingStarted() => RetrecErrorReporterStore.throttle = RetrecErrorThrottle();

  /// Restores the handlers that Retrec still owns and allows another install, for `RetrecRuntime.debugReset`.
  static void debugReset() => RetrecErrorReporterStore.reset();

  static bool _isPresentedByRetrec(FlutterErrorDetails details) =>
      details.library?.startsWith('retrec_replay') ?? false;

  /// Never throws: a failure here must not keep the previous handlers from running.
  static void _record(
    Object error,
    StackTrace? stack,
    String? library, {
    required bool isFatal,
    required bool Function() isRecordingStopped,
    required void Function(String eventId, RetrecState state) addEvent,
  }) {
    try {
      if (isRecordingStopped()) return;
      final type = error.runtimeType.toString();
      final recordedLibrary = library != null && _libraryName.hasMatch(library) ? library : null;
      final frames = diagnosticFrames(stack, maxStackLines)?.toList(growable: false);
      final key = <Object?>[type, recordedLibrary, isFatal, ...?frames].join('\n');
      final skippedRepeats = RetrecErrorReporterStore.throttle.take(key);
      if (skippedRepeats == null) return;
      final state = RetrecJsonState(<String, Object?>{
        'type': type,
        'library': recordedLibrary,
        'uncaught': isFatal,
        'stack': frames,
        'skippedRepeats': skippedRepeats,
      });
      addEvent(eventId, state);
    } catch (_) {
      // A throwing toString() of the app's stack, for example.
    }
  }
}
