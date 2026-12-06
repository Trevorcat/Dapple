import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/services/sony/sony_protocol.dart';

void main() {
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
