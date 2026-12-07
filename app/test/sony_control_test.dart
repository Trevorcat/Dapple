import 'package:dapple/camera/vendors/sony/ptp/sony_control.dart';
import 'package:flutter_test/flutter_test.dart';

// Independently specified protocol fixtures; no camera capture is required.
const _codes = <int, String>{
  0: 'Undefined',
  53953: 'S1Button',
  53954: 'S2Button',
  53955: 'AELButton',
  53956: 'AFLButton',
  53959: 'RequestOneShooting',
  53960: 'MovieRecButton',
  53961: 'FELButton',
  53965: 'RemoteKeyUp',
  53966: 'RemoteKeyDown',
  53967: 'RemoteKeyLeft',
  53968: 'RemoteKeyRight',
  53969: 'NearFar',
  53970: 'AFMFHold',
  53971: 'CancelPixelShiftShooting',
  53972: 'PixelShiftShootingMode',
  53973: 'HFRStandby',
  53974: 'HFRRecordingCancel',
  53975: 'FocusStepNear',
  53976: 'FocusStepFar',
  53977: 'AWBLButton',
  53978: 'ProgramShift',
  53979: 'WhiteBalanceInitialization',
  53980: 'AFAreaPosition',
  53981: 'ZoomOperation',
  53987: 'HighResolutionSSAdjust',
  53988: 'RemoteTouchOperation',
  53989: 'CancelRemoteTouchOperation',
  53992: 'WiFiPowerOff',
  54000: 'HighResolutionSSAdjustInIntegralMultiples',
  54001: 'FlickerScan',
  54024: 'WiFiDirectModeOff',
  54006: 'ContShootSpotBoostButton',
  54031: 'SetSelectOnCameraTransferEnable',
  54032: 'SetSelectOnCameraTransferMode',
  54033: 'CancelSelectOnCameraTransfer',
  54034: 'SetPostViewEnable',
  54035: 'SetLiveViewEnable',
};

void _expectCommand(
  SonyControlCommand command,
  int code,
  List<int> bytes, {
  int? flag,
}) {
  expect(command.opcode, 0x9207);
  expect(command.dataPhase, 2);
  expect(command.code, code);
  expect(command.flag, flag);
  expect(command.parameters, [code, if (flag == 1) 1]);
  expect(command.data, bytes);
}

