import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../core/media_share.dart';

/// Cloudinary (v0.6.36) — the file host for chat media + voice
/// notes. Firebase Storage can never be enabled on the Spark plan,
/// so every Storage upload failed with
/// `[firebase_storage/object-not-found]`; uploads now go to the
/// free Cloudinary account instead.
///
/// Account (created 29 Nov 2026, email-verified, Free plan $0):
///   cloud name `b5ckqpar`, unsigned upload preset
///   `apnacircle_chat`, asset folder `apnacircle` (set on the
///   preset).
///
/// UNSIGNED uploads only — no API key and no API secret anywhere
/// in the app. The only thing the app sends is the preset name +
/// the file, to
///   https://api.cloudinary.com/v1_1/b5ckqpar/<resource_type>/upload
/// and Cloudinary answers with the file's `secure_url`, which is
/// what the chat message stores (and what the other phone plays /
/// downloads from — a plain HTTPS URL, no auth needed).
///
/// resource_type (REST API: it is part of the URL path, not a
/// form field):
/// * photo → `image`
/// * video → `video`
/// * audio (incl. voice notes, .m4a AAC) → `video` — Cloudinary
///   treats audio as the video resource type ("Use the video
///   resource type for all video assets as well as for audio
///   files, such as .mp3" — Cloudinary Upload API docs). The
///   delivery URL then streams/plays in the chat's audio player.
/// * document (PDF etc.) → `raw`
///
/// Honest limit: Cloudinary free has NO server-side auto-delete,
/// and deleting an asset needs the API secret, which must never
/// live in the app — so uploaded files stay on Cloudinary until
/// someone deletes them by hand in the Cloudinary console. The
/// old 24-hour / all-downloaded server removal (v0.6.23) cannot
/// run here; see [MediaService.pruneExpiredMedia].
const String cloudinaryCloudName = 'b5ckqpar';
const String cloudinaryUploadPreset = 'apnacircle_chat';
const String cloudinaryAssetFolder = 'apnacircle';

/// One multipart POST. Returns (HTTP status code, response body
/// as text). The default implementation uses dart:io [HttpClient]
/// (no new package dependency); tests inject a fake and never
/// touch the network.
typedef CloudinaryMultipartPost = Future<({int statusCode, String body})>
    Function({
  required Uri uri,
  required Map<String, String> fields,
  required File file,
  required String fileFieldName,
  required String fileName,
});

/// A failed upload: network error, non-2xx status, or a success
/// response without a file URL. [message] carries the HTTP status
/// + Cloudinary's own error text, so the caller can show it and
/// (voice notes) offer a retry.
class CloudinaryUploadException implements Exception {
  CloudinaryUploadException(this.message);

  final String message;

  @override
  String toString() => 'CloudinaryUploadException: $message';
}

class CloudinaryService {
  CloudinaryService({CloudinaryMultipartPost? post})
      : _post = post ?? _httpClientPost;

  final CloudinaryMultipartPost _post;

  /// The Cloudinary resource_type for a chat media type.
  static String resourceTypeFor(MediaType type) {
    switch (type) {
      case MediaType.photo:
        return 'image';
      case MediaType.video:
      case MediaType.audio:
        // Audio uploads as `video` — see the file doc comment.
        return 'video';
      case MediaType.document:
        return 'raw';
    }
  }

  /// The unsigned-upload endpoint for a media type.
  static Uri uploadUriFor(MediaType type) => Uri.parse(
        'https://api.cloudinary.com/v1_1/$cloudinaryCloudName/${resourceTypeFor(type)}/upload',
      );

  /// Upload [file] and return its `secure_url`. Throws
  /// [CloudinaryUploadException] on any failure.
  Future<String> uploadFile({
    required File file,
    required MediaType type,
    String? fileName,
  }) async {
    final uri = uploadUriFor(type);
    final name = fileName ?? file.path.split('/').last;
    final (statusCode: status, body: body) = await _post(
      uri: uri,
      fields: const {'upload_preset': cloudinaryUploadPreset},
      file: file,
      fileFieldName: 'file',
      fileName: name,
    );
    Map<String, dynamic>? json;
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) json = decoded;
    } catch (_) {
      // A non-JSON body (proxy error page, empty body) — the
      // status below still names the failure.
    }
    if (status < 200 || status >= 300) {
      final detail = json?['error'] is Map
          ? (json!['error'] as Map)['message']?.toString()
          : null;
      throw CloudinaryUploadException(
        'HTTP $status${detail == null ? '' : ': $detail'}',
      );
    }
    final url = json?['secure_url'] as String?;
    if (url == null || url.isEmpty) {
      throw CloudinaryUploadException(
        'HTTP $status: Cloudinary answered without a file URL.',
      );
    }
    return url;
  }
}

/// Default transport: one multipart/form-data POST over
/// dart:io [HttpClient]. The file is streamed (never loaded
/// whole into memory), so a 100 MB video does not blow the heap.
Future<({int statusCode, String body})> _httpClientPost({
  required Uri uri,
  required Map<String, String> fields,
  required File file,
  required String fileFieldName,
  required String fileName,
}) async {
  final boundary =
      'apnacircle-${DateTime.now().millisecondsSinceEpoch}-${Random().nextInt(1 << 32)}';
  final client = HttpClient();
  try {
    final request = await client.postUrl(uri);
    request.headers.set(
      HttpHeaders.contentTypeHeader,
      'multipart/form-data; boundary=$boundary',
    );
    for (final entry in fields.entries) {
      request.add(utf8.encode(
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="${entry.key}"\r\n\r\n'
        '${entry.value}\r\n',
      ));
    }
    request.add(utf8.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="$fileFieldName"; '
      'filename="$fileName"\r\n'
      'Content-Type: ${_contentTypeFor(fileName)}\r\n\r\n',
    ));
    await request.addStream(file.openRead());
    request.add(utf8.encode('\r\n--$boundary--\r\n'));
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    return (statusCode: response.statusCode, body: body);
  } finally {
    client.close();
  }
}

/// Best-effort Content-Type for the uploaded file name.
/// Cloudinary sniffs the content anyway; this only helps the
/// receiving end name the part correctly.
String _contentTypeFor(String fileName) {
  final lower = fileName.toLowerCase();
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
    return 'image/jpeg';
  }
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.mp4')) return 'video/mp4';
  if (lower.endsWith('.mov')) return 'video/quicktime';
  if (lower.endsWith('.m4a')) return 'audio/mp4';
  if (lower.endsWith('.mp3')) return 'audio/mpeg';
  if (lower.endsWith('.aac')) return 'audio/aac';
  if (lower.endsWith('.opus')) return 'audio/opus';
  if (lower.endsWith('.wav')) return 'audio/wav';
  if (lower.endsWith('.pdf')) return 'application/pdf';
  return 'application/octet-stream';
}
