import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'dart:io';
import '../../../../core/constants/app_colors.dart';
import '../../../../core/widgets/app_card.dart';
import '../../../../core/widgets/form_text_field.dart';
import '../../../../core/services/employee_service.dart';

class SubmitTaskScreen extends ConsumerStatefulWidget {
  const SubmitTaskScreen({super.key, this.employeeService, this.imagePicker});

  /// Test seams; production uses a fresh service and the platform picker.
  @visibleForTesting
  final EmployeeService? employeeService;
  @visibleForTesting
  final ImagePicker? imagePicker;

  @override
  _SubmitTaskScreenState createState() => _SubmitTaskScreenState();
}

class _SubmitTaskScreenState extends ConsumerState<SubmitTaskScreen> {
  final _formKey = GlobalKey<FormState>();
  final TextEditingController _taskTitleController = TextEditingController();
  final TextEditingController _taskDescriptionController =
      TextEditingController();
  final TextEditingController _customerNameController = TextEditingController();
  final TextEditingController _customerEmailController =
      TextEditingController();
  final TextEditingController _customerPhoneController =
      TextEditingController();
  final TextEditingController _customerAddressController =
      TextEditingController();
  final TextEditingController _amountController = TextEditingController(
    text: '0.00',
  );
  final TextEditingController _notesController = TextEditingController();

  List<XFile> _selectedImages = [];
  late final ImagePicker _picker = widget.imagePicker ?? ImagePicker();

  String _selectedType = 'customer_followup';
  String _selectedCategory = 'sales';
  String _selectedPriority = 'medium';

  final List<String> _taskTypes = [
    'customer_followup',
    'lead_generation',
    'site_inspection',
    'equipment_maintenance',
    'client_presentation',
    'field_survey',
    'other',
  ];

  final List<String> _categories = ['sales', 'service', 'admin', 'marketing'];
  final List<String> _priorities = ['low', 'medium', 'high'];

  bool _isSubmitting = false;
  PendingTask? _pending;
  // One service per screen: it holds the uploaded photo URLs for retries.
  late final EmployeeService _employeeService =
      widget.employeeService ?? EmployeeService();

  final _titleFieldKey = GlobalKey();
  final _descriptionFieldKey = GlobalKey();
  final _amountFieldKey = GlobalKey();
  final _customerNameFieldKey = GlobalKey();
  final _customerEmailFieldKey = GlobalKey();
  final _customerPhoneFieldKey = GlobalKey();

  String? _validateTitle(String? value) {
    if (value == null || value.isEmpty) return 'Please enter a task title';
    if (value.length < 10) return 'Title should be at least 10 characters';
    return null;
  }

  String? _validateDescription(String? value) {
    if (value == null || value.isEmpty) return 'Please describe the task';
    if (value.length < 20) {
      return 'Description should be at least 20 characters';
    }
    return null;
  }

  String? _validateAmount(String? value) {
    if (value != null && value.isNotEmpty) {
      final amount = double.tryParse(value);
      if (amount == null || amount < 0) return 'Please enter a valid amount';
    }
    return null;
  }

  String? _validateCustomerName(String? value) =>
      value == null || value.isEmpty ? 'Please enter customer name' : null;

  String? _validateCustomerEmail(String? value) {
    if (value == null || value.isEmpty) return 'Please enter customer email';
    if (!value.contains('@')) return 'Please enter a valid email';
    return null;
  }

  String? _validateCustomerPhone(String? value) =>
      value == null || value.isEmpty ? 'Please enter customer phone' : null;

  Future<void> _pickImages() async {
    try {
      final List<XFile>? images = await _picker.pickMultiImage(
        maxWidth: 1200,
        maxHeight: 1200,
        imageQuality: 85,
      );
      if (images != null && images.isNotEmpty) {
        setState(() {
          _selectedImages.addAll(images);
        });
      }
    } catch (e) {
      _showError('Failed to pick images: $e');
    }
  }

