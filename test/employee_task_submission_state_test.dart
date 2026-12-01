import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:dowell_app/core/services/employee_service.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MemoryPendingTaskStore implements PendingTaskStore {
  final Map<String, PendingTask> values = {};
  bool failReads = false;
  bool failWrites = false;
  bool failClears = false;

  @override
  Future<void> clear(String uid) async {
    if (failClears) throw PendingTaskStorageException('clear', Exception());
    values.remove(uid);
  }

  @override
  Future<PendingTask?> read(String uid) async {
    if (failReads) throw PendingTaskStorageException('read', Exception());
    return values[uid];
  }

  @override
  Future<void> write(String uid, PendingTask pending) async {
    if (failWrites) throw PendingTaskStorageException('write', Exception());
    values[uid] = pending;
  }
}

/// Scripts uploads and callable outcomes, and records what was sent.
class _Harness {
  _Harness({PendingTaskStore? store})
    : store = store ?? MemoryPendingTaskStore();

  final PendingTaskStore store;
  final uploads = <String>[];
  final calls = <Map<String, dynamic>>[];
  var ids = 0;
  Future<String> Function(String path)? upload;
  Future<Map<String, dynamic>> Function()? call;

  EmployeeService service({String? uid = 'employee'}) => EmployeeService(
    pendingStore: store,
    currentUid: () => uid,
    newRequestId: () => 'request_${ids++}',
    uploadEvidence:
        ({
          required uid,
          required requestId,
          required index,
          required filePath,
        }) async {
          uploads.add(filePath);
          final path = 'task_evidence/$uid/$requestId/photo_$index.jpg';
          if (upload != null) return upload!(path);
          return 'https://firebasestorage.googleapis.com/v0/b/bucket/o/'
              '${Uri.encodeComponent(path)}?alt=media&token=t';
        },
    callable: (payload) async {
      calls.add(payload);
      return call == null ? {'taskId': 'task-1'} : call!();
    },
  );

  List<String> get sentIds =>
      calls.map((c) => c['requestId'] as String).toList();
}

Future<String> _submit(
  EmployeeService service, {
  String title = 'Follow-up visit',
  String photo = '/tmp/photo.jpg',
}) => service.submitTask(
  title: title,
  description: 'Inspected the property',
  customerName: 'Customer',
  customerEmail: 'customer@example.com',
  customerPhone: '5551234567',
  amount: 12.5,
  imagePaths: [photo],
);

TaskDraft _draft({String title = 'Follow-up visit'}) => TaskDraft(
  title: title,
  description: 'Inspected the property',
  customerName: 'Customer',
  customerEmail: 'customer@example.com',
  customerPhone: '5551234567',
  amount: 12.5,
  imagePaths: const ['/tmp/photo.jpg'],
);

Matcher _stage(TaskSubmissionStage stage, [String text = '']) =>
    isA<TaskSubmissionException>()
        .having((e) => e.stage, 'stage', stage)
        .having((e) => e.userMessage, 'message', contains(text));

FirebaseFunctionsException _notFound() =>
    FirebaseFunctionsException(code: 'not-found', message: 'NOT FOUND');

