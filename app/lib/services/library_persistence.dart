import 'dart:io';
import 'package:path/path.dart' as p;

/// Ordered library snapshots: cancelling a debounce timer cannot cancel IO that already started.
class LibraryPersistence {
  LibraryPersistence(this.directory, {Future<void> Function(File file, String text)? writer}) : _write = writer ?? _writeFile;
  final String directory;
  final Future<void> Function(File file, String text) _write;
  Future<void> _tail = Future.value();

  /// Completes once every save queued so far has finished (failed or not).
  Future<void> get idle => _tail;

  static Future<void> _writeFile(File file, String text) async { await file.writeAsString(text, flush: true); }

  Future<void> save({required String library, required String excluded}) {
    final next = _tail.then((_) async {
      await _write(File(p.join(directory, 'library_excluded.json')), excluded);
      await _write(File(p.join(directory, 'library2.json')), library);
    });
    _tail = next.catchError((Object _) {});
    return next;
  }
}
