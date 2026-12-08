part of 'app_state.dart';

enum LibraryFilter {
  favourite('收藏'),
  edited('已编辑'),
  unedited('未编辑'),
  exported('已导出'),
  raw('RAW'),
  jpeg('JPEG/HEIF'),
  motion('实况/视频'),
  composite('合成'),
  flagged('需检查');

  const LibraryFilter(this.label);
  final String label;

  /// The filters that have a chip of their own on the row (C6: 全部、收藏、已编辑、RAW and the camera chip make the five); the others
  /// live in the "更多筛选" sheet and show on the row only while they are on.
  bool get resident => this == favourite || this == edited || this == raw;
  static final _jpeg = RegExp(r'\.(jpe?g|heic|heif)$', caseSensitive: false);
  bool matches(Photo ph) => switch (this) {
    favourite => ph.favourite,
    edited => ph.edit.isAdjusted,
    unedited => !ph.edit.isAdjusted,
    exported => ph.exported,
    raw => ph.isRaw,
    jpeg => _jpeg.hasMatch(ph.name),
    motion => ph.kind == PhotoKind.live || ph.kind == PhotoKind.video,
    composite => const {
      PhotoKind.hdr,
      PhotoKind.pano,
      PhotoKind.bracket,
      PhotoKind.frame,
    }.contains(ph.kind),
    flagged => ph.flag,
  };
}

class _TrashRecord {
  _TrashRecord(this.photo, this.time, this.folder, this.files, this.phase);
  final Photo photo;
  final DateTime time;
  final String? folder;
  final List<String> files;
  String phase;
  Map<String, dynamic> toJson() => {
    'time': time.millisecondsSinceEpoch,
    'folder': folder,
    'files': files,
    'phase': phase,
  };
  factory _TrashRecord.fromJson(Photo ph, Map<String, dynamic> j) =>
      _TrashRecord(
        ph,
        DateTime.fromMillisecondsSinceEpoch(j['time'] as int),
        j['folder'] as String?,
        (j['files'] as List).cast<String>(),
        j['phase'] as String,
      );
}

extension LibraryActions on AppState {
  bool matchesLibraryFilters(Photo ph) =>
      (cameraFilter == null || ph.camera == cameraFilter) &&
      filters.every((f) => f.matches(ph));
  bool get filtered => filters.isNotEmpty || cameraFilter != null;
  void selectFilter(LibraryFilter? value) {
    if (value == null) {
      filters.clear();
      cameraFilter = null;
    } else if (!filters.remove(value)) {
      if (value == LibraryFilter.edited) filters.remove(LibraryFilter.unedited);
      if (value == LibraryFilter.unedited) filters.remove(LibraryFilter.edited);
      filters.add(value);
    }
    _filtersChanged();
  }

  void selectCamera(String? value) {
    cameraFilter = value;
    _filtersChanged();
  }

  void _filtersChanged() {
    _selected.removeWhere(
      (id) => _photos[id] == null || !matchesLibraryFilters(_photos[id]!),
    );
    if (!isDemo) {
      unawaited(
        _prefs.setStringList(
          'libraryFilters',
          filters.map((f) => f.name).toList(),
        ),
      );
      if (cameraFilter == null) {
        unawaited(_prefs.remove('libraryCamera'));
      } else {
        unawaited(_prefs.setString('libraryCamera', cameraFilter!));
      }
    }
    changed(save: false);
  }

  /// Everything deleted through Dapple, newest first: the copies Dapple holds (restored here, kept 30 days) and, since C4, the
  /// system-album originals too ([isAlbumOriginal]: restored through the system, which keeps them by its own rules).
  List<Photo> get recentlyDeleted => [
    for (final t
        in _trash.values.toList()..sort((a, b) => b.time.compareTo(a.time)))
      t.photo,
  ];

