import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:omi/providers/locale_provider.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/l10n/app_localizations.dart';
import 'package:omi/ui/omi_theme.dart';
import 'package:omi/ui/omi_tokens.dart';
import 'package:omi/utils/l10n_extensions.dart';

import 'about_page.dart';
import 'accents.dart';
import 'next_panel.dart';
import 'app_identity.dart';
import 'archive.dart';
import 'category_backfill.dart';
import 'server_connection_indicator.dart';
import 'conversation_categories.dart';
import 'daily_recaps_page.dart';
import 'folder_picker.dart';
import 'local_goals_page.dart';
import 'local_memories_page.dart';
import 'local_tasks_page.dart';
import 'recording_edit.dart';
import 'archive_search_page.dart';
import 'capture_panel.dart';
import 'cv1_capture.dart';
import 'device_diagnostics_page.dart';
import 'home_shortcuts.dart';
import 'offline_downloads.dart';
import 'offline_recordings_page.dart';
import 'task_editor.dart';
import 'task_reminder_sync.dart';
import 'paired_library.dart';
import 'recording_page.dart';
import 'server_catalog.dart';
import 'server_session.dart';
import 'servers_page.dart';
import 'voice_profiles_page.dart';
import 'voice_index_page.dart';
import 'settings_labels.dart';
import 'watch_recordings.dart';
import 'watch_recordings_page.dart';
import 'watch_source.dart';

class LocalNextApp extends StatelessWidget {
  const LocalNextApp({super.key, this.session, this.shortcuts});
  final NextServerSession? session;
  final NextHomeShortcuts? shortcuts;

  @override
  Widget build(BuildContext context) => ChangeNotifierProvider(
    create: (_) => LocaleProvider(),
    builder: (context, _) => MaterialApp(
      title: nextAppName,
      locale: context.watch<LocaleProvider>().locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: _nextTheme(Brightness.light),
      darkTheme: _nextTheme(Brightness.dark),
      builder: (context, child) {
        OmiColors.active = OmiColors.forBrightness(Theme.of(context).brightness);
        return child!;
      },
      home: _Pairing(session: session, shortcuts: shortcuts),
    ),
  );
}

ThemeData _nextTheme(Brightness brightness) {
  final palette = OmiColors.forBrightness(brightness);
  final theme = buildOmiTheme(brightness: brightness);
  final disabled = Color.alphaBlend(palette.textPrimary.withValues(alpha: .58), palette.surface0);
  final outline = Color.alphaBlend(palette.textPrimary.withValues(alpha: .56), palette.surface0);
  const buttonPadding = EdgeInsets.symmetric(horizontal: 14, vertical: 8);
  final buttonShape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));
  final accent = NextAccent.teal.ink(brightness);
  final onAccent = brightness == Brightness.dark ? Colors.black : Colors.white;
  final fieldBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(12),
    borderSide: BorderSide(color: palette.textPrimary.withValues(alpha: .32)),
  );
  final text = theme.textTheme;
  return theme.copyWith(
    appBarTheme: theme.appBarTheme.copyWith(
      centerTitle: false,
      scrolledUnderElevation: 0,
      titleTextStyle: text.titleLarge?.copyWith(fontSize: 19, fontWeight: FontWeight.w600, letterSpacing: 0),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) && !states.contains(WidgetState.disabled) ? accent : null,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) && !states.contains(WidgetState.disabled)
            ? accent.withValues(alpha: .32)
            : null,
      ),
    ),
    colorScheme: theme.colorScheme.copyWith(
      primary: accent,
      onPrimary: onAccent,
      primaryContainer: Color.alphaBlend(accent.withValues(alpha: .13), palette.surface1),
      onPrimaryContainer: accent,
    ),
    disabledColor: disabled,
    textTheme: text.copyWith(
      titleMedium: text.titleMedium?.copyWith(fontWeight: FontWeight.w600, letterSpacing: 0),
      titleSmall: text.titleSmall?.copyWith(fontSize: 15, fontWeight: FontWeight.w600, letterSpacing: 0),
      bodyMedium: text.bodyMedium?.copyWith(fontSize: 15, letterSpacing: 0, height: 1.35),
      bodySmall: text.bodySmall?.copyWith(fontSize: 13, color: palette.textTertiary, letterSpacing: 0, height: 1.3),
      labelLarge: text.labelLarge?.copyWith(fontWeight: FontWeight.w600, letterSpacing: 0),
      labelMedium: text.labelMedium?.copyWith(fontSize: 13, color: palette.textTertiary, letterSpacing: 0),
      labelSmall: text.labelSmall?.copyWith(fontSize: 12, letterSpacing: 0, height: 1.2),
    ),
    iconTheme: IconThemeData(color: palette.textPrimary),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        padding: buttonPadding,
        shape: buttonShape,
        foregroundColor: palette.textPrimary,
        disabledForegroundColor: disabled,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        shape: buttonShape,
        padding: buttonPadding,
        minimumSize: const Size(48, 40),
        tapTargetSize: MaterialTapTargetSize.padded,
        foregroundColor: palette.textPrimary,
        disabledForegroundColor: disabled,
        side: BorderSide(color: outline),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: buttonShape,
        padding: buttonPadding,
        minimumSize: const Size(48, 40),
        tapTargetSize: MaterialTapTargetSize.padded,
        backgroundColor: accent,
        foregroundColor: onAccent,
        disabledBackgroundColor: palette.surface3,
        disabledForegroundColor: palette.textTertiary,
      ),
    ),
    inputDecorationTheme: theme.inputDecorationTheme.copyWith(
      filled: true,
      fillColor: palette.surface1,
      contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 14),
      border: fieldBorder,
      enabledBorder: fieldBorder,
      focusedBorder: fieldBorder.copyWith(borderSide: BorderSide(width: 2, color: accent)),
      labelStyle: TextStyle(color: palette.textTertiary, letterSpacing: 0),
      hintStyle: TextStyle(color: palette.textTertiary),
    ),
    tabBarTheme: TabBarThemeData(
      labelColor: accent,
      labelStyle: text.titleSmall?.copyWith(letterSpacing: 0, fontWeight: FontWeight.w600),
      unselectedLabelColor: palette.textTertiary,
      indicatorColor: accent,
    ),
  );
}

