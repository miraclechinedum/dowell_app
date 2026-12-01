import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:dowell_app/core/services/employee_service.dart';
import 'package:dowell_app/core/widgets/form_text_field.dart';
import 'package:dowell_app/features/dashboard/screens/employee/employee_submit_task_screen.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

class _MemoryPendingTaskStore implements PendingTaskStore {
  final Map<String, PendingTask> values = {};

  @override
  Future<void> clear(String uid) async => values.remove(uid);

  @override
  Future<PendingTask?> read(String uid) async => values[uid];

  @override
  Future<void> write(String uid, PendingTask pending) async =>
      values[uid] = pending;
}

class _FakePicker extends ImagePicker {
  @override
  Future<List<XFile>> pickMultiImage({
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    int? limit,
    bool requestFullMetadata = true,
  }) async => [XFile('/tmp/evidence.jpg')];
}

class _Harness {
  final store = _MemoryPendingTaskStore();
  final uploads = <String>[];
  var ids = 0;
  final calls = <Map<String, dynamic>>[];
  Future<String> Function()? upload;
  Future<Map<String, dynamic>> Function()? call;

  EmployeeService service() => EmployeeService(
    pendingStore: store,
    currentUid: () => 'employee',
    newRequestId: () => 'request_${ids++}_0000000000000',
    uploadEvidence:
        ({
          required uid,
          required requestId,
          required index,
          required filePath,
        }) async {
          uploads.add(filePath);
          if (upload != null) return upload!();
          return 'https://firebasestorage.googleapis.com/v0/b/b/o/'
              'task_evidence%2F$uid%2F$requestId%2Fphoto_$index.jpg?alt=media';
        },
    callable: (payload) async {
      calls.add(payload);
      return call == null ? {'taskId': 'task-1'} : call!();
    },
  );
}