void main() {
  test('complete named control table and decode match protocol values', () {
    final constants = [
      SonyControlCode.undefined,
      SonyControlCode.s1Button,
      SonyControlCode.s2Button,
      SonyControlCode.aelButton,
      SonyControlCode.aflButton,
      SonyControlCode.requestOneShooting,
      SonyControlCode.movieRecButton,
      SonyControlCode.felButton,
      SonyControlCode.remoteKeyUp,
      SonyControlCode.remoteKeyDown,
      SonyControlCode.remoteKeyLeft,
      SonyControlCode.remoteKeyRight,
      SonyControlCode.nearFar,
      SonyControlCode.afmfHold,
      SonyControlCode.cancelPixelShiftShooting,
      SonyControlCode.pixelShiftShootingMode,
      SonyControlCode.hfrStandby,
      SonyControlCode.hfrRecordingCancel,
      SonyControlCode.focusStepNear,
      SonyControlCode.focusStepFar,
      SonyControlCode.awblButton,
      SonyControlCode.programShift,
      SonyControlCode.whiteBalanceInitialization,
      SonyControlCode.afAreaPosition,
      SonyControlCode.zoomOperation,
      SonyControlCode.highResolutionSSAdjust,
      SonyControlCode.remoteTouchOperation,
      SonyControlCode.cancelRemoteTouchOperation,
      SonyControlCode.wiFiPowerOff,
      SonyControlCode.highResolutionSSAdjustInIntegralMultiples,
      SonyControlCode.flickerScan,
      SonyControlCode.wiFiDirectModeOff,
      SonyControlCode.contShootSpotBoostButton,
      SonyControlCode.setSelectOnCameraTransferEnable,
      SonyControlCode.setSelectOnCameraTransferMode,
      SonyControlCode.cancelSelectOnCameraTransfer,
      SonyControlCode.setPostViewEnable,
      SonyControlCode.setLiveViewEnable,
    ];
    expect(constants, _codes.keys.toList());
    expect(SonyControlCode.names, _codes);
    for (final entry in _codes.entries) {
      expect(SonyControlCode.decode(entry.key), entry.key);
      expect(SonyControlCode.nameOf(entry.key), entry.value);
    }
    for (final unknown in [-1, 53957, 0xffff, 0x10000]) {
      expect(SonyControlCode.decode(unknown), SonyControlCode.undefined);
      expect(SonyControlCode.nameOf(unknown), isNull);
    }
  });

  const emptyCodes = {
    0,
    53959,
    53965,
    53966,
    53967,
    53968,
    53970,
    53971,
    53972,
    53977,
  };
  for (final code in _codes.keys) {
    test('control $code encodes opcode phase parameters and payload', () {
      final bytes = emptyCodes.contains(code)
          ? <int>[]
          : code == 53978 || code == 53981
          ? [0x78]
          : code == 53980 || code == 53988
          ? [0x78, 0x56, 0x34, 0x12]
          : [0x78, 0x56];
      for (final flag in [null, 0, 1]) {
        _expectCommand(
          SonyControlCommand(code, value: 0x12345678, flag: flag),
          code,
          bytes,
          flag: flag == 1 ? 1 : null,
        );
      }
    });
  }

  test('button factories use Down 2 and Up 1', () {
    for (final flag in [null, 1]) {
      _expectCommand(SonyControlCommand.pressS1(flag: flag), 53953, [
        2,
        0,
      ], flag: flag);
      _expectCommand(SonyControlCommand.releaseS1(flag: flag), 53953, [
        1,
        0,
      ], flag: flag);
      _expectCommand(SonyControlCommand.pressS2(flag: flag), 53954, [
        2,
        0,
      ], flag: flag);
      _expectCommand(SonyControlCommand.releaseS2(flag: flag), 53954, [
        1,
        0,
      ], flag: flag);
      _expectCommand(
        SonyControlCommand.shoot(flag: flag),
        53959,
        [],
        flag: flag,
      );
    }
  });

  test('signed control values retain Java narrowing semantics', () {
    _expectCommand(SonyControlCommand(53978, value: -1), 53978, [255]);
    _expectCommand(SonyControlCommand(53981, value: -1), 53981, [255]);
    _expectCommand(SonyControlCommand(53969, value: -2), 53969, [254, 255]);
    _expectCommand(SonyControlCommand(53980, value: -1), 53980, [
      255,
      255,
      255,
      255,
    ]);
  });

  test(
    'AF fallback uses x then y uint16 little endian including boundaries',
    () {
      _expectCommand(SonyControlCommand.afAreaPosition(0, 0), 53980, [
        0,
        0,
        0,
        0,
      ]);
      _expectCommand(SonyControlCommand.afAreaPosition(0xffff, 0xffff), 53980, [
        255,
        255,
        255,
        255,
      ]);
      _expectCommand(
        SonyControlCommand.afAreaPosition(0x1234, 0xabcd, flag: 1),
        53980,
        [0x34, 0x12, 0xcd, 0xab],
        flag: 1,
      );
      for (final xy in [
        [-1, 0],
        [0, -1],
        [65536, 0],
        [0, 65536],
      ]) {
        expect(
          () => SonyControlCommand.afAreaPosition(xy[0], xy[1]),
          throwsRangeError,
        );
      }
    },
  );

  test('remote touch uses packed RangePosition with y before x', () {
    _expectCommand(SonyControlCommand.remoteTouch(0, 0), 53988, [0, 0, 0, 0]);
    _expectCommand(SonyControlCommand.remoteTouch(639, 479), 53988, [
      0xdf,
      1,
      0x7f,
      2,
    ]);
    _expectCommand(
      SonyControlCommand.remoteTouch(0x123, 0x145, flag: 1),
      53988,
      [0x45, 1, 0x23, 1],
      flag: 1,
    );
    for (final xy in [
      [-1, 0],
      [0, -1],
      [640, 0],
      [0, 480],
    ]) {
      expect(
        () => SonyControlCommand.remoteTouch(xy[0], xy[1]),
        throwsRangeError,
      );
    }
  });

  test('unknown codes and invalid flags are rejected', () {
    expect(() => SonyControlCommand(53957), throwsArgumentError);
    for (final flag in [-1, 2, 310]) {
      expect(() => SonyControlCommand(53953, flag: flag), throwsArgumentError);
    }
  });

  test('command data parameters and code table cannot be mutated', () {
    final command = SonyControlCommand.pressS1();
    expect(() => command.data[0] = 9, throwsUnsupportedError);
    expect(() => command.parameters.add(1), throwsUnsupportedError);
    expect(() => SonyControlCode.names[1] = 'Other', throwsUnsupportedError);
    _expectCommand(command, 53953, [2, 0]);
  });

  test('only standard PTP OK is a successful response', () {
    expect(const SonyControlResult(0x2001).isSuccess, isTrue);
    for (final code in [0, 0x2002, 0xc222, 0x9207]) {
      expect(SonyControlResult(code).isSuccess, isFalse);
      expect(SonyControlResult(code).responseCode, code);
    }
  });
}
