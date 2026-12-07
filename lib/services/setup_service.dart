import 'dart:async' show unawaited;

import '../models/board_session.dart';
import 'account_reset_service.dart';
import 'ai_guard.dart';
import 'auth_service.dart';
import 'council_client.dart';
import 'council_service.dart';
import 'db.dart';
import 'setup_rebuild_intent.dart';
import 'sync_service.dart';
import 'setup_draft_store.dart';
import 'entitlement_service.dart';
import 'model_output_guard.dart';
import 'telemetry_service.dart';
import 'package:sqflite/sqflite.dart';

/// D-032: orchestrates the single continuous setup conversation — one
/// `setup`-typed [BoardSession] (D-148) that produces six tiered
/// categories (D-038), habits per category (D-039), three foundational
/// essences (D-007/D-145), and the closing vision statement (D-042). The
/// screen calls these methods and renders state; no SQL or prompt
/// construction lives in the screen (D-024).
class SetupService {
  SetupService(
      {CouncilService? council,
      DatabaseHelper? db,
      CouncilClient? client,
      SyncService? sync,
      AuthService? auth,
      AccountResetService? accountReset,
      SetupDraftStore? drafts,
      TelemetryService? telemetry})
      : _council = council ?? CouncilService.instance,
        _db = db ?? DatabaseHelper.instance,
        _client = client ?? CouncilClient.instance,
        _sync = sync ?? SyncService.instance,
        _auth = auth ?? AuthService.instance,
        _telemetryOverride = telemetry,
        drafts = drafts ?? SetupDraftStore(db: db);

  static final SetupService instance = SetupService();

  final CouncilService _council;
  final DatabaseHelper _db;
  final CouncilClient _client;
  final SyncService _sync;
  final AuthService _auth;
  // Resolved on use rather than in the initializer list, so an instance
  // created before this dependency existed (a live singleton across a hot
  // reload) still reaches the shared telemetry service instead of null.
  final TelemetryService? _telemetryOverride;
  TelemetryService get _telemetry =>
      _telemetryOverride ?? TelemetryService.instance;

  final SetupDraftStore drafts;
  CouncilService get council => _council;
  DatabaseHelper get localDb => _db;
  AuthService get auth => _auth;
  EntitlementService get entitlement => EntitlementService.instance;
  Future<Map<String, dynamic>?> loadDraft() async {
    final uid = _auth.currentUid;
    return uid == null ? null : drafts.load(uid);
  }

  /// D-001: resume the account's local draft before requiring cloud access.
  /// Missing local data never revokes credentials or deletes an anonymous user.
  Future<BoardSession> startOrResumeSetup() async {
    // Checked directly against the category rows themselves — "at least
    // one category isn't a placeholder" — rather than reusing
    // queryLaunchSetup()'s "exactly 6 Empty% rows" count, which assumes
    // populateCategory() has already seeded the defaults. A database that
    // hasn't been seeded at all (rows.isEmpty) must read the same as one
    // that's still all placeholders: no real pyramid either way.
    final rows = await _db.queryCategories();
    final hasRealLocalPyramid = rows.any(
        (r) => !(r[DatabaseHelper.columnCat] as String).startsWith('Empty'));

    // D-177: a deliberate "Set up again" must not be mistaken for a
    // reinstall. Consumed once, before any cloud read, so the restore path
    // below cannot resurrect the pyramid the user just confirmed erasing.
    final rebuilding = await SetupRebuildIntent.instance.consume();

    final uid = _auth.currentUid;
    if (uid != null) {
      final local = await drafts.load(uid);
      if (local != null && local['state']['phase'] != 'finished') {
        // An account switch can recover a fuller cloud draft after this
        // device has already cached the destination account's shorter draft.
        // Compare before returning the local copy so the recovered work is
        // visible immediately and never gets hidden by stale local state.
        final active =
            await _council.getActiveSession(type: BoardSessionType.setup);
        if (active != null) {
          final remote = await drafts.loadRemote(uid, active.sessionId);
          if (remote != null &&
              SetupDraftStore.progressOf(remote) >
                  SetupDraftStore.progressOf(local)) {
            await drafts.save(
              uid,
              SetupDraftStore.decodeSession(
                  Map<String, dynamic>.from(remote['session'])),
              Map<String, dynamic>.from(remote['state']),
            );
            return SetupDraftStore.decodeSession(
                Map<String, dynamic>.from(remote['session']));
          }
        }
        return SetupDraftStore.decodeSession(
            Map<String, dynamic>.from(local['session']));
      }
    }

    final active =
        await _council.getActiveSession(type: BoardSessionType.setup);
    if (active != null) {
      if (uid != null) await drafts.recover(uid, active.sessionId);
      return active;
    }

    if (!rebuilding && !hasRealLocalPyramid && uid != null && !_auth.isAnonymous) {
      final completed = await drafts.recoverCompletion(uid);
      if (completed != null && completed['state']['phase'] != 'finished')
        return SetupDraftStore.decodeSession(
            Map<String, dynamic>.from(completed['session']));
      if (await _sync.restoreFromCloud(uid))
        throw SetupAlreadyCompleteException();
    }

    if (!rebuilding && hasRealLocalPyramid && await _council.hasEverCreatedSetupSession()) {
      throw SetupAlreadyCompleteException();
    }

    final session = await _council.createSession(type: BoardSessionType.setup);
    // D-165: the funnel's "setup started" step — only a brand-new session,
    // never a resume.
    unawaited(_telemetry.event('setup_begin'));
    return session;
  }

