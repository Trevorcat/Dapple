import 'package:dapple/camera/session/camera_session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/camera_fakes.dart';
import 'support/session_probe.dart';

class _Platform extends TestPlatform {
  bool failReads = true;
  int writes = 0;
  String? stored = '{"cameras":[],"current":null}';
  @override
  Future<void> disconnect() async {}
  @override
  Future<String?> readSecret(String key) async {
    if (failReads) throw StateError('keystore unavailable');
    return stored;
  }

  @override
  Future<void> writeSecret(String key, String value) async {
    writes++;
    stored = value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a failed profile load never overwrites the stored profile', () async {
    final platform = _Platform();
    final session = buildSession(platform: platform);
    await session.initialize();
    expect(session.profileLoaded, isFalse);
    expect(session.error, isNotNull, reason: 'the failure is surfaced');
    session.setDirectViewfinder(true);
    await session.stop();
    await session.parts.core.save();
    expect(platform.writes, 0);
    session.dispose();
  });

  test('after a retry that succeeds, saving works again', () async {
    final platform = _Platform();
    final session = buildSession(platform: platform);
    await session.initialize();
    expect(platform.writes, 0);
    platform.failReads = false;
    await session.initialize();
    expect(session.profileLoaded, isTrue);
    await session.parts.core.save();
    expect(platform.writes, 1);
    session.dispose();
  });

  test('nothing is written before the first load', () async {
    final platform = _Platform()..failReads = false;
    final session = buildSession(platform: platform);
    session.setDirectViewfinder(true);
    await session.parts.core.save();
    expect(platform.writes, 0);
    session.dispose();
  });
}
