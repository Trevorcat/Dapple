// The editor's 更多 menu after the renovation (docs/design/ux/editor.md C2, C3, C11): three groups with rules between them, the
// dangerous actions last, 还原为自动结果 without a confirmation (its scope is written under it, a toast offers the undo), and
// 删除这张 goes to 最近删除 with an undo toast.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_layout_refinement_test.dart' show openLayout, key;
import 'editor_v2_test.dart' show settle;

void main() {
  testWidgets('menu order: send, take along, this photo; dangerous last', (t) async {
    await openLayout(t, const Size(412, 915));
    await t.tap(key('toolbar-more'));
    await settle(t, 4);
    double y(String k) => t.getRect(key(k)).top;
    final order = ['menu-publish', 'menu-copy', 'menu-paste', 'menu-sync', 'menu-favourite', 'menu-restore', 'menu-trash', 'menu-delete'];
    for (var i = 1; i < order.length; i++) {
      expect(y(order[i]), greaterThan(y(order[i - 1])), reason: '${order[i]} after ${order[i - 1]}');
    }
    expect(find.text('清除所有调整，含裁切和局部区域'), findsOneWidget);
    expect(find.byType(Divider), findsNWidgets(3 - 1));
  });

  testWidgets('还原为自动结果 does not ask; the toast offers the undo', (t) async {
    final app = await openLayout(t, const Size(412, 915));
    await t.tap(key('toolbar-more'));
    await settle(t, 4);
    await t.tap(key('menu-restore'));
    await settle(t, 4);
    expect(key('restore-confirm'), findsNothing);
    expect(app.toast?.message, '已还原为自动结果');
    expect(app.toast?.actionLabel, '撤销');
  });

  testWidgets('删除这张 moves to 最近删除 with an undo toast, no confirmation', (t) async {
    final app = await openLayout(t, const Size(412, 915));
    await t.tap(key('toolbar-more'));
    await settle(t, 4);
    await t.runAsync(() async {
      await t.tap(key('menu-trash'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await settle(t, 4);
    expect(key('confirm-trash'), findsNothing);
    expect(app.toast?.actionLabel, '撤销');
    expect(app.toast?.message, contains('最近删除'));
  });
}