  /// D-112: whether the signed-in account already holds a completed pyramid
  /// — the case where finishing setup must ask which pyramid to keep.
  Future<bool> currentAccountHasPyramid() async {
    final uid = _auth.currentUid;
    return uid != null && await drafts.isSetupComplete(uid);
  }

  /// D-112: the person explicitly chose the pyramid they just built over the
  /// one the existing account already holds. The draft is copied in first
  /// (copy-only; the source in [fromUid] stays intact) and only then is the
  /// account's old pyramid erased, so an interruption can never lose both.
  /// Setup then completes normally under the signed-in account.
  Future<void> adoptDraftIntoExistingAccount({required String fromUid}) async {
    final toUid = _auth.currentUid;
    if (toUid == null || toUid == fromUid) {
      throw CouncilClientException('Sign in to the account you chose first.');
    }
    final copied = await drafts.transferForAccountSwitch(
        fromUid: fromUid, toUid: toUid, replaceCompletedDestination: true);
    if (!copied) {
      throw CouncilClientException(
          'Could not move your new pyramid into that account. It is still '
          'saved on this device; try again.');
    }
    await _sync.eraseCloudPyramid(toUid);
  }

  /// D-165: every tap on "Build my pyramid" — the moment a person commits
  /// to their pyramid — is a conversion event, counted whether or not the
  /// tap then passes validation.
  void recordBuildPyramidTap() =>
      unawaited(_telemetry.event('build_pyramid_tap'));

  /// D-038: derives the six tiered categories from the transcript so far.
  /// D-077: [existingCategories], non-null, requests a refinement of that
  /// proposal ("not quite right") rather than a fresh derivation.
  Future<List<CategoryProposal>> proposeCategories(BoardSession session,
      {List<CategoryProposal>? existingCategories}) {
    return _client.deriveCategories(
      sessionId: session.sessionId,
      transcript: session.messages
          .map((m) => {'advisor': m.advisorKey, 'text': m.text})
          .toList(),
      existingCategories: existingCategories,
    );
  }

  /// D-039/D-068: proposes 1 to [maxAllowed] habits for one category
  /// (never more than 3). [essence] is null for a category with none yet
  /// (D-008) — the prompt degrades to name-only without inventing a
  /// reason. [maxAllowed] is the caller's cross-category budget, keeping
  /// the pyramid's total habit count at or under 10 across all six
  /// categories.
  Future<List<String>> proposeHabits({
    required BoardSession session,
    required String categoryName,
    String? essence,
    List<String> existingHabits = const [],
    int maxAllowed = 2,
  }) {
    return _client.deriveHabits(
      sessionId: session.sessionId,
      categoryName: categoryName,
      essence: essence,
      existingHabits: existingHabits,
      maxAllowed: maxAllowed,
    );
  }

