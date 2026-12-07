/// Sony control identifiers from the Creators' App control-code table.
abstract final class SonyControlCode {
  static const undefined = 0;
  static const s1Button = 53953;
  static const s2Button = 53954;
  static const aelButton = 53955;
  static const aflButton = 53956;
  static const requestOneShooting = 53959;
  static const movieRecButton = 53960;
  static const felButton = 53961;
  static const remoteKeyUp = 53965;
  static const remoteKeyDown = 53966;
  static const remoteKeyLeft = 53967;
  static const remoteKeyRight = 53968;
  static const nearFar = 53969;
  static const afmfHold = 53970;
  static const cancelPixelShiftShooting = 53971;
  static const pixelShiftShootingMode = 53972;
  static const hfrStandby = 53973;
  static const hfrRecordingCancel = 53974;
  static const focusStepNear = 53975;
  static const focusStepFar = 53976;
  static const awblButton = 53977;
  static const programShift = 53978;
  static const whiteBalanceInitialization = 53979;
  static const afAreaPosition = 53980;
  static const zoomOperation = 53981;
  static const highResolutionSSAdjust = 53987;
  static const remoteTouchOperation = 53988;
  static const cancelRemoteTouchOperation = 53989;
  static const wiFiPowerOff = 53992;
  static const highResolutionSSAdjustInIntegralMultiples = 54000;
  static const flickerScan = 54001;
  static const wiFiDirectModeOff = 54024;
  static const contShootSpotBoostButton = 54006;
  static const setSelectOnCameraTransferEnable = 54031;
  static const setSelectOnCameraTransferMode = 54032;
  static const cancelSelectOnCameraTransfer = 54033;
  static const setPostViewEnable = 54034;
  static const setLiveViewEnable = 54035;

  static const names = <int, String>{
    undefined: 'Undefined',
    s1Button: 'S1Button',
    s2Button: 'S2Button',
    aelButton: 'AELButton',
    aflButton: 'AFLButton',
    requestOneShooting: 'RequestOneShooting',
    movieRecButton: 'MovieRecButton',
    felButton: 'FELButton',
    remoteKeyUp: 'RemoteKeyUp',
    remoteKeyDown: 'RemoteKeyDown',
    remoteKeyLeft: 'RemoteKeyLeft',
    remoteKeyRight: 'RemoteKeyRight',
    nearFar: 'NearFar',
    afmfHold: 'AFMFHold',
    cancelPixelShiftShooting: 'CancelPixelShiftShooting',
    pixelShiftShootingMode: 'PixelShiftShootingMode',
    hfrStandby: 'HFRStandby',
    hfrRecordingCancel: 'HFRRecordingCancel',
    focusStepNear: 'FocusStepNear',
    focusStepFar: 'FocusStepFar',
    awblButton: 'AWBLButton',
    programShift: 'ProgramShift',
    whiteBalanceInitialization: 'WhiteBalanceInitialization',
    afAreaPosition: 'AFAreaPosition',
    zoomOperation: 'ZoomOperation',
    highResolutionSSAdjust: 'HighResolutionSSAdjust',
    remoteTouchOperation: 'RemoteTouchOperation',
    cancelRemoteTouchOperation: 'CancelRemoteTouchOperation',
    wiFiPowerOff: 'WiFiPowerOff',
    highResolutionSSAdjustInIntegralMultiples:
        'HighResolutionSSAdjustInIntegralMultiples',
    flickerScan: 'FlickerScan',
    wiFiDirectModeOff: 'WiFiDirectModeOff',
    contShootSpotBoostButton: 'ContShootSpotBoostButton',
    setSelectOnCameraTransferEnable: 'SetSelectOnCameraTransferEnable',
    setSelectOnCameraTransferMode: 'SetSelectOnCameraTransferMode',
    cancelSelectOnCameraTransfer: 'CancelSelectOnCameraTransfer',
    setPostViewEnable: 'SetPostViewEnable',
    setLiveViewEnable: 'SetLiveViewEnable',
  };

