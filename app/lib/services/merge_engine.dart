import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import '../native/dapple_bindings.dart';
import '../native/dapple_session.dart';
import '../native/merge_atomics.dart';
import '../native/merge_atomics.g.dart' as atomic;
import '../model/params.dart' show autoCorrectionParams;

/// Caller-owned, naturally aligned storage shared with the native merge worker.
/// Shared values are accessed only through native atomics, never through Dart pointer loads.
class MergeHandle {
  MergeHandle() : this._(MergeAtomics.instance);

  /// Pure Dart engines do not share these values with native workers.
  MergeHandle.local() : this._(null);

  MergeHandle._(this._atomics)
      : cell = calloc<atomic.DappleProgressCell>(),
        cancel = calloc<ffi.Int32>();
  final ffi.Pointer<atomic.DappleProgressCell> cell;
  final ffi.Pointer<ffi.Int32> cancel;
  final atomic.MergeAtomicBindings? _atomics;
  double _localFraction = 0;
  bool _localCancelled = false;
  bool _disposed = false;
  int _nativeUsers = 0;
  DappleSession? _archiveSession;

  double get fraction => _disposed
      ? 1
      : (_atomics?.dapple_progress_cell_fraction(cell) ?? _localFraction).clamp(0.0, 1.0).toDouble();
  int get stage => _disposed ? 0 : (_atomics?.dapple_progress_cell_stage(cell) ?? 0);
  bool get cancelled => !_disposed && (_atomics == null ? _localCancelled : _atomics.dapple_cancel_flag_load(cancel) != 0);
  bool get disposed => _disposed;

  /// Writes progress from Dart (fake engines, non-native stages).
  void report(double f) {
    if (_disposed) return;
    if (_atomics case final bindings?) {
      bindings.dapple_progress_cell_set_fraction(cell, f);
    } else {
      _localFraction = f;
    }
  }

  void requestCancel() {
    if (_disposed) return;
    if (_atomics case final bindings?) {
      bindings.dapple_cancel_flag_store(cancel, 1);
    } else {
      _localCancelled = true;
    }
    _archiveSession?.cancel();
  }

  bool _retainNative() {
    if (_disposed || _atomics == null) return false;
    ++_nativeUsers;
    return true;
  }

  void _releaseNative() {
    --_nativeUsers;
    if (_disposed && _nativeUsers == 0) _free();
  }

  void _free() {
    calloc.free(cell);
    calloc.free(cancel);
  }

  /// Stops Dart access immediately; an in-flight native call retains the storage until it returns.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_nativeUsers == 0) _free();
  }
}

class MergeRequest {
  MergeRequest({
    required this.kind,
    required this.paths,
    required this.handle,
    this.options = const {},
    this.previewJpeg,
    this.dngOut,
    this.keepSession = false,
    this.previewEdge = 1024,
    this.autoPreview = false,
    this.autoStrength = .6,
  });

  /// "hdr" | "pano" | "focus"
  final String kind;
  final List<String> paths;
  final Map<String, dynamic> options;
  final MergeHandle handle;

  /// When set, the merged image is rendered (engine auto correction) into this JPEG.
  final String? previewJpeg;
  final int previewEdge;
  final bool autoPreview;
  final double autoStrength;

  /// When set, the merged linear image is archived here as a linear DNG (the result becomes a normal photo).
  final String? dngOut;
  final bool keepSession;

  /// Consumes the worker's sole handle, including on archive failure or cancellation.
  Future<MergeOutcome> finishOwned(DappleSession session, Map<String, dynamic>? report) async {
    var transferred = false;
    try {
      if (handle.cancelled) return MergeOutcome.fail('cancelled', cancelled: true);
      if (dngOut != null) {
        handle._archiveSession = session;
        try {
          await session.archiveLinear(dngOut!);
        } finally {
          if (identical(handle._archiveSession, session)) handle._archiveSession = null;
        }
      }
      if (handle.cancelled) return MergeOutcome.fail('cancelled', cancelled: true);
      if (!keepSession) return MergeOutcome.ok(report);
      final result = MergeOutcome.ok(report, session: session);
      transferred = true;
      return result;
    } on DappleException catch (error) {
      return MergeOutcome.fail(error.message, cancelled: handle.cancelled);
    } finally {
      if (!transferred) await session.close();
    }
  }
}

class MergeOutcome {
  MergeOutcome.ok(this.report, {this._session})
      : ok = true,
        cancelled = false,
        error = null;
  MergeOutcome.fail(this.error, {this.cancelled = false})
      : ok = false,
        report = null;
  DappleSession? _session;
  DappleSession? takeSession() {
    final owned = _session;
    _session = null;
    return owned;
  }
  Future<void> discard() async { await takeSession()?.close(); }

