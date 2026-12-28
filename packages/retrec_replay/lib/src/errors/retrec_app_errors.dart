import 'package:flutter/foundation.dart';

/// Hands an app callback's failure to the app's error handling. A throwing `FlutterError.onError` is the app's too: it
/// must not stop the SDK's work or be reported as an SDK failure.
///
/// A failure that the handler itself causes is not handed to it again: one that records each error with a state that
/// cannot be encoded would be called without end.
void presentAppError(FlutterErrorDetails details) {
  if (_isPresenting) return;
  _isPresenting = true;
  try {
    FlutterError.reportError(details);
  } catch (_) {
    // The app's error handler failed.
  } finally {
    _isPresenting = false;
  }
}

bool _isPresenting = false;