  /// Matches EnumControlCode.valueOf: unknown codes become Undefined.
  static int decode(int code) => names.containsKey(code) ? code : undefined;

  static String? nameOf(int code) => names[code];
}

/// A vendor request with a data-out phase: opcode, parameters, payload.
abstract class SonyOutCommand {
  int get opcode;
  List<int> get parameters;
  List<int> get data;
}

/// Encodes an SDIO_ControlDevice request without sending or awaiting anything.
class SonyControlCommand implements SonyOutCommand {
  /// [value] is narrowed to the payload width, matching Java byte/short/int
  /// casts, including negative values (Minus = -1 and Near = -2).
  /// Only ENABLE (1) adds an option parameter; NONE (0) becomes null.
  factory SonyControlCommand(int code, {int value = 2, int? flag}) {
    if (!SonyControlCode.names.containsKey(code)) {
      throw ArgumentError.value(code, 'code', 'Unknown Sony control code');
    }
    if (flag != null && flag != 0 && flag != 1) {
      throw ArgumentError.value(
        flag,
        'flag',
        'Expected NONE (0) or ENABLE (1)',
      );
    }
    final width = switch (code) {
      SonyControlCode.programShift || SonyControlCode.zoomOperation => 1,
      SonyControlCode.afAreaPosition ||
      SonyControlCode.remoteTouchOperation => 4,
      SonyControlCode.undefined ||
      SonyControlCode.requestOneShooting ||
      SonyControlCode.remoteKeyUp ||
      SonyControlCode.remoteKeyDown ||
      SonyControlCode.remoteKeyLeft ||
      SonyControlCode.remoteKeyRight ||
      SonyControlCode.afmfHold ||
      SonyControlCode.cancelPixelShiftShooting ||
      SonyControlCode.pixelShiftShootingMode ||
      SonyControlCode.awblButton => 0,
      _ => 2,
    };
    return SonyControlCommand._(
      code,
      flag == 1 ? 1 : null,
      List<int>.unmodifiable([
        for (var i = 0; i < width; i++) (value >> (8 * i)) & 0xff,
      ]),
    );
  }

  SonyControlCommand._(this.code, this.flag, this.data);

  final int code;
  final int? flag;
  @override
  final List<int> data;

  @override
  int get opcode => 0x9207;

  /// PTP/IP DataOutPhase, as opposed to NoDataOrDataInPhase (1).
  int get dataPhase => 2;

  @override
  List<int> get parameters => List<int>.unmodifiable([code, if (flag == 1) 1]);

  /// Movie record button: press (Down) then release (Up) toggles recording.
  static SonyControlCommand recordDown({int? flag}) =>
      SonyControlCommand(SonyControlCode.movieRecButton, value: 2, flag: flag);
  static SonyControlCommand recordUp({int? flag}) =>
      SonyControlCommand(SonyControlCode.movieRecButton, value: 1, flag: flag);

  /// Drops the touch-focus position set by [remoteTouch].
  static SonyControlCommand cancelTouch({int? flag}) => SonyControlCommand(
    SonyControlCode.cancelRemoteTouchOperation,
    value: 2,
    flag: flag,
  );

  static SonyControlCommand pressS1({int? flag}) =>
      SonyControlCommand(SonyControlCode.s1Button, value: 2, flag: flag);

  static SonyControlCommand releaseS1({int? flag}) =>
      SonyControlCommand(SonyControlCode.s1Button, value: 1, flag: flag);

  static SonyControlCommand pressS2({int? flag}) =>
      SonyControlCommand(SonyControlCode.s2Button, value: 2, flag: flag);

  static SonyControlCommand releaseS2({int? flag}) =>
      SonyControlCommand(SonyControlCode.s2Button, value: 1, flag: flag);

