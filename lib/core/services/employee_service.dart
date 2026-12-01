import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

// =============== TASK DRAFT ===============
/// The details of one task submission, exactly as entered.
@immutable
class TaskDraft {
  const TaskDraft({
    required this.title,
    required this.description,
    required this.customerName,
    required this.customerEmail,
    required this.customerPhone,
    required this.amount,
    required this.imagePaths,
    this.customerAddress,
    this.notes,
    this.type = 'general',
    this.category = 'sales',
    this.priority = 'medium',
  });

  final String title;
  final String description;
  final String customerName;
  final String customerEmail;
  final String customerPhone;
  final String? customerAddress;
  final String? notes;
  final double amount;

  /// Local photo files picked on this device.
  final List<String> imagePaths;
  final String type;
  final String category;
  final String priority;

  /// Unchanged from earlier versions, so their pending records still match.
  String get fingerprint => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            title.trim().toLowerCase(),
            description.trim().toLowerCase(),
            customerName.trim().toLowerCase(),
            customerEmail.trim().toLowerCase(),
            customerPhone.replaceAll(RegExp(r'\D'), ''),
            (customerAddress ?? '').trim().toLowerCase(),
            (notes ?? '').trim().toLowerCase(),
            imagePaths,
            amount,
            type,
            category,
            priority,
          ]),
        ),
      )
      .toString();

  Map<String, Object?> toJson() => {
    'title': title,
    'description': description,
    'customerName': customerName,
    'customerEmail': customerEmail,
    'customerPhone': customerPhone,
    'customerAddress': customerAddress,
    'notes': notes,
    'amount': amount,
    'imagePaths': imagePaths,
    'type': type,
    'category': category,
    'priority': priority,
  };

  /// Returns null unless every required field is present; nothing is filled in.
  static TaskDraft? fromJson(Object? json) {
    if (json is! Map) return null;
    String? text(String key) =>
        json[key] is String ? json[key] as String : null;
    final paths = json['imagePaths'];
    final amount = json['amount'];
    final title = text('title');
    final description = text('description');
    final customerName = text('customerName');
    final customerEmail = text('customerEmail');
    final customerPhone = text('customerPhone');
    final type = text('type');
    final category = text('category');
    final priority = text('priority');
    if (title == null ||
        description == null ||
        customerName == null ||
        customerEmail == null ||
        customerPhone == null ||
        type == null ||
        category == null ||
        priority == null ||
        amount is! num ||
        paths is! List ||
        paths.any((path) => path is! String)) {
      return null;
    }
    return TaskDraft(
      title: title,
      description: description,
      customerName: customerName,
      customerEmail: customerEmail,
      customerPhone: customerPhone,
      customerAddress: text('customerAddress'),
      notes: text('notes'),
      amount: amount.toDouble(),
      imagePaths: List<String>.unmodifiable(paths.cast<String>()),
      type: type,
      category: category,
      priority: priority,
    );
  }
}

// =============== PENDING TASK ===============
/// A task submission the server has not confirmed. Retries must reuse its
/// request ID so the server can deduplicate them.
@immutable
class PendingTask {
  const PendingTask({
    required this.requestId,
    required this.fingerprint,
    this.draft,
    this.imageUrls,
  }) : isReadable = true;

  /// A stored record that exists but cannot be parsed. It can only be
  /// deliberately discarded.
  const PendingTask.unreadable()
    : requestId = '',
      fingerprint = '',
      draft = null,
      imageUrls = null,
      isReadable = false;

  final String requestId;
  final String fingerprint;

  /// Null for records written by app versions that stored only the request
  /// ID and fingerprint.
  final TaskDraft? draft;

  /// Download URLs, saved once every photo has uploaded so a retry does not
  /// upload them again.
  final List<String>? imageUrls;
  final bool isReadable;

  bool get canRetry => isReadable && draft != null;

  bool matches(String fingerprint) =>
      isReadable && this.fingerprint == fingerprint;

