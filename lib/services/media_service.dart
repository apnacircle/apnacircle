import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_compress/video_compress.dart';

import '../core/media_share.dart';
import '../l10n/strings.dart';
import '../models/chat_message.dart';
import 'cloudinary_service.dart';
import 'sync_service.dart';

/// Media sharing (v0.6.23) — pick, compress, upload, download,
/// prune. The server parts live in [SyncService] (chat nodes);
/// this owns the file parts (pickers, compression, Cloudinary,
/// the phone's gallery / share sheet).
///
/// Flow: pick → compress → upload to Cloudinary → send the chat
/// message with the secure URL (SyncService.sendMediaMessage).
/// Download: plain HTTPS GET of the URL → temp file → gallery
/// (photo/video) or the share sheet (audio/document — the user
/// picks where it goes) → mark downloaded.
///
/// v0.6.36: Firebase Storage is GONE from this file. Storage can
/// never be enabled on the Spark plan, so every upload failed
/// with `[firebase_storage/object-not-found]`. Uploads now go to
/// the free Cloudinary account ([CloudinaryService], unsigned,
/// no secret in the app). Cloudinary free has no server-side
/// delete from the app, so files stay on Cloudinary until
/// deleted by hand in the Cloudinary console — the old "delete
/// when every member downloaded / after 24 h" server removal
/// cannot run here (see [pruneExpiredMedia]).
class MediaService {
  MediaService(this.sync, {CloudinaryService? cloudinary})
      : _cloudinary = cloudinary ?? CloudinaryService();

  final SyncService sync;
  final CloudinaryService _cloudinary;

  /// LEGACY Storage path for a file: circles/{circle}/media/
  /// {sender}/{messageId}/{fileName}. Kept ONLY so old chat
  /// messages (which still carry a storagePath) keep parsing
  /// and so the v0.6.23 unit test stays true — new uploads
  /// (v0.6.36, Cloudinary) have NO storagePath at all, and
  /// nothing in the app uploads to this path any more.
  static String storagePath({
    required String circleId,
    required String senderUid,
    required String messageId,
    required String fileName,
  }) =>
      'circles/$circleId/media/$senderUid/$messageId/$fileName';

  /// Pick a file and compress it. Returns (file, error): the file
  /// is null when the user cancelled (error is then null too) or
  /// when something failed (error names it). Photos are shrunk
  /// to 1280 px / quality 80; videos are re-encoded to medium
  /// quality; audio and documents go as-is. Files over 100 MB
  /// are refused before upload.
  Future<(File?, String?)> pickAndCompress(
    MediaType type, {
    bool fromCamera = false,
    bool isUrdu = false,
  }) async {
    try {
      File? picked;
      switch (type) {
        case MediaType.photo:
          final x = await ImagePicker().pickImage(
            source: fromCamera ? ImageSource.camera : ImageSource.gallery,
          );
          if (x == null) return (null, null);
          picked = File(x.path);
          final dir = await getTemporaryDirectory();
          final target =
              '${dir.path}/compressed_${DateTime.now().millisecondsSinceEpoch}.jpg';
          final compressed = await FlutterImageCompress.compressAndGetFile(
            picked.path,
            target,
            minWidth: photoMaxDimension,
            minHeight: photoMaxDimension,
            quality: photoQuality,
          );
          picked = compressed == null ? picked : File(compressed.path);
        case MediaType.video:
          final x = await ImagePicker().pickVideo(
            source: fromCamera ? ImageSource.camera : ImageSource.gallery,
          );
          if (x == null) return (null, null);
          final info = await VideoCompress.compressVideo(
            x.path,
            quality: VideoQuality.MediumQuality,
          );
          picked = info?.file;
          if (picked == null) {
            return (null, tr(isUrdu, 'svc_mediaVideoCompressFailed'));
          }
        case MediaType.audio:
          final r = await FilePicker.pickFiles(
            type: FileType.audio,
            allowMultiple: false,
          );
          final p = r?.files.single.path;
          if (p == null) return (null, null);
          picked = File(p);
        case MediaType.document:
          final r = await FilePicker.pickFiles(
            type: FileType.any,
            allowMultiple: false,
          );
          final p = r?.files.single.path;
          if (p == null) return (null, null);
          picked = File(p);
      }
      final size = await picked.length();
      if (size > maxMediaBytes) {
        return (null, tr(isUrdu, 'svc_mediaFileTooLarge'));
      }
      return (picked, null);
    } catch (e) {
      return (null, trf(isUrdu, 'svc_mediaFileNotFound', {'e': e.toString()}));
    }
  }