enum _ArchiveAction { watch, voiceIndex, voices, refresh, offline, folders, select, about }

enum _ArchiveSelectionActivity { move, classify }

class _Pairing extends StatefulWidget {
  const _Pairing({this.session, this.shortcuts});
  final NextServerSession? session;
  final NextHomeShortcuts? shortcuts;
  @override
  State<_Pairing> createState() => _PairingState();
}

class _PairingState extends State<_Pairing> {
  late final NextServerSession session;
  final _reminders = TaskReminderSync();
  final _watch = Platform.isIOS ? WatchRecordings() : null;

  void _openWatch() {
    final watch = _watch;
    if (watch == null) return;
    unawaited(watch.refresh());
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => WatchRecordingsPage(
          inbox: watch,
          servers: {for (final server in session.servers) server.ownerId: server.name},
        ),
      ),
    );
  }

  PairedLibrary? _shown;

  @override
  void initState() {
    super.initState();
    session = widget.session ?? NextServerSession(NextServerCatalog());
    _shown = session.active;
    _reminders.bind(_shown);
    unawaited(_watch?.bind(_shown));
    session.addListener(_changed);
    session.initialize();
  }

  void _changed() {
    if (_shown != session.active) {
      _shown = session.active;
      _reminders.bind(_shown);
      unawaited(_watch?.bind(_shown));
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
    setState(() {});
  }

  @override
  void dispose() {
    session.removeListener(_changed);
    _reminders.dispose();
    _watch?.dispose();
    session.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = session.active;
    if (active == null) {
      final watch = _watch;
      return NextServersPage(
        session: session,
        watchShortcut: watch == null ? null : WatchRecordingsShortcut(inbox: watch, onPressed: _openWatch),
      );
    }
    final named = session.servers.where((entry) => entry.id == session.activeId).firstOrNull;
    return LocalNextLibraryPage(
      key: ObjectKey(active),
      shortcuts: widget.shortcuts,
      library: active,
      reminders: _reminders,
      watch: _watch,
      openWatch: _watch == null ? null : _openWatch,
      serverName: named?.name ?? active.origin.authority,
      pairingBusy: session.busy,
      openServers: () => Navigator.of(
        context,
      ).push(MaterialPageRoute<void>(builder: (_) => NextServersPage(session: session, manager: true))),
    );
  }
}