  PendingTask withImageUrls(List<String> urls) => PendingTask(
    requestId: requestId,
    fingerprint: fingerprint,
    draft: draft,
    imageUrls: List<String>.unmodifiable(urls),
  );
}

class PendingTaskStorageException implements Exception {
  const PendingTaskStorageException(this.operation, this.cause);

  final String operation;
  final Object cause;

  @override
  String toString() =>
      'PendingTaskStorageException($operation, ${cause.runtimeType})';
}

abstract class PendingTaskStore {
  /// Throws [PendingTaskStorageException] if storage cannot be read.
  Future<PendingTask?> read(String uid);

  /// Throws [PendingTaskStorageException] if the record was not saved.
  Future<void> write(String uid, PendingTask pending);

  /// Throws [PendingTaskStorageException] if the record may remain.
  Future<void> clear(String uid);
}

/// Keeps pending task details (customer PII) in the iOS Keychain / Android
/// secure storage, and still reads records that earlier app versions left in
/// SharedPreferences (request ID and fingerprint only).
class SecurePendingTaskStore implements PendingTaskStore {
  SecurePendingTaskStore({
    FlutterSecureStorage? secureStorage,
    Future<SharedPreferences> Function()? preferences,
  }) : _secure =
           secureStorage ?? const FlutterSecureStorage(iOptions: iosOptions),
       _preferences = preferences ?? SharedPreferences.getInstance;

  /// Readable after the first unlock following a restart, never restored to
  /// another device, and not synced to iCloud Keychain.
  static const iosOptions = IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  );

  static String secureKey(String uid) => 'pending_task_v2_$uid';
  static String legacyRequestKey(String uid) => 'pending_task_request_$uid';
  static String legacyFingerprintKey(String uid) =>
      'pending_task_fingerprint_$uid';

  final FlutterSecureStorage _secure;
  final Future<SharedPreferences> Function() _preferences;

  @override
  Future<PendingTask?> read(String uid) async {
    final String? raw;
    try {
      raw = await _secure.read(key: secureKey(uid));
    } catch (error) {
      throw PendingTaskStorageException('read', error);
    }
    if (raw != null) return _decode(raw);

    final String? requestId;
    final String? fingerprint;
    try {
      final prefs = await _preferences();
      requestId = prefs.getString(legacyRequestKey(uid));
      fingerprint = prefs.getString(legacyFingerprintKey(uid));
    } catch (error) {
      throw PendingTaskStorageException('read', error);
    }
    // Earlier versions saved both values before uploading anything, so a
    // partial record was never sent (and they ignored it as well).
    if (requestId == null || fingerprint == null) return null;
    return PendingTask(requestId: requestId, fingerprint: fingerprint);
  }

  static PendingTask _decode(String raw) {
    try {
      final json = jsonDecode(raw);
      if (json is Map &&
          json['version'] == 2 &&
          json['requestId'] is String &&
          (json['requestId'] as String).isNotEmpty &&
          json['fingerprint'] is String) {
        final urls = json['imageUrls'];
        return PendingTask(
          requestId: json['requestId'] as String,
          fingerprint: json['fingerprint'] as String,
          draft: TaskDraft.fromJson(json['draft']),
          imageUrls: urls is List && urls.every((url) => url is String)
              ? List<String>.unmodifiable(urls.cast<String>())
              : null,
        );
      }
    } on FormatException {
      // Fall through: treated as unreadable, never as absent.
    }
    return const PendingTask.unreadable();
  }

  @override
  Future<void> write(String uid, PendingTask pending) async {
    final draft = pending.draft;
    if (!pending.isReadable || draft == null) {
      throw ArgumentError('Only complete pending records can be written.');
    }
    try {
      await _secure.write(
        key: secureKey(uid),
        value: jsonEncode({
          'version': 2,
          'requestId': pending.requestId,
          'fingerprint': pending.fingerprint,
          'draft': draft.toJson(),
          'imageUrls': pending.imageUrls,
        }),
      );
    } catch (error) {
      throw PendingTaskStorageException('write', error);
    }
    // The secure record now supersedes any legacy record; read() prefers it
    // even if this cleanup fails.
    try {
      await _removeLegacy(uid);
    } catch (error) {
      if (kDebugMode) debugPrint('Legacy pending task cleanup failed: $error');
    }
  }

  @override
  Future<void> clear(String uid) async {
    try {
      await _secure.delete(key: secureKey(uid));
      await _removeLegacy(uid);
    } catch (error) {
      throw PendingTaskStorageException('clear', error);
    }
  }

  Future<void> _removeLegacy(String uid) async {
    final prefs = await _preferences();
    await prefs.remove(legacyRequestKey(uid));
    await prefs.remove(legacyFingerprintKey(uid));
  }
}

