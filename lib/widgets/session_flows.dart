/// Session-level dialog flows shared by the Sessions tab, the session
/// detail screen, and the Live tab's rename action. The generic prompts
/// live in `widgets/dialogs.dart`; the store calls go through
/// `services/session_store.dart`.
library;

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../services/session_store.dart';
import '../utils/format.dart';
import 'dialogs.dart';
import 'snackbars.dart';

enum _SessionMutation { rename, notes, delete }

extension on _SessionMutation {
  String get errorTitle => switch (this) {
    .rename => 'Failed to rename session',
    .notes => 'Failed to edit session notes',
    .delete => 'Failed to delete session',
  };
}

/// Run a session edit after its prompt. True means the mutation completed;
/// cancellation, invalid rename input, and failure all return false so delete's
/// caller never pops after a failed deletion.
Future<bool> _sessionMutationFlow(
  BuildContext context,
  _SessionMutation action, {
  required String sessionId,
  String currentName = '',
  String currentNotes = '',
  String renameTitle = 'Rename session',
}) async {
  final store = context.read<SessionStore>();
  try {
    switch (action) {
      case .rename:
        final newName = (await showTextPrompt(
          context,
          title: renameTitle,
          label: 'Session name',
          initial: currentName,
        ))?.trim();
        if (newName == null || newName.isEmpty) return false;
        await store.renameSession(sessionId, newName);
      case .notes:
        final newNotes = await showTextPrompt(
          context,
          title: 'Edit notes',
          label: 'Notes',
          initial: currentNotes,
          maxLines: 5,
        );
        if (newNotes == null) return false;
        await store.setSessionNotes(sessionId, newNotes);
      case .delete:
        // An empty name would render as Delete ""? — use the shared title.
        if (!await showDeleteConfirm(
          context,
          what: currentName.isEmpty ? untitledSessionName : currentName,
        )) {
          return false;
        }
        await store.deleteSession(sessionId);
    }
    return true;
  } catch (error) {
    if (context.mounted) {
      showErrorSnackBar(
        ScaffoldMessenger.of(context),
        '${action.errorTitle}: $error',
      );
    }
    return false;
  }
}

/// Rename-a-session flow. Callers relying on reactive session streams need
/// no further refresh.
Future<void> renameSessionFlow(
  BuildContext context, {
  required String sessionId,
  required String currentName,
  String title = 'Rename session',
}) => _sessionMutationFlow(
  context,
  .rename,
  sessionId: sessionId,
  currentName: currentName,
  renameTitle: title,
);

Future<void> notesSessionFlow(
  BuildContext context, {
  required String sessionId,
  required String currentNotes,
}) => _sessionMutationFlow(
  context,
  .notes,
  sessionId: sessionId,
  currentNotes: currentNotes,
);

/// Delete-a-session flow. Returns true only when the session was deleted.
Future<bool> deleteSessionFlow(
  BuildContext context, {
  required String sessionId,
  required String name,
}) => _sessionMutationFlow(
  context,
  .delete,
  sessionId: sessionId,
  currentName: name,
);
