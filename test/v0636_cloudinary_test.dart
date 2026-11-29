// v0.6.36 tests — chat media + voice notes move from Firebase
// Storage (blocked on the Spark plan: every upload failed with
// `[firebase_storage/object-not-found]`) to Cloudinary free
// (unsigned upload preset, no API secret in the app).
//
// The HTTP layer is faked ([_FakePost]) — these tests never touch
// the real Cloudinary API. They check: the right endpoint +
// preset per media type, voice notes (.m4a) going up as the
// `video` resource type (Cloudinary treats audio as video),
// success returning the secure_url, failures throwing with the
// status + Cloudinary's own error text, and the MediaService
// seam (offline guard + injected CloudinaryService).
import 'dart:io';

import 'package:apnacircle/core/media_share.dart';
import 'package:apnacircle/models/chat_message.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/cloudinary_service.dart';
import 'package:apnacircle/services/media_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Fake multipart transport: records what the service sent and
/// answers with a canned status + body. No network involved.
class _FakePost {
  Uri? uri;
  Map<String, String>? fields;
  String? fileFieldName;
  String? fileName;
  int calls = 0;

  int statusCode = 200;
  String body =
      '{"secure_url": "https://res.cloudinary.com/b5ckqpar/video/upload/v1/apnacircle/voice_1.m4a"}';

  Future<({int statusCode, String body})> call({
    required Uri uri,
    required Map<String, String> fields,
    required File file,
    required String fileFieldName,
    required String fileName,
  }) async {
    calls++;
    this.uri = uri;
    this.fields = Map.of(fields);
    this.fileFieldName = fileFieldName;
    this.fileName = fileName;
    return (statusCode: statusCode, body: body);
  }
}

/// SyncService that looks online + signed in, without Firebase.
class _FakeSync0636 extends SyncService {
  _FakeSync0636() : super(AuthService());

  @override
  bool get isAvailable => true;

