import 'dart:typed_data';

/// One typed form-1 range.
class SonyPropertyRange {
  const SonyPropertyRange(this.min, this.max, this.step);

  final Object min;
  final Object max;
  final Object step;
}

/// A Sony property descriptor. Control descriptors have no values.
///
/// Numeric values are ints when representable as signed 64-bit integers and
/// BigInts otherwise; this preserves uint64 and signed/unsigned 128-bit values.
class SonyProperty {
  SonyProperty({
    required this.code,
    required this.type,
    required this.enabled,
    required this.form,
    required this.current,
    required this.defaultValue,
    List<SonyPropertyRange> ranges = const [],
    List<Object> values = const [],
  }) : ranges = List.unmodifiable(ranges),
       values = List.unmodifiable(values);

  final int code;
  String get name =>
      SonyDevicePropNames.nameOf(code) ??
      '0x${code.toRadixString(16).toUpperCase().padLeft(4, '0')}';
  final int type;
  final bool enabled;
  final int form;
  final Object? current;
  final Object? defaultValue;
  final List<SonyPropertyRange> ranges;

  /// Both form-2 enumeration sets, in wire order, including duplicates.
  final List<Object> values;
  bool get isString => type == 0xffff;
}

class SonyPropertyDataset {
  SonyPropertyDataset._(List<SonyProperty> properties, this.liveViewUrl)
    : properties = List.unmodifiable(properties);

  final List<SonyProperty> properties;
  final String? liveViewUrl;

  SonyProperty? byCode(int code) {
    for (final property in properties) {
      if (property.code == code) return property;
    }
    return null;
  }

  int? _currentInt(int code) {
    final property = byCode(code);
    final value = property?.current;
    return property?.enabled == true && value is int ? value : null;
  }

  // Raw values selected by enum name; units and camera availability have not
  // been verified on hardware. Do not interpret these as formatted UI values.
  int? get exposureMode => _currentInt(20494); // ExposureProgramMode
  int? get aperture => _currentInt(20487); // FNumber
  int? get shutterSpeed => _currentInt(53773); // ShutterSpeed
  int? get iso => _currentInt(53790); // ISOSensitivity
  int? get exposureCompensation =>
      _currentInt(20496); // ExposureBiasCompensation
  int? get whiteBalance => _currentInt(20485); // WhiteBalance
  int? get driveMode => _currentInt(20499); // StillCaptureMode
  int? get batteryRemaining => _currentInt(53784); // BatteryRemaining
  int? get remainingShotsSlot1 =>
      _currentInt(53833); // MediaSLOT1RemainingNumberShots
  int? get remainingShotsSlot2 =>
      _currentInt(53847); // MediaSLOT2RemainingNumberShots

  /// The active slot cannot be established from enum names alone.
  /// Not verified on hardware; use the explicit per-slot getters instead.
  int? get remainingShots => null;

  /// ExposureProgramMode value-to-name mapping is not verified on hardware.
  String? get exposureModeName => null;

  /// Parses SDIO_GetAllExtDevicePropInfo, including reserved control records.
  /// Throws FormatException for malformed, truncated or trailing data.
  static SonyPropertyDataset parse(
    Uint8List bytes, {
    Set<int> controlCodes = const {},
  }) {
    final reader = _PropertyReader(bytes);
    final count = reader.unsigned(8);
    if (count > BigInt.from(4096)) reader.invalid('property_count_limit');
    final properties = <SonyProperty>[];
    String? url;
    for (var i = 0; i < count.toInt(); i++) {
      final code = reader.u16();
      final type = reader.u16();
      reader.u8(); // Get/set flag or control type.
      final enabledByte = reader.u8();
      final enabled = enabledByte == 1 || enabledByte == 2;
      Object? defaultValue;
      Object? current;
      final ranges = <SonyPropertyRange>[];
      final values = <Object>[];
      final int form;
      if (_knownControlCodes.contains(code) || controlCodes.contains(code)) {
        reader.skip(4); // Reserved payload, not typed default/current values.
        form = reader.u8();
      } else {
        // Firmware 4.00 D278 counts code units without a required final NUL.
        defaultValue = reader.value(type, countedUrl: code == 0xd278);
        current = reader.value(type, countedUrl: code == 0xd278);
        form = reader.u8();
        if (form == 1) {
          ranges.add(
            SonyPropertyRange(
              reader.value(type),
              reader.value(type),
              reader.value(type),
            ),
          );
        } else if (form == 2) {
          for (var set = 0; set < 2; set++) {
            final length = reader.u16();
            if (length > 4096) reader.invalid('enumeration_limit');
            for (var j = 0; j < length; j++) {
              values.add(reader.value(type));
            }
          }
        } else if (form != 0) {
          reader.invalid('unknown_form');
        }
        if (code == 0xd278 && enabled) {
          if (url != null ||
              current is! String ||
              current.isEmpty ||
              RegExp(r'[\x00-\x1f\x7f]').hasMatch(current)) {
            reader.invalid('invalid_liveview_url');
          }
          url = current;
        }
      }
      properties.add(
        SonyProperty(
          code: code,
          type: type,
          enabled: enabled,
          form: form,
          current: current,
          defaultValue: defaultValue,
          ranges: ranges,
          values: values,
        ),
      );
    }
    if (reader.offset != bytes.length) reader.invalid('trailing_data');
    return SonyPropertyDataset._(properties, url);
  }

