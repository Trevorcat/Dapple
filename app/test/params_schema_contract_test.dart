// Wire contract between the UI slider table and the real native schema
// (dapple_params_schema_json). Two ways to supply the native side, checked in this order:
//   DAPPLE_PARAMS_SCHEMA=<json file>  schema dumped from a device/host build
//   DAPPLE_LIB=<libdapple>            host build loaded through dart:ffi
// A variable that is set but does not point at an existing file is a hard failure. Only the
// complete absence of both lets a standalone Flutter environment skip. tools/check-all.sh always
// exports a schema dumped by the freshly built native executable, so the gate cannot skip.
//
// The native schema already reports wire units (lo * scale, exposure: EV * 20), the same units
// EditState stores and sends. UI ranges are strict native ranges except the named, intentional
// narrowings below; defaults may never differ.
import 'dart:convert';
import 'dart:io';

import 'package:dapple/model/params.dart';
import 'package:dapple/native/dapple_bindings.dart';
import 'package:dapple/native/dapple_session.dart';
import 'package:flutter_test/flutter_test.dart';

/// UI deliberately exposes less than the engine allows. Each key must name its exact advertised
/// range and why it is narrower; every other slider must match the native range exactly.
const narrowerUiRanges = <String, ({double min, double max, String reason})>{};

void main() {
  final schemaPath = Platform.environment['DAPPLE_PARAMS_SCHEMA'];
  final lib = Platform.environment['DAPPLE_LIB'];
  final schemaRequested = schemaPath != null && schemaPath.isNotEmpty;
  final libRequested = lib != null && lib.isNotEmpty;
  final haveSchemaFile = schemaRequested && File(schemaPath).existsSync();
  final haveLib = libRequested && File(lib).existsSync();

  Map<String, dynamic>? nativeSchema() {
    if (schemaRequested) {
      expect(haveSchemaFile, isTrue, reason: 'DAPPLE_PARAMS_SCHEMA does not exist: $schemaPath');
      return jsonDecode(File(schemaPath).readAsStringSync()) as Map<String, dynamic>;
    }
    if (libRequested) {
      expect(haveLib, isTrue, reason: 'DAPPLE_LIB does not exist: $lib');
      return DappleSession.paramsSchema();
    }
    return null;
  }

  test('every slider key is unique and matches the native wire default/range', () {
    final schema = nativeSchema();
    expect(schema, isNotNull, reason: 'DappleBindings.loadError?.toString()');
    final sliders = (schema!['sliders'] as List).cast<Map<String, dynamic>>();

    final native = <String, Map<String, dynamic>>{};
    for (final s in sliders) {
      final key = s['key'] as String;
      expect(native.containsKey(key), isFalse, reason: 'duplicate native key "$key"');
      native[key] = s;
    }

    expect(specByKey.length, sliderSpecs.length, reason: 'duplicate UI slider key');
    expect(native.length, greaterThanOrEqualTo(sliderSpecs.length),
        reason: 'native schema must contain every UI slider (extra native non-UI fields are allowed)');

    for (final spec in sliderSpecs) {
      final n = native[spec.key];
      expect(n, isNotNull, reason: 'Dart slider "${spec.key}" has no native schema entry');
      final nMin = (n!['min'] as num).toDouble();
      final nDefault = (n['default'] as num).toDouble();
      final nMax = (n['max'] as num).toDouble();
      expect([nMin, nDefault, nMax].every((v) => v.isFinite), isTrue,
          reason: '${spec.key}: non-finite native bound');
      expect(nMin, lessThanOrEqualTo(nDefault), reason: '${spec.key}: native min > default');
      expect(nDefault, lessThanOrEqualTo(nMax), reason: '${spec.key}: native default > max');

      final narrowed = narrowerUiRanges[spec.key];
      if (narrowed != null) {
        expect(spec.min, narrowed.min, reason: '${spec.key}: registered UI min is ${narrowed.min}');
        expect(spec.max, narrowed.max, reason: '${spec.key}: registered UI max is ${narrowed.max}');
        expect(narrowed.reason, isNotEmpty);
        expect(spec.min, greaterThanOrEqualTo(nMin), reason: '${spec.key}: UI min below native');
        expect(spec.max, lessThanOrEqualTo(nMax), reason: '${spec.key}: UI max above native');
      } else {
        expect(spec.min, nMin, reason: '${spec.key}: unregistered UI min narrowing (${spec.min} vs $nMin)');
        expect(spec.max, nMax, reason: '${spec.key}: unregistered UI max narrowing (${spec.max} vs $nMax)');
      }
      expect(spec.def, nDefault, reason: '${spec.key}: UI default ${spec.def} != native $nDefault');
      expect(spec.min, lessThanOrEqualTo(spec.def), reason: '${spec.key}: UI min > default');
      expect(spec.def, lessThanOrEqualTo(spec.max), reason: '${spec.key}: UI default > max');
    }
  }, skip: (schemaRequested || libRequested) ? false : 'set DAPPLE_PARAMS_SCHEMA or DAPPLE_LIB to the real native schema');
}
