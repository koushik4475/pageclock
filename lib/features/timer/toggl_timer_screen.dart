import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/engine/stopwatch_engine.dart';
import '../../core/engine/pomodoro_clock.dart';
import '../../core/engine/pomodoro_break_snapshot.dart';
import '../../core/format/formatters.dart';
import '../../core/models/reading_session.dart';
import '../../core/models/subject.dart';
import '../../core/repository/session_repository.dart';
import '../../core/repository/subject_repository.dart';
import '../../core/settings/app_settings.dart';
import '../../core/services/notification_service.dart';
import '../../core/services/completion_sound_service.dart';
import '../../core/services/session_time_edit.dart';
import '../../core/theme/theme_provider.dart';
import '../../main.dart';
import '../../stats/stats_engine.dart';
import '../settings/toggl_settings_screen.dart';
import 'widgets/fullscreen_ambient_focus_screen.dart';
import 'timer_project_options.dart';

final focusTaskDescriptionProvider = StateProvider<String>((ref) => '');
final focusSelectedProjectProvider = StateProvider<String>((ref) => 'General Focus');

/// Dual-Mode Timer Screen matching Toggl Track UI
/// Features:
/// 1. Top Bar: "Timer", "+" Quick add, Fullscreen ambient wave icon, Settings icon
/// 2. Segmented Pill Tab: "List view" vs "Pomodoro"
/// 3. In Pomodoro Mode:
///    - "I'm focusing on..." input pill
///    - Big circular progress ring with remaining countdown (e.g. 25:00)
///    - Sound toggle button
///    - "Start session" primary button
///    - "Pomodoro settings" link
/// 4. In List View Mode:
///    - Getting started progress card
///    - TODAY grouped time entries with restart button
/// 5. Persistent Running Bottom Bar:
///    - Shows live running duration e.g. 0:00:07, description, project, red stop square
class TogglTimerScreen extends ConsumerStatefulWidget {
  const TogglTimerScreen({super.key});

  @override
  ConsumerState<TogglTimerScreen> createState() => _TogglTimerScreenState();
}

class _TogglTimerScreenState extends ConsumerState<TogglTimerScreen> {
  int _selectedMode = 0; // 0: List view, 1: Pomodoro
  late TextEditingController _taskController;
  bool _soundEnabled = true;
  bool _isPomodoroBreak = false;
  bool _isLongBreak = false;
  bool _pomodoroBreakRunning = false;
  int? _customPomodoroFocusTargetMs;
  bool _pomodoroCompletionInProgress = false;
  bool _isFlowOvertime = false;
  bool _flowOvertimeChimePlayed = false;
  int _pomodoroCompletedFocusSessions = 0;
  int _pomodoroBreakDurationMs = 0;
  int _pomodoroBreakRemainingMs = 0;
  int? _pomodoroBreakEndsAtUtcMs;
  Timer? _pomodoroBreakTicker;
  Future<void> _pomodoroPersistenceQueue = Future<void>.value();
  final ValueNotifier<FullscreenPomodoroState> _fullscreenStateNotifier =
      ValueNotifier<FullscreenPomodoroState>(const FullscreenPomodoroState());

  static const _pomodoroBreakStateKey = 'pageclock_pomodoro_break_state_v1';
  static const _pomodoroCompletedSessionsKey = 'pageclock_pomodoro_completed_focus_sessions_v1';
  static const _pomodoroFocusTargetKey = 'pageclock_pomodoro_focus_target_ms_v1';

  bool _projectFallbackScheduled = false;

