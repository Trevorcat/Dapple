import 'dart:typed_data';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_protocol.dart';

void main() {
  test(
    'AP parameter bit four is not the registered-limit connection ordinal',
    () {
      expect(
        () =>
            SonyProtocol.apResult(Uint8List.fromList([7, 0, 0, 2, 0, 0, 0, 4])),
        throwsA(
          isA<SonyApConfigurationFailure>().having(
            (error) => error.userMessage,
            'safe message',
            isNot(contains('接入点已满')),
          ),
        ),
      );
    },
  );
  test(
    'AP connection reason ordinal four is the registered access-point limit',
    () {
      expect(
        () =>
            SonyProtocol.apResult(Uint8List.fromList([7, 0, 0, 3, 0, 0, 0, 4])),
        throwsA(
          isA<StateError>().having(
            (error) => error.toString(),
            'safe message',
            contains('接入点已满'),
          ),
        ),
      );
    },
  );
  Uint8List slotBytes(String text) =>
      Uint8List.fromList([0, 0, 0, ...utf8.encode(text)]);
  test('CC40 trailing NUL row is not a tenth FTP slot', () {
    final names = List.generate(9, (i) => 'FTP${i + 1}');
    expect(
      SonyProtocol.ftpSlots(slotBytes('${names.join('\n')}\n\u0000')),
      names,
    );
  });
  test(
    'CC40 preserves real empty slots and internal NUL physical positions',
    () {
      expect(SonyProtocol.ftpSlots(slotBytes('FTP1\n\nFTP3\n\u0000')), [
        'FTP1',
        '',
        'FTP3',
      ]);
      expect(SonyProtocol.ftpSlots(slotBytes('FTP1\n\u0000\nFTP3\n\u0000')), [
        'FTP1',
        '\u0000',
        'FTP3',
      ]);
      expect(SonyProtocol.ftpSlots(slotBytes('FTP1\n')), ['FTP1', '']);
    },
  );
  test(
    'CC40 structure diagnostics disclose only positions lengths and NUL flags',
    () {
      final summary = SonyProtocol.ftpSlotStructure(
        slotBytes('private-camera-server\n\u0000'),
      );
      expect(summary, contains('chars=21'));
      expect(summary, contains('nul=true'));
      expect(summary, isNot(contains('private-camera-server')));
    },
  );
  test('Sony UTF8 and decimal digits', () {
    expect(SonyProtocol.text('dapple'), [
      0,
      8,
      0,
      0,
      100,
      97,
      112,
      112,
      108,
      101,
    ]);
    expect(SonyProtocol.number(2121), [0, 6, 0, 0, 2, 1, 2, 1]);
    expect(SonyProtocol.text('相机').length, 10);
  });
  test('validate results', () {
    expect(
      () => SonyProtocol.ftpResult(Uint8List.fromList([8, 0])),
      throwsFormatException,
    );
    expect(
      () => SonyProtocol.ftpResult(
        Uint8List.fromList([8, 0, 0, 0, 2, 0, 0, 2, 0]),
      ),
      throwsStateError,
    );
    SonyProtocol.apResult(Uint8List.fromList([7, 0, 0, 0, 0, 0, 0, 0]));
  });
}