  /// D-148: habits for every category in [requests] from one model call,
  /// keyed by category name. Missing or invalid categories are left to the
  /// caller to report, so a retry can ask for just those.
  Future<Map<String, List<String>>> proposePyramidHabits({
    required BoardSession session,
    required List<HabitProposalRequest> requests,
  }) =>
      _client.derivePyramidHabits(
          sessionId: session.sessionId, requests: requests);

  /// D-093: the vision statement, written once, right after the opening
  /// conversation concludes — before categories, essences, or habits
  /// exist. Reverses D-042's original "generated at the close of setup,
  /// from essences and the full transcript" timing: the owner's explicit
  /// instruction this round moved it to immediately after Mira's final
  /// "anything else" exchange, so there are no essences yet to draw on —
  /// only the opening conversation itself. Persisted locally (MIG-1's
  /// latest-wins vision_statement semantics) but does NOT end the
  /// session — setup continues through categories, essences, and habits
  /// on the same session afterward.
  Future<String> deriveOpeningVisionStatement(BoardSession session) async {
    await AiGuard.instance.acquire();
    final vision = await _client.deriveVisionStatement(
      sessionId: session.sessionId,
      isSetup: true,
      essences: const [],
      transcript: _transcriptOf(session),
    );
    await _db.insertVisionStatement(vision);
    return vision;
  }

  /// D-093: the one steering question for a vision that did not land.
  /// An empty reply is surfaced as an error rather than shown as a blank
  /// chat bubble.
  Future<String> deriveVisionSteeringQuestion(
      BoardSession session, String vision) async {
    await AiGuard.instance.acquire();
    final question = await _client.deriveVisionSteeringQuestion(
        sessionId: session.sessionId, vision: vision);
    if (question.isEmpty) {
      throw CouncilClientException(
          'Mira could not form a question just now. Try again.');
    }
    return question;
  }

  /// D-093: regenerates the initial vision from one steering answer,
  /// before acceptance. Persisted with the same latest-wins semantics as
  /// the first generation, so at most one initial vision is ever accepted.
  Future<String> regenerateOpeningVisionStatement(
    BoardSession session, {
    required String previousVision,
    required String question,
    required String feedback,
  }) async {
    await AiGuard.instance.acquire();
    final vision = await _client.regenerateVisionStatement(
      sessionId: session.sessionId,
      transcript: _transcriptOf(session),
      previousVision: previousVision,
      question: question,
      feedback: AiGuard.sanitizeField(feedback, maxChars: 1000),
    );
    await _db.insertVisionStatement(vision);
    return vision;
  }

  /// D-042: the distinct vision statements written so far, most recently
  /// active first — the first entry is the current one. A statement that
  /// was restored appears once, at its most recent position.
  Future<List<String>> visionStatementHistory() async {
    final seen = <String>{};
    final history = <String>[];
    for (final text in await _db.queryVisionStatementHistory()) {
      if (seen.add(text)) history.add(text);
    }
    return history;
  }

  /// D-042: makes an earlier vision statement active again by recording it
  /// as the newest version, so history is kept and latest-wins still holds.
  Future<String> restoreVisionStatement(String vision) async {
    await _db.insertVisionStatement(vision);
    return vision;
  }

  List<Map<String, String>> _transcriptOf(BoardSession session) => session
      .messages
      .map((m) => {'advisor': m.advisorKey, 'text': m.text})
      .toList();

  /// D-038: commits the derived pyramid — category id and position both
  /// equal the proposal's position (1-6), matching the app's existing
  /// convention on a fresh install; D-059's rename-safety uses the id, not
  /// the position, once the user later renames one.
  Future<void> commitCategories(List<CategoryProposal> categories) async {
    final now = DateTime.now().toIso8601String();
    for (final c in categories) {
      await _db.insertCategory({
        DatabaseHelper.columnCategoryId: c.position,
        DatabaseHelper.columnCat: c.name,
        DatabaseHelper.columnPosition: c.position,
        DatabaseHelper.columnCategoryDescription: c.description ?? '',
        DatabaseHelper.columnCategoryCreated: now,
      });
    }
  }

