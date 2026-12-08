// What went wrong with one photo's export, in words a person can act on (publish.md, C14). The classifier looks at the exception's type
// and, failing that, its text; the raw text is kept as [ExportFailure.detail] for an expanded line, never as the headline.
import 'dart:io';

import 'package:flutter/services.dart';

enum ExportFailureKind { outOfSpace, sourceMissing, permissionDenied, decodeFailed, cancelled, other }

class ExportFailure {
  const ExportFailure(this.kind, this.reason, this.hint, this.detail);
  final ExportFailureKind kind;

  /// One short sentence: what happened to this photo.
  final String reason;

  /// One short sentence: what to do about it.
  final String hint;

  /// The original exception text (shown only when the user opens the details).
  final String detail;
}

/// The album refused or silently dropped the photo (the save reported 0 photos written).
const galleryNotSaved = ExportFailure(ExportFailureKind.other, '没能存入相册', '再试一次；仍然失败就移除这张后继续', 'saveToGallery saved 0');

ExportFailure classifyExportError(Object e) {
  final raw = e.toString();
  final text = raw.toLowerCase();
  final code = e is PlatformException ? e.code.toLowerCase() : '';
  int? os;
  if (e is FileSystemException) os = e.osError?.errorCode;

  ExportFailure make(ExportFailureKind k, String reason, String hint) => ExportFailure(k, reason, hint, raw);

  if (text.contains('cancel') || code.contains('cancel')) {
    return make(ExportFailureKind.cancelled, '导出被取消了', '再点重试即可');
  }
  // ENOSPC 28 (posix), ERROR_DISK_FULL 112 / ERROR_HANDLE_DISK_FULL 39 (windows)
  if (os == 28 || os == 112 || os == 39 || text.contains('no space') || text.contains('enospc') || text.contains('disk full') || text.contains('not enough space') || text.contains('storage full')) {
    return make(ExportFailureKind.outOfSpace, '存储空间不足', '清出一些空间后重试');
  }
  // EACCES 13 / EPERM 1, windows access denied 5
  if (os == 13 || os == 1 || os == 5 || code.contains('permission') || code.contains('denied') || text.contains('permission') || text.contains('access denied') || text.contains('eacces')) {
    return make(ExportFailureKind.permissionDenied, '没有权限写入或读取文件', '在系统设置里允许 Dapple 访问照片后重试');
  }
  // ENOENT 2, windows file/path not found 2 / 3
  if (os == 2 || os == 3 || e is PathNotFoundException || text.contains('no such file') || text.contains('not found') || text.contains('does not exist') || text.contains('enoent') || text.contains('missing')) {
    return make(ExportFailureKind.sourceMissing, '找不到这张照片的原片', '原片可能已被移动或删除；移除这张后继续');
  }
  if (text.contains('decode') || text.contains('unsupported') || text.contains('corrupt') || text.contains('invalid image') || text.contains('format') || code.contains('decode')) {
    return make(ExportFailureKind.decodeFailed, '这张照片读不出来（文件损坏或格式不支持）', '换一张，或移除这张后继续');
  }
  return make(ExportFailureKind.other, '导出没有成功', '再试一次；仍然失败就移除这张后继续');
}
