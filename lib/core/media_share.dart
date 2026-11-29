import '../l10n/strings.dart';

/// Media sharing (v0.6.23) — photo / video / audio / document in
/// the family chat, with the user's own storage rules:
///
/// 1. COMPRESS FIRST: a photo is shrunk before upload (max 1280 px,
///    quality 80 — usually 60–80% smaller, and it still looks the
///    same); a video is re-encoded to medium quality (much smaller);
///    a document is sent as-is (a PDF barely shrinks).
/// 2. DOWNLOAD = the file leaves the server — v0.6.36: this rule
///    only ever applied to Firebase Storage. On Cloudinary free
///    there is no server-side delete from the app (it needs the
///    API secret, which must never live in the app), so a
///    Cloudinary file stays until deleted by hand in the
///    Cloudinary console — however many members downloaded it.
/// 3. 24-HOUR RULE: v0.6.36: same — it only ever applied to
///    Storage files. A Cloudinary file's URL keeps working after
///    24 hours; the chat message itself still follows the 1-week
///    chat rule. The pure helpers below ([isMediaExpired],
///    [allMembersDownloaded], [shouldDeleteMediaFromServer]) are
///    kept for legacy Storage-hosted messages (storagePath !=
///    null) and their unit tests.
///
/// Honest limits, told to the user: a Cloudinary file DOES sit
/// on the server until someone deletes it by hand in the
/// Cloudinary console — the storage is not auto-cleaned. The
/// chat message itself vanishes after the 1-week chat rule.

enum MediaType {
  photo,
  video,
  audio,
  document;

  static MediaType? fromName(String? name) {
    for (final t in MediaType.values) {
      if (t.name == name) return t;
    }
    return null;
  }
}

/// A shared file lives on the server for at most 24 hours.
const int mediaRetentionHours = 24;
const int mediaRetentionMs = mediaRetentionHours * 60 * 60 * 1000;

/// Photo compression target (flutter_image_compress): longest side
/// 1280 px, JPEG quality 80. A phone photo (4032 px, ~4 MB) lands
/// around 300–600 KB — the 60–80% saving the user was promised.
const int photoMaxDimension = 1280;
const int photoQuality = 80;

/// A file larger than this is refused before upload (100 MB).
/// A video that big would take forever on a Pakistani mobile
/// connection, and the free Storage tier is only 5 GB for the
/// whole app.
const int maxMediaBytes = 100 * 1024 * 1024;

int mediaExpiresAtMs(int uploadedAtMs) => uploadedAtMs + mediaRetentionMs;

/// True when the 24 hours are up — the server file must go
/// (the chat message itself stays until the 1-week chat rule).
bool isMediaExpired({required int uploadedAtMs, required int nowMs}) =>
    nowMs >= mediaExpiresAtMs(uploadedAtMs);

/// True when every member EXCEPT the sender has downloaded the
/// file (recorded in downloadedBy, uid → ms). The sender never
/// needs to "download" their own file.
bool allMembersDownloaded({
  required Map<String, int> downloadedBy,
  required List<String> memberIds,
  required String senderId,
}) {
  for (final id in memberIds) {
    if (id == senderId) continue;
    if (!downloadedBy.containsKey(id)) return false;
  }
  return true;
}

/// True when the server file must be deleted: the 24 hours are
/// up, or every member already has it on their own phone.
bool shouldDeleteMediaFromServer({
  required int uploadedAtMs,
  required int nowMs,
  required Map<String, int> downloadedBy,
  required List<String> memberIds,
  required String senderId,
}) =>
    isMediaExpired(uploadedAtMs: uploadedAtMs, nowMs: nowMs) ||
    allMembersDownloaded(
      downloadedBy: downloadedBy,
      memberIds: memberIds,
      senderId: senderId,
    );

/// Localized media-type label (v0.6.32). Pass isUrdu: true for
/// the Urdu-script label; default English, as before.
String mediaTypeLabel(MediaType type, {bool isUrdu = false}) {
  switch (type) {
    case MediaType.photo:
      return tr(isUrdu, 'core_mediaPhoto');
    case MediaType.video:
      return tr(isUrdu, 'core_mediaVideo');
    case MediaType.audio:
      return tr(isUrdu, 'core_mediaAudio');
    case MediaType.document:
      return tr(isUrdu, 'core_mediaDocument');
  }
}

/// "2.4 MB" / "850 KB" / "300 B" — for the message row.
String formatMediaSize(int bytes) {
  if (bytes >= 1024 * 1024) {
    final mb = bytes / (1024 * 1024);
    return '${mb.toStringAsFixed(mb >= 10 ? 0 : 1)} MB';
  }
  if (bytes >= 1024) {
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }
  return '$bytes B';
}
