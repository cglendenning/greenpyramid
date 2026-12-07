import 'dart:async';

import 'package:flutter/material.dart';

import '../models/board_session.dart';
import '../services/ai_guard.dart';
import '../services/council_client.dart';
import '../services/sync_service.dart';
import '../services/resonance_service.dart';
import '../services/setup_service.dart';
import '../services/model_output_guard.dart';
import '../theme/app_colors.dart';
import '../widgets/advisor.dart';
import '../widgets/chat_backdrop.dart';
import '../widgets/chat_input_bar.dart';
import '../widgets/council_transcript.dart';
import '../widgets/onboarding_backdrop.dart';
import '../widgets/setup_progress_indicator.dart';
import 'account_creation_screen.dart';
import 'first_name_screen.dart';
import 'setup_completion_screen.dart';
import 'push_permission_screen.dart';
import 'trial_disclosure_screen.dart';
import 'welcome_screen.dart';

/// D-031/D-032: the app's first screen and setup in full — one continuous
/// Council conversation (D-148's `setup`-typed session), never a
/// step-by-step wizard. D-038 (categories) and D-039 (habits) appear as
/// tappable elements inline in the same scrolling conversation, not
/// separate screens; D-148 means no review step exists anywhere in this
/// file.
///
/// Simplification, disclosed in the spec: D-038 mentions dragging to
/// change tier placement as one adjustment mechanism among several — this
/// implements the same outcome (the user can move a category to a
/// different tier) via tap, not a drag gesture.
class SetupScreen extends StatefulWidget {
  final SetupService? setupService;
  final Future<bool> Function()? linkAccount;
  final Widget Function(VoidCallback)? completionBuilder;
  final Widget Function(VoidCallback)? permissionBuilder;
  const SetupScreen(
      {super.key,
      this.setupService,
      this.linkAccount,
      this.completionBuilder,
      this.permissionBuilder});

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

enum _Phase {
  opening,
  openingRound,
  // D-093: right after the opening conversation concludes for real (the
  // fixed wrap-up question has been asked and answered) — generates and
  // shows the vision statement, before categories, essences, or habits
  // exist. Precedes tierIntro.
  openingVision,
  // D-092: a brief, explicit explainer of the pyramid's three tiers —
  // foundational, essential, peak — shown once before the first time the
  // derived categories themselves are shown, and again after each
  // refinement round only if it hasn't been shown yet this setup session
  // (tracked by `_tierIntroShown`).
  tierIntro,
  categories,
  refining,
  // D-067: a brief, explicit handoff between confirming categories and
  // being dropped back into chat for essence-deepening — found live: with
  // no signposting, "This feels right" leading straight back into an
  // identical-looking chat interface read as being "tossed back into
  // chat," not entering a new, purposeful phase of setup.
  essenceIntro,
  essences,
  habits,
  closing,
  reveal,
  permission,
  finished
}

class _FoundationalStep {
  final int categoryId;
  final String categoryName;
  String? capturedEssence;
  _FoundationalStep({required this.categoryId, required this.categoryName});
}

class _SetupScreenState extends State<SetupScreen> {
  static const _openingLine =
      "Hi! Let me know what energizes you. What are things that you want "
      "more of in your life?"; // D-052: fixed, not generated.

  // D-077: fixed, same rationale as D-052's opening line — a simple,
  // reliable question that doesn't need a model call to ask well. Unlike
  // the opening line, this one IS persisted (see appendAdvisorMessage's
  // doc comment): the next model call needs it in the real history to
  // understand the conversation just switched into refinement mode.
  static const _refinementPrompt =
      "What didn't feel right about this? Tell me more, and I'll refine it.";

  // D-085: fixed, zero-cost — no model call, same rationale as
  // _refinementPrompt above. Appended once a reply actually qualifies
  // (ResonanceService.qualifies), before the "save this" button appears
  // — found live: the button appearing with no acknowledgment at all
  // read as jarring, a hard cut from "you typed something" straight to
  // "here's a button," with nothing in between confirming what was said
  // actually landed.
  // Names the two real choices on this screen: the save button, by its
  // exact label, or one more fixed question to keep going deeper.
  static const _essenceAcknowledgment =
      'If that captures it, tap "That\'s it — save this." Or, to go deeper: '
      'what would change for you day to day if you lived this fully?';

  // D-038: the pyramid is fixed at 3/2/1 — shared by _buildCategories'
  // tier headers and _changeTier's tier-choice sheet, so the two never
  // drift into different ideas of which positions belong to which tier.
  static const List<(String, List<int>)> _tierDefinitions = [
    ('Foundational', [1, 2, 3]),
    ('Essential', [4, 5]),
    ('Peak', [6]),
  ];

  BoardMessage get _openingMessage => BoardMessage(
      advisorKey: 'mira', text: _openingLine, timestamp: DateTime.now());

  SetupService get _setup => widget.setupService ?? SetupService.instance;
  final _textController = TextEditingController();
  final _scrollController = ScrollController();

  _Phase _phase = _Phase.opening;
  BoardSession? _session;
  bool _busy = false;
  String? _error;
  // D-077: true while re-entering the conversation from "Not quite
  // right" — routes both the Mira turn and the eventual re-derivation
  // through the refine-not-replace path.
  bool _refining = false;

  // D-092: the tier explainer is shown once per setup session, not on
  // every refinement round.
  bool _tierIntroShown = false;

  // D-092: once the user hand-edits any category's name or description
  // on the categories screen, that edit itself is the confirmation —
  // "Not quite right" (re-enter chat) and "This feels right" (a separate
  // confirm tap) both stop making sense, so the bottom row collapses to
  // a single "Next" that commits, the same action "This feels right"
  // already performs.
  bool _categoriesEdited = false;

  // D-093: set once the opening conversation's vision statement has been
  // generated — null while _buildOpeningVision is still waiting on it.
  String? _visionStatement;

  // D-093: the one steering turn on the vision screen. [_visionSteering]
  // is true from "Change this statement" until the regenerated statement
  // arrives; the question is null while Mira is still forming it, and the
  // reply is set once the person has answered.
  bool _visionSteering = false;
  String? _visionSteeringQuestion;
  String? _visionSteeringReply;

  // D-042: distinct vision statements so far, current first; "Previous
  // statements" appears once there is more than one to choose from.
  List<String> _visionHistory = const [];

  /// The categories to treat as "already proposed" for this turn — only
  /// meaningful while [_refining], and read before any re-derivation
  /// overwrites [_categories] with the refined result.
  List<CategoryProposal>? get _refinementContext =>
      _refining ? _categories : null;

  List<CategoryProposal> _categories = const [];
  int _essenceIndex = 0;
  List<_FoundationalStep> _foundational = const [];
  // D-070: the index into _session.messages where this category's own
  // essence-deepening exchange begins — captured right before
  // _askAboutCurrentFoundational asks the question, so _buildEssences can
  // show only this category's Q&A rather than the whole session (see its
  // own doc comment for what that used to leak into view).
  int? _essenceStepStartIndex;
  // D-085: whether this category's fixed acknowledgment has already been
  // appended — reset per category (_askAboutCurrentFoundational) so it
  // fires at most once, the first time a reply qualifies, not on every
  // subsequent message the person sends.
  bool _essenceAcknowledged = false;
  final Map<String, List<String>> _habitsByCategory = {};
  Set<String> _habitCategoriesLoading = {};

  String? _draftUid;
  String? _firstName;
  bool _readyToBuild = false;
  bool _manual = false;
  // D-148: derivation failure is a recovery state, never an implicit
  // manual-completion path.
  bool _habitProposalBlocked = false;
  bool _restoring = false;
  Future<void> _draftWrites = Future.value();

  Map<String, dynamic> _draftState() => {
        'readyToBuild': _readyToBuild,
        'firstName': _firstName,
        'phase': _phase.name,
        'manual': _manual,
        'habitProposalBlocked': _habitProposalBlocked,
        'refining': _refining,
        'tierIntroShown': _tierIntroShown,
        'categoriesEdited': _categoriesEdited,
        'vision': _visionStatement,
        'essenceIndex': _essenceIndex,
        'essenceStepStartIndex': _essenceStepStartIndex,
        'essenceAcknowledged': _essenceAcknowledged,
        'categories': _categories
            .map((c) => {
                  'position': c.position,
                  'name': c.name,
                  'description': c.description ?? ''
                })
            .toList(),
        'foundational': _foundational
            .map((f) => {
                  'categoryId': f.categoryId,
                  'categoryName': f.categoryName,
                  'essence': f.capturedEssence
                })
            .toList(),
        'habits': {
          for (final e in _habitsByCategory.entries) e.key: [...e.value]
        },
      };

  void _restoreDraft(Map<String, dynamic> state) {
    _readyToBuild = state['readyToBuild'] ?? false;
    _firstName = state['firstName'];
    _phase = _Phase.values.byName(state['phase']);
    _manual = state['manual'] ?? false;
    _habitProposalBlocked = state['habitProposalBlocked'] ?? false;
    _refining = state['refining'] ?? false;
    _tierIntroShown = state['tierIntroShown'] ?? false;
    _categoriesEdited = state['categoriesEdited'] ?? false;
    _visionStatement = state['vision'];
    _essenceIndex = state['essenceIndex'] ?? 0;
    _essenceStepStartIndex = state['essenceStepStartIndex'];
    _essenceAcknowledged = state['essenceAcknowledged'] ?? false;
    _categories = (state['categories'] as List)
        .map((c) => CategoryProposal(
            position: c['position'],
            name: c['name'],
            description: c['description']))
        .toList();
    _foundational = (state['foundational'] as List)
        .map((f) => _FoundationalStep(
            categoryId: f['categoryId'], categoryName: f['categoryName'])
          ..capturedEssence = f['essence'])
        .toList();
    _habitsByCategory.clear();
    (state['habits'] as Map).forEach((key, value) =>
        _habitsByCategory[key] = (value as List).cast<String>());
    // Interrupted completion is retried explicitly, using the same draft/session.
    if (_phase == _Phase.closing) _phase = _Phase.habits;
  }

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    if (_session != null && !_restoring) _queueDraftSave();
  }

