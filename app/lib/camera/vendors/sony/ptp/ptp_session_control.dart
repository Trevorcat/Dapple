part of 'ptp_session.dart';

/// Device properties and control commands of an open session.
extension SonyPtpSessionControl on SonyPtpSession {
  /// Shares both the parsed dataset and any in-flight request per session.
  Future<SonyPropertyDataset> deviceProperties({bool force = false}) {
    final pending = _propertiesRequest;
    if (pending != null) return pending;
    final cached = _properties;
    if (!force && cached != null) return Future.value(cached);
    return _propertiesRequest = _loadDeviceProperties();
  }

  Future<SonyPropertyDataset> _loadDeviceProperties() async {
    try {
      final first = _properties == null;
      final data = await operation(0x9209, [0]);
      if (first) {
        debugPrint('SonyLiveView stage=property_dataset bytes=${data.length}');
      }
      try {
        final properties = SonyPropertyDataset.parse(
          data,
          controlCodes: _controlCodes,
        );
        _propertyBytes = data;
        _properties = properties;
        if (first) {
          debugPrint('SonyLiveView stage=property_parse result=accepted');
          if (kDebugMode) await SonyPtpDecode.capturePropertyDataset(data);
        }
        return properties;
      } on FormatException {
        debugPrint('SonyLiveView stage=property_parse error=FormatException');
        await SonyPtpDecode.capturePropertyFailure(data, _controlCodes);
        rethrow;
      }
    } finally {
      _propertiesRequest = null;
    }
  }

  Future<String> liveViewUrl() async {
    final properties = await deviceProperties();
    final url = properties.liveViewUrl;
    if (url == null) {
      debugPrint(
        'SonyLiveView stage=property_parse error=UnsupportedError reason=missing_enabled_liveview_url',
      );
      await SonyPtpDecode.capturePropertyFailure(_propertyBytes!, _controlCodes);
      throw UnsupportedError(
        'Camera does not expose an enabled live-view URL property',
      );
    }
    return url;
  }

  /// The version-3.10 option parameter every vendor write carries.
  int? get _enableFlag => (_vendorCodeVersion1 ?? 0) >= 310 ? 1 : null;

  /// Sends one data-out vendor request and returns the response code.
  Future<int> _sendOut(
    SonyOutCommand command, {
    int? eventCode,
  }) async {
    final tx = ++_tx;
    final event = eventCode == null ? null : Completer<int?>();
    _controlEvent = event;
    _waitingControlCode = eventCode;
    Timer? eventTimer;
    if (event != null) {
      eventTimer = Timer(const Duration(seconds: 1), () {
        if (!event.isCompleted) event.complete(null);
      });
    }
    try {
      final deadline = DateTime.now().add(const Duration(seconds: 1));
      final packets = SonyPtpDecode.controlPackets(command, tx);
      debugPrint(
        'SonyLiveView stage=control_tx tx=$tx opcode=0x${command.opcode.toRadixString(16)} '
        'params=${command.parameters} data=${command.data} frames=${packets.length}',
      );
      for (final packet in packets) {
        _command!.add(packet);
      }
      final bound = timeout < const Duration(seconds: 3)
          ? timeout
          : const Duration(seconds: 3);
      final response = await _reader!.packet().timeout(bound);
      debugPrint(
        'SonyLiveView stage=control_rx tx=$tx type=${response.type} '
        'bytes=${response.payload.length}',
      );
      if (response.type != 7 || response.payload.length < 6) {
        // A non-response packet cannot be attributed to this transaction.
        throw const SonyControlUnknownResult('unexpected_response');
      }
      final data = ByteData.sublistView(response.payload);
      if (data.getUint32(2, Endian.little) != tx) {
        // Another transaction's reply: this command's outcome is unknown.
        throw const SonyControlUnknownResult('transaction_mismatch');
      }
      final code = data.getUint16(0, Endian.little);
      if (code != 0x2001) return code;
      if (event != null) {
        final remaining = deadline.difference(DateTime.now());
        if (!event.isCompleted && remaining <= Duration.zero) {
          throw TimeoutException('Sony control event timed out');
        }
        final result = await event.future.timeout(
          remaining > Duration.zero ? remaining : Duration.zero,
        );
        debugPrint('SonyLiveView stage=control_event tx=$tx result=$result');
        if (result == null) {
          throw TimeoutException('Sony control event timed out');
        }
        if (result != 1) {
          throw StateError('Sony vendor control rejected: $result');
        }
      }
      return code;
    } finally {
      eventTimer?.cancel();
      _controlEvent = null;
      _waitingControlCode = null;
    }
  }

  void _beginOut() {
    if (_operationActive) {
      throw StateError('A PTP operation is already running');
    }
    if (_closing || _command == null) {
      throw StateError('PTP command session is closed');
    }
    _operationActive = true;
  }

  Future<void> control(SonyControlCommand command) async {
    _beginOut();
    try {
      final effective = SonyControlCommand(
        command.code,
        value: command.data.asMap().entries.fold<int>(
          0,
          (v, e) => v | (e.value << (8 * e.key)),
        ),
        flag: _enableFlag,
      );
      final needsEvent =
          command.code == SonyControlCode.requestOneShooting ||
          ((command.code == SonyControlCode.s1Button ||
                  command.code == SonyControlCode.s2Button) &&
              command.data.isNotEmpty &&
              command.data.first == 2);
      final code = await _sendOut(
        effective,
        eventCode: needsEvent ? command.code : null,
      );
      if (code != 0x2001) throw const SonyControlRejected();
    } catch (error) {
      debugPrint(
        'SonyLiveView stage=control_failed error=${error.runtimeType} recovery=reconnect',
      );
      // Event results have no reliable transaction correlation. Reconnect after
      // failure rather than let a late result satisfy the next identical press.
      await close();
      rethrow;
    } finally {
      _operationActive = false;
    }
  }

  /// Writes one property (0x9205). A refusal by the camera leaves the session
  /// open (nothing changed); any other failure closes it like [control].
  Future<void> writeProperty(SonyPropertyWrite write) async {
    _beginOut();
    try {
      final effective = SonyPropertyWrite(
        write.code,
        write.type,
        write.data.asMap().entries.fold<int>(
          0,
          (v, e) => v | (e.value << (8 * e.key)),
        ),
        flag: _enableFlag,
      );
      final code = await _sendOut(effective);
      if (code != 0x2001) throw const SonyControlRejected();
    } on SonyControlRejected {
      rethrow;
    } catch (error) {
      debugPrint(
        'SonyLiveView stage=property_write_failed error=${error.runtimeType}',
      );
      await close();
      rethrow;
    } finally {
      _operationActive = false;
    }
  }
}
