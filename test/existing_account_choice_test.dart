import 'dart:io';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:life_ops/models/board_session.dart';
import 'package:life_ops/services/account_reset_service.dart';
import 'package:life_ops/services/auth_service.dart';
import 'package:life_ops/services/council_client.dart';
import 'package:life_ops/services/council_service.dart';
import 'package:life_ops/services/db.dart';
import 'package:life_ops/services/setup_draft_store.dart';
import 'package:life_ops/services/setup_service.dart';
import 'package:life_ops/services/sync_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Paths extends PathProviderPlatform with MockPlatformInterfaceMixin {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

const sourceUid = 'anonymous-source';
const destinationUid = 'existing-account';

Map<String, dynamic> closingState() => {
      'phase': 'closing',
      'firstName': 'Craig',
      'vision': "I'm the kind of person that lives with care.",
      'categories': [
        for (var i = 1; i <= 6; i++)
          {'position': i, 'name': 'Category $i', 'description': 'Matters.'}
      ],
      'foundational': const [],
      'habits': {for (var i = 1; i <= 6; i++) 'Category $i': ['Habit $i']},
    };

void main() {
  final db = DatabaseHelper.instance;
  late Directory tempDir;
  late FakeFirebaseFirestore cloud;
  late SetupDraftStore drafts;
  late BoardSession session;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('gp_existing_account_test');
    PathProviderPlatform.instance = _Paths(tempDir.path);
    SharedPreferences.setMockInitialValues({});
    cloud = FakeFirebaseFirestore();
    drafts = SetupDraftStore(db: db, cloud: cloud);
    final anonymous = MockFirebaseAuth(
        signedIn: true, mockUser: MockUser(uid: sourceUid, isAnonymous: true));
    session = await CouncilService(
            firestore: cloud, auth: anonymous, client: CouncilClient())
        .createSession(type: BoardSessionType.setup);
    await drafts.save(sourceUid, session, closingState());
  });
  tearDown(() async {
    await (await db.database).delete('setup_drafts');
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<void> seedCompletedDestination() async {
    final root = cloud.collection('users').doc(destinationUid);
    await root.set({'setupComplete': true, 'setupCompletionId': 'old-session'});
    await root.collection('profile').doc('main').set({
      'setupComplete': true,
      'categories': [
        {'id': 1, 'cat': 'Old category'}
      ],
      'visionStatement': 'Old vision',
    });
    await root.collection('tasks').doc('old-task').set({'taskdescription': 'Old habit'});
  }

  SetupService serviceSignedInAs(String uid) {
    final auth = MockFirebaseAuth(
        signedIn: true, mockUser: MockUser(uid: uid, isAnonymous: false));
    return SetupService(
      council: CouncilService(firestore: cloud, auth: auth, client: CouncilClient()),
      drafts: drafts,
      db: db,
      client: CouncilClient(),
      sync: SyncService(firestore: cloud, db: db),
      auth: AuthService(auth: auth),
      accountReset: AccountResetService(firestore: cloud, auth: auth),
    );
  }

  test('D-112-AC-01: a completed account is never written to without an explicit choice',
      () async {
    await seedCompletedDestination();
    expect(
        await drafts.transferForAccountSwitch(
            fromUid: sourceUid, toUid: destinationUid),
        isFalse);
    final session = await cloud
        .collection('users').doc(destinationUid)
        .collection('councilSessions').get();
    expect(session.docs, isEmpty);
  });

  test('D-112-AC-01: a completed account is detected as already having a pyramid',
      () async {
    final svc = serviceSignedInAs(destinationUid);
    expect(await svc.currentAccountHasPyramid(), isFalse);
    await seedCompletedDestination();
    expect(await svc.currentAccountHasPyramid(), isTrue);
  });

  test(
      'D-112-AC-01: choosing the new pyramid copies the draft into the account, '
      'then erases the old pyramid, and keeps the source draft', () async {
    await seedCompletedDestination();
    await serviceSignedInAs(destinationUid)
        .adoptDraftIntoExistingAccount(fromUid: sourceUid);

    final root = cloud.collection('users').doc(destinationUid);
    final copied =
        await root.collection('councilSessions').doc(session.sessionId).get();
    expect(copied.data()!['isComplete'], isFalse);
    expect(copied.data()!['setupDraft']['state']['firstName'], 'Craig');

    final profile = (await root.collection('profile').doc('main').get()).data()!;
    expect(profile['setupComplete'], isFalse);
    expect(profile['categories'], isEmpty);
    expect((await root.collection('tasks').get()).docs, isEmpty);

    expect((await drafts.load(sourceUid))!['state']['phase'], 'closing');
  });

  test(
      'D-112-AC-01: when there is no draft to copy, nothing is erased',
      () async {
    await seedCompletedDestination();
    await (await db.database).delete('setup_drafts');
    await expectLater(
      serviceSignedInAs(destinationUid)
          .adoptDraftIntoExistingAccount(fromUid: sourceUid),
      throwsA(isA<CouncilClientException>()),
    );
    final root = cloud.collection('users').doc(destinationUid);
    expect((await root.collection('tasks').get()).docs, hasLength(1));
    expect((await root.collection('profile').doc('main').get())
        .data()!['setupComplete'], isTrue);
  });

  group('D-112: finishing setup asks which pyramid to keep', () {
    final source = File('lib/screens/setup_screen.dart').readAsStringSync();

    test('the question is asked only when the account already has a pyramid', () {
      expect(source, contains('final draftUid = _setup.auth.currentUid;'));
      expect(source, contains('await _accountHasPyramidOrUnknown() &&'));
      expect(source, contains('await _adoptNewPyramidIfChosen(draftUid)'));
    });

    test('both choices are offered and replacing is confirmed with its cost', () {
      final start = source.indexOf('Future<bool> _adoptNewPyramidIfChosen(');
      final body = source.substring(
          start, source.indexOf('// A limit or validation message', start));
      expect(body, contains("'Keep my existing pyramid'"));
      expect(body, contains("'Use the pyramid I just built'"));
      expect(body, contains("'Replace your existing pyramid?'"));
      expect(body, contains('explanations and check-in'));
      expect(body, contains('history saved in that account'));
      expect(body, contains('cannot be undone'));
      expect(body, contains('barrierDismissible: false'));
    });

    test('an unknown account state asks rather than replacing silently', () {
      final start = source.indexOf('Future<bool> _accountHasPyramidOrUnknown()');
      final body = source.substring(start, source.indexOf('\n  }\n', start));
      expect(body, contains('return true;'));
    });
  });
}