  /// D-039/D-041: commits a category's habits, scheduled every day (D-041
  /// — day-of-week selection does not happen in setup).
  Future<void> commitHabits(String categoryName, List<String> habits) async {
    final now = DateTime.now().toIso8601String();
    for (final habit in habits) {
      await _db.insertTask({
        DatabaseHelper.columnCategory: categoryName,
        DatabaseHelper.columnTaskDescription:
            AiGuard.sanitizeField(habit, maxChars: 120),
        DatabaseHelper.columnSunday: 'true',
        DatabaseHelper.columnMonday: 'true',
        DatabaseHelper.columnTuesday: 'true',
        DatabaseHelper.columnWednesday: 'true',
        DatabaseHelper.columnThursday: 'true',
        DatabaseHelper.columnFriday: 'true',
        DatabaseHelper.columnSaturday: 'true',
        DatabaseHelper.columnCreateDate: now,
      });
    }
  }

  /// D-007/D-145: commits a foundational category's captured essence.
  Future<void> commitEssence({
    required int categoryId,
    required String essence,
    required String sessionId,
  }) {
    return _db.insertCategoryEssence(
      categoryId: categoryId,
      essence: AiGuard.sanitizeField(essence, maxChars: 1000),
      sourceSessionId: sessionId,
    );
  }

  static String? validateCategories(List<CategoryProposal> categories) {
    if (categories.length != 6 ||
        categories.map((c) => c.position).toSet().length != 6 ||
        categories.any((c) => c.position < 1 || c.position > 6))
      return 'Provide six categories in the six pyramid positions.';
    if (categories.any((c) =>
        c.name.trim().isEmpty ||
        c.name.length > 24 ||
        c.name.trim().split(RegExp(r'\s+')).length > 2 ||
        looksLikePlaceholder(c.name) ||
        (c.description ?? '').trim().isEmpty ||
        (c.description ?? '').length > 140))
      return 'Use distinct category names of one or two words, up to 24 characters; include a short description up to 140 characters.';
    if (categories.map((c) => c.name.trim().toLowerCase()).toSet().length != 6)
      return 'Category names must be distinct.';
    return null;
  }

  // R-HABITS (D-068): per_category_max and total_max.
  static const maxHabitsPerCategory = 2;
  static const maxTotalHabits = 10;

  static String? validateHabits(
      List<CategoryProposal> categories, Map<String, List<String>> habits) {
    if (validateCategories(categories) != null)
      return validateCategories(categories);
    var count = 0;
    for (final category in categories) {
      final rows = habits[category.name] ?? [];
      if (rows.isEmpty || rows.length > maxHabitsPerCategory)
        return 'Choose one or two habits for each category.';
      if (rows.any((h) =>
              h.trim().isEmpty || h.length > 40 || looksLikePlaceholder(h)) ||
          rows.map((h) => h.trim().toLowerCase()).toSet().length != rows.length)
        return 'Habits must be distinct, nonempty and at most 40 characters.';
      count += rows.length;
    }
    return count > maxTotalHabits ? 'Choose at most ten initial habits.' : null;
  }

  /// D-068: why a habit cannot be added to [categoryName] right now, or
  /// null when it can — checked before the person types anything, so the
  /// limit is explained up front instead of rejected afterwards.
  static String? habitAddBlockedReason(
      String categoryName, Map<String, List<String>> habits) {
    if ((habits[categoryName]?.length ?? 0) >= maxHabitsPerCategory) {
      return '$categoryName already has two habits, the most a category '
          'can hold during setup. Remove one of them first, then add the '
          'new one.';
    }
    final total = habits.values.fold<int>(0, (n, rows) => n + rows.length);
    if (total >= maxTotalHabits) {
      return 'Your pyramid already has ten habits, the most setup allows. '
          'Remove one from any category first, then add the new one.';
    }
    return null;
  }

