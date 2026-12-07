import 'dart:convert';
import 'package:crypto/crypto.dart';

import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import 'model_output_guard.dart';
import 'timeouts.dart';

/// Thrown when a Council backend call fails (network, App Check, or a
/// backend error). The message is user-presentable.
class CouncilClientException implements Exception {
  final String message;
  CouncilClientException(this.message);
  @override
  String toString() => message;
}

/// D-146: the server's R-SPEND call-frequency limit (which applies to setup
/// too) refused this call. Still a [CouncilClientException], so existing
/// handlers show its message; [scope] ('minute' or 'day') lets a caller wait
/// out a per-minute window instead of failing.
class RateLimitedException extends CouncilClientException {
  final String scope;
  RateLimitedException(this.scope)
      : super(scope == 'minute'
            ? 'Too many requests at once. Give it a minute and try again.'
            : "You have reached today's request limit. It resets tomorrow.");
}

/// D-061: thrown when the account has reached its spend cap. Distinct from
/// [CouncilClientException] so the screen can present "you've reached your
/// limit" rather than a generic failure.
class SpendLimitException implements Exception {
  final double totalSpendUsd;
  final double spendCapUsd;
  SpendLimitException({required this.totalSpendUsd, required this.spendCapUsd});
  @override
  String toString() =>
      'Spend limit reached (\$${totalSpendUsd.toStringAsFixed(2)} of'
      ' \$${spendCapUsd.toStringAsFixed(2)})';
}

/// D-148: thrown once a setup session hits its 40-model-call bound. Setup
/// is meant to close gracefully on approach, not hit this — reaching it is
/// the backstop, not the expected path.
class SetupCallLimitException implements Exception {
  final int count;
  SetupCallLimitException({required this.count});
  @override
  String toString() => 'Setup call limit reached ($count calls)';
}

/// D-014: thrown when the backend refuses a non-setup AI call because the
/// account is neither trialing nor subscribed. The client-side gate (e.g.
/// CouncilCategoryPicker) is expected to catch this case before ever
/// reaching the network — this is the server-authoritative backstop for
/// when a local cache is stale.
class EntitlementRequiredException implements Exception {
  final String entitlement;
  EntitlementRequiredException({required this.entitlement});
  @override
  String toString() => 'Entitlement required (currently: $entitlement)';
}

/// D-148: one category's share of a whole-pyramid habit proposal.
class HabitProposalRequest {
  const HabitProposalRequest({
    required this.categoryName,
    this.essence,
    required this.maxAllowed,
  });
  final String categoryName;
  final String? essence;
  final int maxAllowed;
}

class AdvisorTurnResult {
  final String reply;
  final int inputTokens;
  final int outputTokens;
  // D-074: only meaningful for a solo setup turn (isSetup: true) — false,
  // unused, for every other caller's free-text reply.
  final bool readyToBuild;
  const AdvisorTurnResult({
    required this.reply,
    required this.inputTokens,
    required this.outputTokens,
    this.readyToBuild = false,
  });
}

class CategoryProposal {
  final int position;
  final String name;
  // D-038: a short resonant line, distinct from the name — null on a
  // category the user has hand-renamed (AiGuard.sanitizeField input has
  // no description of its own to carry over).
  final String? description;
  const CategoryProposal(
      {required this.position, required this.name, this.description});
}

/// D-030/D-037: the transport for every Council backend call. Calls Green
/// Pyramid's own Cloud Function (not Kansei's), authenticated with both a
/// Firebase App Check token (proves the genuine app binary) and a Firebase
/// ID token (proves which account, so D-061's
/// spend cap and D-148's setup call count charge the right one). D-145's
/// model identifier lives entirely on the backend; this client never names
/// a model.
class CouncilClient {
  // Not private — tests subclass this and override the request methods
  // rather than mocking HTTP, since the real methods' only job is transport.
  CouncilClient();
  static final CouncilClient instance = CouncilClient();
  static const _uuid = Uuid();

  static const String _baseUrl =
      'https://us-central1-life-ops.cloudfunctions.net/api';

  Future<void> completeSetup(String sessionId) async {
    await _post('completeSetup', {
      'requestId': sessionId,
      'sessionId': sessionId,
      'expectedRevision': 0
    });
  }

  /// D-149: installation transport is separate from profile synchronization.
  Future<Map<String, dynamic>> registerInstallation({
    required String installationId,
    required String token,
    required bool enabled,
    required String timezone,
    required int expectedRevision,
  }) =>
      _post('registerInstallation', {
        'requestId': _uuid.v4(),
        'installationId': installationId,
        'token': token,
        'enabled': enabled,
        'timezone': timezone,
        'expectedRevision': expectedRevision,
      });