  /// A deleted photo that is an original in the system album (it sits in the system's own "最近删除"; restoring goes through a system
  /// confirmation, permanent deletion is left to the system).
  bool isAlbumOriginal(Photo ph) => ph.uri != null;
  Future<bool> favouritePhotos(List<Photo> selection) async {
    final rows = selection
        .where((ph) => identical(ph, _photos[ph.id]))
        .toList();
    if (rows.isEmpty || _libraryBusy) return false;
    _libraryBusy = true;
    try {
      final on = rows.any((ph) => !ph.favourite);
      final gallery = rows
          .where((ph) => ph.uri?.startsWith('content://media/') == true)
          .toList();
      if (gallery.isNotEmpty && !isDemo) {
        final status = await MediaBridge.libraryRequest(
          'favourite',
          gallery,
          on,
        );
        if (status == 'cancelled') return false;
        // API 29 has no system favourite flag. The library still keeps its own heart.
      }
      for (final ph in rows) {
        ph.favourite = on;
      }
      _selected.removeWhere((id) => !matchesLibraryFilters(_photos[id]!));
      await _persistLibraryNow();
      changed(save: false);
      return true;
    } catch (e) {
      debugPrint('favourite: $e');
      showToast('收藏未更改，请重试');
      return false;
    } finally {
      _libraryBusy = false;
    }
  }

  bool _ownsPath(String path) {
    final value = p.normalize(path);
    return p.isAbsolute(value) &&
        [
          inbox.path,
          merged.path,
          liveDir.path,
          ?receiver.state.root,
          if (Platform.isAndroid)
            p.join(_docs.parent.path, 'files', 'ftp_inbox'),
        ].any((root) => p.isWithin(p.normalize(root), value));
  }

  Directory get _trashDir => Directory(p.join(_docs.path, 'trash'));
  Directory _bucket(_TrashRecord t) {
    final name = t.folder!;
    if (!RegExp(r'^photo_[A-Za-z0-9_-]+$').hasMatch(name)) {
      throw const FormatException('Invalid trash directory');
    }
    return Directory(p.join(_trashDir.path, name));
  }

  void _moveFiles(_TrashRecord t, {required bool restoring}) {
    if (t.folder == null) return;
    final dir = _bucket(t);
    final transfers = <(File, File)>[];
    for (var i = 0; i < t.files.length; i++) {
      final original = File(t.files[i]);
      if (!_ownsPath(original.path)) {
        throw const FormatException('Unowned file');
      }
      final stored = File(p.join(dir.path, '$i'));
      final (from, to) = restoring ? (stored, original) : (original, stored);
      if (to.existsSync()) {
        if (from.existsSync()) {
          throw const FileSystemException(
            'A file already occupies the destination',
          );
        }
      } else if (from.existsSync()) {
        transfers.add((from, to));
      } else {
        throw const FileSystemException('Missing file');
      }
    }
    for (final (from, to) in transfers) {
      to.parent.createSync(recursive: true);
      from.renameSync(to.path);
    }
  }

  void _hide(_TrashRecord t) {
    _photos.remove(t.photo.id);
    _selected.remove(t.photo.id);
    _held.remove(t.photo.id);
    _queue.remove(t.photo.id);
    _trash[t.photo.id] = t;
  }

  void _show(_TrashRecord t) {
    _trash.remove(t.photo.id);
    _photos[t.photo.id] = t.photo;
    unawaited(_persistLibraryNow());
    if (t.folder != null && _bucket(t).existsSync()) _bucket(t).deleteSync();
    if (!isDemo && t.photo.status == PhotoStatus.pending) _enqueue(t.photo.id);
  }

