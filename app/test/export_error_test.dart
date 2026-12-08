import 'dart:io';

import 'package:dapple/services/export_error.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ExportFailureKind k(Object e) => classifyExportError(e).kind;

  test('out of space: errno 28, windows disk full, and the usual words', () {
    expect(k(const FileSystemException('write failed', '/x', OSError('No space left on device', 28))), ExportFailureKind.outOfSpace);
    expect(k(const FileSystemException('write failed', 'C:/x', OSError('disk full', 112))), ExportFailureKind.outOfSpace);
    expect(k(Exception('ENOSPC')), ExportFailureKind.outOfSpace);
  });

  test('permission denied', () {
    expect(k(const FileSystemException('open failed', '/x', OSError('Permission denied', 13))), ExportFailureKind.permissionDenied);
    expect(k(PlatformException(code: 'PERMISSION_DENIED')), ExportFailureKind.permissionDenied);
  });

  test('the original is missing or unreadable', () {
    expect(k(const PathNotFoundException('/x', OSError('No such file or directory', 2))), ExportFailureKind.sourceMissing);
    expect(k(Exception('source not found')), ExportFailureKind.sourceMissing);
  });

  test('decode failed or unsupported format', () {
    expect(k(Exception('decode failed: unsupported format')), ExportFailureKind.decodeFailed);
    expect(k(StateError('corrupt header')), ExportFailureKind.decodeFailed);
  });

  test('cancelled, and anything else', () {
    expect(k(Exception('export cancelled')), ExportFailureKind.cancelled);
    expect(k(Exception('boom')), ExportFailureKind.other);
  });

  test('each kind has one short sentence and a hint; the raw text is only in the detail', () {
    final f = classifyExportError(Exception('No space left on device /data/user/0/x'));
    expect(f.reason, '存储空间不足');
    expect(f.hint, isNotEmpty);
    expect(f.reason, isNot(contains('/data')));
    expect(f.detail, contains('/data/user/0/x'));
    for (final e in [Exception('x'), Exception('cancel'), Exception('decode')]) {
      final r = classifyExportError(e);
      expect(r.reason.length, lessThan(30));
      expect(r.hint.length, lessThan(40));
    }
  });
}