  // Same built-in control set as SonyPtpSession.propertyLiveViewUrl.
  static const _knownControlCodes = <int>{
    53953,
    53954,
    53955,
    53956,
    53959,
    53960,
    53961,
    53965,
    53966,
    53967,
    53968,
    53969,
    53970,
    53971,
    53972,
    53973,
    53974,
    53975,
    53976,
    53977,
    53978,
    53979,
    53980,
    53981,
    53987,
    53988,
    53989,
    53992,
    54000,
    54001,
    54006,
    54024,
    54031,
    54032,
    54033,
    54034,
    54035,
  };
}

class _PropertyReader {
  _PropertyReader(Uint8List bytes) : data = ByteData.sublistView(bytes);

  final ByteData data;
  int offset = 0;

  Never invalid(String reason) => throw FormatException(
    'Invalid Sony property dataset: $reason',
    null,
    offset,
  );

  void require(int length) {
    if (length < 0 || length > data.lengthInBytes - offset) {
      invalid('truncated_dataset');
    }
  }

  void skip(int length) {
    require(length);
    offset += length;
  }

  int u8() {
    require(1);
    return data.getUint8(offset++);
  }

  int u16() {
    require(2);
    final value = data.getUint16(offset, Endian.little);
    offset += 2;
    return value;
  }

  BigInt unsigned(int width) {
    require(width);
    var result = BigInt.zero;
    for (var i = 0; i < width; i++) {
      result |= BigInt.from(data.getUint8(offset + i)) << (i * 8);
    }
    offset += width;
    return result;
  }

  Object value(int type, {bool countedUrl = false}) {
    if (type == 0xffff) {
      final count = u8();
      if (count == 0) return '';
      require(count * 2);
      final units = [for (var i = 0; i < count; i++) u16()];
      if (units.last != 0 && !countedUrl) invalid('unterminated_string');
      if (units.last == 0) units.removeLast();
      return String.fromCharCodes(units);
    }
    final width = switch (type) {
      1 || 2 => 1,
      3 || 4 => 2,
      5 || 6 => 4,
      7 || 8 => 8,
      9 || 10 => 16,
      _ => invalid('unsupported_type'),
    };
    var result = unsigned(width);
    if (type.isOdd &&
        (result & (BigInt.one << (width * 8 - 1))) != BigInt.zero) {
      result -= BigInt.one << (width * 8);
    }
    if (result >= -(BigInt.one << 63) && result < (BigInt.one << 63)) {
      return result.toInt();
    }
    return result;
  }
}

/// Enum identifiers and numeric codes only, from EnumDevicePropCode.
class SonyDevicePropNames {
  static String? nameOf(int code) => _names[code];