  Future<bool> trashPhotos(List<Photo> list) async {
    if (_libraryBusy || list.isEmpty) return false;
    final rows = list.where((ph) => identical(ph, _photos[ph.id])).toList();
    if (rows.isEmpty) return false;
    if (rows.any(
      (ph) =>
          ph.status == PhotoStatus.developing ||
          ph.status == PhotoStatus.arriving,
    )) {
      showToast('照片正在处理，完成后再删除');
      return false;
    }
    final gallery = rows.where((ph) => ph.uri != null).toList();
    final removed = <Photo>[];
    var failed = false;
    _libraryBusy = true;
    _libraryRevision++;
    try {
      if (gallery.isNotEmpty) {
        final result = isDemo
            ? 'ok'
            : await MediaBridge.libraryRequest('trash', gallery, true);
        if (result != 'ok') {
          if (result == 'unsupported') showToast('此系统不支持可恢复删除，请在系统相册中操作');
          return false;
        }
        for (final ph in gallery) {
          _hide(_TrashRecord(ph, now, null, [], 'trashed'));
          removed.add(ph);
        }
        await _persistLibraryNow();
      }
      for (final ph in rows.where((ph) => ph.uri == null)) {
        final files = <String>{
          if (ph.path != null) ph.path!,
          if (ph.pairedJpeg != null) ph.pairedJpeg!,
        }.toList();
        String? folder;
        if (!isDemo) {
          if (files.isEmpty ||
              files.any((f) => !_ownsPath(f) || !File(f).existsSync())) {
            failed = true;
            continue;
          }
          _trashDir.createSync(recursive: true);
          folder = p.basename(_trashDir.createTempSync('photo_').path);
        }
        final t = _TrashRecord(ph, now, folder, files, 'moving');
        _hide(t);
        await _persistLibraryNow(); // journal both members of a RAW pair before the first rename
        _moveFiles(t, restoring: false);
        t.phase = 'trashed';
        await _persistLibraryNow();
        removed.add(ph);
      }
    } catch (e) {
      failed = true;
      debugPrint('trash: $e');
    } finally {
      _libraryBusy = false;
    }
    if (selectMode && removed.isNotEmpty) exitSelect();
    if (removed.isEmpty) {
      showToast('未能移到最近删除，请检查文件后重试');
      return false;
    }
    showToast(
      '已移到最近删除 · ${removed.length} 张${failed ? '，部分文件未移动' : ''}',
      actionLabel: '撤销',
      onAction: () => unawaited(restorePhotos(removed)),
    );
    return !failed;
  }

  Future<void> restorePhotos(List<Photo> rows) async {
    if (_libraryBusy) return;
    _libraryBusy = true;
    _libraryRevision++;
    try {
      final records = [for (final ph in rows) ?_trash[ph.id]];
      final gallery = records
          .where((t) => t.photo.uri != null)
          .map((t) => t.photo)
          .toList();
      if (gallery.isNotEmpty &&
          !isDemo &&
          await MediaBridge.libraryRequest('trash', gallery, false) != 'ok') {
        // the system did not restore them (declined, or this system cannot restore from here): say where they can be restored
        showToast('没有恢复，请在系统相册的「最近删除」里恢复');
        return;
      }
      for (final t in records) {
        if (t.photo.uri == null) {
          t.phase = 'restoring';
          await _persistLibraryNow();
          _moveFiles(t, restoring: true);
        }
        _show(t);
      }
      showToast('已恢复 ${records.length} 张照片');
    } catch (e) {
      debugPrint('restore: $e');
      showToast('恢复未完成，请检查原位置是否有同名文件');
    } finally {
      _libraryBusy = false;
    }
  }

  void _forget(Photo ph) {
    _undo.remove(ph.id);
    _previewSig.remove(ph.id);
    _previewRetried.remove(ph.id);
    _held.remove(ph.id);
    _selected.remove(ph.id);
    _queue.remove(ph.id);
    if (!isDemo) {
      final preview = ph.previewPath;
      if (preview != null && p.isWithin(previews.path, p.normalize(preview))) {
        _tryDelete(preview);
      }
      final keys = ph.aiCacheKeys.union(_editKeys(ph));
      for (final key in keys) {
        if (RegExp(r'^[0-9a-f]{16}$').hasMatch(key) &&
            ![..._photos.values, ..._trash.values.map((t) => t.photo)].any(
              (other) =>
                  other.id != ph.id &&
                  (other.aiCacheKeys.contains(key) ||
                      _editKeys(other).contains(key)),
            )) {
          final dir = Directory(p.join(_cache.path, 'ai_masks', key));
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        }
      }
      unawaited(sessions.close(ph.id));
    }
  }

