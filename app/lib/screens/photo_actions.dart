import 'package:flutter/material.dart';
import '../services/photo_deletion.dart';
import '../state/app_state.dart';
import '../theme/tokens.dart';

Future<PhotoDeletionResult?> showPhotoDeleteDialog(BuildContext context, AppState app, List<String> ids, {void Function()? beforeRemove}) async {
  final result = await showDialog<PhotoDeletionResult>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _DeleteDialog(app: app, ids: List.of(ids), beforeRemove: beforeRemove),
  );
  if (result != null && result.deleted.isNotEmpty) {
    if (app.selectMode && app.selectedIds.isEmpty) app.exitSelect();
    app.showToast('已删除 ${result.deleted.length} 张${result.failed.isNotEmpty || result.cancelled.isNotEmpty ? '，其余照片已保留' : ''}${result.warnings.isNotEmpty ? '；有副本未能清理' : ''}');
  }
  return result;
}

class _DeleteDialog extends StatefulWidget {
  const _DeleteDialog({required this.app, required this.ids, this.beforeRemove});
  final AppState app;
  final List<String> ids;
  final void Function()? beforeRemove;
  @override State<_DeleteDialog> createState() => _DeleteDialogState();
}

class _DeleteDialogState extends State<_DeleteDialog> {
  bool originals = false, busy = false;
  String? error;
  Future<void> remove() async {
    if (busy) return;
    setState(() { busy = true; error = null; });
    final result = await widget.app.deletePhotos(widget.ids, deleteOriginals: originals, beforeRemove: widget.beforeRemove);
    if (!mounted) return;
    if (result.deleted.isNotEmpty || result.failed.isEmpty) {
      Navigator.of(context).pop(result);
    } else {
      setState(() { busy = false; error = '${result.failed.values.first}\n照片已保留，可重试或仅从 Dapple 删除。'; });
    }
  }

  @override Widget build(BuildContext context) {
    final photos = widget.ids.map(widget.app.photoById).whereType<Object>().toList();
    final canDeleteOriginals = widget.app.albumDeletion.available && widget.ids.any((id) {
      final ph = widget.app.photoById(id);
      return ph != null && widget.app.hasAlbumOriginal(ph);
    });
    return PopScope(
      canPop: !busy,
      child: AlertDialog(
        title: Text('删除 ${widget.ids.length} 张照片？'),
        content: SizedBox(width: 360, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('将删除 Dapple 中的原片副本、预览和编辑记录。相机存储卡原片保留。'),
          if (canDeleteOriginals) CheckboxListTile(
            key: const ValueKey('delete-album-originals'),
            contentPadding: EdgeInsets.zero,
            title: const Text('同时删除手机相册中的对应原图'),
            subtitle: const Text('需要系统确认，取消时会保留对应照片'),
            value: originals,
            onChanged: busy ? null : (value) => setState(() => originals = value ?? false),
          ),
          if (!canDeleteOriginals && photos.isNotEmpty) const Padding(padding: EdgeInsets.only(top: 8), child: Text('手机相册原图和已导出的照片不会受影响。')),
          if (error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(error!, style: TextStyle(color: context.c.danger))),
          if (busy) const Padding(padding: EdgeInsets.only(top: 16), child: LinearProgressIndicator()),
        ]))),
        actions: [
          TextButton(onPressed: busy ? null : () => Navigator.of(context).pop(), child: const Text('取消')),
          TextButton(key: const ValueKey('confirm-photo-delete'), onPressed: busy ? null : remove,
            child: Text(busy ? '正在删除…' : '删除', style: TextStyle(color: context.c.danger))),
        ],
      ),
    );
  }
}
