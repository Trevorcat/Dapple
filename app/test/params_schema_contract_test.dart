// Wire contract between the UI slider table and the real native schema
// (dapple_params_schema_json). Explicit overrides are checked in this order:
//   DAPPLE_PARAMS_SCHEMA=<json file>  schema dumped from a device/host build
//   DAPPLE_LIB=<libdapple>            host build loaded through dart:ffi
// Without either variable, use .dart_tool/dapple/params-schema.json, generated locally by
// tools/params-schema (see README.md). Missing inputs always fail; this test never skips.
// CI and tools/check-all.sh supply a schema from freshly compiled native code.
//
// The native schema already reports wire units (lo * scale, exposure: EV * 20), the same units
// EditState stores and sends. UI ranges are strict native ranges except the named, intentional
// narrowings below; defaults may never differ.
import 'dart:convert';
import 'dart:io';

import 'package:dapple/model/params.dart';
import 'package:dapple/native/dapple_session.dart';
import 'package:flutter_test/flutter_test.dart';

/// UI deliberately exposes less than the engine allows. Each key must name its exact advertised
/// range and why it is narrower; every other slider must match the native range exactly.
const narrowerUiRanges = <String, ({double min, double max, String reason})>{};

void main() {
  final explicitSchemaPath = Platform.environment['DAPPLE_PARAMS_SCHEMA'];
  final lib = Platform.environment['DAPPLE_LIB'];
  final schemaRequested = explicitSchemaPath != null || lib == null;
  final schemaPath = explicitSchemaPath ?? '.dart_tool/dapple/params-schema.json';
  final libRequested = lib != null;
  final haveSchemaFile = schemaRequested && File(schemaPath).existsSync();
  final haveLib = libRequested && File(lib).existsSync();

  Map<String, dynamic> nativeSchema() {
    if (schemaRequested) {
      expect(haveSchemaFile, isTrue, reason: 'Native params schema is missing: $schemaPath. '
          'From the repository root run: cmake -S tools/params-schema -B build/params-schema; '
          'cmake --build build/params-schema --config Release. '
          'Or set DAPPLE_PARAMS_SCHEMA / DAPPLE_LIB to a freshly built native artifact.');
      return jsonDecode(File(schemaPath).readAsStringSync()) as Map<String, dynamic>;
    }
    if (libRequested) {
      expect(haveLib, isTrue, reason: 'DAPPLE_LIB does not exist: $lib');
      final schema = DappleSession.paramsSchema();
      expect(schema, isNotNull, reason: 'Could not load native params schema from DAPPLE_LIB: $lib');
      return schema!;
    }
    throw StateError('No native params schema configured');
  }

  test('every slider key is unique and matches the native wire default/range', () {
    final schema = nativeSchema();
    final sliders = (schema['sliders'] as List).cast<Map<String, dynamic>>();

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
  });
}