  final bool ok;
  final bool cancelled;
  final String? error;
  final Map<String, dynamic>? report;
}

/// The engine calls the HDR / panorama / Motion Photo tools need. Tests substitute a fake.
abstract class MergeEngine {
  bool get available;
  Future<MergeOutcome> merge(MergeRequest r);

  /// dapple_detect_sequences_json over [paths]; null on failure or cancel.
  Future<Map<String, dynamic>?> detect(List<String> paths, MergeHandle handle, {Map<String, dynamic> options});

  /// dapple_motion_photo_write: JPEG still + already trimmed MP4 -> out. Returns the info JSON.
  Future<Map<String, dynamic>> writeMotionPhoto(
      {required String jpeg, required String mp4, required String out, required double coverSec});

  /// dapple_motion_photo_from_video: stream-copy cutter fallback.
  Future<Map<String, dynamic>> motionFromVideo(
      {required String video,
      required String jpeg,
      required String out,
      required double start,
      required double duration,
      required double cover,
      required bool keepAudio});
}

class MergeException implements Exception {
  MergeException(this.message);
  final String message;
  @override
  String toString() => message;
}

DappleBindings _b() {
  final b = DappleBindings.instanceOrNull;
  if (b == null) throw MergeException('原生库 libdapple 未加载');
  return b;
}

String _err(DappleBindings b) => b.lastError().toDartString();

String? _take(DappleBindings b, ffi.Pointer<Utf8> p) {
  if (p == ffi.nullptr) return null;
  final s = p.toDartString();
  b.freeString(p);
  return s;
}

/// Allocates a `const char* const*` array; free with [_freeStrings].
ffi.Pointer<ffi.Pointer<Utf8>> _strings(List<String> l) {
  final arr = calloc<ffi.Pointer<Utf8>>(l.isEmpty ? 1 : l.length);
  for (var i = 0; i < l.length; i++) {
    arr[i] = l[i].toNativeUtf8();
  }
  return arr;
}

void _freeStrings(ffi.Pointer<ffi.Pointer<Utf8>> arr, int n) {
  for (var i = 0; i < n; i++) {
    malloc.free(arr[i]);
  }
  calloc.free(arr);
}

class NativeMergeEngine implements MergeEngine {
  const NativeMergeEngine();

  @override
  bool get available {
    final b = DappleBindings.instanceOrNull;
    return b != null && MergeAtomics.instance != null && b.sessionOpenMerged != null && (b.mergeAvailable?.call() ?? 0) != 0;
  }

  @override
  Future<MergeOutcome> merge(MergeRequest r) async {
    if (!r.handle._retainNative()) return MergeOutcome.fail('原生合成进度不可用或句柄已释放');
    try {
      final reply = await _mergeStatic(r.kind, r.paths, jsonEncode(r.options),
          r.handle.cell.address, r.handle.cancel.address, r.previewJpeg,
          r.previewEdge, r.autoPreview, r.autoStrength, r.keepSession || r.dngOut != null);
      if (reply.address == 0) return reply.outcome;
      final session = DappleSession.adoptMerged(reply.address);
      return await r.finishOwned(session, reply.outcome.report);
    } finally {
      r.handle._releaseNative();
    }
  }