  static const _names = <int, String>{
    0: 'Undefined',
    20485: 'WhiteBalance',
    20487: 'FNumber',
    20490: 'FocusMode',
    20491: 'ExposureMeteringMode',
    20492: 'FlashMode',
    20494: 'ExposureProgramMode',
    20496: 'ExposureBiasCompensation',
    20499: 'StillCaptureMode',
    53262: 'ShutterAngle',
    53264: 'ShutterMode',
    53268: 'ShutterSlow',
    53269: 'ShutterSlowFrames',
    53555: 'FlickerLessShooting',
    53556: 'FlickerLessShootingStatus',
    53641: 'TimeShiftShooting',
    53642: 'TimeShiftTriggerSetting',
    53643: 'TimeShiftPreShootingTimeSetting',
    53659: 'TimeShiftShootingStatus',
    53696: 'UploadFileCheckCommandVersion',
    53760: 'FlashCompensation',
    53761: 'DynamicRangeOptimizer',
    53763: 'ImageSize',
    53766: 'LicenseUploadStatus',
    53773: 'ShutterSpeed',
    53663: 'ExtendedShutterSpeed',
    53774: 'BatteryLevelIndicator',
    53775: 'ColorTemperature',
    53776: 'BiaxialFineTuningGMDirection',
    53777: 'AspectRatio',
    53779: 'FocusIndication',
    53780: 'PredictedMaximumFileSize',
    53781: 'ShootingFileInfo',
    53783: 'AELockIndication',
    53784: 'BatteryRemaining',
    53785: 'APSCSetting',
    53786: 'DisableIndication',
    53787: 'PictureEffect',
    53788: 'BiaxialFineTuningABDirection',
    53789: 'MovieRecordingState',
    53790: 'ISOSensitivity',
    53791: 'FELockIndication',
    53793: 'LiveViewStatus',
    53794: 'StillImageSaveDestination',
    53802: 'HFRRecordingState',
    53804: 'FocusArea',
    53809: 'LiveViewDisplayEffect',
    53811: 'FocusMagnifierButtonEnableStatus',
    53813: 'NearFarEnableStatus',
    53814: 'AFMFHoldButtonEnableStatus',
    53816: 'CancelPixelShiftShootingButtonEnableStatus',
    53817: 'PixelShiftShootingMode',
    53818: 'PixelShiftShootingNumber',
    53819: 'PixelShiftShootingInterval',
    53820: 'PixelShiftShootingStatus',
    53821: 'ProgressNumberOfPixelShiftShooting',
    53822: 'NEARModeInPF',
    53823: 'PictureProfile',
    53824: 'CreativeStyle',
    53825: 'FileFormatMovie',
    53826: 'RecordingSettingMovie',
    53827: 'HFRRecordingSetting',
    53828: 'HFRFrameRate',
    53829: 'HFRPrioritySetting',
    53830: 'HFRRECTiming',
    53831: 'ShootModeForMR',
    53832: 'MediaSLOT1Status',
    53833: 'MediaSLOT1RemainingNumberShots',
    53834: 'MediaSLOT1RemainingShootingTime',
    53836: 'FocalPosition',
    53838: 'AWBLockIndication',
    53839: 'IntervalRECMode',
    53840: 'IntervalRECStatus',
    53841: 'DeviceOverheatingState',
    53842: 'JPEGQuality',
    53843: 'FileFormatStill',
    53844: 'FocusMagnifierSetting',
    53845: 'AFTrackingSensitivityStill',
    53846: 'MediaSLOT2Status',
    53847: 'MediaSLOT2RemainingNumberShots',
    53848: 'MediaSLOT2RemainingShootingTime',
    53849: 'LocationInfoLink',
    53850: 'PositionKeySetting',
    53851: 'ZoomOperationEnableStatus',
    53852: 'ZoomScale',
    53853: 'ZoomBarInformation',
    53854: 'ZoomSpeedRange',
    53855: 'ZoomSetting',
    53856: 'ZoomTypeStatus',
    53857: 'RecordingTime',
    53858: 'WirelessFlashSetting',
    53859: 'RedEyeReduction',
    53860: 'RemoteControlRestrictionStatus',
    53863: 'LiveviewArea',
    53866: 'LiveviewImageQuality',
    53873: 'CameraSettingSaveOperation',
    53874: 'CameraSettingReadOperation',
    53875: 'CameraSettingSaveReadState',
    53876: 'FTPSettingSaveOperation',
    53877: 'FTPSettingReadOperation',
    53878: 'FTPSettingSaveReadState',
    53880: 'LiveViewUrl',
    53889: 'HighResolutionSSSetting',
    53890: 'HighResolutionShutterSpeed',
    53891: 'FunctionOfTouchOperation',
    53892: 'RemoteTouchOperationEnableStatus',
    53893: 'CancelRemoteTouchOperationEnableStatus',
    53894: 'RecordingFrameRateSetting',
    53895: 'CompressionFileFormat',
    53896: 'RawFileType',
    53909: 'ContentsTransferEnableStatus',
    53910: 'WiFiPowerOffEnableStatus',
    53921: 'FocusBracketShotNum',
    53922: 'FocusBracketFocusRange',
    53280: 'GainBaseIsoSensitivity',
    53282: 'ExposureIndex',
    53308: 'BaselookValue',
    53314: 'PlaybackMedia',
    53325: 'MonitorLutSetting',
    53945: 'ShortVideoLengthSetting',
    53923: 'StepZoomMagnificationSetting',
    53401: 'ExposureCtrlType',
    53249: 'IrisModeSetting',
    53267: 'ShutterModeSetting',
    53276: 'GainControlSetting',
    53283: 'ISOCurrentSensitivity',
    53335: 'UploadDatasetVersion',
    53337: 'BaseLookImportCommandVersion',
    53387: 'BaseLookImportOperationEnableStatus',
    53664: 'AspectMarkerDisplay',
    53665: 'AspectMarkerRatio',
    53924: 'BulbTimerSetting',
    53925: 'BulbExposureTimeSetting',
    53926: 'ElapsedBulbExposureTime',
    53927: 'RemainingBulbExposureTime',
    53928: 'RemainingNoiseReductionTime',
    53916: 'MovieRecSelfTimer',
    53917: 'MovieRecSelfTimerCountTime',
    53919: 'MovieRecSelfTimerContinuous',
    53920: 'MovieRecSelfTimerStatus',
    53547: 'WiFiDirectModeOffEnableStatus',
    57344: 'MovieShootingMode',
    57345: 'MovieShootingModeColorGamut',
    57591: 'SharedSettingDataOperationCommandVersion',
    57622: 'GetContentDataCommandVersion',
    57642: 'DualGain',
    20484: 'CompressionSetting',
    53778: 'Saturation',
    53796: 'ExposureCompensation',
    53798: 'ISOSensitivityAbsoluteValue',
    53799: 'MediaFormatState',
    53800: 'OperatingMode',
    53803: 'ExternalSynchronizationState',
    53805: 'FocusMagnifierStatus',
    53806: 'FocusMagnifierRatio',
    53807: 'CurrentFocusMagnifierRatio',
    53808: 'FocusMagnifierPosition',
    53810: 'AFAreaPosition',
    53835: 'TCSyncState',
    53837: 'DateTimeSettingStatus',
    53861: 'OnePushAFExecutionState',
    53862: 'OnePushAFOperationEnableStatus',
    53946: 'FlickerScanStatus',
    53947: 'FlickerScanEnableStatus',
    53439: 'FirmwareUpdateCommandVersion',
    53440: 'FirmwareUpdateStatus',
    53441: 'MaximumNumberOfBytesForUploadPartialData',
    53448: 'SelectUserBaseLookToEdit',
    53449: 'UserBaseLookInput',
    53450: 'UserBaseLookAeLevelOffset',
    53535: 'IntervalRecMovieCountDownIntervalTime',
    53536: 'RecordingDuration',
    53544: 'TouchExposureBiasCompensation',
    53453: 'EFramingScale',
    53454: 'EFramingSpeed',
    53455: 'CameraEFraming',
    53538: 'EFramingType',
    53551: 'ContShootSpotBoostSpeed',
    53552: 'ContShootSpotBoostStatus',
    53553: 'ContShootSpotBoostEnableStatus',
    53498: 'CreativeLook',
    53499: 'CreativeLookContrast',
    53500: 'CreativeLookHighlights',
    53501: 'CreativeLookShadows',
    53502: 'CreativeLookFade',
    53503: 'CreativeLookSaturation',
    53504: 'CreativeLookSharpness',
    53505: 'CreativeLookSharpnessRange',
    53506: 'CreativeLookClarity',
    53507: 'CustomLookImageStyle',
    53549: 'SecondBatteryRemaining',
    53550: 'SecondBatteryLevelIndicator',
    53715: 'LicenseUploadCommandVersion',
    53716: 'ContentsInfoListEnableStatusSlot1',
    53717: 'ContentsInfoListEnableStatusSlot2',
    53718: 'ContentsInfoListUpdateTimeSlot1',
    53719: 'ContentsInfoListUpdateTimeSlot2',
    53720: 'SelectOnCameraTransferContentsListStatus',
    53721: 'SelectOnCameraTransferResourceStatus',
    53722: 'PostViewTransferResourceStatus',
    53864: 'StillImageTransSize',
    53695: 'ProgramShiftStatus',
    57523: 'PlaybackAvailableVericFormat',
    57552: 'PlaybackCipherIV',
    57553: 'PlaybackCipherKey',
    57571: 'LogShootingModeStill',
    57572: 'LogShootingModeGamutStill',
    57647: 'MyStyleFileCommandVersion',
    57648: 'MyStyleNumber',
  };
}
