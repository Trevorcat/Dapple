import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../../core/secret_store.dart';
export '../../../ptpip/ptpip_transport.dart';

/// The initiator belongs to this app installation, across cameras and pages.
/// Serialize first access so concurrent views cannot register different IDs.
class SonyPtpIdentityStore {
  SonyPtpIdentityStore({this.secrets = const ChannelSecretStore()});
  static final shared = SonyPtpIdentityStore();
  static const key = 'sony.ptpip.initiator.v1';
  final SecretStore secrets;
  Future<Uint8List>? _loading;
  Future<Uint8List> load() {
    if (_loading == null) {
      late final Future<Uint8List> attempt;
      attempt = _load().catchError((Object error, StackTrace stack) {
        if (identical(_loading, attempt)) _loading = null;
        Error.throwWithStackTrace(error, stack);
      });
      _loading = attempt;
    }
    return _loading!.then(Uint8List.fromList);
  }

  Future<Uint8List> _load() async {
    final existing = await secrets.readSecret(key);
    if (existing != null) {
      final identity = base64Decode(existing);
      if (identity.length != 16) {
        throw const FormatException('Invalid stored PTP identity');
      }
      return identity;
    }
    final random = Random.secure();
    final identity = Uint8List.fromList(
      List.generate(16, (_) => random.nextInt(256)),
    );
    // UUID v4 serialized as two uint64LE words, matching Sony InitCommand.
    identity[1] = (identity[1] & 0x0f) | 0x40;
    identity[15] = (identity[15] & 0x3f) | 0x80;
    await secrets.writeSecret(key, base64Encode(identity));
    return identity;
  }

  Future<Uint8List> loadExisting() async {
    final existing = await secrets.readSecret(key);
    if (existing == null) throw StateError('No saved PTP identity');
    final identity = base64Decode(existing);
    if (identity.length != 16) {
      throw const FormatException('Invalid stored PTP identity');
    }
    return identity;
  }
}

/// The camera's reply cannot be attributed to this command, so the physical
/// outcome (for example whether a shutter fired) is unknown. Never retry.
class SonyControlUnknownResult implements Exception {
  const SonyControlUnknownResult(this.reason);
  final String reason;
  @override
  String toString() => 'SonyControlUnknownResult($reason)';
}

/// The camera explicitly rejected this exact command; retrying is meaningful.
class SonyControlRejected implements Exception {
  const SonyControlRejected();
  @override
  String toString() => 'SonyControlRejected';
}

class SonyPtpPairingException implements Exception {
  const SonyPtpPairingException(this.reason);
  final int reason;
  @override
  String toString() => 'Sony PTP initiator rejected (reason $reason)';
}

class SonyPropertyParseException extends FormatException {
  SonyPropertyParseException(
    this.reason, {
    required int position,
    required this.code,
    required this.type,
    required this.form,
    required this.record,
  }) : super(reason, null, position);
  final String reason;
  final int code, type, form, record;
  String get diagnostic =>
      'reason=$reason offset=$offset code=$code type=$type form=$form record=$record';
  @override
  String toString() => 'Sony property parse error ($diagnostic)';
}

