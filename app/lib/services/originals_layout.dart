import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Moves known Dapple state only. User-created files in Documents are left alone.
Future<void> prepareIosOriginals(
  Directory documents,
  Directory support,
  Directory cache,
) async {
  final originals = Directory(p.join(documents.path, 'Originals'));
  await originals.create(recursive: true);
  await support.create(recursive: true);
  final locations = <String, String>{
    'inbox': p.join(originals.path, 'Imported'),
    'previews': p.join(cache.path, 'previews'),
    for (final name in [
      'merged',
      'live',
      'trash',
      'film_swatches.json',
      'detected1.json',
      'library2.json',
    ])
      name: p.join(support.path, name),
  };
  // Renames are on the same iOS data volume. Interrupted moves resume by testing both ends.
  for (final entry in locations.entries) {
    final src = p.join(documents.path, entry.key);
    final type = await FileSystemEntity.type(src, followLinks: false);
    if (type == FileSystemEntityType.notFound ||
        await FileSystemEntity.type(entry.value) !=
            FileSystemEntityType.notFound) {
      continue;
    }
    if (type == FileSystemEntityType.directory) {
      await Directory(src).rename(entry.value);
    } else if (type == FileSystemEntityType.file) {
      await File(src).rename(entry.value);
    }
  }
  final library = File(p.join(support.path, 'library2.json'));
  if (!await library.exists()) return;
  // iOS may also have changed the sandbox UUID during the update.
  String relocate(String path) {
    for (final entry in locations.entries) {
      final marker = '/Documents/${entry.key}/';
      if (!path.contains(marker)) continue;
      final tail = path.substring(path.indexOf(marker) + marker.length);
      final old = p.join(documents.path, entry.key, tail);
      if (File(old).existsSync()) return old;
      return p.join(entry.value, tail);
    }
    for (final dir in [originals, support, cache]) {
      final marker = dir == originals
          ? '/Documents/Originals/'
          : dir == support
          ? '/Library/Application Support/'
          : '/Library/Caches/';
      if (path.contains(marker)) {
        return p.join(
          dir.path,
          path.substring(path.indexOf(marker) + marker.length),
        );
      }
    }
    return path;
  }

  final rows = jsonDecode(await library.readAsString()) as List;
  var changed = false;
  String fix(String path) {
    final result = relocate(path);
    if (result != path) changed = true;
    return result;
  }

  for (final row in rows.cast<Map>()) {
    for (final key in ['path', 'previewPath', 'pairedJpeg', 'liveSrc']) {
      if (row[key] is String) row[key] = fix(row[key] as String);
    }
    final files = row['trash']?['files'] as List?;
    if (files != null) {
      row['trash']['files'] = files.cast<String>().map(fix).toList();
    }
  }
  if (changed) await _save(library, rows);
}

Future<void> _save(File file, List rows) async {
  final tmp = File('${file.path}.originals-tmp');
  await tmp.writeAsString(jsonEncode(rows), flush: true);
  await tmp.rename(file.path);
}

Future<Set<String>> originalsInTrash(File library) async {
  if (!await library.exists()) return {};
  final rows = jsonDecode(await library.readAsString()) as List;
  return {
    for (final row in rows.cast<Map>())
      if (row['trash'] != null)
        ...(row['trash']['files'] as List).cast<String>(),
  };
}

/// The native publisher reuses byte-identical previously published files on retries.
/// Persist every reference before retiring any old source. Interrupted upgrades can run again.
Future<void> relinkAndroidOriginals(
  File library,
  List<Map> migrated,
  Directory legacy,
) async {
  if (migrated.isEmpty) return;
  final byOld = {for (final r in migrated) r['old'] as String: r};
  final rows = await library.exists()
      ? jsonDecode(await library.readAsString()) as List
      : [];
  final keep = <String>{};
  for (final row in rows.cast<Map>()) {
    if (row['trash'] != null) {
      keep.addAll((row['trash']['files'] as List).cast<String>());
      continue;
    }
    final src = byOld[row['path']];
    if (src != null) {
      row['path'] = src['path'];
      row['uri'] = src['uri'];
      row['name'] = src['name'];
    }
    final pair = byOld[row['pairedJpeg']];
    if (pair != null) {
      row['pairedJpeg'] = pair['path'];
      row['pairedJpegUri'] = pair['uri'];
    }
    for (final key in ['previewPath', 'liveSrc']) {
      final target = byOld[row[key]];
      if (target != null) row[key] = target['path'];
    }
  }
  await _save(library, rows);
  for (final entry in byOld.entries) {
    final old = File(entry.key);
    if (keep.contains(old.path) || !p.isWithin(legacy.path, old.path)) continue;
    final dest = File(entry.value['path'] as String);
    if (await old.exists() &&
        await dest.exists() &&
        await old.length() == await dest.length()) {
      await old.delete();
    }
  }
}
