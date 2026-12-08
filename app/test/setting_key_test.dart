import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/core/capabilities.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('vendor keys are interned, namespaced and sort after the common ones', () {
    final a = SettingKey.vendor('fuji.filmSimulation');
    expect(identical(a, SettingKey.vendor('fuji.filmSimulation')), isTrue);
    expect(a == SettingKey.vendor('fuji.dynamicRange'), isFalse);
    expect(a.isCommon, isFalse);
    expect(a.rank, greaterThan(SettingKey.fileFormat.rank));
    expect(SettingKey.shutter.isCommon, isTrue);
    expect(() => SettingKey.vendor('filmSimulation'), throwsArgumentError);
    expect(() => SettingKey.vendor('.x'), throwsArgumentError);
  });

  test('the eight common keys keep their dock layers; vendor settings join the second', () {
    final film = SettingKey.vendor('fuji.filmSimulation');
    CameraSetting item(SettingKey k) =>
        CameraSetting(key: k, label: k.id, raw: 0, value: 'x', options: const [], writable: true);
    final settings = CameraSettings(items: [for (final k in SettingKey.common) item(k), item(film)]);
    expect(settings.firstLayer.map((s) => s.key), [
      SettingKey.shutter, SettingKey.aperture, SettingKey.iso, SettingKey.exposureComp, SettingKey.whiteBalance,
    ]);
    expect(settings.secondLayer.map((s) => s.key), [
      SettingKey.focusMode, SettingKey.driveMode, SettingKey.fileFormat, film,
    ]);
  });

  test('capabilities answer for vendor keys through their declaration', () {
    final film = SettingKey.vendor('fuji.filmSimulation');
    final caps = CameraCapabilities(
      readable: const {SettingKey.shutter},
      vendorSettings: [VendorSetting(film, '胶片模拟'), VendorSetting(SettingKey.vendor('fuji.locked'), '锁定', writable: false)],
    );
    expect(caps.reads(film), isTrue);
    expect(caps.writes(film), isTrue);
    expect(caps.writes(SettingKey.vendor('fuji.locked')), isFalse);
    expect(caps.reads(SettingKey.iso), isFalse);
    expect(caps.labelOf(film), '胶片模拟');
    expect(caps.labelOf(SettingKey.iso), 'ISO');
  });
}