  Future<void> _takePhoto() async {
    try {
      final XFile? photo = await _picker.pickImage(
        source: ImageSource.camera,
        maxWidth: 1200,
        maxHeight: 1200,
        imageQuality: 85,
      );
      if (photo != null) {
        setState(() {
          _selectedImages.add(photo);
        });
      }
    } catch (e) {
      _showError('Failed to take photo: $e');
    }
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: AppColors.error),
    );
  }

  Future<void> _submitTask() async {
    if (_isSubmitting) return;
    if (!_formKey.currentState!.validate()) {
      _showValidationFeedback();
      return;
    }
    if (_selectedImages.isEmpty) {
      _showError('Please add at least one photo as evidence');
      return;
    }

    await _send(
      () => _employeeService.submitTask(
        title: _taskTitleController.text,
        description: _taskDescriptionController.text,
        customerName: _customerNameController.text,
        customerEmail: _customerEmailController.text,
        customerPhone: _customerPhoneController.text,
        customerAddress: _customerAddressController.text.isNotEmpty
            ? _customerAddressController.text
            : null,
        amount: double.tryParse(_amountController.text) ?? 0.0,
        notes: _notesController.text.isNotEmpty ? _notesController.text : null,
        imagePaths: _selectedImages.map((xfile) => xfile.path).toList(),
        type: _selectedType,
        category: _selectedCategory,
        priority: _selectedPriority,
      ),
      closeOnSuccess: true,
    );
  }

  /// Runs a submission or retry with one loading state and one error path.
  Future<void> _send(
    Future<String> Function() action, {
    required bool closeOnSuccess,
  }) async {
    if (_isSubmitting) return;
    setState(() => _isSubmitting = true);
    final String taskId;
    try {
      taskId = await action();
    } catch (error) {
      if (!mounted) return;
      // Stop the spinner before any dialog so the screen is never left
      // looking busy behind it.
      setState(() => _isSubmitting = false);
      await _loadPending();
      if (error is PendingTaskConflictException) {
        await _showPendingConflictDialog(error.pending);
        return;
      }
      if (error is TaskSubmissionException &&
          error.stage == TaskSubmissionStage.inProgress) {
        return;
      }
      final failure = error is TaskSubmissionException
          ? error
          : const TaskSubmissionException(
              TaskSubmissionStage.submission,
              'The task could not be submitted. Please try again.',
            );
      await _showSubmissionError(failure.stage, failure.userMessage);
      return;
    }

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Task #$taskId submitted successfully!'),
        backgroundColor: AppColors.success,
        duration: const Duration(seconds: 3),
      ),
    );
    if (!closeOnSuccess) {
      // A retried pending task: keep any new details typed in the form.
      setState(() => _isSubmitting = false);
      await _loadPending();
      return;
    }
    // The button stays disabled until the screen closes: the pending request
    // is cleared, so another tap would create a second task.
    await Future.delayed(const Duration(seconds: 2));
    if (mounted) Navigator.pop(context);
  }

  Future<void> _loadPending() async {
    PendingTask? pending;
    try {
      pending = await _employeeService.readPendingTask();
    } catch (_) {
      // The banner is advisory; submitting re-reads storage and reports
      // failures without sending anything.
      pending = null;
    }
    if (mounted) setState(() => _pending = pending);
  }

  Future<void> _retryPending() =>
      _send(_employeeService.retryPendingTask, closeOnSuccess: false);

  /// Returns true only if the user confirmed and the pending record is gone.
  Future<bool> _confirmAndDiscardPending(
    PendingTask pending, {
    required bool submitNewAfterwards,
  }) async {
    if (_isSubmitting) return false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Discard Pending Task?'),
        content: Text(
          '${_pendingDescription(pending)}\n\n'
          'Discarding stops this app from retrying it. If Dowell already '
          'received it, it will not be removed.'
          '${submitNewAfterwards ? '\n\nThe task in the form will then be submitted as a new task.' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep It'),
          ),
          TextButton(
            key: const Key('confirmDiscardPendingTaskButton'),
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: AppColors.error),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return false;

    setState(() => _isSubmitting = true);
    var discarded = false;
    try {
      await _employeeService.discardPendingTask();
      discarded = true;
    } on TaskSubmissionException catch (error) {
      if (mounted) setState(() => _isSubmitting = false);
      await _showSubmissionError(error.stage, error.userMessage);
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
    await _loadPending();
    return discarded;
  }

  Future<void> _showPendingConflictDialog(PendingTask pending) async {
    final choice = await showDialog<_PendingTaskChoice>(
      context: context,
      builder: (context) => AlertDialog(
        key: const Key('pendingTaskConflictDialog'),
        title: const Text('Previous Task Still Pending'),
        content: Text(
          '${_pendingDescription(pending)}\n\n'
          'The task in the form is different. Retry the original task, or '
          'discard it and submit this one as a new task.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          if (pending.canRetry)
            TextButton(
              key: const Key('conflictRetryPendingTaskButton'),
              onPressed: () => Navigator.pop(context, _PendingTaskChoice.retry),
              child: const Text('Retry original task'),
            ),
          TextButton(
            key: const Key('conflictDiscardPendingTaskButton'),
            onPressed: () => Navigator.pop(context, _PendingTaskChoice.discard),
            style: TextButton.styleFrom(foregroundColor: AppColors.error),
            child: const Text('Discard pending task and submit this one'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    switch (choice) {
      case _PendingTaskChoice.retry:
        await _retryPending();
      case _PendingTaskChoice.discard:
        final discarded = await _confirmAndDiscardPending(
          pending,
          submitNewAfterwards: true,
        );
        // The new request ID is created only now, after confirmation.
        if (discarded && mounted) await _submitTask();
      case null:
        break;
    }
  }

  String _pendingDescription(PendingTask pending) {
    final draft = pending.draft;
    if (!pending.isReadable) {
      return 'An earlier task was not confirmed as received, and its saved '
          'details could not be read.';
    }
    if (draft == null) {
      return 'An earlier task was not confirmed as received. Its details were '
          'not saved on this device, so it cannot be retried.';
    }
    final photos = pending.imageUrls != null
        ? ' Its photos are already uploaded.'
        : '';
    return 'Your task "${draft.title}" was not confirmed as received.$photos';
  }

  Widget _buildPendingBanner(PendingTask pending) {
    return Container(
      key: const Key('pendingTaskBanner'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.amber.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.amber),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.schedule, color: Colors.amber),
              SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Task Not Yet Confirmed',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textDark,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            _pendingDescription(pending),
            style: const TextStyle(color: AppColors.textNeutral),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: [
              if (pending.canRetry)
                OutlinedButton(
                  key: const Key('pendingTaskRetryButton'),
                  onPressed: _isSubmitting ? null : _retryPending,
                  child: const Text('Retry original task'),
                ),
              TextButton(
                key: const Key('pendingTaskDiscardButton'),
                onPressed: _isSubmitting
                    ? null
                    : () => _confirmAndDiscardPending(
                        pending,
                        submitNewAfterwards: false,
                      ),
                style: TextButton.styleFrom(foregroundColor: AppColors.error),
                child: const Text('Discard pending task'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Validation errors appear on the fields, which may be scrolled out of
  /// view above the submit button; say so and bring the first one into view.
  void _showValidationFeedback() {
    _showError('Please fix the highlighted fields before submitting.');
    final checks = <(GlobalKey, String?)>[
      (_titleFieldKey, _validateTitle(_taskTitleController.text)),
      (
        _descriptionFieldKey,
        _validateDescription(_taskDescriptionController.text),
      ),
      (_amountFieldKey, _validateAmount(_amountController.text)),
      (
        _customerNameFieldKey,
        _validateCustomerName(_customerNameController.text),
      ),
      (
        _customerEmailFieldKey,
        _validateCustomerEmail(_customerEmailController.text),
      ),
      (
        _customerPhoneFieldKey,
        _validateCustomerPhone(_customerPhoneController.text),
      ),
    ];
    for (final (key, error) in checks) {
      final fieldContext = key.currentContext;
      if (error != null && fieldContext != null) {
        Scrollable.ensureVisible(
          fieldContext,
          duration: const Duration(milliseconds: 300),
          alignment: 0.1,
        );
        return;
      }
    }
  }

  Future<void> _showSubmissionError(
    TaskSubmissionStage stage,
    String message,
  ) async {
    if (!mounted) return;
    final title = switch (stage) {
      TaskSubmissionStage.evidenceUpload => 'Photo Upload Failed',
      TaskSubmissionStage.pendingConflict => 'Previous Task Still Pending',
      TaskSubmissionStage.session => 'Session Expired',
      TaskSubmissionStage.pendingStorage ||
      TaskSubmissionStage.inProgress ||
      TaskSubmissionStage.submission => 'Task Not Submitted',
    };
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        key: const Key('taskSubmissionErrorDialog'),
        title: Row(
          children: [
            const Icon(Icons.error, color: AppColors.error),
            const SizedBox(width: 12),
            Expanded(child: Text(title)),
          ],
        ),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  String _getTaskTypeLabel(String type) {
    switch (type) {
      case 'customer_followup':
        return 'Customer Follow-up';
      case 'lead_generation':
        return 'Lead Generation';
      case 'site_inspection':
        return 'Site Inspection';
      case 'equipment_maintenance':
        return 'Equipment Maintenance';
      case 'client_presentation':
        return 'Client Presentation';
      case 'field_survey':
        return 'Field Survey';
      default:
        return 'Other';
    }
  }

  String _getPriorityLabel(String priority) {
    switch (priority) {
      case 'high':
        return 'High';
      case 'medium':
        return 'Medium';
      case 'low':
        return 'Low';
      default:
        return priority;
    }
  }

  @override
  void initState() {
    super.initState();
    // Surfaces a task left unconfirmed by a failure or app restart.
    _loadPending();
  }

  @override
  void dispose() {
    _taskTitleController.dispose();
    _taskDescriptionController.dispose();
    _customerNameController.dispose();
    _customerEmailController.dispose();
    _customerPhoneController.dispose();
    _customerAddressController.dispose();
    _amountController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  /// Dropdown decoration that matches `FormTextField`'s visual style —
  /// rounded 12 px outlined border, primary-green focus, no floating label
  /// (label is rendered as a separate Text widget above via [_dropdownLabel]).
  InputDecoration _dropdownDecoration() {
    return InputDecoration(
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: AppColors.buttonBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: AppColors.buttonBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: AppColors.primary, width: 1.6),
      ),
      filled: true,
      fillColor: Colors.white,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    );
  }

  /// Renders the same label style that FormTextField uses internally so
  /// dropdowns sit visually flush with the text inputs.
  Widget _dropdownLabel(String label) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        label,
        style: const TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: AppColors.textDark,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Submit New Task'),
        backgroundColor: Colors.white,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: AppColors.textDark),
          onPressed: _isSubmitting ? null : () => Navigator.pop(context),
        ),
      ),
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_pending != null) _buildPendingBanner(_pending!),

                // Task Details Section
                const Text(
                  'Task Details',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textDark,
                  ),
                ),
                const SizedBox(height: 12),

                AppCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Task Type Dropdown
                      Padding(
                        padding: const EdgeInsets.only(bottom: 18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _dropdownLabel('Task Type *'),
                            DropdownButtonFormField<String>(
                              value: _selectedType,
                              isExpanded: true,
                              decoration: _dropdownDecoration(),
                              items: _taskTypes.map((type) {
                                return DropdownMenuItem(
                                  value: type,
                                  child: Text(
                                    _getTaskTypeLabel(type),
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 14,
                                      color: AppColors.textDark,
                                    ),
                                  ),
                                );
                              }).toList(),
                              onChanged: _isSubmitting
                                  ? null
                                  : (value) {
                                      setState(() {
                                        _selectedType = value!;
                                      });
                                    },
                            ),
                          ],
                        ),
                      ),

                      // Task Title
                      FormTextField(
                        key: _titleFieldKey,
                        label: 'Task Title *',
                        hintText:
                            'e.g., Customer Follow-up - Johnson Residence',
                        controller: _taskTitleController,
                        enabled: !_isSubmitting,
                        validator: _validateTitle,
                      ),

                      // Task Description
                      FormTextField(
                        key: _descriptionFieldKey,
                        label: 'Task Description *',
                        hintText: 'Describe what you did…',
                        controller: _taskDescriptionController,
                        enabled: !_isSubmitting,
                        maxLines: 4,
                        validator: _validateDescription,
                      ),

                      // Category and Priority in Row
                      Padding(
                        padding: const EdgeInsets.only(bottom: 18),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  _dropdownLabel('Category'),
                                  DropdownButtonFormField<String>(
                                    value: _selectedCategory,
                                    isExpanded: true,
                                    decoration: _dropdownDecoration(),
                                    items: _categories.map((category) {
                                      return DropdownMenuItem(
                                        value: category,
                                        child: Text(
                                          category[0].toUpperCase() +
                                              category.substring(1),
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 14,
                                            color: AppColors.textDark,
                                          ),
                                        ),
                                      );
                                    }).toList(),
                                    onChanged: _isSubmitting
                                        ? null
                                        : (value) {
                                            setState(() {
                                              _selectedCategory = value!;
                                            });
                                          },
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  _dropdownLabel('Priority'),
                                  DropdownButtonFormField<String>(
                                    value: _selectedPriority,
                                    isExpanded: true,
                                    decoration: _dropdownDecoration(),
                                    items: _priorities.map((priority) {
                                      return DropdownMenuItem(
                                        value: priority,
                                        child: Text(
                                          _getPriorityLabel(priority),
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 14,
                                            color: AppColors.textDark,
                                          ),
                                        ),
                                      );
                                    }).toList(),
                                    onChanged: _isSubmitting
                                        ? null
                                        : (value) {
                                            setState(() {
                                              _selectedPriority = value!;
                                            });
                                          },
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),

                      // Amount
                      FormTextField(
                        key: _amountFieldKey,
                        label: 'Estimated Bonus Amount',
                        hintText: '0.00',
                        controller: _amountController,
                        enabled: !_isSubmitting,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        validator: _validateAmount,
                      ),

                      // Notes
                      FormTextField(
                        label: 'Additional Notes (Optional)',
                        hintText: 'Add any additional notes here…',
                        controller: _notesController,
                        enabled: !_isSubmitting,
                        maxLines: 3,
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 20),

                // Customer Details Section
                const Text(
                  'Customer Details',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textDark,
                  ),
                ),
                const SizedBox(height: 12),

                AppCard(
                  child: Column(
                    children: [
                      FormTextField(
                        key: _customerNameFieldKey,
                        label: 'Customer Name *',
                        hintText: 'Full name',
                        controller: _customerNameController,
                        enabled: !_isSubmitting,
                        prefixIcon: const Icon(Icons.person),
                        validator: _validateCustomerName,
                      ),
                      FormTextField(
                        key: _customerEmailFieldKey,
                        label: 'Customer Email *',
                        hintText: 'customer@example.com',
                        controller: _customerEmailController,
                        enabled: !_isSubmitting,
                        prefixIcon: const Icon(Icons.email),
                        keyboardType: TextInputType.emailAddress,
                        validator: _validateCustomerEmail,
                      ),
                      FormTextField(
                        key: _customerPhoneFieldKey,
                        label: 'Customer Phone *',
                        hintText: '(123) 456-7890',
                        controller: _customerPhoneController,
                        enabled: !_isSubmitting,
                        prefixIcon: const Icon(Icons.phone),
                        keyboardType: TextInputType.phone,
                        validator: _validateCustomerPhone,
                      ),
                      FormTextField(
                        label: 'Customer Address (Optional)',
                        hintText: 'Street, city, state, ZIP',
                        controller: _customerAddressController,
                        enabled: !_isSubmitting,
                        prefixIcon: const Icon(Icons.location_on),
                        maxLines: 2,
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 20),

                // Evidence Upload Section
                const Text(
                  'Evidence Upload',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textDark,
                  ),
                ),
                const SizedBox(height: 12),

                AppCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Upload photos as evidence (required)',
                        style: TextStyle(
                          fontSize: 14,
                          color: AppColors.textNeutral,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Min: 1 photo, Max: 5 photos',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppColors.textNeutral.withOpacity(0.7),
                        ),
                      ),
                      const SizedBox(height: 12),

                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: _isSubmitting ? null : _pickImages,
                              icon: const Icon(Icons.photo_library),
                              label: const Text('Gallery'),
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 12,
                                ),
                                side: BorderSide(
                                  color: AppColors.primary,
                                  width: 1.5,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: _isSubmitting ? null : _takePhoto,
                              icon: const Icon(Icons.camera_alt),
                              label: const Text('Camera'),
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 12,
                                ),
                                side: BorderSide(
                                  color: AppColors.primary,
                                  width: 1.5,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),

                      const SizedBox(height: 16),

                      // Selected Images
                      if (_selectedImages.isNotEmpty)
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Selected Images:',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            const SizedBox(height: 8),

                            SizedBox(
                              height: 120,
                              child: ListView.builder(
                                scrollDirection: Axis.horizontal,
                                itemCount: _selectedImages.length,
                                itemBuilder: (context, index) {
                                  return Padding(
                                    padding: const EdgeInsets.only(right: 8.0),
                                    child: Stack(
                                      children: [
                                        Container(
                                          width: 120,
                                          height: 120,
                                          decoration: BoxDecoration(
                                            borderRadius: BorderRadius.circular(
                                              8,
                                            ),
                                            border: Border.all(
                                              color: AppColors.border,
                                              width: 1.5,
                                            ),
                                          ),
                                          child: Image.file(
                                            File(_selectedImages[index].path),
                                            fit: BoxFit.cover,
                                            errorBuilder:
                                                (context, error, stackTrace) {
                                                  return Container(
                                                    color: AppColors.background,
                                                    child: const Center(
                                                      child: Icon(
                                                        Icons.error,
                                                        color: AppColors.error,
                                                      ),
                                                    ),
                                                  );
                                                },
                                          ),
                                        ),
                                        Positioned(
                                          top: 4,
                                          right: 4,
                                          child: GestureDetector(
                                            onTap: _isSubmitting
                                                ? null
                                                : () {
                                                    setState(() {
                                                      _selectedImages.removeAt(
                                                        index,
                                                      );
                                                    });
                                                  },
                                            child: Container(
                                              padding: const EdgeInsets.all(4),
                                              decoration: const BoxDecoration(
                                                color: Colors.white,
                                                shape: BoxShape.circle,
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: Colors.black12,
                                                    blurRadius: 4,
                                                  ),
                                                ],
                                              ),
                                              child: const Icon(
                                                Icons.close,
                                                size: 16,
                                                color: AppColors.error,
                                              ),
                                            ),
                                          ),
                                        ),
                                        Positioned(
                                          bottom: 4,
                                          left: 4,
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.black54,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                            child: Text(
                                              '${index + 1}',
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 10,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            ),

                            if (_selectedImages.length < 5)
                              Padding(
                                padding: const EdgeInsets.only(top: 8),
                                child: Text(
                                  'You can add ${5 - _selectedImages.length} more images',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: AppColors.success,
                                  ),
                                ),
                              )
                            else
                              Padding(
                                padding: const EdgeInsets.only(top: 8),
                                child: Text(
                                  'Maximum 5 images reached',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Colors.orange,
                                  ),
                                ),
                              ),
                          ],
                        )
                      else
                        Container(
                          height: 120,
                          decoration: BoxDecoration(
                            border: Border.all(
                              color: AppColors.border,
                              width: 1.5,
                            ),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.image,
                                  size: 48,
                                  color: AppColors.textNeutral,
                                ),
                                SizedBox(height: 8),
                                Text(
                                  'No images selected',
                                  style: TextStyle(
                                    color: AppColors.textNeutral,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),

                const SizedBox(height: 32),

                // Submit Button
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: ElevatedButton(
                    key: const Key('submitTaskButton'),
                    onPressed: _isSubmitting ? null : _submitTask,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primary,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      elevation: 2,
                    ),
                    child: _isSubmitting
                        ? const SizedBox(
                            height: 24,
                            width: 24,
                            child: CircularProgressIndicator(
                              color: AppColors.white,
                              strokeWidth: 3,
                            ),
                          )
                        : const Text(
                            'Submit Task for Approval',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                  ),
                ),

                const SizedBox(height: 16),

                // Cancel Button
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: OutlinedButton(
                    onPressed: _isSubmitting
                        ? null
                        : () => Navigator.pop(context),
                    style: OutlinedButton.styleFrom(
                      side: BorderSide(color: AppColors.border, width: 1.5),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    child: const Text(
                      'Cancel',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textDark,
                      ),
                    ),
                  ),
                ),

                const SizedBox(height: 20),

                // Information Section
                AppCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(
                            Icons.info_outline,
                            color: AppColors.primary,
                            size: 20,
                          ),
                          SizedBox(width: 8),
                          Text(
                            'Important Information',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textDark,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      _buildInfoItem(
                        Icons.check_circle,
                        'Photos are required as evidence for task verification.',
                      ),
                      _buildInfoItem(
                        Icons.check_circle,
                        'Tasks will be reviewed by admin within 24-48 hours.',
                      ),
                      _buildInfoItem(
                        Icons.check_circle,
                        'Cash bonuses are awarded after admin approval.',
                      ),
                      _buildInfoItem(
                        Icons.check_circle,
                        'Keep customer information accurate for follow-up.',
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInfoItem(IconData icon, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: AppColors.success),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 14,
                color: AppColors.textNeutral,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _PendingTaskChoice { retry, discard }
