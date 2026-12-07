import 'dart:typed_data';

import 'package:dapple/camera/core/camera_driver.dart';
import 'package:dapple/camera/core/camera_link.dart';
import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/net/cancellation.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_frame_metadata.dart';
import 'package:dapple/camera/vendors/sony/ptp/ptp_transport.dart' show SonyControlRejected;
import 'package:dapple/camera/vendors/sony/sony_link.dart';
import 'package:dapple/camera/vendors/sony/sony_shutter.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/sony_view_fake.dart';

void main() {
  late FakeView view;
  late SonyCameraLink link;
  setUp(() async {
    view = FakeView();
    link = SonyCameraLink(
      view,
      LinkEndpoint(
        descriptionUrl: Uri.parse('http://192.168.1.3:64321/dd.xml'),
        locate: (h, s, c) async => throw StateError('not needed'),
        cancelled: Future<void>.value(),
        cancellation: Cancellation(),
      ),
      timings: const ShutterTimings(
        s2Hold: Duration(milliseconds: 5),
        focusWait: Duration(milliseconds: 5),
        focusPoll: Duration(milliseconds: 1),
      ),
    );
    await link.open();
  });
  tearDown(() => link.close());

  test('opening starts the view and reads the camera settings', () {
    expect(view.starts, 1);
    expect(link.settings.byKey(SettingKey.shutter)!.value, '1/250');
    expect(link.settings.byKey(SettingKey.iso)!.options.length, 6);
  });

  test('AF frames reach the picture as normalised rectangles; status 2 is locked', () async {
    final frames = <LiveFrame>[];
    link.frames.listen(frames.add);
    view.source.add(SonyLiveViewFrame(
      jpeg: Uint8List.fromList([1, 2, 3]),
      metadata: metadataWith([afFrameAt(320, 240, status: 2), afFrameAt(160, 120)]),
    ));
    await Future<void>.delayed(Duration.zero);
    final f = frames.single.focus;
    expect(f[0].rect.center, const Offset(.5, .5));
    expect(f[0].rect.width, closeTo(80 / 640, 1e-9));
    expect(f[0].locked, isTrue);
    expect(f[1].locked, isFalse);
  });

  test('a setting is written as the camera property with the camera-reported type', () async {
    await link.setSetting(SettingKey.iso, 400);
    expect(view.writes.single.code, 53790);
    expect(view.writes.single.data.take(2), [0x90, 0x01]);
  });

  test('a rejected write becomes SettingRefused', () async {
    view.writeError = const SonyControlRejected();
    await expectLater(link.setSetting(SettingKey.iso, 400), throwsA(isA<SettingRefused>()));
    expect(view.writes.length, 1);
  });

  test('shutter commands go out in the S1, S2 order', () async {
    expect(await link.halfPress(), isTrue);
    expect(await link.release(fire: true, waitForFocus: false), ShotOutcome.fired);
    expect(view.commands.map((c) => '${c.code}:${c.data.first}'), ['53953:2', '53954:2', '53954:1', '53953:1']);
    view.commands.clear();
    await link.release(fire: false);
    expect(view.commands.single.code, 53953);
  });

  test('touch focus maps to the 640 x 480 space; cancel and record use their codes', () async {
    await link.touchFocus(const Offset(.5, .5));
    expect(view.commands.last.code, 53988);
    expect(view.commands.last.data, hasLength(4));
    await link.cancelTouch();
    expect(view.commands.last.code, 53989);
    await link.toggleRecord();
    expect(view.commands.map((c) => c.code).toList().sublist(view.commands.length - 2), [53960, 53960]);
  });

  test('closing disposes the view once', () async {
    await link.close();
    expect(view.disposed, 1);
  });
}
