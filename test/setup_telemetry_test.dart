import 'dart:io';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:life_ops/services/account_reset_service.dart';
import 'package:life_ops/services/auth_service.dart';
import 'package:life_ops/services/council_client.dart';
import 'package:life_ops/services/council_service.dart';
import 'package:life_ops/services/db.dart';
import 'package:life_ops/services/setup_draft_store.dart';
import 'package:life_ops/services/setup_service.dart';
import 'package:life_ops/services/sync_service.dart';
import 'package:life_ops/services/telemetry_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TempPathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _TempPathProvider(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationDocumentsPath() async => dir;
}

class _RecordingTelemetry extends TelemetryService {
  final events = <String>[];
  @override
  Future<void> event(String eventName, {String? screenKey}) async =>
      events.add(eventName);
}

void main() {
  final db = DatabaseHelper.instance;
  late Directory tempDir;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('gp_setup_telemetry_test');
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() async {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  SetupService buildService(_RecordingTelemetry? telemetry) {
    final auth = MockFirebaseAuth(
        signedIn: true, mockUser: MockUser(uid: 'u1', isAnonymous: true));
    final firestore = FakeFirebaseFirestore();
    final client = CouncilClient();
    return SetupService(
      council: CouncilService(firestore: firestore, auth: auth, client: client),
      drafts: SetupDraftStore(db: db, cloud: firestore),
      db: db,
      client: client,
      sync: SyncService(firestore: firestore, db: db),
      auth: AuthService(auth: auth),
      accountReset: AccountResetService(firestore: firestore, auth: auth),
      telemetry: telemetry,
    );
  }

  test('D-165: a brand-new setup session records setup_begin; a resume does not',
      () async {
    final telemetry = _RecordingTelemetry();
    final svc = buildService(telemetry);

    final session = await svc.startOrResumeSetup();
    expect(telemetry.events, ['setup_begin']);

    final resumed = await svc.startOrResumeSetup();
    expect(resumed.sessionId, session.sessionId);
    expect(telemetry.events, ['setup_begin']);
  });

  test('D-165: every Build my pyramid tap is recorded', () {
    final telemetry = _RecordingTelemetry();
    final svc = buildService(telemetry);
    svc.recordBuildPyramidTap();
    svc.recordBuildPyramidTap();
    expect(telemetry.events, ['build_pyramid_tap', 'build_pyramid_tap']);
  });

  test('D-165: the tap is recorded before validation, so failed taps count too',
      () {
    final source = File('lib/screens/setup_screen.dart').readAsStringSync();
    final start = source.indexOf('Future<void> _onBuildMyPyramidTapped()');
    final body = source.substring(start, source.indexOf('\n  }', start));
    expect(body.indexOf('_setup.recordBuildPyramidTap()'),
        lessThan(body.indexOf('validateHabits')));
  });

  test(
      'D-165: a service built without a telemetry override records a tap '
      'through the shared service instead of throwing', () {
    expect(() => buildService(null).recordBuildPyramidTap(), returnsNormally);
  });

  test('D-165: build_pyramid_tap is an allowed telemetry event', () {
    final source =
        File('lib/services/telemetry_service.dart').readAsStringSync();
    expect(source, contains("'build_pyramid_tap',"));
  });
}