// =============== SUBMISSION ERRORS ===============
enum TaskSubmissionStage {
  session,
  pendingConflict,
  pendingStorage,
  inProgress,
  evidenceUpload,
  submission,
}

/// A task submission failure with a message that is safe to show the user.
class TaskSubmissionException implements Exception {
  const TaskSubmissionException(this.stage, this.userMessage, {this.code});

  final TaskSubmissionStage stage;
  final String userMessage;

  /// The Firebase error code, if any, for diagnostics.
  final String? code;

  @override
  String toString() => userMessage;
}

/// A different task is still unconfirmed. Nothing was sent: the user must
/// retry [pending] or deliberately discard it.
class PendingTaskConflictException extends TaskSubmissionException {
  const PendingTaskConflictException(this.pending)
    : super(
        TaskSubmissionStage.pendingConflict,
        'A previous task submission is still pending with different details. '
        'Retry it or discard it before starting a new task.',
      );

  final PendingTask pending;
}

/// Uploads one evidence photo and returns its download URL.
typedef EvidenceUploader =
    Future<String> Function({
      required String uid,
      required String requestId,
      required int index,
      required String filePath,
    });
typedef TaskCallable =
    Future<Map<String, dynamic>> Function(Map<String, dynamic> payload);

// =============== EMPLOYEE SERVICE ===============
class EmployeeService {
  EmployeeService({
    PendingTaskStore? pendingStore,
    EvidenceUploader? uploadEvidence,
    TaskCallable? callable,
    String? Function()? currentUid,
    String Function()? newRequestId,
  }) : _pendingStore = pendingStore ?? SecurePendingTaskStore(),
       _uploadEvidence = uploadEvidence ?? _defaultUploadEvidence,
       _callable = callable ?? _defaultCallable,
       _currentUid =
           currentUid ?? (() => FirebaseAuth.instance.currentUser?.uid),
       _requestIdFactory = newRequestId ?? _newRequestId;

  // Resolved lazily so the service can be constructed without Firebase.
  FirebaseFirestore get _firestore => FirebaseFirestore.instance;
  final PendingTaskStore _pendingStore;
  final EvidenceUploader _uploadEvidence;
  final TaskCallable _callable;
  final String? Function() _currentUid;
  final String Function() _requestIdFactory;
  bool _inFlight = false;

  static String _newRequestId() {
    final random = Random.secure();
    return List.generate(
      32,
      (_) => random.nextInt(16).toRadixString(16),
    ).join();
  }

  static Future<String> _defaultUploadEvidence({
    required String uid,
    required String requestId,
    required int index,
    required String filePath,
  }) async {
    final ext = filePath.split('.').last.toLowerCase();
    final ref = FirebaseStorage.instance
        .ref()
        .child('task_evidence')
        .child(uid)
        .child(requestId)
        .child('photo_$index.$ext');
    final snapshot = await ref.putFile(
      File(filePath),
      SettableMetadata(contentType: ext == 'jpg' ? 'image/jpeg' : 'image/$ext'),
    );
    return snapshot.ref.getDownloadURL();
  }

