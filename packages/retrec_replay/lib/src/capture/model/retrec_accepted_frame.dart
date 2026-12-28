import 'dart:typed_data';

import 'retrec_frame_key.dart';

/// The last accepted frame: its key and its read-back pixels.
typedef RetrecAcceptedFrame = ({RetrecFrameKey key, ByteData pixels});
