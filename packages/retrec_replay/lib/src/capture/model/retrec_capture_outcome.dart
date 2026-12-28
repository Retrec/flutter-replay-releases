/// Native can confirm an [unchanged] frame with a health message alone. An [invalidated] attempt was dropped
/// deliberately. [privacyDiscarded] distinguishes drops of an image whose masks do not cover what it can show.
/// [failed] means the attempt could not produce a readable capture.
enum RetrecCaptureOutcome { accepted, unchanged, busy, rejected, failed, invalidated, privacyDiscarded }