  static Future<Map<String, dynamic>> _defaultCallable(
    Map<String, dynamic> payload,
  ) async {
    final result = await FirebaseFunctions.instance
        .httpsCallable('submitEmployeeTask')
        .call<Map<String, dynamic>>(payload);
    return result.data;
  }

  /// The signed-in employee's unconfirmed task, if any.
  Future<PendingTask?> readPendingTask() async {
    final uid = _currentUid();
    if (uid == null) return null;
    return _readPending(uid);
  }

  /// Uploads evidence, then calls `submitEmployeeTask`. If an unconfirmed
  /// task with the same details exists it is resent as originally stored; if
  /// its details differ, throws [PendingTaskConflictException] without
  /// sending anything. Every failure is a [TaskSubmissionException], and the
  /// pending record is kept so a retry is deduplicated by the server.
  Future<String> submitTask({
    required String title,
    required String description,
    required String customerName,
    required String customerEmail,
    required String customerPhone,
    required double amount,
    String? customerAddress,
    String? notes,
    List<String>? imagePaths,
    String type = 'general',
    String category = 'sales',
    String priority = 'medium',
  }) {
    final draft = TaskDraft(
      title: title,
      description: description,
      customerName: customerName,
      customerEmail: customerEmail,
      customerPhone: customerPhone,
      customerAddress: customerAddress,
      notes: notes,
      amount: amount,
      imagePaths: List<String>.unmodifiable(imagePaths ?? const <String>[]),
      type: type,
      category: category,
      priority: priority,
    );
    return _guarded(() async {
      final uid = _requireUid();
      final pending = await _readPending(uid);
      if (pending != null && !pending.matches(draft.fingerprint)) {
        throw PendingTaskConflictException(pending);
      }
      if (pending != null && pending.draft != null) {
        return _send(uid, pending);
      }
      // A new task, or a legacy record whose exact details were re-entered:
      // save what is about to be sent before sending it.
      final record = PendingTask(
        requestId: pending?.requestId ?? _requestIdFactory(),
        fingerprint: draft.fingerprint,
        draft: draft,
      );
      await _writePending(uid, record, beforeSending: true);
      return _send(uid, record);
    });
  }

  /// Resends the pending task with its original details, request ID and any
  /// photos already uploaded.
  Future<String> retryPendingTask() {
    return _guarded(() async {
      final uid = _requireUid();
      final pending = await _readPending(uid);
      if (pending == null) {
        throw const TaskSubmissionException(
          TaskSubmissionStage.pendingConflict,
          'There is no pending task to retry.',
        );
      }
      if (!pending.canRetry) {
        throw const TaskSubmissionException(
          TaskSubmissionStage.pendingConflict,
          'The original task details are not available on this device. '
          'Discard the pending task and submit it again.',
        );
      }
      return _send(uid, pending);
    });
  }

  /// Abandons the pending task so the next submission gets a new request
  /// ID. Call only after the user explicitly confirms. A task the server
  /// already received is not affected.
  Future<void> discardPendingTask() {
    return _guarded(() async {
      final uid = _requireUid();
      try {
        await _pendingStore.clear(uid);
      } on PendingTaskStorageException catch (error) {
        if (kDebugMode) debugPrint('Pending task discard failed: $error');
        throw const TaskSubmissionException(
          TaskSubmissionStage.pendingStorage,
          'We could not discard the pending task. Please try again.',
        );
      }
    });
  }

  Future<T> _guarded<T>(Future<T> Function() action) async {
    // Checked before the first await, so a second tap in the same frame is
    // rejected rather than racing the first.
    if (_inFlight) {
      throw const TaskSubmissionException(
        TaskSubmissionStage.inProgress,
        'A task submission is already in progress.',
      );
    }
    _inFlight = true;
    try {
      return await action();
    } finally {
      _inFlight = false;
    }
  }

