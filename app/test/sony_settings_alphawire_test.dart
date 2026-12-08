// Value tables checked against AlphaWire (MIT; tool/camera_sim/NOTICE), which has run against
// post-2020 bodies. Each case here was wrong, or unreadable, before the simulator cross-check.
import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/vendors/sony/sony_settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('exposure mode reads both the uint16 and the uint32 enumeration', () {
    String? mode(int raw) => SonySettings.exposureModeText(raw);
    expect([mode(1), mode(2), mode(3), mode(4)], ['M', 'P', 'A', 'S']);
    expect([mode(0x00000001), mode(0x00010002), mode(0x00020003), mode(0x00030004)], ['M', 'P', 'A', 'S']);
    expect(mode(0x8000), 'AUTO');
    expect(mode(0x00048001), 'AUTO+');
    expect(mode(0x00078050), '视频 P');
    expect(SonySettings.isMovieMode(0x00078051), isTrue);
    expect(SonySettings.isMovieMode(0x00020003), isFalse);
  });

  test('image file format: 1 RAW, 2 RAW + JPEG, 3 JPEG', () {
    expect(SonySettings.format(SettingKey.fileFormat, 1), 'RAW');
    expect(SonySettings.format(SettingKey.fileFormat, 2), 'RAW + JPEG');
    expect(SonySettings.format(SettingKey.fileFormat, 3), 'JPEG');
    expect(SonySettings.format(SettingKey.fileFormat, 5), '其他', reason: 'HEIF has no label yet');
  });

  test('drive mode: the uint32 values name the same modes by their low half', () {
    expect(SonySettings.format(SettingKey.driveMode, 1), SonySettings.format(SettingKey.driveMode, 0x00000001));
    final hi = SonySettings.format(SettingKey.driveMode, 0x0002);
    expect(SonySettings.format(SettingKey.driveMode, 0x00010002), hi);
    expect(SonySettings.format(SettingKey.driveMode, 0x00018012), hi, reason: 'continuous Lo');
    expect(SonySettings.format(SettingKey.driveMode, 0x8004), isNot('其他'), reason: 'self-timer 10 s');
    expect(SonySettings.format(SettingKey.driveMode, 0x8040), '其他', reason: 'focus bracket is not one of ours');
  });

  test('ISO mode 0x10 is a plain sensitivity; only modes 1 and 2 are noise reduction', () {
    expect(SonySettings.iso(0x10000000 | 3200), '3200');
    expect(SonySettings.iso(0x01000000 | 6400), '6400 NR');
    expect(SonySettings.iso(0x02000000 | 12800), '12800 NR');
    expect(SonySettings.iso(0x10ffffff), 'AUTO');
  });

  test('white balance: fluorescent (5) and custom (0x8023) are named', () {
    expect(SonySettings.whiteBalance(0x0005), isNot('其他'));
    expect(SonySettings.whiteBalance(0x8023), isNot('其他'));
  });
}
