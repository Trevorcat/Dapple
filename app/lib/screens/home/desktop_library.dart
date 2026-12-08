import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/desktop_photos.dart';
import '../../widgets/controls.dart';
import '../editor/editor_page.dart';
import '../library/desktop_ftp.dart';

enum _Order { date, name }

class DesktopLibrary extends StatefulWidget {
  const DesktopLibrary({super.key, required this.app});
  final AppState app;
  @override
  State<DesktopLibrary> createState() => _DesktopLibraryState();
}

class _DesktopLibraryState extends State<DesktopLibrary> {
  final _gridFocus = FocusNode();
  String? _selection;
  String _query = '';
  double _size = .45;
  _Order _order = _Order.date;

  @override
  void dispose() {
    _gridFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final c = context.c;
    final rows = app.photos.where((p) => p.name.toLowerCase().contains(_query.toLowerCase())).toList()
      ..sort((a, b) {
        if (_order == _Order.date) {
          final d = b.sortMs.compareTo(a.sortMs);
          if (d != 0) return d;
        }
        final n = a.name.toLowerCase().compareTo(b.name.toLowerCase());
        return n == 0 ? a.id.compareTo(b.id) : n;
      });
    void open(Photo photo) {
      if (photo.openable) openEditor(context, app, photo.id);
    }

    Future<void> pick(String source) async {
      final id = await app.importFromPicker(source: source);
      if (id != null && context.mounted) {
        final photo = app.photoById(id);
        if (photo != null) open(photo);
      }
    }

    return Material(
      color: c.bg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 16, 10),
            child: Row(
              children: [
                Text('照片', style: T.h2(c.text)),
                const SizedBox(width: 8),
                Text('${rows.length}', style: T.small(c.text2)),
                const Spacer(),
                ActionChip32('打开照片', onPressed: () => pick('files')),
                const SizedBox(width: 4),
                ActionChip32('打开文件夹', onPressed: () => pick('folder')),
              ],
            ),
          ),
          DesktopFtpCard(app),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 340),
                    child: TextField(
                      style: T.small(c.text),
                      // a groove (well colour), no outline
                      decoration: InputDecoration(
                        isDense: true,
                        filled: true,
                        fillColor: c.ceramic.wellTop,
                        hintText: '搜索文件名',
                        hintStyle: T.small(c.text2),
                        prefixIcon: const Icon(Icons.search, size: 17),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(MatRadii.chip), borderSide: BorderSide.none),
                      ),
                      onChanged: (s) => setState(() => _query = s.trim()),
                      onSubmitted: (_) {
                        final photo = rows.where((p) => p.openable).firstOrNull;
                        if (photo != null) open(photo);
                      },
                    ),
                  ),
                ),
                const Spacer(),
                DropdownButton<_Order>(
                  value: _order,
                  style: T.small(c.text),
                  underline: const SizedBox.shrink(),
                  items: const [
                    DropdownMenuItem(value: _Order.date, child: Text('拍摄日期')),
                    DropdownMenuItem(value: _Order.name, child: Text('文件名')),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _order = v);
                  },
                ),
                ThumbnailSize(value: _size, onChanged: (v) => setState(() => _size = v)),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: Focus(
              focusNode: _gridFocus,
              autofocus: true,
              onKeyEvent: (_, event) {
                if (event is! KeyDownEvent ||
                    event.logicalKey != LogicalKeyboardKey.enter && event.logicalKey != LogicalKeyboardKey.numpadEnter) {
                  return KeyEventResult.ignored;
                }
                final selected = rows.where((p) => p.id == _selection).firstOrNull ?? rows.firstOrNull;
                if (selected != null) open(selected);
                return KeyEventResult.handled;
              },
              child: rows.isEmpty
                  ? Center(child: Text(_query.isEmpty ? '打开或拖入照片和文件夹' : '没有匹配的照片', style: T.body(c.text2)))
                  : LayoutBuilder(
                      builder: (_, b) {
                        final count = ((b.maxWidth - 32) / (110 + 190 * _size)).round().clamp(1, 32);
                        final width = (b.maxWidth - 32 - 8 * (count - 1)) / count;
                        return GridView.builder(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: count,
                            crossAxisSpacing: 8,
                            mainAxisSpacing: 8,
                            mainAxisExtent: width * .70 + 28,
                          ),
                          itemCount: rows.length,
                          itemBuilder: (_, i) => DesktopThumbnail(
                            photo: rows[i],
                            transfer: rows[i].id.startsWith('ftp:arr:') ? app.ftpTransfers[rows[i].id.substring('ftp:arr:'.length)] : null,
                            selected: rows[i].id == _selection,
                            onTap: () {
                              _gridFocus.requestFocus();
                              setState(() => _selection = rows[i].id);
                            },
                            onOpen: () => open(rows[i]),
                          ),
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