  void _queueDraftSave() {
    final session = _session;
    final uid = _draftUid;
    if (session == null || uid == null) return;
    final state = _draftState();
    _draftWrites = _draftWrites
        .catchError((_) {})
        .then((_) => _setup.drafts.save(uid, session, state))
        .then((_) {
      if (_setup.auth.currentUid == uid)
        unawaited(_setup.drafts
            .publish(uid, session.sessionId)
            .timeout(const Duration(seconds: 5))
            .catchError((Object e) {
          debugPrint(
              'Setup draft remains saved on this device; cloud save will retry.');
        }));
    });
  }

  Future<void> _saveDraft({bool cloud = false}) async {
    _queueDraftSave();
    await _draftWrites;
    if (cloud &&
        _session != null &&
        _draftUid != null &&
        _setup.auth.currentUid == _draftUid) {
      await _setup.drafts
          .publish(_draftUid!, _session!.sessionId)
          .timeout(const Duration(seconds: 20));
    }
  }

  Future<void> _pause() async {
    await _saveDraft();
    if (mounted)
      Navigator.of(context).pushNamedAndRemoveUntil('/setup', (route) => false);
  }

  Future<void> _startOver() async {
    final confirmationController = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Start over?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
                'Type START OVER to delete this setup draft and return to the beginning.'),
            TextField(controller: confirmationController),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(context)
                  .pop(confirmationController.text.trim() == 'START OVER'),
              child: const Text('Start over')),
        ],
      ),
    );
    confirmationController.dispose();
    if (confirmed != true || !mounted) return;
    final uid = _setup.auth.currentUid;
    final sessionId = _session?.sessionId;
    if (uid == null || sessionId == null) return;
    try {
      await _setup.drafts.delete(uid, sessionId);
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(settings: const RouteSettings(name: 'WelcomeScreen'), builder: (_) => const WelcomeScreen()),
          (route) => false);
    } catch (e) {
      if (mounted) {
        setState(() => _error = 'Could not start over. Please retry.');
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _textController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _busy = true);
    try {
      // D-029's silent account bootstrap is deliberately fire-and-forget
      // from main.dart so it never gates the first frame — but a Council
      // session write needs request.auth to already exist. On a brand-new
      // device (no cached Firebase Auth session) this screen would
      // otherwise race that sign-in and lose. signInSilently() is a no-op
      // once already signed in, so awaiting it here is always cheap.
      await _setup.auth.signInSilently();
      _draftUid = _setup.auth.currentUid;
      final session = await _setup.startOrResumeSetup();
      final draft = await _setup.loadDraft();
      _restoring = true;
      setState(() {
        _session = session;
        // D-048-adjacent resume: an in-progress session with messages
        // already resumes into the opening round rather than replaying
        // Mira's fixed line a second time.
        _phase =
            session.messages.isEmpty ? _Phase.opening : _Phase.openingRound;
        if (draft != null)
          _restoreDraft(Map<String, dynamic>.from(draft['state']));
      });
      _restoring = false;
      await _saveDraft();
      if (_readyToBuild &&
          (_phase == _Phase.openingRound || _phase == _Phase.refining)) {
        await _proceedFromReadyToBuild(_refinementContext);
        return;
      }
      if ((_phase == _Phase.openingVision && _visionStatement == null) ||
          (_phase == _Phase.categories && _categories.isEmpty)) {
        _error = 'Setup was interrupted. Retry to continue.';
      }
      if (_phase == _Phase.openingVision) await _refreshVisionHistory();
      if (_phase == _Phase.reveal || _phase == _Phase.permission) {
        await _showCompletion();
        return;
      }
      // D-074: resuming mid-round only needs a fresh Mira turn if the
      // session was interrupted right after the user's own message —
      // otherwise she has already replied and it's the user's turn next,
      // so there is nothing to run and the text input just waits for them.
      final last = session.messages.isNotEmpty ? session.messages.last : null;
      if (!_manual &&
          _phase == _Phase.openingRound &&
          last?.advisorKey == 'user') {
        await _runMiraTurn();
      }
    } on SetupAlreadyCompleteException {
      // D-148: this account already has a real local pyramid and already
      // completed a setup session — nothing here to resume or redo.
      // D-087: found live — this silently bounced straight back to the
      // home screen with zero explanation, which read as "Begin flashes
      // the chat screen and drops me back to the main screen" — a real
      // defect, not the enforcement itself. A brief dialog explains why
      // before leaving, instead of a silent pop.
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            backgroundColor: AppColors.surface,
            title: const Text('Your pyramid is already built',
                style: TextStyle(color: AppColors.textPrimary)),
            content: const Text(
              'Setup only ever runs once. To go deeper on a category with '
              'the Council of Advisors, use Settings instead.',
              style: TextStyle(color: AppColors.textSecondary),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('OK')),
            ],
          ),
        );
        if (mounted) {
          Navigator.of(context).pushNamedAndRemoveUntil('/', (route) => false);
        }
      }
    } catch (e, st) {
      debugPrint('SetupScreen: failed to start or resume setup: $e\n$st');
      setState(() => _error = 'Could not start setup. Please try again.');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    });
  }

  // ── Opening (D-031/D-052/D-074): a solo, back-and-forth conversation ───
  // with Mira alone — not the four-advisor pile-on this used to be. That
  // mechanic moved to the general Council chat (D-075); setup is now one
  // advisor, a few real exchanges, until she signals she has enough.

  Future<void> _sendOpeningReply() async {
    final text = _textController.text.trim();
    final session = _session;
    if (text.isEmpty || session == null || _busy) return;
    _textController.clear();
    setState(() => _busy = true);
    try {
      await _setup.council.appendUserMessage(session.sessionId, text);
      final refreshed =
          await _setup.council.getActiveSession(type: BoardSessionType.setup);
      setState(() {
        _session = refreshed ?? session;
        // D-077: a reply sent while refining stays in the refining phase
        // — only the very first reply (not yet refining) advances into
        // the shared openingRound phase.
        _phase = _refining ? _Phase.refining : _Phase.openingRound;
      });
      await _saveDraft();
      await _runMiraTurn();
    } on AiBudgetException catch (e) {
      setState(() => _error = e.message);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
  }

  // ── Refinement (D-077): "Not quite right" re-enters the conversation ───
  // instead of only offering to accept the proposal — Mira asks what felt
  // off, then refines the existing six categories rather than discarding
  // them and starting over.

  Future<void> _requestRefinement() async {
    final session = _session;
    if (session == null) return;
    setState(() => _busy = true);
    try {
      await _setup.council
          .appendAdvisorMessage(session.sessionId, 'mira', _refinementPrompt);
      final refreshed =
          await _setup.council.getActiveSession(type: BoardSessionType.setup);
      setState(() {
        _session = refreshed ?? session;
        _refining = true;
        _phase = _Phase.refining;
      });
      _scrollToBottom();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
  }

  Future<void> _runMiraTurn() async {
    final session = _session;
    if (session == null) return;
    setState(() => _busy = true);
    try {
      final result = await _setup.council
          .runMiraSetupTurn(session, existingCategories: _refinementContext);
      if (!mounted || _manual) return;
      setState(() {
        _session = result.session;
        _readyToBuild = result.readyToBuild;
      });
      await _saveDraft();
      _scrollToBottom();
      if (result.readyToBuild) {
        // A beat before the categories phase replaces the transcript
        // outright — Mira's closing line deserves to be read, not
        // instantly swapped out from under the user (same pacing D-031
        // already established for the old multi-advisor round).
        if (mounted) await Future.delayed(const Duration(milliseconds: 700));
        // Captured before _categories is overwritten by the re-derivation
        // below, and before _refining resets — this is the last point
        // _refinementContext still reflects the proposal being refined.
        final priorCategories = _refinementContext;
        await _proceedFromReadyToBuild(priorCategories);
      }
      // Otherwise: stay in the current phase. The text input is already
      // visible there, waiting for the user's next reply.
    } on AiBudgetException catch (e) {
      setState(() => _error = e.message);
    } on SpendLimitException catch (e) {
      setState(() => _error = e.toString());
    } on SetupCallLimitException {
      // D-148: approaching the bound — close gracefully rather than fail.
      final priorCategories = _refinementContext;
      await _proceedFromReadyToBuild(priorCategories);
    } on CouncilClientException catch (e) {
      setState(() => _error = e.message);
    } catch (e) {
      if (mounted)
        setState(() => _error = 'AI is unavailable. Retry or start over.');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
  }

  // ── Opening vision statement (D-093) ────────────────────────────────────

  // D-093: routes the opening conversation's real conclusion — never a
  // refinement round's — through the new vision-statement moment before
  // the tier explainer/categories. [priorCategories] is null exactly when
  // this is the very first, non-refining conclusion (see _runMiraTurn's
  // own comment on why it must be captured before this call); by
  // construction that makes this branch fire at most once per setup
  // session, since every later readyToBuild is a refinement.
  Future<void> _proceedFromReadyToBuild(
      List<CategoryProposal>? priorCategories) async {
    if (priorCategories == null) {
      setState(() {
        _phase = _Phase.openingVision;
        _refining = false;
        _categoriesEdited = false;
      });
      await _deriveOpeningVisionStatement();
      return;
    }
    setState(() {
      _phase = _tierIntroShown ? _Phase.categories : _Phase.tierIntro;
      _refining = false;
      _categoriesEdited = false;
    });
    await _loadCategories(existingCategories: priorCategories);
  }

  Future<void> _deriveOpeningVisionStatement() async {
    final session = _session;
    if (session == null) return;
    await _runAiCall(() async {
      final vision = await _setup.deriveOpeningVisionStatement(session);
      if (!mounted || _manual) return;
      setState(() => _visionStatement = vision);
      await _refreshVisionHistory();
    });
  }

  Future<void> _refreshVisionHistory() async {
    final history = await _setup.visionStatementHistory();
    if (mounted) setState(() => _visionHistory = history);
  }

  // D-042: lists every statement written so far; choosing an earlier one
  // makes it the active statement again.
  Future<void> _showVisionHistory() async {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: AppColors.surface,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
              maxHeight: MediaQuery.of(sheetContext).size.height * 0.7),
          child: ListView.separated(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 12),
            itemCount: _visionHistory.length + 1,
            separatorBuilder: (_, i) => i == 0
                ? const SizedBox.shrink()
                : Divider(
                    height: 1, color: Colors.white.withValues(alpha: 0.08)),
            itemBuilder: (_, i) {
              if (i == 0) {
                return const Padding(
                  padding: EdgeInsets.fromLTRB(20, 4, 20, 12),
                  child: Text('Previous statements',
                      style: OnboardingStyles.headline),
                );
              }
              final text = _visionHistory[i - 1];
              final isCurrent = text == _visionStatement;
              return ListTile(
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
                title: Text(text,
                    style: const TextStyle(color: AppColors.textPrimary)),
                subtitle: isCurrent
                    ? const Text('Current',
                        style: TextStyle(color: AppColors.brandGreen))
                    : null,
                // Tapping the current statement just closes the list with
                // nothing changed; any other restores that statement.
                onTap: () =>
                    Navigator.of(sheetContext).pop(isCurrent ? null : text),
              );
            },
          ),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    await _setup.restoreVisionStatement(chosen);
    if (!mounted) return;
    setState(() => _visionStatement = chosen);
    await _refreshVisionHistory();
    await _saveDraft();
  }

  // D-093: "Change this statement" — asks the one steering question, which
  // names specific claims from the current statement.
  Future<void> _startVisionSteering() async {
    final session = _session;
    final vision = _visionStatement;
    if (session == null || vision == null) return;
    setState(() {
      _visionSteering = true;
      _visionSteeringQuestion = null;
      _visionSteeringReply = null;
    });
    await _runAiCall(() async {
      final question = await _setup.deriveVisionSteeringQuestion(session, vision);
      if (mounted) setState(() => _visionSteeringQuestion = question);
    });
  }

  void _sendVisionSteeringReply() {
    final reply = _textController.text.trim();
    if (reply.isEmpty || _visionSteeringQuestion == null) return;
    _textController.clear();
    setState(() => _visionSteeringReply = reply);
    _regenerateSteeredVision();
  }

  // D-093: exactly one steering turn — the answer goes straight into a
  // regenerated statement, which replaces the one shown and ends steering.
  Future<void> _regenerateSteeredVision() async {
    final session = _session;
    final previous = _visionStatement;
    final question = _visionSteeringQuestion;
    final reply = _visionSteeringReply;
    if (session == null || previous == null || question == null || reply == null) {
      return;
    }
    await _runAiCall(() async {
      final vision = await _setup.regenerateOpeningVisionStatement(session,
          previousVision: previous, question: question, feedback: reply);
      if (!mounted) return;
      setState(() {
        _visionStatement = vision;
        _visionSteering = false;
        _visionSteeringQuestion = null;
        _visionSteeringReply = null;
      });
      await _refreshVisionHistory();
    });
  }

  void _cancelVisionSteering() => setState(() {
        _visionSteering = false;
        _visionSteeringQuestion = null;
        _visionSteeringReply = null;
        _error = null;
      });

  /// One AI call with this screen's standard busy state and error
  /// surfacing (vision and explanation exchanges); the draft is saved
  /// afterwards either way.
  Future<void> _runAiCall(Future<void> Function() call) async {
    setState(() => _busy = true);
    try {
      await call();
    } on AiBudgetException catch (e) {
      setState(() => _error = e.message);
    } on SpendLimitException catch (e) {
      setState(() => _error = e.toString());
    } on CouncilClientException catch (e) {
      setState(() => _error = e.message);
    } catch (e) {
      if (mounted)
        setState(() => _error = 'AI is unavailable. Retry or start over.');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
  }

  // D-093: the vision statement's own "Next" — fires the (background)
  // category derivation the same way tierIntro's transition already did
  // before this screen existed, then advances into the tier explainer
  // (or straight to categories if it's already been shown this session,
  // matching D-092's own once-per-session rule).
  Future<void> _proceedFromOpeningVision() async {
    if (_manual) await _setup.saveManualVision(_visionStatement ?? '');
    setState(() {
      _phase = _tierIntroShown ? _Phase.categories : _Phase.tierIntro;
    });
    if (_manual) {
      setState(() => _categories = List.generate(6,
          (i) => CategoryProposal(position: i + 1, name: '', description: '')));
      await _saveDraft();
    } else {
      await _loadCategories();
    }
  }

  // ── Categories (D-038) ──────────────────────────────────────────────────

  Future<void> _loadCategories(
      {List<CategoryProposal>? existingCategories}) async {
    final session = _session;
    if (session == null) return;
    setState(() => _busy = true);
    try {
      final categories = await _setup.proposeCategories(session,
          existingCategories: existingCategories);
      if (!mounted || _manual) return;
      final invalid = SetupService.validateCategories(categories);
      if (invalid != null) throw CouncilClientException(invalid);
      setState(() => _categories = categories);
    } on SetupCallLimitException {
      // Nothing to propose from if the bound is already hit on the very
      // first derivation call — surface plainly rather than looping.
      setState(() => _error = 'AI setup is unavailable. Retry or start over.');
    } on CouncilClientException catch (e) {
      setState(() => _error = e.message);
    } catch (e) {
      if (mounted)
        setState(() => _error = 'AI is unavailable. Retry or start over.');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
  }

  // D-092: name and description are edited together, in one place —
  // extends D-038 step 4's "adjust by tapping" to cover the description
  // too, matching D-088's principle that wherever a category can be
  // renamed, its description must be editable there as well. Any actual
  // change to either field sets [_categoriesEdited], which collapses
  // _buildCategories' bottom row to a single "Next" (see its own
  // comment). maxChars matches this screen's own derivation bounds —
  // 24 for a name (D-038's amendment, "a label, not a clause") and 140
  // for a description (the `deriveCategories` tool schema).
  Future<void> _editCategory(int index) async {
    final original = _categories[index];
    final nameController = TextEditingController(text: original.name);
    final descriptionController =
        TextEditingController(text: original.description ?? '');
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('Your own words',
            style: TextStyle(color: AppColors.textPrimary)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Name',
                style: TextStyle(color: AppColors.textSecondary, fontSize: 12)),
            const SizedBox(height: 4),
            TextField(
              controller: nameController,
              style: const TextStyle(color: AppColors.textPrimary),
              autofocus: true,
            ),
            const SizedBox(height: 16),
            const Text('Description',
                style: TextStyle(color: AppColors.textSecondary, fontSize: 12)),
            const SizedBox(height: 4),
            TextField(
              controller: descriptionController,
              style: const TextStyle(color: AppColors.textPrimary),
              maxLines: 2,
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel')),
          TextButton(
            onPressed: () {
              final name =
                  AiGuard.sanitizeField(nameController.text, maxChars: 24);
              final description = AiGuard.sanitizeField(
                  descriptionController.text,
                  maxChars: 140);
              if (name.isEmpty ||
                  name.split(RegExp(r'\s+')).length > 2 ||
                  _categories.any((c) =>
                      c.position != original.position &&
                      c.name.toLowerCase() == name.toLowerCase())) {
                ScaffoldMessenger.of(this.context).showSnackBar(const SnackBar(
                    content: Text('Use a distinct name of one or two words.')));
                return;
              }
              if (name.isNotEmpty) {
                final changed = name != original.name ||
                    description != (original.description ?? '');
                setState(() {
                  _categories = [..._categories];
                  _categories[index] = CategoryProposal(
                      position: original.position,
                      name: name,
                      description: description.isEmpty ? null : description);
                  if (changed) _categoriesEdited = true;
                });
              }
              Navigator.pop(context);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  void _changeTier(int index) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final tier in _tierDefinitions)
              ListTile(
                title: Text(
                    '${tier.$1} (${_categories.where((c) => tier.$2.contains(c.position)).length}/${tier.$2.length})',
                    style: const TextStyle(color: AppColors.textPrimary)),
                onTap: () => _moveToTier(index, tier.$2),
              ),
          ],
        ),
      ),
    );
  }

  // D-038: the pyramid's shape is fixed at 3/2/1 — every position 1-6 is
  // always occupied by exactly one category. Found live: moving into a
  // full tier used to silently drop the moved category onto an already-
  // taken position, duplicating it and leaving the tier it came from
  // empty ("four in Foundational, none in Peak"). A tier with room still
  // gets a plain move; a full tier requires picking who to swap places
  // with, so the 3/2/1 shape can never break.
  void _moveToTier(int index, List<int> tierPositions) {
    Navigator.pop(context); // the tier-choice sheet
    final sourcePosition = _categories[index].position;
    if (tierPositions.contains(sourcePosition)) return; // already there

    final taken = _categories.map((c) => c.position).toSet();
    final openSlot =
        tierPositions.firstWhere((p) => !taken.contains(p), orElse: () => -1);
    if (openSlot != -1) {
      setState(() {
        _categories = [..._categories];
        _categories[index] = CategoryProposal(
            position: openSlot,
            name: _categories[index].name,
            description: _categories[index].description);
        _categories.sort((a, b) => a.position.compareTo(b.position));
      });
      return;
    }
    _pickSwapTarget(index, tierPositions);
  }

  void _pickSwapTarget(int index, List<int> tierPositions) {
    final candidates = _categories
        .where((c) => tierPositions.contains(c.position))
        .toList()
      ..sort((a, b) => a.position.compareTo(b.position));
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text('This tier is full — swap places with:',
                  style:
                      TextStyle(color: AppColors.textSecondary, fontSize: 13)),
            ),
            for (final c in candidates)
              ListTile(
                title: Text(c.name,
                    style: const TextStyle(color: AppColors.textPrimary)),
                onTap: () => _swapPositions(index, c.position),
              ),
          ],
        ),
      ),
    );
  }

  void _swapPositions(int index, int otherPosition) {
    Navigator.pop(context); // the swap-choice sheet
    final otherIndex =
        _categories.indexWhere((c) => c.position == otherPosition);
    final sourcePosition = _categories[index].position;
    setState(() {
      _categories = [..._categories];
      _categories[otherIndex] = CategoryProposal(
          position: sourcePosition,
          name: _categories[otherIndex].name,
          description: _categories[otherIndex].description);
      _categories[index] = CategoryProposal(
          position: otherPosition,
          name: _categories[index].name,
          description: _categories[index].description);
      _categories.sort((a, b) => a.position.compareTo(b.position));
    });
  }

  Future<void> _confirmCategories() async {
    final invalid = SetupService.validateCategories(_categories);
    if (invalid != null) {
      await _showNotice('Check your categories', invalid);
      return;
    }
    setState(() => _busy = true);
    try {
      // Categories remain draft content until linked completion.
      _foundational = _categories
          .where((c) => c.position <= 3)
          .map((c) =>
              _FoundationalStep(categoryId: c.position, categoryName: c.name))
          .toList()
        ..sort((a, b) => a.categoryId.compareTo(b.categoryId));
      // D-067: stop here, on a plain handoff screen, rather than dropping
      // straight back into chat with no signal a new phase has begun —
      // found live: "This feels right" leading straight into what looks
      // like the identical chat interface read as being "tossed back into
      // chat," not entering a new, purposeful step of setup.
      setState(() => _phase = _Phase.essenceIntro);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
  }

  // D-067: the actual start of essence-deepening, moved out of
  // _confirmCategories — now triggered by the person tapping through the
  // handoff screen, not fired automatically the instant categories commit.
  // _askAboutCurrentFoundational manages its own _busy toggle, so this
  // only needs to set the phase and index before calling it.
  Future<void> _beginEssenceDeepening() async {
    setState(() {
      _phase = _Phase.essences;
      _essenceIndex = 0;
    });
    // Found live: nothing ever kicked off the first foundational
    // category's essence conversation — only _acceptEssence() (moving to
    // the 2nd and 3rd) called this. The first category's screen opened
    // onto whatever was already in the transcript from earlier in setup,
    // never a question actually directed at it.
    await _saveDraft();
    if (!_manual) await _askAboutCurrentFoundational();
  }

  // ── Essences for the three foundational categories (D-007/D-145) ───────

  Future<void> _acceptEssence(String text) async {
    final session = _session;
    if (session == null) return;
    final step = _foundational[_essenceIndex];
    step.capturedEssence = text.trim();

    if (_essenceIndex + 1 < _foundational.length) {
      setState(() => _essenceIndex++);
      await _saveDraft();
      if (!_manual) await _askAboutCurrentFoundational();
    } else {
      setState(() => _phase = _Phase.habits);
      if (!_manual) await _loadAllHabits();
      await _saveDraft();
    }
  }

  Future<void> _askAboutCurrentFoundational() async {
    final session = _session;
    if (session == null) return;
    final step = _foundational[_essenceIndex];
    setState(() => _busy = true);
    try {
      // D-070: captured before the question is appended — the index this
      // category's own exchange starts at, so _buildEssences can scope
      // the visible transcript to just this Q&A.
      _essenceStepStartIndex = session.messages.length;
      // D-085: reset per category — see the field's own doc comment.
      _essenceAcknowledged = false;
      // D-084: reverses D-071 — one advisor per category, varying across
      // the three (session.rotationOrder, already shuffled per session,
      // D-145), not always Mira. D-071's "always Mira" treated advisor
      // variety itself as the source of confusion; the owner's live
      // experience of D-070's fix (each category now a clean, bounded
      // exchange) showed the real cause was D-073's context-leak — a
      // different advisor's reply, sitting right after another advisor's
      // leftover closing line from a different category, read as a
      // random interjection mid-thread. With that fixed, a different
      // single voice per category (never more than one per category's
      // own exchange — that was never the actual problem) reads as
      // "different personalities," not disjointed.
      await _setup.council.runAdvisorTurn(
        session: session,
        advisorKey:
            session.rotationOrder[_essenceIndex % session.rotationOrder.length],
        categoryName: step.categoryName,
        // D-073: no cross-category context — see runAdvisorTurn's own
        // doc comment for why session.messages (the default) was wrong
        // for this specific call.
        conversationHistoryOverride: const [],
      );
      final refreshed =
          await _setup.council.getActiveSession(type: BoardSessionType.setup);
      setState(() => _session = refreshed ?? session);
      _scrollToBottom();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
  }

  // D-070/D-073: this category's own exchange — everything from the moment
  // its question was asked, so neither the view nor a reply sees earlier
  // categories or the opening conversation.
  List<BoardMessage> get _currentExchangeMessages {
    final session = _session;
    final start = _essenceStepStartIndex;
    if (session == null || start == null) return const <BoardMessage>[];
    return session.messages.sublist(start.clamp(0, session.messages.length));
  }

  // D-007: every message in an explanation exchange gets a response. The
  // first qualifying one gets D-085's fixed acknowledgment; every other one
  // gets a real turn from this category's advisor, scoped to this exchange.
  Future<void> _replyInCurrentFoundational() async {
    final session = _session;
    if (session == null) return;
    final step = _foundational[_essenceIndex];
    await _runAiCall(() async {
      await _setup.council.runAdvisorTurn(
        session: session,
        advisorKey:
            session.rotationOrder[_essenceIndex % session.rotationOrder.length],
        categoryName: step.categoryName,
        conversationHistoryOverride: _currentExchangeMessages
            .map((m) => {'advisor': m.advisorKey, 'text': m.text})
            .toList(),
      );
      final refreshed =
          await _setup.council.getActiveSession(type: BoardSessionType.setup);
      if (!mounted) return;
      setState(() => _session = refreshed ?? session);
      _scrollToBottom();
    });
  }

  Future<void> _sendEssenceReply() async {
    final text = _textController.text.trim();
    final session = _session;
    if (text.isEmpty || session == null || _busy) return;
    _textController.clear();
    var needsAdvisorReply = false;
    setState(() => _busy = true);
    try {
      await _setup.council.appendUserMessage(session.sessionId, text);
      // D-085: a fixed, zero-cost acknowledgment — never a new model
      // call — once the reply actually qualifies, before the "save
      // this" button appears. Found live: the button appearing with no
      // acknowledgment at all was a hard cut from "you typed something"
      // straight to "here's a button," nothing confirming what was said
      // actually landed. Fires at most once per category.
      if (!_essenceAcknowledged && ResonanceService.qualifies(text)) {
        _essenceAcknowledged = true;
        await _setup.council.appendAdvisorMessage(
          session.sessionId,
          session.rotationOrder[_essenceIndex % session.rotationOrder.length],
          _essenceAcknowledgment,
        );
      } else {
        needsAdvisorReply = true;
      }
      final refreshed =
          await _setup.council.getActiveSession(type: BoardSessionType.setup);
      setState(() => _session = refreshed ?? session);
      // D-070: found live — the "Save this" button (once it earns
      // showing, per _buildEssences' resonance gate above) could land
      // below the fold with nothing scrolling it into view.
      _scrollToBottom();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
    if (needsAdvisorReply && mounted) await _replyInCurrentFoundational();
  }

  // ── Habits (D-039/D-041/D-068) ──────────────────────────────────────────

  // D-068: the owner's explicit ceiling — never more than this many daily
  // habits across the whole pyramid, regardless of category count.
  static const _maxTotalHabits = 10;

  // D-146: R-SPEND's per-minute limit applies to setup too, and six
  // categories proposed back to back can exceed it. A per-minute refusal —
  // from the server or the local guard — waits out the window once, with
  // visible status, rather than blocking the whole proposal.
  static const _rateLimitWindow = Duration(seconds: 61);
  bool _habitPacing = false;

  Future<Map<String, List<String>>> _proposeHabitsPaced({
    required BoardSession session,
    required List<HabitProposalRequest> requests,
  }) async {
    Future<Map<String, List<String>>> propose() =>
        _setup.proposePyramidHabits(session: session, requests: requests);
    try {
      return await propose();
    } catch (e) {
      final perMinute = (e is RateLimitedException && e.scope == 'minute') ||
          (e is AiBudgetException && e.perMinute);
      if (!perMinute || !mounted) rethrow;
      debugPrint('SetupScreen: habit proposal hit the per-minute limit; '
          'retrying after the window resets');
      setState(() => _habitPacing = true);
      try {
        await Future<void>.delayed(_rateLimitWindow);
      } finally {
        if (mounted) setState(() => _habitPacing = false);
      }
      return propose();
    }
  }

  Future<void> _loadAllHabits() async {
    final session = _session;
    if (session == null) return;
    setState(() => _habitProposalBlocked = false);
    // D-148: habits are one derivation — every category still missing
    // habits is proposed in a single call, which also keeps setup within
    // R-SPEND's per-minute limit instead of tripping it at the last step.
    var totalCommitted = 0;
    final requests = <HabitProposalRequest>[];
    for (var i = 0; i < _categories.length; i++) {
      final c = _categories[i];
      if ((_habitsByCategory[c.name] ?? []).isNotEmpty) {
        totalCommitted += _habitsByCategory[c.name]!.length;
        continue;
      }
      final essence = _foundational
          .where((f) => f.categoryName == c.name)
          .map((f) => f.capturedEssence)
          .firstOrNull;
      // D-068: reserve at least 1 slot for every category still to come,
      // so an early category greedily using its full allowance can never
      // leave a later one with nothing — the running total this produces
      // can undershoot 10 (a category is free to propose fewer than its
      // allowance) but never exceed it.
      final remainingAfterThis = _categories.length - 1 - i;
      final maxAllowed =
          (_maxTotalHabits - totalCommitted - remainingAfterThis).clamp(1, 2);
      // Reserved up front as if this category uses its full allowance, so
      // the caps sent together in one call can never sum past the total.
      totalCommitted += maxAllowed;
      requests.add(HabitProposalRequest(
          categoryName: c.name, essence: essence, maxAllowed: maxAllowed));
    }
    if (requests.isEmpty) return;
    final names = {for (final r in requests) r.categoryName};
    setState(
        () => _habitCategoriesLoading = {..._habitCategoriesLoading, ...names});
    try {
      final proposed =
          await _proposeHabitsPaced(session: session, requests: requests);
      if (!mounted || _manual) return;
      final invalid = <String>[];
      setState(() {
        for (final r in requests) {
          final habits = proposed[r.categoryName] ?? const <String>[];
          final valid = habits.isNotEmpty &&
              habits.length <= r.maxAllowed &&
              !habits.any((h) =>
                  h.trim().isEmpty || h.length > 40 || looksLikePlaceholder(h));
          _habitsByCategory[r.categoryName] = valid ? habits : const [];
          if (!valid) invalid.add(r.categoryName);
        }
        if (invalid.isNotEmpty) _habitProposalBlocked = true;
      });
      if (invalid.isNotEmpty) {
        debugPrint('SetupScreen: invalid habit proposal for $invalid');
      }
    } catch (e) {
      // D-148: preserve the draft and expose recovery only. User-edited
      // explanations are allowed to be provisional or empty, but a
      // failed structured derivation must not become manual completion.
      debugPrint('SetupScreen: habit proposal failed for $names: $e');
      if (mounted) {
        setState(() {
          _habitProposalBlocked = true;
          for (final name in names) {
            _habitsByCategory[name] = const [];
          }
        });
      }
    } finally {
      if (mounted) {
        setState(() => _habitCategoriesLoading = {..._habitCategoriesLoading}
          ..removeAll(names));
      }
    }
  }

  /// D-138: gates "Build my pyramid" on having a first name on file —
  /// collected once, right before the pyramid is built, never re-asked
  /// on a resumed setup session that already has one. Deliberately does
  /// NOT pop FirstNameScreen before calling [_confirmHabitsAndClose]:
  /// that method's own final `pushReplacement` then replaces
  /// FirstNameScreen directly with [SetupCompletionScreen], the same
  /// flash-avoidance D-130 already established elsewhere in this exact
  /// screen chain (pop-then-push-again visibly re-shows the popped-to
  /// screen for however long the intervening work takes).
  Future<void> _onBuildMyPyramidTapped() async {
    _setup.recordBuildPyramidTap();
    final invalid = SetupService.validateHabits(_categories, _habitsByCategory);
    if (invalid != null) {
      await _showNotice('Check your habits', invalid);
      return;
    }
    final firstName = await _setup.firstName();
    if (firstName != null && firstName.isNotEmpty) {
      await _confirmHabitsAndClose();
      return;
    }
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute(settings: const RouteSettings(name: 'FirstNameScreen'), 
      builder: (context) => FirstNameScreen(onDone: () {
        Navigator.of(context).pop();
        _confirmHabitsAndClose();
      }),
    ));
  }

  Future<void> _confirmHabitsAndClose() async {
    setState(() {
      _busy = true;
      _phase = _Phase.closing;
    });
    try {
      final invalid =
          SetupService.validateHabits(_categories, _habitsByCategory);
      if (invalid != null) throw CouncilClientException(invalid);
      await _saveDraft();
      _firstName = await _setup.firstName();
      await _saveDraft();
      if (_setup.auth.isAnonymous) {
        if (widget.linkAccount != null) {
          final existing = await widget.linkAccount!();
          if (existing)
            throw CouncilClientException(
                'Resume the existing account instead of replacing its pyramid.');
          if (_setup.auth.isAnonymous)
            throw CouncilClientException('Link your account to finish.');
        } else {
          if (!mounted) return;
          // D-112: the anonymous account this draft was built in, captured
          // before linking can switch to an existing account.
          final draftUid = _setup.auth.currentUid;
          await Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => AccountCreationScreen(
                    onPause: () {
                      Navigator.of(context).pop();
                      _pause();
                    },
                    onDone: ({required switchedToExistingAccount}) async {
                      if (switchedToExistingAccount &&
                          draftUid != null &&
                          await _accountHasPyramidOrUnknown() &&
                          await _adoptNewPyramidIfChosen(draftUid)) {
                        if (!mounted) return;
                        Navigator.of(context).pop();
                        Navigator.of(context).pop();
                        await _confirmHabitsAndClose();
                        return;
                      }
                      if (switchedToExistingAccount) {
                        final uid = _setup.auth.currentUid;
                        if (uid != null) {
                          await SyncService.instance
                              .replaceLocalCacheFromCloud(uid);
                        }
                        if (mounted)
                          Navigator.of(context)
                              .pushNamedAndRemoveUntil('/', (route) => false);
                        return;
                      }
                      Navigator.of(context).pop();
                      Navigator.of(context).pop();
                      await _confirmHabitsAndClose();
                    },
                  ),
              settings: const RouteSettings(name: 'setup-account-link')));
          return;
        }
      }
      await _saveDraft(cloud: true);
      await _setup.acknowledgeCompletion(_session!);
      await _setup.materializeDraft(
          _session!,
          _categories,
          _foundational
              .map((f) => {
                    'categoryId': f.categoryId,
                    'essence': f.capturedEssence ?? ''
                  })
              .toList(),
          _habitsByCategory);
      setState(() => _phase = _Phase.reveal);
      await _saveDraft();
      await _showCompletion();
    } on AiBudgetException catch (e) {
      // Found live: this whole method had no catch clause at all — any
      // failure here (most plausibly this one, a client-side rate/day
      // budget, after enough setup runs in one day) left the user
      // permanently stuck on the "closing" phase's static text with no
      // error shown and no way back, only `_busy` quietly reset to false
      // by the finally block underneath. Reverting to the habits phase
      // means "Build my pyramid" is tappable again once the real cause
      // (budget, network, spend cap) clears, instead of a dead end.
      setState(() {
        _error = e.message;
        _phase = _Phase.habits;
      });
    } on SpendLimitException catch (e) {
      setState(() {
        _error = e.toString();
        _phase = _Phase.habits;
      });
    } on CouncilClientException catch (e) {
      setState(() {
        _error = e.message;
        _phase = _Phase.habits;
      });
    } catch (e, st) {
      debugPrint('SetupScreen: _confirmHabitsAndClose failed: $e\n$st');
      setState(() {
        _error = 'Something went wrong finishing setup. Please try again.';
        _phase = _Phase.habits;
      });
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _saveDraft();
      }
    }
  }

  Widget _completionScreen(VoidCallback done) =>
      widget.completionBuilder?.call(done) ??
      SetupCompletionScreen(onDone: done);
  Widget _permissionScreen(VoidCallback done) =>
      widget.permissionBuilder?.call(done) ??
      PushPermissionScreen(onDone: done);

  Future<void> _showCompletion() async {
    final entitlement = await _setup.entitlementState();
    if (!mounted) return;
    final navigator = Navigator.of(context);
    Future<void> permissions() async {
      _phase = _Phase.permission;
      await _saveDraft();
      if (!navigator.mounted) return;
      navigator.pushReplacement(MaterialPageRoute(
          settings: const RouteSettings(name: 'SetupPermissionScreen'),
          builder: (_) => _permissionScreen(() async {
                _phase = _Phase.finished;
                await _saveDraft();
                if (navigator.mounted)
                  navigator.pushNamedAndRemoveUntil('/', (route) => false);
              })));
    }

    if (_phase == _Phase.permission) {
      await permissions();
      return;
    }
    navigator.pushReplacement(MaterialPageRoute(
        settings: const RouteSettings(name: 'SetupCompletionScreen'),
        builder: (_) => _completionScreen(() => navigator.pushReplacement(
            MaterialPageRoute(settings: const RouteSettings(name: 'TrialDisclosureScreen'), 
                builder: (_) => TrialDisclosureScreen(
                    entitlement: entitlement, onDone: permissions))))));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      body: ChatBackdrop(
        child: SafeArea(
          child: Stack(
            children: [
              Column(
                children: [
                  Wrap(children: [
                    TextButton(
                        onPressed: _startOver, child: const Text('Start over')),
                    if (_error != null)
                      TextButton(
                          onPressed: _busy ? null : _retryCurrentPhase,
                          child: Text(_retryLabel)),
                  ]),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(_error!,
                              style: const TextStyle(color: Colors.redAccent)),
                          const SizedBox(height: 4),
                          const Text(
                              'Retry repeats only the step that failed. '
                              'Everything you have done so far is saved.',
                              style:
                                  TextStyle(color: AppColors.textSecondary)),
                        ],
                      ),
                    ),
                  Expanded(child: _buildBody()),
                  if (_phase == _Phase.opening ||
                      _phase == _Phase.openingRound ||
                      _phase == _Phase.refining ||
                      _phase == _Phase.essences ||
                      _awaitingVisionSteeringReply)
                    _buildTextInput(),
                ],
              ),
              Positioned(
                top: 8,
                right: 8,
                child: SetupProgressIndicator(progress: _progressFor(_phase)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  double _progressFor(_Phase phase) {
    switch (phase) {
      case _Phase.opening:
        return 0.05;
      case _Phase.openingRound:
        return 0.15;
      case _Phase.openingVision:
        return 0.25;
      case _Phase.tierIntro:
        return 0.3;
      case _Phase.categories:
        return 0.35;
      case _Phase.refining:
        return 0.3;
      case _Phase.essenceIntro:
        return 0.35;
      case _Phase.essences:
        return 0.35 + 0.3 * (_essenceIndex / 3);
      case _Phase.habits:
        return 0.8;
      case _Phase.reveal:
      case _Phase.permission:
      case _Phase.finished:
      case _Phase.closing:
        return 0.95;
    }
  }

  Future<void> _retryCurrentPhase() async {
    setState(() => _error = null);
    switch (_phase) {
      case _Phase.openingVision:
        if (_visionSteering && _visionSteeringQuestion == null) {
          await _startVisionSteering();
        } else if (_visionSteering && _visionSteeringReply != null) {
          await _regenerateSteeredVision();
        } else if (!_visionSteering) {
          await _deriveOpeningVisionStatement();
        }
        break;
      case _Phase.categories:
        await _loadCategories(existingCategories: _refinementContext);
        break;
      case _Phase.essences:
        // A failed reply to the person's own message is retried as that
        // reply; otherwise the category's opening question is.
        final exchange = _currentExchangeMessages;
        if (exchange.isNotEmpty && exchange.last.advisorKey == 'user') {
          await _replyInCurrentFoundational();
        } else {
          await _askAboutCurrentFoundational();
        }
        break;
      case _Phase.habits:
        // Missing proposals are asked for again; with every category
        // filled, the failure was finishing setup, so that is retried.
        setState(() => _habitProposalBlocked = false);
        if (_habitsMissing) {
          await _loadAllHabits();
        } else {
          await _onBuildMyPyramidTapped();
        }
        break;
      default:
        if (_session == null) {
          await _load();
        } else {
          await _runMiraTurn();
        }
    }
  }

  bool get _habitsMissing =>
      _categories.any((c) => (_habitsByCategory[c.name] ?? const []).isEmpty);

  // Names exactly what Retry will repeat, matching _retryCurrentPhase.
  String get _retryLabel {
    switch (_phase) {
      case _Phase.openingVision:
        if (_visionSteering && _visionSteeringQuestion == null) {
          return 'Retry the question';
        }
        return _visionSteering
            ? 'Retry rewriting the statement'
            : 'Retry writing the statement';
      case _Phase.categories:
        return 'Retry proposing categories';
      case _Phase.essences:
        return 'Retry the reply';
      case _Phase.habits:
        return _habitsMissing
            ? 'Retry missing habits'
            : 'Retry building my pyramid';
      default:
        return _session == null ? 'Retry starting setup' : 'Retry the reply';
    }
  }

  Future<void> _reviewExplanation(String initial) async {
    final controller = TextEditingController(text: initial);
    final accepted = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
              title: const Text('Why this matters to you'),
              content: TextField(
                  controller: controller, maxLength: 1000, maxLines: 5),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Cancel')),
                TextButton(
                    onPressed: () => Navigator.pop(context, controller.text),
                    child: const Text('Save explanation'))
              ],
            ));
    controller.dispose();
    if (accepted != null) await _acceptEssence(accepted);
  }

  Widget _buildBody() {
    switch (_phase) {
      case _Phase.opening:
        return _buildTranscript([_openingMessage],
            typingAdvisorKey: _busy ? 'mira' : null);
      case _Phase.openingRound:
        // D-052/D-031: Mira's opening line is never persisted to Firestore
        // (it's fixed, client-only copy) — only the user's reply and each
        // advisor's turn are. A session resumed after an earlier launch
        // failed mid-round (e.g. a backend call that errored before any
        // advisor replied) therefore has real messages but no Mira line at
        // all, and would otherwise render straight into an unframed
        // transcript with no visible Council prompt. Always prepending it
        // here — cheap, since it's static — means the user sees Mira's
        // opening on every render of this phase, resumed or not.
        return _buildTranscript([_openingMessage, ...?_session?.messages],
            typingAdvisorKey: _busy ? 'mira' : null);
      case _Phase.openingVision:
        return _buildOpeningVision();
      case _Phase.tierIntro:
        return _buildTierIntro();
      case _Phase.categories:
        return _buildCategories();
      case _Phase.refining:
        // D-052/D-077: found live — refining renders the conversation from
        // its start, but Mira's opening line is never persisted (it's
        // fixed, client-only copy, same as the openingRound case above),
        // so without prepending it here it silently vanished the moment a
        // user tapped "Not quite right" and came back to the chat. The
        // refinement prompt itself IS persisted (see appendAdvisorMessage)
        // and is already part of session.messages — only the very first
        // line needs reconstructing.
        return _buildTranscript([_openingMessage, ...?_session?.messages],
            typingAdvisorKey: _busy ? 'mira' : null);
      case _Phase.essenceIntro:
        return _buildEssenceIntro();
      case _Phase.essences:
        return _buildEssences();
      case _Phase.habits:
        return _buildHabits();
      case _Phase.reveal:
      case _Phase.permission:
      case _Phase.finished:
      case _Phase.closing:
        // D-034: this phase covers committing habits, the closing
        // synthesis, syncing, and requesting the trial — "writing your
        // vision statement" named only one of those four steps and read
        // as wrong/stuck-sounding once the others were running.
        return const Center(
          child: Text('Building your pyramid…',
              style: TextStyle(color: AppColors.textSecondary)),
        );
    }
  }

  // D-083: every caller of this in opening/openingRound/refining is a
  // solo-Mira conversation (D-074) — 'mira' is always correct, unlike
  // session.nextAdvisorKey, which reflects a shuffled four-advisor
  // rotationOrder that setup sessions carry but never actually use for
  // these turns.
  Widget _buildTranscript(List<BoardMessage> messages,
      {String? typingAdvisorKey}) {
    return CouncilTranscript(
      messages: messages,
      scrollController: _scrollController,
      typingAdvisorKey: typingAdvisorKey,
    );
  }

  // D-067: the explicit handoff between confirming categories and being
  // dropped back into chat for essence-deepening — plain typography over
  // the existing ChatBackdrop (this phase's content, like every other
  // phase's, renders inside SetupScreen's own ChatBackdrop already; a
  // second, different full-bleed backdrop stacked on top of it would
  // fight rather than match). OnboardingStyles gives it the same type
  // scale as the welcome screen without introducing a second background
  // treatment for one screen.
  // D-096: this is the first mention of "the Council of Advisors" anywhere
  // in setup, so it introduces the concept before using the term again —
  // who the four advisors are, shown with their real portraits (D-022's
  // ported AdvisorConfig) and a short description each — rather than the
  // previous copy, which said "The Council will ask..." for what is
  // actually just Mira, alone, per D-071.
  Widget _buildEssenceIntro() {
    Widget advisorRow(AdvisorConfig advisor) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CircleAvatar(
              radius: 26,
              backgroundColor: advisor.fallbackColor,
              backgroundImage: AssetImage(advisor.assetPath),
              onBackgroundImageError: (_, __) {},
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${advisor.name} — ${advisor.title}',
                      style: OnboardingStyles.buttonLabel.copyWith(
                          color: AppColors.textPrimary, fontSize: 15)),
                  const SizedBox(height: 3),
                  Text(advisor.description,
                      style: const TextStyle(
                          color: AppColors.textSecondary,
                          fontSize: 13,
                          height: 1.35)),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 40, 28, 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Meet the Council of Advisors.',
            style: OnboardingStyles.headline,
          ),
          const SizedBox(height: 14),
          OnboardingStyles.accentDivider,
          const SizedBox(height: 16),
          const Text(
            // D-084: each foundational category is explored by a different
            // advisor, so this introduces them rather than promising Mira.
            "Green Pyramid is built around four advisors, each with their "
            "own way of seeing things. Until now you've been talking only "
            "with Mira. As you go deeper into your three foundational "
            "categories, you're talking with the wider Council of "
            "Advisors: each category is explored by a different advisor. "
            "Once your "
            "pyramid exists, all four are here whenever you want a fuller "
            "conversation.",
            style: OnboardingStyles.subhead,
          ),
          const SizedBox(height: 24),
          for (final key in AdvisorConfig.orderedKeys)
            advisorRow(AdvisorConfig.forKey(key)),
          const SizedBox(height: 8),
          const Text(
            "Now, three questions worth sitting with. Mira will ask about "
            "your top three values, one at a time. What you say here is "
            "what makes every habit — and every conversation from here on "
            "— actually fit you, instead of being generic.",
            style: OnboardingStyles.subhead,
          ),
          const SizedBox(height: 32),
          SizedBox(
            width: double.infinity,
            height: 56,
            child: ElevatedButton(
              onPressed: _busy ? null : _beginEssenceDeepening,
              style: OnboardingStyles.primaryButton,
              child: const Text("Let's go deeper",
                  style: OnboardingStyles.buttonLabel),
            ),
          ),
        ],
      ),
    );
  }

  // D-092: a plain, static explainer of the pyramid's three tiers — no
  // dependency on `_categories` (which may still be loading in the
  // background, same as _buildEssenceIntro's D-067 precedent), shown
  // once before the derived categories themselves so their arrangement
  // ("three foundational, two essential, one peak," P-6/D-038) reads as
  // legible structure rather than an unexplained layout.
  // D-093: shown once, right after the opening conversation's real
  // conclusion — before categories, essences, or habits exist. Loading
  // state while _visionStatement is still null (generation takes a real
  // model call), matching this screen's own explicit-wait convention
  // rather than a bare spinner with no words (compare _buildHabits'
  // equivalent state).
  Widget _buildOpeningVision() {
    if (_manual)
      return Padding(
          padding: const EdgeInsets.all(24),
          child: ListView(children: [
            const Text('Your vision, in your own words',
                style: OnboardingStyles.headline),
            TextFormField(
                initialValue: _visionStatement ?? '',
                maxLength: 4000,
                maxLines: 5,
                onChanged: (value) => setState(() => _visionStatement = value)),
            ElevatedButton(
                onPressed: _proceedFromOpeningVision,
                child: const Text('Next')),
          ]));
    if (_visionSteering) return _buildVisionSteering();
    if (_visionStatement == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 20),
            Text('Writing your vision statement…',
                style: OnboardingStyles.subhead, textAlign: TextAlign.center),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28),
      child: ListView(
        children: [
          const SizedBox(height: 24),
          const Text('Here is who you are becoming.',
              style: OnboardingStyles.headline),
          const SizedBox(height: 14),
          OnboardingStyles.accentDivider,
          const SizedBox(height: 20),
          Text(_visionStatement!, style: OnboardingStyles.subhead),
          const SizedBox(height: 28),
          Padding(
            padding: const EdgeInsets.only(bottom: 28),
            child: SizedBox(
              width: double.infinity,
              height: 56,
              child: ElevatedButton(
                onPressed: _busy ? null : _proceedFromOpeningVision,
                style: OnboardingStyles.primaryButton,
                child: const Text('Next', style: OnboardingStyles.buttonLabel),
              ),
            ),
          ),
          // D-093: steer the statement without redoing the interview.
          Padding(
            padding: const EdgeInsets.only(bottom: 28),
            child: SizedBox(
              width: double.infinity,
              height: 56,
              child: OutlinedButton(
                onPressed: _busy ? null : _startVisionSteering,
                child: const Text('Change this statement'),
              ),
            ),
          ),
          // D-042: return to an earlier statement after steering.
          if (_visionHistory.length > 1)
            Padding(
              padding: const EdgeInsets.only(bottom: 28),
              child: TextButton(
                onPressed: _busy ? null : _showVisionHistory,
                child: const Text('Previous statements'),
              ),
            ),
        ],
      ),
    );
  }

  // D-093: the single steering turn — Mira's question (typing indicator
  // while she forms it), the person's answer, then the typing indicator
  // again while the statement is rewritten.
  Widget _buildVisionSteering() {
    final now = DateTime.now();
    return Column(
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: _busy ? null : _cancelVisionSteering,
            child: const Text('Keep the current statement'),
          ),
        ),
        Expanded(
          child: _buildTranscript([
            if (_visionSteeringQuestion != null)
              BoardMessage(
                  advisorKey: 'mira',
                  text: _visionSteeringQuestion!,
                  timestamp: now),
            if (_visionSteeringReply != null)
              BoardMessage(
                  advisorKey: 'user', text: _visionSteeringReply!, timestamp: now),
          ], typingAdvisorKey: _busy ? 'mira' : null),
        ),
      ],
    );
  }

  Widget _buildTierIntro() {
    Widget tierRow({
      required String label,
      required String blurb,
      required double widthFactor,
      required Color color,
    }) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          FractionallySizedBox(
            widthFactor: widthFactor,
            child: Container(
              height: 48,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                label,
                style: OnboardingStyles.buttonLabel
                    .copyWith(color: AppColors.background, fontSize: 14),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            blurb,
            textAlign: TextAlign.center,
            style: const TextStyle(
                color: AppColors.textSecondary, fontSize: 13, height: 1.35),
          ),
        ],
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28),
      child: ListView(
        children: [
          const SizedBox(height: 24),
          const Text('Your pyramid has three tiers.',
              style: OnboardingStyles.headline),
          const SizedBox(height: 14),
          OnboardingStyles.accentDivider,
          const SizedBox(height: 20),
          tierRow(
            label: 'PEAK',
            blurb: 'One value — the single thing at the very top.',
            widthFactor: 0.42,
            color: AppColors.brandGreen,
          ),
          const SizedBox(height: 14),
          tierRow(
            label: 'ESSENTIAL',
            blurb: 'Two values that matter deeply, right behind it.',
            widthFactor: 0.68,
            color: AppColors.brandGreen.withValues(alpha: 0.75),
          ),
          const SizedBox(height: 14),
          tierRow(
            label: 'FOUNDATIONAL',
            blurb: 'Three values everything else is built on.',
            widthFactor: 0.94,
            color: AppColors.brandGreen.withValues(alpha: 0.55),
          ),
          const SizedBox(height: 22),
          // D-092 amendment (D-093 round): the owner asked for "a little
          // bit more detail about the hierarchy, and why the hierarchy
          // matters in terms of habits — that habits fall into those
          // categories, and that some habits matter more than other
          // habits because of these categories that they are in." Ties
          // directly to D-018's existing mechanic (foundational > essential
          // > peak weight order) rather than inventing new meaning.
          const Text(
            'Every habit you build lives inside one of these tiers. A '
            "missed foundational habit gets more of the Council of "
            "Advisors' attention than a missed peak one — the tiers "
            "aren't just labels, they shape how much each habit matters.",
            style: OnboardingStyles.subhead,
          ),
          const SizedBox(height: 28),
          Padding(
            padding: const EdgeInsets.only(bottom: 28),
            child: SizedBox(
              width: double.infinity,
              height: 56,
              child: ElevatedButton(
                onPressed: _busy
                    ? null
                    : () => setState(() {
                          _tierIntroShown = true;
                          _phase = _Phase.categories;
                        }),
                style: OnboardingStyles.primaryButton,
                child: const Text('Next', style: OnboardingStyles.buttonLabel),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategories() {
    if (_categories.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    Widget tierSection(
        String label, int capacity, Iterable<CategoryProposal> items) {
      final list = items.toList();
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // D-038: every tier always holds exactly its fixed count
            // (3/2/1) — shown here so a tier can never quietly read as
            // empty or overfull the way it used to when a move onto a
            // full tier silently duplicated a position.
            Text('$label (${list.length}/$capacity)',
                style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            for (final c in list)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: GestureDetector(
                  onLongPress: () => _changeTier(_categories.indexOf(c)),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(
                      color: AppColors.surfaceHigh,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                          color: AppColors.brandGreen.withValues(alpha: 0.18)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(c.name,
                                  style: const TextStyle(
                                      color: AppColors.textPrimary,
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600)),
                              if (c.description != null) ...[
                                const SizedBox(height: 3),
                                Text(c.description!,
                                    style: const TextStyle(
                                        color: AppColors.textSecondary,
                                        fontSize: 13,
                                        height: 1.35)),
                              ],
                            ],
                          ),
                        ),
                        // D-092: name and description are edited together,
                        // in one place, matching D-088's shared category
                        // editor — this screen is the one exception that
                        // can't reuse showCategoryEditSheet, since these
                        // categories are still in-memory proposals, not
                        // yet committed rows a category id exists for.
                        TextButton(
                          onPressed: () =>
                              _editCategory(_categories.indexOf(c)),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 4),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: const Text('Edit'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.all(16),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Here is what I heard.',
                style: TextStyle(color: AppColors.textPrimary, fontSize: 18)),
            const SizedBox(height: 4),
            const Text(
                'Tap Edit to change a name or description. Hold to move it to a different tier.',
                style: TextStyle(color: AppColors.textSecondary, fontSize: 13)),
            for (final tier in _tierDefinitions)
              tierSection(tier.$1, tier.$2.length,
                  _categories.where((c) => tier.$2.contains(c.position))),
            const SizedBox(height: 16),
            // D-092: once any card has been hand-edited, that edit is
            // itself the confirmation — "Not quite right" (re-enter chat)
            // and a separate "This feels right" tap both stop making
            // sense, so only Next remains, performing the exact same
            // commit _confirmCategories already does.
            if (_categoriesEdited)
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _busy ? null : _confirmCategories,
                  child: const Text('Next'),
                ),
              )
            else
              // D-077: "Not quite right" re-enters the conversation
              // instead of only offering to accept the proposal — the
              // owner specifically wanted a way to keep working on the
              // list, not just confirm or abandon it.
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _busy ? null : _requestRefinement,
                      child: const Text('Not quite right'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: _busy ? null : _confirmCategories,
                      child: const Text('This feels right'),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildEssences() {
    if (_foundational.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    final step = _foundational[_essenceIndex];
    // D-070: found live — this used to render the whole session's
    // messages, unscoped. Setup is one continuous session (D-032), so
    // that included the entire opening conversation that already built
    // the pyramid (Mira's own readyToBuild closing line among it) sitting
    // directly above this category's actual question, and — for the 2nd
    // and 3rd categories — every earlier category's essence exchange too.
    // _essenceStepStartIndex, captured right before this category's
    // question is asked (_askAboutCurrentFoundational), scopes the view
    // to just this category's own Q&A.
    final stepMessages = _currentExchangeMessages;
    // D-070: gated on the same resonance bar _acceptEssence itself
    // enforces (ResonanceService.qualifies), not merely "any reply
    // exists" — found live, the button used to appear the instant any
    // message landed, including a short filler reply nowhere near
    // substantial enough, so tapping it immediately bounced with a
    // snackbar. The button now only ever appears once it will actually
    // work.
    final userMessages =
        stepMessages.where((m) => m.advisorKey == 'user').toList();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Text(
              'Going deeper: ${step.categoryName} (${_essenceIndex + 1} of 3)',
              style: const TextStyle(color: AppColors.textSecondary)),
        ),
        Expanded(
            child: _buildTranscript(
          stepMessages,
          // D-084: matches _askAboutCurrentFoundational's per-category
          // rotation pick, not a hardcoded 'mira'.
          typingAdvisorKey: (_busy && _session != null)
              ? _session!
                  .rotationOrder[_essenceIndex % _session!.rotationOrder.length]
              : null,
        )),
        Padding(
          padding: const EdgeInsets.all(12),
          child: SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: () => _reviewExplanation(userMessages.isEmpty
                  ? (_textController.text.trim())
                  : userMessages.last.text),
              child: const Text("That's it — save this"),
            ),
          ),
        ),
      ],
    );
  }

  // D-039: the auto-generated set is a starting point, never the only
  // option — the user can reword any of them, drop them (the chip's own
  // x), or write one of their own from scratch.
  void _editHabit(String categoryName, String current) {
    final controller = TextEditingController(text: current);
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('Say it your way',
            style: TextStyle(color: AppColors.textPrimary)),
        content: TextField(
          controller: controller,
          style: const TextStyle(color: AppColors.textPrimary),
          autofocus: true,
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel')),
          TextButton(
            onPressed: () {
              final text = AiGuard.sanitizeField(controller.text, maxChars: 40);
              if (text.isNotEmpty) {
                setState(() {
                  _error = null;
                  _habitsByCategory[categoryName] = [
                    for (final h in _habitsByCategory[categoryName] ?? const [])
                      if (h == current) text else h,
                  ];
                });
              }
              Navigator.pop(context);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  // D-112: if the check itself fails, ask anyway — a needless question is
  // harmless, silently replacing the new setup is not.
  Future<bool> _accountHasPyramidOrUnknown() async {
    try {
      return await _setup.currentAccountHasPyramid();
    } catch (e) {
      debugPrint('SetupScreen: could not check for an existing pyramid: $e');
      return true;
    }
  }

  // D-112: the account just signed into already has a pyramid. Asks which
  // to keep; "Use the pyramid I just built" is confirmed separately because
  // it erases the account's existing pyramid. Returns true once the new
  // draft has been moved into the account (setup then completes with it),
  // false to keep the existing pyramid — the draft stays on this device
  // either way. A failed move explains itself and asks again.
  Future<bool> _adoptNewPyramidIfChosen(String draftUid) async {
    while (mounted) {
      final useNew = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text('This account already has a pyramid',
              style: TextStyle(color: AppColors.textPrimary)),
          content: const Text(
              'The account you signed in with already holds a pyramid from '
              'an earlier setup. Which one do you want to keep?',
              style: TextStyle(color: AppColors.textSecondary)),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Keep my existing pyramid')),
            TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Use the pyramid I just built')),
          ],
        ),
      );
      if (useNew != true || !mounted) return false;
      final confirmed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text('Replace your existing pyramid?',
              style: TextStyle(color: AppColors.textPrimary)),
          content: const Text(
              'This erases the categories, habits, explanations and check-in '
              'history saved in that account and replaces them with the '
              'pyramid you just built. This cannot be undone.',
              style: TextStyle(color: AppColors.textSecondary)),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Go back')),
            TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Replace it')),
          ],
        ),
      );
      if (confirmed != true) continue;
      try {
        await _setup.adoptDraftIntoExistingAccount(fromUid: draftUid);
        return true;
      } on CouncilClientException catch (e) {
        if (mounted) await _showNotice('Could not switch pyramids', e.message);
      } catch (e) {
        debugPrint('SetupScreen: adopting the new pyramid failed: $e');
        if (mounted) {
          await _showNotice(
              'Could not switch pyramids',
              'Something went wrong moving your new pyramid. It is still '
                  'saved on this device; try again.');
        }
      }
    }
    return false;
  }

  // A limit or validation message the person resolves themselves — shown as
  // a dismissible dialog, not the persistent error line, which is reserved
  // for failures that Retry can fix.
  Future<void> _showNotice(String title, String message) => showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          backgroundColor: AppColors.surface,
          title: Text(title,
              style: const TextStyle(color: AppColors.textPrimary)),
          content: Text(message,
              style: const TextStyle(color: AppColors.textSecondary)),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('OK')),
          ],
        ),
      );

  void _addHabit(String categoryName) {
    final blocked =
        SetupService.habitAddBlockedReason(categoryName, _habitsByCategory);
    if (blocked != null) {
      _showNotice('Remove a habit first', blocked);
      return;
    }
    final controller = TextEditingController();
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('Add a habit',
            style: TextStyle(color: AppColors.textPrimary)),
        content: TextField(
          controller: controller,
          style: const TextStyle(color: AppColors.textPrimary),
          autofocus: true,
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel')),
          TextButton(
            onPressed: () {
              final text = AiGuard.sanitizeField(controller.text, maxChars: 40);
              if (text.isNotEmpty) {
                setState(() {
                  _error = null;
                  _habitsByCategory[categoryName] = [
                    ...?_habitsByCategory[categoryName],
                    text,
                  ];
                });
              }
              Navigator.pop(context);
            },
            child: const Text('Add'),
          ),
        ],
      ),
    );
  }

  Widget _buildHabits() {
    if (_habitProposalBlocked) {
      // D-148: rate limits and AI failures offer retry, not only
      // start-over. Retry keeps every habit already proposed and asks only
      // for the categories still missing.
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Setup could not finish the habit proposal.'),
            const SizedBox(height: 8),
            const Text('Retry the proposal or discard this setup and start again.'),
            const SizedBox(height: 8),
            const Text(
                'Everything you have done so far is saved. Retry asks only '
                'for the categories that are still missing habits.',
                style: TextStyle(color: AppColors.textSecondary)),
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              height: 56,
              child: ElevatedButton(
                onPressed: _busy ? null : _retryCurrentPhase,
                style: OnboardingStyles.primaryButton,
                child: const Text('Retry', style: OnboardingStyles.buttonLabel),
              ),
            ),
          ],
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // D-069: explicit, not implicit — the chips below are editable
          // right here, but nothing said so in words, and nothing said
          // these default to a daily schedule (D-041) or that either fact
          // still holds after setup ends. Found live: the owner asked for
          // this stated plainly before the completion reveal, not left
          // for the person to infer from the chips' own affordances.
          const Padding(
            padding: EdgeInsets.only(bottom: 16),
            child: Text(
              "Here's what you'll track daily. Tap any habit to reword it, "
              "or the x to drop it — and you can change all of this again "
              "anytime after setup, from the category itself.",
              style: TextStyle(color: AppColors.textSecondary, height: 1.4),
            ),
          ),
          for (final c in _categories) ...[
            Text(c.name,
                style: const TextStyle(
                    color: AppColors.textPrimary, fontWeight: FontWeight.bold)),
            if (_habitCategoriesLoading.contains(c.name))
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: LinearProgressIndicator(),
              )
            else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final h in _habitsByCategory[c.name] ?? const [])
                    // D-097: found live — a habit that runs past the
                    // model's own length guidance was hard-clipped
                    // mid-word by the chip's edge, with no ellipsis and
                    // no visual sign anything was cut off. Bounding the
                    // chip's width and letting Text handle the overflow
                    // is a defensive backstop independent of the prompt
                    // fix — the tool schema's own maxLength isn't
                    // strictly enforced by the model either, so the UI
                    // must degrade gracefully regardless.
                    ConstrainedBox(
                      constraints: BoxConstraints(
                          maxWidth: MediaQuery.of(context).size.width * 0.7),
                      child: InputChip(
                        label: Text(h,
                            overflow: TextOverflow.ellipsis, maxLines: 1),
                        backgroundColor: AppColors.surfaceHigh,
                        labelStyle:
                            const TextStyle(color: AppColors.textPrimary),
                        // The auto-generated ones are a starting point, not
                        // the final word: tap to change the wording, the x
                        // to drop it entirely.
                        onPressed: () => _editHabit(c.name, h),
                        onDeleted: () => setState(() {
                          // Any earlier failure message is stale once the
                          // habits change.
                          _error = null;
                          _habitsByCategory[c.name] = [
                            for (final x in _habitsByCategory[c.name]!)
                              if (x != h) x,
                          ];
                        }),
                      ),
                    ),
                  ActionChip(
                    avatar: const Icon(Icons.add,
                        size: 18, color: AppColors.brandGreen),
                    label: const Text('Add'),
                    backgroundColor: AppColors.surfaceHigh,
                    labelStyle: const TextStyle(color: AppColors.brandGreen),
                    onPressed: () => _addHabit(c.name),
                  ),
                ],
              ),
            const SizedBox(height: 16),
          ],
          // Shown beside the button the person is waiting on, not at the
          // top of a list they have scrolled past.
          if (_habitPacing)
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Text(
                  'Pausing about a minute to stay within request limits, '
                  'then finishing the rest of your habits.',
                  style: TextStyle(color: AppColors.textSecondary)),
            ),
          // The last action in setup, so it reads as the finish line: a
          // labelled final step and the full-width brand-green button.
          const SizedBox(height: 8),
          const Text('Final step — this is it',
              style: TextStyle(
                  color: AppColors.brandGreen,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.5)),
          const SizedBox(height: 4),
          const Text(
              'Everything you have shared comes together now. One tap and '
              'your pyramid takes shape. You can fine-tune any habit later.',
              style: TextStyle(color: AppColors.textSecondary)),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 56,
            child: ElevatedButton(
              onPressed: (_busy || _habitCategoriesLoading.isNotEmpty)
                  ? null
                  : _onBuildMyPyramidTapped,
              style: OnboardingStyles.primaryButton,
              child: const Text('Build my pyramid',
                  style: OnboardingStyles.buttonLabel),
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Widget _buildTextInput() {
    return ChatInputBar(
      controller: _textController,
      enabled: !_busy,
      onSubmit: _onSubmitText,
    );
  }

  void _onSubmitText() {
    if (_phase == _Phase.opening ||
        _phase == _Phase.openingRound ||
        _phase == _Phase.refining) {
      // D-074/D-077: the same handler serves the very first reply, every
      // back-and-forth exchange after it, and every refinement reply —
      // Mira decides when she has enough, not a fixed turn count, so
      // there is no separate "continue the round" path.
      _sendOpeningReply();
    } else if (_phase == _Phase.essences) {
      _sendEssenceReply();
    } else if (_awaitingVisionSteeringReply) {
      _sendVisionSteeringReply();
    }
  }

  // D-093: the reply box shows only for the single steering answer — once
  // it is sent, the regenerated statement replaces the chat.
  bool get _awaitingVisionSteeringReply =>
      _phase == _Phase.openingVision &&
      _visionSteering &&
      _visionSteeringQuestion != null &&
      _visionSteeringReply == null;
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