  String _requireUid() {
    final uid = _currentUid();
    if (uid == null) {
      throw const TaskSubmissionException(
        TaskSubmissionStage.session,
        'Your session expired. Please sign in again.',
      );
    }
    return uid;
  }

  Future<PendingTask?> _readPending(String uid) async {
    try {
      return await _pendingStore.read(uid);
    } on PendingTaskStorageException catch (error) {
      if (kDebugMode) debugPrint('Pending task read failed: $error');
      throw const TaskSubmissionException(
        TaskSubmissionStage.pendingStorage,
        'We could not check this device for an earlier task submission. '
        'Nothing was sent. Please try again.',
      );
    }
  }

  Future<void> _writePending(
    String uid,
    PendingTask pending, {
    required bool beforeSending,
  }) async {
    try {
      await _pendingStore.write(uid, pending);
    } on PendingTaskStorageException catch (error) {
      if (kDebugMode) debugPrint('Pending task write failed: $error');
      if (beforeSending) {
        throw const TaskSubmissionException(
          TaskSubmissionStage.pendingStorage,
          'We could not save this task securely on this device, so it was '
          'not sent. Please try again.',
        );
      }
      // Saving the uploaded URLs is an optimisation: without them a retry
      // uploads the same photos again to the same paths.
    }
  }

  Future<String> _send(String uid, PendingTask pending) async {
    final draft = pending.draft!;
    final requestId = pending.requestId;

    // Upload evidence under task_evidence/{uid}/{requestId}/ and fail fast,
    // so no task record ever references a missing image.
    var imageUrls = pending.imageUrls;
    if (imageUrls == null) {
      final uploaded = <String>[];
      for (var i = 0; i < draft.imagePaths.length; i++) {
        try {
          uploaded.add(
            await _uploadEvidence(
              uid: uid,
              requestId: requestId,
              index: i,
              filePath: draft.imagePaths[i],
            ),
          );
        } on FirebaseException catch (error) {
          throw TaskSubmissionException(
            TaskSubmissionStage.evidenceUpload,
            uploadMessageForCode(error.code),
            code: error.code,
          );
        } on FileSystemException {
          throw const TaskSubmissionException(
            TaskSubmissionStage.evidenceUpload,
            'A photo from this task is no longer available on this device. '
            'Discard the pending task and submit it again with new photos.',
          );
        } catch (_) {
          throw TaskSubmissionException(
            TaskSubmissionStage.evidenceUpload,
            uploadMessageForCode('unknown'),
          );
        }
      }
      imageUrls = uploaded;
      await _writePending(
        uid,
        pending.withImageUrls(uploaded),
        beforeSending: false,
      );
    }
    final storedImagePaths = imageUrls.map((url) {
      final uri = Uri.parse(url);
      final encodedPath = uri.path.split('/o/').last;
      return Uri.decodeComponent(encodedPath);
    }).toList();

    final Map<String, dynamic> result;
    try {
      result = await _callable({
        'requestId': requestId,
        'title': draft.title,
        'description': draft.description,
        'customerName': draft.customerName,
        'customerEmail': draft.customerEmail,
        'customerPhone': draft.customerPhone,
        'customerAddress': draft.customerAddress ?? '',
        'notes': draft.notes ?? '',
        'imageUrls': imageUrls,
        'imagePaths': storedImagePaths,
        'amount': draft.amount,
        'type': draft.type,
        'category': draft.category,
        'priority': draft.priority,
      });
    } on FirebaseFunctionsException catch (error) {
      throw TaskSubmissionException(
        TaskSubmissionStage.submission,
        submissionMessageForCode(error.code),
        code: error.code,
      );
    } catch (_) {
      throw TaskSubmissionException(
        TaskSubmissionStage.submission,
        submissionMessageForCode('unknown'),
      );
    }
    final taskId = result['taskId'];
    if (taskId is! String || taskId.isEmpty) {
      throw TaskSubmissionException(
        TaskSubmissionStage.submission,
        submissionMessageForCode('unknown'),
      );
    }
    // Confirmed by the server. If clearing fails the record stays, and
    // retrying it is safe: the server returns the same task for the same
    // request ID.
    try {
      await _pendingStore.clear(uid);
    } on PendingTaskStorageException catch (error) {
      if (kDebugMode) debugPrint('Pending task clear failed: $error');
    }
    return taskId;
  }