class LocalNextLibraryPage extends StatefulWidget {
  const LocalNextLibraryPage({
    super.key,
    required this.library,
    this.openServers,
    this.serverName,
    this.pairingBusy = false,
    this.shortcuts,
    this.reminders,
    this.watch,
    this.openWatch,
  });
  final VoidCallback? openServers;
  final String? serverName;
  final bool pairingBusy;
  final NextHomeShortcuts? shortcuts;
  final TaskReminderSync? reminders;
  final WatchRecordings? watch;
  final VoidCallback? openWatch;
  final PairedLibrary library;
  @override
  State<LocalNextLibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LocalNextLibraryPage> with WidgetsBindingObserver {
  var _panel = GlobalKey<NextCapturePanelState>();
  Timer? _heartbeat;
  void _watchServer() {
    _heartbeat?.cancel();
    if (!_foreground) return;
    final paired = widget.library;
    Future<void> check({required bool periodic}) async {
      try {
        await paired.verify();
      } catch (_) {
        return; // The profile check publishes its own connection status.
      }
      if (!mounted || paired != widget.library) return;
      unawaited(_offlineDownloads.sync());
      if (widget.reminders case final reminders?) {
        final title = pairedSettingsLabel(context, 'localReminderTitle');
        unawaited(reminders.sync(paired, title));
      }
      if (_canRefreshRecordings()) await _archive.refreshAfterServerCheck(periodic: periodic);
    }

    unawaited(check(periodic: false));
    _heartbeat = Timer.periodic(const Duration(seconds: 30), (_) => unawaited(check(periodic: true)));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _watchServer();

  late PairedArchiveProvider _archive;
  late NextOfflineDownloads _offlineDownloads;
  bool get _foreground => switch (WidgetsBinding.instance.lifecycleState) {
    null || AppLifecycleState.resumed => true,
    _ => false,
  };
  Map<String, String?>? _selection;
  _ArchiveSelectionActivity? _selectionActivity;
  bool get _selectionBusy => _selectionActivity != null;

  Future<void> _moveSelected() async {
    final library = widget.library;
    final archive = _archive;
    final selected = _selection;
    if (_selectionBusy || selected == null || selected.isEmpty) return;
    setState(() => _selectionActivity = _ArchiveSelectionActivity.move);
    try {
      final destination = await pickLocalFolder(context, library, moving: true);
      if (!mounted || widget.library != library || destination == null) return;
      await library.bulkMoveFolders(selected, destination.folder?.id);
      if (!mounted || widget.library != library) return;
      setState(() => _selection = null);
      archive.refreshAfterArchiveEdit();
    } catch (error) {
      if (mounted && widget.library == library) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(recordingEditError(context, error))));
      }
    } finally {
      if (mounted && widget.library == library) setState(() => _selectionActivity = null);
    }
  }

  Future<void> _classifySelected() async {
    final library = widget.library;
    final selected = _selection;
    if (_selectionBusy || selected == null || selected.isEmpty || selected.length > 8) return;
    setState(() => _selectionActivity = _ArchiveSelectionActivity.classify);
    try {
      final submitted = await runCategoryBackfill(context, library, selected.keys.toList());
      if (mounted && widget.library == library && submitted) {
        setState(() => _selection = null);
        _archive.refreshAfterArchiveEdit();
      }
    } finally {
      if (mounted && widget.library == library) setState(() => _selectionActivity = null);
    }
  }

  void _select(String id) {
    final selection = _selection;
    final row = _archive.rowById(id);
    if (_selectionBusy || selection == null || row == null) return;
    final removing = selection.containsKey(id);
    final limit = widget.library.folderManagementAvailable ? 100 : 8;
    final reason = row.status != ConversationStatus.completed || row.isLocked
        ? 'archiveSelectionUnavailable'
        : selection.length >= limit
        ? (limit == 8 ? 'archiveCategoryLimit' : 'archiveSelectionLimit')
        : null;
    if (!removing && reason != null) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(pairedSettingsLabel(context, reason))));
      return;
    }
    setState(() {
      if (selection.containsKey(id)) {
        selection.remove(id);
      } else {
        selection[id] = row.folderId;
      }
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.shortcuts?.addListener(_queueShortcuts);
    _attach();
  }

  NextCaptureInputs? _inputs;
  bool _shortcutQueued = false;

  void _bindInputs(NextCaptureInputs next) {
    _inputs?.cv1.removeListener(_queueShortcuts);
    setState(() => _inputs = next);
    next.cv1.addListener(_queueShortcuts);
    _queueShortcuts();
  }

  void _queueShortcuts() {
    if (widget.shortcuts == null || _shortcutQueued || !mounted) return;
    _shortcutQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _shortcutQueued = false;
      if (mounted) _syncShortcuts();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _syncShortcuts() {
    final actions = widget.shortcuts!;
    final library = widget.library;
    final inputs = _inputs;
    if (widget.pairingBusy || (!library.verified && _archive.failure == null)) return;
    if (library.audioDelivery && inputs == null) return;
    final l = context.l10n;
    final labels = {
      if (inputs != null) NextHomeAction.device: l.deviceSettings,
      if (library.tasksAvailable) NextHomeAction.task: l.addTask,
      if (inputs?.cv1.intent == Cv1CaptureIntent.recording) NextHomeAction.mute: l.mute,
      if (inputs?.cv1.intent == Cv1CaptureIntent.muted) NextHomeAction.unmute: l.unmute,
    };
    actions.publish(library.audioOwnerId, labels);
    switch (actions.take(library.audioOwnerId, labels.keys.toSet())) {
      case NextHomeAction.device:
        unawaited(
          showNextDevices(context, inputs!, library: library, watch: widget.watch, openWatch: widget.openWatch),
        );
      case NextHomeAction.task:
        unawaited(createLocalTask(context, library));
      case NextHomeAction.mute || NextHomeAction.unmute:
        inputs!.cv1.toggleMute();
      case null:
        break;
    }
  }

  void _attach() {
    _offlineDownloads = NextOfflineDownloads(widget.library, isForeground: () => mounted && _foreground);
    _archive = PairedArchiveProvider(widget.library, canRefreshRecordings: _canRefreshRecordings)
      ..addListener(_changed);
    widget.watch?.onArchived = _archive.refreshAfterRecording;
    _archive.refresh();
    _watchServer();
  }

  bool _canRefreshRecordings() {
    final state = WidgetsBinding.instance.lifecycleState;
    return mounted &&
        _selection == null &&
        (state == null || state == AppLifecycleState.resumed) &&
        ModalRoute.isCurrentOf(context) == true;
  }

  void _changed() => setState(() {});

  @override
  void didUpdateWidget(LocalNextLibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.library != widget.library) {
      _inputs?.cv1.removeListener(_queueShortcuts);
      _inputs = null;
      _panel = GlobalKey<NextCapturePanelState>();
      _selection = null;
      _selectionActivity = null;
      _archive.dispose();
      _offlineDownloads.dispose();
      _attach();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _heartbeat?.cancel();
    widget.shortcuts?.removeListener(_queueShortcuts);
    _inputs?.cv1.removeListener(_queueShortcuts);
    widget.shortcuts?.publish('', {});
    if (widget.watch?.onArchived == _archive.refreshAfterRecording) widget.watch?.onArchived = null;
    _archive.dispose();
    _offlineDownloads.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final library = widget.library;
    _queueShortcuts();
    final archive = _archive;
    final selection = _selection;
    final serverName = widget.serverName ?? library.origin.authority;
    void open(Widget page) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    void openOfflineRecordings() => open(OfflineRecordingsPage(library: library, downloads: _offlineDownloads));
    Future<void> manageFolders() async {
      final choice = await pickLocalFolder(
        context,
        library,
        moving: false,
        onRename: archive.renameFolder,
        onDelete: (id) => archive.refreshAfterArchiveEdit(deletedFolderId: id),
      );
      if (mounted && identical(archive, _archive) && choice != null) await archive.filterFolder(choice.folder);
    }

    final scaler = MediaQuery.textScalerOf(context);
    final width = MediaQuery.sizeOf(context).width;
    final compact = _compactNavigation(context);
    final destinations = [
      if (library.tasksAvailable)
        (Icons.checklist, l.tasks, () => open(LocalTasksPage(library: library, reminders: widget.reminders))),
      if (library.dailyRecapsAvailable)
        (
          Icons.today_outlined,
          width < scaler.scale(500) ? l.recaps : l.dailyRecaps,
          () => open(DailyRecapsPage(library: library)),
        ),
      if (library.memoriesAvailable)
        (
          Icons.bookmarks_outlined,
          pairedSettingsLabel(context, 'memoryTitle'),
          () => open(LocalMemoriesPage(library: library)),
        ),
      if (library.goalsAvailable) (Icons.flag_outlined, l.goals, () => open(LocalGoalsPage(library: library))),
    ];
    return Scaffold(
      bottomNavigationBar: destinations.isEmpty || selection != null
          ? null
          : Material(
              color: OmiColors.surface1,
              child: SafeArea(
                top: false,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final (icon, label, show) in destinations)
                      Expanded(
                        child: Tooltip(
                          message: label,
                          excludeFromSemantics: !compact,
                          child: TextButton(
                            style: TextButton.styleFrom(
                              minimumSize: const Size(48, 52),
                              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 10),
                            ),
                            onPressed: show,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(icon, size: 23),
                                if (!compact) const SizedBox(height: 4),
                                if (!compact)
                                  Text(
                                    label,
                                    style: Theme.of(context).textTheme.labelSmall,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
      appBar: AppBar(
        centerTitle: false,
        toolbarHeight: kToolbarHeight + (MediaQuery.textScalerOf(context).scale(24) - 24).clamp(0.0, 40.0),
        title: InkWell(
          key: const ValueKey('archive-servers'),
          onTap: widget.pairingBusy ? null : widget.openServers,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Cv1HeaderTitle(
                  title: l.conversations,
                  link: _inputs?.connection,
                  openDevices: _inputs == null
                      ? null
                      : () => unawaited(
                          showNextDevices(
                            context,
                            _inputs!,
                            library: library,
                            watch: widget.watch,
                            openWatch: widget.openWatch,
                          ),
                        ),
                ),
                if (widget.openServers != null)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: NextServerIndicator(library: library, name: serverName),
                      ),
                      const Icon(Icons.expand_more, size: 16),
                    ],
                  ),
              ],
            ),
          ),
        ),
        actions: [
          if (library.audioDelivery)
            IconButton(
              key: const ValueKey('next-mobile-settings'),
              tooltip: pairedSettingsLabel(context, 'nextMobileSettings'),
              icon: const Icon(Icons.settings_outlined),
              onPressed: _inputs == null
                  ? null
                  : () => _panel.currentState?.openSettings(
                      openOfflineRecordings: openOfflineRecordings,
                      openWatch: widget.openWatch,
                    ),
            ),
          IconButton(
            tooltip: l.searchConversations,
            icon: const Icon(Icons.search),
            onPressed: () => open(ArchiveSearchPageView(library: library, onEdited: archive.applyEdit)),
          ),
          PopupMenuButton<_ArchiveAction>(
            tooltip: l.moreOptions,
            onSelected: (action) {
              switch (action) {
                case _ArchiveAction.watch:
                  widget.openWatch?.call();
                case _ArchiveAction.voiceIndex:
                  open(VoiceIndexPage(library: library));
                case _ArchiveAction.voices:
                  open(VoiceProfilesPage(library: library));
                case _ArchiveAction.refresh:
                  archive.refresh();
                case _ArchiveAction.offline:
                  openOfflineRecordings();
                case _ArchiveAction.folders:
                  unawaited(manageFolders());
                case _ArchiveAction.select:
                  setState(() => _selection = {});
                case _ArchiveAction.about:
                  open(NextAboutPage(cv1: _inputs?.connection));
              }
            },
            itemBuilder: (context) => [
              if (widget.openWatch != null)
                const PopupMenuItem(value: _ArchiveAction.watch, child: Text('Apple Watch')),
              PopupMenuItem(value: _ArchiveAction.refresh, enabled: !archive.busy, child: Text(l.refresh)),
              PopupMenuItem(
                value: _ArchiveAction.offline,
                child: Text(pairedSettingsLabel(context, 'nextOfflineRecordings')),
              ),
              if (library.voiceProfilesAvailable)
                PopupMenuItem(value: _ArchiveAction.voices, child: Text(pairedSettingsLabel(context, 'voiceProfiles'))),
              if (library.voiceProfilesAvailable)
                PopupMenuItem(
                  value: _ArchiveAction.voiceIndex,
                  child: Text(pairedSettingsLabel(context, 'voiceIndex')),
                ),
              if (library.foldersAvailable)
                PopupMenuItem(
                  value: _ArchiveAction.folders,
                  enabled: !archive.busy && selection == null,
                  child: Text(pairedSettingsLabel(context, 'localManageFolders')),
                ),
              if ((library.folderManagementAvailable || library.categoryBackfill) && selection == null)
                PopupMenuItem(
                  value: _ArchiveAction.select,
                  child: Text(pairedSettingsLabel(context, 'localFolderSelect')),
                ),
              PopupMenuItem(value: _ArchiveAction.about, child: Text(pairedSettingsLabel(context, 'nextAbout'))),
            ],
          ),
        ],
      ),
      body: NextPanelLayout(
        controls: [
          if (library.audioDelivery)
            LocalNextCapturePanel(
              key: _panel,
              library: library,
              serverName: serverName,
              onDelivered: _archive.refreshAfterRecording,
              onInputsReady: _bindInputs,
              openServers: widget.openServers,
              watch: widget.watch,
              openWatch: widget.openWatch,
            )
          else if (widget.watch != null && widget.openWatch != null)
            WatchSource(inbox: widget.watch!, serverName: serverName, openInbox: widget.openWatch),
          if (selection != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(
                spacing: 6,
                children: [
                  ActionChip(
                    label: Text(l.cancel),
                    onPressed: _selectionBusy ? null : () => setState(() => _selection = null),
                  ),
                  if (library.folderManagementAvailable)
                    ActionChip(
                      label: Text('${l.moveToFolder} · ${selection.length}/100'),
                      onPressed: selection.isEmpty || _selectionBusy ? null : _moveSelected,
                    ),
                  if (library.categoryBackfill)
                    ActionChip(
                      label: Text('${pairedSettingsLabel(context, 'categoryBackfillAction')} · ${selection.length}/8'),
                      onPressed: selection.isEmpty || selection.length > 8 || _selectionBusy ? null : _classifySelected,
                    ),
                ],
              ),
            )
          else
            _LibraryToolbar(
              children: [
                if (library.recordingArchive)
                  _LibraryControl(
                    key: const ValueKey('archive-archived'),
                    icon: Icons.archive_outlined,
                    activeIcon: Icons.archive,
                    accent: NextAccent.slate,
                    label: pairedSettingsLabel(context, 'recordingArchive'),
                    selected: archive.archivedOnly,
                    onPressed: archive.busy ? null : () => archive.filterArchived(!archive.archivedOnly),
                  ),
                _LibraryControl(
                  key: const ValueKey('archive-starred'),
                  icon: Icons.star_outline,
                  activeIcon: Icons.star,
                  accent: NextAccent.amber,
                  label: l.starred,
                  selected: archive.starredOnly,
                  onPressed: archive.busy ? null : () => archive.filterStarred(!archive.starredOnly),
                ),
                _LibraryControl(
                  key: const ValueKey('archive-category'),
                  icon: Icons.category_outlined,
                  activeIcon: Icons.category,
                  accent: NextAccent.coral,
                  label: archive.category == null
                      ? l.categories
                      : conversationCategoryLabel(context, archive.category!),
                  selected: archive.category != null,
                  onPressed: archive.busy
                      ? null
                      : () async {
                          final category = await pickConversationCategory(
                            context,
                            current: archive.category,
                            filter: true,
                          );
                          if (mounted && identical(archive, _archive) && category != null) {
                            await archive.filterCategory(category == allConversationCategories ? null : category);
                          }
                        },
                ),
                if (library.voiceProfilesAvailable)
                  _LibraryControl(
                    key: const ValueKey('archive-people'),
                    icon: Icons.people_outline,
                    activeIcon: Icons.people,
                    accent: NextAccent.teal,
                    label: archive.speaker == null
                        ? pairedSettingsLabel(context, 'archivePeople')
                        : archive.speaker == 'self'
                        ? pairedSettingsLabel(context, 'localSpeakerSelf')
                        : archive.speaker == 'unknown'
                        ? pairedSettingsLabel(context, 'archiveUnknownSpeaker')
                        : archive.people.where((p) => p.id == archive.speaker).firstOrNull?.name ??
                              pairedSettingsLabel(context, 'archivePeople'),
                    selected: archive.speaker != null,
                    onPressed: archive.busy
                        ? null
                        : () async {
                            await archive.loadPeople();
                            if (!context.mounted) return;
                            final choice = await showModalBottomSheet<String>(
                              context: context,
                              builder: (context) => SafeArea(
                                child: ListView(
                                  shrinkWrap: true,
                                  children: [
                                    ListTile(
                                      title: Text(pairedSettingsLabel(context, 'archiveAllPeople')),
                                      onTap: () => Navigator.pop(context, 'all'),
                                    ),
                                    ListTile(
                                      title: Text(pairedSettingsLabel(context, 'localSpeakerSelf')),
                                      onTap: () => Navigator.pop(context, 'self'),
                                    ),
                                    ListTile(
                                      title: Text(pairedSettingsLabel(context, 'archiveUnknownSpeaker')),
                                      onTap: () => Navigator.pop(context, 'unknown'),
                                    ),
                                    for (final person in archive.people)
                                      ListTile(
                                        title: Text(person.name),
                                        onTap: () => Navigator.pop(context, person.id),
                                      ),
                                  ],
                                ),
                              ),
                            );
                            if (mounted && identical(archive, _archive) && choice != null) {
                              await archive.filterSpeaker(choice == 'all' ? null : choice);
                            }
                          },
                  ),
                _LibraryControl(
                  key: const ValueKey('archive-visibility'),
                  icon: Icons.tune,
                  activeIcon: Icons.tune,
                  accent: NextAccent.teal,
                  label: l.filters,
                  selected: archive.visibility.active,
                  onPressed: () => archive.changeVisibility(context),
                ),
              ],
            ),
          if (selection == null && archive.folder != null)
            InputChip(
              avatar: const Icon(Icons.folder_outlined, size: 18),
              label: Text(archive.folder!.name, overflow: TextOverflow.ellipsis),
              onPressed: archive.busy ? null : manageFolders,
              onDeleted: archive.busy ? null : () => archive.filterFolder(null),
              deleteButtonTooltipMessage: pairedSettingsLabel(context, 'localAllFolders'),
            ),
          if (library.categoryBackfill && selection != null && selection.length > 8)
            Text(pairedSettingsLabel(context, 'archiveCategoryLimit')),
          if (_selectionActivity == _ArchiveSelectionActivity.classify && selection != null)
            const LinearProgressIndicator(minHeight: 2),
        ],
        body: PairedArchiveFeed(
          archive: _archive,
          errorText: pairingFailureText,
          selection: selection?.keys.toSet(),
          onOpen: selection != null
              ? _select
              : (id) => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => RecordingPage(
                      library: library,
                      id: id,
                      fromSavedRecording: switch (archive.rowById(id)) {
                        final row? => canFollowSavedRecording(row),
                        null => false,
                      },
                      onEdited: archive.applyEdit,
                      onPublished: archive.replacePending,
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}

// Retain full names in tooltips and accessibility when labels cannot fit.
bool _compactNavigation(BuildContext context) =>
    MediaQuery.sizeOf(context).width < MediaQuery.textScalerOf(context).scale(240);

class _LibraryToolbar extends StatelessWidget {
  const _LibraryToolbar({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    child: NextPanel(
      child: LayoutBuilder(
        builder: (context, box) {
          final preferred = MediaQuery.textScalerOf(context).scale(68);
          final compact = _compactNavigation(context);
          final columns = compact || box.maxWidth >= preferred * children.length
              ? children.length
              : (children.length + 1) ~/ 2;
          return Wrap(
            alignment: WrapAlignment.center,
            children: [for (final control in children) SizedBox(width: box.maxWidth / columns, child: control)],
          );
        },
      ),
    ),
  );
}

class _LibraryControl extends StatelessWidget {
  const _LibraryControl({
    super.key,
    required this.icon,
    required this.activeIcon,
    required this.accent,
    required this.label,
    required this.selected,
    required this.onPressed,
  });
  final IconData icon, activeIcon;
  final NextAccent accent;
  final String label;
  final bool selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final compact = _compactNavigation(context);
    final color = onPressed == null
        ? Theme.of(context).disabledColor
        : selected
        ? accent.of(context)
        : OmiColors.textTertiary;
    return Semantics(
      button: true,
      selected: selected,
      child: Tooltip(
        message: label,
        excludeFromSemantics: !compact,
        child: Material(
          color: selected ? accent.tint(context) : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            onTap: onPressed,
            borderRadius: BorderRadius.circular(12),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 1),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(selected ? activeIcon : icon, size: 21, color: color),
                    if (!compact) const SizedBox(height: 4),
                    if (!compact)
                      Text(
                        label,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: color,
                          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
