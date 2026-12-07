import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/vendors/sony/sony_settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/sony_dataset.dart';

void main() {
  test('formats the values the way a camera shows them', () {
    expect(SonySettings.shutter(shutterRaw(1, 250)), '1/250');
    expect(SonySettings.shutter(shutterRaw(5, 10)), '0.5"');
    expect(SonySettings.shutter(shutterRaw(2, 1)), '2"');
    expect(SonySettings.shutter(shutterRaw(13, 10)), '1.3"');
    expect(SonySettings.shutter(0), 'B');
    expect(SonySettings.shutter(0xffffffff), '');
    expect(SonySettings.format(SettingKey.aperture, 280), 'F2.8');
    expect(SonySettings.format(SettingKey.aperture, 1100), 'F11');
    expect(SonySettings.format(SettingKey.aperture, 0xffff), '');
    expect(SonySettings.iso(0xffffff), 'AUTO');
    expect(SonySettings.iso(400), '400');
    expect(SonySettings.iso(0x01000000 | 6400), '6400 NR');
    expect(SonySettings.format(SettingKey.exposureComp, 700), '+0.7');
    expect(SonySettings.format(SettingKey.exposureComp, -300), '\u22120.3');
    expect(SonySettings.format(SettingKey.exposureComp, 0), '0.0');
    expect(SonySettings.whiteBalance(2), '自动');
    expect(SonySettings.whiteBalance(0x8012, kelvin: 5500), '5500K');
    expect(SonySettings.whiteBalance(0x8010), '阴天');
  });

  test('builds settings from the firmware 4.00 dataset, lists from the camera', () {
    final s = SonySettings.parse(cameraProperties());
    expect(s.firstLayer.map((e) => e.key), [
      SettingKey.shutter,
      SettingKey.aperture,
      SettingKey.iso,
      SettingKey.exposureComp,
      SettingKey.whiteBalance,
    ]);
    expect(s.secondLayer.map((e) => e.key), [
      SettingKey.focusMode,
      SettingKey.driveMode,
      SettingKey.fileFormat,
    ]);
    final shutter = s.byKey(SettingKey.shutter)!;
    expect(shutter.value, '1/250');
    expect(shutter.writable, isTrue);
    // The allowed values are exactly the camera's first enumeration.
    expect(shutter.options.map((o) => o.text), [
      '1/125', '1/160', '1/200', '1/250', '1/320', '0.5"',
    ]);
    expect(shutter.currentIndex, 3);
    final iso = s.byKey(SettingKey.iso)!;
    expect(iso.options.map((o) => o.text), ['AUTO', '100', '200', '400', '800', '1600']);
    // Form 1 range: -3.0 .. +3.0 in thirds of a stop (0.3 steps here).
    final ev = s.byKey(SettingKey.exposureComp)!;
    expect(ev.options.first.text, '\u22123.0');
    expect(ev.options.last.text, '+3.0');
    expect(ev.options.length, 21);
    expect(s.byKey(SettingKey.whiteBalance)!.options.map((o) => o.text), [
      '自动', '日光', '阴天', '白炽灯', '5500K',
    ]);
    expect(s.exposureMode, 'A');
    expect(s.batteryPercent, 76);
    expect(s.shotsRemaining, 1234);
    expect(s.isMovie, isFalse);
    expect(s.recording, isFalse);
  });

  test('read-only and display-only settings carry a reason', () {
    final s = SonySettings.parse(cameraProperties(shutterWritable: false));
    final shutter = s.byKey(SettingKey.shutter)!;
    expect(shutter.writable, isFalse);
    expect(shutter.reason, isNotNull);
    expect(shutter.value, '1/250');
    final drive = s.byKey(SettingKey.driveMode)!;
    expect(drive.writable, isFalse);
    expect(drive.reason, isNotEmpty);
    expect(s.byKey(SettingKey.iso)!.reason, isNull);
  });

  test('movie mode and recording come from the camera', () {
    final s = SonySettings.parse(cameraProperties(mode: 31, recording: 1));
    expect(s.isMovie, isTrue);
    expect(s.recording, isTrue);
    expect(s.exposureMode, '视频 P');
  });
}
