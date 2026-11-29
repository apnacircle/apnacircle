// Voice messages (v0.6.29) — WhatsApp-style hold-to-record.
//
// A voice message is an audio media message: the recording is an
// .m4a file (AAC), uploaded through the same media pipeline as a
// photo or video (MediaService.uploadMedia) and shown with the same
// message row. v0.6.36: uploads go to Cloudinary (unsigned,
// audio as the `video` resource type — see CloudinaryService),
// so a voice note now reaches the other phone. Recording itself
// works offline; the send fails with the plain upload error
// until the network is back, and the recording is kept for retry
// (VoiceSendFlow).

/// Voice recordings are saved as `voice_<epoch-ms>.m4a`.
String voiceMessageFileName(int nowMs) => 'voice_$nowMs.m4a';

/// Recordings shorter than this are accidental taps, not messages
/// — discard them instead of sending a 0-second voice note.
const int minVoiceMessageMs = 1000;

/// True when the recording is too short to send.
bool isVoiceMessageTooShort({required int durationMs}) =>
    durationMs < minVoiceMessageMs;