  @override
  String? get uid => 'u1';
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('apnacircle_v0636_');
  });

  tearDown(() {
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  File makeFile(String name, [List<int> bytes = const [1, 2, 3]]) {
    final f = File('${tempDir.path}/$name');
    f.writeAsBytesSync(bytes);
    return f;
  }

  group('Cloudinary resource types (v0.6.36)', () {
    test('photo -> image, video -> video, audio -> video, document -> raw',
        () {
      expect(CloudinaryService.resourceTypeFor(MediaType.photo), 'image');
      expect(CloudinaryService.resourceTypeFor(MediaType.video), 'video');
      // Audio uploads as `video` — Cloudinary treats audio as the
      // video resource type (Upload API docs: "Use the video
      // resource type for all video assets as well as for audio
      // files, such as .mp3").
      expect(CloudinaryService.resourceTypeFor(MediaType.audio), 'video');
      expect(
        CloudinaryService.resourceTypeFor(MediaType.document),
        'raw',
      );
    });

    test('upload endpoint carries cloud name + resource type in the path',
        () {
      expect(
        CloudinaryService.uploadUriFor(MediaType.photo).toString(),
        'https://api.cloudinary.com/v1_1/b5ckqpar/image/upload',
      );
      expect(
        CloudinaryService.uploadUriFor(MediaType.audio).toString(),
        'https://api.cloudinary.com/v1_1/b5ckqpar/video/upload',
      );
      expect(
        CloudinaryService.uploadUriFor(MediaType.document).toString(),
        'https://api.cloudinary.com/v1_1/b5ckqpar/raw/upload',
      );
    });

    test('cloud name + preset are the live free account', () {
      expect(cloudinaryCloudName, 'b5ckqpar');
      expect(cloudinaryUploadPreset, 'apnacircle_chat');
      expect(cloudinaryAssetFolder, 'apnacircle');
    });
  });

  group('CloudinaryService.uploadFile (fake transport)', () {
    test('photo success returns the secure_url, preset sent', () async {
      final fake = _FakePost()
        ..body =
            '{"secure_url": "https://res.cloudinary.com/b5ckqpar/image/upload/v1/apnacircle/pic.jpg"}';
      final svc = CloudinaryService(post: fake.call);
      final url = await svc.uploadFile(
        file: makeFile('pic.jpg'),
        type: MediaType.photo,
        fileName: 'pic.jpg',
      );
      expect(
        url,
        'https://res.cloudinary.com/b5ckqpar/image/upload/v1/apnacircle/pic.jpg',
      );
      expect(fake.calls, 1);
      expect(fake.uri.toString(),
          'https://api.cloudinary.com/v1_1/b5ckqpar/image/upload');
      expect(fake.fields, {'upload_preset': 'apnacircle_chat'});
      expect(fake.fileFieldName, 'file');
      expect(fake.fileName, 'pic.jpg');
    });

    test('voice note (.m4a) uploads as video and returns its URL',
        () async {
      final fake = _FakePost();
      final svc = CloudinaryService(post: fake.call);
      final url = await svc.uploadFile(
        file: makeFile('voice_123.m4a'),
        type: MediaType.audio,
        fileName: 'voice_123.m4a',
      );
      expect(
        url,
        'https://res.cloudinary.com/b5ckqpar/video/upload/v1/apnacircle/voice_1.m4a',
      );
      // The key assertion: audio goes to the VIDEO endpoint, not
      // image/raw — that is the only resource_type Cloudinary
      // accepts for an audio file.
      expect(fake.uri.toString(),
          'https://api.cloudinary.com/v1_1/b5ckqpar/video/upload');
      expect(fake.fields, {'upload_preset': 'apnacircle_chat'});
    });

    test('document uploads as raw', () async {
      final fake = _FakePost()
        ..body =
            '{"secure_url": "https://res.cloudinary.com/b5ckqpar/raw/upload/v1/apnacircle/doc.pdf"}';
      final svc = CloudinaryService(post: fake.call);
      final url = await svc.uploadFile(
        file: makeFile('doc.pdf'),
        type: MediaType.document,
        fileName: 'doc.pdf',
      );
      expect(
        url,
        'https://res.cloudinary.com/b5ckqpar/raw/upload/v1/apnacircle/doc.pdf',
      );
      expect(fake.uri.toString(),
          'https://api.cloudinary.com/v1_1/b5ckqpar/raw/upload');
    });

    test('400 with a Cloudinary error throws status + message', () async {
      final fake = _FakePost()
        ..statusCode = 400
        ..body = '{"error": {"message": "Invalid upload preset"}}';
      final svc = CloudinaryService(post: fake.call);
      expect(
        () => svc.uploadFile(
          file: makeFile('pic.jpg'),
          type: MediaType.photo,
        ),
        throwsA(
          isA<CloudinaryUploadException>().having(
            (e) => e.message,
            'message',
            allOf(contains('400'), contains('Invalid upload preset')),
          ),
        ),
      );
    });

    test('non-JSON error body still throws with the status', () async {
      final fake = _FakePost()
        ..statusCode = 502
        ..body = '<html>Bad Gateway</html>';
      final svc = CloudinaryService(post: fake.call);
      expect(
        () => svc.uploadFile(
          file: makeFile('pic.jpg'),
          type: MediaType.photo,
        ),
        throwsA(
          isA<CloudinaryUploadException>().having(
            (e) => e.message,
            'message',
            contains('502'),
          ),
        ),
      );
    });

    test('200 without a secure_url throws', () async {
      final fake = _FakePost()..body = '{"public_id": "apnacircle/pic"}';
      final svc = CloudinaryService(post: fake.call);
      expect(
        () => svc.uploadFile(
          file: makeFile('pic.jpg'),
          type: MediaType.photo,
        ),
        throwsA(isA<CloudinaryUploadException>()),
      );
    });
  });

  group('MediaService over Cloudinary (v0.6.36)', () {
    test('uploadMedia returns the secure_url when online', () async {
      final fake = _FakePost()
        ..body =
            '{"secure_url": "https://res.cloudinary.com/b5ckqpar/image/upload/v1/apnacircle/pic.jpg"}';
      final media = MediaService(
        _FakeSync0636(),
        cloudinary: CloudinaryService(post: fake.call),
      );
      final (url, error) = await media.uploadMedia(
        file: makeFile('pic.jpg'),
        type: MediaType.photo,
        fileName: 'pic.jpg',
      );
      expect(error, isNull);
      expect(
        url,
        'https://res.cloudinary.com/b5ckqpar/image/upload/v1/apnacircle/pic.jpg',
      );
      expect(fake.calls, 1);
    });

    test('uploadMedia surfaces the Cloudinary error, no URL', () async {
      final fake = _FakePost()
        ..statusCode = 400
        ..body = '{"error": {"message": "Invalid upload preset"}}';
      final media = MediaService(
        _FakeSync0636(),
        cloudinary: CloudinaryService(post: fake.call),
      );
      final (url, error) = await media.uploadMedia(
        file: makeFile('voice_1.m4a'),
        type: MediaType.audio,
        fileName: 'voice_1.m4a',
      );
      expect(url, isNull);
      expect(error, contains('Invalid upload preset'));
      // Voice notes rely on this: a failed send returns to
      // review with the recording kept (VoiceSendFlow), so the
      // error must come back as a string, not a throw.
      expect(error, contains('Upload failed'));
    });

    test('uploadMedia refuses offline without touching the network',
        () async {
      final fake = _FakePost();
      final media = MediaService(
        SyncService(AuthService()),
        cloudinary: CloudinaryService(post: fake.call),
      );
      final (url, error) = await media.uploadMedia(
        file: makeFile('pic.jpg'),
        type: MediaType.photo,
        fileName: 'pic.jpg',
      );
      expect(url, isNull);
      expect(error, contains('No internet'));
      expect(fake.calls, 0);
    });

    test('pruneExpiredMedia is a no-op on Cloudinary free (returns 0)',
        () async {
      final media = MediaService(_FakeSync0636());
      expect(
        await media.pruneExpiredMedia(circleId: 'c1', memberIds: const []),
        0,
      );
    });
  });

  group('ChatMessage, Cloudinary-hosted (v0.6.36)', () {
    test('round-trip keeps the URL with a null storagePath', () {
      final now = DateTime.now();
      final m = ChatMessage(
        id: 'm1',
        senderId: 'u1',
        senderName: 'Mujahid',
        text: 'voice_1.m4a',
        at: now,
        mediaType: MediaType.audio,
        mediaUrl:
            'https://res.cloudinary.com/b5ckqpar/video/upload/v1/apnacircle/voice_1.m4a',
        storagePath: null,
        fileName: 'voice_1.m4a',
        fileSize: 43210,
        mediaUploadedAtMs: now.millisecondsSinceEpoch,
      );
      expect(m.hasMedia, isTrue);
      final back = ChatMessage.fromJson(m.toJson(), id: 'm1');
      expect(back.mediaUrl, m.mediaUrl);
      expect(back.storagePath, isNull);
      expect(back.mediaType, MediaType.audio);
      expect(back.hasMedia, isTrue);
    });
  });
}