  void rememberAiPlanes(String id, Iterable<String> planes) {
    final ph = photoById(id);
    if (ph == null) return;
    final keys = planes
        .map((s) => RegExp(r'^ai:([0-9a-f]{16}):').firstMatch(s)?[1])
        .whereType<String>()
        .toSet();
    if (keys.difference(ph.aiCacheKeys).isEmpty) return;
    ph.aiCacheKeys = {...ph.aiCacheKeys, ...keys};
    _saveSoon();
  }

  Set<String> _editKeys(Photo ph) =>
      RegExp(r'ai:([0-9a-f]{16}):')
          .allMatches(jsonEncode(ph.edit.toJson()))
          .map((m) => m[1]!)
          .toSet();
  void _purge(_TrashRecord t) {
    t.phase = 'purging';
    unawaited(_persistLibraryNow());
    if (t.folder != null) {
      final dir = _bucket(t);
      for (var i = 0; i < t.files.length; i++) {
        final f = File(p.join(dir.path, '$i'));
        if (f.existsSync()) f.deleteSync();
      }
      if (dir.existsSync()) dir.deleteSync();
    }
    _forget(t.photo);
    _trash.remove(t.photo.id);
    unawaited(_persistLibraryNow());
  }

  void permanentlyDelete(Photo ph) {
    final t = _trash[ph.id];
    if (_libraryBusy || t == null || ph.uri != null || t.phase != 'trashed') {
      return;
    }
    try {
      _purge(t);
      showToast('已永久删除');
    } catch (e) {
      debugPrint('purge: $e');
      showToast('未能清理文件，请重试');
    }
  }

  Future<void> recoverLibraryTrash({DateTime? at}) async {
    for (final t in _trash.values.toList()) {
      if (t.photo.uri != null) continue;
      try {
        if (t.phase == 'restoring') {
          _moveFiles(t, restoring: true);
          _show(t);
          continue;
        }
        if (t.phase == 'moving') {
          _moveFiles(t, restoring: false);
          t.phase = 'trashed';
          await _persistLibraryNow();
        }
        if (t.phase == 'purging' ||
            (at ?? now).difference(t.time) >= const Duration(days: 30)) {
          _purge(t);
        }
      } catch (e) {
        debugPrint('trash recovery: $e');
      }
    }
  }

  Future<void> reconcileGallery() async {
    if (_libraryBusy || mediaAccess != MediaAccess.full) return;
    final revision = _libraryRevision;
    final known = [
      ..._photos.values,
      ..._trash.values.map((t) => t.photo),
    ].where((ph) => ph.uri?.startsWith('content://media/') == true).toList();
    if (known.isEmpty) return;
    final states = await MediaBridge.libraryStates(known);
    if (_libraryBusy ||
        revision != _libraryRevision ||
        mediaAccess != MediaAccess.full) {
      return;
    }
    var dirty = false;
    for (final ph in known) {
      final state = states[ph.uri];
      final t = _trash[ph.id];
      if (state == 'active' && t != null) {
        _show(t);
        dirty = true;
      }
      if (state == 'trashed' && t == null) {
        _hide(_TrashRecord(ph, now, null, [], 'trashed'));
        dirty = true;
      }
      if (state == 'gone' && sessions.current != ph.id) {
        _forget(ph);
        _photos.remove(ph.id);
        _trash.remove(ph.id);
        dirty = true;
      }
    }
    if (dirty) {
      await _persistLibraryNow();
      changed(save: false);
    }
  }
}