void main() {
  group('submitting', () {
    test('success sends uploaded paths and clears the pending task', () async {
      final h = _Harness();

      expect(await _submit(h.service()), 'task-1');

      expect(h.calls.single['requestId'], 'request_0');
      expect(h.calls.single['imagePaths'], [
        'task_evidence/employee/request_0/photo_0.jpg',
      ]);
      expect(await h.service().readPendingTask(), isNull);
    });

    test('a Storage denial stops before the function; task is kept', () async {
      final h = _Harness()
        ..upload = (_) async => throw FirebaseException(
          plugin: 'firebase_storage',
          code: 'unauthorized',
        );

      await expectLater(
        _submit(h.service()),
        throwsA(_stage(TaskSubmissionStage.evidenceUpload, 'not permitted')),
      );

      expect(h.calls, isEmpty);
      final pending = await h.service().readPendingTask();
      expect(pending?.requestId, 'request_0');
      expect(pending?.draft?.title, 'Follow-up visit');
      expect(pending?.imageUrls, isNull);
    });

    test('a missing function is reported; photo URLs are saved', () async {
      final h = _Harness()..call = () async => throw _notFound();

      await expectLater(
        _submit(h.service()),
        throwsA(_stage(TaskSubmissionStage.submission, 'temporarily')),
      );

      expect(h.uploads, hasLength(1));
      final pending = await h.service().readPendingTask();
      expect(pending?.imageUrls, hasLength(1));
    });

    test('a missing session is reported without side effects', () async {
      final h = _Harness();
      await expectLater(
        _submit(h.service(uid: null)),
        throwsA(_stage(TaskSubmissionStage.session, 'sign in')),
      );
      expect(h.uploads, isEmpty);
      expect((h.store as MemoryPendingTaskStore).values, isEmpty);
    });

    test('a response without a task ID is not treated as success', () async {
      final h = _Harness()..call = () async => <String, dynamic>{};
      await expectLater(
        _submit(h.service()),
        throwsA(_stage(TaskSubmissionStage.submission)),
      );
      expect((await h.service().readPendingTask())?.requestId, 'request_0');
    });
  });

  group('retrying the original task', () {
    test('after restart reuses its ID, details and uploaded photos', () async {
      final h = _Harness()..call = () async => throw _notFound();
      await expectLater(
        _submit(h.service()),
        throwsA(isA<TaskSubmissionException>()),
      );
      final firstPayload = Map.of(h.calls.single);

      h.call = null;
      final restarted = h.service();
      expect((await restarted.readPendingTask())?.canRetry, isTrue);
      expect(await restarted.retryPendingTask(), 'task-1');

      expect(h.uploads, hasLength(1), reason: 'photos are not re-uploaded');
      expect(h.calls.last, firstPayload);
      expect(h.ids, 1, reason: 'no new request ID');
      expect(await restarted.readPendingTask(), isNull);
    });

    test(
      're-uploads from the original files if uploads never finished',
      () async {
        final h = _Harness()
          ..upload = (_) async => throw FirebaseException(
            plugin: 'firebase_storage',
            code: 'unauthorized',
          );
        await expectLater(
          _submit(h.service(), photo: '/tmp/original.jpg'),
          throwsA(isA<TaskSubmissionException>()),
        );

        h.upload = null;
        await h.service().retryPendingTask();

        expect(h.uploads, ['/tmp/original.jpg', '/tmp/original.jpg']);
        expect(h.sentIds, ['request_0']);
      },
    );

    test('a missing original photo asks the user to discard', () async {
      final h = _Harness()
        ..upload = (_) async => throw const FileSystemException('gone');
      await expectLater(
        _submit(h.service()),
        throwsA(_stage(TaskSubmissionStage.evidenceUpload, 'Discard')),
      );
      expect(await h.service().readPendingTask(), isNotNull);
    });

    test('reports when there is nothing to retry', () async {
      final h = _Harness();
      await expectLater(
        h.service().retryPendingTask(),
        throwsA(_stage(TaskSubmissionStage.pendingConflict, 'no pending')),
      );
      expect(h.calls, isEmpty);
    });

    test('re-entering the same details resends the stored original', () async {
      final h = _Harness()..call = () async => throw _notFound();
      await expectLater(
        _submit(h.service()),
        throwsA(isA<TaskSubmissionException>()),
      );

      h.call = null;
      await _submit(h.service());
      expect(h.sentIds, ['request_0', 'request_0']);
      expect(h.ids, 1);
    });
  });

  group('a different task while one is pending', () {
    test('is rejected before upload and leaves the record intact', () async {
      final h = _Harness()..call = () async => throw _notFound();
      await expectLater(
        _submit(h.service()),
        throwsA(isA<TaskSubmissionException>()),
      );
      final store = h.store as MemoryPendingTaskStore;
      final before = store.values['employee'];

      await expectLater(
        _submit(h.service(), title: 'A different task'),
        throwsA(
          isA<PendingTaskConflictException>().having(
            (e) => e.pending.draft?.title,
            'pending title',
            'Follow-up visit',
          ),
        ),
      );

      expect(h.uploads, hasLength(1));
      expect(identical(store.values['employee'], before), isTrue);
      expect(h.ids, 1);
    });
  });

  group('discarding', () {
    test(
      'only an explicit discard clears; the new ID comes after it',
      () async {
        final h = _Harness()..call = () async => throw _notFound();
        final service = h.service();
        await expectLater(
          _submit(service),
          throwsA(isA<TaskSubmissionException>()),
        );
        await expectLater(
          _submit(service, title: 'A different task'),
          throwsA(isA<PendingTaskConflictException>()),
        );
        expect(await service.readPendingTask(), isNotNull);
        expect(h.ids, 1, reason: 'no new key before discard');

        await service.discardPendingTask();
        expect(await service.readPendingTask(), isNull);
        expect(h.ids, 1, reason: 'discard alone creates no key');

        h.call = null;
        await _submit(service, title: 'A different task');
        expect(h.sentIds.last, 'request_1');
      },
    );

    test('a failed discard keeps the record and reports it', () async {
      final store = MemoryPendingTaskStore();
      final h = _Harness(store: store)..call = () async => throw _notFound();
      await expectLater(
        _submit(h.service()),
        throwsA(isA<TaskSubmissionException>()),
      );

      store.failClears = true;
      await expectLater(
        h.service().discardPendingTask(),
        throwsA(_stage(TaskSubmissionStage.pendingStorage)),
      );
      expect(store.values['employee'], isNotNull);
    });
  });

  test('a second submission while one is in flight is rejected', () async {
    final h = _Harness();
    final gate = Completer<Map<String, dynamic>>();
    h.call = () => gate.future;
    final service = h.service();

    final first = _submit(service);
    await expectLater(
      _submit(service),
      throwsA(_stage(TaskSubmissionStage.inProgress)),
    );
    await expectLater(
      service.retryPendingTask(),
      throwsA(_stage(TaskSubmissionStage.inProgress)),
    );
    await expectLater(
      service.discardPendingTask(),
      throwsA(_stage(TaskSubmissionStage.inProgress)),
    );

    gate.complete({'taskId': 'task-1'});
    expect(await first, 'task-1');
    expect(h.calls, hasLength(1));
  });

  group('storage failures', () {
    test('an unreadable store blocks sending', () async {
      final h = _Harness(store: MemoryPendingTaskStore()..failReads = true);
      await expectLater(
        _submit(h.service()),
        throwsA(_stage(TaskSubmissionStage.pendingStorage, 'Nothing was sent')),
      );
      expect(h.uploads, isEmpty);
    });

    test('a failed save blocks sending', () async {
      final h = _Harness(store: MemoryPendingTaskStore()..failWrites = true);
      await expectLater(
        _submit(h.service()),
        throwsA(_stage(TaskSubmissionStage.pendingStorage, 'not sent')),
      );
      expect(h.uploads, isEmpty);
      expect(h.calls, isEmpty);
    });
  });

  group('SecurePendingTaskStore', () {
    late Map<String, String> keychain;

    setUp(() {
      keychain = {};
      FlutterSecureStorage.setMockInitialValues(keychain);
      SharedPreferences.setMockInitialValues({});
    });

    test('keeps details in secure storage, not preferences', () async {
      final store = SecurePendingTaskStore();
      final draft = _draft();
      await store.write(
        'employee',
        PendingTask(
          requestId: 'request_0',
          fingerprint: draft.fingerprint,
          draft: draft,
          imageUrls: const ['https://example.com/a'],
        ),
      );

      final read = await store.read('employee');
      expect(read?.draft?.toJson(), draft.toJson());
      expect(read?.draft?.fingerprint, draft.fingerprint);
      expect(read?.imageUrls, ['https://example.com/a']);
      expect(keychain.keys, [SecurePendingTaskStore.secureKey('employee')]);
      expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);

      await store.clear('employee');
      expect(keychain, isEmpty);
    });

    test('a corrupt record is unreadable and can only be discarded', () async {
      keychain[SecurePendingTaskStore.secureKey('employee')] = '{not json';
      final h = _Harness(store: SecurePendingTaskStore());
      final service = h.service();

      expect((await service.readPendingTask())?.isReadable, isFalse);
      await expectLater(
        _submit(service),
        throwsA(isA<PendingTaskConflictException>()),
      );
      await expectLater(
        service.retryPendingTask(),
        throwsA(_stage(TaskSubmissionStage.pendingConflict)),
      );
      await service.discardPendingTask();
      expect(await service.readPendingTask(), isNull);
      expect(h.uploads, isEmpty);
    });

    test('an incomplete saved draft is not filled in', () async {
      keychain[SecurePendingTaskStore.secureKey('employee')] = jsonEncode({
        'version': 2,
        'requestId': 'request_0',
        'fingerprint': 'f',
        'draft': {'title': 'Only a title'},
      });
      final pending = await SecurePendingTaskStore().read('employee');
      expect(pending?.requestId, 'request_0');
      expect(pending?.draft, isNull);
      expect(pending?.canRetry, isFalse);
    });
  });

  group('legacy pending records (request ID and fingerprint only)', () {
    setUp(() {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({
        SecurePendingTaskStore.legacyRequestKey('employee'): 'legacy_request',
        SecurePendingTaskStore.legacyFingerprintKey('employee'):
            _draft().fingerprint,
      });
    });

    test(
      'are shown, cannot be blindly retried, and block other tasks',
      () async {
        final h = _Harness(store: SecurePendingTaskStore());
        final service = h.service();

        final pending = await service.readPendingTask();
        expect(pending?.requestId, 'legacy_request');
        expect(pending?.isReadable, isTrue);
        expect(pending?.canRetry, isFalse);
        await expectLater(
          service.retryPendingTask(),
          throwsA(_stage(TaskSubmissionStage.pendingConflict, 'not available')),
        );
        await expectLater(
          _submit(service, title: 'A different task'),
          throwsA(isA<PendingTaskConflictException>()),
        );
        expect(h.uploads, isEmpty);
        expect(h.ids, 0);
      },
    );

    test('identical details retry under the legacy ID and upgrade', () async {
      final store = SecurePendingTaskStore();
      final h = _Harness(store: store)..call = () async => throw _notFound();

      await expectLater(
        _submit(h.service()),
        throwsA(isA<TaskSubmissionException>()),
      );

      expect(h.sentIds, ['legacy_request']);
      expect(h.ids, 0);
      final upgraded = await store.read('employee');
      expect(upgraded?.draft?.title, 'Follow-up visit');
      expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    });

    test('a confirmed discard removes them', () async {
      final h = _Harness(store: SecurePendingTaskStore());
      await h.service().discardPendingTask();

      expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
      await _submit(h.service(), title: 'A different task');
      expect(h.sentIds, ['request_0']);
    });

    test('a partial legacy record was never sent and is ignored', () async {
      SharedPreferences.setMockInitialValues({
        SecurePendingTaskStore.legacyRequestKey('employee'): 'legacy_request',
      });
      expect(await SecurePendingTaskStore().read('employee'), isNull);
    });
  });
}