  Future<String?> firstName() async =>
      (await _db.getAccountState())[DatabaseHelper.columnFirstName] as String?;
  Future<String?> entitlementState() async =>
      (await _db.getAccountState())[DatabaseHelper.columnEntitlement]
          as String?;
  Future<void> saveManualVision(String vision) =>
      _db.insertVisionStatement(vision).then((_) {});

  Future<void> materializeDraft(
      BoardSession session,
      List<CategoryProposal> categories,
      List<Map<String, dynamic>> explanations,
      Map<String, List<String>> habits) async {
    final invalid = validateHabits(categories, habits);
    if (invalid != null) throw StateError(invalid);
    final database = await _db.database;
    final created = session.createdAt.toIso8601String();
    await database.transaction((tx) async {
      for (final c in categories) {
        await tx.insert(
            DatabaseHelper.categoryTable,
            {
              DatabaseHelper.columnCategoryId: c.position,
              DatabaseHelper.columnCat: c.name,
              DatabaseHelper.columnPosition: c.position,
              DatabaseHelper.columnCategoryCreated: created,
              DatabaseHelper.columnCategoryDescription: c.description ?? '',
            },
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      for (final step in explanations) {
        final text = (step['essence'] ?? '') as String;
        if (text.length > 1000) throw StateError('Explanation is too long.');
        final existing = await tx.query(DatabaseHelper.categoryEssenceTable,
            where: 'categoryid = ?',
            whereArgs: [step['categoryId']],
            orderBy: 'id DESC',
            limit: 1);
        if (existing.isEmpty || existing.first['essence'] != text)
          await tx.insert(DatabaseHelper.categoryEssenceTable, {
            DatabaseHelper.columnEssenceCategoryId: step['categoryId'],
            DatabaseHelper.columnEssenceText: text,
            DatabaseHelper.columnEssenceCreated: created,
            DatabaseHelper.columnEssenceSourceSession: session.sessionId,
          });
      }
      for (final category in categories) {
        for (final habit in habits[category.name]!) {
          await tx.insert(
              DatabaseHelper.taskTable,
              {
                DatabaseHelper.columnCategory: category.name,
                DatabaseHelper.columnTaskDescription: habit,
                DatabaseHelper.columnSunday: 'true',
                DatabaseHelper.columnMonday: 'true',
                DatabaseHelper.columnTuesday: 'true',
                DatabaseHelper.columnWednesday: 'true',
                DatabaseHelper.columnThursday: 'true',
                DatabaseHelper.columnFriday: 'true',
                DatabaseHelper.columnSaturday: 'true',
                DatabaseHelper.columnCreateDate: created,
              },
              conflictAlgorithm: ConflictAlgorithm.ignore);
        }
      }
    });
    await syncAfterSetup();
    await entitlement.requestTrialAfterSetup();
  }

  Future<void> acknowledgeCompletion(BoardSession session) async {
    await _client.completeSetup(session.sessionId);
    // D-165: recorded only once the server has acknowledged completion.
    unawaited(_telemetry.event('setup_complete'));
  }

  /// Pushes everything setup just wrote to Firestore (D-147) in one pass,
  /// same as any other profile change — the account bootstrap in
  /// main.dart already guarantees a signed-in uid by the time setup runs.
  Future<void> syncAfterSetup() async {
    final uid = _auth.currentUid;
    if (uid == null) return;
    await _sync.syncAll(uid, setupComplete: true);
  }
}

/// D-148/D-147: thrown by [SetupService.startOrResumeSetup] whenever setup
/// has nothing left to do for this account — either this device already
/// had a real local pyramid and the account already completed a setup
/// session (re-entering setup, e.g. the home screen's menu item, must not
/// redo it), or it didn't, but one was just restored from Firestore. The
/// screen's response is the same either way: leave setup entirely, not
/// show an error inside a chat UI that has nothing to resume.
class SetupAlreadyCompleteException implements Exception {
  @override
  String toString() => 'Setup has already been completed for this account.';
}
