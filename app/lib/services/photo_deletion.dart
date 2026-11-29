import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../models.dart';

class AlbumDeleteItem {
  AlbumDeleteItem({required this.id, this.uri, this.path, this.mediaId});
  factory AlbumDeleteItem.fromPhoto(Photo photo) => AlbumDeleteItem(
    id: photo.id, uri: photo.uri, path: photo.path,
    mediaId: RegExp(r'^ms:(\d+)$').firstMatch(photo.id)?.group(1),
  );
  final String id;
  final String? uri, path, mediaId;
  Map<String, Object?> toMap() => {'id': id, 'uri': uri, 'path': path, 'mediaId': mediaId};
}

class PhotoDeletionResult {
  PhotoDeletionResult({Set<String>? deleted, Set<String>? cancelled, Map<String, String>? failed, Map<String, String>? warnings})
      : deleted = deleted ?? {}, cancelled = cancelled ?? {}, failed = failed ?? {}, warnings = warnings ?? {};
  final Set<String> deleted, cancelled;
  final Map<String, String> failed, warnings;
}

abstract class AlbumDeletionBackend {
  bool get available;
  Future<PhotoDeletionResult> deleteItems(List<AlbumDeleteItem> items);
}

class ChannelAlbumDeletion extends AlbumDeletionBackend {
  static const _channel = MethodChannel('dapple/delete');
  @override bool get available => Platform.isAndroid;
  @override Future<PhotoDeletionResult> deleteItems(List<AlbumDeleteItem> items) async {
    if (items.isEmpty) return PhotoDeletionResult();
    final response = await _channel.invokeMapMethod<String, dynamic>('deleteMedia', {'items': items.map((e) => e.toMap()).toList()});
    return PhotoDeletionResult(
      deleted: (response?['deleted'] as List? ?? []).cast<String>().toSet(),
      cancelled: (response?['cancelled'] as List? ?? []).cast<String>().toSet(),
      failed: (response?['failed'] as Map? ?? {}).cast<String, String>(),
    );
  }
}

/// Only app-owned paths may be removed directly. MediaStore originals always go through system consent.
Future<Map<String, String>> deleteManagedPhotoFiles(Iterable<String?> paths, {required List<String> roots, Set<String> keep = const {}}) async {
  final warnings = <String, String>{};
  final normalizedRoots = <String>[];
  for (final root in roots) {
    try { normalizedRoots.add(await Directory(root).resolveSymbolicLinks()); } catch (_) { /* Missing roots own no existing files. */ }
  }
  final retained = keep.map((e) => p.normalize(p.absolute(e))).toSet();
  for (final path in keep) {
    try { retained.add(p.normalize(await File(path).resolveSymbolicLinks())); } catch (_) { /* Keep the literal identity when unavailable. */ }
  }
  for (final path in paths.whereType<String>().toSet()) {
    final candidate = p.normalize(p.absolute(path));
    if (retained.contains(candidate) || !normalizedRoots.any((root) => p.isWithin(root, candidate))) continue;
    try {
      final file = File(path);
      if (!await file.exists()) continue;
      final resolved = await file.resolveSymbolicLinks();
      if (!normalizedRoots.any((root) => p.isWithin(root, resolved))) continue;
      if (retained.contains(p.normalize(resolved))) continue;
      await file.delete();
    } catch (_) { warnings[path] = '本地副本未能清理'; }
  }
  return warnings;
}