  /// D-149: inbox acknowledgements are account-bound by the auth header.
  Future<Map<String, dynamic>> markInboxRead(String messageKey) => _post(
      'markInboxRead', {'requestId': _uuid.v4(), 'messageKey': messageKey});

  Future<Map<String, String>> _headers() async {
    String? appCheckToken;
    try {
      appCheckToken =
          await FirebaseAppCheck.instance.getToken().timeout(remoteReadTimeout);
    } catch (e) {
      debugPrint('CouncilClient: App Check token acquisition failed: $e');
      throw CouncilClientException(
          'Could not verify the app. Please check your connection and try'
          ' again.');
    }
    if (appCheckToken == null) {
      throw CouncilClientException('App verification unavailable. Try again.');
    }
    final idToken = await FirebaseAuth.instance.currentUser
        ?.getIdToken()
        .timeout(remoteReadTimeout);
    if (idToken == null) {
      throw CouncilClientException('Not signed in yet. Try again in a moment.');
    }
    return {
      'Content-Type': 'application/json',
      'X-Firebase-AppCheck': appCheckToken,
      'Authorization': 'Bearer $idToken',
    };
  }

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    Duration timeout = providerRequestTimeout,
  }) async {
    final payload = Map<String, dynamic>.from(body);
    if (body['sessionId'] != null && path != 'completeSetup') {
      final hash =
          sha256.convert(utf8.encode('$path:${jsonEncode(body)}')).toString();
      payload['requestId'] =
          '${hash.substring(0, 8)}-${hash.substring(8, 12)}-${hash.substring(12, 16)}-${hash.substring(16, 20)}-${hash.substring(20, 32)}';
    }
    final headers = await _headers();
    http.Response resp;
    try {
      resp = await http
          .post(Uri.parse('$_baseUrl/$path'),
              headers: headers, body: jsonEncode(payload))
          .timeout(timeout);
    } catch (e) {
      debugPrint('CouncilClient: request to $path failed: $e');
      throw CouncilClientException(
          'This feature needs an internet connection. Reconnect and try again.');
    }

    if (resp.statusCode == 402) {
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      if (data['error'] == 'entitlement_required') {
        throw EntitlementRequiredException(
            entitlement: data['entitlement'] as String? ?? 'pre_trial');
      }
      throw SpendLimitException(
        totalSpendUsd: (data['totalSpendUsd'] as num?)?.toDouble() ?? 0,
        spendCapUsd: (data['spendCapUsd'] as num?)?.toDouble() ?? 0,
      );
    }
    if (resp.statusCode == 409) {
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      throw SetupCallLimitException(
          count: (data['count'] as num?)?.toInt() ?? 0);
    }
    if (resp.statusCode == 429) {
      debugPrint('CouncilClient: $path rate limited: ${resp.body}');
      String scope = 'minute';
      try {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        scope = data['scope'] as String? ?? scope;
      } catch (e) {
        debugPrint('CouncilClient: $path unreadable 429 body: $e');
      }
      throw RateLimitedException(scope);
    }
    if (resp.statusCode != 200) {
      debugPrint(
          'CouncilClient: $path backend ${resp.statusCode}: ${resp.body}');
      throw CouncilClientException('The servers seem busy. Please try again.');
    }
    try {
      return jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      debugPrint('CouncilClient: $path bad response shape: $e');
      throw CouncilClientException(
          'Got an unexpected response. Please try again.');
    }
  }

  /// [advisorKey] is one of mira/kenji/noa/eli. [categoryContext] carries
  /// the category's name, tier, and any prior essence (D-145) — the
  /// category-scoped replacement for Kansei's goal context. [sliderValue]
  /// defaults to 0.5 and has no UI control yet (D-056). [isSetup]/
  /// [sessionId] route this turn against D-148's free call-count bound
  /// instead of D-061's spend cap (D-015) — billing only.
  ///
  /// D-080: [soloSetup] is a separate signal from [isSetup] — it alone
  /// selects D-074's solo-Mira forced-tool prompt on the backend. Found
  /// live: these were the same flag until now, and every call within a
  /// setup-typed session (including essence-deepening's four-advisor
  /// rotation, D-007 step 3) is billed free — so `isSetup` was `true` for
  /// those calls too, silently routing them through the solo-Mira
  /// pyramid-building logic instead of the category-scoped one, ignoring
  /// whichever advisor was actually meant to speak.
  /// D-077: [existingCategories], setup-only, switches Mira's turn from
  /// gathering material for a fresh pyramid to refining one already
  /// proposed — "not quite right" adjusts what's there, never discards it.
  /// D-079: [pyramidContext], general-chat-only (D-075), grounds the
  /// advisors in the user's actual pyramid instead of a placeholder.
  /// D-138: [firstName] is only ever real for a category-reclarification
  /// or general-chat turn (both post-setup, once a name is on file) —
  /// setup-time essence-deepening calls this same method with none, and
  /// the backend prompts degrade gracefully either way.
  Future<AdvisorTurnResult> boardAdvisorTurn({
    required String advisorKey,
    required Map<String, dynamic> categoryContext,
    required List<Map<String, String>> conversationHistory,
    double sliderValue = 0.5,
    bool isSetup = false,
    bool soloSetup = false,
    String? sessionId,
    List<Map<String, String>>? existingCategories,
    List<Map<String, String?>>? pyramidContext,
    String? firstName,
  }) async {
    final data = await _post('boardAdvisorTurn', {
      'advisorKey': advisorKey,
      'sliderValue': sliderValue,
      'categoryContext': categoryContext,
      'conversationHistory': conversationHistory,
      'isSetup': isSetup,
      'soloSetup': soloSetup,
      if (sessionId != null) 'sessionId': sessionId,
      if (existingCategories != null) 'existingCategories': existingCategories,
      if (pyramidContext != null) 'pyramidContext': pyramidContext,
      if (firstName != null && firstName.isNotEmpty) 'firstName': firstName,
    });
    final usage = data['usage'] as Map<String, dynamic>? ?? const {};
    return AdvisorTurnResult(
      reply: (data['reply'] as String? ?? '').trim(),
      inputTokens: (usage['inputTokens'] as num?)?.toInt() ?? 0,
      outputTokens: (usage['outputTokens'] as num?)?.toInt() ?? 0,
      readyToBuild: data['readyToBuild'] as bool? ?? false,
    );
  }

  /// D-038: derives the six pyramid categories, already tiered by position,
  /// from the setup transcript so far. D-077: [existingCategories], when
  /// given, requests a refinement of that proposal instead of a fresh
  /// derivation.
  Future<List<CategoryProposal>> deriveCategories({
    required String sessionId,
    required List<Map<String, String>> transcript,
    List<CategoryProposal>? existingCategories,
  }) async {
    final data = await _post('deriveCategories', {
      'sessionId': sessionId,
      'transcript': transcript,
      if (existingCategories != null)
        'existingCategories': existingCategories
            .map((c) => {
                  'position': c.position,
                  'name': c.name,
                  'description': c.description ?? '',
                })
            .toList(),
    });
    final list = data['categories'] as List<dynamic>? ?? const [];
    final categories = list
        .map((c) => CategoryProposal(
              position: (c['position'] as num).toInt(),
              name: c['name'] as String,
              description: c['description'] as String?,
            ))
        .toList()
      ..sort((a, b) => a.position.compareTo(b.position));
    for (final c in categories) {
      if (looksLikePlaceholder(c.name) ||
          (c.description != null && looksLikePlaceholder(c.description!))) {
        throw CouncilClientException(
            'The Council of Advisors needs a bit more to go on — try adding a little '
            'more detail and try again.');
      }
    }
    return categories;
  }

  /// D-148/D-068: proposes habits for every category in [requests] in one
  /// call — habits are a single derivation for the pyramid. Each request
  /// carries its own cap, allocated by the caller so the pyramid stays at
  /// or under R-HABITS' total. Returns habits keyed by category name.
  Future<Map<String, List<String>>> derivePyramidHabits({
    required String sessionId,
    required List<HabitProposalRequest> requests,
  }) async {
    final data = await _post('deriveHabits', {
      'sessionId': sessionId,
      'categories': [
        for (final r in requests)
          {
            'name': r.categoryName,
            if (r.essence != null) 'essence': r.essence,
            'maxAllowed': r.maxAllowed,
          }
      ],
    });
    final raw = (data['habitsByCategory'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final result = {
      for (final entry in raw.entries)
        entry.key: (entry.value as List<dynamic>).map((h) => h as String).toList(),
    };
    if (result.values.any((habits) => habits.any(looksLikePlaceholder))) {
      throw CouncilClientException(
          'The Council of Advisors needs a bit more to go on — try adding a little '
          'more detail and try again.');
    }
    return result;
  }

  /// D-039/D-068: proposes 1 to [maxAllowed] habits for one category
  /// (never more than 3), conditioned on its essence when one exists
  /// (D-008). [maxAllowed] is the caller's own cross-category budget —
  /// see `SetupScreen._loadAllHabits`, which reserves at least 1 slot per
  /// remaining category so a 6-category pyramid never exceeds 10 habits
  /// total.
  Future<List<String>> deriveHabits({
    required String sessionId,
    required String categoryName,
    String? essence,
    List<String> existingHabits = const [],
    int maxAllowed = 3,
  }) async {
    final data = await _post('deriveHabits', {
      'sessionId': sessionId,
      'categoryName': categoryName,
      if (essence != null) 'essence': essence,
      'existingHabits': existingHabits,
      'maxAllowed': maxAllowed,
    });
    final habits = (data['habits'] as List<dynamic>? ?? const [])
        .map((h) => h as String)
        .toList();
    if (habits.any(looksLikePlaceholder)) {
      throw CouncilClientException(
          'The Council of Advisors needs a bit more to go on — try adding a little '
          'more detail and try again.');
    }
    return habits;
  }

  /// D-042/D-089: the closing synthesis, written once at the end of setup
  /// ([isSetup] true, free, [sessionId]/[transcript] required); also the
  /// profile screen's regeneration, any time after ([isSetup] false, gated
  /// by D-014 like every other non-setup AI surface, no session or
  /// transcript — only the pyramid's current essences).
  Future<String> deriveVisionStatement({
    required List<Map<String, String>> essences,
    required bool isSetup,
    String? sessionId,
    List<Map<String, String>>? transcript,
  }) async {
    final data = await _post('deriveVisionStatement', {
      if (sessionId != null) 'sessionId': sessionId,
      'essences': essences,
      if (transcript != null) 'transcript': transcript,
      'isSetup': isSetup,
    });
    return (data['vision'] as String? ?? '').trim();
  }

  /// D-093: the one steering question asked when the initial vision does
  /// not land — it names specific claims from [vision] so the person can
  /// point at what is wrong. Setup-only and free.
  Future<String> deriveVisionSteeringQuestion({
    required String sessionId,
    required String vision,
  }) async {
    final data = await _post('deriveVisionSteeringQuestion', {
      'sessionId': sessionId,
      'vision': vision,
    });
    return (data['question'] as String? ?? '').trim();
  }

  /// D-093: rewrites the initial vision from the opening [transcript] plus
  /// the person's one steering answer, before it is accepted. Setup-only
  /// and free, like the first generation.
  Future<String> regenerateVisionStatement({
    required String sessionId,
    required List<Map<String, String>> transcript,
    required String previousVision,
    required String question,
    required String feedback,
  }) async {
    final data = await _post('deriveVisionStatement', {
      'sessionId': sessionId,
      'essences': const <Map<String, String>>[],
      'transcript': transcript,
      'isSetup': true,
      'steering': {
        'previousVision': previousVision,
        'question': question,
        'feedback': feedback,
      },
    });
    return (data['vision'] as String? ?? '').trim();
  }

  /// D-089: the profile screen's 30-day progress analysis — never free,
  /// gated by D-014 like every other non-setup AI surface.
  Future<String> deriveProgressAnalysis({
    required List<Map<String, String>> taskLogs,
    String? firstName,
  }) async {
    final data = await _post('deriveProgressAnalysis', {
      'taskLogs': taskLogs,
      if (firstName != null && firstName.isNotEmpty) 'firstName': firstName,
    });
    return (data['analysis'] as String? ?? '').trim();
  }

  /// D-122: the newsfeed's AI-written "news article" — a headline and
  /// body analyzing consistency trends across the whole pyramid, never
  /// free, gated by D-014/D-061 like every other non-setup AI surface.
  Future<({String headline, String body})> deriveNewsfeedArticle({
    required List<Map<String, dynamic>> categories,
    String? firstName,
  }) async {
    final data = await _post('deriveNewsfeedArticle', {
      'categories': categories,
      if (firstName != null && firstName.isNotEmpty) 'firstName': firstName,
      // D-122-AC-05: the persisted inbox record carries the account-local day.
      'localDate': DateTime.now().toIso8601String().substring(0, 10),
    });
    return (
      headline: (data['headline'] as String? ?? '').trim(),
      body: (data['body'] as String? ?? '').trim(),
    );
  }
}