  /// Encodes RequestOneShooting, not an S1/S2 sequence.
  /// Its reference button supplies Down (2), but EnumControlCode.getData falls
  /// through to an assertion/log and returns an empty payload for this code.
  /// Preserve those bytes; camera acceptance has not been verified.
  static SonyControlCommand shoot({int? flag}) => SonyControlCommand(
    SonyControlCode.requestOneShooting,
    value: 2,
    flag: flag,
  );

  /// Fallback layout: x uint16LE followed by y uint16LE.
  /// The reference confirms a four-byte integer but no AF coordinate caller
  /// was found. This ordering and coordinate range are not camera-verified;
  /// they must not be inferred from RemoteTouchOperation's RangePosition.
  static SonyControlCommand afAreaPosition(int x, int y, {int? flag}) {
    RangeError.checkValueInInterval(x, 0, 0xffff, 'x');
    RangeError.checkValueInInterval(y, 0, 0xffff, 'y');
    return SonyControlCommand(
      SonyControlCode.afAreaPosition,
      value: x | (y << 16),
      flag: flag,
    );
  }

  /// Matches RangePosition: x=0..639, y=0..479, packed as (x << 16) | y.
  /// The resulting little-endian payload contains y first, then x.
  /// Coordinates are in the camera's reference space; UI scaling, rotation
  /// and mirroring belong to the caller. Not tested on a physical camera.
  static SonyControlCommand remoteTouch(int x, int y, {int? flag}) {
    RangeError.checkValueInInterval(x, 0, 639, 'x');
    RangeError.checkValueInInterval(y, 0, 479, 'y');
    return SonyControlCommand(
      SonyControlCode.remoteTouchOperation,
      value: (x << 16) | y,
      flag: flag,
    );
  }
}

/// Classifies the standard PTP response only; OK is 0x2001.
///
/// AbstractButtonWithVendorEvent also listens for SDIE_OperationResults
/// (0xC222). Event parameter 0 packs opcode in the upper 16 bits and control
/// code in the lower 16 bits; parameter 1 carries EnumOperationResult.
/// A press uses Down (2) and normally waits for that matching vendor event.
/// A release uses Up (1) and disables event-result waiting, allowing the
/// request callback to complete it. The reference schedules a 1000 ms timeout
/// and removes the listener/timer on completion or request failure; a timeout
/// is reported as INVALID/GeneralError. A PTP OK alone does not establish
/// vendor-event completion. Transport, event waiting and timers are out of scope.
class SonyControlResult {
  const SonyControlResult(this.responseCode);

  final int responseCode;

  bool get isSuccess => responseCode == 0x2001;
}

/// SDIO_SetExtDevicePropValue (0x9205): writes one device property. The
/// value travels in the data-out phase at the property's own wire width.
/// [flag] is the same version-3.10 option parameter ControlDevice carries;
/// whether the camera expects it here is not verified on hardware.
class SonyPropertyWrite implements SonyOutCommand {
  factory SonyPropertyWrite(int code, int type, int value, {int? flag}) {
    final width = switch (type) {
      1 || 2 => 1,
      3 || 4 => 2,
      5 || 6 => 4,
      7 || 8 => 8,
      _ => throw ArgumentError.value(type, 'type', 'Not a writable integer'),
    };
    if (flag != null && flag != 0 && flag != 1) {
      throw ArgumentError.value(flag, 'flag', 'Expected NONE (0) or ENABLE (1)');
    }
    return SonyPropertyWrite._(code, type, flag == 1 ? 1 : null, [
      for (var i = 0; i < width; i++) (value >> (8 * i)) & 0xff,
    ]);
  }
  const SonyPropertyWrite._(this.code, this.type, this.flag, this.data);
  final int code, type;
  final int? flag;
  @override
  final List<int> data;
  @override
  int get opcode => 0x9205;
  @override
  List<int> get parameters => List<int>.unmodifiable([code, if (flag == 1) 1]);
}