  static String uploadMessageForCode(String code) {
    switch (code) {
      case 'unauthorized':
        return 'Photo upload was not permitted. Sign out and back in, then '
            'try again. If it keeps happening, contact an administrator.';
      case 'unauthenticated':
        return 'Your session expired. Please sign in again.';
      case 'canceled':
        return 'Photo upload was cancelled. Please try again.';
      case 'quota-exceeded':
        return 'Photo storage is temporarily unavailable. Please try again later.';
      case 'retry-limit-exceeded':
      case 'unknown':
      default:
        return 'Photo upload failed. Check your connection and try again.';
    }
  }

  static String submissionMessageForCode(String code) {
    switch (code) {
      case 'unauthenticated':
        return 'Your session expired. Please sign in again.';
      case 'permission-denied':
        return 'Employee authorization is required.';
      case 'invalid-argument':
        return 'Please check the task details and try again.';
      case 'already-exists':
        return 'This task request was already used with different details.';
      case 'failed-precondition':
        return 'Your account cannot submit tasks right now. '
            'Contact an administrator.';
      case 'not-found':
        return 'Task submission is temporarily unavailable. Your task is '
            'saved on this device; retry it later without changing it.';
      case 'unavailable':
      case 'deadline-exceeded':
      case 'unknown':
        return 'The result could not be confirmed. '
            'Retry the unchanged task safely.';
      default:
        return 'The task could not be submitted. Please try again.';
    }
  }

  Stream<QuerySnapshot> getEmployeeTasks(String employeeId, {String? status}) {
    Query query = _firestore
        .collection('employee_tasks')
        .where('employeeId', isEqualTo: employeeId)
        .orderBy('createdAt', descending: true);

    if (status != null && status.isNotEmpty && status != 'all') {
      query = query.where('status', isEqualTo: status);
    }

    return query.snapshots();
  }

  /// Aggregated employee stats for the dashboard. Each Firestore call is
  /// wrapped independently so a single failure (permission-denied, missing
  /// doc) degrades only that field — the dashboard never falls into the
  /// error fallback because of one stat lookup.
  Future<Map<String, dynamic>> getEmployeeStats(String employeeId) async {
    double cashBalance = 0;
    try {
      final userDoc = await _firestore
          .collection('users')
          .doc(employeeId)
          .get();
      cashBalance = (userDoc.data()?['cashBalance'] as num?)?.toDouble() ?? 0;
    } catch (_) {
      // Keep cashBalance = 0.
    }

    int pendingCount = 0;
    int approvedCount = 0;
    int rejectedCount = 0;
    double totalEarnings = 0;
    int totalTasks = 0;

    try {
      final tasksSnapshot = await _firestore
          .collection('employee_tasks')
          .where('employeeId', isEqualTo: employeeId)
          .get();

      for (final doc in tasksSnapshot.docs) {
        final task = doc.data();
        if (task['isDeleted'] == true) continue;
        totalTasks++;
        final status = task['status'] ?? 'pending';
        final amount = (task['amount'] ?? 0).toDouble();

        switch (status) {
          case 'pending':
            pendingCount++;
            break;
          case 'approved':
            approvedCount++;
            totalEarnings += amount;
            break;
          case 'rejected':
            rejectedCount++;
            break;
        }
      }
    } catch (_) {
      // Keep counts at 0.
    }

    return {
      'cashBalance': cashBalance,
      'pendingTasks': pendingCount,
      'approvedTasks': approvedCount,
      'rejectedTasks': rejectedCount,
      'totalTasks': totalTasks,
      'totalEarnings': totalEarnings,
    };
  }
}