  void _scheduleProjectFallback() {
    if (_projectFallbackScheduled) return;
    _projectFallbackScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _projectFallbackScheduled = false;
      if (!mounted) return;
      ref.read(focusSelectedProjectProvider.notifier).state = 'General Focus';
      await ref.read(settingsProvider.notifier).update(
            (settings) => settings.copyWith(lastSelectedProject: 'General Focus'),
          );
    });
  }

  @override
  void initState() {
    super.initState();
    final settings = ref.read(settingsProvider);
    _selectedMode = settings.selectedTimerMode;
    _soundEnabled = settings.pomodoroSoundEnabled;
    _taskController = TextEditingController(
      text: ref.read(focusTaskDescriptionProvider),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // StateProvider writes from initState can race with listeners being
      // mounted in the same ProviderScope. Defer the persisted selection
      // until the first frame has completed.
      ref.read(focusSelectedProjectProvider.notifier).state =
          settings.lastSelectedProject;
      unawaited(_restorePomodoroState());
    });
  }

  @override
  void dispose() {
    _pomodoroBreakTicker?.cancel();
    _fullscreenStateNotifier.dispose();
    _taskController.dispose();
    super.dispose();
  }

  void _syncFullscreenState() {
    if (!mounted) return;
    final settings = ref.read(settingsProvider);
    final int? targetMinutes = _customPomodoroFocusTargetMs != null
        ? (_customPomodoroFocusTargetMs! ~/ 60000).clamp(1, 180)
        : (_selectedMode == 1 ? settings.pomodoroFocusMinutes : null);
    final description = _taskController.text.trim();
    final projectName = ref.read(focusSelectedProjectProvider);
    _fullscreenStateNotifier.value = FullscreenPomodoroState(
      isBreak: _isPomodoroBreak,
      breakLabel: _isLongBreak ? 'LONG BREAK' : 'SHORT BREAK',
      targetMinutes: targetMinutes,
      breakRemainingMs: _pomodoroBreakRemainingMs,
      completedSessions: _pomodoroCompletedFocusSessions,
      sessionsPerLongBreak: settings.pomodoroLongBreakInterval,
      isFlowOvertime: _isFlowOvertime,
      description: description.isEmpty ? null : description,
      projectName: projectName,
    );
  }

  Future<void> _showAddEntryModal(
    BuildContext context,
    List<String> availableProjects,
  ) async {
    final result = await showModalBottomSheet<({int mins, String project})>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _AddEntryModal(
        availableProjects: availableProjects,
        initialProject: ref.read(focusSelectedProjectProvider),
      ),
    );
    if (result != null && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Logged ${result.mins} mins for ${result.project}'),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  void _showEditEntryModal(
    BuildContext context,
    ReadingSession session,
    List<String> availableProjects,
  ) {
    var description = session.note ?? '';
    var durationText =
        (session.durationMs / 60000).round().clamp(1, 525600).toString();
    final projects = <String>{
      ...availableProjects,
      session.subjectName,
    }.toList();
    var selectedProject = session.subjectName;
    var editedStartLocal =
        DateTime.fromMillisecondsSinceEpoch(session.startedAtUtc);
    var editedEndLocal = DateTime.fromMillisecondsSinceEpoch(
      session.endedAtUtc ?? session.startedAtUtc,
    );
    var durationWasEdited = false;
    var timesWereEdited = false;
    final canEditDuration = session.endedAtUtc != null;
    final canEditExactTimes =
        canEditDuration &&
        session.pausedTotalMs == 0 &&
        session.pauseIntervals.isEmpty;

    unawaited(
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (sheetContext) => StatefulBuilder(
          builder: (sheetContext, setSheetState) {
            Future<void> pickDate(bool isStart) async {
              final current = isStart ? editedStartLocal : editedEndLocal;
              final picked = await showDatePicker(
                context: sheetContext,
                initialDate: current,
                firstDate: DateTime(2000),
                lastDate: DateTime(2100),
                helpText: isStart ? 'Select start date' : 'Select end date',
              );
              if (picked == null || !sheetContext.mounted) return;
              setSheetState(() {
                final updated = DateTime(
                  picked.year,
                  picked.month,
                  picked.day,
                  current.hour,
                  current.minute,
                  current.second,
                  current.millisecond,
                );
                if (isStart) {
                  editedStartLocal = updated;
                } else {
                  editedEndLocal = updated;
                }
                timesWereEdited = true;
                durationWasEdited = false;
                final activeMs =
                    editedEndLocal.difference(editedStartLocal).inMilliseconds;
                durationText =
                    (activeMs / 60000).round().clamp(0, 1440).toString();
              });
            }

            Future<void> pickTime(bool isStart) async {
              final current = isStart ? editedStartLocal : editedEndLocal;
              final picked = await showTimePicker(
                context: sheetContext,
                initialTime: TimeOfDay.fromDateTime(current),
                helpText: isStart ? 'Select start time' : 'Select end time',
              );
              if (picked == null || !sheetContext.mounted) return;
              setSheetState(() {
                final updated = DateTime(
                  current.year,
                  current.month,
                  current.day,
                  picked.hour,
                  picked.minute,
                );
                if (isStart) {
                  editedStartLocal = updated;
                } else {
                  editedEndLocal = updated;
                }
                timesWereEdited = true;
                durationWasEdited = false;
                final activeMs =
                    editedEndLocal.difference(editedStartLocal).inMilliseconds;
                durationText =
                    (activeMs / 60000).round().clamp(0, 1440).toString();
              });
            }

            final localizations = MaterialLocalizations.of(sheetContext);
            Widget timeControl({
              required Key key,
              required String label,
              required String value,
              required VoidCallback? onPressed,
            }) {
              return OutlinedButton(
                key: key,
                onPressed: onPressed,
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 10,
                  ),
                  alignment: Alignment.centerLeft,
                ),
                child: SizedBox(
                  width: double.infinity,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        label,
                        style: Theme.of(sheetContext).textTheme.labelSmall,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        value,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(sheetContext).textTheme.bodyMedium,
                      ),
                    ],
                  ),
                ),
              );
            }

            return SafeArea(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(
                  20,
                  20,
                  20,
                  MediaQuery.of(sheetContext).viewInsets.bottom + 24,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 520),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Expanded(
                              child: Text(
                                'Edit Time Entry',
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Close editor',
                              onPressed: () => Navigator.pop(sheetContext),
                              icon: const Icon(Icons.close_rounded),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          key: const ValueKey('edit-entry-description'),
                          initialValue: description,
                          onChanged: (value) => description = value,
                          textCapitalization: TextCapitalization.sentences,
                          decoration: const InputDecoration(
                            labelText: 'Description',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          key: const ValueKey('edit-entry-duration'),
                          enabled: canEditDuration,
                          initialValue: durationText,
                          onChanged: (value) {
                            durationText = value;
                            durationWasEdited = true;
                            timesWereEdited = false;
                          },
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          decoration: const InputDecoration(
                            labelText: 'Duration (minutes)',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          canEditExactTimes
                              ? 'Edit the exact local start and end times below, or change duration to keep the original end time.'
                              : session.endedAtUtc == null
                                  ? 'Stop this session before editing its duration or exact start and end times.'
                                  : 'This entry contains pause history. You can adjust its active duration while keeping recorded pauses in place. Exact start and end time editing is disabled.',
                          style: Theme.of(sheetContext).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 14),
                        Text(
                          'START',
                          style: Theme.of(sheetContext).textTheme.labelSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1,
                              ),
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: timeControl(
                                key: const ValueKey('edit-entry-start-date'),
                                label: 'Date',
                                value: localizations.formatMediumDate(
                                  editedStartLocal,
                                ),
                                onPressed: canEditExactTimes
                                    ? () => pickDate(true)
                                    : null,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: timeControl(
                                key: const ValueKey('edit-entry-start-time'),
                                label: 'Time',
                                value: localizations.formatTimeOfDay(
                                  TimeOfDay.fromDateTime(editedStartLocal),
                                ),
                                onPressed: canEditExactTimes
                                    ? () => pickTime(true)
                                    : null,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'END',
                          style: Theme.of(sheetContext).textTheme.labelSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1,
                              ),
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: timeControl(
                                key: const ValueKey('edit-entry-end-date'),
                                label: 'Date',
                                value: localizations.formatMediumDate(
                                  editedEndLocal,
                                ),
                                onPressed: canEditExactTimes
                                    ? () => pickDate(false)
                                    : null,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: timeControl(
                                key: const ValueKey('edit-entry-end-time'),
                                label: 'Time',
                                value: localizations.formatTimeOfDay(
                                  TimeOfDay.fromDateTime(editedEndLocal),
                                ),
                                onPressed: canEditExactTimes
                                    ? () => pickTime(false)
                                    : null,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'PROJECT',
                          style: Theme.of(sheetContext).textTheme.labelSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1,
                              ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: projects.map((project) {
                            final selected = selectedProject == project;
                            return ChoiceChip(
                              label: Text(project),
                              selected: selected,
                              onSelected: (_) =>
                                  setSheetState(() => selectedProject = project),
                            );
                          }).toList(),
                        ),
                        const SizedBox(height: 20),
                        SizedBox(
                          width: double.infinity,
                          height: 48,
                          child: FilledButton(
                            onPressed: () async {
                              final now =
                                  DateTime.now().toUtc().millisecondsSinceEpoch;
                              final descriptionText = description.trim();
                              ReadingSession updated;

                              try {
                                if (timesWereEdited) {
                                  updated = SessionTimeEdit.apply(
                                    session: session,
                                    startLocal: editedStartLocal,
                                    endLocal: editedEndLocal,
                                    updatedAtUtc: now,
                                  );
                                } else if (durationWasEdited) {
                                  if (!canEditDuration) {
                                    ScaffoldMessenger.of(sheetContext).showSnackBar(
                                      const SnackBar(
                                        content: Text(
                                          'Stop this session before editing its duration.',
                                        ),
                                      ),
                                    );
                                    return;
                                  }
                                  final minutes =
                                      int.tryParse(durationText.trim());
                                  if (minutes == null) {
                                    ScaffoldMessenger.of(sheetContext).showSnackBar(
                                      const SnackBar(
                                        content: Text(
                                          'Enter a duration between 1 minute and 24 hours.',
                                        ),
                                      ),
                                    );
                                    return;
                                  }
                                  updated = SessionTimeEdit.applyDuration(
                                    session: session,
                                    durationMs: minutes * 60000,
                                    updatedAtUtc: now,
                                  );
                                } else {
                                  updated = session.copyWith(updatedAt: now);
                                }
                              } on FormatException catch (error) {
                                ScaffoldMessenger.of(sheetContext).showSnackBar(
                                  SnackBar(content: Text(error.message.toString())),
                                );
                                return;
                              } on StateError catch (error) {
                                ScaffoldMessenger.of(sheetContext).showSnackBar(
                                  SnackBar(content: Text(error.message)),
                                );
                                return;
                              }

                              updated = updated.copyWith(
                                subjectId: selectedProject,
                                note: descriptionText,
                                clearNote: descriptionText.isEmpty,
                              );

                              // Dismiss the keyboard before the bottom sheet removes
                              // its editable fields; this avoids a pending caret callback
                              // targeting a detached RenderEditable during route teardown.
                              FocusScope.of(sheetContext).unfocus();
                              await WidgetsBinding.instance.endOfFrame;

                              try {
                                await ref
                                    .read(sessionRepositoryProvider)
                                    .updateSession(updated);
                                if (sheetContext.mounted) {
                                  Navigator.pop(sheetContext);
                                }
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('Time entry updated.'),
                                      behavior: SnackBarBehavior.floating,
                                    ),
                                  );
                                }
                              } catch (_) {
                                if (sheetContext.mounted) {
                                  ScaffoldMessenger.of(sheetContext).showSnackBar(
                                    const SnackBar(
                                      content: Text(
                                        'Could not save this entry. Please try again.',
                                      ),
                                    ),
                                  );
                                }
                              }
                            },
                            child: const Text('Save Changes'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _deleteSessionWithUndo(ReadingSession session) async {
    // Use the screen State's context rather than the list-row context. The
    // row is removed as soon as the repository broadcasts the soft-delete.
    // Capture the repository too, so Undo does not depend on a disposed ref.
    final messenger = ScaffoldMessenger.of(context);
    final repository = ref.read(sessionRepositoryProvider);
    final deletedAt = DateTime.now().toUtc().millisecondsSinceEpoch;

    try {
      await repository.softDeleteSession(session.id, deletedAt: deletedAt);
    } catch (_) {
      if (mounted && messenger.mounted) {
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          const SnackBar(
            content: Text('Could not delete this entry. Please try again.'),
          ),
        );
      }
      return;
    }

    if (!mounted || !messenger.mounted) return;
    // A recent "Time entry updated" snackbar may still be visible. Replace it
    // so the Undo action for this deletion is immediately available.
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: const Text('Time entry deleted.'),
        behavior: SnackBarBehavior.floating,
        action: SnackBarAction(
          label: 'UNDO',
          onPressed: () {
            unawaited(_restoreDeletedSession(
              repository,
              messenger,
              session,
              deletedAt,
            ));
          },
        ),
      ),
    );
  }

  Future<void> _restoreDeletedSession(
    SessionRepository repository,
    ScaffoldMessengerState messenger,
    ReadingSession session,
    int expectedDeletedAt,
  ) async {
    try {
      final restored = await repository.restoreSoftDeletedSession(
        session: session,
        expectedDeletedAt: expectedDeletedAt,
      );
      if (!restored && mounted && messenger.mounted) {
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              'This entry changed after deletion and could not be restored.',
            ),
          ),
        );
      }
    } catch (_) {
      if (mounted && messenger.mounted) {
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          const SnackBar(
            content: Text('Could not restore this entry. Please try again.'),
          ),
        );
      }
    }
  }

  Future<void> _createCustomProjectTag(
    BuildContext context,
    List<String> existingProjects,
  ) async {
    var draft = '';
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        String? error;
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            title: const Text('Create custom tag'),
            content: TextField(
              key: const ValueKey('timer-custom-tag-field'),
              autofocus: true,
              maxLength: 32,
              textCapitalization: TextCapitalization.sentences,
              onChanged: (value) {
                draft = value;
                if (error != null) setDialogState(() => error = null);
              },
              decoration: InputDecoration(
                labelText: 'Tag name',
                hintText: 'e.g. Product design',
                errorText: error,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel'),
              ),
              FilledButton(
                key: const ValueKey('timer-custom-tag-create'),
                onPressed: () {
                  final value = draft.trim();
                  if (value.isEmpty) {
                    setDialogState(() => error = 'Enter a tag name.');
                    return;
                  }
                  if (value.length > 32) {
                    setDialogState(() => error = 'Use 32 characters or fewer.');
                    return;
                  }
                  if (existingProjects.any(
                    (project) => project.toLowerCase() == value.toLowerCase(),
                  )) {
                    setDialogState(
                      () => error = 'A tag with this name already exists.',
                    );
                    return;
                  }
                  Navigator.pop(dialogContext, value);
                },
                child: const Text('Create tag'),
              ),
            ],
          ),
        );
      },
    );

    if (name == null || !mounted) return;
    try {
      await ref.read(subjectRepositoryProvider).saveSubject(
            Subject(
              id: 'timer-tag-${DateTime.now().microsecondsSinceEpoch}',
              name: name,
              color: '#F97316',
            ),
          );
      if (!mounted) return;
      ref.read(focusSelectedProjectProvider.notifier).state = name;
      await ref.read(settingsProvider.notifier).update(
            (settings) => settings.copyWith(lastSelectedProject: name),
          );
      if (context.mounted) Navigator.of(context).pop();
    } on SubjectNameConflictException {
      if (!mounted || !context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('A tag with this name already exists.')),
      );
    } catch (_) {
      if (!mounted || !context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save the custom tag. Please try again.')),
      );
    }
  }

  void _showProjectPicker(BuildContext context, List<String> availableProjects) {
    final settings = ref.read(settingsProvider);
    final stopwatch = ref.read(stopwatchProvider);
    if (settings.pomodoroStrictFocus &&
        stopwatch.isRunning &&
        !_isPomodoroBreak) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text(
              'Strict Focus active — finish or pause session before changing subject',
            ),
          ),
        );
      return;
    }
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final selectedProject = ref.read(focusSelectedProjectProvider);
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: theme.colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        final height = MediaQuery.sizeOf(ctx).height;
        return SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: SizedBox(
                height: (height * 0.76).clamp(280.0, 620.0).toDouble(),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: theme.colorScheme.onSurfaceVariant.withOpacity(0.4),
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        'Choose a focus tag',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Pick General Focus or one of your custom tags.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Expanded(
                        child: ListView.separated(
                          key: const ValueKey('timer-project-options'),
                          padding: EdgeInsets.zero,
                          itemCount: availableProjects.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 4),
                          itemBuilder: (context, index) {
                            final project = availableProjects[index];
                            final isSelected = selectedProject == project;
                            return Material(
                              color: isSelected
                                  ? accent.withOpacity(0.10)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(12),
                              child: ListTile(
                                dense: true,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                leading: Icon(
                                  project == 'General Focus'
                                      ? Icons.center_focus_strong_rounded
                                      : Icons.sell_outlined,
                                  color: accent,
                                ),
                                title: Text(
                                  project,
                                  style: const TextStyle(fontWeight: FontWeight.w600),
                                ),
                                trailing: isSelected
                                    ? Icon(Icons.check_circle_rounded, color: accent)
                                    : null,
                                onTap: () async {
                                  ref.read(focusSelectedProjectProvider.notifier).state =
                                      project;
                                  await ref.read(settingsProvider.notifier).update(
                                        (settings) => settings.copyWith(
                                          lastSelectedProject: project,
                                        ),
                                      );
                                  if (ctx.mounted) Navigator.pop(ctx);
                                },
                              ),
                            );
                          },
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Divider(height: 1),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        key: const ValueKey('timer-create-custom-tag-action'),
                        onPressed: () => _createCustomProjectTag(ctx, availableProjects),
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('Create custom tag'),
                        style: FilledButton.styleFrom(
                          minimumSize: const Size.fromHeight(50),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  String _formatElapsed(int ms) {
    final d = Duration(milliseconds: ms);
    final hours = d.inHours;
    final minutes = d.inMinutes.remainder(60);
    final seconds = d.inSeconds.remainder(60);
    if (hours > 0) {
      return '${hours.toString().padLeft(1, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(1, '0')}:${seconds.toString().padLeft(2, '0')}';
  }


  void _setSelectedMode(int mode) {
    _triggerHaptic();
    final settings = ref.read(settingsProvider);
    final stopwatchState = ref.read(stopwatchProvider);
    var initializedTargetMs = _customPomodoroFocusTargetMs;
    if (mode == 1 &&
        !_isPomodoroBreak &&
        stopwatchState.currentSession != null &&
        stopwatchState.status != StopwatchStatus.idle &&
        initializedTargetMs == null) {
      initializedTargetMs = settings.pomodoroFocusMinutes * 60000;
      _customPomodoroFocusTargetMs = initializedTargetMs;
      unawaited(
        ref.read(sharedPreferencesProvider).setInt(
              _pomodoroFocusTargetKey,
              initializedTargetMs,
            ),
      );
      if (stopwatchState.status == StopwatchStatus.running) {
        final remainingMs = initializedTargetMs - stopwatchState.elapsedMs;
        if (remainingMs > 0) {
          final nowUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
          unawaited(
            NotificationService.instance.schedulePomodoroDeadline(
              deadlineUtcMs: nowUtcMs + remainingMs,
              isBreak: false,
              notificationsEnabled: settings.notificationsEnabled,
              pomodoroNotificationsEnabled: settings.pomodoroNotificationsEnabled,
            ),
          );
        } else if (!settings.pomodoroAllowOvertime) {
          unawaited(_completePomodoroFocus(context));
        }
      }
    }
    setState(() => _selectedMode = mode);
    _syncFullscreenState();
    ref.read(settingsProvider.notifier).update(
          (settings) => settings.copyWith(selectedTimerMode: mode),
        );
  }

  Future<void> _pauseFocusSession() async {
    await ref.read(stopwatchProvider.notifier).pause();
    unawaited(NotificationService.instance.cancelPomodoroDeadline());
    _syncFullscreenState();
  }

  Future<void> _resumeFocusSession() async {
    await ref.read(stopwatchProvider.notifier).resume();
    final state = ref.read(stopwatchProvider);
    final targetMs = _customPomodoroFocusTargetMs;
    if (targetMs != null && targetMs > 0) {
      final remainingMs = targetMs - state.elapsedMs;
      if (remainingMs > 0) {
        final nowUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        final currentSettings = ref.read(settingsProvider);
        unawaited(
          NotificationService.instance.schedulePomodoroDeadline(
            deadlineUtcMs: nowUtcMs + remainingMs,
            isBreak: false,
            notificationsEnabled: currentSettings.notificationsEnabled,
            pomodoroNotificationsEnabled: currentSettings.pomodoroNotificationsEnabled,
          ),
        );
      }
    }
    _syncFullscreenState();
  }

  Future<void> _startNewSession(BuildContext context, {
    required String project,
    required String description,
    int? pomodoroFocusTargetMs,
  }) async {
    if (ref.read(settingsProvider).pomodoroSoundEnabled) {
      unawaited(CompletionSoundService.prepareFromUserGesture());
    }
    final notifier = ref.read(stopwatchProvider.notifier);
    final current = ref.read(stopwatchProvider);
    final settings = ref.read(settingsProvider);
    if (current.currentSession != null &&
        current.status != StopwatchStatus.idle) {
      if (settings.promptRunningEntryOverride) {
        final replace = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('A session is already active'),
            content: const Text('Save the current session and start a new one?'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Keep current'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('Save and start'),
              ),
            ],
          ),
        );
        if (replace != true) return;
      }
      await notifier.stop(minSessionDurationMs: 0, forceSave: true);
    }
    await notifier.start(
      subjectId: project,
      note: description.trim().isEmpty ? null : description.trim(),
    );
    _pomodoroCompletionInProgress = false;
    _isFlowOvertime = false;
    _flowOvertimeChimePlayed = false;
    final effectivePomodoroTargetMs = pomodoroFocusTargetMs ??
        (_selectedMode == 1 ? settings.pomodoroFocusMinutes * 60000 : null);
    if (effectivePomodoroTargetMs != null && effectivePomodoroTargetMs > 0) {
      _customPomodoroFocusTargetMs = effectivePomodoroTargetMs;
      await ref.read(sharedPreferencesProvider).setInt(
        _pomodoroFocusTargetKey,
        effectivePomodoroTargetMs,
      );
      final nowUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      unawaited(
        NotificationService.instance.schedulePomodoroDeadline(
          deadlineUtcMs: nowUtcMs + effectivePomodoroTargetMs,
          isBreak: false,
          notificationsEnabled: settings.notificationsEnabled,
          pomodoroNotificationsEnabled: settings.pomodoroNotificationsEnabled,
        ),
      );
      if (mounted) setState(() {});
    } else {
      await _clearPomodoroFocusTarget();
    }
    _syncFullscreenState();
    _triggerHaptic();
  }

  Future<void> _clearPomodoroFocusTarget() async {
    _customPomodoroFocusTargetMs = null;
    _pomodoroCompletionInProgress = false;
    _isFlowOvertime = false;
    _flowOvertimeChimePlayed = false;
    unawaited(NotificationService.instance.cancelPomodoroDeadline());
    await ref.read(sharedPreferencesProvider).remove(_pomodoroFocusTargetKey);
    if (mounted) setState(() {});
    _syncFullscreenState();
  }

  Future<bool> _stopCurrentSession(BuildContext context) async {
    final state = ref.read(stopwatchProvider);
    if (state.currentSession == null) return false;
    final settings = ref.read(settingsProvider);
    if (settings.pomodoroStrictFocus &&
        state.isRunning &&
        !_isPomodoroBreak) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('End Strict Focus early?'),
          content: const Text(
            'Strict Focus is enabled. Are you sure you want to end this focus session early?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Keep focusing'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('End session'),
            ),
          ],
        ),
      );
      if (confirm != true || !context.mounted) return false;
    }
    final minDurationMs = settings.minSessionSeconds * 1000;
    final notifier = ref.read(stopwatchProvider.notifier);
    // A timer left running overnight is not proof of continuous study.
    // Require an explicit decision instead of silently adding implausible hours.
    if (state.elapsedMs > const Duration(hours: 12).inMilliseconds) {
      final decision = await showDialog<bool>(context: context, builder: (dialog) => AlertDialog(
        title: const Text('Long focus session detected'),
        content: Text('This timer ran for ${_formatElapsed(state.elapsedMs)}. Only save it if you were actively studying. Otherwise discard the session.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, null), child: const Text('Continue timer')),
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Discard')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Save session')),
        ],
      ));
      if (decision == null) return false;
      if (decision == false) {
        await ref.read(stopwatchProvider.notifier).cancel();
        await _clearPomodoroFocusTarget();
        return true;
      }
    }

    if (state.elapsedMs < minDurationMs) {
      final decision = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Short session'),
          content: Text(
            'This session is only ${_formatElapsed(state.elapsedMs)}. Save it anyway or discard it?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, null),
              child: const Text('Continue session'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Discard'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Save anyway'),
            ),
          ],
        ),
      );
      if (decision == null) return false;
      if (decision) {
        await notifier.stop(minSessionDurationMs: minDurationMs, forceSave: true);
      } else {
        await notifier.cancel();
      }
      await _clearPomodoroFocusTarget();
      return true;
    }
    await notifier.stop(minSessionDurationMs: minDurationMs);
    await _clearPomodoroFocusTarget();
    _triggerHaptic();
    return true;
  }


  Future<void> _restorePomodoroState() async {
    final preferences = ref.read(sharedPreferencesProvider);
    await ref.read(stopwatchProvider.notifier).ready;
    if (!mounted) return;
    final activeSession = ref.read(stopwatchProvider);
    final savedFocusTarget = preferences.getInt(_pomodoroFocusTargetKey);
    if (activeSession.currentSession != null && activeSession.status != StopwatchStatus.idle && savedFocusTarget != null && savedFocusTarget > 0) {
      setState(() => _customPomodoroFocusTargetMs = savedFocusTarget);
    } else if (savedFocusTarget != null) {
      await preferences.remove(_pomodoroFocusTargetKey);
    }
    final completedSessions = preferences.getInt(_pomodoroCompletedSessionsKey);
    if (completedSessions != null && completedSessions >= 0) {
      _pomodoroCompletedFocusSessions = completedSessions;
    }

    final snapshot = PomodoroBreakSnapshot.tryParse(
      preferences.getString(_pomodoroBreakStateKey),
    );
    if (snapshot == null || !mounted) return;
    _customPomodoroFocusTargetMs = null;
    await preferences.remove(_pomodoroFocusTargetKey);
    if (!mounted) return;

    final nowUtcMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final remainingMs = snapshot.remainingAt(nowUtcMs);
    setState(() {
      _customPomodoroFocusTargetMs = null;
      _isPomodoroBreak = true;
      _isLongBreak = snapshot.isLongBreak;
      _pomodoroBreakDurationMs = snapshot.durationMs;
      _pomodoroBreakRemainingMs = remainingMs;
      _pomodoroBreakRunning = snapshot.isRunning && remainingMs > 0;
      _pomodoroBreakEndsAtUtcMs =
          snapshot.isRunning ? snapshot.deadlineUtcMs : null;
    });

    if (remainingMs <= 0) {
      _completePomodoroBreak(context);
    } else if (snapshot.isRunning) {
      // Recreate the ticker from the persisted deadline. The deadline, not
      // the number of callbacks, remains the source of truth after a restart.
      _startPomodoroBreak(context);
    }
  }

  Future<void> _persistPomodoroBreakState() {
    final preferences = ref.read(sharedPreferencesProvider);
    final serialized = !_isPomodoroBreak || _pomodoroBreakDurationMs <= 0
        ? null
        : PomodoroBreakSnapshot(
            isLongBreak: _isLongBreak,
            durationMs: _pomodoroBreakDurationMs,
            remainingMs: _pomodoroBreakRemainingMs,
            isRunning: _pomodoroBreakRunning,
            deadlineUtcMs: _pomodoroBreakEndsAtUtcMs,
          ).toJson();

    // Serialize preference writes so a rapid start/pause sequence cannot let
    // an older asynchronous write overwrite the newest break state.
    _pomodoroPersistenceQueue = _pomodoroPersistenceQueue.then((_) async {
      if (serialized == null) {
        await preferences.remove(_pomodoroBreakStateKey);
      } else {
        await preferences.setString(_pomodoroBreakStateKey, serialized);
      }
    }).catchError((Object error) {
      debugPrint('[Pomodoro] Failed to persist break state: $error');
    });
    return _pomodoroPersistenceQueue;
  }

  Future<void> _startCustomPomodoro(BuildContext context) async {
    final minutes = await showDialog<int>(
      context: context,
      builder: (_) => _CustomFocusDurationDialog(
        onStartGesture: () {
          // Prepare browser audio while the Start button's user activation
          // is still active; the dialog result resumes asynchronously.
          if (ref.read(settingsProvider).pomodoroSoundEnabled) {
            unawaited(CompletionSoundService.prepareFromUserGesture());
          }
        },
      ),
    );
    if (minutes == null || !mounted) return;
    await _startNewSession(
      context,
      project: ref.read(focusSelectedProjectProvider),
      description: _taskController.text,
      pomodoroFocusTargetMs: minutes * 60000,
    );
  }

  Future<void> _completePomodoroFocus(
    BuildContext context, {
    bool forceComplete = false,
  }) async {
    if (_pomodoroCompletionInProgress) return;
    final settings = ref.read(settingsProvider);
    final focusTargetMs =
        _customPomodoroFocusTargetMs ?? settings.pomodoroFocusMinutes * 60000;
    final current = ref.read(stopwatchProvider);
    if ((!forceComplete && current.elapsedMs < focusTargetMs) ||
        current.status == StopwatchStatus.idle ||
        (!forceComplete && current.status != StopwatchStatus.running) ||
        _isPomodoroBreak) {
      return;
    }

    // Set the guard before the first await: several ticker updates can arrive
    // while the completed session is being persisted.
    _pomodoroCompletionInProgress = true;
    unawaited(NotificationService.instance.cancelPomodoroDeadline());
    try {
      await ref.read(stopwatchProvider.notifier).stop(
            minSessionDurationMs: 0,
            forceSave: true,
          );
      _customPomodoroFocusTargetMs = null;
      _isFlowOvertime = false;
      _flowOvertimeChimePlayed = false;
      if (!mounted) return;
      await ref.read(sharedPreferencesProvider).remove(_pomodoroFocusTargetKey);
      if (!mounted) return;

      _pomodoroCompletedFocusSessions++;
      await ref.read(sharedPreferencesProvider).setInt(
            _pomodoroCompletedSessionsKey,
            _pomodoroCompletedFocusSessions,
          );
      if (!mounted) return;
      final longBreakDue = settings.pomodoroLongBreakInterval > 0 &&
          _pomodoroCompletedFocusSessions %
                  settings.pomodoroLongBreakInterval ==
              0;
      final breakMinutes = longBreakDue
          ? settings.pomodoroLongBreakMinutes
          : settings.pomodoroShortBreakMinutes;

      setState(() {
        _isPomodoroBreak = true;
        _isLongBreak = longBreakDue;
        _pomodoroBreakDurationMs = breakMinutes * 60000;
        _pomodoroBreakRemainingMs = _pomodoroBreakDurationMs;
        _pomodoroBreakRunning = false;
      });
      _syncFullscreenState();
      await _persistPomodoroBreakState();
      if (!mounted) return;

      unawaited(NotificationService.showPomodoroComplete(
        settings,
        title: 'Focus session complete',
        body: 'Time for a ${longBreakDue ? 'long' : 'short'} break.',
      ));
      if (settings.pomodoroSoundEnabled) {
        HapticFeedback.mediumImpact();
        _playCompletionSoundWithFeedback(context, settings);
      }
      if (settings.pomodoroAutoStart) {
        _startPomodoroBreak(context);
      } else {
        unawaited(_showFocusCompleteDialog(context, longBreakDue));
      }
    } finally {
      // Keep the guard latched while the break is active. A new focus session
      // resets it in _startNewSession.
      if (mounted && !_isPomodoroBreak) {
        _pomodoroCompletionInProgress = false;
      }
    }
  }

  Future<void> _showFocusCompleteDialog(
    BuildContext context,
    bool isLongBreak,
  ) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Nicely done!'),
        content: Text(
          'Your focus session is complete. Take a moment to relax. '
          'Your ${isLongBreak ? 'long' : 'short'} break is ready.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Finish for now'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              if (mounted) _startPomodoroBreak(context);
            },
            child: const Text('Start my break'),
          ),
        ],
      ),
    );
  }

  void _startPomodoroBreak(BuildContext context) {
    if (!_isPomodoroBreak || _pomodoroBreakDurationMs <= 0) return;
    _pomodoroBreakTicker?.cancel();
    // Use an absolute deadline so delayed callbacks (for example after the
    // app resumes from the background) do not make the break run slow.
    _pomodoroBreakEndsAtUtcMs ??= PomodoroClock.deadlineAfter(
      nowUtcMs: DateTime.now().toUtc().millisecondsSinceEpoch,
      remainingMs: _pomodoroBreakRemainingMs,
    );
    setState(() => _pomodoroBreakRunning = true);
    _syncFullscreenState();
    unawaited(_persistPomodoroBreakState());
    final currentSettings = ref.read(settingsProvider);
    unawaited(
      NotificationService.instance.schedulePomodoroDeadline(
        deadlineUtcMs: _pomodoroBreakEndsAtUtcMs!,
        isBreak: true,
        breakLabel: _isLongBreak ? 'LONG BREAK' : 'SHORT BREAK',
        notificationsEnabled: currentSettings.notificationsEnabled,
        pomodoroNotificationsEnabled: currentSettings.pomodoroNotificationsEnabled,
      ),
    );
    _pomodoroBreakTicker = Timer.periodic(
      const Duration(seconds: 1),
      (timer) {
        if (!mounted) {
          timer.cancel();
          return;
        }
        final deadline = _pomodoroBreakEndsAtUtcMs;
        if (deadline == null) {
          timer.cancel();
          return;
        }
        final remaining = PomodoroClock.remaining(
          deadlineUtcMs: deadline,
          nowUtcMs: DateTime.now().toUtc().millisecondsSinceEpoch,
          maximumMs: _pomodoroBreakDurationMs,
        );
        if (remaining <= 0) {
          timer.cancel();
          _pomodoroBreakRemainingMs = 0;
          _pomodoroBreakEndsAtUtcMs = null;
          _completePomodoroBreak(context);
        } else {
          setState(() => _pomodoroBreakRemainingMs = remaining);
          _syncFullscreenState();
        }
      },
    );
  }

  void _pausePomodoroBreak() {
    _pomodoroBreakTicker?.cancel();
    unawaited(NotificationService.instance.cancelPomodoroDeadline());
    final deadline = _pomodoroBreakEndsAtUtcMs;
    if (deadline != null) {
      _pomodoroBreakRemainingMs = PomodoroClock.remaining(
        deadlineUtcMs: deadline,
        nowUtcMs: DateTime.now().toUtc().millisecondsSinceEpoch,
        maximumMs: _pomodoroBreakDurationMs,
      );
    }
    _pomodoroBreakEndsAtUtcMs = null;
    setState(() => _pomodoroBreakRunning = false);
    _syncFullscreenState();
    unawaited(_persistPomodoroBreakState());
  }

  Future<void> _skipPomodoroBreak(BuildContext context) async {
    if (!_isPomodoroBreak) return;
    _pomodoroBreakTicker?.cancel();
    unawaited(NotificationService.instance.cancelPomodoroDeadline());
    _customPomodoroFocusTargetMs = null;
    _isFlowOvertime = false;
    _flowOvertimeChimePlayed = false;
    await ref.read(sharedPreferencesProvider).remove(_pomodoroFocusTargetKey);
    if (!mounted) return;
    setState(() {
      _isPomodoroBreak = false;
      _isLongBreak = false;
      _pomodoroBreakRunning = false;
      _pomodoroBreakDurationMs = 0;
      _pomodoroBreakRemainingMs = 0;
      _pomodoroBreakEndsAtUtcMs = null;
    });
    _syncFullscreenState();
    await _persistPomodoroBreakState();
    if (!mounted) return;
    final state = ref.read(stopwatchProvider);
    if (state.status == StopwatchStatus.idle && state.currentSession == null) {
      await _startNewSession(
        context,
        project: ref.read(focusSelectedProjectProvider),
        description: _taskController.text,
        pomodoroFocusTargetMs: ref.read(settingsProvider).pomodoroFocusMinutes * 60000,
      );
    }
  }

  void _completePomodoroBreak(BuildContext context) {
    final settings = ref.read(settingsProvider);
    final autoStart = settings.pomodoroAutoStartNextFocus;
    unawaited(NotificationService.instance.cancelPomodoroDeadline());
    unawaited(NotificationService.showPomodoroComplete(
      settings,
      title: 'Break complete',
      body: 'Ready for another focus session?',
    ));
    if (settings.pomodoroSoundEnabled) {
      HapticFeedback.mediumImpact();
      _playCompletionSoundWithFeedback(context, settings);
    }
    if (!autoStart) {
      unawaited(_showBreakCompleteDialog(context));
    }
    setState(() {
      _isPomodoroBreak = false;
      _isLongBreak = false;
      _pomodoroBreakRunning = false;
      _pomodoroBreakDurationMs = 0;
      _pomodoroBreakRemainingMs = 0;
      _pomodoroBreakEndsAtUtcMs = null;
      _isFlowOvertime = false;
      _flowOvertimeChimePlayed = false;
    });
    _syncFullscreenState();
    unawaited(_persistPomodoroBreakState());
    final stopwatchState = ref.read(stopwatchProvider);
    if (autoStart &&
        stopwatchState.status == StopwatchStatus.idle &&
        stopwatchState.currentSession == null) {
      _startNewSession(
        context,
        project: ref.read(focusSelectedProjectProvider),
        description: _taskController.text,
        pomodoroFocusTargetMs: settings.pomodoroFocusMinutes * 60000,
      );
    }
  }

  Future<void> _showBreakCompleteDialog(BuildContext context) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Break complete'),
        content: const Text('Ready to focus again?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Finish for now'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              if (mounted) {
                _startNewSession(
                  context,
                  project: ref.read(focusSelectedProjectProvider),
                  description: _taskController.text,
                  pomodoroFocusTargetMs: ref.read(settingsProvider).pomodoroFocusMinutes * 60000,
                );
              }
            },
            child: const Text('Start focusing again'),
          ),
        ],
      ),
    );
  }

  void _triggerHaptic() {
    if (ref.read(settingsProvider).enableHaptics) {
      HapticFeedback.selectionClick();
    }
  }

  void _playCompletionSoundWithFeedback(
    BuildContext context,
    AppSettings settings,
  ) {
    unawaited(CompletionSoundService.play(settings).then((played) {
      if (!played && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'PageClock could not play the completion sound. Check browser sound permissions and tap the sound button to enable audio.',
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }));
  }

  void _togglePomodoroSound() {
    final enabled = !ref.read(settingsProvider).pomodoroSoundEnabled;
    ref.read(settingsProvider.notifier).update(
          (settings) => settings.copyWith(pomodoroSoundEnabled: enabled),
        );
    setState(() => _soundEnabled = enabled);
    if (enabled) {
      HapticFeedback.selectionClick();
      unawaited(CompletionSoundService.prepareFromUserGesture());
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final colorScheme = Theme.of(context).colorScheme;
    final accent = colorScheme.primary;
    final stopwatchState = ref.watch(stopwatchProvider);
    final settings = ref.watch(settingsProvider);
    final allSessions = ref.watch(sessionsStreamProvider).value ?? [];
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    final todayEnd = DateTime(
      todayStart.year,
      todayStart.month,
      todayStart.day + 1,
    );
    final todayFocusSummary = StatsEngine.calculateDailyFocusSummary(
      sessions: allSessions,
      localStart: todayStart,
      localEnd: todayEnd,
      currentSession: stopwatchState.currentSession,
      nowUtcMs: now.toUtc().millisecondsSinceEpoch,
    );
    final todaySessions = todayFocusSummary.completedSessions;
    final todayTotalMs = todayFocusSummary.totalMilliseconds;
    final todayFocusedMsBySessionId = <String, int>{
      for (final session in todaySessions)
        session.id: StatsEngine.activeDurationInLocalRange(
          session,
          todayStart,
          todayEnd,
          nowUtcMs: now.toUtc().millisecondsSinceEpoch,
        ),
    };
    final taskDescription = ref.watch(focusTaskDescriptionProvider);
    final selectedProject = ref.watch(focusSelectedProjectProvider);
    final allSubjectsAsync = ref.watch(allSubjectsProvider);
    final allSubjects = allSubjectsAsync.valueOrNull ?? const [];
    final availableProjects = buildTimerProjectOptions(allSubjects);
    if (allSubjectsAsync.hasValue &&
        ref.read(subjectRepositoryProvider).storageIssue == null &&
        !availableProjects.contains(selectedProject)) {
      _scheduleProjectFallback();
    }
    ref.listen<StopwatchState>(stopwatchProvider, (previous, next) {
      unawaited(
        NotificationService.syncTimer(next, ref.read(settingsProvider)),
      );
      _syncFullscreenState();
      if (_customPomodoroFocusTargetMs == null ||
          _isPomodoroBreak ||
          _pomodoroCompletionInProgress ||
          previous == null) return;
      final focusTargetMs = _customPomodoroFocusTargetMs!;
      final currentSettings = ref.read(settingsProvider);
      // Check the current threshold rather than requiring a single crossing
      // event. This also completes sessions restored after the target elapsed
      // while the app was suspended or the timer view was not visible.
      if (next.elapsedMs >= focusTargetMs &&
          next.status == StopwatchStatus.running) {
        if (currentSettings.pomodoroAllowOvertime) {
          if (!_flowOvertimeChimePlayed) {
            _flowOvertimeChimePlayed = true;
            if (mounted) {
              setState(() => _isFlowOvertime = true);
            }
            if (currentSettings.pomodoroSoundEnabled) {
              HapticFeedback.mediumImpact();
              _playCompletionSoundWithFeedback(context, currentSettings);
            }
            _syncFullscreenState();
          }
        } else {
          unawaited(_completePomodoroFocus(context));
        }
      }
    });
    ref.listen<AppSettings>(settingsProvider, (previous, next) {
      unawaited(
        NotificationService.syncTimer(ref.read(stopwatchProvider), next),
      );
      _syncFullscreenState();
      final reminderChanged = previous == null ||
          previous.notificationsEnabled != next.notificationsEnabled ||
          previous.smartDailyReminder != next.smartDailyReminder ||
          previous.dailyReminderHour != next.dailyReminderHour ||
          previous.dailyReminderMinute != next.dailyReminderMinute;
      if (reminderChanged) {
        unawaited(NotificationService.scheduleDailyReminder(next));
      }
      if (!next.notificationsEnabled || !next.pomodoroNotificationsEnabled) {
        unawaited(NotificationService.instance.cancelPomodoroDeadline());
      }
    });
    final appThemeId = ref.watch(appThemeIdProvider);
    final isSpecial1 = appThemeId == AppThemeId.special1;

    final bgColor = Theme.of(context).scaffoldBackgroundColor;

    final headerIconColor = isSpecial1
        ? Special1Palette.primaryText
        : colorScheme.onSurfaceVariant;

    return Scaffold(
      backgroundColor: bgColor,
      appBar: AppBar(
        backgroundColor: bgColor,
        elevation: 0,
        title: Text(
          'Timer',
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.5,
            color: isSpecial1
                ? Special1Palette.primaryText
                : colorScheme.onSurface,
          ),
        ),
        actions: [
          IconButton(
            icon: Icon(Icons.add_circle_outline_rounded, color: headerIconColor),
            tooltip: 'Add Manual Time Entry',
            onPressed: () => _showAddEntryModal(context, availableProjects),
          ),
          IconButton(
            icon: Icon(Icons.fullscreen_rounded, color: headerIconColor),
            tooltip: 'Mac Retro Flip Clock Mode',
            onPressed: () {
              _syncFullscreenState();
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => AppleMacFlipClockScreen(
                    targetMinutes: _customPomodoroFocusTargetMs != null
                        ? (_customPomodoroFocusTargetMs! ~/ 60000)
                        : (_selectedMode == 1
                            ? settings.pomodoroFocusMinutes
                            : null),
                    description: taskDescription,
                    projectName: selectedProject,
                    isSpecial1: isSpecial1,
                    isBreak: _isPomodoroBreak,
                    breakLabel: _isLongBreak ? 'LONG BREAK' : 'SHORT BREAK',
                    getBreakRemainingMs: () => _pomodoroBreakRemainingMs,
                    isBreakRunning: () => _pomodoroBreakRunning,
                    stateListenable: _fullscreenStateNotifier,
                    onSkipBreak: () => _skipPomodoroBreak(context),
                    onStop: (fullscreenContext) => _stopCurrentSession(fullscreenContext),
                    onTogglePlay: () {
                      if (_isPomodoroBreak) {
                        if (_pomodoroBreakRunning) {
                          _pausePomodoroBreak();
                        } else {
                          _startPomodoroBreak(context);
                        }
                        return;
                      }
                      if (ref.read(stopwatchProvider).status ==
                          StopwatchStatus.running) {
                        unawaited(_pauseFocusSession());
                      } else if (ref.read(stopwatchProvider).status ==
                          StopwatchStatus.paused) {
                        unawaited(_resumeFocusSession());
                      } else {
                        _startNewSession(
                          context,
                          project: selectedProject,
                          description: taskDescription,
                          pomodoroFocusTargetMs: _selectedMode == 1
                              ? settings.pomodoroFocusMinutes * 60000
                              : null,
                        );
                      }
                    },
                  ),
                ),
              );
            },
          ),
          IconButton(
            icon: Icon(Icons.settings_outlined, color: headerIconColor),
            tooltip: 'Settings',
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const TogglSettingsScreen()),
              );
            },
          ),
        ],
      ),
      body: Stack(
        children: [
          // Bottom Organic Pastel Waves for special1
          if (isSpecial1)
            const Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: 180,
              child: CustomPaint(
                painter: Special1WavesPainter(),
              ),
            ),
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Column(
                children: [
                  // Segmented Tabs: List view | Pomodoro
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 42),
                      decoration: BoxDecoration(
                        color: isSpecial1
                            ? Colors.transparent
                            : colorScheme.onSurface.withOpacity(0.08),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: InkWell(
                              onTap: () => _setSelectedMode(0),
                              borderRadius: BorderRadius.circular(10),
                              child: Container(
                                alignment: Alignment.center,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 10,
                                ),
                                decoration: _selectedMode == 0
                                    ? BoxDecoration(
                                        color: isSpecial1
                                            ? Special1Palette.activePill
                                            : colorScheme.surface,
                                        borderRadius: BorderRadius.circular(10),
                                        border: isSpecial1
                                            ? null
                                            : Border.all(
                                                color: accent.withOpacity(0.4),
                                              ),
                                      )
                                    : null,
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    'List view',
                                    maxLines: 1,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w700,
                                      color: _selectedMode == 0
                                          ? (isSpecial1
                                              ? Special1Palette.primaryText
                                              : accent)
                                          : (isSpecial1
                                              ? Special1Palette.secondaryText
                                              : colorScheme.onSurfaceVariant),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          Expanded(
                            child: InkWell(
                              onTap: () => _setSelectedMode(1),
                              borderRadius: BorderRadius.circular(10),
                              child: Container(
                                alignment: Alignment.center,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 10,
                                ),
                                decoration: _selectedMode == 1
                                    ? BoxDecoration(
                                        color: isSpecial1
                                            ? Special1Palette.activePill
                                            : colorScheme.surface,
                                        borderRadius: BorderRadius.circular(10),
                                        border: isSpecial1
                                            ? null
                                            : Border.all(
                                                color: accent.withOpacity(0.4),
                                              ),
                                      )
                                    : null,
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    'Pomodoro',
                                    maxLines: 1,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w700,
                                      color: _selectedMode == 1
                                          ? (isSpecial1
                                              ? Special1Palette.primaryText
                                              : accent)
                                          : (isSpecial1
                                              ? Special1Palette.secondaryText
                                              : colorScheme.onSurfaceVariant),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  // Main View Body
                  Expanded(
                    child: _selectedMode == 1
                        ? _buildPomodoroView(
                            isDark,
                            stopwatchState,
                            isSpecial1,
                            _customPomodoroFocusTargetMs ?? settings.pomodoroFocusMinutes * 60000,
                            colorScheme,
                            accent,
                            selectedProject,
                            availableProjects,
                          )
                        : _buildListView(
                            context,
                            isDark,
                            stopwatchState,
                            isSpecial1,
                            todaySessions,
                            todayFocusedMsBySessionId,
                            settings.groupSimilar,
                            todayTotalMs,
                            settings.dailyGoalMinutes,
                            settings.durationFormat,
                            colorScheme,
                            accent,
                            taskDescription,
                            selectedProject,
                            availableProjects,
                          ),
                  ),

                  // Persistent Running Mini-Player Bottom Bar (like Toggl Track)
                  if (stopwatchState.status == StopwatchStatus.running ||
                      stopwatchState.status == StopwatchStatus.paused)
                    _buildRunningBottomBar(context, isDark, stopwatchState, taskDescription, selectedProject, isSpecial1, colorScheme, accent),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPomodoroView(
    bool isDark,
    StopwatchState stopwatchState,
    bool isSpecial1,
    int focusTargetMs,
    ColorScheme colorScheme,
    Color accent,
    String selectedProject,
    List<String> availableProjects,
  ) {
    final targetMs = focusTargetMs;
    final isFocusOvertime = !_isPomodoroBreak &&
        stopwatchState.status != StopwatchStatus.idle &&
        stopwatchState.elapsedMs >= targetMs;
    final remainingMs = _isPomodoroBreak
        ? _pomodoroBreakRemainingMs
        : (isFocusOvertime
            ? stopwatchState.elapsedMs - targetMs
            : (targetMs - stopwatchState.elapsedMs).clamp(0, targetMs));
    final progress = _isPomodoroBreak
        ? (_pomodoroBreakDurationMs == 0
            ? 0.0
            : (1 -
                    _pomodoroBreakRemainingMs /
                        _pomodoroBreakDurationMs)
                .clamp(0.0, 1.0))
        : (stopwatchState.elapsedMs / targetMs).clamp(0.0, 1.0);

    final settings = ref.watch(settingsProvider);
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final viewportHeight = MediaQuery.sizeOf(context).height;
    final isCompactHeight = viewportHeight < 660;
    final ringSize =
        (viewportHeight * (isCompactHeight ? 0.30 : 0.34)).clamp(160.0, 250.0).toDouble();
    final totalCycleSessions = settings.pomodoroLongBreakInterval.clamp(1, 12);
    final currentCycleSession = _isPomodoroBreak
        ? (_pomodoroCompletedFocusSessions == 0
            ? 1
            : ((_pomodoroCompletedFocusSessions - 1) % totalCycleSessions) + 1)
        : (_pomodoroCompletedFocusSessions % totalCycleSessions) + 1;

    return SingleChildScrollView(
      padding: EdgeInsets.symmetric(
        horizontal: viewportWidth < 360 ? 16 : 24,
        vertical: 16,
      ),
      child: Column(
        children: [
          // "I'm focusing on..." Input Pill
          Container(
            padding: EdgeInsets.symmetric(
              horizontal: viewportWidth < 360 ? 12 : 16,
              vertical: 10,
            ),
            decoration: BoxDecoration(
              color: isSpecial1 ? Colors.white : colorScheme.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: isSpecial1
                    ? Special1Palette.inputBorder
                    : colorScheme.outline.withOpacity(0.4),
              ),
              boxShadow: isSpecial1
                  ? [
                      BoxShadow(
                        color: Colors.black.withOpacity(0.02),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ]
                  : null,
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _taskController,
                    onChanged: (val) {
                      ref.read(focusTaskDescriptionProvider.notifier).state = val;
                      _syncFullscreenState();
                    },
                    style: TextStyle(
                      color: isSpecial1
                          ? Special1Palette.primaryText
                          : colorScheme.onSurface,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                    decoration: InputDecoration(
                      hintText: selectedProject == 'General Focus'
                          ? "I'm focusing on..."
                          : "I'm focusing on $selectedProject...",
                      hintStyle: TextStyle(
                        color: isSpecial1
                            ? Special1Palette.secondaryText
                            : colorScheme.onSurfaceVariant,
                      ),
                      border: InputBorder.none,
                      isDense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                ),
                if (selectedProject != 'General Focus')
                  Flexible(
                    fit: FlexFit.loose,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 6, right: 2),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: viewportWidth < 360 ? 84 : 112,
                        ),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: isDark ? 0.18 : 0.10),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 5,
                            ),
                            child: Text(
                              selectedProject,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: accent,
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                  icon: Icon(
                    Icons.local_offer_outlined,
                    size: 20,
                    color: isSpecial1
                        ? Special1Palette.accentRose
                        : accent,
                  ),
                  tooltip: 'Choose Project',
                  onPressed: () => _showProjectPicker(context, availableProjects),
                ),
              ],
            ),
          ),
          SizedBox(height: isCompactHeight ? 12 : 18),
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 6,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: isSpecial1 ? Colors.white : colorScheme.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: isSpecial1
                        ? Special1Palette.inputBorder
                        : colorScheme.outline.withValues(alpha: 0.35),
                  ),
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Session $currentCycleSession of $totalCycleSessions',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: isSpecial1
                              ? Special1Palette.primaryText
                              : colorScheme.onSurface,
                        ),
                      ),
                      const SizedBox(width: 8),
                      for (var i = 1; i <= totalCycleSessions; i++)
                        Container(
                          width: 7,
                          height: 7,
                          margin: EdgeInsets.only(left: i == 1 ? 0 : 4),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: i <= currentCycleSession
                                ? (isSpecial1
                                    ? Special1Palette.accentRose
                                    : accent)
                                : colorScheme.onSurface.withValues(alpha: 0.2),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (settings.pomodoroStrictFocus)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: (isSpecial1 ? Special1Palette.accentRose : accent)
                        .withValues(alpha: isDark ? 0.16 : 0.10),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: (isSpecial1 ? Special1Palette.accentRose : accent)
                          .withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.lock_outline_rounded,
                        size: 12,
                        color: isSpecial1 ? Special1Palette.accentRose : accent,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'Strict',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color:
                              isSpecial1 ? Special1Palette.accentRose : accent,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
          SizedBox(height: isCompactHeight ? 14 : 24),

          // Circular Ring Progress Timer (Tap to toggle play/pause)
          GestureDetector(
            onTap: () {
              if (_isPomodoroBreak) {
                if (_pomodoroBreakRunning) {
                  _pausePomodoroBreak();
                } else {
                  _startPomodoroBreak(context);
                }
              } else if (stopwatchState.status == StopwatchStatus.running) {
                unawaited(_pauseFocusSession());
              } else if (stopwatchState.status == StopwatchStatus.paused) {
                unawaited(_resumeFocusSession());
              } else {
                _startNewSession(
                  context,
                  project: ref.read(focusSelectedProjectProvider),
                  description: _taskController.text,
                  pomodoroFocusTargetMs: ref.read(settingsProvider).pomodoroFocusMinutes * 60000,
                );
              }
            },
            child: Stack(
              alignment: Alignment.center,
              children: [
                SizedBox(
                  width: ringSize,
                  height: ringSize,
                  child: CircularProgressIndicator(
                    value: progress,
                    strokeWidth: isSpecial1 ? 8 : 5,
                    strokeCap: StrokeCap.round,
                    backgroundColor: isSpecial1
                        ? Special1Palette.ringTrack
                        : colorScheme.outline.withOpacity(0.25),
                    color: isSpecial1
                        ? Special1Palette.accentRose
                        : accent,
                  ),
                ),
                SizedBox(
                  width: ringSize * 0.82,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _isPomodoroBreak
                              ? (_isLongBreak ? 'LONG BREAK' : 'SHORT BREAK')
                              : (isFocusOvertime
                                  ? (_isFlowOvertime ? 'FLOW OVERTIME' : 'OVERTIME')
                                  : (isSpecial1 ? 'Focus' : 'FOCUS INTERVAL')),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: isSpecial1 ? 16 : 11,
                            fontWeight: FontWeight.w700,
                            letterSpacing: isSpecial1 ? 0.2 : 1.5,
                            color: isSpecial1
                                ? Special1Palette.primaryText
                                : accent,
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      SizedBox(
                        width: ringSize * 0.78,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            _formatElapsed(remainingMs),
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 54,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -1.5,
                              fontFeatures: const [FontFeature.tabularFigures()],
                              color: isSpecial1
                                  ? Special1Palette.primaryText
                                  : colorScheme.onSurface,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _isPomodoroBreak
                              ? (_pomodoroBreakRunning
                                  ? 'Break in progress'
                                  : 'Ready for a break?')
                              : (isSpecial1
                                  ? (stopwatchState.status == StopwatchStatus.running
                                      ? 'Focusing...'
                                      : 'Ready?')
                                  : (stopwatchState.status == StopwatchStatus.running
                                      ? 'SESSION ACTIVE'
                                      : 'READY TO FOCUS')),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: isSpecial1 ? 16 : 11,
                            fontWeight: FontWeight.w700,
                            letterSpacing: isSpecial1 ? 0.2 : 1.5,
                            color: isSpecial1
                                ? Special1Palette.secondaryText
                                : accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          SizedBox(height: isCompactHeight ? 16 : 28),

          // Sound Toggle Button (Matching uploaded image light blue circle)
          if (isSpecial1)
            Container(
              width: 44,
              height: 44,
              decoration: const BoxDecoration(
                color: Special1Palette.soundButton,
                shape: BoxShape.circle,
              ),
              child: IconButton(
                padding: EdgeInsets.zero,
                icon: Icon(
                  _soundEnabled ? Icons.volume_up_rounded : Icons.volume_off_rounded,
                  color: Special1Palette.primaryText,
                  size: 20,
                ),
                tooltip: _soundEnabled ? 'Mute Pomodoro Sound' : 'Enable Pomodoro Sound',
                onPressed: _togglePomodoroSound,
              ),
            )
          else
            IconButton(
              icon: Icon(
                _soundEnabled ? Icons.volume_up_outlined : Icons.volume_off_outlined,
                color: _soundEnabled ? accent : colorScheme.onSurfaceVariant,
                size: 26,
              ),
              tooltip: _soundEnabled ? 'Mute Pomodoro Sound' : 'Enable Pomodoro Sound',
              onPressed: _togglePomodoroSound,
            ),
          const SizedBox(height: 20),

          // Big "Start session" Button
          ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: double.infinity,
              minHeight: 52,
            ),
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: isSpecial1
                    ? Special1Palette.accentRose
                    : accent,
                foregroundColor: isSpecial1
                    ? Special1Palette.primaryText
                    : colorScheme.onPrimary,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                elevation: isSpecial1 ? 0 : 4,
              ),
              onPressed: () {
                if (_isPomodoroBreak) {
                  if (_pomodoroBreakRunning) {
                    _pausePomodoroBreak();
                  } else {
                    _startPomodoroBreak(context);
                  }
                } else if (stopwatchState.status == StopwatchStatus.running) {
                  unawaited(_pauseFocusSession());
                } else if (stopwatchState.status == StopwatchStatus.paused) {
                  unawaited(_resumeFocusSession());
                } else {
                  _startNewSession(
                    context,
                    project: ref.read(focusSelectedProjectProvider),
                    description: _taskController.text,
                    pomodoroFocusTargetMs: ref.read(settingsProvider).pomodoroFocusMinutes * 60000,
                  );
                }
              },
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _isPomodoroBreak
                      ? (_pomodoroBreakRunning ? 'Pause break' : 'Start break')
                      : (stopwatchState.status == StopwatchStatus.running
                          ? 'Pause session'
                          : (stopwatchState.status == StopwatchStatus.paused
                              ? 'Resume session'
                              : 'Start session')),
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: isSpecial1 ? Special1Palette.primaryText : colorScheme.onPrimary,
                  ),
                ),
              ),
            ),
          ),
          if (isFocusOvertime && settings.pomodoroAllowOvertime) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.coffee_rounded),
                label: const Text('Take break'),
                onPressed: () =>
                    _completePomodoroFocus(context, forceComplete: true),
              ),
            ),
          ],
          if (_isPomodoroBreak) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.skip_next_rounded),
                label: Text(_isLongBreak ? 'Skip long break' : 'Skip short break'),
                onPressed: () => _skipPomodoroBreak(context),
              ),
            ),
            const SizedBox(height: 8),
          ],
          const SizedBox(height: 16),

          // "Pomodoro settings ▶" Link
          TextButton(
            onPressed: () => _startCustomPomodoro(context),
            child: const FittedBox(
              fit: BoxFit.scaleDown,
              child: Text('Set custom focus time', maxLines: 1),
            ),
          ),
          TextButton(
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const TogglSettingsScreen()),
              );
            },
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Pomodoro settings',
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: isSpecial1
                          ? Special1Palette.primaryText
                          : accent,
                    ),
                  ),
                  if (isSpecial1) ...[
                    const SizedBox(width: 4),
                    const Icon(Icons.arrow_right_rounded, size: 20, color: Special1Palette.primaryText),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildListView(
    BuildContext context,
    bool isDark,
    StopwatchState stopwatchState,
    bool isSpecial1,
    List<ReadingSession> todaySessions,
    Map<String, int> todayFocusedMsBySessionId,
    bool groupSimilar,
    int todayTotalMs,
    int dailyGoalMinutes,
    String durationFormat,
    ColorScheme colorScheme,
    Color accent,
    String taskDescription,
    String selectedProject,
    List<String> availableProjects,
  ) {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_isPomodoroBreak) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: colorScheme.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: accent.withOpacity(0.45)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          _isLongBreak ? 'LONG BREAK' : 'SHORT BREAK',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: accent,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 1,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _formatElapsed(_pomodoroBreakRemainingMs),
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _pomodoroBreakRunning
                            ? _pausePomodoroBreak
                            : () => _startPomodoroBreak(context),
                        icon: Icon(
                          _pomodoroBreakRunning
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                        ),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            _pomodoroBreakRunning ? 'Pause break' : 'Start break',
                            maxLines: 1,
                          ),
                        ),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => _skipPomodoroBreak(context),
                        icon: const Icon(Icons.skip_next_rounded),
                        label: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            _isLongBreak ? 'Skip long break' : 'Skip short break',
                            maxLines: 1,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
          ],
          // Daily focus goal reflects actual tracked time, including
          // the currently running session, instead of a static onboarding value.
          Builder(
            builder: (context) {
              final goalMinutes = dailyGoalMinutes.clamp(1, 1440).toInt();
              final goalMs = goalMinutes * 60 * 1000;
              final progress = (todayTotalMs / goalMs).clamp(0.0, 1.0).toDouble();
              final percent = (progress * 100).round();
              final remainingMs = (goalMs - todayTotalMs).clamp(0, goalMs).toInt();
              final achieved = todayTotalMs >= goalMs;
              return Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: colorScheme.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: colorScheme.outline),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            'Daily focus goal',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: colorScheme.onSurface,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '$percent%',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w800,
                            color: accent,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: progress,
                        minHeight: 6,
                        backgroundColor: colorScheme.outline.withOpacity(0.22),
                        color: accent,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '${(todayTotalMs / 60000).floor()} / $goalMinutes min tracked',
                      style: TextStyle(
                        fontSize: 11,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      achieved
                          ? 'Daily goal achieved. Great work!'
                          : '${AppFormatters.formatDuration(remainingMs, format: durationFormat)} left to reach your goal.',
                      style: TextStyle(
                        fontSize: 11,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 24),

          // TODAY Header
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  'TODAY',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1.0,
                    color: colorScheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  AppFormatters.formatDuration(todayTotalMs, format: durationFormat),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          if (todaySessions.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(22),
              decoration: BoxDecoration(
                color: colorScheme.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: colorScheme.outline),
              ),
              child: Column(
                children: [
                  Icon(
                    Icons.menu_book_outlined,
                    size: 28,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'No reading sessions today',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Start a focus session to see your progress and recent activity here.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: stopwatchState.status == StopwatchStatus.idle
                        ? () => _startNewSession(
                              context,
                              project: selectedProject,
                              description: taskDescription.trim().isEmpty
                                  ? 'Reading session'
                                  : taskDescription,
                            )
                        : () => setState(() => _selectedMode = 1),
                    icon: Icon(
                      stopwatchState.status == StopwatchStatus.idle
                          ? Icons.play_arrow_rounded
                          : Icons.timer_rounded,
                    ),
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        stopwatchState.status == StopwatchStatus.idle
                            ? 'Start focus session'
                            : 'View active session',
                        maxLines: 1,
                      ),
                    ),
                  ),
                ],
              ),
            )
          else
            ..._buildTodaySessionCards(
              context,
              todaySessions,
              groupSimilar: groupSimilar,
              isDark: isDark,
              durationFormat: durationFormat,
              availableProjects: availableProjects,
              focusedMsBySessionId: todayFocusedMsBySessionId,
            ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }


  List<Widget> _buildTodaySessionCards(
    BuildContext context,
    List<ReadingSession> sessions, {
    required bool groupSimilar,
    required bool isDark,
    required String durationFormat,
    required List<String> availableProjects,
    required Map<String, int> focusedMsBySessionId,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final accent = colorScheme.primary;
    final groups = <String, List<ReadingSession>>{};
    for (final session in sessions) {
      final key = groupSimilar
          ? '${session.subjectId ?? 'General Focus'}|${session.note ?? ''}'
          : session.id;
      groups.putIfAbsent(key, () => []).add(session);
    }
    return groups.values.map((group) {
      final latest = group.first;
      final durationMs =
          group.fold<int>(
        0,
        (sum, session) => sum + (focusedMsBySessionId[session.id] ?? 0),
      );
      final description = latest.note ?? '';
      final project = latest.subjectName;
      final title = description.isEmpty ? project : description;
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: colorScheme.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: colorScheme.outline,
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: colorScheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      group.length > 1
                          ? '$project • ${group.length} similar entries'
                          : project,
                      style: TextStyle(
                        fontSize: 11,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Text(
                AppFormatters.formatDuration(durationMs, format: durationFormat),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: colorScheme.onSurface,
                ),
              ),
              if (group.length == 1 && latest.endedAtUtc != null)
                PopupMenuButton<String>(
                  tooltip: 'Entry actions',
                  onSelected: (action) {
                    if (action == 'edit') {
                      _showEditEntryModal(context, latest, availableProjects);
                    } else if (action == 'delete') {
                      unawaited(_deleteSessionWithUndo(latest));
                    }
                  },
                  itemBuilder: (context) => const [
                    PopupMenuItem(
                      value: 'edit',
                      child: Text('Edit entry'),
                    ),
                    PopupMenuItem(
                      value: 'delete',
                      child: Text('Delete entry'),
                    ),
                  ],
                ),
              IconButton(
                tooltip: 'Start this session again',
                icon: Icon(
                  Icons.play_arrow_rounded,
                  color: accent,
                ),
                onPressed: () {
                  ref.read(focusTaskDescriptionProvider.notifier).state =
                      description;
                  ref.read(focusSelectedProjectProvider.notifier).state =
                      project;
                  _taskController.text = description;
                  _startNewSession(
                    context,
                    project: project,
                    description: description,
                  );
                },
              ),
            ],
          ),
        ),
      );
    }).toList();
  }

  Widget _buildRunningBottomBar(
    BuildContext context,
    bool isDark,
    StopwatchState stopwatchState,
    String description,
    String project,
    bool isSpecial1,
    ColorScheme colorScheme,
    Color accent,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: isSpecial1
            ? Special1Palette.background
            : colorScheme.surface,
        border: Border(
          top: BorderSide(
            color: isSpecial1
                ? Special1Palette.inputBorder
                : colorScheme.outline,
          ),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.08),
            blurRadius: 10,
            offset: const Offset(0, -3),
          ),
        ],
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _formatElapsed(stopwatchState.elapsedMs),
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: isSpecial1
                          ? Special1Palette.primaryText
                          : colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  InkWell(
                    onTap: () => _editRunningDescription(context, description),
                    borderRadius: BorderRadius.circular(6),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        description.isNotEmpty ? description : '+ Add description',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: description.isNotEmpty
                              ? (isSpecial1
                                  ? Special1Palette.primaryText
                                  : colorScheme.onSurface)
                              : (isSpecial1
                                  ? Special1Palette.secondaryText
                                  : accent),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          color: isSpecial1
                              ? Special1Palette.accentRose
                              : accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          project,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: isSpecial1
                                ? Special1Palette.secondaryText
                                : colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            // Stop Button (matching uploaded image pastel rose button)
            InkWell(
              onTap: () => _stopCurrentSession(context),
              borderRadius: BorderRadius.circular(24),
              child: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: isSpecial1
                      ? Special1Palette.stopButton
                      : colorScheme.error,
                  shape: BoxShape.circle,
                ),
                child: Center(
                  child: Container(
                    width: 14,
                    height: 14,
                    decoration: BoxDecoration(
                      color: isSpecial1
                          ? Special1Palette.primaryText
                          : colorScheme.onError,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
  Future<void> _editRunningDescription(
    BuildContext context,
    String currentDescription,
  ) async {
    final controller = TextEditingController(text: currentDescription);
    final updated = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Session description'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(
            labelText: 'Description',
            hintText: 'What are you working on?',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (val) => Navigator.pop(dialogContext, val.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    if (updated == null || !mounted) return;
    ref.read(focusTaskDescriptionProvider.notifier).state = updated;
    _taskController.text = updated;
  }
}

class _AddEntryModal extends ConsumerStatefulWidget {
  const _AddEntryModal({
    required this.availableProjects,
    required this.initialProject,
  });

  final List<String> availableProjects;
  final String initialProject;

  @override
  ConsumerState<_AddEntryModal> createState() => _AddEntryModalState();
}

class _AddEntryModalState extends ConsumerState<_AddEntryModal> {
  late final TextEditingController _descController;
  late final TextEditingController _minsController;
  late String _selectedProj;
  String? _durationError;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _descController = TextEditingController();
    _minsController = TextEditingController(text: '30');
    _selectedProj = widget.availableProjects.contains(widget.initialProject)
        ? widget.initialProject
        : 'General Focus';
  }

  @override
  void dispose() {
    _descController.dispose();
    _minsController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final mins = int.tryParse(_minsController.text.trim());
    if (mins == null || mins <= 0 || mins > 1440) {
      setState(() {
        _durationError = 'Enter a duration between 1 minute and 24 hours.';
      });
      return;
    }

    setState(() {
      _saving = true;
      _durationError = null;
    });

    final desc = _descController.text.trim();
    final now = DateTime.now();
    final durationMs = mins * 60 * 1000;
    final session = ReadingSession(
      id: now.microsecondsSinceEpoch.toString(),
      startedAtUtc:
          now.subtract(Duration(milliseconds: durationMs)).millisecondsSinceEpoch,
      endedAtUtc: now.millisecondsSinceEpoch,
      durationMs: durationMs,
      tzOffsetMin: now.timeZoneOffset.inMinutes,
      subjectId: _selectedProj,
      note: desc.isNotEmpty ? desc : 'Manual Time Log',
      source: 'manual',
      createdAt: now.millisecondsSinceEpoch,
      updatedAt: now.millisecondsSinceEpoch,
    );

    FocusScope.of(context).unfocus();
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;

    try {
      await ref.read(sessionRepositoryProvider).saveSession(session);
      if (mounted) {
        Navigator.pop(context, (mins: mins, project: _selectedProj));
      }
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save session: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          20,
          20,
          MediaQuery.of(context).viewInsets.bottom + 24,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Add Time Entry',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close',
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _descController,
                  autofocus: true,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: const InputDecoration(
                    labelText: 'Description',
                    hintText: 'What did you work on?',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _minsController,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  onChanged: (_) {
                    if (_durationError != null) {
                      setState(() => _durationError = null);
                    }
                  },
                  decoration: InputDecoration(
                    labelText: 'Duration (minutes)',
                    errorText: _durationError,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  'PROJECT',
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: widget.availableProjects.map((proj) {
                    final isSel = _selectedProj == proj;
                    return ChoiceChip(
                      label: Text(proj),
                      selected: isSel,
                      onSelected: (val) {
                        if (val) {
                          setState(() => _selectedProj = proj);
                        }
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: FilledButton(
                    onPressed: _saving ? null : _save,
                    child: const Text('Save Entry'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Owns its input controller for the full route/widget lifetime. A dialog's
/// reverse transition can outlive showDialog's result future, so a controller
/// created in the caller must not be disposed immediately after that future
/// completes while the exiting TextField may still be mounted.
class _CustomFocusDurationDialog extends StatefulWidget {
  const _CustomFocusDurationDialog({required this.onStartGesture});

  final VoidCallback onStartGesture;

  @override
  State<_CustomFocusDurationDialog> createState() =>
      _CustomFocusDurationDialogState();
}

class _CustomFocusDurationDialogState
    extends State<_CustomFocusDurationDialog> {
  late final TextEditingController _minutesController;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _minutesController = TextEditingController(text: '45');
  }

  @override
  void dispose() {
    _minutesController.dispose();
    super.dispose();
  }

  void _start() {
    final minutes = int.tryParse(_minutesController.text.trim());
    if (minutes == null || minutes < 1 || minutes > 180) {
      setState(() {
        _errorText = 'Enter a duration between 1 and 180 minutes.';
      });
      return;
    }
    widget.onStartGesture();
    Navigator.of(context).pop(minutes);
  }

  @override
  Widget build(BuildContext context) {
    const presets = [15, 25, 45, 60, 90];
    return AlertDialog(
      title: const Text('Custom focus duration'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: presets
                  .map(
                    (minutes) => ActionChip(
                      label: Text('${minutes}m'),
                      onPressed: () {
                        _minutesController.text = '$minutes';
                        if (_errorText != null) {
                          setState(() => _errorText = null);
                        }
                      },
                    ),
                  )
                  .toList(),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _minutesController,
              autofocus: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              onChanged: (_) {
                if (_errorText != null) {
                  setState(() => _errorText = null);
                }
              },
              decoration: InputDecoration(
                labelText: 'Minutes',
                errorText: _errorText,
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (_) => _start(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _start, child: const Text('Start')),
      ],
    );
  }
}
