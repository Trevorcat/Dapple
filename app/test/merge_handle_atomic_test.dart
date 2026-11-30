import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:dapple/native/merge_atomics.dart';
import 'package:dapple/native/merge_atomics.g.dart' as atomic;
import 'package:dapple/services/merge_engine.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _writeProgress((int, int, SendPort, SendPort) args) async {
  final (cellAddress, cancelAddress, ready, done) = args;
  final bindings = MergeAtomics.instance!;
  final cell = ffi.Pointer<atomic.DappleProgressCell>.fromAddress(cellAddress);
  final cancel = ffi.Pointer<ffi.Int32>.fromAddress(cancelAddress);
  final start = ReceivePort();
  bindings.dapple_progress_cell_set_fraction(cell, .5);
  ready.send(start.sendPort);
  await start.first;
  start.close();
  for (var i = 0; i < 200000; ++i) {
    bindings.dapple_progress_cell_set_fraction(cell, (i % 101) / 100);
  }
  bindings.dapple_progress_cell_set_fraction(cell, 1);
  bindings.dapple_cancel_flag_store(cancel, 1);
  done.send(null);
}

void main() {
  test(
    'pure Dart handles retain progress, cancellation and disposed behavior',
    () {
      final handle = MergeHandle.local();
      expect(handle.fraction, 0);
      expect(handle.stage, 0);
      expect(handle.cancelled, isFalse);
      handle.report(.5);
      expect(handle.fraction, .5);
      handle.report(2);
      expect(handle.fraction, 1);
      handle.report(-1);
      expect(handle.fraction, 0);
      handle.requestCancel();
      expect(handle.cancelled, isTrue);
      handle.dispose();
      handle.dispose();
      handle.report(.2);
      handle.requestCancel();
      expect(handle.disposed, isTrue);
      expect(handle.fraction, 1);
      expect(handle.stage, 0);
      expect(handle.cancelled, isFalse);
    },
  );

  test('default handles work even when no native library is installed', () {
    final handle = MergeHandle();
    addTearDown(handle.dispose);
    handle.report(.25);
    expect(handle.fraction, .25);
    handle.requestCancel();
    expect(handle.cancelled, isTrue);
  });

  test('missing atomic exports do not create an unsafe binding', () {
    expect(MergeAtomics.fromLibrary(ffi.DynamicLibrary.executable()), isNull);
  });

  test('local and disposed handles cannot enter native workers', () async {
    const engine = NativeMergeEngine();
    final local = MergeHandle.local();
    addTearDown(local.dispose);
    expect(
      (await engine.merge(
        MergeRequest(kind: 'hdr', paths: const ['a', 'b'], handle: local),
      )).ok,
      isFalse,
    );
    expect(await engine.detect(const ['a'], local), isNull);
    final disposed = MergeHandle()..dispose();
    expect(
      (await engine.merge(
        MergeRequest(kind: 'hdr', paths: const ['a', 'b'], handle: disposed),
      )).ok,
      isFalse,
    );
    expect(await engine.detect(const ['a'], disposed), isNull);
  });

  final libraryPath = Platform.environment['DAPPLE_LIB'];
  final haveLibrary = libraryPath != null && File(libraryPath).existsSync();
  test(
    'native progress and cancellation cross an isolate through accessors',
    () async {
      expect(
        MergeAtomics.instance,
        isNotNull,
        reason: 'DAPPLE_LIB must export all five atomic functions',
      );
      final handle = MergeHandle();
      final ready = ReceivePort();
      final done = ReceivePort();
      final exited = ReceivePort();
      Timer? poll;
      Isolate? worker;
      var valid = true;
      try {
        worker = await Isolate.spawn(_writeProgress, (
          handle.cell.address,
          handle.cancel.address,
          ready.sendPort,
          done.sendPort,
        ), onExit: exited.sendPort);
        final start =
            await ready.first.timeout(const Duration(seconds: 10)) as SendPort;
        expect(handle.fraction, .5);
        poll = Timer.periodic(const Duration(milliseconds: 1), (_) {
          final fraction = handle.fraction;
          valid = valid && fraction.isFinite && fraction >= 0 && fraction <= 1;
        });
        start.send(null);
        await done.first.timeout(const Duration(seconds: 10));
        expect(valid, isTrue);
        expect(handle.fraction, 1);
        expect(handle.cancelled, isTrue);
      } finally {
        poll?.cancel();
        worker?.kill(priority: Isolate.immediate);
        if (worker != null) {
          await exited.first.timeout(const Duration(seconds: 10));
        }
        ready.close();
        done.close();
        exited.close();
        handle.dispose();
      }
    },
    skip: !haveLibrary
        ? 'Set DAPPLE_LIB to a host build of the engine.'
        : false,
  );

  test(
    'disposing an active native handle defers freeing until detection returns',
    () async {
      expect(MergeAtomics.instance, isNotNull);
      final handle = MergeHandle();
      final pending = const NativeMergeEngine().detect(
        List.generate(32, (i) => '__dapple_merge_sync_missing_$i.raw'),
        handle,
        options: const {'verifyContent': false},
      );
      handle.dispose();
      expect(handle.disposed, isTrue);
      expect(handle.fraction, 1);
      await pending.timeout(const Duration(seconds: 10));
      handle.dispose();
    },
    skip: !haveLibrary
        ? 'Set DAPPLE_LIB to a host build of the engine.'
        : false,
  );
}
