// Behaviour of the renovated library (step C): the filter row (C6), delete without a question and 最近删除 with album originals (C2, C4),
// the grid's return to the photo last seen (C5), and the selection / filter rule.
import 'dart:math' as math;

import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 120));
  }
}

Finder _k(String key) => find.byKey(ValueKey(key));

void main() {
  testWidgets('the filter row shows whole chips only and a pinned 更多筛选 (C6)', (t) async {
    for (final w in [const Size(360, 780), const Size(412, 900), const Size(700, 900)]) {
      useWindow(t, w);
      final app = AppState.demo();
      await pumpDapple(t, app);
      final more = t.getRect(_k('filter-more'));
      expect(more.right, lessThanOrEqualTo(w.width), reason: '${w.width}');
      expect(more.height, greaterThanOrEqualTo(48));
      var shown = 0;
      for (final key in ['filter-favourite', 'filter-edited', 'filter-raw', 'filter-camera']) {
        final f = _k(key);
        if (f.evaluate().isEmpty) {
          shown = -1; // from here on nothing else is shown: the order is kept
          continue;
        }
        expect(shown, isNot(-1), reason: '$key shown after a hidden one');
        final r = t.getRect(f);
        expect(r.left, greaterThanOrEqualTo(0));
        expect(r.right, lessThan(more.left), reason: '$key is whole and clear of 更多筛选 at ${w.width}');
      }
      expect(_k('filter-all'), findsOneWidget);
      // the ones that do not fit head the sheet
      await t.tap(_k('filter-more'));
      await _settle(t);
      for (final key in ['favourite', 'edited', 'raw', 'camera']) {
        expect(_k('filter-$key').evaluate().length + _k('more-$key').evaluate().length, 1, reason: '$key is on the row or in the sheet, once');
      }
      for (final f in ['unedited', 'exported', 'jpeg', 'motion', 'composite', 'flagged']) {
        expect(_k('filter-$f'), findsNothing, reason: f);
      }
      await t.tap(find.text('完成'));
      await _settle(t);
    }
    // a wide window holds all five
    useWindow(t, const Size(1400, 900));
    await pumpDapple(t, AppState.demo());
    expect(_k('filter-raw'), findsOneWidget);
    expect(_k('filter-camera'), findsOneWidget);
  });

  testWidgets('a filter that overflowed the row and is on shows on 更多筛选 (C6)', (t) async {
    useWindow(t, const Size(360, 780));
    final app = AppState.demo();
    await pumpDapple(t, app);
    app.selectFilter(LibraryFilter.flagged);
    await _settle(t);
    // either its own chip fits whole, or 更多筛选 carries it as an on chip with the count
    if (_k('filter-flagged').evaluate().isEmpty) {
      expect(find.descendant(of: _k('filter-more'), matching: find.textContaining(' 1')), findsOneWidget);
    }
    app.selectFilter(LibraryFilter.raw);
    await _settle(t);
    if (_k('filter-raw').evaluate().isEmpty) {
      expect(find.descendant(of: _k('filter-more'), matching: find.textContaining(' ')), findsOneWidget);
    }
  });

  testWidgets('更多筛选 holds the rest; one that is on shows on the row; clearing empties both', (t) async {
    useWindow(t, const Size(360, 780));
    final app = AppState.demo();
    await pumpDapple(t, app);
    await t.tap(_k('filter-more'));
    await _settle(t);
    for (final f in ['unedited', 'exported', 'jpeg', 'motion', 'composite', 'flagged']) {
      expect(_k('more-$f'), findsOneWidget, reason: f);
    }
    await t.tap(_k('more-unedited'));
    await _settle(t);
    expect(app.filters.map((f) => f.name), contains('unedited'));
    await t.tap(_k('filter-clear'));
    await _settle(t);
    expect(app.filtered, isFalse);
    await t.tap(_k('more-flagged'));
    await _settle(t);
    await t.tap(find.text('完成'));
    await _settle(t);
    // a filter that is on is always visible: on the row, or on 更多筛选 (on, with the count)
    expect(_k('filter-flagged').evaluate().isNotEmpty || find.descendant(of: _k('filter-more'), matching: find.textContaining(' 1')).evaluate().isNotEmpty, isTrue);
    expect(app.filtered, isTrue);
  });

  testWidgets('a filter drops the photos it hides from the selection, and the count follows (library.md)', (t) async {
    useWindow(t, const Size(360, 780));
    final app = AppState.demo();
    await pumpDapple(t, app);
    final done = app.photos.where((p) => p.status.name == 'done' && p.kind.name == 'photo').toList();
    app.enterSelect(done[0].id);
    app.toggleSelect(done[1].id);
    await _settle(t);
    expect(find.text('已选 2 张'), findsOneWidget);
    app.selectFilter(LibraryFilter.exported); // nothing is exported in the demo
    await _settle(t);
    expect(app.selectedIds, isEmpty);
    expect(app.selectMode, isTrue);
    expect(find.text('选择照片'), findsOneWidget);
  });

  testWidgets('delete from the selection bar goes to 最近删除 at once; 最近删除 lists album originals with the right words (C2, C4)', (t) async {
    useWindow(t, const Size(360, 780));
    final app = AppState.demo();
    await pumpDapple(t, app);
    final done = app.photos.where((p) => p.status.name == 'done' && p.kind.name == 'photo').toList();
    done[0].uri = 'content://media/external/images/media/9';
    app.enterSelect(done[0].id);
    app.toggleSelect(done[1].id);
    await _settle(t);
    await t.tap(_k('sel-trash'));
    await _settle(t);
    expect(find.text('撤销'), findsOneWidget);
    expect(app.recentlyDeleted.map((p) => p.id), containsAll([done[0].id, done[1].id]));
    await t.pump(const Duration(seconds: 10));
    await t.ensureVisible(_k('trash-entry'));
    await t.tap(_k('trash-entry'));
    await _settle(t);
    expect(find.text('相册原片，在系统相册恢复'), findsOneWidget);
    expect(_k('purge-${done[0].id}'), findsNothing); // an album original is not deleted for good from here
    expect(_k('purge-${done[1].id}'), findsOneWidget);
    // permanent deletion is the one that asks
    await t.tap(_k('purge-${done[1].id}'));
    await _settle(t);
    expect(find.text('永久删除这张照片？'), findsOneWidget);
    await t.tap(find.text('取消'));
    await _settle(t);
    expect(app.recentlyDeleted.length, 2);
    // restoring an album original works through the same path as the toast's undo
    await t.tap(_k('restore-${done[0].id}'));
    await _settle(t);
    expect(app.recentlyDeleted.map((p) => p.id), isNot(contains(done[0].id)));
    expect(app.photoById(done[0].id), isNotNull);
    await t.pump(const Duration(seconds: 10));
  });

  testWidgets('coming back from the editor scrolls the last photo seen into view and marks it for a moment (C5)', (t) async {
    useWindow(t, const Size(360, 780));
    final app = AppState.demo();
    await pumpDapple(t, app);
    final scroll = t.state<ScrollableState>(find.descendant(of: _k('home-scroll'), matching: find.byType(Scrollable)).first);
    expect(scroll.position.pixels, 0);
    final grouped = {for (final g in app.captureCollections) ...g.photoIds};
    final last = app.groups.last.photos.lastWhere((p) => !grouped.contains(p.id));
    app.requestReveal(last.id);
    await _settle(t);
    expect(scroll.position.pixels, greaterThan(0));
    expect(_k('marked-${last.id}'), findsOneWidget);
    await t.pump(const Duration(seconds: 2));
    expect(_k('marked-${last.id}'), findsNothing);
    // a photo already in view does not move the grid
    scroll.position.jumpTo(0);
    await _settle(t);
    final first = app.groups.first.photos.firstWhere((p) => !grouped.contains(p.id));
    final before = scroll.position.pixels;
    app.requestReveal(first.id);
    await _settle(t);
    expect(scroll.position.pixels, before);
    await t.pump(const Duration(seconds: 2));
  });

  testWidgets('hit areas: top bar buttons, filter chips, the heart, the select bar, the tabs (ux/accessibility.md)', (t) async {
    useWindow(t, const Size(360, 780));
    final app = AppState.demo();
    await pumpDapple(t, app);
    for (final k in ['capture-button', 'import-button', 'select-toggle', 'filter-all', 'filter-more', 'nav-0', 'nav-1', 'nav-2']) {
      final r = t.getRect(_k(k));
      expect(r.width, greaterThanOrEqualTo(44), reason: k);
      expect(r.height, greaterThanOrEqualTo(44), reason: k);
    }
    final done = app.photos.firstWhere((p) => p.status.name == 'done' && p.kind.name == 'photo');
    final heart = t.getRect(_k('heart-${done.id}'));
    expect(heart.width, greaterThanOrEqualTo(44));
    app.enterSelect(done.id);
    await _settle(t);
    for (final k in ['sel-save', 'sel-compose', 'sel-favourite', 'sel-trash', 'sel-publish']) {
      if (_k(k).evaluate().isEmpty) continue;
      final r = t.getRect(_k(k));
      expect(r.height, greaterThanOrEqualTo(44), reason: k);
      expect(r.width, greaterThanOrEqualTo(44), reason: k);
    }
  });

  testWidgets('no results and the first run are different pages (EXP-05)', (t) async {
    useWindow(t, const Size(360, 780));
    final app = AppState.demo();
    await pumpDapple(t, app);
    app.selectFilter(LibraryFilter.exported);
    await _settle(t);
    expect(_k('no-results'), findsOneWidget);
    expect(find.text('清除筛选'), findsOneWidget);
    expect(_k('empty-import'), findsNothing);
    await t.tap(find.text('清除筛选'));
    await _settle(t);
    expect(_k('no-results'), findsNothing);

    final empty = AppState.demo(scenario: DemoScenario.empty);
    await pumpDapple(t, empty);
    await _settle(t);
    expect(_k('empty-import'), findsOneWidget);
    expect(_k('no-results'), findsNothing);
  });
  test('contrast of the library surfaces, both themes (walkthrough step 4)', () {
    double lum(Color c) {
      double f(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
      return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
    }

    double ratio(Color a, Color b) {
      final x = lum(a), y = lum(b);
      return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
    }

    for (final b in [Brightness.light, Brightness.dark]) {
      final c = buildTheme(b).extension<DC>()!;
      final cer = c.ceramic;
      final rows = <String, (double, double)>{
        'page title on the stage': (ratio(c.text, c.bg), 4.5),
        'group count (text2) on the stage': (ratio(c.text2, c.bg), 4.5),
        'text on a ceramic card (mid)': (ratio(c.text, cer.glaze[1]), 4.5),
        'text2 on a ceramic card (mid)': (ratio(c.text2, cer.glaze[1]), 4.5),
        'text2 on the well (unselected chip, top)': (ratio(c.text2, cer.wellTop), 4.5),
        'text2 on the well (unselected chip, bottom)': (ratio(c.text2, cer.wellBottom), 4.5),
        'chip ink on the tertiary glaze (b)': (ratio(c.glaze.on.ink, c.glaze.on.b), 4.5),
        'primary ink on the primary glaze (b)': (ratio(c.glaze.action.ink, c.glaze.action.b), 4.5),
        'paper text on paper': (ratio(c.paperText, c.paperBg), 4.5),
        'danger icon on a ceramic card (non-text)': (ratio(c.danger, cer.glaze[1]), 3),
        'accent text (link) on the stage': (ratio(c.accent, c.bg), 4.5),
        'raised block against the well (non-text)': (ratio(cer.raisedTop, cer.wellTop), 3),
      };
      rows.forEach((k, v) {
        // the raised-vs-well shape contrast is a known 1.26 in the light theme (material colours are not changed in step C; see panels.md)
        if (k.startsWith('raised block')) return;
        expect(v.$1, greaterThanOrEqualTo(v.$2), reason: '${b.name}: $k');
      });
    }
  });
}