  static Future<({MergeOutcome outcome, int address})> _mergeStatic(String kind, List<String> paths, String options, int cellAddr,
          int cancelAddr, String? previewJpeg, int previewEdge, bool autoPreview, double autoStrength, bool keepSession) =>
      Isolate.run(() {
        final b = _b();
        final open = b.sessionOpenMerged;
        if (open == null) return (outcome: MergeOutcome.fail('此版本的引擎不含合成功能'), address: 0);
        final arr = _strings(paths);
        final ck = kind.toNativeUtf8();
        final oj = options.toNativeUtf8();
        final rep = calloc<ffi.Pointer<Utf8>>();
        try {
          final s = open(arr, paths.length, ck, oj, b.progressToCell ?? ffi.nullptr, ffi.Pointer.fromAddress(cellAddr),
              ffi.Pointer.fromAddress(cancelAddr), rep);
          var transferred = false;
          try {
            final report = _take(b, rep.value);
            if (s == ffi.nullptr) {
              final e = _err(b);
              return (outcome: MergeOutcome.fail(e, cancelled: e == 'cancelled'), address: 0);
            }
            if (previewJpeg != null) {
              Map<String, dynamic> corr = {};
              // Preview correction is opt-in for every merge kind, matching the new photo's initial auto state.
              if (autoPreview) {
                final aj = _take(b, b.sessionAutoJson(s, autoStrength.clamp(0.0, 1.0)));
                if (aj != null) {
                  final m = jsonDecode(aj);
                  if (m is Map && m['correction'] is Map) corr = autoCorrectionParams((m['correction'] as Map).cast<String, dynamic>());
                }
              }
              final pj = jsonEncode(corr).toNativeUtf8();
              final lp = ''.toNativeUtf8();
              final op = previewJpeg.toNativeUtf8();
              try {
                if (b.sessionExportJpeg(s, pj, lp, previewEdge, 88, op) != dappleOk) return (outcome: MergeOutcome.fail(_err(b)), address: 0);
              } finally {
                malloc.free(pj);
                malloc.free(lp);
                malloc.free(op);
              }
            }
            Map<String, dynamic>? rm;
            if (report != null) {
              final d = jsonDecode(report);
              if (d is Map) rm = d.cast<String, dynamic>();
            }
            final reply = (outcome: MergeOutcome.ok(rm), address: keepSession ? s.address : 0);
            transferred = keepSession;
            return reply;
          } finally {
            if (!transferred && s != ffi.nullptr) b.sessionClose(s);
          }
        } finally {
          _freeStrings(arr, paths.length);
          malloc.free(ck);
          malloc.free(oj);
          calloc.free(rep);
        }
      });

  @override
  Future<Map<String, dynamic>?> detect(List<String> paths, MergeHandle handle,
          {Map<String, dynamic> options = const {}}) async {
    if (!handle._retainNative()) return null;
    try {
      return await _detectStatic(paths, jsonEncode(options), handle.cell.address, handle.cancel.address);
    } finally {
      handle._releaseNative();
    }
  }

  static Future<Map<String, dynamic>?> _detectStatic(List<String> paths, String options, int cellAddr, int cancelAddr) =>
      Isolate.run(() {
        final b = _b();
        final f = b.detectSequences;
        if (f == null) return null;
        final arr = _strings(paths);
        final oj = options.toNativeUtf8();
        try {
          final p = f(arr, paths.length, oj, b.progressToCell ?? ffi.nullptr, ffi.Pointer.fromAddress(cellAddr),
              ffi.Pointer.fromAddress(cancelAddr));
          final s = _take(b, p);
          if (s == null) return null;
          final d = jsonDecode(s);
          return d is Map ? d.cast<String, dynamic>() : null;
        } finally {
          _freeStrings(arr, paths.length);
          malloc.free(oj);
        }
      });

  @override
  Future<Map<String, dynamic>> writeMotionPhoto(
          {required String jpeg, required String mp4, required String out, required double coverSec}) =>
      Isolate.run(() {
        final b = _b();
        final f = b.motionPhotoWrite;
        if (f == null) throw MergeException('此版本的引擎不含动态照片功能');
        final j = jpeg.toNativeUtf8(), m = mp4.toNativeUtf8(), o = out.toNativeUtf8();
        final info = calloc<ffi.Pointer<Utf8>>();
        try {
          final rc = f(j, m, o, coverSec, info);
          final s = _take(b, info.value);
          if (rc != dappleOk) throw MergeException(_err(b));
          return s == null ? <String, dynamic>{} : (jsonDecode(s) as Map).cast<String, dynamic>();
        } finally {
          malloc.free(j);
          malloc.free(m);
          malloc.free(o);
          calloc.free(info);
        }
      });

  @override
  Future<Map<String, dynamic>> motionFromVideo(
          {required String video,
          required String jpeg,
          required String out,
          required double start,
          required double duration,
          required double cover,
          required bool keepAudio}) =>
      Isolate.run(() {
        final b = _b();
        final f = b.motionPhotoFromVideo;
        if (f == null) throw MergeException('此版本的引擎不含动态照片功能');
        final v = video.toNativeUtf8(), j = jpeg.toNativeUtf8(), o = out.toNativeUtf8();
        final opt =
            jsonEncode({'start': start, 'duration': duration, 'coverTime': cover, 'keepAudio': keepAudio}).toNativeUtf8();
        final info = calloc<ffi.Pointer<Utf8>>();
        try {
          final rc = f(v, j, o, opt, info);
          final s = _take(b, info.value);
          if (rc != dappleOk) throw MergeException(_err(b));
          return s == null ? <String, dynamic>{} : (jsonDecode(s) as Map).cast<String, dynamic>();
        } finally {
          malloc.free(v);
          malloc.free(j);
          malloc.free(o);
          malloc.free(opt);
          calloc.free(info);
        }
      });
}
