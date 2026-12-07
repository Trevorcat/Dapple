import 'package:dapple/camera/viewfinder/camera_settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/sony_dataset.dart';

void main() {
  test('formats the values the way a camera shows them', () {
    expect(CameraSettings.formatShutter(shutterRaw(1, 250)), '1/250');
    expect(CameraSettings.formatShutter(shutterRaw(5, 10)), '0.5"');
    expect(CameraSettings.formatShutter(shutterRaw(2, 1)), '2"');
    expect(CameraSettings.formatShutter(shutterRaw(13, 10)), '1.3"');
    expect(CameraSettings.formatShutter(0), 'B');
    expect(CameraSettings.formatShutter(0xffffffff), '');
    expect(CameraSettings.formatAperture(280), 'F2.8');
    expect(CameraSettings.formatAperture(1100), 'F11');
    expect(CameraSettings.formatAperture(0xffff), '');
    expect(CameraSettings.formatIso(0xffffff), 'AUTO');
    expect(CameraSettings.formatIso(400), '400');
    expect(CameraSettings.formatIso(0x01000000 | 6400), '6400 NR');
    expect(CameraSettings.formatEv(700), '+0.7');
    expect(CameraSettings.formatEv(-300), '\u22120.3');
    expect(CameraSettings.formatEv(0), '0.0');
    expect(CameraSettings.formatWhiteBalance(2), '自动');
    expect(CameraSettings.formatWhiteBalance(0x8012, kelvin: 5500), '5500K');
    expect(CameraSettings.formatWhiteBalance(0x8010), '阴天');
  });

  test('builds settings from the firmware 4.00 dataset, lists from the camera', () {
    final s = CameraSettings.fromDataset(cameraProperties());
    expect(s.firstLayer.map((e) => e.id), [
      SettingId.shutter,
      SettingId.aperture,
      SettingId.iso,
      SettingId.exposureComp,
      SettingId.whiteBalance,
    ]);
    expect(s.secondLayer.map((e) => e.id), [
      SettingId.focusMode,
      SettingId.driveMode,
      SettingId.fileFormat,
    ]);
    final shutter = s.byId(SettingId.shutter)!;
    expect(shutter.value, '1/250');
    expect(shutter.writable, isTrue);
    // The allowed values are exactly the camera's first enumeration.
    expect(shutter.options.map((o) => o.text), [
      '1/125', '1/160', '1/200', '1/250', '1/320', '0.5"',
    ]);
    expect(shutter.currentIndex, 3);
    final iso = s.byId(SettingId.iso)!;
    expect(iso.options.map((o) => o.text), ['AUTO', '100', '200', '400', '800', '1600']);
    // Form 1 range: -3.0 .. +3.0 in thirds of a stop (0.3 steps here).
    final ev = s.byId(SettingId.exposureComp)!;
    expect(ev.options.first.text, '\u22123.0');
    expect(ev.options.last.text, '+3.0');
    expect(ev.options.length, 21);
    expect(s.byId(SettingId.whiteBalance)!.options.map((o) => o.text), [
      '自动', '日光', '阴天', '白炽灯', '5500K',
    ]);
    expect(s.exposureMode, 'A');
    expect(s.batteryPercent, 76);
    expect(s.shotsRemaining, 1234);
    expect(s.isMovie, isFalse);
    expect(s.recording, isFalse);
  });

  test('read-only and display-only settings carry a reason', () {
    final s = CameraSettings.fromDataset(cameraProperties(shutterWritable: false));
    final shutter = s.byId(SettingId.shutter)!;
    expect(shutter.writable, isFalse);
    expect(shutter.reason, isNotNull);
    expect(shutter.value, '1/250');
    final drive = s.byId(SettingId.driveMode)!;
    expect(drive.writable, isFalse);
    expect(drive.reason, isNotEmpty);
    expect(s.byId(SettingId.iso)!.reason, isNull);
  });

  test('movie mode and recording come from the camera', () {
    final s = CameraSettings.fromDataset(cameraProperties(mode: 31, recording: 1));
    expect(s.isMovie, isTrue);
    expect(s.recording, isTrue);
    expect(s.exposureMode, '视频 P');
  });
}