Future<void> _pumpScreen(WidgetTester tester, EmployeeService service) async {
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => SubmitTaskScreen(
                  employeeService: service,
                  imagePicker: _FakePicker(),
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String label, String text) async {
  final field = find.descendant(
    of: find.widgetWithText(FormTextField, label),
    matching: find.byType(TextFormField),
  );
  await tester.ensureVisible(field);
  await tester.enterText(field, text);
}

Future<void> _fillValidTask(WidgetTester tester) async {
  await _enter(tester, 'Task Title *', 'Follow-up at Johnson Residence');
  await _enter(
    tester,
    'Task Description *',
    'Inspected the property and scheduled treatment.',
  );
  await _enter(tester, 'Customer Name *', 'Pat Johnson');
  await _enter(tester, 'Customer Email *', 'pat@example.com');
  await _enter(tester, 'Customer Phone *', '5551234567');
  final gallery = find.text('Gallery');
  await tester.ensureVisible(gallery);
  await tester.tap(gallery);
  await tester.pumpAndSettle();
}

Future<void> _tapSubmit(WidgetTester tester) async {
  // A focused field keeps scrolling itself back into view; dismiss the
  // keyboard first, as a user scrolling down to the button would.
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle();
  final submit = find.byKey(const Key('submitTaskButton'));
  await tester.ensureVisible(submit);
  await tester.pumpAndSettle();
  await tester.tap(submit);
}

ElevatedButton _submitButton(WidgetTester tester) =>
    tester.widget<ElevatedButton>(find.byKey(const Key('submitTaskButton')));

void main() {
  testWidgets('invalid fields give visible feedback instead of nothing', (
    tester,
  ) async {
    final harness = _Harness();
    await _pumpScreen(tester, harness.service());
    await _enter(tester, 'Task Title *', 'Short');

    await _tapSubmit(tester);
    await tester.pumpAndSettle();

    expect(
      find.text('Please fix the highlighted fields before submitting.'),
      findsOneWidget,
    );
    final titleError = find.text('Title should be at least 10 characters');
    expect(titleError, findsOneWidget);
    expect(tester.getRect(titleError).top, greaterThanOrEqualTo(0));
    expect(tester.getRect(titleError).bottom, lessThanOrEqualTo(600));
    expect(harness.uploads, isEmpty);
    expect(harness.calls, isEmpty);
  });

  testWidgets('shows a loading indicator, then success, then closes', (
    tester,
  ) async {
    final harness = _Harness();
    final gate = Completer<Map<String, dynamic>>();
    harness.call = () => gate.future;
    await _pumpScreen(tester, harness.service());
    await _fillValidTask(tester);

    await _tapSubmit(tester);
    await tester.pump();

    expect(
      find.descendant(
        of: find.byKey(const Key('submitTaskButton')),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );
    expect(_submitButton(tester).onPressed, isNull);

    gate.complete({'taskId': 'task-1'});
    await tester.pump();
    await tester.pump();
    expect(find.text('Task #task-1 submitted successfully!'), findsOneWidget);
    expect(harness.uploads, ['/tmp/evidence.jpg']);
    expect(harness.calls.single['requestId'], 'request_0_0000000000000');

    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.byType(SubmitTaskScreen), findsNothing);
  });

  testWidgets('a Storage failure shows an upload error and re-enables submit', (
    tester,
  ) async {
    final harness = _Harness()
      ..upload = () async => throw FirebaseException(
        plugin: 'firebase_storage',
        code: 'unauthorized',
      );
    await _pumpScreen(tester, harness.service());
    await _fillValidTask(tester);

    await _tapSubmit(tester);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('taskSubmissionErrorDialog')), findsOneWidget);
    expect(find.text('Photo Upload Failed'), findsOneWidget);
    expect(find.textContaining('not permitted'), findsOneWidget);
    expect(harness.calls, isEmpty);

    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(_submitButton(tester).onPressed, isNotNull);
    expect(find.text('Submit Task for Approval'), findsOneWidget);
  });

  testWidgets('a missing callable function shows a clear error', (
    tester,
  ) async {
    final harness = _Harness()
      ..call = () async => throw FirebaseFunctionsException(
        code: 'not-found',
        message: 'NOT FOUND',
      );
    await _pumpScreen(tester, harness.service());
    await _fillValidTask(tester);

    await _tapSubmit(tester);
    await tester.pumpAndSettle();

    expect(find.text('Task Not Submitted'), findsOneWidget);
    expect(find.textContaining('temporarily unavailable'), findsOneWidget);
    expect(harness.uploads, hasLength(1));
    expect(harness.calls, hasLength(1));

    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(_submitButton(tester).onPressed, isNotNull);
    expect(find.byType(SubmitTaskScreen), findsOneWidget);
  });

  group('pending task recovery', () {
    final original = TaskDraft(
      title: 'Original task title',
      description: 'Original task description text',
      customerName: 'Original Customer',
      customerEmail: 'original@example.com',
      customerPhone: '5550001111',
      amount: 0,
      imagePaths: const ['/tmp/original.jpg'],
    );
    const uploadedUrl =
        'https://firebasestorage.googleapis.com/v0/b/b/o/'
        'task_evidence%2Femployee%2Frequest_original%2Fphoto_0.jpg?alt=media';

    _Harness seeded() {
      final harness = _Harness();
      harness.store.values['employee'] = PendingTask(
        requestId: 'request_original',
        fingerprint: original.fingerprint,
        draft: original,
        imageUrls: const [uploadedUrl],
      );
      return harness;
    }

    testWidgets('banner after restart retries the original task', (
      tester,
    ) async {
      final harness = seeded();
      await _pumpScreen(tester, harness.service());

      expect(find.byKey(const Key('pendingTaskBanner')), findsOneWidget);
      expect(find.textContaining('Original task title'), findsOneWidget);
      expect(find.textContaining('already uploaded'), findsOneWidget);

      await tester.tap(find.byKey(const Key('pendingTaskRetryButton')));
      await tester.pumpAndSettle();

      expect(harness.uploads, isEmpty, reason: 'uploaded photos are reused');
      expect(harness.calls.single['requestId'], 'request_original');
      expect(harness.calls.single['title'], 'Original task title');
      expect(harness.calls.single['imageUrls'], [uploadedUrl]);
      expect(harness.ids, 0);
      expect(harness.store.values, isEmpty);
      expect(find.text('Task #task-1 submitted successfully!'), findsOneWidget);
      expect(find.byKey(const Key('pendingTaskBanner')), findsNothing);
      expect(find.byType(SubmitTaskScreen), findsOneWidget);
    });

    testWidgets('legacy record banner offers discard only', (tester) async {
      final harness = _Harness();
      harness.store.values['employee'] = const PendingTask(
        requestId: 'legacy_request',
        fingerprint: 'legacy-fingerprint',
      );
      await _pumpScreen(tester, harness.service());

      expect(find.byKey(const Key('pendingTaskBanner')), findsOneWidget);
      expect(find.textContaining('cannot be retried'), findsOneWidget);
      expect(find.byKey(const Key('pendingTaskRetryButton')), findsNothing);
      expect(find.byKey(const Key('pendingTaskDiscardButton')), findsOneWidget);
    });

    testWidgets('banner discard needs confirmation; cancelling keeps it', (
      tester,
    ) async {
      final harness = seeded();
      await _pumpScreen(tester, harness.service());

      await tester.tap(find.byKey(const Key('pendingTaskDiscardButton')));
      await tester.pumpAndSettle();
      expect(find.text('Discard Pending Task?'), findsOneWidget);
      await tester.tap(find.text('Keep It'));
      await tester.pumpAndSettle();
      expect(harness.store.values['employee']?.requestId, 'request_original');
      expect(find.byKey(const Key('pendingTaskBanner')), findsOneWidget);

      await tester.tap(find.byKey(const Key('pendingTaskDiscardButton')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('confirmDiscardPendingTaskButton')),
      );
      await tester.pumpAndSettle();

      expect(harness.store.values, isEmpty);
      expect(find.byKey(const Key('pendingTaskBanner')), findsNothing);
      expect(harness.calls, isEmpty);
      expect(harness.ids, 0);
    });

    testWidgets('a different task needs a confirmed discard first', (
      tester,
    ) async {
      final harness = seeded();
      await _pumpScreen(tester, harness.service());
      await _fillValidTask(tester);
      final dialog = find.byKey(const Key('pendingTaskConflictDialog'));

      // Cancel leaves everything as it was.
      await _tapSubmit(tester);
      await tester.pumpAndSettle();
      expect(dialog, findsOneWidget);
      expect(
        find.byKey(const Key('conflictRetryPendingTaskButton')),
        findsOneWidget,
      );
      await tester.tap(
        find.descendant(of: dialog, matching: find.text('Cancel')),
      );
      await tester.pumpAndSettle();
      expect(harness.calls, isEmpty);
      expect(harness.store.values['employee']?.requestId, 'request_original');

      // Choosing discard but declining the confirmation keeps it too.
      await _tapSubmit(tester);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('conflictDiscardPendingTaskButton')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep It'));
      await tester.pumpAndSettle();
      expect(harness.calls, isEmpty);
      expect(harness.ids, 0);
      expect(harness.store.values['employee']?.requestId, 'request_original');

      // Confirmed: the old record goes, then this task gets a new ID.
      await _tapSubmit(tester);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('conflictDiscardPendingTaskButton')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('confirmDiscardPendingTaskButton')),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(harness.calls, hasLength(1));
      expect(harness.calls.single['requestId'], 'request_0_0000000000000');
      expect(harness.calls.single['title'], 'Follow-up at Johnson Residence');
      expect(harness.uploads, ['/tmp/evidence.jpg']);
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(find.byType(SubmitTaskScreen), findsNothing);
    });

    testWidgets('leaving the screen does not clear a pending task', (
      tester,
    ) async {
      final harness = seeded();
      await _pumpScreen(tester, harness.service());

      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();

      expect(find.byType(SubmitTaskScreen), findsNothing);
      expect(harness.store.values['employee']?.requestId, 'request_original');
      expect(harness.calls, isEmpty);
    });
  });
}