  /// Upload [file] to Cloudinary (unsigned, [CloudinaryService]).
  /// Returns (secureUrl, error). The caller writes the chat
  /// message afterwards with the URL; the message carries NO
  /// storagePath any more (null = Cloudinary-hosted, permanent —
  /// see [downloadMedia] and [pruneExpiredMedia]).
  Future<(String?, String?)> uploadMedia({
    required File file,
    required MediaType type,
    required String fileName,
    bool isUrdu = false,
  }) async {
    if (!sync.isAvailable || sync.uid == null) {
      return (null, tr(isUrdu, 'svc_mediaNoInternetSend'));
    }
    try {
      final url = await _cloudinary.uploadFile(
        file: file,
        type: type,
        fileName: fileName,
      );
      return (url, null);
    } on CloudinaryUploadException catch (e) {
      return (null, trf(isUrdu, 'svc_mediaUploadFailed', {'e': e.message}));
    } catch (e) {
      return (null, trf(isUrdu, 'svc_mediaUploadFailed', {'e': e.toString()}));
    }
  }

  /// Download a shared file to THIS phone and record the
  /// download. Returns (true, message) on success. Photos and
  /// videos go straight into the gallery; audio and documents
  /// open the share sheet, so the user picks where they go
  /// (Files / Downloads) — a cancelled share is NOT counted as
  /// a download. After a successful download the file is marked
  /// downloaded. There is NO server delete any more: on
  /// Cloudinary free the file cannot be deleted from the app
  /// (needs the API secret), so it stays until deleted by hand
  /// in the Cloudinary console — the UI derives "removed" only
  /// for legacy Storage messages (see the chat screen).
  Future<(bool, String)> downloadMedia({
    required ChatMessage m,
    required List<String> memberIds,
    bool isUrdu = false,
  }) async {
    final circleId = sync.activeCircleId;
    final url = m.mediaUrl;
    if (!sync.isAvailable || circleId == null || url == null) {
      return (false, tr(isUrdu, 'svc_mediaNoInternetDownload'));
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final uploadedAt = m.mediaUploadedAtMs ?? m.atMs;
    // The 24-hour server expiry only ever applied to files on
    // Firebase Storage (legacy messages, which still carry a
    // storagePath). A Cloudinary file is permanent — its URL
    // still works after 24 hours, so refusing the download
    // would be a lie.
    if (m.storagePath != null &&
        isMediaExpired(uploadedAtMs: uploadedAt, nowMs: nowMs)) {
      return (false, tr(isUrdu, 'svc_mediaExpired24h'));
    }
    try {
      final dir = await getTemporaryDirectory();
      final local = File(
        '${dir.path}/apnacircle_${m.id}_${m.fileName ?? 'file'}',
      );
      await _downloadUrlToFile(url, local);
      final type = m.mediaType ?? MediaType.document;
      if (type == MediaType.photo) {
        await Gal.putImage(local.path);
      } else if (type == MediaType.video) {
        await Gal.putVideo(local.path);
      } else {
        final result = await SharePlus.instance.share(
          ShareParams(
            files: [XFile(local.path)],
            text: m.fileName ?? tr(isUrdu, 'svc_mediaShareFallback'),
          ),
        );
        if (result.status != ShareResultStatus.success) {
          return (false, tr(isUrdu, 'svc_mediaSaveCancelled'));
        }
      }
      await sync.markMediaDownloaded(circleId, m.id);
      final savedWhere = type == MediaType.photo || type == MediaType.video
          ? tr(isUrdu, 'svc_mediaSavedGallery')
          : tr(isUrdu, 'svc_mediaSaved');
      return (true, savedWhere);
    } catch (e) {
      return (false, trf(isUrdu, 'svc_mediaDownloadFailed', {'e': e.toString()}));
    }
  }

  /// Plain HTTPS GET of [url] into [target], streamed (never
  /// loaded whole into memory). Throws on a non-2xx status.
  Future<void> _downloadUrlToFile(String url, File target) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException(
          'HTTP ${response.statusCode}',
          uri: Uri.parse(url),
        );
      }
      final sink = target.openWrite();
      try {
        await sink.addStream(response);
      } finally {
        await sink.close();
      }
    } finally {
      client.close();
    }
  }

  /// Delete expired / fully-downloaded media files from the
  /// server — v0.6.36: there is nothing to delete any more.
  /// On Cloudinary free, files can only be deleted with the API
  /// secret, which must never live in the app, so uploaded files
  /// stay on Cloudinary until deleted by hand in the Cloudinary
  /// console (see README v0.6.36). The chat messages themselves
  /// still vanish after the 1-week chat rule. Kept (returning 0)
  /// so the chat screen's call site does not change.
  Future<int> pruneExpiredMedia({
    required String circleId,
    required List<String> memberIds,
  }) async {
    return 0;
  }
}
